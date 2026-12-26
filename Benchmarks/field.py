"""Read generated-desktop measurements from a Mac and a paired iPhone."""
import argparse
import datetime
import json
import math
from pathlib import Path
import subprocess
import sys
import tempfile

from reference import REFERENCE, align

CACHE = Path("Library/Caches/DaylightBenchmarks")
VIDEO = (1920, 1080, "hevc", 60, 5000)


def read(folder, role, *, skip_unsupported=False):
    records = []
    for path in sorted(folder.glob("*.json")):
        record = json.loads(path.read_text())
        if (record.get("schema"), record.get("role"), record.get("workload")) != (1, role, REFERENCE):
            if skip_unsupported:
                print(f"Skipping unsupported {role} report in {path.name}", file=sys.stderr)
                continue
            raise ValueError(f"Unexpected {role} report in {path.name}")
        routes = ("lan", "internet", "unavailable") if role == "client" else ("lan", "internet")
        if record["path"] not in routes or not math.isfinite(record["startedMs"]):
            raise ValueError(f"Invalid {role} path or time in {path.name}")
        records.append(record)
    return sorted(records, key=lambda r: r["startedMs"])


def video(record):
    return (record.get("width"), record.get("height"), str(record.get("codec")).lower(),
            record.get("fps"), record.get("maximumKbps"))


def match(client, hosts):
    # Session IDs are local to each endpoint. A close start time can only
    # narrow the search. Require the actual per-picture trace as well.
    candidates = []
    for index, host in enumerate(hosts):
        if host["path"] != client["path"] or abs(host["startedMs"] - client["startedMs"]) > 10_000:
            continue
        if video(host) != VIDEO or video(client) != VIDEO:
            continue
        try:
            metrics = align({"client": client, "sender": host})
        except (KeyError, TypeError, ValueError):
            continue
        candidates.append((index, metrics))
    if len(candidates) != 1:
        raise ValueError("ambiguous host traces" if candidates else "no matching host trace or video format")
    return candidates[0]


def timing_issue(client):
    """A valid iPhone clock and submission count do not depend on reading the scene."""
    if client["outcome"] != "completed":
        return client["outcome"]
    if not 149_500 <= client["durationMs"] <= 151_000:
        return "incomplete window"
    if video(client) != VIDEO or client["path"] not in ("lan", "internet"):
        return "unexpected route or video format"
    for key in ("submitted", "stalls250"):
        if type(client.get(key)) is not int or client[key] < 0:
            return "invalid pacing counters"
    longest = client.get("longestGapMs")
    if not isinstance(longest, (int, float)) or not 0 <= longest <= client["durationMs"]:
        return "invalid pacing timing"
    return None


def marker_count(client):
    # Older field traces have the per-submission sentinel but no diagnostics.
    reference = client.get("reference") or {}
    ids, ticks = reference.get("ids"), reference.get("ticks")
    if not isinstance(ids, list) or not isinstance(ticks, list) or len(ids) != len(ticks) or len(ids) != client["submitted"]:
        return None
    readable = 0
    for ordinal, tick in zip(ids, ticks):
        if ordinal == tick == -1:
            continue
        if any(type(n) is not int or not 0 <= n <= 65535 for n in (ordinal, tick)):
            return None
        readable += 1
    return readable


def number(value, digits=1):
    return f"{value:.{digits}f}" if isinstance(value, (int, float)) and math.isfinite(value) else "—"


def client_pacing(start, client, readable):
    markers = f"{readable}/{client['submitted']}" if readable is not None else "—"
    intervals = " / ".join(number(client.get(f"intervalP{p}Ms")) for p in (50, 95, 99))
    return (f"| {start} | {client.get('decoded', '—')} | {client['submitted']} | {client.get('replaced', '—')} | "
            f"{markers} | {intervals} | {client.get('stalls100', '—')} | {number(client.get('stalledMs'))} |")


def report(clients, hosts):
    lines = ["| Start (local) | Route | Outcome | Seconds | FPS | Gaps >250 ms | Max gap ms | Source skipped | Unmatched | Repeats | Marker read | Y / UV dB |",
             "|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|"]
    if not clients:
        raise ValueError("No iPhone reports found")
    issues = [timing_issue(c) for c in clients]
    matches = []
    for c, issue in zip(clients, issues):
        try:
            matches.append(match(c, hosts) if not issue else None)
        except ValueError as error:
            matches.append(str(error))
    used = [m[0] for m in matches if isinstance(m, tuple)]
    complete = 0
    details = []
    pacing = []
    diagnostics = []
    for c, issue, result in zip(clients, issues, matches):
        start = datetime.datetime.fromtimestamp(c["startedMs"] / 1000).strftime("%Y-%m-%d %H:%M:%S")
        seconds = c["durationMs"] / 1000
        diagnostic = (c.get("reference") or {}).get("diagnostics")
        if diagnostic:
            diagnostics.append(f"| {start} | {diagnostic.get('format', '—')} | {diagnostic.get('fallbackFrames', '—')} | "
                               f"{diagnostic.get('unreadable', '—')} | {diagnostic.get('rejectedReason') or '—'} | "
                               f"{number(diagnostic.get('sampleP95Ms'), 3)} | {diagnostic.get('droppedSamples', '—')} |")
        columns = [start, c["path"] + " / " + (c.get("network") or "unknown")]
        if issue:
            lines.append("| " + " | ".join(columns + [issue, f"{seconds:.2f}"] + ["—"] * 8) + " |")
            continue

        readable = marker_count(c)
        pacing.append(client_pacing(start, c, readable))
        reason = None
        if isinstance(result, str):
            reason = "no readable markers" if readable == 0 and c["submitted"] else result
        elif used.count(result[0]) > 1:
            reason = "host trace reused"
        outcome = f"completed (client only, unverified — {reason})" if reason else "completed"
        columns += [outcome, f"{seconds:.2f}", f"{c['submitted']/seconds:.1f}", str(c["stalls250"]),
                    f"{c['longestGapMs']:.1f}"]
        if reason:
            # Never infer a source, delivery loss or image quality from a timestamp alone.
            columns += ["—"] * 5
        else:
            complete += 1
            m, r = result[1], c["reference"]
            unseen = str(m["missingMax"])
            if m["missingMax"] != m["missingMin"]:
                unseen = f"{m['missingMin']}–{unseen}"
            columns += [f"{m['sourceSkipped']}/{m['slots']}", unseen, str(m["repeated"]),
                        f"{m['coverage']:.2f}%", f"{r['lumaPsnrDb']:.1f} / {r['chromaPsnrDb']:.1f}"]
            host = hosts[result[0]]
            summary = host.get("summary") or {}
            rtt = summary.get("roundTripMS")
            rtt_ms = f"{rtt['median']:.1f} / {rtt['p95']:.1f}" if rtt else "—"
            loss = f"{100 * summary['missing'] / summary['datagrams']:.3f}%" if summary.get("datagrams") else "—"
            details.append(f"| {start} | {rtt_ms} | {loss} | {summary.get('skippedFrames', '—')} | "
                           f"{host.get('keyframeRequests', '—')} |")
        lines.append("| " + " | ".join(columns) + " |")
    lines += ["", f"{complete}/{len(clients)} attempts completed with matched measurements. "
              f"{len(pacing)}/{len(clients)} have full-session iPhone timing. "
              "Route shows the Daylight path and starting interface. Confirm 5G on the phone. "
              "FPS counts submissions to the renderer."]
    if pacing:
        lines += ["", "### iPhone pacing", "",
                  "| Start (local) | Decoded | Submitted | Replaced by pacer | Markers read | Interval p50 / p95 / p99 ms | Gaps >100 ms | Stalled ms |",
                  "|---|---:|---:|---:|---:|---:|---:|---:|", *pacing, "",
                  "These are iPhone observations. They cannot establish where frames were lost. "
                  "Stalled time counts the part of each gap beyond 100 ms."]
    if diagnostics:
        lines += ["", "### iPhone marker diagnostics", "",
                  "| Start (local) | FourCC | Fallback frames | Unreadable | Rejection reason | Sample p95 ms | Dropped samples |",
                  "|---|---|---:|---:|---|---:|---:|", *diagnostics]
    if details:
        lines += ["", "### Matched host feedback", "",
                  "| Start (local) | Median / p95 RTT ms | Missing media | Skipped frames | Keyframe requests |",
                  "|---|---:|---:|---:|---:|", *details, "",
                  "Endpoint feedback counts missing media packets. Unmatched pictures can also be dropped locally."]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", type=Path, default=Path.home() / CACHE)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--phone", help="Paired iPhone device identifier")
    source.add_argument("--client", type=Path, help="Directory of iOS benchmark reports")
    args = parser.parse_args()
    try:
        with tempfile.TemporaryDirectory(prefix="daylight-field-") as scratch:
            folder = args.client
            if args.phone:
                folder = Path(scratch) / "reports"
                subprocess.run(["xcrun", "devicectl", "device", "copy", "from", "--device", args.phone,
                                "--domain-type", "appDataContainer", "--domain-identifier", "org.nerdstorm.daylight.ios",
                                "--source", str(CACHE), "--destination", str(folder), "--quiet", "--timeout", "45"],
                               check=True)
            print(report(read(folder, "client", skip_unsupported=bool(args.phone)),
                         read(args.host, "host", skip_unsupported=bool(args.phone))))
    except (KeyError, ValueError, TypeError, OSError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Could not read field measurements: {error}\n")


if __name__ == "__main__":
    main()
