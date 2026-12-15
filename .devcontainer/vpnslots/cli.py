"""Command line interface for the multi-slot engine."""

from __future__ import annotations

import argparse
import json
import signal
import sys
import time
from pathlib import Path

from . import gateway
from .api import fetch_candidates, rank_candidates
from .bans import BanStore
from .config import DEFAULT_COUNTRIES, DEFAULT_STATE_ROOT, SlotConfig, make_slots
from .engine import SlotEngine
from .prober import ProbeResult, probe_candidates
from .state import read_json, write_json


def build_slots(args) -> list[SlotConfig]:
    return make_slots(
        args.countries,
        state_root=args.state_root,
        netns_prefix=args.netns_prefix,
        subnet_base=args.subnet_base,
        test_mode=args.test_mode,
        workspace=args.workspace,
    )


def cmd_render(args) -> int:
    slots = build_slots(args)
    path = gateway.render(slots)
    ok, output = gateway.validate(path)
    print(json.dumps({
        "config": str(path),
        "valid": ok,
        "slots": [s.country for s in slots],
        "ports": {s.country: s.xray_port for s in slots},
    }, indent=2))
    if not ok:
        print(output, file=sys.stderr)
        return 1
    return 0


def cmd_probe(args) -> int:
    slots = build_slots(args)
    all_results = {}
    for slot in slots:
        slot.ensure()
        bans = BanStore(slot.banned_json, slot.ban_ttl, slot.max_bans)
        try:
            candidates = rank_candidates(
                fetch_candidates(slot.country),
                banned=bans.active() | bans.active_ips(),
            )
        except Exception as exc:  # noqa: BLE001
            all_results[slot.country] = {"error": str(exc), "results": []}
            continue
        if not candidates:
            all_results[slot.country] = {"error": "no candidates", "results": []}
            continue
        results = probe_candidates(
            slot, candidates,
            top_n=args.top_n,
            do_throughput=not args.no_throughput,
        )
        for result in results:
            result.candidate["config_text"] = next(
                (c.config_text for c in candidates
                 if c.fingerprint == result.candidate.get("fingerprint")), ""
            )
        write_json(slot.probe_json, {
            "country": slot.country,
            "updated": int(time.time()),
            "results": [r.as_dict() for r in results],
        })
        all_results[slot.country] = {
            "results": [_public_probe(r) for r in results],
        }
    print(json.dumps(all_results, indent=2))
    return 0 if any(v.get("results") for v in all_results.values()) else 1


def _public_probe(result: ProbeResult) -> dict:
    value = result.as_dict()
    candidate = value.get("candidate", {})
    candidate.pop("config_text", None)
    return value


def cmd_run(args) -> int:
    slots = build_slots(args)
    engines = [SlotEngine(slot) for slot in slots]
    stop = {"flag": False}

    def _stop(_signum=None, _frame=None):
        stop["flag"] = True

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)
    if args.once:
        for engine in engines:
            print(f"{engine.slot.country}: {engine.run_cycle()}")
        return 0
    import threading

    threads = []
    for engine in engines:
        thread = threading.Thread(target=engine.loop, args=(lambda: stop["flag"],),
                                  name=f"slot-{engine.slot.country}", daemon=True)
        thread.start()
        threads.append(thread)
    while not stop["flag"]:
        time.sleep(1)
    for engine in engines:
        engine.fail_closed("operator shutdown")
    return 0


def cmd_status(args) -> int:
    slots = build_slots(args)
    rows = gateway.status(slots)
    print(json.dumps(rows, indent=2))
    return 0


def cmd_apply(args) -> int:
    slots = build_slots(args)
    path = gateway.render(slots)
    ok, output = gateway.validate(path)
    if not ok:
        print(output, file=sys.stderr)
        return 1
    gateway.start_xray(path)
    gateway.start_tunnels(slots)
    hosts = gateway.wait_hostnames(slots, timeout=args.wait)
    links = gateway.write_links(slots, args.workspace / "SLOT-LINKS.txt")
    print(json.dumps({
        "xray": str(path),
        "hostnames_ready": len(hosts),
        "countries": sorted(hosts),
        "links": links,
        "note": "public links are in SLOT-LINKS.txt (mode 600, gitignored)",
    }, indent=2))
    return 0 if len(hosts) == len(slots) else 2


def cmd_stop(args) -> int:
    slots = build_slots(args)
    gateway.stop_tunnels(slots)
    config = args.state_root / "xray.json"
    gateway.stop_xray(config)
    for slot in slots:
        engine = SlotEngine(slot)
        engine.stop_openvpn()
        engine.stop_socks()
        engine.set_state("STOPPED", reason="operator stop")
    print("stopped")
    return 0


def cmd_links(args) -> int:
    slots = build_slots(args)
    path = gateway.write_links(slots, args.workspace / "SLOT-LINKS.txt")
    print(f"wrote {path} ({path.stat().st_size} bytes)")
    return 0


def cmd_verify(args) -> int:
    from .verify import run_verification
    return run_verification(build_slots(args), args)


def cmd_livecheck(args) -> int:
    from .livecheck import run_live
    payload = run_live(build_slots(args), args.json)
    ok = all(row["hostname_resolves"] and row["socks_exit"] and row["dns_udp"]
             and row.get("exit_matches_country") for row in payload["slots"])
    return 0 if ok else 1


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="vpnslots", description=__doc__)
    parser.add_argument("--countries", default=",".join(DEFAULT_COUNTRIES))
    parser.add_argument("--state-root", type=Path, default=DEFAULT_STATE_ROOT)
    parser.add_argument("--netns-prefix", default="netns")
    parser.add_argument("--subnet-base", default="10.210.0.0/16")
    parser.add_argument("--test-mode", action="store_true")
    parser.add_argument("--workspace", type=Path, default=Path("/root/srvus-vless-node"))
    subs = parser.add_subparsers(dest="command", required=True)

    p = subs.add_parser("render", help="render and validate the Xray config")
    p.set_defaults(func=cmd_render)

    p = subs.add_parser("probe", help="run the active prober ladder")
    p.add_argument("--top-n", type=int, default=6)
    p.add_argument("--no-throughput", action="store_true")
    p.set_defaults(func=cmd_probe)

    p = subs.add_parser("run", help="run the slot state machines")
    p.add_argument("--once", action="store_true")
    p.set_defaults(func=cmd_run)

    p = subs.add_parser("status", help="show slot status")
    p.set_defaults(func=cmd_status)

    p = subs.add_parser("apply", help="start xray and per-slot srv.us tunnels (opt-in)")
    p.add_argument("--wait", type=int, default=60)
    p.set_defaults(func=cmd_apply)

    p = subs.add_parser("stop", help="stop tunnels, xray and slot processes")
    p.set_defaults(func=cmd_stop)

    p = subs.add_parser("links", help="write per-slot VLESS links (mode 600)")
    p.set_defaults(func=cmd_links)

    p = subs.add_parser("verify", help="run the Appendix D checklist")
    p.add_argument("--live", action="store_true")
    p.add_argument("--json", type=Path)
    p.set_defaults(func=cmd_verify)

    p = subs.add_parser("livecheck", help="end-to-end public VLESS/DNS check")
    p.add_argument("--json", type=Path)
    p.set_defaults(func=cmd_livecheck)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
