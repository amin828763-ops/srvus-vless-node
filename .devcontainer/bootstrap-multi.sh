#!/usr/bin/env bash
# =============================================================================
# bootstrap-multi.sh -- opt-in multi-country slot bring-up.
#
# This script does not touch the legacy .node-state/ services or the existing
# vpngate namespace. It uses separate namespaces (netns-us, netns-jp,
# netns-ca), separate ports, and /var/lib/vpn-slots/<country>/.
#
#   VPN_SLOT_APPLY=1 bash .devcontainer/bootstrap-multi.sh
#
# Leave VPN_SLOT_APPLY unset for a render-only dry run.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE="$(cd "$SCRIPT_DIR/.." && pwd)"
export PYTHONPATH="$SCRIPT_DIR${PYTHONPATH:+:$PYTHONPATH}"

COUNTRIES="${VPN_SLOT_COUNTRIES:-US,JP,CA}"
STATE_ROOT="${VPN_SLOT_STATE_ROOT:-/var/lib/vpn-slots}"
LOG="$STATE_ROOT/supervisor.log"
FLAGS=(--countries "$COUNTRIES" --state-root "$STATE_ROOT")

mkdir -p "$STATE_ROOT"
chmod 700 "$STATE_ROOT"

log() { printf '[slots] %s\n' "$*"; }

if ! python3 -m vpnslots "${FLAGS[@]}" render; then
  log 'render/validation failed; refusing to start'
  exit 1
fi

if [ "${VPN_SLOT_APPLY:-0}" = "1" ]; then
  log 'starting Xray ingress and per-slot srv.us tunnels'
  python3 -m vpnslots "${FLAGS[@]}" apply --wait "${VPN_SLOT_WAIT:-60}"
fi

if pgrep -f "python3 -m vpnslots .* run" >/dev/null 2>&1; then
  log 'slot supervisor already running'
  exit 0
fi

log "starting slot supervisor for $COUNTRIES"
setsid nohup python3 -m vpnslots "${FLAGS[@]}" run \
  >>"$LOG" 2>&1 </dev/null &
log "supervisor pid $!"
