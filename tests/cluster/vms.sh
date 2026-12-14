#!/usr/bin/env bash
# Build (or tear down) a throwaway set of KVM virtual machines on this host and
# write an Ansible inventory for them. Used by CI; also works on any Linux host
# with KVM. Needs root for the bridge, tap devices and qemu.
#
#   SCENARIO=single|ha  OS=ubuntu|rocky  tests/cluster/vms.sh up
#   tests/cluster/vms.sh down
#
# single = 1 server + 1 agent        ha = 3 servers + 1 agent
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="${WORK:-$HERE/.work}"
SCENARIO="${SCENARIO:-single}"
OS="${OS:-ubuntu}"
BRIDGE=br-k3sci
NET=192.168.56
KEY="$WORK/id_ed25519"

case "$OS" in
  ubuntu) IMAGE_URL=https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img ;;
  rocky)  IMAGE_URL=https://dl.rockylinux.org/pub/rocky/9/images/x86_64/Rocky-9-GenericCloud-Base.latest.x86_64.qcow2 ;;
  *) echo "unknown OS: $OS" >&2; exit 2 ;;
esac

# name:last-octet:memory-MB
case "$SCENARIO" in
  single) SERVERS=(ci-server-1:11:3072); AGENTS=(ci-agent-1:21:2560) ;;
  ha)     SERVERS=(ci-server-1:11:3072 ci-server-2:12:2560 ci-server-3:13:2560); AGENTS=(ci-agent-1:21:2048) ;;
  *) echo "unknown SCENARIO: $SCENARIO" >&2; exit 2 ;;
esac

down() {
  local pid tap
  for pid in "$WORK"/*.pid; do
    [ -e "$pid" ] && sudo kill "$(sudo cat "$pid")" 2>/dev/null || true
  done
  for tap in $(ip -o link show | grep -oE 'tapk3s[0-9]+' | sort -u); do sudo ip link del "$tap" || true; done
  sudo ip link del "$BRIDGE" 2>/dev/null || true
  sudo iptables -t nat -D POSTROUTING -s "$NET.0/24" ! -d "$NET.0/24" -j MASQUERADE 2>/dev/null || true
  sudo iptables -D FORWARD -i "$BRIDGE" -j ACCEPT 2>/dev/null || true
  sudo iptables -D FORWARD -o "$BRIDGE" -j ACCEPT 2>/dev/null || true
  sudo rm -rf "$WORK"
}

network_up() {
  sudo ip link add "$BRIDGE" type bridge
  sudo ip addr add "$NET.1/24" dev "$BRIDGE"
  sudo ip link set "$BRIDGE" up
  sudo sysctl -q -w net.ipv4.ip_forward=1
  sudo iptables -t nat -A POSTROUTING -s "$NET.0/24" ! -d "$NET.0/24" -j MASQUERADE
  # Docker sets the FORWARD policy to DROP; let the test network through.
  sudo iptables -I FORWARD -i "$BRIDGE" -j ACCEPT
  sudo iptables -I FORWARD -o "$BRIDGE" -j ACCEPT
}

vm_up() {
  local name=$1 octet=$2 mem=$3 mac tap
  mac=$(printf '52:54:00:00:00:%02x' "$octet")
  tap="tapk3s$octet"

  {
    echo "#cloud-config"
    echo "hostname: $name"
    echo "users:"
    echo "  - name: ci"
    echo "    shell: /bin/bash"
    echo "    sudo: 'ALL=(ALL) NOPASSWD:ALL'"
    echo "    ssh_authorized_keys:"
    echo "      - $(cat "$KEY.pub")"
    if [ "$OS" = rocky ]; then
      # Real RHEL-family servers run firewalld; the cloud image does not ship it.
      echo "packages: [firewalld]"
      echo "runcmd:"
      echo "  - systemctl enable --now firewalld"
    fi
  } > "$WORK/$name.user-data"

  cat > "$WORK/$name.network-config" <<EOF
version: 2
ethernets:
  eth0:
    match: {macaddress: "$mac"}
    set-name: eth0
    addresses: [$NET.$octet/24]
    gateway4: $NET.1
    nameservers: {addresses: [1.1.1.1, 8.8.8.8]}
EOF
  printf 'instance-id: %s\nlocal-hostname: %s\n' "$name" "$name" > "$WORK/$name.meta-data"

  cloud-localds --network-config="$WORK/$name.network-config" \
    "$WORK/$name.seed.img" "$WORK/$name.user-data" "$WORK/$name.meta-data"
  qemu-img create -q -f qcow2 -F qcow2 -b "$WORK/base.img" "$WORK/$name.qcow2" 20G

  sudo ip tuntap add "$tap" mode tap
  sudo ip link set "$tap" master "$BRIDGE" up

  sudo qemu-system-x86_64 -enable-kvm -cpu host -smp 2 -m "$mem" \
    -drive "file=$WORK/$name.qcow2,if=virtio" \
    -drive "file=$WORK/$name.seed.img,if=virtio,format=raw" \
    -netdev "tap,id=n0,ifname=$tap,script=no,downscript=no" \
    -device "virtio-net-pci,netdev=n0,mac=$mac" \
    -display none -serial "file:$WORK/$name.console.log" \
    -daemonize -pidfile "$WORK/$name.pid"
}

wait_ssh() {
  local ip=$1
  for _ in $(seq 1 90); do
    if ssh -i "$KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
         -o ConnectTimeout=3 -o BatchMode=yes -o LogLevel=ERROR "ci@$ip" \
         'cloud-init status --wait >/dev/null 2>&1; true' 2>/dev/null; then
      return 0
    fi
    sleep 5
  done
  echo "timed out waiting for ssh on $ip" >&2
  return 1
}

write_inventory() {
  local inv="$HERE/inventory/hosts.ini" entry name octet
  {
    echo "[master]"
    for entry in "${SERVERS[@]}"; do IFS=: read -r name octet _ <<<"$entry"; echo "$name ansible_host=$NET.$octet"; done
    echo; echo "[node]"
    for entry in "${AGENTS[@]}"; do IFS=: read -r name octet _ <<<"$entry"; echo "$name ansible_host=$NET.$octet"; done
    echo; echo "[k3s_cluster:children]"; echo master; echo node
    # Node-group labels: servers are 'general'; agents are both 'user' and 'worker'.
    echo; echo "[general]"
    for entry in "${SERVERS[@]}"; do echo "${entry%%:*}"; done
    echo; echo "[user]"
    for entry in "${AGENTS[@]}"; do echo "${entry%%:*}"; done
    echo; echo "[worker]"
    for entry in "${AGENTS[@]}"; do echo "${entry%%:*}"; done
    echo; echo "[k3s_cluster:vars]"
    echo "ansible_ssh_private_key_file=$KEY"
  } > "$inv"
  echo "inventory written to $inv"
}

up() {
  [ -e /dev/kvm ] || { echo "/dev/kvm not available on this host" >&2; exit 1; }
  mkdir -p "$WORK"
  [ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -f "$KEY"
  [ -f "$WORK/base.img" ] || curl -fsSL --retry 3 -o "$WORK/base.img" "$IMAGE_URL"
  network_up
  local entry name octet mem
  for entry in "${SERVERS[@]}" "${AGENTS[@]}"; do
    IFS=: read -r name octet mem <<<"$entry"
    vm_up "$name" "$octet" "$mem"
  done
  for entry in "${SERVERS[@]}" "${AGENTS[@]}"; do
    IFS=: read -r name octet _ <<<"$entry"
    wait_ssh "$NET.$octet"
    echo "$name ($NET.$octet) is up"
  done
  write_inventory
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  *) echo "usage: [SCENARIO=single|ha] [OS=ubuntu|rocky] $0 up|down" >&2; exit 2 ;;
esac
