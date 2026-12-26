"""Correlate local control sends and received recovery fragments without packet payloads."""
import csv
import io


def pictures(row):
    """Match by picture number. The host knows the size even if an entire block was lost."""
    trace, media = row["sender"]["recovery"], row["receiver"]["media"]
    arrivals = {s["picture"]: s for s in media["recoveryPictures"]}
    events = media["keyframeTrace"]
    decoded = {e["picture"] for e in events if e["kind"] == 3}
    assembled = {e["picture"] for e in events if e["kind"] == 2}
    for entry in trace["delivery"]:
        picture = entry["picture"]
        packet = entry["packets"]
        required, parity = packet["data"], packet["parity"]
        released = entry["released"]
        rx = arrivals.get(picture)
        data = rx["data"] if rx else 0
        repair = rx["parity"] if rx else 0
        # Parity can only repair a packet in its own block. A block with
        # no arrivals at all contributes its entire data requirement.
        missing = required - rx["required"] + rx["shortfall"] if rx else required
        if not (0 < required and 0 <= released <= required + parity and 0 <= data <= required
                and 0 <= repair <= parity and data + repair <= released and 0 <= missing <= required):
            raise ValueError("Inconsistent recovery packet counts")
        if picture in decoded and picture not in assembled:
            raise ValueError("Decoded picture lacks assembly event")
        if picture in assembled and (not rx or missing > 0):
            raise ValueError("Incomplete packet coverage for assembled picture")
        if picture in decoded:
            stage = "decoded"
        elif picture in assembled:
            stage = "assembled"
        elif released < required + parity:
            stage = "partialHandoff"
        elif not rx:
            stage = "noArrival"
        elif missing:
            stage = "short"
        else:
            stage = "unassembled"
        yield dict(picture=picture, stage=stage, required=required, parity=parity, released=released,
                   receivedData=data, receivedParity=repair, shortfall=missing,
                   late=rx["late"] if rx else 0, rejected=rx["rejected"] if rx else 0,
                   firstAgeMs=rx["firstAgeMs"] if rx else None, lastAgeMs=rx["lastAgeMs"] if rx else None)


def check_delivery(row):
    receiver, trace = row["receiver"], row["sender"]["recovery"]
    media = receiver["media"]
    if media["recoveryTruncated"] or receiver["clientQUICTruncated"] or len(media["keyframeTrace"]) >= 256:
        raise ValueError("Truncated receiver trace")
    requests = [e.get("picture") for e in media["keyframeTrace"] if e["kind"] == 1]
    read = [e.get("picture") for e in trace["events"] if e["kind"] == "request"]
    writes = receiver["controlWrites"]
    if (len(requests) != writes["requests"]["attempted"] or len(read) != row["host"]["controlReads"]["requests"]
            or requests[:len(read)] != read):
        raise ValueError("Recovery requests do not match in stream order")
    frames = list(pictures(row))
    queued = [e["picture"] for e in trace["events"] if e["kind"] == "queued"]
    handed = [e["picture"] for e in trace["events"] if e["kind"] == "last"]
    if (queued != [p["picture"] for p in frames] or len(set(queued)) != len(queued) or
            handed != [p["picture"] for p in frames if p["released"] == p["required"] + p["parity"]]):
        raise ValueError("Recovery handoff trace mismatch")
    end = receiver["endOnRouterMs"]
    reports = receiver["clientQUIC"]
    if not reports or not 0 < end <= row["network"]["elapsedMs"] + 5 or abs(end - row["client"]["durationMs"]) > 500:
        raise ValueError("Missing client reports or misaligned simulator clocks")
    if not any(s["sentPackets"] for s in reports) or not any(s["applicationSentBytes"] for s in reports):
        raise ValueError("No positive control for client transmission counters")
    previous = {}
    for report in reports:
        if not 0 <= report["toAgeMs"] < report["fromAgeMs"] <= previous.get("toAgeMs", receiver["durationMs"] + 500):
            raise ValueError("Invalid client report interval")
        for kind in ("requests", "feedback"):
            for field in ("attempted", "processed"):
                key = kind + field.capitalize()
                if not previous.get(key, 0) <= report[key] <= writes[kind][field]:
                    raise ValueError("Inconsistent client control counters")
        previous = report


def control(row):
    receiver = row["receiver"]
    end = receiver["endOnRouterMs"]
    lane = row["network"]["directions"][0]
    read = row["host"]["controlReads"]["requests"]
    events = [e for e in receiver["media"]["keyframeTrace"] if e["kind"] == 1]
    previous = None
    quiet_ms = longest = silent_writes = covered = 0
    # Keep the final, incomplete interval out of the attribution. A local
    # completion is only contemporaneous with the reported packet count.
    for s in receiver["clientQUIC"]:
        contiguous = previous and previous["toAgeMs"] == s["fromAgeMs"]
        silent = not s["sentPackets"] and s["applicationSentBytes"] > 0
        if silent:
            quiet_ms = (quiet_ms if contiguous else 0) + s["fromAgeMs"] - s["toAgeMs"]
            longest = max(quiet_ms, longest)
        else:
            quiet_ms = 0
        if contiguous:
            n = max(0, s["requestsProcessed"] - max(read, previous["requestsProcessed"]))
            covered += n
            if silent:
                silent_writes += n
        previous = s
    return dict(unreadRequests=len(events) - read, sampledUnread=covered,
                unreadDuringSilence=silent_writes, clientSilentMs=longest,
                unreadAfterLastArrival=sum(end - e["ageMs"] > lane["lastArrivalMs"] + 100 for e in events[read:]),
                clientReports=len(receiver["clientQUIC"]),
                clientRetransmittedBytes=sum(s["retransmittedBytes"] for s in receiver["clientQUIC"]),
                clientReportTailMs=receiver["clientQUIC"][-1]["toAgeMs"])


def summary(row):
    frames = list(pictures(row))
    stats = control(row)
    for stage in ("partialHandoff", "noArrival", "short", "unassembled"):
        stats[stage] = sum(p["stage"] == stage for p in frames)
    return stats


def frame_csv(trials):
    output = io.StringIO()
    writer = None
    for trial, row in enumerate(trials, 1):
        if "failed" in row:
            continue
        for frame in pictures(row):
            record = dict(trial=trial, **frame)
            if writer is None:
                writer = csv.DictWriter(output, fieldnames=list(record), lineterminator="\n")
                writer.writeheader()
            writer.writerow(record)
    return output.getvalue()
