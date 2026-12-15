# Architecture

This document describes how the two nodes share one Codespace and one public
endpoint, and what happens when parts fail.

## Goals

- Two simultaneously usable VLESS nodes with different egress types.
- One public HTTPS hostname and one TLS certificate for both.
- No inbound port on the Codespace.
- The control plane (SSH tunnel, nginx, direct outbound) must not depend on
  VPN Gate health.
- Residential traffic must fail closed, never leak around the VPN.

## Components

| Component | Runs in | Responsibility |
| --- | --- | --- |
| srv.us | Third-party relay | Terminates TLS, exposes `https://<key>.srv.us`, forwards to the SSH tunnel |
| `srvus-tunnel.sh` | Host namespace | Keeps `ssh -R 1:localhost:80 srv.us` connected |
| nginx | Host namespace | Matches the two exact WS paths and proxies to local Xray |
| Xray (main) | Host namespace | Two VLESS WS inbounds, tag-based routing, `freedom` and SOCKS outbounds |
| `vpngate` netns | Isolated namespace | Holds OpenVPN and the Xray SOCKS listener used by the residential outbound |
| Xray SOCKS | `vpngate` netns | SOCKS5 with UDP ASSOCIATE, bound to `10.200.0.2:1080` |
| OpenVPN | `vpngate` netns | Connects to a VPN Gate relay, installs `0.0.0.0/1` + `128.0.0.0/1` |
| `supervisor.sh` | Host namespace | Re-runs bootstrap every 30 s, probes the public path, restarts the tunnel after two failures |
| `vpngate-supervisor.sh` | Host namespace | Selects servers, starts/checks OpenVPN and SOCKS, rotates unhealthy relays |

## Request flow

### Direct node

```text
client --VLESS+WS+TLS--> srv.us --> sshd/tunnel --> nginx :80
  --/xr-direct-...--> Xray :10000 (vless-direct-in)
  --routing rule--> outbound "direct" (freedom)
  --> Codespace datacenter network --> destination
```

### Residential node

```text
client --VLESS+WS+TLS--> srv.us --> sshd/tunnel --> nginx :80
  --/xr-residential-...--> Xray :10001 (vless-residential-in)
  --routing rule--> outbound "residential" (socks 10.200.0.2:1080)
  --> veth --> vpngate netns Xray SOCKS
  --> OpenVPN tun0 --> VPN Gate volunteer --> destination
```

DNS-over-UDP takes the same path: the client's UDP DNS payload is carried by
VLESS to the residential inbound, then through the SOCKS UDP association and
out of `tun0`.

## Public endpoint and paths

- `bootstrap.sh` creates or reuses a dedicated ed25519 key at
  `.node-state/id_ed25519_srvus`. srv.us derives the stable public hostname from
  that key, so reconnects reuse the same hostname.
- The tunnel script runs `ssh -R 1:localhost:80 srv.us` in a lock-protected
  loop. srv.us terminates TLS and forwards HTTP to the local nginx.
- nginx includes `snippets/srvus-vless.conf` in the default server. The snippet
  contains exactly two `location = <path>` blocks, one per node, each proxying
  the WebSocket upgrade to the matching local Xray port.
- Xray returns HTTP 400 to a plain GET on a VLESS WebSocket path. The supervisor
  uses that as a cheap liveness probe: `400` means the path reached Xray.

## Credentials and state

`.node-state/` is gitignored and mode `700`. It contains:

| File | Purpose |
| --- | --- |
| `id_ed25519_srvus` | Dedicated srv.us key; determines the public hostname |
| `uuid-direct`, `uuid-residential` | VLESS client UUIDs |
| `wspath-direct`, `wspath-residential` | Random WebSocket paths |
| `srvus-tunnel.sh` | Generated tunnel loop |
| `srvus.log`, `xray.log`, `supervisor.log` | Service logs |
| `tunnel-unreachable.count` | Consecutive failed public probes |
| `vpngate/` | Selection metadata, OpenVPN profile, PID, status, bans, logs |
| `VLESS-LINK.txt` (repository root) | Both import links, mode `600` |

`bootstrap.sh` only generates a value when its file is missing. That is why
normal restarts keep the same links. Deleting `.node-state/` or recreating the
Codespace rotates the key, UUIDs and paths.

## Isolation and failure behavior

- The host namespace keeps its normal routing. The `vpngate` namespace has no
  default route until OpenVPN installs one, so residential requests fail closed
  when the tunnel is down.
- The Veth pair is `10.200.0.1/30` on the host and `10.200.0.2/30` in the
  namespace. Host NAT masquerades namespace traffic toward the host's egress
  interface; OpenVPN overrides the namespace default routes.
- Killing or rotating the VPN does not touch the tunnel, nginx, the direct
  outbound or sshd.
- If the public endpoint is unreachable twice in a row, `supervisor.sh` restarts
  the tunnel. Bootstrap also re-creates any missing service.
- If a VPN Gate check fails twice in a row, `vpngate-supervisor.sh` bans the
  current IP and selects another relay. Bans are a rolling window of
  `VPNGATE_MAX_BANNED` entries.

## Restart recovery

Two stateful artifacts survive a container restart even though their runtime
counterparts do not:

- `/run/netns/vpngate` can remain as a stale file. `vpngate-netns.sh` removes it
  before recreating the namespace.
- A SOCKS process from the previous namespace can still match `pgrep` while
  being unreachable from the new namespace. `vpngate-supervisor.sh` checks the
  actual TCP listener and restarts the process when needed.

Supervisor locks live in `/tmp` and are released when processes die. A killed
supervisor cannot leave its lock held, because children close fd 9.

## Trust model

```text
client --TLS--> srv.us (sees metadata, forwards plaintext VLESS)
       --VLESS--> Codespace (sees traffic in the clear after VLESS)
       --OpenVPN--> VPN Gate volunteer (sees traffic that is not otherwise encrypted)
       --> destination
```

- There is no inner VLESS encryption. Anything not encrypted by the application
  itself is visible to srv.us, the Codespace, and, for the residential node, the
  VPN Gate volunteer.
- The direct node avoids the volunteer leg but still relies on srv.us for the
  public connection.
- Both relays are third parties. Use the nodes accordingly.

## Multi-country slot engine (opt-in)

The multi-slot engine is a separate, opt-in data plane. It does not replace the
legacy two-node topology until `VPN_SLOT_APPLY=1` is used.

### Isolation model

```text
host namespace
  xray (slots.json)                one loopback VLESS inbound per country
    |  socks outbound
    +--> netns-us  10.210.0.2:10800  Xray SOCKS (TCP + UDP) -> OpenVPN tun0
    +--> netns-jp  10.210.1.2:10801  Xray SOCKS (TCP + UDP) -> OpenVPN tun0
    +--> netns-ca  10.210.2.2:10802  Xray SOCKS (TCP + UDP) -> OpenVPN tun0

  one srv.us tunnel + one SSH key + one hostname per slot
  per-slot state: /var/lib/vpn-slots/<country>/
```

- Each slot owns a distinct /30 veth subnet, namespace name, Xray SOCKS port,
  OpenVPN PID, and lock. A fault in one slot cannot stop an adjacent slot.
- The namespace resolver is `/etc/netns/<ns>/resolv.conf`; it never inherits
  the Codespace resolver. The SOCKS listener has UDP ASSOCIATE enabled so a
  client DNS query stays inside the tunnel.
- On any local failure the engine removes the default route, stops the SOCKS
  listener and OpenVPN, writes `FAIL_CLOSED`, and returns an error. There is no
  host-route fallback.
- State files are mode `600`, state directories mode `700`, and the generated
  Xray config is mode `600`. Public links are written to `SLOT-LINKS.txt`
  (gitignored, mode `600`).

### Slot state machine

```text
STOPPED -> PROBING -> STARTING -> HEALTHY
                    \-> BANNED -> FAIL_CLOSED
HEALTHY -> DEGRADED -> (cached failover | PROBING)
```

- `PROBING` runs TCP, handshake and throughput stages.
- `STARTING` launches OpenVPN and waits for the process, default route, SOCKS
  listener, UDP DNS and TCP health checks.
- `HEALTHY` keeps the champion; a challenger must beat the champion by 20% for
  five minutes before promotion.
- `BANNED` records a relay fault with a TTL; local `netns`, `route`, `socks`,
  `dns` and `config` faults are never written to `banned.json`.
- `FAIL_CLOSED` is explicit and is the only outcome when no relay passes.

### Throughput and DNS path

The prober's stage 3 performs a 2 MB `curl` transfer from inside a throwaway
probe namespace after a real handshake. It records `time_starttransfer`
(TTFB), total time, bytes and Mbps. The probe namespace uses a separate
`10.250.x.0/30` subnet and is destroyed after the probe.

The host Xray outbound is a SOCKS outbound to the slot namespace. VLESS UDP
payloads (including DNS/53) traverse that SOCKS association to the slot's Xray
SOCKS listener, then the OpenVPN `tun0`. No host resolver or host default route
is involved.
