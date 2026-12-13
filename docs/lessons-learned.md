# Lessons learned

1. **Set `controlPlaneEndpoint` on day one**, even with a single control plane: a DNS name or a VIP. Without it, every kubelet, kube-proxy and kubeconfig is welded to one node's IP, and replacing that node becomes a project instead of a routine `join` and `reset`.

2. **`kubeadm token create --print-join-command` prints a *worker* join.** A control plane needs `--control-plane --certificate-key <key>` (plus `--apiserver-advertise-address`). Check the output for the `[certs]`, `[control-plane]` and `[etcd]` phases. Re-running `upload-certs` invalidates the previous key.

3. **Two etcd members have less fault tolerance than one.** Quorum for 2 is 2, so losing either member stops writes. Plan the join and the removal of the old member as a single session.

4. **The etcd learner warnings are normal.** `can only promote a learner member which is in sync with leader` repeats while the new member downloads the database. Promotion happens once it catches up.

5. **Move etcd leadership before removing a member** (`etcdctl move-leader`), so the departing member isn't the leader and no election happens at removal time.

6. **`NoSchedule` doesn't evict.** DaemonSets that were already running on the old control plane (from before its taint) kept running there. On the new control plane, those same DaemonSets never scheduled. Check what lands on the new node, and decide whether that's what you want (here: no storage on the control plane, which is good).

7. **Keep rollbacks one command away.** `mv` the old kube-vip manifest instead of `rm`; back up every ConfigMap and kubeconfig you edit, with the date in the name.

8. **Grep the cluster and your repos for the old IP and hostname before you start.** Found here: Vault's Kubernetes auth host, host cron backups, a monitoring dashboard proxy, upgrade scripts. Point API consumers at `kubernetes.default.svc` (in-cluster) or the VIP (outside), never at a node.

9. **Don't change a control-plane node's IP after it joins.** The IP is in etcd peer URLs, the etcd certificates, the apiserver advertise address and the CNI routes. The VIP is the stable address; machines keep their own.

10. **A backup you can't verify or restore isn't a backup.** The new host lacked `etcdutl`, and the backup script silently fell back to a size check. Install the etcd tools on every control-plane host.

11. **NFS with `nofail` can be silently unmounted after a reboot** if the network comes up late. Use `x-systemd.automount`.

12. **Defrag etcd after a member sync.** The new member inherited 90% free pages: 396 MB became 16 MB, and backups shrank by the same factor.

13. **"Running" is liveness, not function.** See [incident-flannel-route-loss.md](incident-flannel-route-loss.md): every pod Running, every node Ready, and the control plane cut off from the pod network for 11 hours.
