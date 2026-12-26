from unittest import TestCase

from experiment import plan
from recovery import as_csv, observations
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
