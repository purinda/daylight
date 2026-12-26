import unittest
from copy import deepcopy

from benchmark import plan
from reference import REFERENCE, align
from report import compare, markdown
from test_runner import fixture


def sample():
    data = fixture()
    data["workload"] = REFERENCE
    row = data["trials"][0]
    row["profile"] = next(plan("healthy-5g", 1, 15, REFERENCE))
    # 0 and 10 are outside the matched window, 4 was never produced,
    # 6 and 8 were produced but absent from renderer submissions.
    row["sender"]["referenceTicks"] = [0, 2, 3, 3, 5, 6, 7, 8, 9, 10]
    row["client"].update(submitted=6, reference={
        "ticks": [2, 3, 3, 5, 7, 9], "detailSamples": 1, "lumaPsnrDb": 43, "chromaPsnrDb": 45})
    return data


class ReferenceTests(unittest.TestCase):
    def test_common_window_separates_source_omissions_and_delivery_gaps(self):
        row = sample()["trials"][0]
        self.assertEqual(align(row), dict(slots=8, sourceSkipped=1, sourceRepeats=1, uniqueReceived=5,
                                          repeated=1, unreadable=0, missingMin=2, missingMax=2, coverage=100))

    def test_illegible_marker_widens_bounds_and_blocks_comparison(self):
        data = sample()
        row = data["trials"][0]
        row["client"]["reference"]["ticks"][2] = -1
        metrics = align(row)
        self.assertEqual((metrics["missingMin"], metrics["missingMax"]), (1, 2))
        self.assertIn("| 1–2 |", markdown(data))
        self.assertIn("incomplete marker coverage", compare(sample(), data))

    def test_rejects_impossible_or_unusable_markers(self):
        for ticks in ([2, 3], [2, 3, 3, 4, 5, 9], [2, 3, 5, 3, 7, 9], [-1]*6, [2]*6,
                      [2, 3, -2, 5, 7, 9], [2, 3, 3, 5, 7, 65536]):
            with self.subTest(ticks=ticks), self.assertRaises(ValueError):
                data = sample()
                data["trials"][0]["client"]["reference"]["ticks"] = ticks
                markdown(data)

    def test_mismatched_generation_and_invalid_quality_are_rejected(self):
        with self.assertRaises(ValueError):
            compare(fixture(), sample())
        data = sample()
        data["workload"] = "scroll-v1"
        with self.assertRaises(ValueError):
            markdown(data)
        for key, value in (("detailSamples", 0), ("lumaPsnrDb", float("nan")), ("chromaPsnrDb", 101)):
            with self.subTest(metric=key), self.assertRaises(ValueError):
                data = sample()
                data["trials"][0]["client"]["reference"][key] = value
                markdown(data)

    def test_motion_and_colour_are_compared_independently(self):
        data = sample()
        other = deepcopy(data)
        other["trials"][0]["client"]["reference"]["chromaPsnrDb"] = 38
        self.assertIn("-7.000 [-7.000, -7.000]", compare(data, other))
        self.assertNotIn("Clock and moving detail", markdown(fixture()))
