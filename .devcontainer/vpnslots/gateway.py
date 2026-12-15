"""Gateway layer: per-slot srv.us tunnels and Xray VLESS ingress.

Each slot gets its own SSH key, public hostname, UUID, WebSocket path, local
Xray inbound, and SOCKS outbound into the slot namespace. The generated Xray
config is written under the state root (mode 600) and can be validated before
anything is applied. ``render`` is safe; ``apply`` is opt-in.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import signal
import subprocess
import time
import uuid as uuidlib
from pathlib import Path
from typing import Iterable

from .config import SlotConfig
from .netns import run
from .state import read_json, write_json, write_text

STATE_ROOT = Path("/var/lib/vpn-slots")
LIVE_XRAY = Path("/usr/local/etc/xray/slots.json")
TUNNEL_HOST_RE = re.compile(r"https://([a-z0-9]+\.srv\.us)")


def _slot_secret(slot: SlotConfig, name: str, default: str = "") -> str:
    path = slot.state_dir / name
    try:
        return path.read_text(encoding="utf-8").strip()
    except OSError:
        return default


def ensure_credentials(slot: SlotConfig) -> dict[str, str]:
    slot.ensure()
    values = {}
    uuid_path = slot.state_dir / "uuid"
    if not uuid_path.exists():
        write_text(uuid_path, str(uuidlib.uuid4()))
    values["uuid"] = uuid_path.read_text().strip()

    path_file = slot.state_dir / "wspath"
    if not path_file.exists():
        write_text(path_file, f"/vless-{slot.country.lower()}-{uuidlib.uuid4().hex[:12]}")
    values["wspath"] = path_file.read_text().strip()

    if not slot.key_file.exists():
        res = run(["ssh-keygen", "-t", "ed25519", "-N", "", "-q", "-f", str(slot.key_file)])
        if res.returncode != 0:
            raise RuntimeError(res.stderr.strip() or "ssh-keygen failed")
        os.chmod(slot.key_file, 0o600)
    values["key"] = str(slot.key_file)
    return values


def make_link(slot: SlotConfig, hostname: str | None = None) -> str:
    creds = ensure_credentials(slot)
    host = hostname or read_hostname(slot)
    if not host:
        raise RuntimeError(f"{slot.country}: no srv.us hostname yet")
    path = creds["wspath"].lstrip("/")
    return (
        f"vless://{creds['uuid']}@{host}:443?encryption=none&security=tls"
        f"&sni={host}&alpn=http%2F1.1&fp=chrome&type=ws&host={host}"
        f"&path=%2F{path}#srvus-{slot.country}"
    )


def read_hostname(slot: SlotConfig) -> str:
    try:
        bare = slot.hostname_file.read_text(encoding="utf-8").strip()
        if re.fullmatch(r"[a-z0-9]+\.srv\.us", bare):
            return bare
        match = TUNNEL_HOST_RE.search(bare)
        if match:
            host = match.group(1)
            write_text(slot.hostname_file, host + "\n")
            return host
    except OSError:
        pass
    for path in (slot.hostname_file, slot.tunnel_log):
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        match = TUNNEL_HOST_RE.search(text)
        if match:
            host = match.group(1)
            if not slot.hostname_file.exists():
                write_text(slot.hostname_file, host + "\n")
            return host
    return ""


def xray_config(slots: Iterable[SlotConfig]) -> dict:
    inbounds = []
    outbounds = []
    rules = []
    for slot in slots:
        creds = ensure_credentials(slot)
        tag_in = f"slot-{slot.country.lower()}-in"
        tag_out = f"slot-{slot.country.lower()}-socks"
        inbounds.append({
            "tag": tag_in,
            "listen": "127.0.0.1",
            "port": slot.xray_port,
            "protocol": "vless",
            "settings": {
                "clients": [{"id": creds["uuid"]}],
                "decryption": "none",
            },
            "streamSettings": {
                "network": "ws",
                "wsSettings": {"path": creds["wspath"]},
            },
        })
        outbounds.append({
            "tag": tag_out,
            "protocol": "socks",
            "settings": {
                "servers": [{"address": slot.ns_ip, "port": slot.socks_port}],
            },
        })
        rules.append({
            "type": "field",
            "inboundTag": [tag_in],
            "outboundTag": tag_out,
        })
    return {
        "log": {"loglevel": "warning"},
        "inbounds": inbounds,
        "outbounds": outbounds,
        "routing": {"rules": rules},
    }


def render(slots: list[SlotConfig], root: Path = STATE_ROOT) -> Path:
    root.mkdir(parents=True, exist_ok=True)
    os.chmod(root, 0o700)
    path = root / "xray.json"
    write_json(path, xray_config(slots))
    return path


def validate(config_path: Path) -> tuple[bool, str]:
    res = run(["xray", "run", "-test", "-c", str(config_path)], timeout=30)
    output = (res.stdout + res.stderr).strip()
    return res.returncode == 0, output


def tunnel_script(slot: SlotConfig) -> Path:
    ensure_credentials(slot)
    path = slot.state_dir / "tunnel.sh"
    log = shlex.quote(str(slot.tunnel_log))
    host_file = shlex.quote(str(slot.hostname_file))
    body = f"""#!/bin/bash
exec 9>{shlex.quote(str(slot.state_dir / "tunnel.lock"))}
flock -n 9 || exit 0
umask 077
touch {log} {host_file}
chmod 600 {log} {host_file} 2>/dev/null || true
while :; do
  ssh -T -i {shlex.quote(str(slot.key_file))} \\
    -o IdentitiesOnly=yes \\
    -o StrictHostKeyChecking=accept-new \\
    -o UserKnownHostsFile={shlex.quote(str(slot.state_dir / "known_hosts"))} \\
    -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \\
    -o ConnectTimeout=15 -o ExitOnForwardFailure=yes \\
    -R 1:localhost:{slot.xray_port} srv.us 2>&1 | \
  while IFS= read -r line; do
    host="$(printf '%s\\n' "$line" | grep -oE 'https://[a-z0-9]+[.]srv[.]us' | head -n1 || true)"
    if [ -n "$host" ]; then printf '%s\\n' "${{host#https://}}" > {host_file}; chmod 600 {host_file}; fi
    printf '%s\\n' "$line" | sed -E 's#https://[a-z0-9]+[.]srv[.]us#https://<redacted>.srv.us#g' >> {log}
  done
  sleep 3
done
"""
    write_text(path, body)
    os.chmod(path, 0o700)
    return path


def tunnel_pid(slot: SlotConfig) -> int:
    try:
        return int((slot.state_dir / "tunnel.pid").read_text().strip())
    except (OSError, ValueError):
        return 0


def tunnel_alive(slot: SlotConfig) -> bool:
    pid = tunnel_pid(slot)
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


def start_tunnel(slot: SlotConfig) -> int:
    if tunnel_alive(slot):
        return tunnel_pid(slot)
    script = tunnel_script(slot)
    log = open(slot.tunnel_log, "ab")
    proc = subprocess.Popen(
        [str(script)],
        stdin=subprocess.DEVNULL,
        stdout=log,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    log.close()
    write_text(slot.state_dir / "tunnel.pid", f"{proc.pid}\n")
    return proc.pid


def stop_tunnel(slot: SlotConfig) -> None:
    pid = tunnel_pid(slot)
    if pid > 0:
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(os.getpgid(pid), sig)
            except OSError:
                try:
                    os.kill(pid, sig)
                except OSError:
                    pass
            time.sleep(0.5)
            if not tunnel_alive(slot):
                break
    (slot.state_dir / "tunnel.pid").unlink(missing_ok=True)


def start_tunnels(slots: list[SlotConfig]) -> dict[str, int]:
    out = {}
    for slot in slots:
        out[slot.country] = start_tunnel(slot)
    return out


def stop_tunnels(slots: list[SlotConfig]) -> None:
    for slot in slots:
        stop_tunnel(slot)


def wait_hostnames(slots: list[SlotConfig], timeout: int = 60) -> dict[str, str]:
    deadline = time.time() + timeout
    result: dict[str, str] = {}
    while time.time() < deadline and len(result) < len(slots):
        for slot in slots:
            if slot.country in result:
                continue
            host = read_hostname(slot)
            if host:
                result[slot.country] = host
        time.sleep(1)
    return result


def _xray_pids(config_path: Path) -> list[int]:
    res = run(["pgrep", "-f", f"xray run -c {config_path}"])
    pids = []
    for token in res.stdout.split():
        try:
            pids.append(int(token))
        except ValueError:
            pass
    return pids


def start_xray(config_path: Path, log_path: Path | None = None) -> int:
    for pid in _xray_pids(config_path):
        try:
            os.kill(pid, 15)
        except OSError:
            pass
    time.sleep(0.5)
    log_path = log_path or (config_path.parent / "xray.log")
    log = open(log_path, "ab")
    proc = subprocess.Popen(
        ["xray", "run", "-c", str(config_path)],
        stdin=subprocess.DEVNULL,
        stdout=log,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    log.close()
    return proc.pid


def stop_xray(config_path: Path) -> None:
    for pid in _xray_pids(config_path):
        try:
            os.kill(pid, 15)
        except OSError:
            pass


def status(slots: list[SlotConfig]) -> list[dict]:
    out = []
    for slot in slots:
        status = read_json(slot.status_json, {}) or {}
        out.append({
            "country": slot.country,
            "state": status.get("state", "UNKNOWN"),
            "reason": status.get("reason", ""),
            "relay": status.get("relay", ""),
            "score": status.get("score"),
            "recovery_seconds": status.get("recovery_seconds"),
            "hostname": read_hostname(slot),
            "tunnel": tunnel_alive(slot),
            "socks_listener": f"{slot.ns_ip}:{slot.socks_port}",
            "updated": status.get("updated"),
        })
    return out


def write_links(slots: list[SlotConfig], path: Path) -> int:
    lines = []
    for slot in slots:
        try:
            lines.append(f"# {slot.country}\n{make_link(slot)}\n")
        except RuntimeError:
            lines.append(f"# {slot.country}: hostname not ready\n")
    write_text(path, "\n".join(lines))
    return len(lines)
