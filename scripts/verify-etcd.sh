#!/usr/bin/env bash
# Show etcd membership, status and health across ALL members, through the local etcd static pod.
# Read-only. Run anywhere kubectl works; defaults to the etcd pod of the current host.
#   ETCD_POD=etcd-master-borg ./verify-etcd.sh
set -euo pipefail

POD="${ETCD_POD:-etcd-$(hostname)}"

etcdctl() {
  kubectl -n kube-system exec "$POD" -- etcdctl \
    --endpoints=https://127.0.0.1:2379 \
    --cacert=/etc/kubernetes/pki/etcd/ca.crt \
    --cert=/etc/kubernetes/pki/etcd/server.crt \
    --key=/etc/kubernetes/pki/etcd/server.key "$@"
}

echo "== etcd via pod: $POD"
echo; echo "== members (IS LEARNER must be false for all)"
etcdctl member list -w table
echo; echo "== status, all members (same RAFT INDEX = in sync; exactly one leader)"
etcdctl endpoint status --cluster -w table
echo; echo "== health, all members"
etcdctl endpoint health --cluster -w table
