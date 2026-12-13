# Part 2 — Replacing the control plane through the VIP

Prerequisite: [Part 1](01-kube-vip-integration.md) is done. The VIP is live, and every client (kubelets, kube-proxy, kubeconfigs, Vault) uses it.

```bash
export OLD_CP=master-node
export NEW_CP=master-borg
export NEW_CP_IP=<new-cp-ip>
export VIP=<vip>
export NEW_IFACE=<new-cp-nic>
export KVVERSION=v1.3.2
```

Do **steps 1–3 below (join → handover → retire) in one session**: with 2 etcd members, losing either one loses quorum.

---

## Step 0 — prepare the new node (no cluster changes)

Match the old control plane exactly:

- Same OS release, the same **containerd** version, and the **same `/etc/containerd/config.toml`** (copy it; check `SystemdCgroup = true` and the sandbox image)
- The same `kubeadm` / `kubelet` / `kubectl` version, then `apt-mark hold kubelet kubeadm kubectl containerd.io`
- Swap off; `overlay` + `br_netfilter` modules; the `bridge-nf-call-iptables` and `ip_forward` sysctls
- **Static IP** (and a DHCP reservation as a backup). Check for conflicting netplan/cloud-init files:
  ```bash
  sudo netplan get ethernets.$NEW_IFACE      # dhcp4 must be false
  ```
- `/etc/crictl.yaml` pointing at the containerd socket
- Pre-pull the control-plane images: `sudo kubeadm config images pull --kubernetes-version <ver>`
- Install `etcdctl` / `etcdutl` on the host (the same version as the etcd image). Backup scripts and restores need them.
- Pick the final hostname **now**. Renaming a node after it joins is painful.

## Step 1 — join the new control plane

```bash
# on OLD_CP — fresh backup first
sudo kubeadm init phase upload-certs --upload-certs        # prints the certificate key (valid 2 h)
sudo kubeadm token create --print-join-command             # take ONLY the token and the hash from this
```
```bash
# on NEW_CP — treat the token and the key as secrets
sudo kubeadm join $VIP:6443 --token <TOKEN> \
  --discovery-token-ca-cert-hash sha256:<HASH> \
  --control-plane --certificate-key <CERT-KEY> \
  --apiserver-advertise-address $NEW_CP_IP
mkdir -p ~/.kube && sudo cp -i /etc/kubernetes/admin.conf ~/.kube/config && sudo chown $(id -u):$(id -g) ~/.kube/config
```
- **Expected:** `[download-certs]`, `[certs]`, `[control-plane]`, `[etcd] Announced new etcd member…`, and finally "**a new control plane instance was created**"
- **Expected noise:** repeated `can only promote a learner member which is in sync with leader` while the new member downloads the DB
- **Wrong:** the output ends with just "This node has joined the cluster", with no `[etcd]` phase. You joined a **worker**. See [rollback.md](rollback.md#joined-as-a-worker-by-mistake).

Verify: `scripts/verify-etcd.sh`. You want 2 members, neither a learner, and the same raft index.

kube-vip on the new node, on standby (it won't take the VIP while the old leader renews the lease):
```bash
# on NEW_CP
envsubst < manifests/kube-vip.yaml.tmpl | sudo tee /etc/kubernetes/manifests/kube-vip.yaml   # with IFACE=$NEW_IFACE
kubectl -n kube-system logs kube-vip-$NEW_CP --tail=5    # "New leader leader=$OLD_CP"
```

Copy any custom node labels from the old node. Check what scheduled onto the new node (Longhorn DaemonSets didn't tolerate the control-plane taint here, which is what you want).

## Step 2 — hand over leadership

```bash
# etcd leader first, so removing the old member doesn't trigger an election
kubectl -n kube-system exec etcd-$OLD_CP -- etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key move-leader <NEW_CP_MEMBER_ID>

# then the VIP: move (don't delete) the old kube-vip manifest
sudo mv /etc/kubernetes/manifests/kube-vip.yaml /root/kube-vip.yaml.retired     # on OLD_CP
sleep 25
kubectl -n kube-system get lease plndr-cp-lock              # holder -> $NEW_CP
ip neigh show $VIP                                           # (from a worker) -> NEW_CP's MAC
```

## Step 3 — retire the old node

```bash
kubectl drain $OLD_CP --ignore-daemonsets --delete-emptydir-data
# CoreDNS tolerates the control-plane taint and may land on NEW_CP: check the overlay from the workers
#   ip route | grep <NEW_CP pod CIDR>; ping <coredns pod IP>
sudo kubeadm reset                                          # on OLD_CP; removes its etcd member
scripts/verify-etcd.sh                                      # on NEW_CP: 1 member, leader
kubectl delete node $OLD_CP
sudo systemctl disable --now kubelet containerd             # on OLD_CP
```
Then comment out the old node's cron jobs, and **never start a kubelet on it again**.

## Step 4 — move the backups, then clean up

- Copy the backup scripts and the object-storage credentials (over SSH, then shred the temporary archive). Replace any hard-coded etcd pod name with `etcd-$(hostname)`.
- NFS backup target: `_netdev,nofail,x-systemd.automount,x-systemd.mount-timeout=30`
- Test-run every script, then install the crontab (check the timezone)
- `etcdctl defrag` the single remaining member (here: 396 MB → 16 MB in 113 ms)
- Delete the bootstrap tokens: `sudo kubeadm token list` / `sudo kubeadm token delete <id>`
- Update dashboards, `/etc/hosts` entries and scripts that still reference the old node
