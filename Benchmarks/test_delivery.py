from unittest import TestCase

import delivery


def fixture():
    def interval(age, count, packets):
        return dict(fromAgeMs=age+250, toAgeMs=age, sentPackets=packets, applicationSentBytes=260, retransmittedBytes=0,
                    requestsAttempted=count, requestsProcessed=count, feedbackAttempted=0, feedbackProcessed=0)

    shape = dict(data=10, parity=2)
    frame = dict(picture=42, required=10, data=9, parity=1, shortfall=0, firstAgeMs=200, lastAgeMs=130,
                 late=0, rejected=0)
    media = dict(recoveryPictures=[frame], recoveryTruncated=False,
                 keyframeTrace=[dict(kind=1, picture=41, ageMs=650), dict(kind=1, picture=41, ageMs=300),
                                dict(kind=2, picture=42), dict(kind=3, picture=42)])
    receiver = dict(durationMs=11000, endOnRouterMs=10100, media=media, clientQUICTruncated=False,
                    clientQUIC=[interval(500, 1, 5), interval(250, 2, 0), interval(0, 2, 0)],
                    controlWrites=dict(requests=dict(attempted=2, processed=2), feedback=dict(attempted=0, processed=0)))
    trace = dict(events=[dict(kind="request", picture=41), dict(kind="queued", picture=42),
                         dict(kind="last", picture=42)], delivery=[dict(picture=42, packets=shape, released=12)])
    return dict(sender=dict(recovery=trace), client=dict(durationMs=10110), receiver=receiver,
                host=dict(controlReads=dict(requests=1)), network=dict(elapsedMs=10150, directions=[dict(lastArrivalMs=9600)]))


class DeliveryTests(TestCase):
    def test_silence_requires_local_bytes_and_contiguous_reports(self):
        row = fixture()
        delivery.check_delivery(row)
        result = delivery.summary(row)
        self.assertEqual(result["clientSilentMs"], 500)
        self.assertEqual(result["unreadDuringSilence"], 1)
        self.assertEqual(result["unreadAfterLastArrival"], 1)
        intervals = row["receiver"]["clientQUIC"]
        intervals[1]["applicationSentBytes"] = 0
        self.assertEqual(delivery.control(row)["unreadDuringSilence"], 0)
        intervals.pop(1)
        self.assertEqual(delivery.control(row)["sampledUnread"], 0)
        self.assertEqual(delivery.control(row)["clientSilentMs"], 250)

    def test_picture_matching_accounts_for_parity_and_missing_blocks(self):
        row = fixture()
        frame = row["receiver"]["media"]["recoveryPictures"][0]
        self.assertEqual(next(delivery.pictures(row))["stage"], "decoded")
        row["receiver"]["media"]["keyframeTrace"] = row["receiver"]["media"]["keyframeTrace"][:2]
        self.assertEqual(delivery.summary(row)["unassembled"], 1)
        frame.update(data=4, parity=1, required=6, shortfall=1)
        result = next(delivery.pictures(row))
        self.assertEqual((result["stage"], result["shortfall"]), ("short", 5))
        row["receiver"]["media"]["recoveryPictures"] = []
        self.assertEqual(delivery.summary(row)["noArrival"], 1)
        row["sender"]["recovery"]["delivery"][0]["released"] = 3
        self.assertEqual(delivery.summary(row)["partialHandoff"], 1)
        with self.assertRaisesRegex(ValueError, "handoff"):
            delivery.check_delivery(row)
        row["sender"]["recovery"]["events"].pop()
        delivery.check_delivery(row)
        self.assertIn("2,42,partialHandoff", delivery.frame_csv([dict(failed="No session"), row]))

    def test_corrupt_and_truncated_observations_are_not_reported_as_loss(self):
        row = fixture()
        row["receiver"]["media"]["recoveryTruncated"] = True
        with self.assertRaisesRegex(ValueError, "Truncated"):
            delivery.check_delivery(row)
        row = fixture()
        row["receiver"]["clientQUIC"][1]["fromAgeMs"] = 650
        with self.assertRaisesRegex(ValueError, "interval"):
            delivery.check_delivery(row)
        row = fixture()
        row["sender"]["recovery"]["events"][0]["picture"] = 45
        with self.assertRaisesRegex(ValueError, "stream order"):
            delivery.check_delivery(row)
        row = fixture()
        row["receiver"]["media"]["recoveryPictures"][0]["shortfall"] = 1
        with self.assertRaisesRegex(ValueError, "coverage"):
            delivery.check_delivery(row)
