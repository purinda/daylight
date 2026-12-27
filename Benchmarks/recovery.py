"""Match keyframe picture numbers across the host and receiver of one trial."""
import csv
import io
from statistics import median

import delivery


GUARD_COUNTERS = ("guardPauses", "guardResumes", "discardedVideoPackets")
BUDGET_COUNTERS = ("emergencyEntries", "emergencyExits", "budgetedFrames", "budgetedKeyframes",
                   "oversizeKeyframes", "minimumVideoKbps", "minimumFrameBudgetBytes")


def check_congestion(row):
    """A policy may remain inactive. Its counters must still be present and zero when disabled."""
    arm = row["profile"]["experiment"]
    trace = row["sender"]["recovery"]
    guard, budget = arm in ("buffer", "both"), arm in ("emergency", "both")
    legacy = ("paceFromDelivery", "waitForProgress", "compactAudio", "smallKeyframes", "probeDeliveryCapacity")
    if (arm not in ("baseline", "buffer", "emergency", "both") or any(trace.get(k) is not False for k in legacy)
            or trace.get("bufferGuard") is not guard or trace.get("emergencyBudget") is not budget):
        raise ValueError("The active sender policies did not match the congestion trial")
    for enabled, keys in ((guard, GUARD_COUNTERS), (budget, (*BUDGET_COUNTERS, "compactPackets"))):
        for key in keys:
            value = trace.get(key)
            if type(value) is not int or value < 0 or (not enabled and value):
                raise ValueError(f"Invalid congestion counter {key}")
    if not row["receiver"].get("origin"):
        raise ValueError("Missing session end origin")


def check_transport(row):
    """Check accounting only. A delivery deficit is a result, not a harness error."""
    network = row["network"]
    lanes = network.get("directions", [])
    if [lane["direction"] for lane in lanes] != [0, 1]:
        raise ValueError("Missing router direction")
    buckets = [bucket for lane in lanes for bucket in lane["buckets"]]
    for key, total in (("packets", "packets"), ("bytes", "bytes"), ("queueDrops", "queueDrops"),
                       ("forwarded", "delivered"), ("forwardedBytes", "deliveredBytes")):
        if sum(b[key] for b in buckets) != network[total]:
            raise ValueError(f"Router total mismatch for {key}")
    reads = row["host"]["controlReads"]
    if not 0 <= reads["requests"] + reads["feedback"] <= reads["messages"] <= reads["headers"]:
        raise ValueError("Inconsistent host control counts")
    for kind in ("requests", "feedback"):
        counts = row["receiver"]["controlWrites"][kind]
        parts = [counts[key] for key in ("processed", "outstanding", "errors")]
        if min(parts) < 0 or sum(parts) != counts["attempted"]:
            raise ValueError(f"Client write total mismatch for {kind}")


def check_mtu(row):
    if row["profile"].get("mtu") != 1500:
        raise ValueError("Missing benchmark MTU")
    for lane in row["network"]["directions"]:
        peak = max((b["maxUDPPayloadBytes"] for b in lane["buckets"]), default=0)
        if lane["above1472"] != 0 or not 0 < peak <= 1472 or peak != lane["maxUDPPayloadBytes"]:
            raise ValueError("Unverified UDP payload limit")
    sender = row["sender"]
    if any(not 0 <= sample["localPending"] <= sample["datagrams"] for sample in sender["rateSamples"]):
        raise ValueError("Invalid local send counters")
    if {s["flow"] for s in sender["quic"]} != {"media", "control"}:
        raise ValueError("Missing QUIC transfer reports")
    for flow in ("media", "control"):
        last = 0
        for report in sender["quic"]:
            if report["flow"] == flow:
                if not last <= report["fromMs"] < report["toMs"]:
                    raise ValueError("Overlapping QUIC transfer reports")
                last = report["toMs"]


def mtu_summary(row):
    client, host = row["network"]["directions"]
    rates = row["sender"]["rateSamples"]
    # The path counters can be shared. Report one view, never their sum.
    reports = [s for s in row["sender"]["quic"] if s["flow"] == "media"]
    rtt = [s["smoothedRTTMs"] for s in reports if s["smoothedRTTMs"] > 0]
    stats = dict(hostPeakUDPBytes=host["maxUDPPayloadBytes"], clientPeakUDPBytes=client["maxUDPPayloadBytes"],
                 peakSampledLocalPending=max(s["localPending"] for s in rates),
                 sendErrors=rates[-1]["sendErrors"] - rates[0]["sendErrors"],
                 hostPTOs=row["host"]["quicSummary"].get("ptos"),
                 peakSmoothedRTTMs=round(max(rtt), 2) if rtt else None,
                 hostPacketsAfterHold=None, hostHandoffBytesAfterHold=None, quicPacketsAfterHold=None)
    if row["profile"]["scenario"] == "step-1500k-hold" and row["network"]["elapsedMs"] >= 9500:
        stats["hostPacketsAfterHold"] = sum(b["packets"] for b in host["buckets"] if 8500 <= b["startMs"] < 9500)
        # Poll times can slip. Leave blank if a full matched second is unavailable.
        def near(ms):
            return next((s for s in rates if ms <= s["elapsedMs"] < ms + 50), None)
        start, end = near(8500), near(9500)
        if start and end:
            stats["hostHandoffBytesAfterHold"] = end["bytes"] - start["bytes"]
            window = [s for s in reports if start["elapsedMs"] <= s["fromMs"] and s["toMs"] <= end["elapsedMs"]]
            if sum(s["toMs"] - s["fromMs"] for s in window) == end["elapsedMs"] - start["elapsedMs"]:
                stats["quicPacketsAfterHold"] = sum(s["sentPackets"] for s in window)
    return stats


def control_summary(row):
    # Compare whole-session counts rather than measuring across endpoint clocks.
    # Router ages include all encrypted traffic, including acknowledgements.
    writes = row["receiver"]["controlWrites"]
    reads = row["host"]["controlReads"]
    network = row["network"]
    out = {}
    for kind in ("requests", "feedback"):
        for key in ("attempted", "processed", "outstanding", "errors"):
            out[kind + key.capitalize()] = writes[kind][key]
        out[kind + "Read"] = reads[kind]
    out["hostPartialHeaders"] = reads["headers"] - reads["messages"]
    for lane in network["directions"]:
        origin = ("client", "host")[lane["direction"]]
        last = lane.get("lastForwardMs")
        out[origin + "ForwardAgeMs"] = round(network["elapsedMs"] - last) if last is not None else None
        out[origin + "QueueDrops"] = sum(b["queueDrops"] for b in lane["buckets"])
    return out


def outcome(row, *, congestion=False):
    receiver = row["receiver"]
    if congestion and receiver["origin"] == "controlTimeout":
        return "controlTimeout"
    return receiver["media"].get("failure") or row["client"].get("unexpectedEnd", "scheduled")


def observations(row, *, congestion=False):
    profile, client = row["profile"], row["client"]
    trace = row["sender"]["recovery"]
    media = row["receiver"]["media"]
    events = trace["events"]
    queued = {e["picture"]: e for e in events if e["kind"] == "queued"}
    released = {e["picture"] for e in events if e["kind"] == "last"}

    # Use IDs, not clock alignment. Receiver ages run backwards from teardown
    # and include the initial picture, which precedes the sender measurement.
    def matched(kind):
        return {e["picture"] for e in media["keyframeTrace"] if e["kind"] == kind and e["picture"] in queued}

    # Later audio can advance the sequence without completing a picture.
    # Count overlapping attempts separately from actual decoder success.
    pending = {}
    advanced = set()
    overlapping = 0
    previous = None
    for e in events:
        if e["kind"] == "queued":
            if previous is not None and previous not in advanced:
                overlapping += 1
            previous = e["picture"]
        elif e["kind"] == "last":
            pending[e["picture"]] = e["sequence"]
        elif e["kind"] == "feedback" and "sequence" in e:
            for picture, last in list(pending.items()):
                if (e["sequence"] - last) % (2 ** 32) < 2 ** 31:
                    advanced.add(picture)
                    del pending[picture]

    end = events[-1]
    recent = media.get("recent", [])
    tail = None
    # Only use the final receiver window if it falls entirely after the
    # scheduled return to full capacity. Never score it on a disconnect.
    if not client.get("unexpectedEnd") and len(recent) >= 2:
        first, last = recent[0], recent[-1]
        window = first["ageMs"] - last["ageMs"]
        restored = max(ev["endMs"] for ev in profile["events"])
        if window > 0 and client["durationMs"] - first["ageMs"] >= restored:
            tail = round(1000 * (last["decoded"] - first["decoded"]) / window, 2)

    stats = dict(scenario=profile["scenario"], arm=profile["experiment"], seed=profile["seed"],
                outcome=outcome(row, congestion=congestion),
                durationMs=round(client["durationMs"]), longestGapMs=round(client["longestGapMs"]),
                finalDecodeFps=tail, routerDrops=row["network"]["queueDrops"],
                queueP95Ms=row["host"]["summary"].get("queueMS", {}).get("p95"),
                audioKbps=round(8 * trace["audioBytes"] / end["elapsedMs"], 2) if end["elapsedMs"] else None,
                requests=sum(e["kind"] == "request" for e in events),
                medianKeyframeBytes=median([e["bytes"] for e in queued.values()]) if queued else None,
                queued=len(queued), handedOff=len(released), feedbackPassed=len(advanced),
                overlapping=overlapping, assembled=len(matched(2)), decoded=len(matched(3)),
                endVideoQueueBytes=end["rates"]["queuedBytes"], endPacingKbps=end["rates"]["pacingKbps"],
                assemblyWaiting=media["assemblyNeedsKeyframe"], decoderWaiting=media["awaitingKeyframe"],
                overflows=recent[-1]["overflows"] if recent else None)
    if "compactPackets" in trace:
        # Every compact packet carries 5 ms. Use its own active time, since
        # a shorter session otherwise changes the fraction spent in warmup.
        count = trace["compactPackets"]
        stats.update(compactPackets=count,
                     compactKbps=round(8 * trace["compactBytes"] / (count * 5), 2) if count else None,
                     smallRecoverySubmissions=sum(e["kind"] == "smallRecovery" for e in events),
                     capacityProbes=sum(e["kind"] == "capacityProbe" for e in events),
                     concealedAudio=row["host"]["summary"].get("concealedAudio"))
    if "controlWrites" in row["receiver"] and "controlReads" in row["host"] and "directions" in row["network"]:
        stats.update(control_summary(row))
    if profile.get("mtu") == 1500:
        stats.update(mtu_summary(row))
    if profile.get("clientTrace"):
        stats.update(delivery.summary(row))
    if congestion:
        stats["origin"] = row["receiver"]["origin"]
        for key in ("bufferGuard", "emergencyBudget", *GUARD_COUNTERS, *BUDGET_COUNTERS):
            stats[key] = trace[key]
    return stats


def as_csv(trials, *, congestion=False):
    rows = [observations(r, congestion=congestion) for r in trials if "failed" not in r]
    if not rows:
        return ""
    output = io.StringIO()
    writer = csv.DictWriter(output, fieldnames=list(rows[0]), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
    return output.getvalue()
