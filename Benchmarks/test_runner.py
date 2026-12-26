import unittest
from copy import deepcopy

from benchmark import plan, PROFILES, extract_host, trial_timeouts
from report import validate, markdown, compare


def fixture():
    profile = next(plan("healthy-5g", 1, 15))
    row = dict(profile=profile, client=dict(profile, submitted=600, cursorSamples=800,
                submissionFps=40, stalls250=1, longestGapMs=333, intervalP95Ms=25, stalledMs=233),
               host=dict(path="internet", width=1920, height=1080, codec="HEVC", fps=60,
                         maximumKbps=5000, summary=dict(datagrams=8000)),
               network=dict(profile, packets=105, delivered=95, sendErrors=0, randomDrops=1, queueDrops=2,
                            outageDrops=3, pending=4, elapsedMs=15005), receiver=dict(origin="clientStop"), sender={})
    return dict(schema=1, workload="scroll-v1", startedUTC="test", fixture=dict(cpu="test", device="test",
                video="fixture"), revisions={}, planned=1, trials=[row])


class RunnerTests(unittest.TestCase):
    def test_soak_deadlines_cover_setup_and_final_log_collection(self):
        self.assertEqual(trial_timeouts(15_000), (105, 120))
        for seconds in (119, 150, 180):
            client, host = trial_timeouts(seconds * 1000)
            self.assertGreaterEqual(client, seconds + 60)
            self.assertGreater(host, client)
            self.assertLess(host, 300)  # Mac recorder limit

    def test_profiles_use_identical_seeds_each_round(self):
        rows = list(plan("all", 5, 15))
        self.assertEqual(len(rows), 30)
        for name in PROFILES:
            self.assertEqual([r["seed"] for r in rows if r["scenario"] == name], [1001 + (i << 40) for i in range(5)])
        self.assertNotEqual(rows[0]["scenario"], rows[6]["scenario"])
        self.assertTrue(all(e["endMs"] < 12000 for r in rows for e in r["events"]))

    def test_repeated_trials_do_not_share_counter_ranges(self):
        seeds = [r["seed"] for r in plan("typical-wifi", 20, 35)]
        self.assertLess(max(seeds), 2 ** 53)
        self.assertTrue(all(b - a > 1_000_000_000 for a, b in zip(seeds, seeds[1:])))

    def test_delay_control_alternates_links_and_only_changes_rtt(self):
        rows = list(plan("delay-control", 5, 15))
        self.assertEqual(len(rows), 10)
        for i in range(5):
            a, b = rows[i * 2:i * 2 + 2]
            self.assertEqual([a["rttMs"], b["rttMs"]], [150, 20] if i % 2 else [20, 150])
            self.assertEqual(dict(a, scenario=b["scenario"], rttMs=b["rttMs"]), b)
            self.assertEqual((a["capacityKbps"], a["lossPpm"], a["jitterMs"], a["events"]), (18000, 0, 0, []))
        self.assertTrue(set(r["scenario"] for r in rows).isdisjoint(PROFILES))

    def test_bandwidth_steps_isolate_capacity_and_delivery(self):
        with self.assertRaises(ValueError):
            list(plan("bandwidth-step", 1, 14))
        profiles = list(plan("bandwidth-step", 1, 22))
        steady, moderate, severe, hold, combined, brief, brief_combined = profiles
        self.assertEqual(steady["events"], [])
        self.assertEqual(moderate["events"], [dict(startMs=5000, endMs=13000, capacityKbps=1500)])
        self.assertEqual(severe["events"], [dict(moderate["events"][0], capacityKbps=500)])
        self.assertEqual(hold["events"], [dict(startMs=6000, endMs=8500, holdUntilEnd=True)])
        self.assertEqual(combined["events"], moderate["events"] + hold["events"])
        self.assertEqual(brief["events"], [dict(severe["events"][0], endMs=8500)])
        self.assertEqual(brief_combined["events"], [dict(moderate["events"][0], endMs=8500)] + hold["events"])
        for row in profiles:
            self.assertEqual(dict(row, events=[], scenario=steady["scenario"]), steady)
            self.assertEqual((row["capacityKbps"], row["rttMs"], row["jitterMs"], row["lossPpm"]),
                             (100000, 10, 0, 0))
            self.assertTrue(row["traceRate"])
        self.assertFalse(any("traceRate" in p for p in plan("all", 1, 15)))

    def test_delivery_hold_must_exercise_the_link(self):
        row = fixture()["trials"][0]
        row["profile"]["events"] = [dict(holdUntilEnd=True)]
        with self.assertRaises(ValueError):
            validate(row)
        row["network"]["heldPackets"] = 8
        validate(row)

    def test_sender_trace_includes_disconnect_and_excludes_setup_and_teardown(self):
        data = fixture()
        row = data["trials"][0]
        row["profile"]["traceRate"] = True
        row["client"].update(unexpectedEnd="lost", durationMs=510, longestGapMs=400)
        row["receiver"]["media"] = dict(failure="pictureStall")
        start = dict(elapsedMs=0, targetKbps=5000, pictures=30, heldBack=0, keyframeRequests=2,
                     keyframes=1, forcedKeyframes=0)
        cut = dict(start, elapsedMs=255, targetKbps=1000, keyframeRequests=3)
        last = dict(cut, elapsedMs=500, targetKbps=1200, keyframes=2)
        row["sender"]["rateSamples"] = [start, cut, last, dict(last, elapsedMs=750, targetKbps=500)]
        self.assertIn("| pictureStall | 510 | 400 | 255 | 5000 | 1000 | 1200 | 1 | 1 |", markdown(data))
        for bad in ([], [start], [cut], [start, cut, cut], [start, last, cut], [start, dict(cut, targetKbps=5100)],
                    [start, dict(cut, pictures=2)]):
            row["sender"]["rateSamples"] = bad
            with self.assertRaises(ValueError):
                validate(row)

    def test_mismatched_import_is_not_compared(self):
        data = fixture()
        data["trials"][0]["network"]["seed"] += 1
        with self.assertRaises(ValueError):
            markdown(data)
        with self.assertRaises(ValueError):
            compare(fixture(), data)

    def test_uses_final_record_only(self):
        with self.assertRaises(RuntimeError):
            extract_host('{"event":"progress"}')
        self.assertEqual(extract_host('prefix\n{"event":"progress"}\n{"event":"finished"}\nfooter'),
                         {"event": "finished"})

    def test_invalid_runs_cannot_look_like_success(self):
        row = fixture()["trials"][0]
        validate(row)
        for section, key, value in [("network", "seed", 777), ("network", "pending", 0),
                                    ("client", "durationMs", 100), ("host", "width", 1280),
                                    ("network", "elapsedMs", 100), ("client", "cursorSamples", 0),
                                    ("receiver", "origin", "controlTimeout")]:
            altered = deepcopy(row)
            altered[section][key] = value
            with self.assertRaises(ValueError):
                validate(altered)

    def test_outage_really_dropped_traffic(self):
        row = fixture()["trials"][0]
        row["profile"]["events"] = [{"outage": True}]
        row["network"].update(outageDrops=0, delivered=98)
        with self.assertRaises(ValueError):
            validate(row)

    def test_rejects_unmatched_workload_device_seed_or_duration(self):
        for field in ["workload", "fixture", "seed", "durationMs", "planned"]:
            b = fixture()
            if field in b:
                b[field] = "changed"
            else:
                b["trials"][0]["profile"][field] = 2
            with self.assertRaises(ValueError):
                compare(fixture(), b)

    def test_pairing_is_by_seed_and_reports_spread(self):
        data = fixture()
        second = deepcopy(data["trials"][0])
        for part in ("profile", "client", "network"):
            second[part]["seed"] += 1 << 40
        second["client"]["submissionFps"] += 12
        data["trials"].append(second)
        data["planned"] = 2
        other = deepcopy(data)
        other["trials"].reverse()
        other["trials"][0]["client"]["submissionFps"] += 4
        self.assertIn("+2.000 [+0.000, +4.000]", compare(data, other))
        self.assertIn("2/2", markdown(data))

    def test_disconnect_and_missing_trial_are_explicit(self):
        ended = fixture()
        ended["trials"][0]["client"]["unexpectedEnd"] = "lost"
        self.assertIn("0/1 | 1 | 0", markdown(ended))
        self.assertIn("incomplete", compare(fixture(), ended))
        missing = fixture()
        missing["trials"][0]["failed"] = "TimeoutError"
        self.assertIn("0/1 | 0 | 1", markdown(missing))
        self.assertIn("incomplete", compare(fixture(), missing))

    def test_low_motion_coverage_cannot_look_like_a_cursor_improvement(self):
        baseline = fixture()
        baseline["trials"][0]["client"].update(cursorSamples=900, cursorP95Ms=0.20)
        other = deepcopy(baseline)
        other["trials"][0]["client"].update(cursorSamples=450, cursorP95Ms=0.05)
        self.assertIn("50.0", markdown(other))
        self.assertIn("low coverage", compare(baseline, other))
        other["trials"][0]["client"]["cursorSamples"] = 855
        self.assertIn("-0.150", compare(baseline, other))

    def test_no_recovery_is_not_reported_as_zero_latency(self):
        data = fixture()
        host = data["trials"][0]["host"]["summary"]
        host.update(missing=40, skippedFrames=2, concealedAudio=4)
        self.assertIn("| 0.50 | 2 | 4 | 0 | — | — |", markdown(data))
        host.update(requestToDecodeMS=dict(count=2, median=150, p95=180))
        self.assertIn("| 0.50 | 2 | 4 | 2 | 150.0 | 180.0 |", markdown(data))

    def test_receiver_counters_are_cumulative_and_may_be_absent(self):
        data = fixture()
        row = data["trials"][0]
        row["host"]["summary"]["targetKbps"] = dict(median=1000)
        self.assertIn("| 1000.0 | — | — | — |", markdown(data))
        row["receiver"]["media"] = {"recent": [
            dict(overflows=1, discarded=10, refused=1), dict(overflows=1, discarded=15, refused=2)]}
        self.assertIn("| 1000.0 | 1.0 | 15.0 | 2.0 |", markdown(data))

    def test_cost_and_quality_changes_are_paired(self):
        data = fixture()
        row = data["trials"][0]
        row["sender"]["cpuPercent"] = 20
        row["host"]["summary"]["queueMS"] = {"p95": 24}
        row["client"]["patchPsnrDb"] = 65
        after = deepcopy(data)
        row = after["trials"][0]
        row["sender"]["cpuPercent"] += 4
        row["host"]["summary"]["queueMS"]["p95"] -= 2
        row["client"]["patchPsnrDb"] -= 3
        result = compare(data, after)
        for delta in ("+4.000", "-2.000", "-3.000"):
            self.assertIn(delta, result)


if __name__ == "__main__":
    unittest.main()
