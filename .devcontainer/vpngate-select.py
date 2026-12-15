#!/usr/bin/env python3
"""Pick a VPN Gate relay and write its OpenVPN profile.

The default mode preserves the legacy metadata-only contract used by
vpngate-supervisor.sh. The ``--active`` mode runs the measured prober ladder
from the vpnslots package: TCP reachability, a capped real OpenVPN handshake,
and a timed 2 MB transfer. Only a relay that passes all stages is promoted.

Data source: https://www.vpngate.net/api/iphone/ (CSV, last column is the
base64-encoded OpenVPN client profile).

Note: the VPN Gate profiles do not contain a default route or DNS settings, so
vpngate-supervisor.sh starts OpenVPN with --redirect-gateway def1 and the
vpngate namespace gets its own resolver (see vpngate-netns.sh).
"""

import argparse
import base64
import csv
import json
import os
import re
import sys
import time
import urllib.request

API_URL = "https://www.vpngate.net/api/iphone/"
UA = "srvus-vless-node/1.0 (+https://github.com/amin828763-ops/srvus-vless-node)"


def fetch_rows(timeout):
    req = urllib.request.Request(API_URL, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read().decode("utf-8", "replace")

    rows = []
    for line in raw.splitlines():
        line = line.strip()
        if not line or line.startswith("*") or line.startswith("#"):
            continue
        try:
            fields = next(csv.reader([line]))
        except csv.Error:
            continue
        if len(fields) < 15:
            continue
        rows.append(fields)
    return rows


def to_int(value):
    try:
        return int(float(value))
    except (TypeError, ValueError):
        return -1


def parse_row(fields):
    (hostname, ip, score, ping, speed, country_long, country_short,
     sessions, uptime, users, traffic, log_type, operator, message, b64) = fields[:15]
    return {
        "hostname": hostname,
        "ip": ip,
        "score": to_int(score),
        "ping": to_int(ping),
        "speed": to_int(speed),
        "country": country_short.upper(),
        "country_long": country_long,
        "sessions": to_int(sessions),
        "operator": operator,
        "config_b64": b64.strip(),
    }


def decode_config(b64):
    try:
        return base64.b64decode(b64, validate=False).decode("utf-8", "replace")
    except Exception:
        return ""


def valid_config(text):
    return "remote " in text and "client" in text and "dev " in text


def main():
    ap = argparse.ArgumentParser(description="Select a VPN Gate OpenVPN profile")
    ap.add_argument("--country", default="JP,US",
                    help="comma-separated preferred country codes (default: JP,US)")
    ap.add_argument("--exclude-file", help="file with one banned IP per line")
    ap.add_argument("--out", required=True, help="where to write the .ovpn profile")
    ap.add_argument("--timeout", type=int, default=40, help="API timeout in seconds")
    ap.add_argument("--active", action="store_true",
                    help="use the measured TCP/handshake/throughput ladder")
    ap.add_argument("--top-n", type=int, default=6,
                    help="handshake candidates in --active mode")
    args = ap.parse_args()

    if args.active:
        return active_select(args)

    banned = set()
    if args.exclude_file:
        try:
            with open(args.exclude_file, encoding="utf-8") as fh:
                banned = {line.strip() for line in fh if line.strip()}
        except FileNotFoundError:
            pass

    preferred = {c.strip().upper() for c in args.country.split(",") if c.strip()}

    try:
        servers = [parse_row(row) for row in fetch_rows(args.timeout)]
    except Exception as exc:  # noqa: BLE001 - report and fail cleanly
        print(f"vpngate-select: API request failed: {exc}", file=sys.stderr)
        return 1

    servers = [s for s in servers if s["ping"] > 0 and s["speed"] > 0]
    if not servers:
        print("vpngate-select: no usable servers in the API response", file=sys.stderr)
        return 1

    def rank(server):
        return (
            0 if server["country"] in preferred else 1,
            server["ping"],
            -server["speed"],
            -server["score"],
        )

    pool = [s for s in servers if s["ip"] not in banned]
    if not pool:
        # Every candidate is banned (the ban list is a short rolling window).
        pool = servers
    pool.sort(key=rank)

    choice = None
    config = ""
    for candidate in pool:
        text = decode_config(candidate["config_b64"])
        if valid_config(text):
            choice, config = candidate, text
            break

    if choice is None:
        print("vpngate-select: no candidate had a decodable OpenVPN profile",
              file=sys.stderr)
        return 1

    tmp = args.out + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(config)
        if not config.endswith("\n"):
            fh.write("\n")
    os.replace(tmp, args.out)
    os.chmod(args.out, 0o600)

    remote = re.search(r"^remote\s+(\S+)\s+(\d+)", config, re.MULTILINE)
    proto = re.search(r"^proto\s+(\S+)", config, re.MULTILINE)
    dns = re.findall(r"^dhcp-option\s+DNS\s+(\S+)", config, re.MULTILINE)

    meta = {
        "hostname": choice["hostname"],
        "ip": choice["ip"],
        "country": choice["country"],
        "country_long": choice["country_long"],
        "operator": choice["operator"],
        "ping_ms": choice["ping"],
        "speed_bps": choice["speed"],
        "score": choice["score"],
        "sessions": choice["sessions"],
        "proto": proto.group(1) if proto else "unknown",
        "remote_port": int(remote.group(2)) if remote else 0,
        "dns": dns,
    }
    print(json.dumps(meta))
    return 0


def active_select(args):
    """Measured selection for one country; writes the winning profile."""
    from vpnslots.api import fetch_candidates, rank_candidates
    from vpnslots.config import COUNTRY_INDEX, make_slot
    from vpnslots.prober import probe_candidates
    from vpnslots.state import write_json

    countries = [c.strip().upper() for c in args.country.split(",") if c.strip()]
    if len(countries) != 1:
        print("vpngate-select: --active requires exactly one country", file=sys.stderr)
        return 2
    country = countries[0]
    banned = set()
    if args.exclude_file:
        try:
            with open(args.exclude_file, encoding="utf-8") as fh:
                banned = {line.strip() for line in fh if line.strip()}
        except FileNotFoundError:
            pass
    slot = make_slot(country, COUNTRY_INDEX[country])
    slot.ensure()
    try:
        candidates = rank_candidates(
            fetch_candidates(country, timeout=args.timeout),
            banned=banned,
        )
    except Exception as exc:  # noqa: BLE001
        print(f"vpngate-select: API request failed: {exc}", file=sys.stderr)
        return 1
    if not candidates:
        print(f"vpngate-select: no {country} candidates", file=sys.stderr)
        return 1
    results = probe_candidates(
        slot, candidates,
        top_n=args.top_n,
        log=lambda message: print(message, file=sys.stderr),
    )
    winner = next((r for r in results if r.handshake_ok), None)
    if winner is None:
        print("vpngate-select: no candidate passed the measured ladder", file=sys.stderr)
        return 1
    candidate = next(c for c in candidates
                     if c.fingerprint == winner.candidate["fingerprint"])
    tmp = args.out + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(candidate.config_text)
        if not candidate.config_text.endswith("\n"):
            fh.write("\n")
    os.replace(tmp, args.out)
    os.chmod(args.out, 0o600)
    for result in results:
        result.candidate["config_text"] = next(
            (c.config_text for c in candidates
             if c.fingerprint == result.candidate.get("fingerprint")), ""
        )
    write_json(slot.probe_json, {
        "country": country,
        "updated": int(time.time()),
        "results": [r.as_dict() for r in results],
    })
    meta = {
        "hostname": candidate.hostname,
        "ip": candidate.ip,
        "country": candidate.country,
        "country_long": candidate.country_long,
        "operator": candidate.operator,
        "ping_ms": candidate.api_ping,
        "speed_bps": candidate.api_speed,
        "score": candidate.score,
        "sessions": candidate.sessions,
        "proto": candidate.protocol,
        "remote_port": candidate.remote_port,
        "dns": candidate.dns,
        "handshake_s": winner.handshake_s,
        "throughput_mbps": winner.throughput_mbps,
        "ttfb_ms": winner.ttfb_ms,
        "active": True,
    }
    print(json.dumps(meta))
    return 0


if __name__ == "__main__":
    sys.exit(main())
