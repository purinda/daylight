import csv
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import benchmark as b
import experiment
from recovery import as_csv, check_congestion
from test_experiment import trial


def congestion_trial(profile):
    row = trial(profile)
    arm = profile["experiment"]
    row["sender"]["recovery"].update(
        bufferGuard=arm in ("buffer", "both"), emergencyBudget=arm in ("emergency", "both"),
        guardPauses=0, guardResumes=0, discardedVideoPackets=0, emergencyEntries=0, emergencyExits=0,
        budgetedFrames=0, budgetedKeyframes=0, oversizeKeyframes=0, minimumVideoKbps=0,
        minimumFrameBudgetBytes=0, compactPackets=0, compactBytes=0, delivery=[])
    for sample in row["sender"]["rateSamples"]:
        sample.update(datagrams=10, localPending=0, sendErrors=0)
    row["sender"]["quic"] = [dict(flow=flow, fromMs=0, toMs=250, smoothedRTTMs=10)
                              for flow in ("control", "media")]
    row["host"].update(quicSummary={}, controlReads=dict(headers=1, messages=1, requests=0, feedback=1))
    bucket = dict(startMs=0, packets=1, bytes=1472, maxUDPPayloadBytes=1472,
                  forwarded=1, forwardedBytes=1472, queueDrops=0)
    row["network"].update(packets=2, bytes=2944, delivered=2, deliveredBytes=2944,
                          queueDrops=0, randomDrops=0, outageDrops=0, pending=0,
                          directions=[dict(direction=i, buckets=[bucket], above1472=0, maxUDPPayloadBytes=1472)
                                      for i in range(2)])
    report = dict(fromAgeMs=250, toAgeMs=0, sentPackets=1, applicationSentBytes=10, retransmittedBytes=0,
                  requestsAttempted=0, requestsProcessed=0, feedbackAttempted=1, feedbackProcessed=1)
    counts = dict(attempted=0, processed=0, outstanding=0, errors=0)
    row["receiver"].update(durationMs=22000, endOnRouterMs=22000, clientQUIC=[report], clientQUICTruncated=False,
                           controlWrites=dict(requests=counts, feedback=dict(counts, attempted=1, processed=1)))
    row["receiver"]["media"].update(recoveryPictures=[], recoveryTruncated=False)
    return row


class CongestionTests(unittest.TestCase):
    def test_trace_schedule_and_coverage_match_for_every_trial(self):
        arms = dict(baseline="baseline", A="buffer", keyframe="emergency", combined="both")
        series = list(experiment.plan(experiment.CONGESTION))
        self.assertEqual(len(series), 40)
        self.assertEqual(series, [dict(p, experiment=arms[p["experiment"]])
                                  for p in experiment.plan(experiment.CLIENT_TRACE)])
        for profile in series:
            experiment.check_trace(congestion_trial(profile), experiment.CONGESTION)
        row = congestion_trial(series[0])
        row["receiver"]["clientQUICTruncated"] = True
        with self.assertRaisesRegex(ValueError, "Truncated receiver trace"):
            experiment.check_trace(row, experiment.CONGESTION)
        row["network"]["directions"][0]["above1472"] = 1
        with self.assertRaisesRegex(ValueError, "UDP payload"):
            experiment.check_trace(row, experiment.CONGESTION)
        row["network"]["bytes"] += 1
        with self.assertRaisesRegex(ValueError, "Router total"):
            experiment.check_trace(row, experiment.CONGESTION)

    def test_only_the_selected_policies_can_activate(self):
        for arm in ("baseline", "buffer", "emergency", "both"):
            row = congestion_trial(dict(next(experiment.plan(experiment.CONGESTION)), experiment=arm))
            trace = row["sender"]["recovery"]
            for flag in ("bufferGuard", "emergencyBudget", "paceFromDelivery", "waitForProgress",
                         "compactAudio", "smallKeyframes", "probeDeliveryCapacity"):
                for invalid in (not trace[flag], None, int(trace[flag])):
                    with patch.dict(trace, {flag: invalid}), self.assertRaisesRegex(ValueError, "sender policies"):
                        check_congestion(row)
            for key in ("guardPauses", "guardResumes", "discardedVideoPackets", "emergencyEntries",
                        "emergencyExits", "budgetedFrames", "budgetedKeyframes", "oversizeKeyframes",
                        "minimumVideoKbps", "minimumFrameBudgetBytes", "compactPackets"):
                for invalid in (-1, 0.1, True, None):
                    with patch.dict(trace, {key: invalid}), self.assertRaisesRegex(ValueError, key):
                        check_congestion(row)
                with patch.dict(trace, {key: 1}):
                    guard = key.startswith("guard") or key == "discardedVideoPackets"
                    if arm in ("both", "buffer" if guard else "emergency"):
                        check_congestion(row)
                    else:
                        with self.assertRaisesRegex(ValueError, key):
                            check_congestion(row)

    def test_runner_reports_control_timeout_and_preserves_legacy_columns(self):
        profile = next(p for p in experiment.plan(experiment.CONGESTION) if p["experiment"] == "both")
        row = congestion_trial(profile)
        row["sender"]["recovery"].update(guardPauses=1, emergencyEntries=1, compactPackets=2, compactBytes=50)
        row["receiver"]["origin"] = "controlTimeout"
        row["client"]["unexpectedEnd"] = "timedOut"
        legacy = next(csv.DictReader(as_csv([row]).splitlines()))
        self.assertNotIn("bufferGuard", legacy)
        self.assertEqual(legacy["outcome"], "timedOut")
        meta = dict(workload=b.REFERENCE, startedUTC="test", revisions={}, fixture=dict(device="sim", video="HEVC"))
        with tempfile.TemporaryDirectory() as scratch, patch.object(b, "OUTPUT", Path(scratch)), \
                patch.object(b, "simulator", return_value=("sim", "os")), patch.object(b, "log"), \
                patch.object(b, "build"), patch.object(b, "metadata", return_value=meta), \
                patch.object(experiment, "plan", return_value=[profile]), patch.object(b, "measure", return_value=row), \
                patch("sys.argv", ["experiment.py", "--congestion"]):
            self.assertEqual(experiment.main(), 2)
            folder, = b.OUTPUT.iterdir()
            self.assertEqual(json.loads((folder / "results.json").read_text())["schema"], experiment.CONGESTION)
            self.assertTrue((folder / "frames.csv").is_file())
            self.assertIn("| controlTimeout |", (folder / "summary.md").read_text())
            result = next(csv.DictReader((folder / "recovery.csv").read_text().splitlines()))
            self.assertEqual(result["outcome"], "controlTimeout")
            self.assertEqual(result["origin"], "controlTimeout")
            self.assertEqual(result["guardPauses"], "1")
            self.assertEqual(result["emergencyEntries"], "1")
            self.assertEqual(result["minimumFrameBudgetBytes"], "0")
