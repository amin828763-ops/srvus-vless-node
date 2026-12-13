#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE="$(cd "$SCRIPT_DIR/.." && pwd)"
STATE="$WORKSPACE/.node-state"
mkdir -p "$STATE"
chmod 700 "$STATE"

log() { printf '[srvus-node] %s\n' "$*"; }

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

# Xray server config: VLESS over WebSocket. TLS terminates at srv.us.
mkdir -p /usr/local/etc/xray
cat > /usr/local/etc/xray/config.json <<JSON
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
  "outbounds": [{ "tag": "direct", "protocol": "freedom" }]
}
JSON

if ! pgrep -x xray >/dev/null; then
  log 'starting xray'
  setsid nohup xray run -c /usr/local/etc/xray/config.json >>"$STATE/xray.log" 2>&1 </dev/null &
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
