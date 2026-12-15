#!/usr/bin/env bash
# Keep exactly one healthy VPN Gate tunnel inside the isolated vpngate
# namespace, and switch volunteer servers when the current one dies.
#
# What this touches:
#   * vpngate namespace / veth / UDP-capable SOCKS server / OpenVPN
#   * .node-state/vpngate/*
# What it never touches:
#   * host routing, the srv.us SSH reverse tunnel, sshd, or any other Codespace
#     traffic -- those stay in the host namespace.
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE="$(cd "$SCRIPT_DIR/.." && pwd)"

STATE_DIR="${VPNGATE_STATE:-$WORKSPACE/.node-state/vpngate}"
NS="${VPNGATE_NS:-vpngate}"
NS_VETH="${VPNGATE_NS_VETH:-$NS-n}"
HOST_IP="${VPNGATE_HOST_IP:-10.200.0.1}"
NS_IP="${VPNGATE_NS_IP:-10.200.0.2}"
SOCKS_PORT="${VPNGATE_SOCKS_PORT:-1080}"
COUNTRIES="${VPNGATE_COUNTRIES:-JP,US}"
HEALTH_TARGETS="${VPNGATE_HEALTH_TARGETS:-1.1.1.1:443 8.8.8.8:443}"
CHECK_EVERY="${VPNGATE_CHECK_EVERY:-20}"
FAIL_THRESHOLD="${VPNGATE_FAIL_THRESHOLD:-2}"
MAX_BANNED="${VPNGATE_MAX_BANNED:-8}"
START_TIMEOUT="${VPNGATE_START_TIMEOUT:-60}"
STATUS_EVERY_TICKS="${VPNGATE_STATUS_EVERY_TICKS:-15}"

PIDFILE="$STATE_DIR/openvpn.pid"
OVPN="$STATE_DIR/current.ovpn"
META="$STATE_DIR/current.json"
BANFILE="$STATE_DIR/banned-ips"
STATUS="$STATE_DIR/status.json"
SOCKS_CFG="$STATE_DIR/netns-socks.json"
SOCKS_LOG="$STATE_DIR/netns-socks.log"

log() { printf '[vpngate %s] %s\n' "$(date +%H:%M:%S)" "$*"; }

meta_field() {
  python3 -c 'import json,sys
try:
    print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))
except Exception:
    pass' "$META" "$1" 2>/dev/null
}

valid_json() {
  printf '%s' "$1" | python3 -c 'import json,sys; json.load(sys.stdin)' >/dev/null 2>&1
}

# Send one real DNS query over UDP inside the namespace. This proves the exit
# path carries UDP, not just TCP. The query uses 1.1.1.1 directly (not the
# resolver) so a cached local answer cannot mask a broken tunnel.
dns_udp_ok() {
  ip netns exec "$NS" timeout 8 python3 - <<'PY' >/dev/null 2>&1
import random
import socket
import struct
import sys

tid = random.getrandbits(16)
query = struct.pack("!HHHHHH", tid, 0x0100, 1, 0, 0, 0)
for label in "example.com".split("."):
    query += bytes([len(label)]) + label.encode()
query += b"\x00" + struct.pack("!HH", 1, 1)

sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.settimeout(5)
try:
    sock.sendto(query, ("1.1.1.1", 53))
    reply, _ = sock.recvfrom(2048)
except OSError:
    sys.exit(1)
sys.exit(0 if len(reply) > 12 and reply[:2] == query[:2] else 1)
PY
}

kill_stray_openvpn() {
  local p
  for p in $(ip netns pids "$NS" 2>/dev/null); do
    [ "$(ps -p "$p" -o comm= 2>/dev/null)" = "openvpn" ] || continue
    kill "$p" 2>/dev/null || true
  done
}

clean_tuns() {
  local tun
  for tun in $(ip netns exec "$NS" ip -o link show 2>/dev/null \
      | awk -F': ' '{print $2}' | grep -E '^tun[0-9]+$'); do
    ip netns exec "$NS" ip link del "$tun" 2>/dev/null || true
  done
}

# The SOCKS server inside the namespace is Xray (not microsocks) because it
# accepts UDP ASSOCIATE. That is what lets the residential node carry DNS over
# UDP; microsocks only speaks TCP. UDP egress still only leaves through tun0.
write_socks_cfg() {
  cat > "$SOCKS_CFG.tmp" <<JSON
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "socks-in",
      "listen": "$NS_IP",
      "port": $SOCKS_PORT,
      "protocol": "socks",
      "settings": { "auth": "noauth", "udp": true }
    }
  ],
  "outbounds": [
    {
      "tag": "freedom-out",
      "protocol": "freedom",
      "settings": {},
      "streamSettings": {
        "sockopt": { "domainStrategy": "UseIPv4" }
      }
    }
  ]
}
JSON
  if cmp -s "$SOCKS_CFG.tmp" "$SOCKS_CFG" 2>/dev/null; then
    rm -f "$SOCKS_CFG.tmp"
    return 1
  fi
  install -m 0600 "$SOCKS_CFG.tmp" "$SOCKS_CFG"
  rm -f "$SOCKS_CFG.tmp"
  return 0
}

socks_alive() {
  pgrep -f "xray run -c $SOCKS_CFG" >/dev/null 2>&1
}

socks_port_open() {
  timeout 1 bash -c "exec 3<>/dev/tcp/$NS_IP/$SOCKS_PORT" 2>/dev/null
}

ensure_stack() {
  if ! bash "$SCRIPT_DIR/vpngate-netns.sh" up; then
    log "could not set up the vpngate namespace"
    return 1
  fi

  # With no tracked, live OpenVPN, any tun device in our namespace is a
  # leftover from a crash or a manual test. Remove it so the next tunnel
  # gets a clean device (and the health check cannot see a stale tun).
  if ! ovpn_alive; then
    kill_stray_openvpn
    clean_tuns
  fi

  # Upgrade path: an old deployment may still hold the SOCKS port with a
  # TCP-only microsocks. Replace it with the UDP-capable Xray listener.
  if pgrep -f "microsocks .*-i $NS_IP" >/dev/null 2>&1; then
    log "stopping legacy microsocks; the UDP-capable SOCKS replaces it"
    pkill -f "microsocks .*-i $NS_IP" 2>/dev/null || true
    sleep 1
  fi

  if write_socks_cfg && socks_alive; then
    log "namespace SOCKS config changed; restarting it"
    pkill -f "xray run -c $SOCKS_CFG" 2>/dev/null || true
    sleep 1
  fi

  # A SOCKS process left over from a previous namespace still matches pgrep but
  # is unreachable from the current one. Restart it in the live namespace.
  if socks_alive && ! socks_port_open; then
    log "SOCKS process is not reachable on $NS_IP:$SOCKS_PORT; restarting it"
    pkill -f "xray run -c $SOCKS_CFG" 2>/dev/null || true
    local _
    for _ in $(seq 1 10); do
      socks_alive || break
      sleep 0.5
    done
  fi

  if ! socks_alive; then
    log "starting UDP-capable SOCKS on $NS_IP:$SOCKS_PORT"
    ip netns exec "$NS" setsid nohup xray run -c "$SOCKS_CFG" \
      >>"$SOCKS_LOG" 2>&1 </dev/null 9>&- &
    local _
    for _ in $(seq 1 10); do
      timeout 1 bash -c "exec 3<>/dev/tcp/$NS_IP/$SOCKS_PORT" 2>/dev/null \
        && break
      sleep 0.5
    done
  fi

  if ! socks_alive; then
    log "namespace SOCKS server is not running"
    return 1
  fi
  return 0
}

ovpn_pid() { cat "$PIDFILE" 2>/dev/null || true; }

ovpn_alive() {
  local pid comm
  pid="$(ovpn_pid)"
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  comm="$(ps -p "$pid" -o comm= 2>/dev/null || true)"
  [ "$comm" = "openvpn" ]
}

vpn_healthy() {
  local dev
  dev="$(ip netns exec "$NS" ip route show 2>/dev/null \
    | awk '$1 == "0.0.0.0/1" { for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit } }')"
  [ -n "$dev" ] || return 1
  ip netns exec "$NS" ip link show "$dev" >/dev/null 2>&1 || return 1

  # The SOCKS port on the host side of the veth must accept connections.
  timeout 4 bash -c "exec 3<>/dev/tcp/$NS_IP/$SOCKS_PORT" 2>/dev/null || return 1

  local target host port
  for target in $HEALTH_TARGETS; do
    host="${target%:*}"
    port="${target##*:}"
    if ip netns exec "$NS" timeout 6 bash -c "exec 3<>/dev/tcp/$host/$port" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

stop_vpn() {
  local pid
  pid="$(ovpn_pid)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 1 20); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.5
    done
    kill -9 "$pid" 2>/dev/null || true
  fi
  rm -f "$PIDFILE"
  kill_stray_openvpn
  clean_tuns
}

write_status() {
  local exit_json='null' refreshed_at dns_ok=false
  exit_json="$(curl -fsS -m 15 --socks5-hostname "$NS_IP:$SOCKS_PORT" \
    https://ipinfo.io/json 2>/dev/null || true)"
  [ -n "$exit_json" ] || exit_json='null'
  valid_json "$exit_json" || exit_json='null'
  if dns_udp_ok; then
    dns_ok=true
  fi
  refreshed_at="$(date +%s)"

  {
    printf '{\n  "updated": %s,\n  "socks": "%s:%s",\n  "dns_udp": %s,\n  "server": ' \
      "$refreshed_at" "$NS_IP" "$SOCKS_PORT" "$dns_ok"
    if [ -s "$META" ]; then tr -d '\n' < "$META"; else printf 'null'; fi
    printf ',\n  "exit": %s\n}\n' "$exit_json"
  } > "$STATUS.tmp" 2>/dev/null && mv -f "$STATUS.tmp" "$STATUS" 2>/dev/null || true
}

start_vpn() {
  local server_ip
  server_ip="$(meta_field ip)"
  if [ -z "$server_ip" ]; then
    log "selected profile has no server IP; cannot start"
    return 1
  fi

  # The namespace deliberately has no default route yet, so OpenVPN cannot
  # discover a gateway for the volunteer server. Install the host route it
  # needs first: the only thing reachable before the tunnel is up is the VPN
  # server itself (fail-closed -- no direct internet fallback).
  if ! ip netns exec "$NS" ip route replace "$server_ip/32" \
        via "$HOST_IP" dev "$NS_VETH"; then
    log "could not add route to the VPN server ($server_ip)"
    return 1
  fi

  log "starting OpenVPN with the selected profile"
  ip netns exec "$NS" openvpn \
    --config "$OVPN" \
    --daemon \
    --writepid "$PIDFILE" \
    --log "$STATE_DIR/openvpn.log" \
    --auth-nocache \
    --redirect-gateway def1 \
    --ping 10 --ping-restart 45 9>&-

  local waited
  for waited in $(seq 1 "$START_TIMEOUT"); do
    if ! ovpn_alive; then
      log "OpenVPN exited during startup (see $STATE_DIR/openvpn.log)"
      return 1
    fi
    if vpn_healthy; then
      log "tunnel is healthy after ${waited}s"
      write_status
      return 0
    fi
    sleep 1
  done

  log "tunnel did not become healthy within ${START_TIMEOUT}s"
  return 1
}

select_and_start() {
  stop_vpn

  local old_ip=""
  old_ip="$(meta_field ip)"
  if [ -n "$old_ip" ]; then
    printf '%s\n' "$old_ip" >> "$BANFILE"
    ip netns exec "$NS" ip route del "$old_ip/32" 2>/dev/null || true
  fi
  if [ -s "$BANFILE" ]; then
    tail -n "$MAX_BANNED" "$BANFILE" > "$BANFILE.tmp" 2>/dev/null || true
    mv -f "$BANFILE.tmp" "$BANFILE" 2>/dev/null || true
  fi

  local meta
  if ! meta="$(python3 "$SCRIPT_DIR/vpngate-select.py" \
        --country "$COUNTRIES" \
        --exclude-file "$BANFILE" \
        --out "$OVPN" 2>>"$STATE_DIR/select.log")"; then
    log "server selection failed; clearing the ban list and retrying once"
    : > "$BANFILE"
    if ! meta="$(python3 "$SCRIPT_DIR/vpngate-select.py" \
          --country "$COUNTRIES" \
          --exclude-file "$BANFILE" \
          --out "$OVPN" 2>>"$STATE_DIR/select.log")"; then
      log "VPN Gate API unavailable; will retry"
      return 1
    fi
  fi

  printf '%s' "$meta" > "$META"
  log "selected $(meta_field country) $(meta_field ip) ping=$(meta_field ping_ms)ms proto=$(meta_field proto)/$(meta_field remote_port)"

  if ! start_vpn; then
    log "could not bring up $(meta_field ip); banning it"
    printf '%s\n' "$(meta_field ip)" >> "$BANFILE"
    return 1
  fi
  return 0
}

exec 9>/tmp/vpngate-supervisor.lock
if ! flock -n 9; then
  exit 0
fi

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR" 2>/dev/null || true
touch "$BANFILE"

log "supervisor up (ns=$NS socks=$NS_IP:$SOCKS_PORT countries=$COUNTRIES)"

failures=0
tick=0

ensure_stack || true

if ovpn_alive && vpn_healthy; then
  log "reusing the existing healthy tunnel"
  write_status
else
  log "no healthy tunnel; selecting a server"
  select_and_start || true
fi

while :; do
  sleep "$CHECK_EVERY" 9>&-
  tick=$((tick + 1))

  if ! ensure_stack; then
    failures=$((failures + 1))
  elif ovpn_alive && vpn_healthy; then
    failures=0
  else
    failures=$((failures + 1))
    log "health check failed ($failures/$FAIL_THRESHOLD)"
  fi

  if [ "$failures" -ge "$FAIL_THRESHOLD" ]; then
    failures=0
    log "switching VPN Gate server"
    select_and_start || sleep 15 9>&-
  fi

  if [ "$STATUS_EVERY_TICKS" -gt 0 ] \
     && [ $((tick % STATUS_EVERY_TICKS)) -eq 0 ] \
     && ovpn_alive && vpn_healthy; then
    write_status
  fi
done
