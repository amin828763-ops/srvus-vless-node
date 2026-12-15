import os
import tempfile
import unittest
from pathlib import Path

from vpnslots.config import make_slot, make_slots


class ConfigTests(unittest.TestCase):
    def test_default_slots_are_us_jp_ca(self):
        slots = make_slots()
        self.assertEqual([s.country for s in slots], ["US", "JP", "CA"])
        self.assertEqual(len({s.netns for s in slots}), 3)
        self.assertEqual(len({s.subnet for s in slots}), 3)
        self.assertEqual(len({s.socks_port for s in slots}), 3)

    def test_state_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            slot = make_slot("US", 0, state_root=Path(tmp))
            slot.ensure()
            self.assertEqual(slot.current_json, Path(tmp) / "us" / "current.json")
            self.assertEqual(slot.banned_json.parent, Path(tmp) / "us")
            self.assertEqual(slot.lock_file.name, "slot.lock")
            self.assertEqual(os.stat(slot.state_dir).st_mode & 0o777, 0o700)

    def test_test_mode_offsets_ports(self):
        prod = make_slot("US", 0)
        test = make_slot("US", 0, test_mode=True)
        self.assertEqual(test.xray_port, prod.xray_port + 1000)
        self.assertEqual(test.socks_port, prod.socks_port + 1000)

    def test_rejects_implicit_country(self):
        with self.assertRaises(ValueError):
            make_slot("DE", 0)
        with self.assertRaises(ValueError):
            make_slots("US,DE")


if __name__ == "__main__":
    unittest.main()
