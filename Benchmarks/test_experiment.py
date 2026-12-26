import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import benchmark as b
import experiment
from test_reference import sample


def trial(profile):
    row = sample()["trials"][0]
    row["profile"] = profile
    for observation in ("client", "network"):
        row[observation].update(scenario=profile["scenario"], seed=profile["seed"])
    row["client"]["durationMs"] = profile["durationMs"]
    row["network"].update(elapsedMs=22005, heldPackets=5)
    initial = dict(elapsedMs=0, targetKbps=5000, pictures=20, heldBack=0, keyframeRequests=1,
                   keyframes=1, forcedKeyframes=0)
    row["sender"]["rateSamples"] = [initial, dict(initial, elapsedMs=21750, keyframeRequests=4, keyframes=3)]
    arm = profile["experiment"]
    row["sender"]["recovery"] = dict(paceFromDelivery=arm in ("A", "AB", "probe", "combined"),
                                     waitForProgress=arm in ("B", "AB"),
                                     compactAudio=arm in ("audio", "combined"),
                                     smallKeyframes=arm in ("keyframe", "combined"),
                                     probeDeliveryCapacity=arm == "probe",
                                     truncated=False, audioBytes=2000, events=[
                                         dict(kind="feedback"),
                                         dict(kind="end", elapsedMs=22002, rates=dict(queuedBytes=0, pacingKbps=12500))])
    row["receiver"]["media"] = dict(keyframeTrace=[dict(kind=2, picture=1)], assemblyNeedsKeyframe=False,
                                    awaitingKeyframe=False)
    return row


class ExperimentTests(unittest.TestCase):
    def test_mtu_matches_combined_order_seed_and_parameters(self):
        previous = list(experiment.plan(experiment.COMBINED))
        current = list(experiment.plan(experiment.REALISTIC))
        self.assertEqual(len(current), 40)
        self.assertEqual(current, [dict(p, mtu=1500) for p in previous])
        self.assertEqual(list(experiment.plan(experiment.CLIENT_TRACE)), [dict(p, clientTrace=True) for p in current])

    def test_only_unique_quic_summary_has_counters(self):
        text = ("quic_conn_log_summary\nConnection attempts: 1, PTOs: 3\n"
                "  STREAM_DATA_BLOCKED frames sent/received: 0/2\n"
                "  DATA_BLOCKED frames sent/received: 1/3\n")
        self.assertEqual(b.parse_quic_summary(text), dict(ptos=3, blockedSent=1, blockedReceived=3,
                                                        streamBlockedSent=0, streamBlockedReceived=2))
        self.assertEqual(b.parse_quic_summary(""), {})
        self.assertEqual(b.parse_quic_summary(text + text), {})
        self.assertEqual(b.parse_quic_summary("quic_conn_log_summary PTOs: 0"), dict(ptos=0))

    def test_wrong_policy_and_incomplete_traces_are_invalid(self):
        for profile in list(experiment.plan())[:8]:
            row = trial(profile)
            experiment.check_trace(row)
            trace = row["sender"]["recovery"]
            for flag in ("paceFromDelivery", "waitForProgress", "truncated"):
                trace[flag] = not trace[flag]
                with self.assertRaises(ValueError):
                    experiment.check_trace(row)
                trace[flag] = not trace[flag]
            row["receiver"]["media"].pop("keyframeTrace")
            with self.assertRaises(ValueError):
                experiment.check_trace(row)

    def test_independent_changes_are_balanced_and_report_their_actual_policy(self):
        series = list(experiment.plan(experiment.INDEPENDENT))
        self.assertEqual(len(series), 50)
        for scenario in experiment.SCENARIOS:
            rows = [p for p in series if p["scenario"] == scenario]
            for i in range(5):
                self.assertCountEqual([p["experiment"] for p in rows[i::5]],
                                      ["baseline", "A", "audio", "keyframe", "probe"])
                block = rows[i * 5:(i + 1) * 5]
                self.assertTrue(all(dict(p, experiment="same") == dict(block[0], experiment="same") for p in block))
        for p in series[:10]:
            row = trial(p)
            experiment.check_trace(row)
            for flag in ("compactAudio", "smallKeyframes", "probeDeliveryCapacity"):
                trace = row["sender"]["recovery"]
                trace[flag] = not trace[flag]
                with self.assertRaises(ValueError):
                    experiment.check_trace(row)
                trace[flag] = not trace[flag]

    def test_combined_changes_have_fresh_controls_and_require_transport_counts(self):
        series = list(experiment.plan(experiment.COMBINED))
        self.assertEqual(len(series), 40)
        for scenario in experiment.SCENARIOS:
            selected = [p for p in series if p["scenario"] == scenario]
            for i in range(0, 20, 4):
                group = selected[i:i + 4]
                self.assertCountEqual([p["experiment"] for p in group], ["baseline", "A", "keyframe", "combined"])
                self.assertTrue(all(dict(p, experiment="same") == dict(group[0], experiment="same") for p in group))
        row = trial(next(p for p in series if p["experiment"] == "combined"))
        with self.assertRaisesRegex(ValueError, "Missing router"):
            experiment.check_trace(row, experiment.COMBINED)
        with patch.object(experiment, "check_transport") as verify:
            experiment.check_trace(row, experiment.COMBINED)
            verify.assert_called_once_with(row)
            trace = row["sender"]["recovery"]
            for flag in ("paceFromDelivery", "waitForProgress", "compactAudio", "smallKeyframes", "probeDeliveryCapacity"):
                trace[flag] = not trace[flag]
                with self.assertRaisesRegex(ValueError, "active sender policies"):
                    experiment.check_trace(row, experiment.COMBINED)
                trace[flag] = not trace[flag]
            paused = trial(next(p for p in series if p["scenario"] == "step-1500k-hold"))
            paused["network"]["heldPackets"] = 0
            with self.assertRaisesRegex(ValueError, "scheduled hold"):
                experiment.check_trace(paused, experiment.COMBINED)

    def test_matched_schedule_rotates_positions(self):
        schedule = list(experiment.plan())
        profiles = [p for p in b.plan("bandwidth-step", 5, 22, b.REFERENCE)
                    if p["scenario"] in ("step-500k", "step-1500k-hold")]
        self.assertEqual(len(schedule), 40)
        self.assertEqual(schedule, list(experiment.plan()))
        for profile in profiles:
            arms = [p["experiment"] for p in schedule if dict(profile, experiment=p["experiment"]) == p]
            self.assertCountEqual(arms, ["baseline", "A", "B", "AB"])
        for path in experiment.SCENARIOS:
            arms = [p["experiment"] for p in schedule if p["scenario"] == path]
            for index in range(4):
                self.assertCountEqual(arms[index:16:4], experiment.ARMS)

    def test_early_end_and_invalid_trial_do_not_inflate_completed_metrics(self):
        rows = [trial(p) for p in list(experiment.plan())[:24]]
        early, invalid, _ = [r for r in rows if r["profile"]["scenario"] == "step-500k"
                             and r["profile"]["experiment"] == "baseline"]
        early["client"].update(unexpectedEnd="lost", submissionFps=160, longestGapMs=5111)
        early["receiver"]["media"]["failure"] = "pictureStall"
        rows[rows.index(invalid)] = dict(profile=invalid["profile"], failed="TimeoutExpired")
        data = dict(schema=experiment.SCHEMA, workload=b.REFERENCE, planned=40, trials=rows,
                    startedUTC="test", revisions={}, fixture=dict(device="sim", video="HEVC"))
        experiment.check(data)
        text = experiment.summary(data)
        self.assertIn("Recorded 24/40", text)
        self.assertIn("| step-500k | baseline | 1/3 | 1 | 1 | 40.0 | 333.0 |", text)
        self.assertIn("| pictureStall | 22000 | 5111 | 3 | 2 |", text)
        self.assertIn("Invalid (TimeoutExpired)", text)
        data["trials"][1]["profile"]["experiment"] = "baseline"
        with self.assertRaises(ValueError):
            experiment.check(data)

    def test_resume_continues_after_last_complete_trial_only_on_matching_build(self):
        meta = dict(workload=b.REFERENCE, startedUTC="test", revisions={}, fixture=dict(device="sim", video="HEVC"))
        schedule = list(experiment.plan())[:3]
        with tempfile.TemporaryDirectory() as scratch, patch.object(b, "OUTPUT", Path(scratch)), \
                patch.object(b, "simulator", return_value=("sim", "os")), patch.object(b, "log"), \
                patch.object(b, "build"), patch.object(b, "metadata", return_value=meta), \
                patch.object(experiment, "plan", return_value=schedule), \
                patch.object(b, "measure", side_effect=[trial(schedule[0]), KeyboardInterrupt, trial(schedule[1]),
                                                       trial(schedule[2])]) as measure:
            with self.assertRaises(KeyboardInterrupt):
                experiment.run("iPhone 18 Pro")
            folder, = b.OUTPUT.iterdir()
            self.assertEqual(len(json.loads((folder / "results.json").read_text())["trials"]), 1)
            self.assertEqual(len((folder / "recovery.csv").read_text().splitlines()), 2)
            with patch.object(b, "metadata", return_value=dict(meta, revisions={"daylight": "changed"})):
                with self.assertRaises(ValueError):
                    experiment.run("iPhone 18 Pro", folder)
            result = experiment.run("iPhone 18 Pro", folder)
            self.assertEqual([r["profile"] for r in result["trials"]], schedule)
            self.assertEqual([call.args[0] for call in measure.call_args_list], [schedule[0], schedule[1], *schedule[1:]])
