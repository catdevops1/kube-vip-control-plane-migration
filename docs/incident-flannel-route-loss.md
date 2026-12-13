# Incident — control plane cut off from the pod network for 11 hours, with every check green

Found while preparing Part 1. It's a good example of why **liveness checks aren't functional checks**.

## Timeline

| Time | Event |
|---|---|
| 09:30:01 | `master-node`'s only NIC drops its link for about a second (the connector was disturbed) and comes straight back |
| 09:30:02 | flanneld: `error getting IPv4 addresses for <nic>: no IPv4 address found`. It tries to rebuild **before** the interface has its IP back |
| 09:30:04 | the `flannel.1` VXLAN device is recreated and `UP`, **but with no routes to the other nodes and no FDB entries**. flanneld never retries |
| 09:30 → 20:56 | intermittent failures across the cluster; every pod `Running`, every node `Ready`, the flannel pod `1/1` |
| ~20:50 | root cause found |
| 20:56 | fixed by restarting the flannel pod on `master-node` |

## Symptoms (all intermittent, all self-recovering)

- ArgoCD apps flapping **Synced → Unknown → Synced**
- External Secrets → Vault: `unable to log in with Kubernetes auth: context deadline exceeded`
- Crossplane: `lookup <registry>: i/o timeout`
- The apiserver failing to call an admission webhook running on a worker: `context deadline exceeded`

## Diagnosis

1. **First wrong guess:** the one worker on WiFi. It had ~11× the latency of the wired nodes and hosted many of the affected pods. Plausible, but wrong.
2. **What actually found it: pinging pod IPs, not node IPs.**

   | From → to | Result |
   |---|---|
   | control plane → worker **node IP** | ✅ |
   | worker → worker **pod IP** | ✅ |
   | control plane → worker **pod IP** | ❌ 100% loss |
   | worker → **CoreDNS pod on the control plane** | ❌ 100% loss |

3. On the control plane: `ip route | grep 10.244.<worker-subnet>` returned **nothing**, and `bridge fdb show dev flannel.1` was **empty**, even though `flannel.1` existed and was `UP`.
4. The flannel log line at 09:30:02, plus the kernel log (the NIC disconnecting and re-enumerating within the same second), confirmed the sequence.

**Why it looked random:** one of the two CoreDNS replicas ran on the control plane. Pods on the workers couldn't reach it, so **about half of all DNS queries timed out**, enough to break ArgoCD's Git fetches, ESO's Vault logins and Crossplane's registry lookups, but not everything.

## Fix

```bash
kubectl -n kube-flannel delete pod <flannel pod on the affected node>
ip route | grep -c "dev flannel.1"     # one route per other node
bridge fdb show dev flannel.1          # one entry per other node
ping <pod IP on another node>
```
flanneld recreates the device and reprograms the routes and FDB at startup. It reuses the VTEP MAC from the node annotation, so the other nodes need no changes.

## Prevention

- Alert on **route count**: `ip route | grep -c "dev flannel.1"` ≠ (number of nodes − 1)
- Better: a periodic **cross-node pod-to-pod probe** (a pod on each node connecting to a pod on every other node). It catches this and every other cause of the same symptom
- Don't run CoreDNS on a single fragile node; spread replicas with `topologySpreadConstraints`
- Control planes on hardware with a reliable, preferably redundant, NIC (one reason for Part 2)

## Lessons

- **`Running`, `Ready` and a green dashboard are liveness signals.** None of them tested whether packets actually flowed between pods.
- **"Random timeouts in unrelated systems" often means DNS.** Check where the DNS replicas run and whether they're reachable.
- **Ping pod IPs across nodes** when the symptoms are intermittent. Node-to-node connectivity can be perfect while the overlay is broken.
