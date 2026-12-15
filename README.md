# srv.us dual-egress VLESS node

[![CI](https://github.com/amin828763-ops/srvus-vless-node/actions/workflows/ci.yml/badge.svg)](https://github.com/amin828763-ops/srvus-vless-node/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Run **two independent VLESS egress nodes from one GitHub Codespace** and expose
both through a single free [srv.us](https://srv.us) HTTPS tunnel. The import
link you use selects the egress:

| Node | WebSocket path | Xray outbound | Exit IP |
| --- | --- | --- | --- |
| `#Codespace-Direct` | `/xr-direct-…` | `freedom` | Codespace datacenter (Azure) |
| `#Codespace-Residential` | `/xr-residential-…` | `socks 10.200.0.2:1080` | VPN Gate volunteer relay |

Both links share one hostname and one TLS endpoint. nginx demultiplexes the
WebSocket paths; Xray routes each inbound to its own outbound.

## Features

- **One tunnel, two nodes** — no second subdomain, certificate or public port.
- **Direct node** — a plain `freedom` outbound; traffic leaves through the
  Codespace's datacenter network with minimal overhead.
- **Residential node** — OpenVPN inside an isolated network namespace; the exit
  is a VPN Gate volunteer IP. Traffic fails closed when the tunnel is down.
- **UDP DNS** — the namespace SOCKS server is Xray (not microsocks), so
  DNS-over-UDP works end to end.
- **Self-healing** — supervisors restart Xray, nginx and the tunnel, probe the
  public endpoint every 30 s, and rotate unhealthy VPN Gate servers.
- **Stable credentials** — UUIDs, paths and the srv.us key persist in
  `.node-state/`, so links survive normal stop/start cycles.
- **Proof, not vibes** — `verify.sh` starts two real Xray clients and checks
  both exit IPs plus a live DNS-over-UDP query.

## Multi-country slots (opt-in)

The legacy two-node setup remains the default. The new engine adds three
independent country slots (US, JP, CA, or KR fallback) with:

- one namespace, veth pair, route table, SOCKS listener and OpenVPN process per
  slot (`netns-us`, `netns-jp`, `netns-ca`);
- per-slot state under `/var/lib/vpn-slots/<country>/`, including
  `current.json`, `banned.json`, `openvpn.log` and `slot.lock`;
- a measured prober ladder: concurrent TCP 443/1194, a real OpenVPN handshake
  capped at 10 s, a timed 2 MB transfer with TTFB, and champion/challenger
  promotion;
- strict fail-closed behavior: losing the namespace, OpenVPN or SOCKS listener
  stops the slot instead of falling back to the Codespace IP;
- independent srv.us keys, hostnames, VLESS UUIDs and WebSocket paths per slot.

```bash
make slots-render                 # render + validate Xray config only
sudo -E make slots-probe          # run the measured ladder (needs root/netns)
sudo -E make slots-run            # run the slot state machines
make slots-status                 # read per-slot state
sudo -E make slots-verify         # Appendix D checks in an isolated sandbox
VPN_SLOT_APPLY=1 bash .devcontainer/bootstrap-multi.sh
```

`slots-apply` is opt-in because it starts a second Xray ingress config and one
srv.us tunnel per slot. It does not touch `.node-state/`, the legacy `vpngate`
namespace, or the legacy `xray` process. See
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) and
[docs/OPERATIONS.md](docs/OPERATIONS.md) before applying.

## Quick start

1. Create a Codespace from this repository. Prefer a **US region** (for example
   `WestUs2`) if you want a US direct exit.
2. Wait for the devcontainer build and first start (about 1–2 minutes). The
   residential node needs a few extra seconds while a VPN Gate relay connects.
3. Read both import links:

   ```bash
   cat VLESS-LINK.txt
   ```

4. Import both `vless://` links into v2rayNG, v2rayN, Nekoray or another
   VLESS-capable client.
5. Verify the deployment from inside the Codespace:

   ```bash
   bash .devcontainer/verify.sh   # or: make verify
   ```

Expected output includes a PASS for the direct exit, the residential exit and
the residential DNS-over-UDP query.

## Architecture

```text
client --TLS:443--> srv.us --SSH reverse tunnel--> nginx:80
                                                      |
                          +---------------------------+---------------------------+
                          | /xr-direct-...                                        | /xr-residential-...
                          v                                                       v
                    Xray 127.0.0.1:10000                                   Xray 127.0.0.1:10001
                    inbound vless-direct-in                                 inbound vless-residential-in
                          |                                                       |
                    outbound direct                                         outbound residential
                    (freedom)                                               (socks 10.200.0.2:1080)
                                                                                  |
                                                                        vpngate netns -- Xray SOCKS (TCP+UDP)
                                                                                  |
                                                                          OpenVPN tun0 -- VPN Gate relay
```

- The Codespace has no inbound ports, so it keeps an outbound SSH reverse
  tunnel to srv.us. srv.us terminates TLS with a valid certificate and forwards
  requests down the tunnel to nginx on `127.0.0.1:80`.
- nginx matches the two exact WebSocket paths and proxies them to two local
  Xray inbounds. Xray routing maps `vless-direct-in` to the `freedom` outbound
  and `vless-residential-in` to the namespace SOCKS outbound.
- Only residential traffic enters the `vpngate` namespace. SSH, nginx, Xray's
  listener and the direct outbound stay in the host namespace, so a VPN Gate
  failure cannot break the control plane.
- The public hostname is derived from a dedicated SSH key. The key, UUIDs and
  paths live in `.node-state/` (gitignored) and are reused on every bootstrap.
- VLESS adds no inner encryption; TLS is terminated by srv.us. Do not treat
  this as end-to-end encryption against the relay.

More detail: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Configuration

All settings are optional environment variables read by the scripts.

| Variable | Default | Purpose |
| --- | --- | --- |
| `XRAY_DIRECT_PORT` | `10000` | Local WS inbound for the direct node |
| `XRAY_RESIDENTIAL_PORT` | `10001` | Local WS inbound for the residential node |
| `SRVUS_PUBLIC_PORT` | `80` | Local port forwarded by the srv.us tunnel |
| `SRVUS_SSH_KEY` | `.node-state/id_ed25519_srvus` | Dedicated srv.us key |
| `VPNGATE_NS` | `vpngate` | Namespace name |
| `VPNGATE_NS_IP` | `10.200.0.2` | Namespace address and SOCKS host |
| `VPNGATE_SOCKS_PORT` | `1080` | Namespace SOCKS port |
| `VPNGATE_COUNTRIES` | `JP,US` | Preferred VPN Gate countries |
| `VPNGATE_CHECK_EVERY` | `20` | Health-check interval in seconds |
| `VPNGATE_FAIL_THRESHOLD` | `2` | Failed checks before rotating servers |
| `VPNGATE_MAX_BANNED` | `8` | Rolling ban-list size |
| `VPNGATE_START_TIMEOUT` | `60` | Seconds to wait for a new tunnel |
| `VPNGATE_HEALTH_TARGETS` | `1.1.1.1:443 8.8.8.8:443` | TCP targets for health checks |
| `SRVUS_HOST` | auto-detected | Override the hostname used by `verify.sh` |

Advanced namespace knobs (`VPNGATE_HOST_IP`, `VPNGATE_PREFIX`, `VPNGATE_DNS1`,
`VPNGATE_DNS2`, veth names) are documented in the scripts.

## Operations

```bash
make status   # selected VPN Gate server, exit IP, dns_udp
make logs     # recent supervisor logs
make links    # print the generated import links
make verify   # end-to-end check
```

Bootstrap is idempotent. The devcontainer runs it via `postStartCommand`, and
`supervisor.sh` re-runs it every 30 seconds, so services recover after a crash.
A normal Codespace stop/start keeps credentials and links; only losing
`.node-state/` (or recreating the Codespace) rotates them.

Runbook, restart behavior and troubleshooting: [docs/OPERATIONS.md](docs/OPERATIONS.md).

## Verification

`verify.sh` starts two temporary Xray clients and checks:

1. the direct exit IP matches the Codespace's own datacenter IP;
2. the residential exit IP matches the selected VPN Gate server and is not the
   datacenter IP;
3. a real DNS query sent over UDP through the residential node returns a valid
   answer;
4. latency probes against `generate_204` are printed for both nodes.

The script exits non-zero if any check fails.

## Security and acceptable use

- srv.us is a free third-party relay that terminates TLS. It can observe
  connection metadata and forwards plaintext VLESS payloads.
- VPN Gate volunteers terminate the residential leg. Because VLESS adds no
  inner encryption, the volunteer can observe traffic that is not otherwise
  encrypted (for example, plain HTTP).
- Use the direct node when the relay trust model is not acceptable; use the
  residential node only for traffic you are comfortable exposing to a
  volunteer relay.
- Running a VPN exit on Codespaces is outside GitHub's intended development
  use, and VPN Gate prohibits abusive traffic. You are responsible for
  complying with both.
- Never commit `.node-state/`, `VLESS-LINK.txt`, UUIDs or private keys. The
  scripts gitignore these paths and create the link file with mode `600`.

Report vulnerabilities privately; see [SECURITY.md](SECURITY.md).

## Repository layout

```text
.devcontainer/
  Dockerfile              Xray, nginx and OpenVPN image
  devcontainer.json       privileged container and postStartCommand
  bootstrap.sh            idempotent bring-up and link generation
  supervisor.sh           service keepalive and public-endpoint probe
  verify.sh               end-to-end exit and DNS verification
  vpngate-netns.sh        namespace, veth and NAT setup
  vpngate-supervisor.sh   VPN Gate selection, health checks and rotation
  vpngate-select.py       VPN Gate API fetch and ranking
docs/
  ARCHITECTURE.md         design and data flow
  OPERATIONS.md           lifecycle, runbook and troubleshooting
.github/                  CI, Dependabot, issue and PR templates
Makefile                  lint, verify, status and log helpers
```

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Run `make lint` before opening a pull
request, and run `make verify` in a live Codespace for behavior changes.

## License

[MIT](LICENSE)
