import os
import tempfile
import unittest
from pathlib import Path

from vpnslots.config import make_slot
from vpnslots.gateway import make_link, render, status, validate, xray_config


class GatewayTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "state"
        self.slots = [
            make_slot("US", 0, state_root=self.root),
            make_slot("JP", 1, state_root=self.root),
        ]
        for slot in self.slots:
            slot.ensure()
            slot.key_file.write_text("dummy-key")
            os.chmod(slot.key_file, 0o600)

    def tearDown(self):
        self.tmp.cleanup()

    def test_unique_inbound_and_outbound_per_slot(self):
        cfg = xray_config(self.slots)
        self.assertEqual(len(cfg["inbounds"]), 2)
        self.assertEqual(len(cfg["outbounds"]), 2)
        tags = [i["tag"] for i in cfg["inbounds"]]
        self.assertEqual(len(set(tags)), 2)
        ports = [i["port"] for i in cfg["inbounds"]]
        self.assertEqual(len(set(ports)), 2)
        for inbound in cfg["inbounds"]:
            self.assertEqual(inbound["streamSettings"]["network"], "ws")
        for outbound in cfg["outbounds"]:
            self.assertEqual(outbound["protocol"], "socks")

    def test_render_is_private_and_valid(self):
        path = render(self.slots, self.root)
        self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
        ok, output = validate(path)
        self.assertTrue(ok, output)

    def test_link_and_hostname(self):
        slot = self.slots[0]
        slot.hostname_file.write_text("abc123.srv.us\n")
        link = make_link(slot)
        self.assertTrue(link.startswith("vless://"))
        self.assertIn("@abc123.srv.us:443", link)
        self.assertIn("type=ws", link)

    def test_status_has_no_secret_fields(self):
        slot = self.slots[0]
        slot.hostname_file.write_text("abc123.srv.us\n")
        row = status([slot])[0]
        self.assertNotIn("uuid", row)
        self.assertNotIn("wspath", row)


if __name__ == "__main__":
    unittest.main()
