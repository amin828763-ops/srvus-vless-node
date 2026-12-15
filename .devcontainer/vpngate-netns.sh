#!/usr/bin/env bash
# Create the isolated network namespace that carries ONLY Xray's outbound.
#
# The Codespace's own traffic -- the srv.us SSH reverse tunnel, the daemon,
# GitHub, SSH -- stays in the host namespace and is never routed through the
# VPN. That is what keeps the control/management plane intact while the proxy
# data plane changes exit.
#
#   host ns  vpngate-h 10.200.0.1/30 <--veth--> vpngate-n 10.200.0.2/30  ns
#                                                        |
#                                                        tun0 (OpenVPN)
#
set -euo pipefail

NS="${VPNGATE_NS:-vpngate}"
HOST_VETH="${VPNGATE_HOST_VETH:-vpngate-h}"
NS_VETH="${VPNGATE_NS_VETH:-vpngate-n}"
HOST_IP="${VPNGATE_HOST_IP:-10.200.0.1}"
NS_IP="${VPNGATE_NS_IP:-10.200.0.2}"
PREFIX="${VPNGATE_PREFIX:-30}"
NET="${VPNGATE_NET:-10.200.0.0/$PREFIX}"
DNS1="${VPNGATE_DNS1:-1.1.1.1}"
DNS2="${VPNGATE_DNS2:-8.8.8.8}"

need_root() {
  if [ "$(id -u)" != "0" ]; then
    echo "vpngate-netns: must run as root" >&2
    exit 1
  fi
}

ensure_tun() {
  if [ ! -c /dev/net/tun ]; then
    mkdir -p /dev/net
    mknod /dev/net/tun c 10 200
    chmod 600 /dev/net/tun
  fi
}

ensure_ns() {
  if ! ip netns exec "$NS" true 2>/dev/null; then
    ip link del "$HOST_VETH" 2>/dev/null || true
    # /run persists across container restarts while the namespace itself does
    # not, leaving a stale netns file that makes `ip netns add` fail.
    ip netns del "$NS" 2>/dev/null || true
    rm -f "/run/netns/$NS" 2>/dev/null || true
    ip netns add "$NS"
  fi
}

ensure_veth() {
  if ! ip link show "$HOST_VETH" >/dev/null 2>&1 \
     || ! ip netns exec "$NS" ip link show "$NS_VETH" >/dev/null 2>&1; then
    ip link del "$HOST_VETH" 2>/dev/null || true
    ip link add "$HOST_VETH" type veth peer name "$NS_VETH"
    ip link set "$NS_VETH" netns "$NS"
  fi
}

egress_if() {
  ip -4 route show default \
    | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit }}'
}

ensure_host_nat() {
  local egress
  egress="$(egress_if)"
  if [ -z "$egress" ]; then
    echo "vpngate-netns: no IPv4 default route on the host" >&2
    return 1
  fi

  sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true

  iptables -C FORWARD -s "$NET" -j ACCEPT 2>/dev/null \
    || iptables -A FORWARD -s "$NET" -j ACCEPT
  iptables -C FORWARD -d "$NET" -j ACCEPT 2>/dev/null \
    || iptables -A FORWARD -d "$NET" -j ACCEPT
  iptables -t nat -C POSTROUTING -s "$NET" -o "$egress" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -s "$NET" -o "$egress" -j MASQUERADE
}

remove_host_nat() {
  local egress
  egress="$(egress_if)"
  iptables -D FORWARD -s "$NET" -j ACCEPT 2>/dev/null || true
  iptables -D FORWARD -d "$NET" -j ACCEPT 2>/dev/null || true
  if [ -n "$egress" ]; then
    iptables -t nat -D POSTROUTING -s "$NET" -o "$egress" -j MASQUERADE 2>/dev/null || true
  fi
}

host_egress() {
  ip -4 route show default | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit }}'
}

# OpenVPN's outer socket originates in the namespace (10.200.0.2). The host must
# forward it to the real egress interface and MASQUERADE it. Only this /30 is
# touched -- the Codespace's own routes and traffic are unaffected.
ensure_nat() {
  local egress
  egress="$(host_egress)"
  if [ -z "$egress" ]; then
    echo "vpngate-netns: no default route; cannot NAT the tunnel" >&2
    return 1
  fi
  sysctl -w net.ipv4.ip_forward=1 >/dev/null

  iptables -t nat -C POSTROUTING -s "$NET" -o "$egress" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -s "$NET" -o "$egress" -j MASQUERADE
  iptables -C FORWARD -s "$NET" -j ACCEPT 2>/dev/null \
    || iptables -A FORWARD -s "$NET" -j ACCEPT
  iptables -C FORWARD -d "$NET" -j ACCEPT 2>/dev/null \
    || iptables -A FORWARD -d "$NET" -j ACCEPT
}

remove_nat() {
  local egress
  egress="$(host_egress 2>/dev/null || true)"
  if [ -n "$egress" ]; then
    iptables -t nat -D POSTROUTING -s "$NET" -o "$egress" -j MASQUERADE 2>/dev/null || true
  fi
  iptables -D FORWARD -s "$NET" -j ACCEPT 2>/dev/null || true
  iptables -D FORWARD -d "$NET" -j ACCEPT 2>/dev/null || true
}

up() {
  need_root
  ensure_tun
  ensure_ns
  ensure_veth

  ip addr replace "$HOST_IP/$PREFIX" dev "$HOST_VETH"
  ip link set "$HOST_VETH" up

  ip netns exec "$NS" ip addr replace "$NS_IP/$PREFIX" dev "$NS_VETH"
  ip netns exec "$NS" ip link set "$NS_VETH" up
  ip netns exec "$NS" ip link set lo up

  # The namespace must resolve through the tunnel, never through the host's
  # Azure resolver (unreachable once the default route is tun0).
  mkdir -p "/etc/netns/$NS"
  if [ ! -s "/etc/netns/$NS/resolv.conf" ]; then
    printf 'nameserver %s\nnameserver %s\n' "$DNS1" "$DNS2" \
      > "/etc/netns/$NS/resolv.conf"
  fi

  ensure_nat
}

down() {
  need_root
  remove_nat
  ip netns del "$NS" 2>/dev/null || true
  ip link del "$HOST_VETH" 2>/dev/null || true
  rm -rf "/etc/netns/$NS"
}

status() {
  echo "namespace: $NS"
  if ip netns exec "$NS" true 2>/dev/null; then
    ip netns exec "$NS" ip -brief addr show
    ip netns exec "$NS" ip route show
  else
    echo "namespace does not exist"
  fi
}

case "${1:-up}" in
  up) up ;;
  down) down ;;
  status) status ;;
  *)
    echo "usage: $0 {up|down|status}" >&2
    exit 2
    ;;
esac
