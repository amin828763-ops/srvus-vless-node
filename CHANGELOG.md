# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-12-15

### Added

- Dual-egress design: one srv.us tunnel serves a direct node and a residential
  node on separate WebSocket paths.
- Xray routing that maps each inbound tag to `freedom` or the namespace SOCKS
  outbound.
- UDP-capable Xray SOCKS server inside the `vpngate` namespace.
- `verify.sh` end-to-end checks for both exits, UDP DNS and latency probes.
- Public-endpoint watchdog with automatic tunnel restart.
- Docs, CI, issue and pull-request templates, and repository metadata.

### Changed

- The devcontainer image installs nginx for path demultiplexing.
- Supervisors use flock files as the source of truth instead of process names.

### Fixed

- Stale `/run/netns/vpngate` entries after a container restart.
- Orphaned SOCKS processes from a previous namespace being treated as live.
- Supervisor locks surviving a killed supervisor through inherited file
  descriptors.

## [0.1.0] - 2026-12-14

### Added

- Initial one-click srv.us VLESS node for GitHub Codespaces.
- VPN Gate namespace, OpenVPN tunnel and server rotation.
