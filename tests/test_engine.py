import tempfile
import unittest
from pathlib import Path
from unittest import mock

from vpnslots.config import make_slot
from vpnslots.engine import SlotEngine
from vpnslots.prober import ProbeResult
from vpnslots.state import read_json, write_json


def probe(candidate, handshake=True, score=100.0):
    result = ProbeResult(candidate=candidate.as_dict(), handshake_ok=handshake,
                         throughput_mbps=3.0, ttfb_ms=900)
    result.candidate["config_text"] = candidate.config_text
    return result


class EngineTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.slot = make_slot("US", 0, state_root=Path(self.tmp.name))
        self.slot.ensure()
        self.engine = SlotEngine(self.slot, log=lambda _: None)

    def tearDown(self):
        self.tmp.cleanup()

    def test_fail_closed_sets_state_and_removes_current(self):
        write_json(self.slot.current_json, {"country": "US"})
        with mock.patch.object(self.engine, "stop_openvpn"), \
             mock.patch.object(self.engine, "stop_socks"), \
             mock.patch.object(self.engine.ns, "flush_default"):
            self.engine.fail_closed("socks listener missing")
        status = read_json(self.slot.status_json)
        self.assertEqual(status["state"], "FAIL_CLOSED")
        self.assertIn("socks", status["reason"])
        self.assertFalse(self.slot.current_json.exists())

    def test_cached_results_roundtrip(self):
        candidate = _candidate()
        result = probe(candidate)
        self.engine._save_results([result])
        cached = self.engine._cached_results()
        self.assertEqual(len(cached), 1)
        self.assertTrue(cached[0].handshake_ok)
        self.assertEqual(cached[0].candidate["config_text"], "client\n")

    def test_probe_cache_keeps_prior_good_relay(self):
        good = _candidate()
        self.engine._save_results([probe(good, score=120.0)])
        failed = _candidate(ip="198.51.100.22", port=443)
        self.engine._save_results([probe(failed, handshake=False)])
        cached = self.engine._cached_results()
        self.assertEqual(len(cached), 2)
        fingerprints = {item.candidate["fingerprint"] for item in cached}
        self.assertIn(good.fingerprint, fingerprints)
        self.assertIn(failed.fingerprint, fingerprints)
        self.assertEqual(cached[0].candidate["fingerprint"], good.fingerprint)

    def test_candidate_from_result_preserves_profile(self):
        candidate = _candidate()
        result = probe(candidate)
        rebuilt = self.engine._candidate_from_result(result)
        self.assertEqual(rebuilt.config_text, "client\n")
        self.assertEqual(rebuilt.fingerprint, candidate.fingerprint)

    def test_recovery_seconds_recorded(self):
        self.engine.failed_at = 1000.0
        with mock.patch("vpnslots.engine.time.time", return_value=1060.0):
            self.engine.set_state("HEALTHY", reason="ok")
        status = read_json(self.slot.status_json)
        self.assertEqual(status["recovery_seconds"], 60.0)


def _candidate(ip="198.51.100.10", port=443):
    from vpnslots.api import RelayCandidate
    return RelayCandidate(
        "vpn1", ip, "US", "United States", 20, 100, 1, 1,
        "op", "b64", "client\n", protocol="tcp", remote_port=port,
    )


if __name__ == "__main__":
    unittest.main()
