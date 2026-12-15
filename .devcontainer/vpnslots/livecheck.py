"""End-to-end live check through the public srv.us hostname.

For each slot this starts a temporary local Xray client that speaks the real
VLESS+WS+TLS path, then checks:

* the public hostname resolves;
* a SOCKS request reaches the destination through the slot's relay;
* a UDP DNS query to 1.1.1.1 survives the VLESS -> SOCKS UDP -> OpenVPN path.

Secrets are read from state but never printed or written to the evidence file.
"""

from __future__ import annotations

import json
import os
import random
import socket
import struct
import subprocess
import tempfile
import time
from pathlib import Path

from .config import SlotConfig
from .gateway import ensure_credentials, read_hostname
from .netns import run
from .state import read_json, write_json


def _dns_query(port: int, timeout: float = 8.0) -> bool:
    tid = random.getrandbits(16)
    packet = struct.pack("!HHHHHH", tid, 0x0100, 1, 0, 0, 0)
    for label in "example.com".split("."):
        packet += bytes([len(label)]) + label.encode()
    packet += b"\x00" + struct.pack("!HH", 1, 1)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(timeout)
    try:
        sock.sendto(packet, ("127.0.0.1", port))
        response, _ = sock.recvfrom(2048)
    except OSError:
        return False
    finally:
        sock.close()
    return len(response) > 12 and response[:2] == packet[:2]


def _client_config(slot: SlotConfig, host: str, uuid: str, wspath: str,
                   socks_port: int, dns_port: int) -> dict:
    return {
        "log": {"loglevel": "warning"},
        "inbounds": [
            {
                "tag": "socks-in",
                "listen": "127.0.0.1",
                "port": socks_port,
                "protocol": "socks",
                "settings": {"auth": "noauth", "udp": True},
            },
            {
                "tag": "dns-in",
                "listen": "127.0.0.1",
                "port": dns_port,
                "protocol": "dokodemo-door",
                "settings": {"address": "1.1.1.1", "port": 53, "network": "udp"},
            },
        ],
        "outbounds": [{
            "tag": "vless-out",
            "protocol": "vless",
            "settings": {
                "vnext": [{
                    "address": host,
                    "port": 443,
                    "users": [{"id": uuid, "encryption": "none"}],
                }],
            },
            "streamSettings": {
                "network": "ws",
                "security": "tls",
                "tlsSettings": {
                    "serverName": host,
                    "allowInsecure": False,
                    "alpn": ["http/1.1"],
                    "fingerprint": "chrome",
                },
                "wsSettings": {
                    "path": wspath,
                    "headers": {"Host": host},
                },
            },
        }],
    }


def check_slot(slot: SlotConfig, *, offset: int = 0) -> dict:
    host = read_hostname(slot)
    result = {
        "country": slot.country,
        "hostname_resolves": False,
        "socks_exit": "",
        "exit_country": "",
        "expected_relay": "",
        "dns_udp": False,
        "e2e_ttfb_ms": 0,
        "e2e_mbps": 0.0,
        "e2e_bytes": 0,
        "error": "",
    }
    if not host:
        result["error"] = "no hostname"
        return result
    try:
        socket.getaddrinfo(host, 443)
        result["hostname_resolves"] = True
    except OSError as exc:
        result["error"] = f"DNS: {exc}"
        return result

    creds = ensure_credentials(slot)
    current = read_json(slot.current_json, {}) or {}
    result["expected_relay"] = current.get("ip", "")
    socks_port = 22100 + offset
    dns_port = 22200 + offset
    with tempfile.TemporaryDirectory(prefix=f"vpnslots-live-{slot.country.lower()}-") as tmp:
        config_path = Path(tmp) / "client.json"
        config_path.write_text(json.dumps(_client_config(
            slot, host, creds["uuid"], creds["wspath"], socks_port, dns_port,
        )))
        config_path.chmod(0o600)
        test = run(["xray", "run", "-test", "-c", str(config_path)], timeout=20)
        if test.returncode != 0:
            result["error"] = "client config rejected"
            return result
        log = open(Path(tmp) / "client.log", "ab")
        proc = subprocess.Popen(
            ["xray", "run", "-c", str(config_path)],
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        log.close()
        try:
            for _ in range(40):
                try:
                    with socket.create_connection(("127.0.0.1", socks_port), timeout=0.5):
                        break
                except OSError:
                    time.sleep(0.2)
            env = {k: v for k, v in os.environ.items()
                   if k.lower() not in {"http_proxy", "https_proxy", "all_proxy"}}
            curl = subprocess.run(
                ["curl", "-sS", "--socks5-hostname", f"127.0.0.1:{socks_port}",
                 "-m", "25", "https://api.ipify.org"],
                capture_output=True, text=True, env=env, timeout=30,
            )
            if curl.returncode == 0:
                result["socks_exit"] = curl.stdout.strip()
            else:
                result["error"] = (curl.stderr or "socks request failed").strip()[:160]
            # srv.us and public geo/echo endpoints are occasionally slow or
            # reset; retry a couple of times before recording a failed check.
            for attempt in range(3):
                info = subprocess.run(
                    ["curl", "-sS", "--socks5-hostname", f"127.0.0.1:{socks_port}",
                     "-m", "25", "https://ipinfo.io/json"],
                    capture_output=True, text=True, env=env, timeout=30,
                )
                if info.returncode == 0:
                    try:
                        payload = json.loads(info.stdout)
                        result["socks_exit"] = payload.get("ip", result["socks_exit"])
                        result["exit_country"] = str(payload.get("country", "")).upper()
                    except ValueError:
                        pass
                if result["exit_country"]:
                    break
                time.sleep(1)
            for attempt in range(2):
                speed = subprocess.run(
                    ["curl", "-sS", "--socks5-hostname", f"127.0.0.1:{socks_port}",
                     "-m", "30", "-o", "/dev/null",
                     "-w", "%{time_starttransfer} %{time_total} %{size_download}",
                     "https://speed.cloudflare.com/__down?bytes=2000000"],
                    capture_output=True, text=True, env=env, timeout=35,
                )
                if speed.returncode == 0:
                    parts = speed.stdout.split()
                    if len(parts) == 3:
                        ttfb, total, size = parts
                        result["e2e_ttfb_ms"] = int(float(ttfb) * 1000)
                        result["e2e_bytes"] = int(float(size))
                        if float(total) > 0:
                            result["e2e_mbps"] = round(result["e2e_bytes"] * 8 / float(total) / 1_000_000, 2)
                if result["e2e_bytes"] >= 500_000:
                    break
                time.sleep(1)
            for attempt in range(3):
                if _dns_query(dns_port):
                    result["dns_udp"] = True
                    break
                time.sleep(0.5)
        finally:
            try:
                os.killpg(os.getpgid(proc.pid), 15)
            except OSError:
                pass
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(os.getpgid(proc.pid), 9)
                except OSError:
                    pass
    return result


def run_live(slots: list[SlotConfig], out: Path | None = None) -> dict:
    rows = []
    for i, slot in enumerate(slots):
        row = check_slot(slot, offset=i * 2)
        row["exit_matches_country"] = row["exit_country"] == slot.country
        row["exit_matches_relay"] = bool(
            row["socks_exit"] and row["expected_relay"]
            and row["socks_exit"] == row["expected_relay"]
        )
        rows.append(row)
        print(f"[live] {slot.country}: hostname={row['hostname_resolves']} "
              f"exit={row['socks_exit'] or '-'} country={row['exit_country'] or '-'} "
              f"dns_udp={row['dns_udp']} country_match={row['exit_matches_country']} "
              f"e2e={row['e2e_mbps']}Mbps/{row['e2e_ttfb_ms']}ms {row['error']}")
    payload = {"generated": int(time.time()), "slots": rows}
    out = out or (slots[0].state_root / "live-e2e.json")
    write_json(out, payload)
    return payload
