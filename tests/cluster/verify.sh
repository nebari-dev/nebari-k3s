#!/usr/bin/env bash
# Checks a cluster built by the playbook from tests/cluster/inventory/hosts.ini.
#
#   tests/cluster/verify.sh cluster     nodes, pinned identity, kernel settings, labels, pod network, DNS
#   tests/cluster/verify.sh rename      change OS hostnames, restart k3s, expect no new nodes
#   tests/cluster/verify.sh diagnose    dump cluster and k3s service state (for failures)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INV="$HERE/inventory/hosts.ini"
WORK="${WORK:-$HERE/.work}"
KEY="$WORK/id_ed25519"
export KUBECONFIG="$WORK/kubeconfig"
PREFIX="node-role.nebari.io"

section() { awk -v s="[$1]" '$0==s{f=1;next} /^\[/{f=0} f&&NF{print $1}' "$INV"; }
ip_of()   { awk -v h="$1" '$1==h && /ansible_host=/{sub(/.*ansible_host=/,""); print $1; exit}' "$INV"; }
on()      {
  ssh -i "$KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    -o BatchMode=yes "ci@$(ip_of "$1")" "${@:2}"
}
fail()    { echo "FAIL: $*" >&2; exit 1; }
ok()      { echo "ok: $*"; }

mapfile -t SERVERS < <(section master)
mapfile -t AGENTS  < <(section node)
ALL=("${SERVERS[@]}" "${AGENTS[@]}")
EXPECTED="$(printf '%s\n' "${ALL[@]}" | sort | xargs)"

fetch_kubeconfig() {
  local first=${SERVERS[0]}
  on "$first" 'sudo cat /etc/rancher/k3s/k3s.yaml' \
    | sed "s#https://127.0.0.1:6443#https://$(ip_of "$first"):6443#" > "$KUBECONFIG" \
    || fail "could not fetch the kubeconfig from $first"
  chmod 600 "$KUBECONFIG"
}

check_nodes() {
  local actual
  for _ in $(seq 1 60); do
    actual="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | sort | xargs)"
    [ "$actual" = "$EXPECTED" ] && break
    sleep 5
  done
  [ "$actual" = "$EXPECTED" ] || { kubectl get nodes -o wide; fail "node names differ from the inventory: got [$actual] want [$EXPECTED]"; }
  kubectl wait --for=condition=Ready node --all --timeout=300s >/dev/null \
    || { kubectl get nodes -o wide; fail "not all nodes Ready"; }
  ok "${#ALL[@]} nodes Ready, named as in the inventory"
}

check_identity() {
  local h cfg
  for h in "${ALL[@]}"; do
    cfg="$(on "$h" 'sudo cat /etc/rancher/k3s/config.yaml')"
    grep -qx "node-name: $h" <<<"$cfg" || fail "$h: node-name not pinned ($cfg)"
    grep -qx "node-ip: $(ip_of "$h")" <<<"$cfg" || fail "$h: node-ip not pinned ($cfg)"
    [ "$(kubectl get node "$h" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')" = "$(ip_of "$h")" ] \
      || fail "$h: InternalIP is not $(ip_of "$h")"
  done
  ok "node-name and node-ip pinned on every node"
}

check_sysctls() {
  local h
  for h in "${ALL[@]}"; do
    [ "$(on "$h" 'sysctl -n fs.inotify.max_user_instances')" = 1031 ] \
      || fail "$h: node_sysctls value not applied"
    on "$h" 'grep -qx "fs.inotify.max_user_instances = 1031" /etc/sysctl.d/90-nebari-k3s.conf' \
      || fail "$h: node_sysctls value not persisted"
  done
  ok "node_sysctls applied and persisted on every node"
}

check_labels() {
  local g h
  for g in general user worker; do
    for h in $(section "$g"); do
      kubectl get node "$h" --show-labels --no-headers | grep -q "$PREFIX/$g=true" \
        || fail "$h: missing label $PREFIX/$g=true"
    done
  done
  ok "node-group labels match the inventory groups"
}

check_network() {
  kubectl -n kube-system rollout status deploy/coredns --timeout=300s >/dev/null || fail "coredns not ready"
  kubectl apply -f - >/dev/null <<'YAML' || fail "could not create the netcheck workload"
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: netcheck, namespace: default}
spec:
  selector: {matchLabels: {app: netcheck}}
  template:
    metadata: {labels: {app: netcheck}}
    spec:
      tolerations: [{operator: Exists}]
      containers:
        - name: agnhost
          image: registry.k8s.io/e2e-test-images/agnhost:2.47
          args: [netexec, --http-port=8080]
          ports: [{containerPort: 8080}]
---
apiVersion: v1
kind: Service
metadata: {name: netcheck, namespace: default}
spec:
  selector: {app: netcheck}
  ports: [{port: 8080}]
YAML
  kubectl rollout status ds/netcheck --timeout=300s >/dev/null \
    || { kubectl get pods -o wide; fail "netcheck daemonset not ready"; }
  local pods ips p ip n=0
  pods="$(kubectl get pods -l app=netcheck -o jsonpath='{.items[*].metadata.name}')"
  ips="$(kubectl get pods -l app=netcheck -o jsonpath='{.items[*].status.podIP}')"
  [ "$(wc -w <<<"$pods")" = "${#ALL[@]}" ] || fail "expected one netcheck pod per node"
  for p in $pods; do
    for ip in $ips; do
      kubectl exec "$p" -- /agnhost connect "$ip:8080" --timeout=5s || fail "$p cannot reach pod $ip"
      n=$((n + 1))
    done
    kubectl exec "$p" -- /agnhost connect netcheck.default.svc.cluster.local:8080 --timeout=5s \
      || fail "$p cannot resolve or reach the netcheck service"
  done
  ok "pod network: $n pod-to-pod connections across nodes; service DNS works from every node"
}

rename() {
  # The failure this guards against: the OS hostname changes after install and the
  # next k3s start registers the machine as a new node.
  local h
  for h in "${SERVERS[0]}" "${AGENTS[@]}"; do
    on "$h" "sudo hostnamectl set-hostname $h.renamed.example.test" || fail "could not rename $h"
  done
  on "${SERVERS[0]}" 'sudo systemctl restart k3s' || fail "k3s did not restart on ${SERVERS[0]}"
  for h in "${AGENTS[@]}"; do
    on "$h" 'sudo systemctl restart k3s-agent' || fail "k3s-agent did not restart on $h"
  done
  sleep 45
  check_nodes
  ok "hostname change did not register new nodes"
}

diagnose() {
  local h unit
  kubectl get nodes -o wide --show-labels
  kubectl get pods -A -o wide
  kubectl get events -A --sort-by=.lastTimestamp | tail -40
  for h in "${ALL[@]}"; do
    unit=k3s-agent
    printf '%s\n' "${SERVERS[@]}" | grep -qx "$h" && unit=k3s
    echo "=================== $h ($unit)"
    on "$h" "hostname; sudo cat /etc/rancher/k3s/config.yaml; sudo journalctl -u $unit --no-pager -n 80" | cut -c1-300
  done
}

fetch_kubeconfig
case "${1:-cluster}" in
  cluster)  check_nodes; check_identity; check_sysctls; check_labels; check_network ;;
  rename)   rename; check_network ;;
  diagnose) diagnose ;;
  *) echo "usage: $0 cluster|rename|diagnose" >&2; exit 2 ;;
esac
