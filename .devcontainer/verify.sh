#!/usr/bin/env bash
# =============================================================================
# verify.sh -- prove both egress nodes really do what the links claim.
#
# Uses two temporary local Xray clients (exactly like v2rayNG would) that reach
# the public srv.us endpoint over VLESS+WS+TLS:
#
#   1. Direct node      -> https://ipinfo.io/json, must show the Codespace's
#                          datacenter (Azure) exit IP.
#   2. Residential node -> https://ipinfo.io/json, must show the VPN Gate
#                          server's exit IP; plus a real DNS-over-UDP query
#                          tunneled end to end (dokodemo-door -> VLESS ->
#                          vpngate SOCKS -> freedom), proving UDP works.
#
# Exit code: 0 only if every check passes.
# =============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE="$(cd "$SCRIPT_DIR/.." && pwd)"
STATE="$WORKSPACE/.node-state"

SOCKS_DIRECT=20810
SOCKS_RESIDENTIAL=20811
DNS_PORT=20553

log()  { printf '[verify] %s\n' "$*"; }
pass() { printf '[verify] PASS  %s\n' "$*"; }
fail() { printf '[verify] FAIL  %s\n' "$*"; FAILED=1; }
FAILED=0

HOST="${SRVUS_HOST:-}"
if [ -z "$HOST" ]; then
  HOST="$(grep -Eo 'https://[a-z0-9]+\.srv\.us' "$STATE/srvus.log" 2>/dev/null \
    | tail -n1 | sed -e 's#^https://##' -e 's#/$##')"
fi
if [ -z "$HOST" ]; then
  fail "no srv.us hostname in $STATE/srvus.log (set SRVUS_HOST to override)"
  exit 1
fi

for f in uuid-direct uuid-residential wspath-direct wspath-residential; do
  if [ ! -s "$STATE/$f" ]; then
    fail "missing $STATE/$f"
    exit 1
  fi
done

UUID_DIRECT="$(cat "$STATE/uuid-direct")"
UUID_RESIDENTIAL="$(cat "$STATE/uuid-residential")"
WSPATH_DIRECT="$(cat "$STATE/wspath-direct")"
WSPATH_RESIDENTIAL="$(cat "$STATE/wspath-residential")"

TMP="$(mktemp -d /tmp/srvus-verify.XXXXXX)"
PD=''
PR=''
cleanup() {
  [ -n "$PD" ] && kill "$PD" 2>/dev/null || true
  [ -n "$PR" ] && kill "$PR" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

write_client() {
  local file="$1" uuid="$2" wspath="$3" socks_port="$4" dns_port="${5:-0}"
  local extra=''
  if [ "$dns_port" != "0" ]; then
    extra=$(cat <<JSON
,
    {
      "tag": "dns-test-in",
      "listen": "127.0.0.1",
      "port": $dns_port,
      "protocol": "dokodemo-door",
      "settings": { "address": "1.1.1.1", "port": 53, "network": "udp" }
    }
JSON
)
  fi

  cat > "$file" <<JSON
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "socks-in",
      "listen": "127.0.0.1",
      "port": $socks_port,
      "protocol": "socks",
      "settings": { "auth": "noauth", "udp": true }
    }$extra
  ],
  "outbounds": [
    {
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "$HOST",
            "port": 443,
            "users": [ { "id": "$uuid", "encryption": "none" } ]
          }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "security": "tls",
        "tlsSettings": {
          "serverName": "$HOST",
          "alpn": ["http/1.1"],
          "fingerprint": "chrome"
        },
        "wsSettings": {
          "path": "$wspath",
          "headers": { "Host": "$HOST" }
        }
      }
    }
  ]
}
JSON
}

wait_port() {
  local port="$1" _
  for _ in $(seq 1 50); do
    timeout 1 bash -c "exec 3<>/dev/tcp/127.0.0.1/$port" 2>/dev/null \
      && return 0
    sleep 0.2
  done
  return 1
}

json_field() {
  printf '%s' "$1" | python3 -c \
    'import json,sys; print(json.load(sys.stdin).get(sys.argv[1], ""))' \
    "$2" 2>/dev/null
}

curl_socks() {
  local port="$1" outfile="$2" metrics
  metrics="$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
    -u all_proxy -u ALL_PROXY \
    curl -sS --socks5-hostname "127.0.0.1:$port" \
      -m 25 -o "$outfile" \
      -w '%{time_connect} %{time_starttransfer} %{time_total}' \
      https://ipinfo.io/json 2>/dev/null)" || return 1
  printf '%s' "$metrics"
}

# Latency probe through a node, independent of ipinfo's own response time.
# time_appconnect is the TLS handshake with srv.us (the dominant fixed cost of
# the public leg); TTFB includes the node's exit.
probe_rtt() {
  local port="$1"
  env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
    -u all_proxy -u ALL_PROXY \
    curl -sS --socks5-hostname "127.0.0.1:$port" -o /dev/null -m 20 \
      -w '%{time_connect} %{time_appconnect} %{time_starttransfer} %{time_total}' \
      https://www.gstatic.com/generate_204 2>/dev/null || true
}

host_direct_json() {
  env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
    -u all_proxy -u ALL_PROXY \
    curl -sS --noproxy '*' -m 10 https://ipinfo.io/json 2>/dev/null || true
}

log "public endpoint: https://$HOST"
log "direct path:      $WSPATH_DIRECT"
log "residential path: $WSPATH_RESIDENTIAL"

# -----------------------------------------------------------------------------
# Start both client instances.
# -----------------------------------------------------------------------------
write_client "$TMP/direct.json" "$UUID_DIRECT" "$WSPATH_DIRECT" "$SOCKS_DIRECT"
write_client "$TMP/residential.json" "$UUID_RESIDENTIAL" "$WSPATH_RESIDENTIAL" \
  "$SOCKS_RESIDENTIAL" "$DNS_PORT"

xray run -c "$TMP/direct.json" >"$TMP/direct-client.log" 2>&1 &
PD=$!
xray run -c "$TMP/residential.json" >"$TMP/residential-client.log" 2>&1 &
PR=$!

if ! wait_port "$SOCKS_DIRECT"; then
  fail "direct client did not open 127.0.0.1:$SOCKS_DIRECT"
fi
if ! wait_port "$SOCKS_RESIDENTIAL"; then
  fail "residential client did not open 127.0.0.1:$SOCKS_RESIDENTIAL"
fi

# -----------------------------------------------------------------------------
# Baseline: the Codespace's own direct egress (bypasses ouc/WARP proxies).
# -----------------------------------------------------------------------------
BASELINE_JSON="$(host_direct_json)"
BASELINE_IP="$(json_field "$BASELINE_JSON" ip)"
BASELINE_ORG="$(json_field "$BASELINE_JSON" org)"
log "host direct egress: ${BASELINE_IP:-unknown} (${BASELINE_ORG:-unknown})"

# -----------------------------------------------------------------------------
# 1. Direct node.
# -----------------------------------------------------------------------------
DIRECT_METRICS="$(curl_socks "$SOCKS_DIRECT" "$TMP/direct-out.json")" \
  || DIRECT_METRICS=''
DIRECT_JSON="$(cat "$TMP/direct-out.json" 2>/dev/null || true)"
DIRECT_IP="$(json_field "$DIRECT_JSON" ip)"
DIRECT_ORG="$(json_field "$DIRECT_JSON" org)"
DIRECT_CITY="$(json_field "$DIRECT_JSON" city)"

if [ -z "$DIRECT_IP" ]; then
  fail "direct node returned no exit IP"
else
  read -r CONNECT TTFB TOTAL <<<"$DIRECT_METRICS"
  log "direct exit: $DIRECT_IP ($DIRECT_ORG, ${DIRECT_CITY:-?})"
  log "direct timings: connect=${CONNECT}s ttfb=${TTFB}s total=${TOTAL}s"
  if [ -n "$BASELINE_IP" ] && [ "$DIRECT_IP" != "$BASELINE_IP" ]; then
    fail "direct exit $DIRECT_IP differs from the host datacenter IP $BASELINE_IP"
  elif [ -z "$BASELINE_IP" ]; then
    case "$DIRECT_ORG" in
      *Microsoft*|*Azure*) pass "direct node exits through the datacenter ($DIRECT_ORG)" ;;
      *) fail "could not confirm the direct node is the datacenter exit" ;;
    esac
  else
    pass "direct node exits through the Codespace datacenter IP ($DIRECT_IP)"
  fi
fi

# -----------------------------------------------------------------------------
# 2. Residential node (the VPN Gate tunnel may still be rotating; retry).
# -----------------------------------------------------------------------------
RES_JSON=''
RES_METRICS=''
RES_ATTEMPT=0
for RES_ATTEMPT in $(seq 1 30); do
  if RES_METRICS="$(curl_socks "$SOCKS_RESIDENTIAL" "$TMP/res-out.json")"; then
    RES_JSON="$(cat "$TMP/res-out.json" 2>/dev/null || true)"
    [ -n "$(json_field "$RES_JSON" ip)" ] && break
  fi
  sleep 4
done

RES_IP="$(json_field "$RES_JSON" ip)"
RES_ORG="$(json_field "$RES_JSON" org)"
RES_CITY="$(json_field "$RES_JSON" city)"
VPN_IP="$(python3 -c 'import json,sys
try:
    print(json.load(open(sys.argv[1])).get("ip", ""))
except Exception:
    pass' "$STATE/vpngate/current.json" 2>/dev/null || true)"

if [ -z "$RES_IP" ]; then
  fail "residential node returned no exit IP after $RES_ATTEMPT attempts"
else
  read -r CONNECT TTFB TOTAL <<<"$RES_METRICS"
  log "residential exit: $RES_IP ($RES_ORG, ${RES_CITY:-?})"
  log "residential timings: connect=${CONNECT}s ttfb=${TTFB}s total=${TOTAL}s"
  if [ -n "$DIRECT_IP" ] && [ "$RES_IP" = "$DIRECT_IP" ]; then
    fail "residential node leaked: it exits through the datacenter IP"
  elif [ -n "$VPN_IP" ] && [ "$RES_IP" != "$VPN_IP" ]; then
    fail "residential exit $RES_IP is not the selected VPN Gate server $VPN_IP"
  elif [ -n "$VPN_IP" ]; then
    pass "residential node exits through the VPN Gate IP ($RES_IP)"
  else
    pass "residential node exits through a non-datacenter IP ($RES_IP)"
  fi
fi

# -----------------------------------------------------------------------------
# 3. DNS over UDP through the residential node (end to end).
# -----------------------------------------------------------------------------
DNS_OUT="$(python3 - "$DNS_PORT" <<'PY' 2>&1
import random
import socket
import struct
import sys
import time

port = int(sys.argv[1])
tid = random.getrandbits(16)
query = struct.pack("!HHHHHH", tid, 0x0100, 1, 0, 0, 0)
for label in "example.com".split("."):
    query += bytes([len(label)]) + label.encode()
query += b"\x00" + struct.pack("!HH", 1, 1)

sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.settimeout(8)
started = time.time()
try:
    sock.sendto(query, ("127.0.0.1", port))
    reply, _ = sock.recvfrom(4096)
except OSError as exc:
    print(f"no reply: {exc}")
    sys.exit(1)
elapsed = (time.time() - started) * 1000

if reply[:2] != query[:2]:
    print("transaction id mismatch")
    sys.exit(1)
flags = struct.unpack("!H", reply[2:4])[0]
rcode = flags & 0xF
ancount = struct.unpack("!H", reply[6:8])[0]

offset = 12
while reply[offset] != 0:
    offset += 1 + reply[offset]
offset += 5

answers = []
for _ in range(ancount):
    if reply[offset] & 0xC0 == 0xC0:
        offset += 2
    else:
        while reply[offset] != 0:
            offset += 1 + reply[offset]
        offset += 1
    rtype, _, _, rdlen = struct.unpack("!HHIH", reply[offset:offset + 10])
    offset += 10
    rdata = reply[offset:offset + rdlen]
    offset += rdlen
    if rtype == 1 and rdlen == 4:
        answers.append(socket.inet_ntoa(rdata))

if rcode != 0 or not answers:
    print(f"rcode={rcode} answers={ancount} ips={answers}")
    sys.exit(1)
print(f"rcode={rcode} ips={','.join(answers)} rtt_ms={elapsed:.1f}")
PY
)"
DNS_RC=$?
DNS_OUT="$(printf '%s' "$DNS_OUT" | tail -n1)"

if [ "$DNS_RC" -eq 0 ]; then
  pass "residential node resolves DNS over UDP ($DNS_OUT)"
else
  fail "residential DNS-over-UDP test failed ($DNS_OUT)"
fi

# -----------------------------------------------------------------------------
# 4. Latency probe on a tiny, cache-friendly target.
# -----------------------------------------------------------------------------
DIRECT_PROBE="$(probe_rtt "$SOCKS_DIRECT")"
RES_PROBE="$(probe_rtt "$SOCKS_RESIDENTIAL")"
if [ -n "$DIRECT_PROBE" ]; then
  read -r CONNECT APPCONNECT TTFB TOTAL <<<"$DIRECT_PROBE"
  log "direct RTT probe (generate_204): connect=${CONNECT}s tls=${APPCONNECT}s ttfb=${TTFB}s total=${TOTAL}s"
fi
if [ -n "$RES_PROBE" ]; then
  read -r CONNECT APPCONNECT TTFB TOTAL <<<"$RES_PROBE"
  log "residential RTT probe (generate_204): connect=${CONNECT}s tls=${APPCONNECT}s ttfb=${TTFB}s total=${TOTAL}s"
fi

echo
if [ "$FAILED" -eq 0 ]; then
  log "both nodes verified"
  exit 0
fi
log "one or more checks failed"
exit 1
