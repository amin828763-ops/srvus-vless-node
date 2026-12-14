# srv.us dual-egress VLESS node on GitHub Codespaces

Creates two private VLESS proxy nodes on one GitHub Codespace and exposes both
through the same free srv.us HTTPS tunnel. When the Codespace starts, both
import links are written to `VLESS-LINK.txt` at the repository root.

| Node | WebSocket path | Xray outbound | Exit IP |
| --- | --- | --- | --- |
| `#Codespace-Direct` | `/xr-direct-...` | `freedom` | Codespace datacenter (Azure) |
| `#Codespace-Residential` | `/xr-residential-...` | `socks 10.200.0.2:1080` | VPN Gate volunteer relay |

Both nodes are active at the same time and share the same public hostname; the
path in the VLESS link selects the egress.

## Usage

1. Create a Codespace from this repo (region: **WestUs2** or another US region for a US exit).
2. Wait about a minute for the devcontainer build and first start. The VPN Gate
   node needs another few seconds while a relay is selected and connected.
3. Open `VLESS-LINK.txt` (or run `cat VLESS-LINK.txt`) and import **both** links
   into v2rayNG / v2rayN / Nekoray.
4. Use `Codespace-Direct` for low-latency traffic and `Codespace-Residential`
   for the residential exit.
5. Run `bash .devcontainer/verify.sh` to prove both exits.

## Architecture

```
v2rayNG --TLS:443--> srv.us (Hetzner) --SSH reverse tunnel--> nginx:80
                                                                |
                                          +---------------------+---------------------+
                                          | path /xr-direct-...                       | path /xr-residential-...
                                          v                                           v
                                   Xray :10000                                 Xray :10001
                                   inbound direct                              inbound residential
                                          |                                           |
                                   outbound freedom                    outbound socks 10.200.0.2:1080
                                                                                    |
                                                                        vpngate netns -> Xray SOCKS (TCP+UDP)
                                                                                    |
                                                                          OpenVPN tun0 (VPN Gate)
                                                                                    |
                                                                   volunteer residential IP -> internet
```

- The Codespace has no inbound port, so it opens an outbound SSH reverse tunnel
  to `srv.us`. srv.us terminates TLS with a valid certificate and forwards
  requests down the tunnel to nginx on `127.0.0.1:80`.
- nginx demultiplexes the two exact WebSocket paths to two local Xray inbounds.
  Xray routing maps each inbound tag to its own outbound, so the client's link
  path decides the egress.
- The public hostname is derived from the Codespace's dedicated SSH key, so it
  is stable across tunnel reconnects while the Codespace exists. The key lives
  in `.node-state/` and is never committed.
- VLESS carries no inner encryption (TLS is terminated by srv.us), so CPU
  overhead is minimal.
- The direct outbound is a plain `freedom` outbound: TCP and UDP leave through
  the Codespace's datacenter network with no VPN in the path.
- The residential outbound points at a SOCKS server inside an isolated
  `vpngate` network namespace, where OpenVPN is connected to a volunteer
  VPN Gate relay. The exit IP is the volunteer's residential IP, not the
  Codespace's datacenter IP.

## Egress through VPN Gate

Only residential traffic enters the `vpngate` namespace. The Codespace's own
traffic -- the srv.us SSH reverse tunnel, sshd, nginx, the direct outbound --
stays in the host namespace with its normal routes, so the control plane cannot
be broken by a VPN failure.

- `vpngate-select.py` fetches `https://www.vpngate.net/api/iphone/`, prefers
  Japan/US servers, ranks by the API-reported ping (then speed/score), and writes
  the selected OpenVPN profile to `.node-state/vpngate/current.ovpn`.
- `vpngate-netns.sh` creates/repairs the namespace, the veth pair
  (`10.200.0.1` host / `10.200.0.2` namespace) and the namespace resolver.
- `vpngate-supervisor.sh` starts a UDP-capable Xray SOCKS server inside the
  namespace and OpenVPN with `--redirect-gateway def1`. Every 20 s it checks the
  tunnel device and its `0.0.0.0/1` route, the SOCKS port and TCP egress; after
  two failed checks it bans the current server and switches to the next one.
  The ban list is a short rolling window (8 entries). The status file also
  records whether a real UDP DNS query succeeded (`dns_udp`).
- The namespace has no default route until OpenVPN installs one, and there is no
  direct fallback outbound for residential traffic. If no tunnel is healthy,
  requests fail closed instead of leaking around the VPN.
- The SOCKS listener is Xray rather than microsocks because Xray supports
  `UDP ASSOCIATE`; that carries DNS-over-UDP through the residential node while
  still leaving only through `tun0`.

Status:

```bash
cat .node-state/vpngate/status.json     # selected server, exit IP, dns_udp
tail -f .node-state/vpngate-supervisor.log
tail -f .node-state/xray.log
ip netns exec vpngate curl -s https://ipinfo.io/json
```

VPN Gate is a volunteer relay pool: expect slow servers, busy servers and
occasional churn; the supervisor rotates on failure.

## Verification

```bash
bash .devcontainer/verify.sh
```

The script starts two temporary local Xray clients (one per link), then checks:

1. the direct node's `ipinfo.io` exit IP matches the Codespace's own datacenter
   IP, and prints its connect/TTFB timings;
2. the residential node's exit IP matches the selected VPN Gate server IP and
   is not the datacenter IP;
3. a real DNS query sent over UDP through the residential node gets a valid
   answer, proving `dns_udp` end to end.

## Files

- `.devcontainer/Dockerfile` -- installs Xray, OpenVPN, nginx and the tunnel dependencies.
- `.devcontainer/bootstrap.sh` -- generates credentials, dual config, nginx routes, both links; starts services.
- `.devcontainer/supervisor.sh` -- keeps Xray, nginx and the srv.us tunnel alive.
- `.devcontainer/verify.sh` -- validates the direct and residential exits end to end.
- `.devcontainer/vpngate-select.py` -- fetches and ranks VPN Gate OpenVPN profiles.
- `.devcontainer/vpngate-netns.sh` -- creates the isolated egress namespace.
- `.devcontainer/vpngate-supervisor.sh` -- starts/health-checks/rotates the VPN Gate tunnel and its UDP-capable SOCKS.
- `.node-state/` -- local credentials, key, configs and logs (gitignored).
- `VLESS-LINK.txt` -- generated import links, one direct and one residential (gitignored).

## Network tuning

The container runs privileged so `bootstrap.sh` can raise kernel socket buffers
(`rmem_max`/`wmem_max` to 16 MiB, TCP read/write autotuning to 16 MiB,
`tcp_max_syn_backlog`/`somaxconn` to 8192, MTU probing, etc.) and keep Cubic.
Tuning is best effort and reapplied by the supervisor.

## Caveats

- One node pair per Codespace. The links change if the Codespace is rebuilt or recreated.
- The nodes are offline while the Codespace is stopped; Codespaces stop after their idle timeout.
- srv.us is a free third-party relay that terminates TLS; it can see connection
  metadata. VPN Gate volunteers terminate the residential outbound leg and can
  see traffic metadata (and, because VLESS adds no inner encryption, the traffic
  itself). Do not use the residential node for anything where that trust model
  is unacceptable.
- Using Codespaces as a VPN exit is outside GitHub's intended development use,
  and VPN Gate's terms prohibit abusive traffic. Understand both before use.
