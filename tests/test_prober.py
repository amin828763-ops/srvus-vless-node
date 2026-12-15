import tempfile
import unittest
from pathlib import Path

from vpnslots.api import RelayCandidate
from vpnslots.config import make_slot
from vpnslots.prober import ProbeResult, _wait_log, tcp_probe


class ProberTests(unittest.TestCase):
    def test_wait_log_success(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "log"
            path.write_text("... Initialization Sequence Completed ...")
            ok, _ = _wait_log(path, "Initialization Sequence Completed", "AUTH_FAILED", 1)
            self.assertTrue(ok)

    def test_wait_log_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "log"
            path.write_text("AUTH_FAILED")
            ok, _ = _wait_log(path, "Initialization Sequence Completed", "AUTH_FAILED", 1)
            self.assertFalse(ok)

    def test_tcp_failure_is_recorded(self):
        candidate = RelayCandidate(
            "x", "127.0.0.1", "US", "United States", 1, 1, 1, 1, "", "", "client\n",
            remote_port=9,
        )
        result = tcp_probe(candidate, timeout=0.1)
        self.assertFalse(result.tcp_ok)
        self.assertIn("tcp unreachable", result.error)

    def test_score_requires_handshake(self):
        result = ProbeResult(candidate={}, handshake_ok=False)
        self.assertEqual(result.score, -1.0)

    def test_profile_path_is_sanitized(self):
        with tempfile.TemporaryDirectory() as tmp:
            slot = make_slot("US", 0, state_root=Path(tmp))
            from vpnslots.prober import _profile_path
            candidate = RelayCandidate(
                "x", "198.51.100.10", "US", "US", 1, 1, 1, 1, "", "", "client\n",
                remote_port=443,
            )
            path = _profile_path(slot, candidate)
            self.assertTrue(str(path).endswith(".ovpn"))
            self.assertNotIn("/", path.name)


if __name__ == "__main__":
    unittest.main()
