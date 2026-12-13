# Rollback

I planned every step so it could be undone on its own, and I saved a copy of everything before changing it. If you need to go back, undo the steps in reverse order. Don't remove the VIP while anything still points at it.

Step numbers match the README.

## Part 1: kube-vip integration

| Step | What changed | How to undo it |
|---|---|---|
| 1. Static pod | kube-vip manifest on the old node, VIP on its NIC | `sudo rm /etc/kubernetes/manifests/kube-vip.yaml`. If the IP stays on the NIC: `sudo ip addr del <VIP>/32 dev <iface>`. Only do this while nothing uses the VIP yet |
| 2. Certificate | new `apiserver.crt/key` with the VIP in the SANs | `sudo cp /root/apiserver-cert-backup/apiserver.* /etc/kubernetes/pki/`. The apiserver picks it up without a restart |
| 3. Cluster config | `controlPlaneEndpoint` and `certSANs` in kubeadm-config, server in cluster-info | `kubectl replace -f kubeadm-config-backup.yaml` and `kubectl replace -f cluster-info-backup.yaml` |
| 4. Clients | worker `kubelet.conf` | `sudo cp /etc/kubernetes/kubelet.conf.bak /etc/kubernetes/kubelet.conf && sudo systemctl restart kubelet` on each worker |
| | kube-proxy ConfigMap | `kubectl replace -f kube-proxy-cm-backup.yaml && kubectl -n kube-system rollout restart ds kube-proxy` |
| | kubeconfigs | copy `~/.kube/config.bak` back |
| 5. Vault | `kubernetes_host` in Vault's Kubernetes auth | `vault write auth/kubernetes/config kubernetes_host=<previous value>` |

## Part 2: control-plane replacement

| Step | What changed | How to undo it |
|---|---|---|
| 1. Join | new control plane, second etcd member | see "Join problems" below |
| 2. kube-vip standby | kube-vip manifest on the new node | remove the manifest from the new node |
| 3. etcd leader | leadership moved to the new node | `etcdctl move-leader <old member ID>` |
| 4. VIP handover | lease and VIP moved to the new node | on the old node: `sudo mv /root/kube-vip.yaml.retired /etc/kubernetes/manifests/kube-vip.yaml`. Then remove the manifest from the new node so the lease goes back |
| 5. Retire | old node's etcd member removed, node deleted | there's no undo for this one. Once `kubeadm reset` runs on the old node, the only way back is a restore from backup. That's why I checked everything before this step |
| 6. Backups | backup jobs moved to the new node | uncomment the old cron lines on the old node |

## Join problems

### Joined as a worker by mistake

This is what happened to me. The output has no `[certs]`, `[control-plane]` or `[etcd]` phases and ends with "This node has joined the cluster". etcd isn't touched, so it's easy to undo:

```bash
kubectl cordon <NEW_CP>
kubectl drain <NEW_CP> --ignore-daemonsets --delete-emptydir-data
kubectl delete node <NEW_CP>
# check that Longhorn (or other storage) didn't register a disk on it
# on the new node:
sudo kubeadm reset -f
sudo rm -rf /etc/cni/net.d
sudo reboot          # clears the iptables rules and the cni0/flannel.1 interfaces
```

Then join again with `--control-plane --certificate-key`. If you re-run `upload-certs`, use the new key, because the old one stops working.

### Join failed halfway (two etcd members, one unhealthy)

With two members, losing either one loses quorum, so fix this quickly. From the healthy old node:

```bash
kubectl -n kube-system exec etcd-<OLD_CP> -- etcdctl ... member list -w table
kubectl -n kube-system exec etcd-<OLD_CP> -- etcdctl ... member remove <NEW_MEMBER_ID>
```

Then run `kubeadm reset -f` on the new node and join again.

## If everything fails

Restore the etcd snapshot and PKI from the last backup onto a single control plane, using `etcdutl snapshot restore` with `--name`, `--initial-cluster` and `--initial-advertise-peer-urls` set for that node. I tested this restore before starting the migration.
