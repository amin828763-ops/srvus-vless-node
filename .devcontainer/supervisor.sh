#!/usr/bin/env bash
# Keepalive loop: re-run bootstrap (restores xray/nginx/tunnel), then probe the
# public srv.us endpoint. A reachable WS path answers 400 to a plain GET; two
# consecutive unreachable probes (503/000) restart the reverse tunnel.
set -uo pipefail

exec 9>/tmp/srvus-supervisor.lock
flock -n 9 || exit 0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE="$(cd "$SCRIPT_DIR/.." && pwd)"
STATE="$WORKSPACE/.node-state"
COUNT="$STATE/tunnel-unreachable.count"

while :; do
  # 9>&- matters: without it every long-lived child of bootstrap inherits the
  # supervisor lock and the lock would outlive a killed supervisor.
  bash "$SCRIPT_DIR/bootstrap.sh" >/dev/null 2>&1 9>&- || true

  HOST="$(grep -Eo 'https://[a-z0-9]+\.srv\.us' "$STATE/srvus.log" 2>/dev/null \
    | tail -n1 | sed -e 's#^https://##' -e 's#/$##')"
  if [ -n "$HOST" ] && [ -s "$STATE/wspath-direct" ]; then
    WSPATH="$(cat "$STATE/wspath-direct")"
    CODE="$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' -m 8 \
      "https://$HOST$WSPATH" 2>/dev/null 9>&- || echo 000)"
    if [ "$CODE" = "400" ]; then
      printf '0\n' > "$COUNT"
    else
      N="$(cat "$COUNT" 2>/dev/null || echo 0)"
      N=$((N + 1))
      printf '%s\n' "$N" > "$COUNT"
      if [ "$N" -ge 2 ]; then
        pkill -f "$STATE/srvus-tunnel.sh" 2>/dev/null || true
        pkill -f "ssh .*-i $STATE/id_ed25519_srvus" 2>/dev/null || true
        printf '0\n' > "$COUNT"
      fi
    fi
  fi

  sleep 30 9>&-
done
