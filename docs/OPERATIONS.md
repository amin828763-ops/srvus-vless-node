# Operations

Runbook for a live Codespace. All commands run from the repository root.

## Lifecycle

| Phase | What happens |
| --- | --- |
| Container start | `devcontainer.json` runs `bash .devcontainer/bootstrap.sh` via `postStartCommand` |
| Bring-up | Xray config is generated and validated, nginx routes are installed, the tunnel starts, both supervisors start, `VLESS-LINK.txt` is written |
| Steady state | `supervisor.sh` re-runs bootstrap every 30 s and probes the public path; `vpngate-supervisor.sh` checks the tunnel every 20 s |
| Stop | The container is frozen/stopped; links remain valid but the nodes are offline |
| Restart | Same container: state and links are reused. Recreated Codespace: new state and links |

### Autostart caveat

`postStartCommand` fires when the container is started through the devcontainer
lifecycle. If the container is restarted outside that lifecycle (for example, a
plain Docker restart where the repository lives outside the workspace), no
process invokes bootstrap. In that case, add a cron guard:

```cron
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
@reboot root /bin/bash /path/to/srvus-vless-node/.devcontainer/bootstrap.sh >/var/log/srvus-vless-node-bootstrap.log 2>&1
* * * * * root flock -n /tmp/srvus-supervisor.lock true && /bin/bash /path/to/srvus-vless-node/.devcontainer/bootstrap.sh >/dev/null 2>&1
```

The minute entry only does work when the supervisor lock is free.

## Common commands

```bash
make status                    # selected VPN Gate server, exit, dns_udp
make logs                      # recent supervisor logs
make links                     # print the import links
make verify                    # end-to-end verification

tail -f .node-state/srvus.log              # tunnel URL and SSH errors
tail -f .node-state/xray.log               # main Xray
tail -f .node-state/vpngate-supervisor.log # VPN Gate rotation
tail -f .node-state/vpngate/openvpn.log    # OpenVPN handshake
```

## Reading `status.json`

```bash
cat .node-state/vpngate/status.json
```

| Field | Meaning |
| --- | --- |
| `updated` | Unix time of the last successful health check |
| `server` | Selected VPN Gate relay (IP, country, protocol, ping) |
| `exit.ip` | Exit IP observed through the relay |
| `socks` | Namespace SOCKS address |
| `dns_udp` | Result of a real UDP DNS query through the relay |

A stale `updated` value means the residential node is rotating or unhealthy.

## Restart behavior

- Links survive a normal stop/start because the key, UUIDs and paths are in
  `.node-state/`.
- The direct Azure egress IP can change across restarts; the link does not.
- The residential exit IP changes whenever VPN Gate rotates servers; the link
  does not.
- The public hostname changes only if the dedicated key is lost.

## Troubleshooting

| Symptom | Check | Action |
| --- | --- | --- |
| No public URL | `tail .node-state/srvus.log` | Wait for SSH; check outbound SSH to srv.us; the supervisor retries |
| Public URL returns 503 | `pgrep -af 'srvus-tunnel.sh|nginx|xray'` | Bootstrap starts missing services; the supervisor restarts the tunnel after two failed probes |
| Path returns 400 | Expected | A plain GET to a VLESS WS path is a liveness signal, not an error |
| Direct link works, residential times out | `cat .node-state/vpngate/status.json` | Wait for VPN Gate rotation; check `openvpn.log` |
| `ip netns add ... File exists` | `ls -l /run/netns/` | Fixed in `71b2f7d`; if seen manually: `ip netns del vpngate; rm -f /run/netns/vpngate` |
| SOCKS unreachable after restart | `timeout 1 bash -c 'exec 3<>/dev/tcp/10.200.0.2/1080'` | The supervisor restarts an orphaned SOCKS; otherwise `fuser -k /tmp/vpngate-supervisor.lock` and re-run bootstrap |
| Supervisor missing | `fuser -v /tmp/srvus-supervisor.lock` | Re-run bootstrap; the lock-based check starts exactly one instance |
| `AUTH_FAILED` in `openvpn.log` | Expected VPN Gate churn | The supervisor bans the IP and selects another |
| nginx missing | `command -v nginx` | Bootstrap attempts an in-place install; rebuild the devcontainer if it fails |
| `xray` config rejected | `xray run -test -c /usr/local/etc/xray/config.json` | Bootstrap prints the validator error; fix the generated config or state files |

### Full reset

Removing `.node-state/` rotates the srv.us key, UUIDs and paths, and resets the
VPN Gate history. Both links change. Stop services first, then re-run bootstrap:

```bash
fuser -k /tmp/srvus-supervisor.lock /tmp/vpngate-supervisor.lock 2>/dev/null
rm -rf .node-state VLESS-LINK.txt
bash .devcontainer/bootstrap.sh
bash .devcontainer/verify.sh
```

### Rotate only the paths or UUIDs

Stop the supervisors, delete the specific state file, and re-run bootstrap:

```bash
fuser -k /tmp/srvus-supervisor.lock 2>/dev/null
rm -f .node-state/uuid-direct .node-state/wspath-direct
bash .devcontainer/bootstrap.sh
```

Delete the residential counterparts for the other node. Keep
`id_ed25519_srvus` if you want to keep the same public hostname.

## Verification

Run `bash .devcontainer/verify.sh` after any change to the tunnel, namespace,
SOCKS or Xray configuration. It uses temporary local clients and does not touch
the live services. It exits `0` only when both exits and the UDP DNS query pass.

## Security notes

- `.node-state/` is mode `700`; the link file is mode `600`.
- Do not paste `VLESS-LINK.txt` or the key into issues.
- `verify.sh` and the supervisors use `--noproxy '*'` deliberately: the host
  environment may define proxy variables that would otherwise hide the real
  egress behavior.

## srv.us limits and policy

- The public `srv.us` service is a third-party relay, not part of this
  repository. Its published maximum number of simultaneous reverse tunnels,
  idle timeout, bandwidth policy, and acceptable-use terms must be confirmed
  by the operator before a multi-slot rollout.
- Observed in this project: three simultaneous `ssh -R` tunnels from one
  Codespace can coexist. That is an observation, not a contractual limit.
- The safe rollout gate is three slots (US, JP, CA) with one key and one
  hostname per slot. Do not increase to four or more without a written answer
  from srv.us about limits and policy.
- A slot must never be advertised as a country unless its residential egress
  actually exits in that country. If a country is unavailable, mark the slot
  `FAIL_CLOSED`; do not silently substitute another country.
- Keys, UUIDs, WebSocket paths, and generated links stay in mode-600 state
  files. They must not appear in status output, logs intended for reports, or
  Git.

## Multi-slot runbook

| Task | Command |
| --- | --- |
| Render/validate only | `make slots-render` |
| Measured probe | `sudo -E make slots-probe` |
| Start state machines | `sudo -E make slots-run` |
| Status | `make slots-status` |
| Appendix D sandbox checks | `sudo -E make slots-verify` |
| Start ingress + tunnels | `VPN_SLOT_APPLY=1 bash .devcontainer/bootstrap-multi.sh` |
| Stop multi-slot processes | `sudo -E make slots-stop` |

State lives in `/var/lib/vpn-slots/<country>/`. `current.json` identifies the
active relay, `probe.json` holds the last measured ladder, `status.json` is the
state machine truth, and `banned.json` is a deduplicated TTL ban list. The
generated Xray config is `/var/lib/vpn-slots/xray.json` (mode `600`); it is not
installed into the live Xray path until `slots-apply`.

The legacy commands (`make status`, `make verify`, `make logs`) still operate
on `.node-state/` and are unaffected by the multi-slot engine.
