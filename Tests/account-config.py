#!/usr/bin/env python3
"""Test the exact metadata that goes into the signed bundle."""
from pathlib import Path
import plistlib
import runpy
import tempfile
import unittest
from unittest.mock import patch

script = runpy.run_path(str(Path(__file__).resolve().parents[1] / "Scripts" / "account-config.py"))
configuration = script["configuration"]
ORIGIN = "https://connect.example.com"
UDP = "1.2.3.4:47990"


class AccountConfigTests(unittest.TestCase):
    def test_local_only(self):
        self.assertEqual(configuration("", ""), {})

    def test_both_endpoints_are_required(self):
        for fields in [(ORIGIN, ""), ("", UDP)]:
            with self.assertRaises(ValueError):
                configuration(*fields)

    def test_bad_origins_and_ambiguous_addresses(self):
        for value in ["http://example.com", "https://test", "https://127.0.0.1",
                      "https://connect..example.com", "https://token@example.com",
                      ORIGIN + "/auth", ORIGIN + "#x", ORIGIN + "?code=one",
                      ORIGIN + ":443", ORIGIN + "."]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                configuration(value, UDP)
        for value in ["127.0.0.1:47990", "1.2.3.4:443", "1.2.3.4:65536", "1.2.3.4:04799",
                      "192.168.1.1:47990", "224.0.0.1:47990", "100.64.0.1:47990",
                      "203.0.113.1:47990", "example.com:47990", "1.2.3.4:47990/"]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                configuration(ORIGIN, value)

    def test_no_device_or_server_credentials_are_packaged(self):
        with tempfile.TemporaryDirectory() as directory:
            info = Path(directory) / "Info.plist"
            original = {"CFBundleIdentifier": "app.daylight.mac"}
            info.write_bytes(plistlib.dumps(original))
            with patch.dict("os.environ", DAYLIGHT_PUBLIC_ORIGIN=ORIGIN,
                            DAYLIGHT_PUBLIC_RENDEZVOUS=UDP, DAYLIGHT_DEVICE_TOKEN="private",
                            DAYLIGHT_ADMIN_TOKEN="secret"):
                script["main"](info)
            self.assertEqual(plistlib.loads(info.read_bytes()), {
                **original, "DaylightAccountOrigin": ORIGIN, "DaylightRendezvous": UDP
            })


if __name__ == "__main__":
    unittest.main()
