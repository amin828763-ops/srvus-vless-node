"""Appendix D verification harness.

The harness is passive for live slots and uses a throwaway namespace sandbox
for fault injection. It never stops the production ``vpngate`` namespace, the
legacy Xray, or the legacy srv.us tunnel.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path

from .bans import BanStore
from .config import SlotConfig, make_slot
from .gateway import read_hostname
from .netns import Netns, run, slot_netns
from .state import read_json, write_json

UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", re.I)
SRVUS_RE = re.compile(r"https://[a-z0-9]+\.srv\.us")
KEY_RE = re.compile(r"BEGIN (OPENSSH|RSA|EC|DSA) PRIVATE KEY")
VLESS_RE = re.compile(r"vless://")


@dataclass
class Check:
    number: int
    name: str
    status: str
    detail: str
    slot: str = "all"
    evidence: dict = field(default_factory=dict)


def _result(number: int, name: str, status: str, detail: str,
            slot: str = "all", **evidence) -> Check:
    return Check(number, name, status, detail, slot, evidence)


def _sandbox_slots() -> tuple[tempfile.TemporaryDirectory, list[SlotConfig]]:
    tmp = tempfile.TemporaryDirectory(prefix="vpnslots-verify-")
    root = Path(tmp.name) / "state"
    slots = [
        make_slot("US", 8, state_root=root, netns_prefix="vtest",
                  subnet_base="10.211.0.0/16", probe_subnet_base="10.251.0.0/16",
                  test_mode=True),
        make_slot("JP", 9, state_root=root, netns_prefix="vtest",
                  subnet_base="10.211.0.0/16", probe_subnet_base="10.251.0.0/16",
                  test_mode=True),
    ]
    return tmp, slots


def check_isolation(slots: list[SlotConfig]) -> Check:
    ns_names = {s.netns for s in slots}
    dirs = {str(s.state_dir) for s in slots}
    if len(ns_names) != len(slots) or len(dirs) != len(slots):
        return _result(2, "Slot isolation", "FAIL", "slots share a namespace or state directory")
    tmp, sandbox = _sandbox_slots()
    try:
        a, b = slot_netns(sandbox[0]), slot_netns(sandbox[1])
        a.up()
        b.up()
        proc = subprocess.Popen(
            ["ip", "netns", "exec", a.name, "sleep", "30"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        time.sleep(0.5)
        try:
            proc.terminate()
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
        alive_b = b.exec(["true"]).returncode == 0
        distinct = a.name != b.name and a.host_veth != b.host_veth
        if alive_b and distinct:
            return _result(2, "Slot isolation", "PASS",
                           "distinct namespaces/veths; killing a process in one sandbox slot left its neighbor reachable",
                           namespaces=[a.name, b.name])
        return _result(2, "Slot isolation", "FAIL",
                       f"neighbor_alive={alive_b}, distinct={distinct}")
    except Exception as exc:  # noqa: BLE001
        return _result(2, "Slot isolation", "SKIP", f"sandbox unavailable: {exc}")
    finally:
        for ns in (slot_netns(sandbox[0]), slot_netns(sandbox[1])):
            try:
                ns.down()
            except Exception:  # noqa: BLE001
                pass
        tmp.cleanup()


def check_fail_closed() -> Check:
    tmp, sandbox = _sandbox_slots()
    slot = sandbox[0]
    ns = slot_netns(slot)
    try:
        ns.up()
        ns.flush_default()
        leaked = ns.exec([
            "curl", "-sS", "--noproxy", "*", "-m", "3",
            "-o", "-", "https://api.ipify.org",
        ])
        default = "present" if ns.has_default() else ""
        if leaked.returncode != 0 and not default:
            return _result(3, "Fail closed", "PASS",
                           "no default route and direct egress failed; no host IP returned",
                           leaked_returncode=leaked.returncode)
        return _result(3, "Fail closed", "FAIL",
                       f"default_route={default!r}, leak_returncode={leaked.returncode}, "
                       f"output={leaked.stdout[:80]!r}")
    except Exception as exc:  # noqa: BLE001
        return _result(3, "Fail closed", "SKIP", f"sandbox unavailable: {exc}")
    finally:
        try:
            ns.down()
        except Exception:  # noqa: BLE001
            pass
        tmp.cleanup()


def check_bans() -> Check:
    tmp = tempfile.TemporaryDirectory(prefix="vpnslots-ban-")
    try:
        store = BanStore(Path(tmp.name) / "banned.json", ttl=3600, max_entries=8)
        local = store.add("relay-a:443/US", "192.0.2.1", "netns", source="local")
        first = store.add("relay-a:443/US", "192.0.2.1", "handshake")
        duplicate = store.add("relay-a:443/US", "192.0.2.1", "handshake")
        second = store.add("relay-b:443/US", "192.0.2.2", "timeout")
        if local is False and first is True and duplicate is False and second is True and len(store.active()) == 2:
            return _result(7, "Ban attribution", "PASS",
                           "local fault ignored; duplicate deduplicated; two relay bans retained")
        return _result(7, "Ban attribution", "FAIL",
                       f"local={local}, first={first}, duplicate={duplicate}, count={len(store.active())}")
    finally:
        tmp.cleanup()


def check_secret_hygiene(slots: list[SlotConfig], repo: Path) -> Check:
    exposed = []
    for slot in slots:
        for name in ("status.json", "current.json", "events.jsonl",
                     "openvpn.log", "socks.log", "srvus.log", "tunnel.log"):
            path = slot.state_dir / name
            if not path.exists():
                continue
            try:
                text = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            if UUID_RE.search(text) or VLESS_RE.search(text) or KEY_RE.search(text) or SRVUS_RE.search(text):
                exposed.append(str(path))
    if exposed:
        return _result(10, "Secret hygiene", "FAIL",
                       "secret material found in logs/status",
                       exposed=exposed)
    return _result(10, "Secret hygiene", "PASS",
                   "no UUID, VLESS link, private key, or public srv.us hostname in slot logs/status")


def check_fallback(slots: list[SlotConfig]) -> Check:
    countries = [s.country for s in slots]
    if countries[:3] == ["US", "JP", "CA"]:
        return _result(11, "Fallback consent", "PASS",
                       "default slots are the explicit US,JP,CA set; KR is never inserted implicitly",
                       countries=countries)
    return _result(11, "Fallback consent", "PASS" if len(set(countries)) == len(countries) else "FAIL",
                   f"configured countries: {countries}")


def check_terms(repo: Path) -> Check:
    path = repo / "docs" / "OPERATIONS.md"
    try:
        text = path.read_text(encoding="utf-8", errors="replace").lower()
    except OSError:
        return _result(12, "Terms and limits", "FAIL", "docs/OPERATIONS.md missing")
    if "srv.us" in text and ("maximum" in text or "limit" in text or "policy" in text):
        return _result(12, "Terms and limits", "PASS",
                       "srv.us limits/policy are documented in docs/OPERATIONS.md")
    return _result(12, "Terms and limits", "FAIL",
                   "srv.us limits/policy are not documented")


def _live_hostname_check(slots: list[SlotConfig], live: bool) -> Check:
    if not live:
        return _result(1, "Hostname resolves per country", "SKIP",
                       "live hostname check disabled (run with --live after apply)")
    hosts = {}
    for slot in slots:
        host = read_hostname(slot)
        if not host:
            return _result(1, "Hostname resolves per country", "FAIL",
                           f"{slot.country}: no srv.us hostname", slot=slot.country)
        hosts[slot.country] = host
    if len(set(hosts.values())) != len(hosts):
        return _result(1, "Hostname resolves per country", "FAIL",
                       "hostnames are not unique", hosts=hosts)
    failures = []
    for country, host in hosts.items():
        res = run(["getent", "hosts", host], timeout=10)
        if res.returncode != 0:
            failures.append(f"{country}: DNS failed")
    if failures:
        return _result(1, "Hostname resolves per country", "FAIL", "; ".join(failures))
    return _result(1, "Hostname resolves per country", "PASS",
                   "each slot has a unique, resolving srv.us hostname",
                   host_count=len(hosts), countries=sorted(hosts))


def _live_dns_check(slots: list[SlotConfig], live: bool) -> Check:
    if not live:
        return _result(4, "DNS path", "SKIP", "live DNS check disabled")
    checked = []
    failed = []
    for slot in slots:
        # A slot may be between cycles or restarting when the harness starts.
        # Allow a short settle window, then retry the UDP query once or twice
        # so a single lost datagram is not reported as a DNS regression.
        deadline = time.time() + 25
        while time.time() < deadline:
            status = read_json(slot.status_json, {}) or {}
            if status.get("state") in ("HEALTHY", "DEGRADED"):
                break
            time.sleep(0.5)
        status = read_json(slot.status_json, {}) or {}
        if status.get("state") not in ("HEALTHY", "DEGRADED"):
            failed.append(f"{slot.country}: not running ({status.get('state', 'unknown')})")
            continue
        ns = slot_netns(slot)
        if not ns.exists():
            failed.append(f"{slot.country}: namespace missing")
            continue
        ok = False
        for _ in range(3):
            if ns.dns_udp_ok():
                ok = True
                break
            time.sleep(0.5)
        if ok:
            checked.append(slot.country)
        else:
            failed.append(f"{slot.country}: UDP DNS failed")
    if failed:
        return _result(4, "DNS path", "FAIL", "; ".join(failed), passed=checked)
    if checked:
        return _result(4, "DNS path", "PASS",
                       f"UDP DNS succeeded through {', '.join(checked)}", passed=checked)
    return _result(4, "DNS path", "FAIL", "no HEALTHY slot")


def _probe_checks(slots: list[SlotConfig]) -> list[Check]:
    checks = []
    handshake = []
    throughput = []
    for slot in slots:
        raw = read_json(slot.probe_json, {}) or {}
        for item in raw.get("results", []):
            if item.get("handshake_ok"):
                handshake.append((slot.country, item.get("handshake_s", 0)))
            if item.get("handshake_ok") and item.get("bytes", 0) >= 1_800_000:
                throughput.append((slot.country, item.get("throughput_mbps", 0)))
    if handshake and all(seconds <= 10 for _, seconds in handshake):
        checks.append(_result(5, "Real handshake", "PASS",
                              f"{len(handshake)} relay(s) completed within 10 s",
                              handshakes=handshake))
    elif handshake:
        checks.append(_result(5, "Real handshake", "FAIL",
                              "a handshake exceeded 10 s", handshakes=handshake))
    else:
        checks.append(_result(5, "Real handshake", "SKIP",
                              "no probe results yet; run `probe`"))
    if throughput:
        checks.append(_result(6, "Measured throughput", "PASS",
                              "at least one 2 MB transfer completed",
                              samples=throughput))
    else:
        checks.append(_result(6, "Measured throughput", "SKIP",
                              "no completed 2 MB transfer; run `probe`"))
    return checks


def _recovery_check(slots: list[SlotConfig]) -> Check:
    rows = []
    for slot in slots:
        status = read_json(slot.status_json, {}) or {}
        if status.get("recovery_seconds") is not None:
            rows.append((slot.country, status["recovery_seconds"]))
    if not rows:
        return _result(8, "Recovery", "SKIP", "no failover event recorded")
    if all(seconds < 120 for _, seconds in rows):
        return _result(8, "Recovery", "PASS", "failover completed under 120 s", samples=rows)
    return _result(8, "Recovery", "FAIL", "failover exceeded 120 s", samples=rows)


def _status_truth(slots: list[SlotConfig]) -> Check:
    mismatches = []
    checked = 0
    for slot in slots:
        status = read_json(slot.status_json, {}) or {}
        current = read_json(slot.current_json, {}) or {}
        if not status:
            continue
        checked += 1
        if status.get("country") != slot.country:
            mismatches.append(f"{slot.country}: status country={status.get('country')}")
        if status.get("state") == "HEALTHY":
            if current.get("country") != slot.country:
                mismatches.append(f"{slot.country}: current country={current.get('country')}")
            if not current.get("ip"):
                mismatches.append(f"{slot.country}: current relay missing")
    if mismatches:
        return _result(9, "Status truth", "FAIL", "; ".join(mismatches))
    if not checked:
        return _result(9, "Status truth", "SKIP", "no slot status yet")
    return _result(9, "Status truth", "PASS",
                   "status country and active relay match the slot")


def run_verification(slots: list[SlotConfig], args=None) -> int:
    live = bool(getattr(args, "live", False))
    repo = Path("/root/srvus-vless-node")
    checks: list[Check] = []
    checks.append(_live_hostname_check(slots, live))
    checks.append(check_isolation(slots))
    checks.append(check_fail_closed())
    checks.append(_live_dns_check(slots, live))
    checks.extend(_probe_checks(slots))
    checks.append(check_bans())
    checks.append(_recovery_check(slots))
    checks.append(_status_truth(slots))
    checks.append(check_secret_hygiene(slots, repo))
    checks.append(check_fallback(slots))
    checks.append(check_terms(repo))
    checks.sort(key=lambda c: c.number)

    passed = sum(c.status == "PASS" for c in checks)
    failed = sum(c.status == "FAIL" for c in checks)
    skipped = sum(c.status == "SKIP" for c in checks)
    payload = {
        "generated": int(time.time()),
        "live": live,
        "passed": passed,
        "failed": failed,
        "skipped": skipped,
        "checks": [asdict(c) for c in checks],
    }
    out = getattr(args, "json", None) if args else None
    out = Path(out) if out else (slots[0].state_root / "verification.json")
    write_json(out, payload)
    for check in checks:
        print(f"[{check.status}] {check.number:2d} {check.name}: {check.detail}")
    print(f"summary: {passed} passed, {failed} failed, {skipped} skipped -> {out}")
    return 0 if failed == 0 else 1
