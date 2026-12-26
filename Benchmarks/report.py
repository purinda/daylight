"""Validate recorder coverage and compare the same workload and network seeds."""
import statistics
from collections import defaultdict

from reference import ORIGINAL, REFERENCE, align


def rate_samples(row):
    # The test host may continue to poll while the client tears down.
    samples = [s for s in row["sender"].get("rateSamples", [])
               if s["elapsedMs"] <= row["client"]["durationMs"]]
    counters = ("pictures", "heldBack", "keyframeRequests", "keyframes", "forcedKeyframes")
    if (not samples or samples[0]["elapsedMs"] != 0 or
            (len(samples) == 1 and row["client"]["durationMs"] >= 500) or
            any(not 0 < s["targetKbps"] <= row["host"]["maximumKbps"] for s in samples) or
            any(a["elapsedMs"] >= b["elapsedMs"] or any(a[k] > b[k] for k in counters)
                for a, b in zip(samples, samples[1:]))):
        raise ValueError("Missing or inconsistent sender trace")
    return samples


def validate(row):
    profile, c, n, h = (row[key] for key in ("profile", "client", "network", "host"))
    for observation in [c, n]:
        for key in ["scenario", "seed"]:
            if observation[key] != profile[key]:
                raise ValueError("Profile and observation mismatch")
    if (h["path"], h["width"], h["height"], h["codec"], h["fps"], h["maximumKbps"]) != (
            "internet", 1920, 1080, "HEVC", 60, 5000):
        raise ValueError("Unexpected stream negotiation")
    if not n["packets"] or n["sendErrors"] or n["packets"] != sum(
            n[k] for k in ("delivered", "queueDrops", "randomDrops", "outageDrops", "pending", "sendErrors")):
        raise ValueError("Incomplete network simulation")
    if profile.get("traceRate"):
        rate_samples(row)
    if not c.get("unexpectedEnd"):
        if row["receiver"]["origin"] != "clientStop":
            raise ValueError("Teardown disagrees with the client outcome")
        if abs(c["durationMs"] - profile["durationMs"]) > 500 or n["elapsedMs"] < profile["durationMs"] - 100:
            raise ValueError("Incomplete measurement window")
        if not c["submitted"] or not c["cursorSamples"] or not h["summary"].get("datagrams"):
            raise ValueError("No picture, cursor or feedback measurements")
        if any(ev.get("outage") for ev in profile["events"]) and not n["outageDrops"]:
            raise ValueError("Outage not exercised")
        if any(ev.get("holdUntilEnd") for ev in profile["events"]) and not n.get("heldPackets"):
            raise ValueError("Delivery hold not exercised")
        if profile.get("workload") == REFERENCE:
            align(row)
        elif "reference" in c or "referenceTicks" in row["sender"]:
            raise ValueError("Reference data in a legacy trial")


def grouped(result):
    if result.get("schema") != 1 or result.get("workload") not in (ORIGINAL, REFERENCE):
        raise ValueError("Unknown results format")
    groups = defaultdict(list)
    for row in result["trials"]:
        if row["profile"].get("workload", ORIGINAL) != result["workload"]:
            raise ValueError("Unexpected trial workload")
        if "failed" not in row:
            validate(row)
        groups[row["profile"]["scenario"]].append(row)
    return groups


def median(values):
    valid = [x for x in values if x is not None]
    return statistics.median(valid) if valid else None


def fmt(number, digits=1):
    return f"{number:.{digits}f}" if number is not None else "—"


def cursor_coverage(row):
    # A stroke schedules one position per tick. A suppressed move must
    # not look like a faster response by contributing no timing at all.
    return 100 * row["client"]["cursorSamples"] / (row["profile"]["durationMs"] * 60 / 1000)


def decoder_count(row, key):
    # Counters are cumulative. Summing the receiver's half-second reports
    # would count the same overflow repeatedly.
    reports = row["receiver"].get("media", {}).get("recent", [])
    return reports[-1].get(key) if reports else None


def reference_table(groups):
    lines = ["## Clock and moving detail", "",
             "| Profile | Slots | Source skipped | Source repeats | Received IDs | Unmatched IDs | Repeats | Unreadable | Read % | Samples | Y dB | UV dB |",
             "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|"]
    for name, trials in groups.items():
        complete = [t for t in trials if "failed" not in t and not t["client"].get("unexpectedEnd")]
        if not complete:
            continue
        samples = [align(t) for t in complete]
        def total(key):
            return sum(s[key] for s in samples)
        def detail(key):
            return fmt(median(t["client"]["reference"][key] for t in complete))
        low, high = total("missingMin"), total("missingMax")
        unmatched = str(low) if low == high else f"{low}–{high}"
        lines.append(f"| {name} | {total('slots')} | {total('sourceSkipped')} | {total('sourceRepeats')} | "
                     f"{total('uniqueReceived')} | {unmatched} | {total('repeated')} | {total('unreadable')} | "
                     f"{min(s['coverage'] for s in samples):.2f} | "
                     f"{sum(t['client']['reference']['detailSamples'] for t in complete)} | "
                     f"{detail('lumaPsnrDb')} | {detail('chromaPsnrDb')} |")
    lines += ["", "Counts are totals across completed trials. Read % is the lowest marker coverage. "
              "Y and UV are median moving-patch PSNR. Higher is better.", "",
              "Attribution covers the first through last readable submitted ID in each trial. "
              "Source skipped counts 60 Hz slots never produced. Unmatched IDs were produced but never "
              "identified at submission. Unreadable markers widen the bounds. Check full-window gaps too. "
              "These counts cannot isolate packet loss or measure one-way latency.", ""]
    return lines


def rate_table(rows):
    lines = ["## Sender response by trial", "",
             "| Profile | End | Time ms | Worst gap ms | First cut at ms | Start kbps | Low kbps | Last kbps | Requests | Keyframes |",
             "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|"]
    for row in rows:
        c = row["client"]
        samples = rate_samples(row)
        first, last = samples[0], samples[-1]
        cut = next((s["elapsedMs"] for s in samples if s["targetKbps"] < first["targetKbps"]), "—")
        end = row["receiver"].get("media", {}).get("failure") or c.get("unexpectedEnd", "scheduled")
        lines.append(f"| {row['profile']['scenario']} | {end} | {c['durationMs']:.0f} | {c['longestGapMs']:.0f} | "
                     f"{cut} | {first['targetKbps']} | {min(s['targetKbps'] for s in samples)} | {last['targetKbps']} | "
                     f"{last['keyframeRequests'] - first['keyframeRequests']} | {last['keyframes'] - first['keyframes']} |")
    return lines + ["", "Includes early endings. First cut is the first lower target observed on the 250 ms "
                    "sampling schedule, timed from the start of the trial. Targets are encoder settings. "
                    "Counts cover the first through last sample. An encoded keyframe may never reach the decoder.", ""]


def markdown(result):
    groups = grouped(result)
    fixture = result["fixture"]
    lines = [
        "# Daylight streaming measurements", "",
        f"{result['startedUTC']} · {fixture['cpu']} · {fixture['device']} simulator · {fixture['video']} · {result['workload']}", "",
        " | ".join(f"{k} {v['commit'][:10]}" + (" (dirty)" if v["dirty"] else "")
                   for k, v in result["revisions"].items()), "",
        f"Trials recorded {len(result['trials'])}/{result['planned']}. "
        "Each column uses the median of completed trials, including per-trial percentiles, "
        "unless marked as a total, range, minimum or worst value.", "",
        "## Stability and pacing", "",
        "| Profile | Completed | Unexpected ends | Invalid | FPS | p95 interval ms | Worst gap ms | Gaps >250 ms | RTT ms | p95 queue ms |",
        "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|"
    ]
    details, recovery, coverage, decoder = [], [], [], []
    for name, rows in groups.items():
        valid = [r for r in rows if "failed" not in r]
        complete = [r for r in valid if not r["client"].get("unexpectedEnd")]
        clients = [r["client"] for r in complete]
        hosts = [r["host"]["summary"] for r in complete]
        def client(key, digits=1):
            return fmt(median(c.get(key) for c in clients), digits)
        def host(key, quantile):
            return fmt(median(h.get(key, {}).get(quantile) for h in hosts))
        gap = max((c["longestGapMs"] for c in clients), default=None)
        stalls = sum(c["stalls250"] for c in clients) if clients else "—"
        lines.append(f"| {name} | {len(complete)}/{len(rows)} | {len(valid)-len(complete)} | {len(rows)-len(valid)} | "
                     f"{client('submissionFps')} | {client('intervalP95Ms')} | {fmt(gap)} | {stalls} | "
                     f"{host('roundTripMS', 'median')} | {host('queueMS', 'p95')} |")
        details.append(f"| {name} | {client('startupMs')} | {client('stalledMs')} | {client('cursorP95Ms', 3)} | "
                       f"{client('correctionP95Px', 2)} | {client('patchPsnrDb')} | {host('hostFrameMS', 'p95')} | "
                       f"{fmt(median(r['sender'].get('cpuPercent') for r in complete))} | {client('cpuPercent')} |")
        missing = median(100 * h["missing"] / h["datagrams"] for h in hosts if "missing" in h)
        recoveries = sum(h.get("requestToDecodeMS", {}).get("count", 0) for h in hosts)
        recovery.append(f"| {name} | {fmt(missing, 2)} | {fmt(median(h.get('skippedFrames') for h in hosts), 0)} | "
                        f"{fmt(median(h.get('concealedAudio') for h in hosts), 0)} | {recoveries if hosts else '—'} | "
                        f"{host('requestToDecodeMS', 'median')} | {host('requestToDecodeMS', 'p95')} |")
        counts = [fmt(median(decoder_count(r, key) for r in complete), 1)
                  for key in ("overflows", "discarded", "refused")]
        decoder.append(f"| {name} | {host('targetKbps', 'median')} | " + " | ".join(counts) + " |")
        rates = [c["submissionFps"] for c in clients]
        span = f"{min(rates):.1f}–{max(rates):.1f}" if rates else "—"
        cursor = min((cursor_coverage(r) for r in complete), default=None)
        coverage.append(f"| {name} | {span} | {fmt(cursor)} | {client('correctionSamples', 0)} | "
                        f"{client('patchSamples', 0)} | {client('replaced', 0)} |")
    lines += ["", "Gaps over 250 ms are totals across all completed trials. FPS counts frames submitted to "
              "the renderer. Stalled time counts excess above 100 ms per gap.", "",
              "## Media loss and recovery", "",
              "| Profile | Missing media % | Skipped frames | Concealed audio | Total recoveries | Request to decode ms | p95 ms |",
              "|---|---:|---:|---:|---:|---:|---:|", *recovery, "",
              "Missing media comes from endpoint feedback. It can differ from the loss injected into the link. "
              "Only completed recoveries have timings. A dash means no sample. Small counts make p95 noisy.", "",
              "## Encoder target and decoder queue", "",
              "| Profile | Target kbps | Queue overflows | Pictures discarded | Decode failures |",
              "|---|---:|---:|---:|---:|", *decoder, "",
              "Each trial uses the last available cumulative receiver counters, including warmup. "
              "Queue overflows count occasions when an incoming picture had no room to wait. "
              "Discarded pictures can also include those waiting for a keyframe.", "",
              "## Responsiveness, fidelity and cost", "",
              "| Profile | Startup ms | Excess stall ms | p95 cursor ms | p95 correction px | Luma dB | p95 host ms | Host CPU % | Client CPU % |",
              "|---|---:|---:|---:|---:|---:|---:|---:|---:|", *details, "",
              "Cursor timing ends at the local UI update. Neither cursor nor frame timing confirms screen presentation. "
              "Luma PSNR covers fixed patches only. CPU uses 100% per core and includes test overhead.", "",
              "## Trial variation and sample coverage", "",
              "| Profile | FPS range | Min cursor moves % | Corrections | Patch samples | Pending frames replaced |",
              "|---|---:|---:|---:|---:|---:|", *coverage, "",
              "Cursor coverage is the fraction of scheduled positions that moved the local pointer. "
              "Comparisons with less than 95% coverage omit cursor timing.",
              "", "The host samples from the first frame through teardown. Client and network measurement "
              "start after warmup. These are synthetic links and a simulator. See docs/benchmarks.md for limits.", ""]
    traced = [r for r in result["trials"] if "failed" not in r and r["profile"].get("traceRate")]
    if traced:
        lines += rate_table(traced)
    if result["workload"] == REFERENCE:
        lines += reference_table(groups)
    return "\n".join(lines)


def compare(reference, candidate):
    if (reference["fixture"], reference["workload"]) != (candidate["fixture"], candidate["workload"]):
        raise ValueError("Different workloads, platforms or settings cannot be compared")
    for data in (reference, candidate):
        if not data["trials"] or data["planned"] != len(data["trials"]):
            raise ValueError("Missing scheduled trials")
    def index(rows):
        by_seed = {row["profile"]["seed"]: row for row in rows}
        if len(by_seed) != len(rows):
            raise ValueError("Duplicate trial seed in a scenario")
        return by_seed
    base = grouped(reference)
    lines = ["# Candidate minus reference", "",
             "Medians of paired changes across identical seeds. Positive FPS is better. "
             "Negative time is better. The bracket shows the range of individual changes.", "",
             "| Profile | Pairs | FPS | p95 interval ms | Stalled ms | p95 cursor ms | p95 correction px | Luma dB |",
             "|---|---:|---:|---:|---:|---:|---:|---:|"]
    costs, movement = [], []
    for name, rows in grouped(candidate).items():
        before, after = index(base[name]), index(rows)
        if set(before) != set(after):
            raise ValueError(f"{name}: different trial seeds or counts")
        pairs = [(before[k], after[k]) for k in before]
        if any(a["profile"] != b["profile"] for a, b in pairs):
            raise ValueError(f"{name}: different profile or duration")
        if any("failed" in r or r["client"].get("unexpectedEnd") for p in pairs for r in p):
            lines.append(f"| {name} | incomplete | See session outcomes | — | — | — | — | — |")
            continue
        def change(read, matched=pairs):
            values = [(read(a), read(b)) for a, b in matched]
            if any(None in pair for pair in values):
                return "—"
            deltas = [b - a for a, b in values]
            return f"{median(deltas):+.3f} [{min(deltas):+.3f}, {max(deltas):+.3f}]"
        def client(key):
            if key == "cursorP95Ms" and any(cursor_coverage(r) < 95 for p in pairs for r in p):
                return "low coverage"
            return change(lambda r: r["client"].get(key))
        lines.append(f"| {name} | {len(pairs)} | " + " | ".join(client(k) for k in
                     ("submissionFps", "intervalP95Ms", "stalledMs", "cursorP95Ms", "correctionP95Px", "patchPsnrDb")) + " |")
        costs.append(f"| {name} | " + " | ".join([
            change(lambda r: r["host"]["summary"].get("queueMS", {}).get("p95")),
            change(lambda r: r["host"]["summary"].get("hostFrameMS", {}).get("p95")),
            change(lambda r: decoder_count(r, "overflows")), change(lambda r: decoder_count(r, "discarded")),
            change(lambda r: r["sender"].get("cpuPercent")), client("cpuPercent")]) + " |")
        if candidate["workload"] == REFERENCE:
            stats = [(align(a), align(b)) for a, b in pairs]
            if any(s["unreadable"] for pair in stats for s in pair):
                movement.append(f"| {name} | incomplete marker coverage | {client('stalledMs')} | — | — | — | — | — |")
            else:
                # A long freeze at either boundary can shorten the common
                # span. Compare rates and expose the lost time alongside them.
                movement.append(f"| {name} | " + " | ".join([
                    change(lambda r: r["slots"], stats),
                    client("stalledMs"),
                    change(lambda r: 100 * r["sourceSkipped"] / r["slots"], stats),
                    change(lambda r: 100 * r["missingMax"] / (r["uniqueReceived"] + r["missingMax"]), stats),
                    change(lambda r: 100 * r["repeated"] / (r["uniqueReceived"] + r["repeated"]), stats),
                    change(lambda r: r["client"]["reference"]["lumaPsnrDb"]),
                    change(lambda r: r["client"]["reference"]["chromaPsnrDb"])]) + " |")
    if costs:
        lines += ["", "| Profile | p95 queue ms | p95 host frame ms | Overflows | Discarded | Host CPU points | Client CPU points |",
                  "|---|---:|---:|---:|---:|---:|---:|", *costs]
    if movement:
        lines += ["", "| Profile | Matched slots | Stalled ms | Source skipped pp | Unmatched pp | Repeats pp | Y dB | UV dB |",
                  "|---|---:|---:|---:|---:|---:|---:|---:|", *movement, "",
                  "Rate changes are in percentage points (pp) of matched time slots, generated pictures "
                  "and renderer submissions respectively. A freeze at either end can shorten the matched "
                  "span. Check full-window stalled time before interpreting any change in rates."]
    return "\n".join(lines) + "\n"
