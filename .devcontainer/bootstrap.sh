#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE="$(cd "$SCRIPT_DIR/.." && pwd)"
STATE="$WORKSPACE/.node-state"
mkdir -p "$STATE"
chmod 700 "$STATE"

log() { printf '[srvus-node] %s\n' "$*"; }

# Kernel network tuning (best effort; skipped if the container cannot write).
apply_sysctls() {
  sysctl -w net.core.rmem_max=16777216 >/dev/null 2>&1 \
    || mount -o remount,rw /proc/sys >/dev/null 2>&1 \
    || true
  local settings=(
    "net.core.rmem_max=16777216"
    "net.core.wmem_max=16777216"
    "net.core.rmem_default=1048576"
    "net.core.wmem_default=1048576"
    "net.ipv4.tcp_rmem=4096 1048576 16777216"
    "net.ipv4.tcp_wmem=4096 1048576 16777216"
    "net.ipv4.tcp_max_syn_backlog=8192"
    "net.core.somaxconn=8192"
    "net.core.netdev_max_backlog=4096"
    "net.ipv4.tcp_mtu_probing=1"
    "net.ipv4.tcp_slow_start_after_idle=0"
    "net.ipv4.tcp_tw_reuse=1"
    "net.ipv4.ip_local_port_range=10240 65535"
    "net.ipv4.tcp_congestion_control=cubic"
    "net.core.default_qdisc=fq_codel"
  )
  for kv in "${settings[@]}"; do
    sysctl -w "$kv" >/dev/null 2>&1 || true
  done
}
apply_sysctls

# SSH key: srv.us derives the stable public hostname from it.
if [ ! -f "$HOME/.ssh/id_ed25519" ]; then
  mkdir -p "$HOME/.ssh"
  chmod 700 "$HOME/.ssh"
  ssh-keygen -t ed25519 -N '' -q -f "$HOME/.ssh/id_ed25519"
fi

# Persistent node credentials.
if [ ! -s "$STATE/uuid" ]; then
  cat /proc/sys/kernel/random/uuid > "$STATE/uuid"
fi
if [ ! -s "$STATE/wspath" ]; then
  printf '/xr-%s\n' "$(od -An -tx1 -N10 /dev/urandom | tr -d ' \n')" > "$STATE/wspath"
fi
UUID="$(cat "$STATE/uuid")"
WSPATH="$(cat "$STATE/wspath")"

# VPN Gate egress (second hop). The supervisor owns the vpngate namespace;
# only Xray's outbound goes through it. The host namespace -- and therefore the
# srv.us reverse tunnel below -- keeps its normal routes.
mkdir -p "$STATE/vpngate"
chmod 700 "$STATE/vpngate"
if ! pgrep -f "$SCRIPT_DIR/vpngate-supervisor.sh" >/dev/null; then
  log 'starting VPN Gate supervisor'
  setsid nohup bash "$SCRIPT_DIR/vpngate-supervisor.sh" \
    >>"$STATE/vpngate-supervisor.log" 2>&1 </dev/null &
fi

# Xray server config: VLESS over WebSocket, egress through the vpngate SOCKS.
# TLS terminates at srv.us; Xray hands every destination (domain or IP) to
# microsocks inside the namespace, where the VPN Gate tunnel is the only route.
mkdir -p /usr/local/etc/xray
XRAY_CFG=/usr/local/etc/xray/config.json
TMP_CFG="$(mktemp)"
cat > "$TMP_CFG" <<JSON
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "vless-ws-in",
      "listen": "127.0.0.1",
      "port": 10000,
      "protocol": "vless",
      "settings": {
        "clients": [{ "id": "$UUID" }],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": { "path": "$WSPATH" }
      }
    }
  ],
  "outbounds": [
    {
      "tag": "vpngate-out",
      "protocol": "socks",
      "settings": {
        "servers": [{ "address": "10.200.0.2", "port": 1080 }]
      }
    }
  ]
}
JSON

if ! cmp -s "$TMP_CFG" "$XRAY_CFG"; then
  install -m 0644 "$TMP_CFG" "$XRAY_CFG"
  if pgrep -x xray >/dev/null; then
    log 'xray config changed; restarting xray'
    pkill -x xray 2>/dev/null || true
    sleep 1
  fi
fi
rm -f "$TMP_CFG"

if ! pgrep -x xray >/dev/null; then
  log 'starting xray'
  setsid nohup xray run -c "$XRAY_CFG" >>"$STATE/xray.log" 2>&1 </dev/null &
fi

# srv.us reverse tunnel: public HTTPS -> SSH tunnel -> local Xray WebSocket.
cat > "$STATE/srvus-tunnel.sh" <<'SH'
#!/bin/bash
exec 9>/tmp/srvus-tunnel.lock
flock -n 9 || exit 0
while :; do
  ssh -T -o StrictHostKeyChecking=accept-new \
    -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
    -o ExitOnForwardFailure=yes \
    -R 1:localhost:10000 srv.us
  sleep 3
done
SH
chmod +x "$STATE/srvus-tunnel.sh"
if ! pgrep -f "$STATE/srvus-tunnel.sh" >/dev/null; then
  log 'starting srv.us tunnel'
  setsid nohup "$STATE/srvus-tunnel.sh" >>"$STATE/srvus.log" 2>&1 </dev/null &
fi

# Keepalive supervisor (restarts services, refreshes the link file).
if ! pgrep -f "$SCRIPT_DIR/supervisor.sh" >/dev/null; then
  setsid nohup bash "$SCRIPT_DIR/supervisor.sh" >>"$STATE/supervisor.log" 2>&1 </dev/null &
fi

# Wait for the public URL and write the import link.
URL=''
for _ in $(seq 1 30); do
  URL="$(grep -Eo 'https://[a-z0-9]+\.srv\.us' "$STATE/srvus.log" 2>/dev/null | tail -n1 || true)"
  [ -n "$URL" ] && break
  sleep 1
done
if [ -z "$URL" ]; then
  log 'srv.us URL not ready yet; the supervisor will retry'
  exit 0
fi
HOST="${URL#https://}"
HOST="${HOST%/}"
LINK="vless://${UUID}@${HOST}:443?encryption=none&security=tls&sni=${HOST}&alpn=http%2F1.1&fp=chrome&type=ws&host=${HOST}&path=%2F${WSPATH#/}#srv.us"
printf '%s\n' "$LINK" > "$WORKSPACE/VLESS-LINK.txt"
log "node ready: https://${HOST}"
log "link: $LINK"
