import json
import tempfile
import unittest
from pathlib import Path

from field import match, read, report


def pair():
    common = dict(schema=1, workload="reference-v2", startedMs=1_800_000_000_000, path="internet",
                  width=1920, height=1080, codec="HEVC", fps=60, maximumKbps=5000)
    host = dict(common, role="host", referenceTicks=list(range(9000)))
    client = dict(common, role="client", submitted=9000, durationMs=150_000, outcome="completed",
                  stalls250=0, longestGapMs=17, reference=dict(ids=list(range(9000)), ticks=list(range(9000)),
                  detailSamples=600, lumaPsnrDb=47, chromaPsnrDb=43))
    return client, host


class FieldTests(unittest.TestCase):
    def test_attempts_include_early_stop_and_failed_launch(self):
        client, host = pair()
        failed = dict(path="lan", startedMs=host["startedMs"], outcome="failed", durationMs=0)
        log = report([failed, dict(client, outcome="stopped", durationMs=20_000), client], [host])
        self.assertIn("1/3 attempts", log)
        self.assertIn("failed", log)
        self.assertIn("stopped", log)
        self.assertIn("60.0 | 0 | 17.0 | 0/9000 | 0 | 0 | 100.00% | 47.0 / 43.0", log)

    def test_requires_both_matching_video_and_trace(self):
        client, host = pair()
        for change in [dict(path="lan"), dict(startedMs=host["startedMs"]-11_000), dict(codec="H264"),
                       dict(referenceTicks=[1]*9000), dict(maximumKbps=6000)]:
            with self.subTest(key=list(change)), self.assertRaises(ValueError):
                match(client, [dict(host, **change)])
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            match(client, [host, host])

    def test_incomplete_window_or_reused_host_cannot_score(self):
        client, host = pair()
        self.assertIn("incomplete window", report([dict(client, durationMs=60_000)], [host]))
        self.assertIn("0/2 attempts", report([client, client], [host]))
        self.assertIn("no matching host", report([client], []))

    def test_only_expected_role_and_schema_are_loaded(self):
        client, _ = pair()
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            (folder/"attempt.json").write_text(json.dumps(client))
            self.assertEqual(read(folder, "client"), [client])
            with self.assertRaises(ValueError):
                read(folder, "host")
            (folder/"attempt.json").write_text(json.dumps(dict(client, schema=2)))
            with self.assertRaises(ValueError):
                read(folder, "client")
