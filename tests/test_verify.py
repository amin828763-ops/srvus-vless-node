import unittest
from pathlib import Path
import tempfile

from vpnslots.config import make_slots
from vpnslots.verify import check_bans, check_fallback, check_secret_hygiene, check_terms
from vpnslots.state import write_json

REPO_ROOT = Path(__file__).resolve().parents[1]


class VerifyUnitTests(unittest.TestCase):
    def test_bans_check_passes(self):
        self.assertEqual(check_bans().status, "PASS")

    def test_fallback_is_explicit(self):
        self.assertEqual(check_fallback(make_slots()).status, "PASS")

    def test_terms_documented(self):
        self.assertEqual(check_terms(REPO_ROOT).status, "PASS")

    def test_secret_hygiene_detects_uuid(self):
        with tempfile.TemporaryDirectory() as tmp:
            slots = make_slots(state_root=Path(tmp))
            slot = slots[0]
            slot.ensure()
            write_json(slot.status_json, {
                "state": "HEALTHY",
                "uuid": "12345678-1234-1234-1234-123456789abc",
            })
            self.assertEqual(check_secret_hygiene([slot], REPO_ROOT).status, "FAIL")


if __name__ == "__main__":
    unittest.main()
