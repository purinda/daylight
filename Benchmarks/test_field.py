import json
import io
import tempfile
import unittest
from contextlib import redirect_stderr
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
    def test_unreadable_physical_runs_keep_only_client_measurements(self):
        client, host = pair()
        for route, network, duration, submitted, decoded, replaced, stalls, longest, fps in [
            ("internet", "cellular", 150004.743459, 6092, 7322, 1230, 11, 1500.560625, "40.6"),
            ("lan", "wifi", 150005.433375, 3024, 3656, 632, 1, 250.251, "20.2"),
        ]:
            with self.subTest(route=route):
                reference = dict(ids=[-1] * submitted, ticks=[-1] * submitted, detailSamples=0)
                attempt = dict(client, path=route, network=network, durationMs=duration, submitted=submitted,
                               decoded=decoded, replaced=replaced, stalls250=stalls, longestGapMs=longest,
                               reference=reference)
                nearby = dict(host, path=route, summary=dict(datagrams=10000, missing=321))
                with self.assertRaises(ValueError):
                    match(attempt, [nearby])
                log = report([attempt], [nearby])
                self.assertIn("0/1 attempts", log)
                self.assertIn("client only, unverified", log)
                self.assertIn("no readable markers", log)
                self.assertIn(f"{fps} | {stalls} | {longest:.1f} | — | — | — | — | —", log)
                self.assertIn(f"{decoded} | {submitted} | {replaced} | 0/{submitted}", log)
                self.assertNotIn("3.210%", log)
                self.assertNotIn("Keyframe requests", log)

    def test_pacing_and_diagnostics_are_independent_of_host_confirmation(self):
        client, host = pair()
        diagnostics = dict(format="&8v0", fallbackFrames=201, unreadable=4, rejectedReason="badMarker",
                           sampleP95Ms=0.4321, droppedSamples=2)
        attempt = dict(client, reference=dict(client["reference"], diagnostics=diagnostics),
                       intervalP50Ms=16.7, intervalP95Ms=19.8, intervalP99Ms=33.3,
                       stalls100=12, stalledMs=456.7)
        for hosts in ([], [host, host], [dict(host, referenceTicks=[0]*9000)]):
            with self.subTest(candidates=len(hosts)):
                log = report([attempt], hosts)
                self.assertIn("client only, unverified", log)
                self.assertIn("16.7 / 19.8 / 33.3 | 12 | 456.7", log)
                self.assertIn("&8v0 | 201 | 4 | badMarker | 0.432 | 2", log)
                self.assertNotIn("47.0 / 43.0", log)
        del diagnostics["rejectedReason"]
        self.assertIn("&8v0 | 201 | 4 | — | 0.432 | 2", report([attempt], [host]))

    def test_mixed_phone_cache_keeps_old_and_new_attempts(self):
        client, host = pair()
        old = dict(client, startedMs=client["startedMs"] - 200000, reference=None)
        client["reference"]["diagnostics"] = dict(format="420v", fallbackFrames=0, unreadable=0,
                                                   sampleP95Ms=0.01, droppedSamples=0)
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            for n, item in enumerate([client, old, dict(old, workload="scroll-v1")]):
                (folder / f"{n}.json").write_text(json.dumps(item))
            with redirect_stderr(io.StringIO()) as warnings:
                attempts = read(folder, "client", skip_unsupported=True)
            self.assertIn("2.json", warnings.getvalue())
            self.assertEqual(attempts, [old, client])
            log = report(attempts, [host])
            self.assertIn("1/2 attempts", log)
            self.assertIn("420v | 0 | 0 | — | 0.010 | 0", log)

    def test_incomplete_or_wrong_video_never_get_full_session_timing(self):
        client, host = pair()
        for change in [dict(durationMs=20000), dict(outcome="disconnected"), dict(outcome="overflow"),
                       dict(codec="h264"), dict(maximumKbps=4000), dict(submitted=-1)]:
            with self.subTest(field=list(change)):
                log = report([dict(client, replaced=1234, **change)], [host])
                self.assertIn("0/1 attempts", log)
                self.assertNotIn("1234", log)
                self.assertNotIn("47.0 / 43.0", log)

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
