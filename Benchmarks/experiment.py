"""Run the matched keyframe recovery experiment on a booted simulator."""
import argparse
import datetime
import json
from pathlib import Path
import subprocess
import sys

import benchmark as b
from delivery import check_delivery, frame_csv
from recovery import as_csv, check_congestion, check_mtu, check_transport, outcome
from report import fmt, median, rate_samples, validate


SCENARIOS = ("step-500k", "step-1500k-hold")
ARMS = ("baseline", "A", "B", "AB")
REPEATS = 5
# Keep ordinary benchmark reports from pooling the four arms by scenario.
SCHEMA = "keyframe-experiment-v1"
INDEPENDENT = "independent-recovery-v1"
COMBINED = "combined-recovery-v1"
REALISTIC = "ipv4-mtu-1500-v1"
CLIENT_TRACE = "client-delivery-v1"
CONGESTION = "congestion-v1"
CLIENT_TRACES = (CLIENT_TRACE, CONGESTION)
MTU_TRACES = (REALISTIC, *CLIENT_TRACES)


def policies(schema):
    if schema == SCHEMA:
        return ARMS
    if schema == INDEPENDENT:
        return ("baseline", "audio", "keyframe", "A", "probe")
    if schema in (COMBINED, REALISTIC, CLIENT_TRACE):
        return ("baseline", "A", "keyframe", "combined")
    if schema == CONGESTION:
        return ("baseline", "buffer", "emergency", "both")
    raise ValueError("Unknown comparison")


def plan(schema=SCHEMA):
    arms = policies(schema)
    pairs = {}
    for profile in b.plan("bandwidth-step", REPEATS, 22, b.REFERENCE):
        if profile["scenario"] in SCENARIOS:
            pairs.setdefault(profile["seed"], {})[profile["scenario"]] = profile
    # Interleave paths. For each path, rotate every arm through each
    # position once per complete rotation.
    for i, pair in enumerate(pairs.values()):
        paths = SCENARIOS if i % 2 == 0 else SCENARIOS[::-1]
        for turn in range(len(arms)):
            for offset, name in enumerate(paths):
                # Keep the original four-policy order for saved comparisons.
                shift = offset if schema == SCHEMA else SCENARIOS.index(name)
                arm = arms[(turn - i + 2 * shift) % len(arms)]
                profile = dict(pair[name], experiment=arm)
                if schema in MTU_TRACES:
                    profile["mtu"] = 1500
                if schema in CLIENT_TRACES:
                    profile["clientTrace"] = True
                yield profile


def check_trace(row, schema=SCHEMA):
    arm = row["profile"]["experiment"]
    trace = row["sender"]["recovery"]
    media = row["receiver"]["media"]
    if schema == CONGESTION:
        check_congestion(row)
    else:
        chosen = (trace["paceFromDelivery"], trace["waitForProgress"], trace.get("compactAudio", False),
                  trace.get("smallKeyframes", False), trace.get("probeDeliveryCapacity", False))
        if chosen != (arm in ("A", "AB", "probe", "combined"), arm in ("B", "AB"), arm in ("audio", "combined"),
                      arm in ("keyframe", "combined"), arm == "probe"):
            raise ValueError("The active sender policies did not match the trial")
    events = trace["events"]
    if (trace["truncated"] or not events or events[-1]["kind"] != "end" or
            not any(e["kind"] == "feedback" for e in events) or
            not media.get("keyframeTrace") or "assemblyNeedsKeyframe" not in media):
        raise ValueError("Missing or incomplete endpoint trace")
    if schema == COMBINED or schema in MTU_TRACES:
        check_transport(row)
        if schema in MTU_TRACES:
            check_mtu(row)
        if schema in CLIENT_TRACES:
            check_delivery(row)
        if row["profile"]["scenario"] == "step-1500k-hold" and row["network"]["heldPackets"] == 0:
            raise ValueError("No traffic experienced the scheduled hold")


def check(data):
    schedule = list(plan(data["schema"]))
    profiles = [r["profile"] for r in data["trials"]]
    if (data["workload"] != b.REFERENCE or
            data["planned"] != len(schedule) or profiles != schedule[:len(profiles)]):
        raise ValueError("Results do not match the recovery experiment schedule")
    for row in data["trials"]:
        if "failed" not in row:
            validate(row)
            check_trace(row, data["schema"])


def summary(data):
    rows = data["trials"]
    fixture = data["fixture"]
    arms = policies(data["schema"])
    description = {
        SCHEMA: "A changes pacing during overload. B changes keyframe retries. AB enables both.",
        INDEPENDENT: ("Audio and smaller recovery frames each run against baseline. "
                      "Probe changes only the capacity recovery rule relative to A."),
        COMBINED: ("Combined enables delivery-based pacing (A), compact audio and smaller recovery frames. "
                   "Keyframe retry suppression and capacity probing are off in all four groups."),
        REALISTIC: ("The four combined-experiment policies use a 1,500-byte IPv4 limit. "
                    "Both peers advertise a maximum UDP payload of 1,472 bytes. "
                    "QUIC transfer reports are separate views of one connection."),
        CLIENT_TRACE: ("Same four policies and 1,500-byte IPv4 MTU. Client transport reports "
                       "and packet counts for individual recovery pictures are enabled."),
        CONGESTION: ("The buffer guard and emergency budget run separately and together against baseline. "
                     "All four use a 1,500-byte IPv4 MTU, client QUIC reports and recovery packet counts. "
                     "Earlier experimental policies are disabled."),
    }[data["schema"]]
    lines = [
        "# Keyframe recovery experiment", "",
        f"{data['startedUTC']} · {fixture['device']} simulator · {fixture['video']}", "",
        " | ".join(f"{k} {v['commit'][:10]}" + (" (dirty)" if v["dirty"] else "")
                   for k, v in data["revisions"].items()), "",
        f"Recorded {len(rows)}/{data['planned']} trials. Each arm uses five matched seeds per path. "
        + description, "",
        "Each trial starts at 100 Mbps with 10 ms RTT. From 5 to 13 seconds the two paths cap "
        "capacity at 500 kbps or 1.5 Mbps. The latter also holds packets from 6 to 8.5 seconds.", "",
        "## Stability and completed trials", "",
        "| Path | Arm | Finished | Early | Invalid | FPS | Worst gap ms | Gaps >250 ms | Host CPU % | Client CPU % |",
        "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|"]
    for path in SCENARIOS:
        for arm in arms:
            group = [r for r in rows if r["profile"]["scenario"] == path and r["profile"]["experiment"] == arm]
            valid = [r for r in group if "failed" not in r]
            finished = [r for r in valid if not r["client"].get("unexpectedEnd")]
            clients = [r["client"] for r in finished]
            gap = max((c["longestGapMs"] for c in clients), default=None)
            lines.append(f"| {path} | {arm} | {len(finished)}/{len(group)} | {len(valid)-len(finished)} | "
                         f"{len(group)-len(valid)} | {fmt(median(c['submissionFps'] for c in clients))} | "
                         f"{fmt(gap)} | {fmt(median(c['stalls250'] for c in clients))} | "
                         f"{fmt(median(r['sender'].get('cpuPercent') for r in finished))} | "
                         f"{fmt(median(c.get('cpuPercent') for c in clients))} |")
    lines += ["", "Finished counts use recorded trials as the denominator. FPS, gap counts and CPU are medians "
              "across finished trials only. The worst gap is the maximum across finished trials. CPU uses 100% per core.",
              "", "## Individual outcomes", "",
              "| Path | Arm | Seed | End | Time ms | Gap ms | Requests | Keyframes | Router drops | p95 queue ms | Missing % |",
              "|---|---|---:|---|---:|---:|---:|---:|---:|---:|---:|"]
    for row in rows:
        p = row["profile"]
        prefix = f"| {p['scenario']} | {p['experiment']} | {p['seed']} |"
        if "failed" in row:
            lines.append(f"{prefix} Invalid ({row['failed']}) |" + " — |" * 7)
            continue
        c, h = row["client"], row["host"]["summary"]
        samples = rate_samples(row)
        requests = samples[-1]["keyframeRequests"] - samples[0]["keyframeRequests"]
        frames = samples[-1]["keyframes"] - samples[0]["keyframes"]
        missing = 100 * h["missing"] / h["datagrams"] if h.get("datagrams") and "missing" in h else None
        end = outcome(row, congestion=data["schema"] == CONGESTION)
        lines.append(f"{prefix} {end} | {c['durationMs']:.0f} | {c['longestGapMs']:.0f} | {requests} | "
                     f"{frames} | {row['network']['queueDrops']} | {fmt(h.get('queueMS', {}).get('p95'))} | "
                     f"{fmt(missing, 2)} |")
    lines += ["", "Early endings have shorter windows. Gap is the longest interval between renderer submissions "
              "including boundary gaps. Requests and encoded keyframes use the sender’s 250 ms samples. "
              "The router counts queue drops in both directions. Queue delay and missing media come from "
              "endpoint feedback. A dash means no observation.", ""]
    return "\n".join(lines)


def write(path, text):
    pending = path.with_suffix(".tmp")
    pending.write_text(text)
    pending.replace(path)


def run(simulator, resume=None, schema=SCHEMA):
    device, runtime = b.simulator(simulator)
    if resume:
        data = json.loads((resume / "results.json").read_text())
        check(data)
        schema = data["schema"]
    schedule = list(plan(schema))
    b.build(device)
    meta = b.metadata(simulator, runtime, b.REFERENCE)
    if resume:
        folder = resume
        if any(data[k] != meta[k] for k in ("fixture", "revisions")):
            raise ValueError("Resume requires the same fixture and source revisions")
    else:
        folder = b.OUTPUT / datetime.datetime.now().strftime("experiment-%Y%m%d-%H%M%S-%f")
        folder.mkdir(parents=True)
        data = dict(meta, schema=schema, planned=len(schedule), trials=[])
    b.log(f"Results: {folder}")
    rows = data["trials"]
    for profile in schedule[len(rows):]:
        b.log(f"[{len(rows)+1:02}/{len(schedule)}] {profile['scenario']} {profile['experiment']} seed {profile['seed']}")
        try:
            row = b.measure(profile, device)
            check_trace(row, schema)
            c = row["client"]
            b.log(f"  {c['durationMs']:.0f} ms, worst gap {c['longestGapMs']:.0f} ms, "
                  f"end: {c.get('unexpectedEnd', 'scheduled')}")
        except (OSError, KeyError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
            b.log(f"  Incomplete trial: {error}")
            row = {"profile": profile, "failed": type(error).__name__}
        rows.append(row)
        write(folder / "results.json", json.dumps(data, allow_nan=False) + "\n")
        write(folder / "summary.md", summary(data))
        write(folder / "recovery.csv", as_csv(rows, congestion=schema == CONGESTION))
        if schema in CLIENT_TRACES:
            write(folder / "frames.csv", frame_csv(rows))
    return data


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--simulator", choices=["iPhone 18 Pro", "iPhone 17"], default="iPhone 18 Pro")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--independent", action="store_const", dest="schema", const=INDEPENDENT,
                      help="Compare audio, keyframe size and pacing recovery with matched controls")
    mode.add_argument("--combined", action="store_const", dest="schema", const=COMBINED,
                      help="Compare the three changes together against baseline, pacing and smaller frames")
    mode.add_argument("--mtu-1500", action="store_const", dest="schema", const=REALISTIC,
                      help="Repeat --combined with an IPv4 MTU of 1500 and QUIC diagnostics")
    mode.add_argument("--client-trace", action="store_const", dest="schema", const=CLIENT_TRACE,
                      help="Repeat --mtu-1500 with client QUIC and recovery packet counts")
    mode.add_argument("--congestion", action="store_const", dest="schema", const=CONGESTION,
                      help="Compare the buffer guard, emergency budget and both using the client trace schedule")
    mode.add_argument("--resume", type=Path, metavar="DIRECTORY", help="Continue an interrupted run")
    mode.add_argument("--report", type=Path, metavar="RESULTS.json", help="Summarise without starting a simulator")
    args = parser.parse_args()
    try:
        schema = args.schema or SCHEMA
        data = json.loads(args.report.read_text()) if args.report else run(args.simulator, args.resume, schema)
        check(data)
        b.log(summary(data))
        rows = data["trials"]
        if len(rows) != data["planned"] or any("failed" in r for r in rows):
            return 1
        return 2 if any(r["client"].get("unexpectedEnd") for r in rows) else 0
    except KeyboardInterrupt:
        parser.exit(130, "Interrupted. Use --resume with the printed results directory.\n")
    except (OSError, KeyError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    sys.exit(main())
