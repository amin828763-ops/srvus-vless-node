#!/usr/bin/env bash
# =============================================================================
# bootstrap.sh -- idempotent bring-up for the dual-egress srv.us VLESS node.
#
# One Codespace, one srv.us reverse tunnel, two simultaneously active nodes:
#
#   /xr-direct-...       -> Xray inbound "vless-direct-in"      -> freedom
#   /xr-residential-...  -> Xray inbound "vless-residential-in" -> socks
#                                                                 10.200.0.2:1080
#                                                                    (vpngate ns)
#
# Both WebSocket paths share the same public srv.us hostname. nginx demuxes
# the paths onto two local Xray inbounds; Xray routing maps each inbound tag to
# its own outbound. The srv.us SSH tunnel, sshd, nginx and the direct outbound
# all stay in the host namespace, so a VPN Gate failure can never take them
# down. The residential outbound fails closed: if no tunnel is up, the socks
# server inside the namespace is unreachable and requests fail instead of
# leaking around the VPN.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE="$(cd "$SCRIPT_DIR/.." && pwd)"
STATE="$WORKSPACE/.node-state"
mkdir -p "$STATE"
chmod 700 "$STATE"

XRAY_CFG=/usr/local/etc/xray/config.json
XRAY_DIRECT_PORT="${XRAY_DIRECT_PORT:-10000}"
XRAY_RESIDENTIAL_PORT="${XRAY_RESIDENTIAL_PORT:-10001}"
SOCKS_HOST="${VPNGATE_NS_IP:-10.200.0.2}"
SOCKS_PORT="${VPNGATE_SOCKS_PORT:-1080}"
PUBLIC_PORT="${SRVUS_PUBLIC_PORT:-80}"
SRVUS_KEY="${SRVUS_SSH_KEY:-$STATE/id_ed25519_srvus}"
NGINX_SNIPPET=/etc/nginx/snippets/srvus-vless.conf

log() { printf '[srvus-node] %s\n' "$*"; }

# -----------------------------------------------------------------------------
# Kernel network tuning (best effort; skipped if the container cannot write).
# -----------------------------------------------------------------------------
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

# -----------------------------------------------------------------------------
# Dedicated SSH key for the srv.us tunnel. srv.us derives the stable public
# hostname from the key, so it lives in the gitignored state directory and is
# created once per Codespace.
# -----------------------------------------------------------------------------
if [ ! -f "$SRVUS_KEY" ]; then
  mkdir -p "$(dirname "$SRVUS_KEY")"
  chmod 700 "$(dirname "$SRVUS_KEY")"
  ssh-keygen -t ed25519 -N '' -q -f "$SRVUS_KEY"
fi

# -----------------------------------------------------------------------------
# Persistent per-node credentials and WebSocket paths.
# -----------------------------------------------------------------------------
ensure_uuid() {
  local file="$1"
  if [ ! -s "$file" ]; then
    cat /proc/sys/kernel/random/uuid > "$file"
  fi
}

ensure_path() {
  local file="$1" prefix="$2"
  if [ ! -s "$file" ]; then
    printf '/%s-%s\n' "$prefix" \
      "$(od -An -tx1 -N10 /dev/urandom | tr -d ' \n')" > "$file"
  fi
}

ensure_uuid "$STATE/uuid-direct"
ensure_uuid "$STATE/uuid-residential"
ensure_path "$STATE/wspath-direct" xr-direct
ensure_path "$STATE/wspath-residential" xr-residential

UUID_DIRECT="$(cat "$STATE/uuid-direct")"
UUID_RESIDENTIAL="$(cat "$STATE/uuid-residential")"
WSPATH_DIRECT="$(cat "$STATE/wspath-direct")"
WSPATH_RESIDENTIAL="$(cat "$STATE/wspath-residential")"

# -----------------------------------------------------------------------------
# VPN Gate supervisor: owns the namespace, OpenVPN and the UDP-capable SOCKS
# server inside 10.200.0.2. It never touches host routing.
# -----------------------------------------------------------------------------
mkdir -p "$STATE/vpngate"
chmod 700 "$STATE/vpngate"
# The lock, not a process-name match, is the source of truth: a supervisor that
# is starting or shutting down still owns it, and a stale name match cannot
# block a restart.
if flock -n /tmp/vpngate-supervisor.lock true 2>/dev/null; then
  log 'starting VPN Gate supervisor'
  setsid nohup bash "$SCRIPT_DIR/vpngate-supervisor.sh" \
    >>"$STATE/vpngate-supervisor.log" 2>&1 </dev/null &
fi

# -----------------------------------------------------------------------------
# Xray: one process, two WebSocket inbounds, two outbounds, explicit routing.
# -----------------------------------------------------------------------------
mkdir -p /usr/local/etc/xray
TMP_CFG="$(mktemp --suffix=.json)"
cat > "$TMP_CFG" <<JSON
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "vless-direct-in",
      "listen": "127.0.0.1",
      "port": $XRAY_DIRECT_PORT,
      "protocol": "vless",
      "settings": {
        "clients": [{ "id": "$UUID_DIRECT" }],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": { "path": "$WSPATH_DIRECT" }
      }
    },
    {
      "tag": "vless-residential-in",
      "listen": "127.0.0.1",
      "port": $XRAY_RESIDENTIAL_PORT,
      "protocol": "vless",
      "settings": {
        "clients": [{ "id": "$UUID_RESIDENTIAL" }],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": { "path": "$WSPATH_RESIDENTIAL" }
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom"
    },
    {
      "tag": "residential",
      "protocol": "socks",
      "settings": {
        "servers": [{ "address": "$SOCKS_HOST", "port": $SOCKS_PORT }]
      }
    }
  ],
  "routing": {
    "rules": [
      {
        "type": "field",
        "inboundTag": ["vless-direct-in"],
        "outboundTag": "direct"
      },
      {
        "type": "field",
        "inboundTag": ["vless-residential-in"],
        "outboundTag": "residential"
      }
    ]
  }
}
JSON

if ! XRAY_TEST="$(xray run -test -c "$TMP_CFG" 2>&1)"; then
  log 'ERROR: generated xray config failed validation'
  printf '%s\n' "$XRAY_TEST" >&2
  rm -f "$TMP_CFG"
  exit 1
fi

if ! cmp -s "$TMP_CFG" "$XRAY_CFG"; then
  install -m 0644 "$TMP_CFG" "$XRAY_CFG"
  if pgrep -f "xray run -c $XRAY_CFG" >/dev/null; then
    log 'xray config changed; restarting xray'
    pkill -f "xray run -c $XRAY_CFG" 2>/dev/null || true
    sleep 1
  fi
fi
rm -f "$TMP_CFG"

if ! pgrep -f "xray run -c $XRAY_CFG" >/dev/null; then
  log 'starting xray'
  setsid nohup xray run -c "$XRAY_CFG" >>"$STATE/xray.log" 2>&1 </dev/null &
fi

# -----------------------------------------------------------------------------
# nginx: path demultiplexer for the single public srv.us endpoint.
# The two exact WebSocket locations are written to a snippet that is included
# inside the packaged default server, so unrelated vhosts keep working.
# -----------------------------------------------------------------------------
ensure_nginx() {
  if ! command -v nginx >/dev/null 2>&1; then
    # An existing Codespace built before nginx was added to the image can be
    # upgraded in place; new builds already include it.
    log 'nginx missing; attempting install'
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y --no-install-recommends nginx >/dev/null 2>&1 || true
  fi
  if ! command -v nginx >/dev/null 2>&1; then
    log 'WARN: nginx is not installed; the two paths cannot share one tunnel'
    return 1
  fi

  local tmp reload=0 loc port
  mkdir -p "$(dirname "$NGINX_SNIPPET")"
  tmp="$(mktemp)"
  for spec in \
    "$WSPATH_DIRECT:$XRAY_DIRECT_PORT" \
    "$WSPATH_RESIDENTIAL:$XRAY_RESIDENTIAL_PORT"; do
    loc="${spec%%:*}"
    port="${spec##*:}"
    cat >> "$tmp" <<EOF
location = $loc {
    proxy_pass http://127.0.0.1:$port;
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_buffering off;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
}

EOF
  done

  if ! cmp -s "$tmp" "$NGINX_SNIPPET" 2>/dev/null; then
    install -m 0644 "$tmp" "$NGINX_SNIPPET"
    reload=1
  fi
  rm -f "$tmp"

  # Include the snippet in the default server exactly once.
  local site=/etc/nginx/sites-available/default
  if [ -f "$site" ] && ! grep -q 'srvus-vless-generated' "$site"; then
    python3 - "$site" <<'PY'
import sys

path = sys.argv[1]
with open(path, encoding="utf-8") as fh:
    text = fh.read()
if "srvus-vless-generated" not in text:
    lines = text.splitlines(keepends=True)
    out = []
    done = False
    for line in lines:
        out.append(line)
        if not done and line.strip() == "server {":
            out.append("    # srvus-vless-generated\n")
            out.append("    include /etc/nginx/snippets/srvus-vless.conf;\n")
            done = True
    with open(path, "w", encoding="utf-8") as fh:
        fh.write("".join(out))
PY
    reload=1
  fi

  if ! nginx -t >/dev/null 2>&1; then
    log 'ERROR: nginx configuration test failed'
    nginx -t || true
    return 1
  fi

  if pgrep -x nginx >/dev/null 2>&1; then
    if [ "$reload" -eq 1 ]; then
      log 'reloading nginx with the new node routes'
      nginx -s reload 2>/dev/null || true
    fi
  else
    log 'starting nginx'
    nginx 2>/dev/null || true
  fi
  return 0
}
ensure_nginx || true

# -----------------------------------------------------------------------------
# srv.us reverse tunnel: public HTTPS -> SSH tunnel -> nginx -> Xray WS paths.
# -----------------------------------------------------------------------------
cat > "$STATE/srvus-tunnel.sh" <<SH
#!/bin/bash
exec 9>/run/srvus-vless-tunnel.lock
flock -n 9 || exit 0
while :; do
  ssh -T -i "$SRVUS_KEY" -o IdentitiesOnly=yes \\
    -o StrictHostKeyChecking=accept-new \\
    -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \\
    -o ExitOnForwardFailure=yes \\
    -R 1:localhost:$PUBLIC_PORT srv.us
  sleep 3
done
SH
chmod +x "$STATE/srvus-tunnel.sh"
if ! pgrep -f "$STATE/srvus-tunnel.sh" >/dev/null; then
  log 'starting srv.us tunnel'
  setsid nohup "$STATE/srvus-tunnel.sh" >>"$STATE/srvus.log" 2>&1 </dev/null &
fi

# Keepalive supervisor (restarts services, refreshes the link file, probes the
# public endpoint). Same lock-based check as the VPN Gate supervisor.
if flock -n /tmp/srvus-supervisor.lock true 2>/dev/null; then
  setsid nohup bash "$SCRIPT_DIR/supervisor.sh" >>"$STATE/supervisor.log" 2>&1 </dev/null &
fi

# -----------------------------------------------------------------------------
# Wait for the public URL and write both import links.
# -----------------------------------------------------------------------------
HOST=''
for _ in $(seq 1 30); do
  URL="$(grep -Eo 'https://[a-z0-9]+\.srv\.us' "$STATE/srvus.log" 2>/dev/null | tail -n1 || true)"
  if [ -n "$URL" ]; then
    HOST="${URL#https://}"
    HOST="${HOST%/}"
    break
  fi
  sleep 1
done

if [ -z "$HOST" ]; then
  log 'srv.us URL not ready yet; the supervisor will retry'
  exit 0
fi

make_link() {
  local uuid="$1" path="$2" tag="$3"
  printf 'vless://%s@%s:443?encryption=none&security=tls&sni=%s&alpn=http%%2F1.1&fp=chrome&type=ws&host=%s&path=%%2F%s#%s' \
    "$uuid" "$HOST" "$HOST" "$HOST" "${path#/}" "$tag"
}

LINK_DIRECT="$(make_link "$UUID_DIRECT" "$WSPATH_DIRECT" Codespace-Direct)"
LINK_RESIDENTIAL="$(make_link "$UUID_RESIDENTIAL" "$WSPATH_RESIDENTIAL" Codespace-Residential)"

umask 077
TMP_LINK="$(mktemp "$STATE/VLESS-LINK.txt.XXXXXX")"
{
  printf '# Codespace-Direct - datacenter egress (Xray freedom outbound)\n'
  printf '%s\n\n' "$LINK_DIRECT"
  printf '# Codespace-Residential - VPN Gate egress (vpngate namespace SOCKS)\n'
  printf '%s\n' "$LINK_RESIDENTIAL"
} > "$TMP_LINK"
mv -f "$TMP_LINK" "$WORKSPACE/VLESS-LINK.txt"

log "node ready: https://${HOST}"
log "direct link:      $LINK_DIRECT"
log "residential link: $LINK_RESIDENTIAL"
