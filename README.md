# Adding kube-vip to a Running kubeadm Cluster — Then Replacing Its Only Control Plane With Zero Downtime

My bare-metal Kubernetes cluster was built with kubeadm **without a `controlPlaneEndpoint`**: every kubelet, kube-proxy and kubeconfig talked directly to the single control-plane node, `master-node`, by its own IP.

This repo documents two things I did on the **live** cluster:

1. **Part 1 — Integrating kube-vip:** putting a virtual IP in front of the API server and moving every client onto it, with no restarts and no downtime
2. **Part 2 — Replacing the control plane:** using that VIP to join a new control plane (`master-borg`), hand over, and retire `master-node`, with zero application downtime

> **Cluster:** kubeadm v1.36 · Flannel (VXLAN) · Longhorn · ArgoCD · HashiCorp Vault + External Secrets · CloudNativePG · MetalLB · Envoy Gateway · Cloudflare Tunnel

---

## Why kube-vip

Without a stable API endpoint, the control-plane node **is** the endpoint. That means:

- you can't add a second control plane for HA (`kubeadm join --control-plane` refuses without `controlPlaneEndpoint`)
- you can't replace the node without every client losing the API server
- the only way out is a backup restore onto a machine with **the same hostname and IP**, which means downtime and a risky cutover

**kube-vip** solves this from inside the cluster: a small static pod on each control-plane node, with leader election through a Kubernetes Lease. The leader announces the VIP on the LAN over ARP. If the leader goes away, another control plane takes the lease and the VIP within seconds.

| Option for a stable endpoint | Verdict |
|---|---|
| DNS name in `/etc/hosts` on every node | a pointer only; no failover; must be edited everywhere on every change |
| External load balancer (HAProxy + keepalived) | extra machines and services to run in a homelab |
| **kube-vip (static pod, ARP, control-plane mode)** ✅ | runs on the control planes themselves; leader election; no extra hardware |

kube-vip runs in **control-plane mode only** (`cp_enable: true`, no `svc_enable`), because MetalLB already handles `LoadBalancer` Services.

---

## Part 1 — Integrating kube-vip into the running cluster

Full commands: [`docs/01-kube-vip-integration.md`](docs/01-kube-vip-integration.md)

| Step | What | Impact |
|---|---|---|
| 1. Static pod | kube-vip manifest in `/etc/kubernetes/manifests/` on `master-node`. The leader adds the VIP to the NIC. The apiserver already listens on `*:6443`, so it answers on the VIP immediately | none: nothing uses the VIP yet |
| 2. Certificate | Regenerate **only** `apiserver.crt` with the VIP added to its SANs (same CA, all existing SANs kept). The apiserver **hot-reloaded** it, no restart | none |
| 3. Cluster config | `controlPlaneEndpoint: <VIP>:6443` in `kubeadm-config`; `kube-public/cluster-info` points at the VIP so new joins discover it | none |
| 4. Move the clients | Worker kubelets one node at a time, the kube-proxy ConfigMap (rolling restart), kubeconfigs. Each verified with `ss`: the TCP connection really goes to the VIP | none |
| 5. Hidden dependencies | Vault's Kubernetes auth had the node IP hard-coded → switched to `kubernetes.default.svc` | none |

After Part 1 the cluster looked exactly the same from the outside, except that **nothing depended on `master-node`'s IP anymore**.

```mermaid
flowchart LR
  subgraph "Before Part 1"
    W1[worker kubelets] --> N[master-node IP]
    P1[kube-proxy] --> N
    K1[kubectl / Vault] --> N
  end
  subgraph "After Part 1"
    W2[worker kubelets] --> V((VIP))
    P2[kube-proxy] --> V
    K2[kubectl] --> V
    V -->|kube-vip leader| M[master-node]
  end
```

---

## Part 2 — Replacing the control plane through the VIP

Full commands: [`docs/02-control-plane-replacement.md`](docs/02-control-plane-replacement.md)

| Step | What | Impact |
|---|---|---|
| 1. Join | `kubeadm join <VIP>:6443 --control-plane` on `master-borg`. etcd goes from 1 to 2 members (learner sync, then promotion) | none |
| 2. kube-vip standby | Same manifest on `master-borg`. It sees `master-node` holding the lease and waits | none |
| 3. etcd leader | `etcdctl move-leader` → `master-borg`, so removing the old member later triggers no election | none |
| 4. VIP handover | Move `master-node`'s kube-vip manifest out → the lease and the VIP pass to `master-borg`; gratuitous ARP updates the LAN | a few seconds of API failover |
| 5. Retire | Drain `master-node`, `kubeadm reset` (removes its etcd member), delete the node | none |
| 6. Backups | etcd/PKI, Vault and database backups now run on `master-borg` | none |

```mermaid
flowchart LR
  W[worker kubelets] --> V((VIP))
  P[kube-proxy] --> V
  K[kubectl] --> V
  V -->|kube-vip leader| B[master-borg]
  VA[Vault k8s auth] --> S[kubernetes.default.svc] --> B
```

**Why not just restore a backup onto the new node?** It works (I had tested an etcd snapshot restore), but it means control-plane downtime, a same-hostname/same-IP cutover where the old node must never come back on the network, and ending up with the same single hard-coded endpoint. The VIP approach had **zero downtime**, a **rollback for every step**, and it leaves the cluster one `kubeadm join` away from HA. The restore stays as the disaster-recovery plan.

---

## What went wrong (and how it was caught)

**The new node first joined as a worker.** `kubeadm token create --print-join-command` prints a *worker* join. I ran it without adding `--control-plane --certificate-key`. The output had no `[certs]`, `[control-plane]` or `[etcd]` phases, so I caught it immediately, cordoned and drained the node, deleted it, ran `kubeadm reset`, and joined again correctly. etcd was never touched.

**An 11-hour pod-network partition, found during Part 1.** A brief link loss on `master-node`'s only NIC left Flannel with its VXLAN device recreated but **no routes and no FDB entries**, and it never retried. Every health signal stayed green, while DNS, Vault and ArgoCD showed intermittent timeouts. Pinging **pod IPs** across nodes found it. Write-up: [`docs/incident-flannel-route-loss.md`](docs/incident-flannel-route-loss.md).

**Backups that quietly degraded.** The NFS backup share hadn't remounted after a reboot, and on the new node the backup script couldn't find `etcdutl`, so it fell back to a size-only check. Fixed with `x-systemd.automount` and the etcd tools installed on the host.

---

## Results

| | Before | After |
|---|---|---|
| API endpoint | `master-node`'s own IP | **VIP** with kube-vip leader election |
| Control plane | `master-node`: consumer hardware | `master-borg`: dedicated node, onboard GbE, NVMe |
| Application downtime | — | **zero** |
| etcd database | 396 MB (90% free pages after the member sync) | **16 MB** after defrag |
| Vault Kubernetes auth | hard-coded node IP | `kubernetes.default.svc` |
| Path to HA | rebuild the cluster | `kubeadm join --control-plane` × 2 |

---

## Lessons learned

The full list is in [`docs/lessons-learned.md`](docs/lessons-learned.md). The ones I'd tell anyone:

1. **Set `controlPlaneEndpoint` on day one**, even with a single control plane.
2. **You can add one later.** VIP → cert SANs → kubeadm-config → cluster-info → move the clients, all on a live cluster.
3. **`--print-join-command` prints a worker join.** Control planes need `--control-plane --certificate-key`.
4. **Two etcd members have less fault tolerance than one.** Keep that window short.
5. **"Running" is liveness, not function.** Test the data path.

---

## Repository contents

```
docs/
  01-kube-vip-integration.md       Part 1: VIP, cert SANs, controlPlaneEndpoint, moving the clients
  02-control-plane-replacement.md  Part 2: join, handover, retire, backups
  rollback.md                      how to undo each step
  lessons-learned.md
  incident-flannel-route-loss.md   the 11-hour partition found during Part 1
manifests/
  kube-vip.yaml.tmpl               kube-vip static pod (render with envsubst)
  kubeadm-vip-config.yaml          config used to add the VIP to the apiserver cert
scripts/
  preflight-checks.sh              read-only checks: VIP, endpoints, nodes, flannel routes, etcd
  verify-etcd.sh                   etcd member list / status / health across all members
```

### Running the checks

Run on a control-plane node before each step and after the last one. The script is read-only, and its exit code is the number of failed checks.

```bash
VIP=<VIP> IFACE=<interface> ./scripts/preflight-checks.sh
```

Output on the finished cluster (one node cordoned for maintenance):

```
== API through the VIP
  OK    https://<VIP>:6443/version (TLS verified against the cluster CA)

== Endpoints point at the VIP
  OK    kubectl (current context) = https://<VIP>:6443
  OK    kubeadm-config controlPlaneEndpoint = <VIP>:6443
  OK    kube-public/cluster-info = https://<VIP>:6443
  OK    kube-proxy ConfigMap = https://<VIP>:6443
  WARN  worker kubelet.conf files are on the nodes: sudo grep server /etc/kubernetes/kubelet.conf

== kube-vip leadership
  OK    lease plndr-cp-lock held by master-borg
  OK    VIP is on <interface> (this node is leader)

== Nodes
  OK    all nodes Ready
        master-borg    Ready
        node01         Ready
        node02         Ready
        node03         Ready,SchedulingDisabled
        node04         Ready

== Pod network (flannel routes on this node)
  OK    4 routes via flannel.1 (nodes - 1)

== etcd
  OK    all members healthy

== Summary
  OK    all checks passed
exit code: 0
```

The `WARN` is expected: each worker keeps its own `kubelet.conf`, so check those on the workers themselves.

## Next

- Two more control planes behind the same VIP for real HA
- Ansible for node configuration (consistent containerd, kernel and `pause` versions)
- Monitoring for cross-node pod reachability, not just pod liveness

---

MIT License · Catalin Bot · [catdevops.net](https://catdevops.net)
