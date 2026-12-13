#!/usr/bin/env bash
exec 9>/tmp/srvus-supervisor.lock
flock -n 9 || exit 0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
while :; do
  bash "$SCRIPT_DIR/bootstrap.sh" >/dev/null 2>&1 || true
  sleep 30
done
