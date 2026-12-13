#!/usr/bin/env bash
# Read-only health checks for a kubeadm control plane behind a kube-vip VIP.
# Run on a control-plane node (needs kubectl and /etc/kubernetes/pki/ca.crt).
#   VIP=<vip> IFACE=<nic> ./preflight-checks.sh
# Exit code = number of failed checks.
set -uo pipefail

VIP="${VIP:?set VIP, e.g. VIP=192.168.4.99}"
IFACE="${IFACE:-}"
LEASE="${LEASE:-plndr-cp-lock}"
FAILS=0

ok()   { printf '  \033[32mOK\033[0m    %s\n' "$*"; }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$*"; FAILS=$((FAILS+1)); }
warn() { printf '  \033[33mWARN\033[0m  %s\n' "$*"; }
hdr()  { printf '\n== %s\n' "$*"; }

hdr "API through the VIP"
if curl -fsS --max-time 5 --cacert /etc/kubernetes/pki/ca.crt "https://${VIP}:6443/version" >/dev/null 2>&1; then
  ok "https://${VIP}:6443/version (TLS verified against the cluster CA)"
else
  bad "API not reachable or certificate doesn't cover ${VIP}"
fi

hdr "Endpoints point at the VIP"
want="https://${VIP}:6443"
check_ep() {  # name value
  if [[ "$2" == "$want" || "$2" == "${VIP}:6443" ]]; then ok "$1 = $2"; else bad "$1 = ${2:-<empty>} (want $want)"; fi
}
check_ep "kubectl (current context)" "$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
check_ep "kubeadm-config controlPlaneEndpoint" \
  "$(kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' | awk '/controlPlaneEndpoint/{print $2}' | tr -d '"')"
check_ep "kube-public/cluster-info" \
  "$(kubectl -n kube-public get cm cluster-info -o jsonpath='{.data.kubeconfig}' | awk '/server:/{print $2}')"
check_ep "kube-proxy ConfigMap" \
  "$(kubectl -n kube-system get cm kube-proxy -o jsonpath='{.data.kubeconfig\.conf}' | awk '/server:/{print $2}')"
warn "worker kubelet.conf files are on the nodes: sudo grep server /etc/kubernetes/kubelet.conf"

hdr "kube-vip leadership"
holder="$(kubectl -n kube-system get lease "$LEASE" -o jsonpath='{.spec.holderIdentity}' 2>/dev/null)"
if [[ -n "$holder" ]]; then ok "lease $LEASE held by $holder"; else bad "lease $LEASE not found"; fi
if [[ -n "$IFACE" ]]; then
  if ip -4 addr show "$IFACE" | grep -q "inet ${VIP}/"; then on_me=yes; else on_me=no; fi
  if [[ "$holder" == "$(hostname)" && "$on_me" == yes ]]; then ok "VIP is on $IFACE (this node is leader)"
  elif [[ "$holder" != "$(hostname)" && "$on_me" == no ]]; then ok "VIP not on this node (leader is $holder)"
  else bad "VIP placement doesn't match the lease (holder=$holder, on this node=$on_me)"; fi
fi

hdr "Nodes"
notready="$(kubectl get nodes --no-headers | awk '$2 !~ /^Ready/ {print $1"("$2")"}')"
if [[ -z "$notready" ]]; then ok "all nodes Ready"; else bad "not Ready: $notready"; fi
kubectl get nodes -o wide --no-headers | awk '{printf "        %-14s %-28s %s\n",$1,$2,$6}'

hdr "Pod network (flannel routes on this node)"
nodes="$(kubectl get nodes --no-headers | wc -l)"
routes="$(ip route | grep -c 'dev flannel.1' || true)"
if (( routes == nodes - 1 )); then ok "$routes routes via flannel.1 (nodes - 1)"
else bad "$routes routes via flannel.1, expected $((nodes - 1)); fix: restart this node's flannel pod"; fi

hdr "etcd"
pod="etcd-$(hostname)"
if out="$(kubectl -n kube-system exec "$pod" -- etcdctl --endpoints=https://127.0.0.1:2379 \
      --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt \
      --key=/etc/kubernetes/pki/etcd/server.key endpoint health --cluster 2>&1)"; then
  ok "all members healthy"; sed 's/^/        /' <<<"$out"
else
  bad "etcd health check failed"; sed 's/^/        /' <<<"$out"
fi

hdr "Summary"
if (( FAILS == 0 )); then ok "all checks passed"; else bad "$FAILS check(s) failed"; fi
exit "$FAILS"
