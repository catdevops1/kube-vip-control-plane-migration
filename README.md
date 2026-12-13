# Adding kube-vip to a running kubeadm cluster, then replacing its only control plane with zero downtime

When I built my bare-metal Kubernetes cluster with kubeadm, I skipped one line:

```yaml
controlPlaneEndpoint: "<VIP>:6443"
```

Without it, every kubelet, kube-proxy and kubeconfig talked straight to my only control-plane node, `master-node`, by its own IP.

Then I had to replace that machine. Its disk was wearing out, and I didn't want my control plane running on it any longer. I also wanted the cluster to be able to grow to more control planes later, for HA. With every client hard-wired to one node's IP, neither was possible without taking things down.

That line should have been there from the day I started building the cluster. I didn't set it, so I fixed it now, on the live cluster, without downtime. This repo is how I did it, including the parts that went wrong.

The work happened in two parts:

1. **Integrating kube-vip.** I put a virtual IP in front of the API server and moved every client over to it.
2. **Replacing the control plane.** With the VIP in place, I joined a new control plane (`master-borg`), handed everything over to it, and retired `master-node`.

No application went down during either part.

> Cluster: kubeadm v1.36 · Flannel (VXLAN) · Longhorn · ArgoCD · HashiCorp Vault + External Secrets · CloudNativePG · MetalLB · Envoy Gateway · Cloudflare Tunnel

---

## Why kube-vip

Without a stable endpoint, the control-plane node *is* the endpoint. In practice that meant:

- I couldn't add a second control plane. `kubeadm join --control-plane` refuses to run without `controlPlaneEndpoint`.
- I couldn't replace the node without every client losing the API server.
- The only way out was restoring a backup onto a new machine with the same hostname and IP. That means downtime and a nervous cutover.

kube-vip fixes this from inside the cluster. It runs as a small static pod on each control-plane node, and they elect a leader through a Kubernetes Lease. The leader answers for the VIP on the LAN over ARP. If it goes away, another control plane takes over the VIP within seconds.

These are the options I looked at:

| Option | Why I did or didn't pick it |
|---|---|
| A DNS name in `/etc/hosts` on every node | Just a pointer, no failover, and I'd have to edit every node on every change |
| An external load balancer (HAProxy + keepalived) | Works well, but means extra machines and services to run just for the API endpoint |
| kube-vip (static pod, ARP, control-plane mode) | Runs on the control planes themselves, with leader election and no extra hardware. This is what I went with |

I run kube-vip in control-plane mode only (`cp_enable: true`, no `svc_enable`), because MetalLB already handles `LoadBalancer` Services.

---

## Part 1: integrating kube-vip into the running cluster

Full commands: [`docs/01-kube-vip-integration.md`](docs/01-kube-vip-integration.md)

| Step | What I did | Impact |
|---|---|---|
| 1. Static pod | Put the kube-vip manifest in `/etc/kubernetes/manifests/` on `master-node`. The apiserver already listens on `*:6443`, so it answered on the VIP right away | None, nothing used the VIP yet |
| 2. Certificate | Regenerated only `apiserver.crt`, adding the VIP to its SANs and keeping the same CA and all existing SANs. The apiserver picked up the new cert without a restart | None |
| 3. Cluster config | Set `controlPlaneEndpoint: <VIP>:6443` in `kubeadm-config`, and pointed `kube-public/cluster-info` at the VIP so new nodes find it when they join | None |
| 4. Move the clients | Worker kubelets one node at a time, then the kube-proxy ConfigMap with a rolling restart, then the kubeconfigs. I checked each one with `ss` to make sure the connection really went to the VIP | None |
| 5. Hidden dependencies | Vault's Kubernetes auth had the node IP hard-coded. I switched it to `kubernetes.default.svc` | None |

After Part 1 the cluster looked exactly the same from the outside. The difference was that nothing depended on `master-node`'s IP anymore.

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

## Part 2: replacing the control plane through the VIP

Full commands: [`docs/02-control-plane-replacement.md`](docs/02-control-plane-replacement.md)

| Step | What I did | Impact |
|---|---|---|
| 1. Join | Ran `kubeadm join <VIP>:6443 --control-plane` on `master-borg`. etcd went from 1 to 2 members (it syncs as a learner first, then gets promoted) | None |
| 2. kube-vip standby | Same manifest on `master-borg`. It saw `master-node` holding the lease and waited | None |
| 3. etcd leader | Moved etcd leadership to `master-borg` with `etcdctl move-leader`, so removing the old member later wouldn't trigger an election | None |
| 4. VIP handover | Moved `master-node`'s kube-vip manifest out. The lease and the VIP passed to `master-borg`, and gratuitous ARP told the rest of the LAN | A few seconds of API failover |
| 5. Retire | Drained `master-node`, ran `kubeadm reset` (which also removes its etcd member), deleted the node | None |
| 6. Backups | Moved the etcd/PKI, Vault and database backup jobs to `master-borg` | None |

```mermaid
flowchart LR
  W[worker kubelets] --> V((VIP))
  P[kube-proxy] --> V
  K[kubectl] --> V
  V -->|kube-vip leader| B[master-borg]
  VA[Vault k8s auth] --> S[kubernetes.default.svc] --> B
```

**Why not just restore a backup onto the new node?** I could have. I'd tested an etcd snapshot restore and it works. But it means control-plane downtime, a cutover where the new node takes the old one's hostname and IP (and the old one must never come back on the network), and at the end I'd still have the same single hard-coded endpoint. The VIP route had no downtime, I could roll back every step, and it leaves the cluster one `kubeadm join` away from HA. The restore is still my disaster-recovery plan.

---

## What went wrong

**I added the new node as a worker by mistake.** I ran the command printed by `kubeadm token create --print-join-command` as it was, without checking the documentation first. That command is a *worker* join. A control plane also needs `--control-plane --certificate-key`, and the kubeadm docs say so clearly. The output had no `[certs]`, `[control-plane]` or `[etcd]` phases, so I noticed straight away. I cordoned and drained the node, deleted it, ran `kubeadm reset`, and joined again properly. etcd was never touched.

**An 11-hour pod-network partition, found during Part 1.** `master-node`'s only network link dropped for a moment. Flannel recreated its VXLAN device but without routes or FDB entries, and it never tried again. Every health check stayed green, while DNS, Vault and ArgoCD had random timeouts. I only found it by pinging pod IPs across nodes. The write-up is in [`docs/incident-flannel-route-loss.md`](docs/incident-flannel-route-loss.md).

**Backups that quietly got worse.** The NFS backup share didn't remount after a reboot. And on the new node, the backup script couldn't find `etcdutl`, so it fell back to only checking the file size. I fixed both with `x-systemd.automount` and by installing the etcd tools on the host.

---

## Results

| | Before | After |
|---|---|---|
| API endpoint | `master-node`'s own IP | A VIP with kube-vip leader election |
| Control plane | `master-node`, consumer hardware | `master-borg`, a dedicated node with onboard GbE and NVMe |
| Application downtime | | Zero |
| etcd database | 396 MB (90% free pages after the member sync) | 16 MB after a defrag |
| Vault Kubernetes auth | Hard-coded node IP | `kubernetes.default.svc` |
| Path to HA | Blocked, `kubeadm join --control-plane` needs a stable endpoint | `kubeadm join --control-plane`, twice |

---

## Lessons learned

The full list is in [`docs/lessons-learned.md`](docs/lessons-learned.md). These are the ones I'd tell anyone:

1. **Set `controlPlaneEndpoint` on day one**, even if you only have one control plane.
2. **If you didn't, you can still add it later**, on a live cluster: VIP, then cert SANs, then kubeadm-config, then cluster-info, then move the clients.
3. **Read the docs before running a command you haven't used before.** `--print-join-command` prints a worker join; a control plane needs `--control-plane --certificate-key`.
4. **Two etcd members tolerate zero failures, the same as one**, but now there are two machines that can fail. Keep that window short.
5. **"Running" doesn't mean "working".** Test the actual data path.

---

## What's in this repo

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

I ran this on a control-plane node before each step and once more at the end. It only reads, never changes anything, and its exit code is the number of failed checks.

```bash
VIP=<VIP> IFACE=<interface> ./scripts/preflight-checks.sh
```

This is the output from the finished cluster (one node was cordoned for maintenance at the time):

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

The `WARN` is expected. Each worker keeps its own `kubelet.conf`, so you have to check those on the workers.

---

MIT License · Catalin Bot · [catdevops.net](https://catdevops.net)
