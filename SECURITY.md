# Security policy

## Supported versions

Security fixes are applied to the `main` branch. Older commits and forks are
not supported.

## Reporting a vulnerability

Please use GitHub's private vulnerability reporting:

<https://github.com/amin828763-ops/srvus-vless-node/security/advisories/new>

Do not open a public issue for a suspected vulnerability.

Include as much of the following as you can:

- affected commit or version;
- a description of the issue and its impact;
- reproduction steps or a proof of concept;
- relevant logs with UUIDs, keys, public hostnames and traffic redacted.

This is a small project maintained on a best-effort basis; there is no response
SLA. You will be credited in the advisory unless you ask otherwise.

## Scope and known design

The following are intentional parts of the design, not vulnerabilities:

- **Both relays are trusted for metadata.** srv.us terminates TLS, and VPN Gate
  volunteers terminate the residential leg. They can observe connection
  metadata and traffic that is not encrypted by the application.
- **No inner VLESS encryption.** TLS ends at srv.us. The payload is not
  end-to-end encrypted by this project.
- **Privileged container.** The devcontainer runs privileged because it creates
  a network namespace, a veth pair, iptables rules and a TUN device.
- **VPN Gate churn and availability.** Volunteer relays fail, throttle and
  disconnect; the supervisor rotates them.
- **Codespaces and VPN Gate terms.** Using Codespaces as a VPN exit is outside
  GitHub's intended development use, and VPN Gate prohibits abusive traffic.
  Complying with both is the operator's responsibility.

Please report behavior that breaks the isolation model instead, for example:

- residential traffic escaping the namespace or bypassing `tun0`;
- the direct outbound being routed through the VPN or the residential outbound
  leaking around a failed tunnel;
- the public endpoint exposing a path or service that should not be reachable;
- secrets or key material being logged, committed or exposed with weak file
  modes;
- command injection or unsafe handling of VPN Gate API data, profiles or
  environment variables.

## Secrets

`.node-state/` contains the srv.us private key, UUIDs and VPN Gate profiles. It
is gitignored and created with mode `700`; `VLESS-LINK.txt` is mode `600`. If a
key or link is exposed, treat the node as compromised, remove `.node-state/`
and bootstrap again to rotate credentials and the public hostname.
