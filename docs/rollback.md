# Rollback — one step at a time

Every step was designed so it can be undone on its own. Roll back in **reverse order**: never remove the VIP while clients still depend on it.

| Step (Part·Step) | What changed | Rollback |
|---|---|---|
| P1·1 kube-vip on the old node | static pod + VIP on the NIC | `sudo rm /etc/kubernetes/manifests/kube-vip.yaml`; if the IP stays: `sudo ip addr del <VIP>/32 dev <iface>`. **Only safe while nothing uses the VIP.** |
| P1·2 apiserver cert | new `apiserver.crt/key` with the VIP SAN | `sudo cp /root/apiserver-cert-backup/apiserver.* /etc/kubernetes/pki/` (the apiserver hot-reloads it) |
| P1·2 kubeadm-config | `controlPlaneEndpoint`, `certSANs` | `kubectl replace -f kubeadm-config-backup.yaml` |
| P1·2 cluster-info | server → VIP | `kubectl replace -f cluster-info-backup.yaml` |
| P1·3 worker kubelets | `kubelet.conf` server → VIP | `sudo cp /etc/kubernetes/kubelet.conf.bak /etc/kubernetes/kubelet.conf && sudo systemctl restart kubelet` |
| P1·3 kube-proxy | ConfigMap server → VIP | `kubectl replace -f kube-proxy-cm-backup.yaml && kubectl -n kube-system rollout restart ds kube-proxy` |
| P1·3 kubeconfigs | server → VIP | restore `~/.kube/config.bak` |
| P1·4 Vault auth | `kubernetes_host` | `vault write auth/kubernetes/config kubernetes_host=<previous value> …` |
| P2·2 VIP leadership | lease + VIP moved to the new node | `sudo mv /root/kube-vip.yaml.retired /etc/kubernetes/manifests/kube-vip.yaml` on the old node; remove the manifest from the new node to force the lease back |
| P2·3 old node removed | etcd member removed, node deleted | point of no return for the old node. Recovery from here is a restore from backup |

## Part 2, step 1 — join problems

### Joined as a worker by mistake

The output has no `[certs]` / `[control-plane]` / `[etcd]` phases and ends with "This node has joined the cluster". etcd was not touched.

```bash
kubectl cordon <NEW_CP>
kubectl drain <NEW_CP> --ignore-daemonsets --delete-emptydir-data
kubectl delete node <NEW_CP>
# check that Longhorn (or other storage) did not register a disk on it
# on the new node:
sudo kubeadm reset -f
sudo rm -rf /etc/cni/net.d
sudo reboot          # clears iptables rules and the cni0/flannel.1 interfaces
```
Then join again **with** `--control-plane --certificate-key`. If you re-run `upload-certs`, use the **new** key; the old one is invalidated.

### Control-plane join failed half-way (2 etcd members, one unhealthy)

With 2 members, losing either one loses quorum. From the **healthy** old node:
```bash
kubectl -n kube-system exec etcd-<OLD_CP> -- etcdctl ... member list -w table
kubectl -n kube-system exec etcd-<OLD_CP> -- etcdctl ... member remove <NEW_MEMBER_ID>
```
Then `kubeadm reset -f` on the new node and start the join again.

## Full disaster recovery

If everything fails: restore the etcd snapshot and PKI from the last backup onto a single control plane (`etcdutl snapshot restore` with `--name`, `--initial-cluster` and `--initial-advertise-peer-urls` for that node). This is the restore path mentioned in the README. It was tested before the migration started.
