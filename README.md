# srv.us VLESS node on GitHub Codespaces

Creates a private VLESS proxy node on a GitHub Codespace and exposes it through a
free srv.us HTTPS tunnel. When the Codespace starts, the import link is written
to `VLESS-LINK.txt` at the repository root.

## Usage

1. Create a Codespace from this repo (region: **WestUs2** or another US region for a US exit).
2. Wait about a minute for the devcontainer build and first start.
3. Open `VLESS-LINK.txt` (or run `cat VLESS-LINK.txt`) and import the link into
   v2rayNG / v2rayN / Nekoray.
4. Connect.

## Architecture

```
v2rayNG --TLS:443--> srv.us (Hetzner) --SSH reverse tunnel--> Xray (VLESS+WS)
                                                                  |
                                                     socks 10.200.0.2:1080
                                                                  |
                                              vpngate netns -> microsocks
                                                                  |
                                                    OpenVPN tun0 (VPN Gate)
                                                                  |
                                                 volunteer residential IP -> internet
```

- The Codespace has no inbound port, so it opens an outbound SSH reverse tunnel
  to `srv.us`. srv.us terminates TLS with a valid certificate and forwards
  requests down the tunnel to Xray's WebSocket listener on `127.0.0.1:10000`.
- The public hostname is derived from the Codespace's SSH key, so it is stable
  across tunnel reconnects while the Codespace exists.
- VLESS carries no inner encryption (TLS is terminated by srv.us), so CPU
  overhead is minimal.
- Xray's outbound points at a SOCKS server inside an isolated `vpngate` network
  namespace, where OpenVPN is connected to a volunteer VPN Gate relay. The exit
  IP is therefore the volunteer's residential IP, not the Codespace's datacenter
  IP.

## Egress through VPN Gate

Only Xray's outbound traffic enters the `vpngate` namespace. The Codespace's own
traffic -- the srv.us SSH reverse tunnel, sshd, the devcontainer -- stays in the
host namespace with its normal routes, so the control plane cannot be broken by
a VPN failure.

- `vpngate-select.py` fetches `https://www.vpngate.net/api/iphone/`, prefers
  Japan/US servers, ranks by the API-reported ping (then speed/score), and writes
  the selected OpenVPN profile to `.node-state/vpngate/current.ovpn`.
- `vpngate-netns.sh` creates/repairs the namespace, the veth pair
  (`10.200.0.1` host / `10.200.0.2` namespace) and the namespace resolver.
- `vpngate-supervisor.sh` starts microsocks inside the namespace and OpenVPN with
  `--redirect-gateway def1`. Every 20 s it checks the tunnel device and its
  `0.0.0.0/1` route, the SOCKS port and TCP egress; after two failed checks it
  bans the current server and
  switches to the next one. The ban list is a short rolling window (8 entries).
- `bootstrap.sh` starts the supervisor and makes Xray's only outbound
  `socks 10.200.0.2:1080`. If no tunnel is up, requests fail closed (no direct
  fallback), which keeps traffic from leaking around the VPN.

Status:

```bash
cat .node-state/vpngate/status.json     # selected server + observed exit IP
tail -f .node-state/vpngate/supervisor.log
ip netns exec vpngate curl -s https://ipinfo.io/json
```

VPN Gate is a volunteer relay pool: expect slow servers, busy servers and
occasional churn; the supervisor rotates on failure. The profiles are TCP or
UDP to non-standard ports, and microsocks handles TCP only, so UDP/QUIC flows
through the proxy are not carried.

## Files

- `.devcontainer/Dockerfile` -- installs Xray, OpenVPN, microsocks and the tunnel dependencies.
- `.devcontainer/bootstrap.sh` -- generates credentials, config and the link; starts services.
- `.devcontainer/supervisor.sh` -- keeps Xray and the srv.us tunnel alive.
- `.devcontainer/vpngate-select.py` -- fetches and ranks VPN Gate OpenVPN profiles.
- `.devcontainer/vpngate-netns.sh` -- creates the isolated egress namespace.
- `.devcontainer/vpngate-supervisor.sh` -- starts/health-checks/rotates the VPN Gate tunnel.
- `.node-state/` -- local credentials and logs (gitignored).
- `VLESS-LINK.txt` -- generated import link (gitignored).

## Network tuning

The container runs privileged so `bootstrap.sh` can raise kernel socket buffers
(`rmem_max`/`wmem_max` to 16 MiB, TCP read/write autotuning to 16 MiB,
`tcp_max_syn_backlog`/`somaxconn` to 8192, MTU probing, etc.) and keep Cubic.
Tuning is best effort and reapplied by the supervisor.

## Caveats

- One node per Codespace. The link changes if the Codespace is rebuilt or recreated.
- The node is offline while the Codespace is stopped; Codespaces stop after their idle timeout.
- srv.us is a free third-party relay that terminates TLS; it can see connection
  metadata. VPN Gate volunteers terminate the outbound leg and can see traffic
  metadata (and, because VLESS adds no inner encryption, the traffic itself).
  Do not use this chain for anything where that trust model is unacceptable.
- Using Codespaces as a VPN exit is outside GitHub's intended development use,
  and VPN Gate's terms prohibit abusive traffic. Understand both before use.
