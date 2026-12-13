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
                                                          freedom outbound
                                                                  |
                                                         Codepace egress -> internet
```

- The Codespace has no inbound port, so it opens an outbound SSH reverse tunnel
  to `srv.us`. srv.us terminates TLS with a valid certificate and forwards
  requests down the tunnel to Xray's WebSocket listener on `127.0.0.1:10000`.
- The public hostname is derived from the Codespace's SSH key, so it is stable
  across tunnel reconnects while the Codespace exists.
- VLESS carries no inner encryption (TLS is terminated by srv.us), so CPU
  overhead is minimal. The exit IP is the Codespace's own datacenter egress.

## Files

- `.devcontainer/Dockerfile` -- installs Xray and the tunnel dependencies.
- `.devcontainer/bootstrap.sh` -- generates credentials, config and the link; starts services.
- `.devcontainer/supervisor.sh` -- keeps Xray and the tunnel alive.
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
  metadata. Do not use it for anything where that trust model is unacceptable.
- Using Codespaces as a VPN exit is outside GitHub's intended development use.
