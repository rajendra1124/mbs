#!/bin/bash
set -euo pipefail

# Host-side helper for UE internet access.
# Run this on the system that owns the external uplink.
# It enables IPv4 forwarding and adds NAT/forward rules for the UE PDU subnet.

ACTION="${1:-start}"
UE_SUBNET="${UE_SUBNET:-10.45.0.0/16}"
WAN_IFACE="${WAN_IFACE:-}"
UPF_NEXTHOP="${UPF_NEXTHOP:-10.33.33.3}"
CORE_IFACE="${CORE_IFACE:-br-5g-mag}"

detect_wan_iface() {
  if [ -n "${WAN_IFACE}" ]; then
    printf '%s\n' "${WAN_IFACE}"
    return 0
  fi

  ip route show default 2>/dev/null | awk 'NR==1 {print $5}'
}

ensure_rule() {
  local table="$1"
  shift

  if ! iptables -t "${table}" -C "$@" 2>/dev/null; then
    iptables -t "${table}" -A "$@"
  fi
}

delete_rule() {
  local table="$1"
  shift

  while iptables -t "${table}" -C "$@" 2>/dev/null; do
    iptables -t "${table}" -D "$@"
  done
}

start_forwarding() {
  local wan
  wan="$(detect_wan_iface)"
  if [ -z "${wan}" ]; then
    echo "Could not detect the default WAN interface. Set WAN_IFACE explicitly." >&2
    exit 1
  fi

  sysctl -w net.ipv4.ip_forward=1 >/dev/null
  ip route replace "${UE_SUBNET}" via "${UPF_NEXTHOP}" dev "${CORE_IFACE}"

  ensure_rule nat POSTROUTING -s "${UE_SUBNET}" -o "${wan}" -j MASQUERADE
  ensure_rule filter FORWARD -s "${UE_SUBNET}" -o "${wan}" -j ACCEPT
  ensure_rule filter FORWARD -d "${UE_SUBNET}" -i "${wan}" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

  echo "Enabled IPv4 forwarding for ${UE_SUBNET} via ${wan}"
}

stop_forwarding() {
  local wan
  wan="$(detect_wan_iface || true)"

  if [ -n "${wan}" ]; then
    ip route del "${UE_SUBNET}" via "${UPF_NEXTHOP}" dev "${CORE_IFACE}" 2>/dev/null || true
    delete_rule nat POSTROUTING -s "${UE_SUBNET}" -o "${wan}" -j MASQUERADE
    delete_rule filter FORWARD -s "${UE_SUBNET}" -o "${wan}" -j ACCEPT
    delete_rule filter FORWARD -d "${UE_SUBNET}" -i "${wan}" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    echo "Removed forwarding rules for ${UE_SUBNET} via ${wan}"
  else
    echo "Default WAN interface not found; no iptables rules removed." >&2
  fi
}

status_forwarding() {
  local wan
  wan="$(detect_wan_iface || true)"

  echo "net.ipv4.ip_forward=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo unknown)"
  echo "UE_SUBNET=${UE_SUBNET}"
  echo "UPF_NEXTHOP=${UPF_NEXTHOP}"
  echo "CORE_IFACE=${CORE_IFACE}"
  echo "WAN_IFACE=${wan:-unknown}"
  echo "UE route:"
  ip route show "${UE_SUBNET}" || true
  if [ -n "${wan}" ]; then
    echo "NAT rule:"
    iptables -t nat -S POSTROUTING | grep -F -- "-s ${UE_SUBNET}" || true
    echo "Forward rules:"
    iptables -S FORWARD | grep -F -- "${UE_SUBNET}" || true
  fi
}

case "${ACTION}" in
  start)
    start_forwarding
    ;;
  stop)
    stop_forwarding
    ;;
  status)
    status_forwarding
    ;;
  *)
    echo "Usage: $0 [start|stop|status]" >&2
    exit 1
    ;;
esac
