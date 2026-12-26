from unittest import TestCase

from experiment import plan
from recovery import as_csv, check_mtu, check_transport, mtu_summary, observations
from test_experiment import trial


class RecoveryTests(TestCase):
    def setUp(self):
        self.row = trial(next(plan()))
        self.trace = self.row["sender"]["recovery"]
        self.trace.update(audioBytes=1000, events=[
            dict(kind="queued", picture=12, bytes=1200),
            dict(kind="last", picture=12, sequence=2**32-1),
            dict(kind="feedback", sequence=0),
            dict(kind="queued", picture=13, bytes=2000),
            dict(kind="last", picture=13, sequence=30),
            dict(kind="feedback", sequence=22),
            dict(kind="queued", picture=14, bytes=1500),
            dict(kind="end", rates=dict(queuedBytes=600, pacingKbps=1500), elapsedMs=22000)])
        self.media = self.row["receiver"]["media"]
        self.media.update(awaitingKeyframe=False, keyframeTrace=[
            dict(kind=2, picture=1), dict(kind=3, picture=1),  # warmup
            dict(kind=2, picture=13), dict(kind=3, picture=13),
            dict(kind=2, picture=14), dict(kind=4, picture=14)],
            recent=[dict(ageMs=6010, decoded=1), dict(ageMs=10, decoded=361, overflows=0)])

    def test_sequence_progress_is_independent_of_assembly_and_decode(self):
        stats = observations(self.row)
        self.assertEqual([stats[k] for k in ("queued", "handedOff", "feedbackPassed", "overlapping",
                                             "assembled", "decoded")], [3, 2, 1, 1, 2, 1])
        self.assertEqual(stats["finalDecodeFps"], 60)
        self.assertEqual(stats["medianKeyframeBytes"], 1500)
        self.assertEqual(len(as_csv([self.row, {"failed": "TimeoutError"}]).splitlines()), 2)

    def test_control_delivery_deficit_is_valid_but_bad_accounting_is_not(self):
        self.row["host"]["controlReads"] = dict(headers=4, messages=3, requests=1, feedback=2)
        self.row["receiver"]["controlWrites"] = dict(
            requests=dict(attempted=4, processed=3, outstanding=1, errors=0),
            feedback=dict(attempted=8, processed=7, outstanding=0, errors=1))
        packet = dict(packets=1, bytes=42, forwarded=1, forwardedBytes=42, queueDrops=0)
        self.row["network"].update(packets=2, bytes=84, queueDrops=0, delivered=2, deliveredBytes=84,
                                   directions=[dict(direction=i, lastForwardMs=i * 20000, buckets=[packet])
                                               for i in range(2)])
        check_transport(self.row)
        result = observations(self.row)
        self.assertEqual(result["requestsProcessed"], 3)
        self.assertEqual(result["requestsRead"], 1)
        self.assertEqual(result["hostPartialHeaders"], 1)
        self.assertEqual(result["hostForwardAgeMs"], 2005)
        self.assertEqual(result["clientForwardAgeMs"], 22005)
        self.row["network"]["bytes"] += 1
        with self.assertRaisesRegex(ValueError, "Router total"):
            check_transport(self.row)
        self.row["network"]["bytes"] -= 1
        self.row["receiver"]["controlWrites"]["requests"]["errors"] = 1
        with self.assertRaisesRegex(ValueError, "Client write total"):
            check_transport(self.row)

    def test_mtu_boundaries_local_handoffs_and_shared_path_reports(self):
        self.row["profile"].update(mtu=1500, scenario="step-1500k-hold")
        self.row["host"]["quicSummary"] = {}
        self.row["network"]["directions"] = [
            dict(direction=i, maxUDPPayloadBytes=1472, above1472=0,
                 buckets=[dict(startMs=t, packets=1, maxUDPPayloadBytes=1472) for t in (8250, 8500, 9250, 9500)])
            for i in range(2)]
        self.row["sender"].update(
            rateSamples=[dict(elapsedMs=t, bytes=t * 5, localPending=1, datagrams=5, sendErrors=0)
                         for t in (8501, 9502)],
            quic=[dict(flow=f, fromMs=8501, toMs=9502, sentPackets=2, smoothedRTTMs=0)
                  for f in ("media", "control")])
        check_mtu(self.row)
        result = mtu_summary(self.row)
        self.assertIsNone(result["hostPTOs"])
        self.assertIsNone(result["peakSmoothedRTTMs"])
        self.assertEqual(result["hostPacketsAfterHold"], 2)
        self.assertEqual(result["quicPacketsAfterHold"], 2)
        self.assertEqual(result["hostHandoffBytesAfterHold"], 5005)
        self.row["sender"]["quic"][0]["fromMs"] += 1
        self.assertIsNone(mtu_summary(self.row)["quicPacketsAfterHold"])
        for lane in self.row["network"]["directions"]:
            lane["above1472"] = 1
            with self.assertRaisesRegex(ValueError, "UDP payload"):
                check_mtu(self.row)
            lane["above1472"] = 0
            lane["buckets"][0]["maxUDPPayloadBytes"] = 1473
            with self.assertRaisesRegex(ValueError, "UDP payload"):
                check_mtu(self.row)
            lane["buckets"][0]["maxUDPPayloadBytes"] = 1472
        self.row["sender"]["quic"].pop()
        with self.assertRaisesRegex(ValueError, "Missing QUIC"):
            check_mtu(self.row)

    def test_compact_audio_rate_only_covers_compact_packets(self):
        self.trace.update(compactPackets=0, compactBytes=0)
        self.assertIsNone(observations(self.row)["compactKbps"])
        self.trace.update(compactPackets=200, compactBytes=5000)
        self.assertEqual(observations(self.row)["compactKbps"], 40)
        self.assertEqual(observations(self.row)["capacityProbes"], 0)

    def test_failed_or_partially_congested_window_has_no_final_rate(self):
        self.row["client"]["unexpectedEnd"] = "lost"
        self.assertIsNone(observations(self.row)["finalDecodeFps"])
        del self.row["client"]["unexpectedEnd"]
        self.media["recent"][0]["ageMs"] = 11000
        self.assertIsNone(observations(self.row)["finalDecodeFps"])
        self.assertEqual(as_csv([]), "")
