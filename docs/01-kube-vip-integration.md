# Part 1 — Integrating kube-vip into a running kubeadm cluster

Goal: put a stable API endpoint (a VIP) in front of the only control plane, and move every client onto it, on a live cluster with no downtime.

```bash
export OLD_CP=master-node          # current (only) control plane
export OLD_CP_IP=<old-cp-ip>
export VIP=<free-ip-for-the-api>   # outside DHCP and outside the MetalLB pool
export OLD_IFACE=<old-cp-nic>      # e.g. from: ip -br a | grep $OLD_CP_IP
export KVVERSION=v1.3.2            # kube-vip release
```

Run [`scripts/preflight-checks.sh`](../scripts/preflight-checks.sh) between steps.
Next: [Part 2 — control-plane replacement](02-control-plane-replacement.md).

---

## Step 1 — a stable endpoint (kube-vip on the old node)

Take a backup first (etcd snapshot + PKI).

```bash
# on OLD_CP
ping -c 2 -W 1 $VIP                         # must NOT reply
sudo ctr image pull ghcr.io/kube-vip/kube-vip:$KVVERSION
sudo ctr run --rm --net-host ghcr.io/kube-vip/kube-vip:$KVVERSION vip /kube-vip \
  manifest pod --interface $OLD_IFACE --address $VIP --controlplane --arp --leaderElection \
  | tee /tmp/kube-vip.yaml
grep -E "cp_enable|svc_enable|address|vip_interface" -A1 /tmp/kube-vip.yaml   # cp_enable true, NO svc_enable
sudo cp /tmp/kube-vip.yaml /etc/kubernetes/manifests/kube-vip.yaml
```
Verify from another machine: `ping $VIP`, `ip neigh show $VIP` (the old node's MAC), `curl -k https://$VIP:6443/version`.

kube-vip in ARP mode only **adds the IP**. The apiserver already listens on `*:6443`, so it answers on the VIP automatically. Nothing uses the VIP yet.

## Step 2 — add the VIP to the apiserver certificate and cluster config

```bash
# on OLD_CP
sudo openssl x509 -in /etc/kubernetes/pki/apiserver.crt -noout -ext subjectAltName
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}'
```
Build [`manifests/kubeadm-vip-config.yaml`](../manifests/kubeadm-vip-config.yaml) from **your current** ClusterConfiguration, adding only `controlPlaneEndpoint` and `apiServer.certSANs`. Then:

```bash
sudo mkdir -p /root/apiserver-cert-backup
sudo cp /etc/kubernetes/pki/apiserver.{crt,key} /root/apiserver-cert-backup/
sudo rm /etc/kubernetes/pki/apiserver.{crt,key}
sudo kubeadm init phase certs apiserver --config kubeadm-vip-config.yaml
sudo openssl x509 -in /etc/kubernetes/pki/apiserver.crt -noout -ext subjectAltName   # VIP + all old SANs

# the apiserver hot-reloads its serving cert; check before restarting anything:
echo | openssl s_client -connect $VIP:6443 2>/dev/null | openssl x509 -noout -ext subjectAltName
curl --cacert /etc/kubernetes/pki/ca.crt https://$VIP:6443/version                 # no -k

kubectl -n kube-system get cm kubeadm-config -o yaml > kubeadm-config-backup.yaml
sudo kubeadm init phase upload-config kubeadm --config kubeadm-vip-config.yaml

kubectl -n kube-public get cm cluster-info -o yaml > cluster-info-backup.yaml
kubectl -n kube-public get cm cluster-info -o yaml \
  | sed "s#https://$OLD_CP_IP:6443#https://$VIP:6443#" | kubectl replace -f -
```

## Step 3 — move every client to the VIP

```bash
# what points where today
kubectl -n kube-system get cm kube-proxy -o jsonpath='{.data.kubeconfig\.conf}' | grep server
grep server ~/.kube/config
# on each worker:
sudo grep server /etc/kubernetes/kubelet.conf
```

**Worker kubelets**, one node at a time (start with the least critical one):
```bash
sudo cp /etc/kubernetes/kubelet.conf /etc/kubernetes/kubelet.conf.bak
sudo sed -i "s#https://$OLD_CP_IP:6443#https://$VIP:6443#" /etc/kubernetes/kubelet.conf
sudo systemctl restart kubelet
sudo ss -tnp | grep kubelet | grep 6443                     # ESTAB -> $VIP:6443
sudo journalctl -u kubelet --since "1 min ago" | grep -i -E "x509|unauthorized"   # nothing
```

**kube-proxy:**
```bash
kubectl -n kube-system get cm kube-proxy -o yaml > kube-proxy-cm-backup.yaml
kubectl -n kube-system get cm kube-proxy -o yaml \
  | sed "s#https://$OLD_CP_IP:6443#https://$VIP:6443#" | kubectl replace -f -
kubectl -n kube-system rollout restart ds kube-proxy
```

**Kubeconfigs:** `~/.kube/config` on workstations, CI secrets, tools. Leave the old control plane's own `/etc/kubernetes/*.conf` alone; they're local and retire with it.

In-cluster pods use the `kubernetes` Service (`10.96.0.1`), whose endpoints follow the apiservers automatically. Nothing to change there.

## Step 4 — hunt hidden dependencies

```bash
kubectl get deploy,sts,ds,cronjob -A -o yaml | grep -n -E "$OLD_CP|$OLD_CP_IP"
kubectl get cm -A -o yaml | grep -n -E "$OLD_CP|$OLD_CP_IP"
grep -rn -E "$OLD_CP|$OLD_CP_IP" ~/repos --include="*.y*ml" --include="*.sh" | grep -v /.git/
sudo crontab -l                                   # host jobs on the old node
kubectl describe node $OLD_CP | grep -A3 Taints   # the new node will get the same default taint
```
Things found in this migration:
- **Vault Kubernetes auth** `kubernetes_host` set to the old node's IP. Fixed with `vault write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc` (include any other fields you rely on; the write replaces the config).
- **Host cron backups** on the old node (etcd/PKI, Vault, databases), all using its `/etc/kubernetes/admin.conf`
- **A monitoring dashboard** proxying to the old node's IP
- **Upgrade scripts** with the old hostname hard-coded
