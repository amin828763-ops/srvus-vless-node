import tempfile
import time
import unittest
from pathlib import Path

from vpnslots.bans import BanStore


class BanTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.path = Path(self.tmp.name) / "banned.json"

    def tearDown(self):
        self.tmp.cleanup()

    def test_local_fault_is_not_a_ban(self):
        store = BanStore(self.path)
        self.assertFalse(store.add("a:443/US", "192.0.2.1", "netns", source="local"))
        self.assertEqual(store.active(), set())

    def test_duplicate_is_deduplicated(self):
        store = BanStore(self.path)
        self.assertTrue(store.add("a:443/US", "192.0.2.1", "handshake"))
        self.assertFalse(store.add("a:443/US", "192.0.2.1", "handshake"))
        self.assertEqual(len(store.active()), 1)

    def test_ttl_expiry(self):
        store = BanStore(self.path, ttl=1)
        store.add("a:443/US", "192.0.2.1", "handshake")
        self.assertEqual(len(store.active()), 1)
        entry = store.as_list()[0]
        entry["expires_at"] = int(time.time()) - 1
        from vpnslots.state import write_json
        write_json(self.path, [entry])
        self.assertEqual(BanStore(self.path).active(), set())

    def test_max_entries_keeps_newest(self):
        store = BanStore(self.path, max_entries=2)
        for i in range(4):
            store.add(f"r{i}:443/US", f"192.0.2.{i}", "timeout")
        self.assertEqual(len(store.active()), 2)

    def test_persists_across_instances(self):
        store = BanStore(self.path)
        store.add("a:443/US", "192.0.2.1", "handshake")
        self.assertEqual(BanStore(self.path).active(), {"a:443/US"})


if __name__ == "__main__":
    unittest.main()
