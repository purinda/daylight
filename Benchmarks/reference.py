"""Join source and renderer observations by picture ordinal and scene tick."""
import math


ORIGINAL = "scroll-v1"
REFERENCE = "reference-v2"


def align(row):
    """Use common picture IDs as the boundaries. No shared wall clock is required.

    A tick identifies a scene position. Two different pictures can depict
    the same tick. Each successful picture has a separate ordinal, the index
    of its tick in the host trace. Trim both traces to their shared span.
    """
    client = row["client"]
    reference = client["reference"]
    source = row["sender"]["referenceTicks"]
    submitted = reference["ticks"]
    ids = reference.get("ids", [])
    if not source or not submitted or len(submitted) != client["submitted"] or len(ids) != len(submitted):
        raise ValueError("Incomplete reference stream observations")
    if any(type(t) is not int or not 0 <= t <= 65535 for t in source):
        raise ValueError("Invalid source tick")
    if any(type(t) is not int or not -1 <= t <= 65535 for seq in (submitted, ids) for t in seq):
        raise ValueError("Invalid picture marker")
    for ordinal, tick in zip(ids, submitted):
        if ordinal == tick == -1:
            continue
        if not 0 <= ordinal < len(source) or source[ordinal] != tick:
            raise ValueError("Picture ID and scene time do not match the source")
    readable = [i for i in ids if i != -1]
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
    emitted = source[start:end + 1]
    slots = emitted[-1] - emitted[0] + 1
    distinct_ticks, distinct_ids = len(set(emitted)), len(set(readable))
    unreadable = len(submitted) - len(readable)
    # A marker outside the matching boundaries cannot explain an internal gap.
    interior = ids[ids.index(start):len(ids) - ids[::-1].index(end)].count(-1)
    unseen = len(emitted) - distinct_ids
    return {
        "slots": slots,
        "sourceSkipped": slots - distinct_ticks,
        "sourceRepeats": len(emitted) - distinct_ticks,
        "uniqueReceived": distinct_ids,
        "repeated": len(readable) - distinct_ids,
        "unreadable": unreadable,
        "missingMin": max(0, unseen - interior),
        "missingMax": unseen,
        "coverage": 100 * len(readable) / len(submitted),
    }
