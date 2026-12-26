"""Read generated-desktop measurements from a Mac and a paired iPhone."""
import argparse
import datetime
import json
import math
from pathlib import Path
import subprocess
import tempfile

from reference import REFERENCE, align

CACHE = Path("Library/Caches/DaylightBenchmarks")
VIDEO = (1920, 1080, "hevc", 60, 5000)


def read(folder, role):
    records = []
    for path in sorted(folder.glob("*.json")):
        record = json.loads(path.read_text())
        if (record.get("schema"), record.get("role"), record.get("workload")) != (1, role, REFERENCE):
            raise ValueError(f"Unexpected {role} report in {path.name}")
        routes = ("lan", "internet", "unavailable") if role == "client" else ("lan", "internet")
        if record["path"] not in routes or not math.isfinite(record["startedMs"]):
            raise ValueError(f"Invalid {role} path or time in {path.name}")
        records.append(record)
    return sorted(records, key=lambda r: r["startedMs"])


def video(record):
    return (record["width"], record["height"], record["codec"].lower(), record["fps"], record["maximumKbps"])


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
        except (KeyError, ValueError):
            continue
        candidates.append((index, metrics))
    if len(candidates) != 1:
        raise ValueError("ambiguous host traces" if candidates else "no matching host trace or video format")
    return candidates[0]


def report(clients, hosts):
    lines = ["| Start (local) | Route | Outcome | Seconds | FPS | Gaps >250 ms | Max gap ms | Source skipped | Unmatched | Repeats | Marker read | Y / UV dB |",
             "|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|"]
    if not clients:
        raise ValueError("No iPhone reports found")
    matches = []
    for c in clients:
        try:
            matches.append(match(c, hosts) if c["outcome"] == "completed" else None)
        except ValueError as error:
            matches.append(str(error))
    used = [m[0] for m in matches if isinstance(m, tuple)]
    complete = 0
    details = []
    for c, result in zip(clients, matches):
        start = datetime.datetime.fromtimestamp(c["startedMs"] / 1000).strftime("%Y-%m-%d %H:%M:%S")
        seconds = c["durationMs"] / 1000
        outcome = c["outcome"]
        if outcome == "completed":
            if not 149.5 <= seconds <= 151:
                outcome = "incomplete window"
            elif isinstance(result, str):
                outcome = result
            elif used.count(result[0]) > 1:
                outcome = "host trace reused"
        columns = [start, c["path"] + " / " + c.get("network", "unknown"), outcome, f"{seconds:.2f}"]
        if outcome != "completed":
            # Never fold truncated runs into the scores for complete runs.
            columns += ["—"] * 8
        else:
            complete += 1
            m, r = result[1], c["reference"]
            unseen = str(m["missingMax"])
            if m["missingMax"] != m["missingMin"]:
                unseen = f"{m['missingMin']}–{unseen}"
            columns += [f"{c['submitted']/seconds:.1f}", str(c["stalls250"]), f"{c['longestGapMs']:.1f}",
                        f"{m['sourceSkipped']}/{m['slots']}", unseen, str(m["repeated"]),
                        f"{m['coverage']:.2f}%", f"{r['lumaPsnrDb']:.1f} / {r['chromaPsnrDb']:.1f}"]
            host = hosts[result[0]]
            summary = host.get("summary", {})
            rtt = summary.get("roundTripMS")
            rtt_ms = f"{rtt['median']:.1f} / {rtt['p95']:.1f}" if rtt else "—"
            loss = f"{100 * summary['missing'] / summary['datagrams']:.3f}%" if summary.get("datagrams") else "—"
            details.append(f"| {start} | {rtt_ms} | {loss} | {summary.get('skippedFrames', '—')} | "
                           f"{c.get('replaced', '—')} | {host.get('keyframeRequests', '—')} |")
        lines.append("| " + " | ".join(columns) + " |")
    lines += ["", f"{complete}/{len(clients)} attempts completed with matched measurements. "
              "Route shows the Daylight path and starting interface. Confirm 5G on the phone. "
              "FPS counts submissions to the renderer."]
    if details:
        lines += ["", "| Start (local) | Median / p95 RTT ms | Missing media | Skipped frames | Replaced by pacer | Keyframe requests |",
                  "|---|---:|---:|---:|---:|---:|", *details, "",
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
            print(report(read(folder, "client"), read(args.host, "host")))
    except (KeyError, ValueError, TypeError, OSError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Could not read field measurements: {error}\n")


if __name__ == "__main__":
    main()
