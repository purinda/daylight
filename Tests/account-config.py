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


class AccountConfigTests(unittest.TestCase):
    def test_local_only(self):
        self.assertEqual(configuration(""), {})

    def test_bad_origins(self):
        for value in ["http://example.com", "https://test", "https://127.0.0.1",
                      "https://connect..example.com", "https://token@example.com",
                      ORIGIN + "/auth", ORIGIN + "#x", ORIGIN + "?code=one",
                      ORIGIN + ":443", ORIGIN + "."]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                configuration(value)

    def test_no_address_or_credentials_are_packaged(self):
        with tempfile.TemporaryDirectory() as directory:
            info = Path(directory) / "Info.plist"
            original = {"CFBundleIdentifier": "app.daylight.mac"}
            info.write_bytes(plistlib.dumps(original))
            with patch.dict("os.environ", DAYLIGHT_PUBLIC_ORIGIN=ORIGIN,
                            DAYLIGHT_PUBLIC_RENDEZVOUS="1.2.3.4:47990", DAYLIGHT_DEVICE_TOKEN="private",
                            DAYLIGHT_ADMIN_TOKEN="secret"):
                script["main"](info)
            self.assertEqual(plistlib.loads(info.read_bytes()), {
                **original, "DaylightAccountOrigin": ORIGIN
            })


if __name__ == "__main__":
    unittest.main()
