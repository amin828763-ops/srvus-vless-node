import json
import os
import tempfile
import unittest
from pathlib import Path

from vpnslots.state import read_json, slot_lock, write_json, write_text


class StateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def test_atomic_json_roundtrip_and_mode(self):
        path = self.root / "current.json"
        write_json(path, {"country": "US", "ok": True})
        self.assertEqual(read_json(path)["country"], "US")
        self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
        self.assertFalse((self.root / "current.json.tmp").exists())

    def test_text_mode(self):
        path = self.root / "secret"
        write_text(path, "x")
        self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)

    def test_lock_is_exclusive(self):
        path = self.root / "slot.lock"
        with slot_lock(path) as first:
            self.assertTrue(first)
            with slot_lock(path) as second:
                self.assertFalse(second)
        with slot_lock(path) as third:
            self.assertTrue(third)

    def test_corrupt_json_returns_default(self):
        path = self.root / "bad.json"
        path.write_text("{")
        self.assertEqual(read_json(path, {"x": 1}), {"x": 1})


if __name__ == "__main__":
    unittest.main()
