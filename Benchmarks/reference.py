"""Join the two observations of a clock-driven stream by embedded tick ID."""
import math


ORIGINAL = "scroll-v1"
REFERENCE = "reference-v2"


def align(row):
    """Use common picture IDs as the boundaries. No shared wall clock is required.

    A tick identifies the scene, not an encoded packet. The source can render
    a tick twice or never render it. Delayed pictures outside the first and
    last recognised tick are deliberately excluded from attribution.
    """
    client = row["client"]
    reference = client["reference"]
    source = row["sender"]["referenceTicks"]
    submitted = reference["ticks"]
    if not source or not submitted or len(submitted) != client["submitted"]:
        raise ValueError("Incomplete reference stream observations")
    if any(type(t) is not int or not 0 <= t <= 65535 for t in source):
        raise ValueError("Invalid source tick")
    if any(type(t) is not int or not -1 <= t <= 65535 for t in submitted):
        raise ValueError("Invalid picture marker")
    readable = [tick for tick in submitted if tick != -1]
    if len(set(readable)) < 2:
        raise ValueError("Cannot align reference stream endpoints")
    if any(a > b for seq in (source, readable) for a, b in zip(seq, seq[1:])):
        raise ValueError("Reference clock went backwards")
    if not 0 < reference["detailSamples"] <= len(readable):
        raise ValueError("Missing moving detail measurements")
    for name in ("lumaPsnrDb", "chromaPsnrDb"):
        value = reference[name]
        if not isinstance(value, (int, float)) or not math.isfinite(value) or not 0 <= value <= 100:
            raise ValueError("Invalid moving detail score")

    start, end = readable[0], readable[-1]
    emitted = [tick for tick in source if start <= tick <= end]
    produced, seen = set(emitted), set(readable)
    if not seen <= produced:
        raise ValueError("Client observed an ID absent from the source trace")
    slots = end - start + 1
    unreadable = len(submitted) - len(readable)
    # Each illegible ID might account for one otherwise unseen source tick.
    # Never attribute all unmatched ticks to network loss.
    unseen = len(produced - seen)
    return {
        "slots": slots,
        "sourceSkipped": slots - len(produced),
        "sourceRepeats": len(emitted) - len(produced),
        "uniqueReceived": len(seen),
        "repeated": len(readable) - len(seen),
        "unreadable": unreadable,
        "missingMin": max(0, unseen - unreadable),
        "missingMax": unseen,
        "coverage": 100 * len(readable) / len(submitted),
    }
