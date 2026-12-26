"""Validate recorder coverage and compare the same workload and network seeds."""
import statistics
from collections import defaultdict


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
    if not c.get("unexpectedEnd"):
        if row["receiver"]["origin"] != "clientStop":
            raise ValueError("Teardown disagrees with the client outcome")
        if abs(c["durationMs"] - profile["durationMs"]) > 500 or n["elapsedMs"] < profile["durationMs"] - 100:
            raise ValueError("Incomplete measurement window")
        if not c["submitted"] or not c["cursorSamples"] or not h["summary"].get("datagrams"):
            raise ValueError("No picture, cursor or feedback measurements")
        if any(ev.get("outage") for ev in profile["events"]) and not n["outageDrops"]:
            raise ValueError("Outage not exercised")


def grouped(result):
    if result.get("schema") != 1:
        raise ValueError("Unknown results format")
    groups = defaultdict(list)
    for row in result["trials"]:
        if "failed" not in row:
            validate(row)
        groups[row["profile"]["scenario"]].append(row)
    return groups


def median(values):
    valid = [x for x in values if x is not None]
    return statistics.median(valid) if valid else None


def fmt(number, digits=1):
    return f"{number:.{digits}f}" if number is not None else "—"


def markdown(result):
    groups = grouped(result)
    fixture = result["fixture"]
    lines = [
        "# Daylight streaming measurements", "",
        f"{result['startedUTC']} · {fixture['cpu']} · {fixture['device']} simulator · {fixture['video']}", "",
        " | ".join(f"{k} {v['commit'][:10]}" + (" (dirty)" if v["dirty"] else "")
                   for k, v in result["revisions"].items()), "",
        f"Trials recorded {len(result['trials'])}/{result['planned']}. "
        "Values are medians of completed trials. Worst gap is the maximum. Stalls are totals.", "",
        "| Profile | Completed | Unexpected ends | Invalid | FPS | p95 interval ms | Worst gap ms | Gaps >250 ms | RTT ms | p95 queue ms |",
        "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|"
    ]
    details = []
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
    lines += ["", "| Profile | Startup ms | Excess stall ms | p95 cursor ms | p95 correction px | Luma dB | p95 host ms | Host CPU % | Client CPU % |",
              "|---|---:|---:|---:|---:|---:|---:|---:|---:|", *details, "",
              "FPS counts frames submitted to the renderer. Cursor timing ends at the local UI update. "
              "Neither confirms screen presentation. Stalled time counts excess above 100 ms per gap. "
              "Luma PSNR covers fixed patches only. CPU uses 100% per core and includes test overhead.",
              "", "The host samples from the first frame through teardown. Client and network measurement "
              "start after warmup. These are synthetic links and a simulator. See docs/benchmarks.md for limits.", ""]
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
             "| Profile | Pairs | FPS | p95 interval ms | Stalled ms | p95 cursor ms |",
             "|---|---:|---:|---:|---:|---:|"]
    for name, rows in grouped(candidate).items():
        before, after = index(base[name]), index(rows)
        if set(before) != set(after):
            raise ValueError(f"{name}: different trial seeds or counts")
        pairs = [(before[k], after[k]) for k in before]
        if any(a["profile"] != b["profile"] for a, b in pairs):
            raise ValueError(f"{name}: different profile or duration")
        if any("failed" in r or r["client"].get("unexpectedEnd") for p in pairs for r in p):
            lines.append(f"| {name} | incomplete | See session outcomes | — | — | — |")
            continue
        def change(key):
            if any(r["client"].get(key) is None for p in pairs for r in p):
                return "—"
            deltas = [b["client"][key] - a["client"][key] for a, b in pairs]
            return f"{median(deltas):+.3f} [{min(deltas):+.3f}, {max(deltas):+.3f}]"
        lines.append(f"| {name} | {len(pairs)} | " + " | ".join(change(k) for k in
                     ("submissionFps", "intervalP95Ms", "stalledMs", "cursorP95Ms")) + " |")
    return "\n".join(lines) + "\n"
