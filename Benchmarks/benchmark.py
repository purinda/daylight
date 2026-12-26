"""Daylight's local two-process streaming benchmark. Python 3.9+, no third-party packages."""
import argparse
import datetime
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

from report import markdown, compare, validate, fmt
from reference import ORIGINAL, REFERENCE

HERE = Path(__file__).resolve().parent
MAC = HERE.parent
IOS = MAC.parent / "daylight-ios"
KIT = MAC.parent / "daylight-kit"
REPOS = {"daylight": MAC, "daylight-ios": IOS, "daylight-kit": KIT}
HOST_BUILD = MAC / ".build/daylight-host-swift"
BUNDLE = HOST_BUILD / "release/DaylightHostingTests.xctest"
OUTPUT = MAC / ".build/benchmarks"
PROFILES = json.loads((HERE / "profiles.json").read_text())
# Hold capacity fixed and remove injected impairments except propagation.
# This experiment stays separate from the six profiles in the reference.
DELAY_CONTROL = {
    f"clean-{rtt}ms": dict(rttMs=rtt, jitterMs=0, capacityKbps=18_000, lossPpm=0, events=[])
    for rtt in (20, 150)
}
# Restore the same fast path after either 8 or 3.5 seconds.
# A separate delivery pause helps distinguish queue loss from late bursts.
STEP = dict(startMs=5000, endMs=13000, capacityKbps=1500)
HOLD = dict(startMs=6000, endMs=8500, holdUntilEnd=True)
BRIEF_STEP = dict(STEP, endMs=HOLD["endMs"])
BANDWIDTH_STEP = {
    name: dict(rttMs=10, jitterMs=0, capacityKbps=100_000, lossPpm=0, traceRate=True, events=events)
    for name, events in {
        "steady-100m": [],
        "step-1500k": [STEP],
        "step-500k": [dict(STEP, capacityKbps=500)],
        "hold-2500ms": [HOLD],
        "step-1500k-hold": [STEP, HOLD],
        "brief-500k": [dict(BRIEF_STEP, capacityKbps=500)],
        "brief-1500k-hold": [BRIEF_STEP, HOLD],
    }.items()
}
ENV = {k: v for k, v in os.environ.items()
       if not k.startswith(("DAYLIGHT_", "TEST_RUNNER_DAYLIGHT_"))}


def log(message):
    print(message, flush=True)


def run(cmd, cwd=MAC, env=ENV, timeout=45):
    result = subprocess.run(cmd, cwd=cwd, env=env, text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=timeout)
    if result.returncode:
        raise RuntimeError(f"{cmd[0]} failed ({result.returncode}):\n{errors(result.stdout)}")
    return result.stdout.strip()


def errors(output):
    lines = output.splitlines()
    relevant = [s for s in lines if "error:" in s or "✘" in s or "failed" in s.lower()]
    return "\n".join((relevant or lines)[-12:])[-2200:]


def simulator(name):
    devices = json.loads(run(["xcrun", "simctl", "list", "devices", "-j", "booted"]))["devices"]
    matches = [(entry["udid"], runtime) for runtime, rows in devices.items()
               for entry in rows if entry["name"] == name and entry["state"] == "Booted"]
    if len(matches) != 1:
        raise RuntimeError(f"Expected one already booted {name}. No simulator was created or changed.")
    return matches[0]


def xcode(action, device, field=False):
    flags = "OTHER_SWIFT_FLAGS=$(inherited) -DDAYLIGHT_SESSION_DIAGNOSTICS"
    if field:
        flags += " -DDAYLIGHT_REFERENCE_STREAM"
    return ["xcodebuild", action, "-project", "Daylight.xcodeproj", "-scheme", "Daylight",
            "-configuration", "Debug", "-destination", "platform=iOS Simulator,id=" + device,
            "-disableAutomaticPackageResolution", "-parallel-testing-enabled", "NO",
            "-maximum-concurrent-test-simulator-destinations", "1",
            "-only-testing:DaylightTests/RealHostConnectionTests",
            flags, "SWIFT_OPTIMIZATION_LEVEL=-O"]


def build(device, field=False):
    extra = ["-Xswiftc", "-DDAYLIGHT_REFERENCE_STREAM"] if field else []
    log("Building and testing host instrumentation…")
    run(["swift", "test", "--scratch-path", str(HOST_BUILD), "-c", "release",
         "-Xswiftc", "-DDAYLIGHT_HOST_METRICS", *extra, "--filter",
         "DirectHostMetricsTests|BenchmarkLinkTests|BenchmarkDesktopTests|DirectControlTests|ReferenceHostTests"
         "|OtherClientTests.testRateTrace|BenchmarkQUICTests"], timeout=600)
    log("Building optimised simulator client…")
    run(xcode("build-for-testing", device, field), cwd=IOS, timeout=600)


def metadata(name, runtime, workload):
    revisions = {}
    for key, repo in REPOS.items():
        revisions[key] = dict(commit=run(["git", "rev-parse", "HEAD"], repo),
                              dirty=bool(run(["git", "status", "--porcelain"], repo)))
    return {
        "schema": 1, "workload": workload, "revisions": revisions,
        "startedUTC": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "fixture": {"cpu": run(["sysctl", "-n", "machdep.cpu.brand_string"]),
                    "os": run(["sw_vers", "-productVersion"]), "xcode": run(["xcodebuild", "-version"]),
                    "device": name, "runtime": runtime, "hostBuild": "release+metrics",
                    "clientBuild": "debug-O+diagnostics",
                    "video": "1920x1080 HEVC 60 fps 5000 kbps", "path": "loopback-internet"}
    }


def wait_ready(directory, host):
    end = time.monotonic() + 12
    while time.monotonic() < end:
        if (directory / "host.json").is_file():
            return
        if host.poll() is not None:
            raise RuntimeError("Mac host exited during setup:\n" + errors(host.stdout.read()))
        time.sleep(0.05)
    raise RuntimeError("Mac host did not publish its loopback rendezvous")


def extract_host(output):
    for line in reversed(output.splitlines()):
        if line.startswith("{"):
            row = json.loads(line)
            if row.get("event") == "finished":
                return row
    raise RuntimeError("No final host measurement:\n" + errors(output))


def read_session(device, attempt):
    container = run(["xcrun", "simctl", "get_app_container", device, "org.nerdstorm.daylight.ios", "data"])
    path = Path(container) / "Library/Caches/Daylight-session-diagnostics.json"
    for _ in range(20):
        if path.is_file():
            sessions = json.loads(path.read_text())
            for session in reversed(sessions):
                if session.get("attemptID") == attempt:
                    return {k: session[k] for k in ("origin", "reason", "controlSilenceMs", "media",
                                                   "controlError", "durationMs", "controlWrites",
                                                   "clientQUIC", "clientQUICTruncated", "clientEndUptimeMs") if k in session}
        time.sleep(0.1)
    raise RuntimeError("No receiver log matched this attempt")


def trial_timeouts(duration_ms):
    # Xcode startup, pairing, warmup and log collection are outside the
    # sample window. Keep the host alive until after the client deadline.
    client = max(105, (duration_ms + 999) // 1000 + 60)
    return client, client + 15


def exchange(root, device, common, duration_ms, field=False):
    client_timeout, host_timeout = trial_timeouts(duration_ms)
    host_env = dict(ENV, **common, DAYLIGHT_HOST_METRICS="1", DAYLIGHT_OTHER_CLIENT_SECONDS=str(host_timeout))
    client_env = dict(ENV, **{"TEST_RUNNER_" + k: v for k, v in common.items()})
    cmd = ["xcrun", "xctest", "-XCTest", "DaylightHostingTests.OtherClientTests", str(BUNDLE)]
    with subprocess.Popen(cmd, cwd=MAC, env=host_env, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as host:
        try:
            wait_ready(root, host)
            run(xcode("test-without-building", device, field), cwd=IOS, env=client_env, timeout=client_timeout)
        finally:
            (root / "done").touch()
            try:
                output = host.communicate(timeout=12)[0]
            except subprocess.TimeoutExpired:
                host.terminate()
                host.communicate()
                raise RuntimeError("Host did not stop after the trial")
        if host.returncode:
            raise RuntimeError("Test host failed:\n" + errors(output))
    return output


def parse_quic_summary(text):
    """Extract only scalar counters. A partial or absent Apple report is possible."""
    if text.count("quic_conn_log_summary") != 1:
        return {}
    totals = {}
    for key, pattern in (("ptos", r"PTOs: (\d+)"), ("smoothedRTTMs", r"smoothed (\d+) ms"),
                         ("pathMTU", r"Path MTU: (\d+)"), ("minimumMSS", r"minimum MSS: (\d+)")):
        match = re.search(pattern, text)
        if match:
            totals[key] = int(match[1])
    for label, key in (("DATA_BLOCKED", "blocked"), ("STREAM_DATA_BLOCKED", "streamBlocked")):
        match = re.search(r"^\s*" + label + r" frames sent/received: (\d+)/(\d+)", text, re.MULTILINE)
        if match:
            totals[key + "Sent"], totals[key + "Received"] = map(int, match.groups())
    return totals


def host_quic_summary(pid):
    # Query only the finished test host, never the Mac app or general logs.
    predicate = (f'processIdentifier == {int(pid)} AND process == "xctest" '
                 'AND eventMessage CONTAINS "quic_conn_log_summary"')
    try:
        text = run(["/usr/bin/log", "show", "--style", "compact", "--info", "--last", "90s",
                    "--predicate", predicate], timeout=6)
    except (OSError, RuntimeError, subprocess.TimeoutExpired):
        return {}
    return parse_quic_summary(text)


def measure(profile, device):
    # Only this trial's synthetic identity, PIN and coordination files live here.
    with tempfile.TemporaryDirectory(prefix="trial-", dir=OUTPUT) as scratch:
        root = Path(scratch)
        (root / "profile.json").write_text(json.dumps(profile))
        common = {"DAYLIGHT_OTHER_CLIENT": scratch, "DAYLIGHT_OTHER_CLIENT_INTERNET": "1",
                  "DAYLIGHT_BENCHMARK": "1"}
        if profile.get("mtu") == 1500:
            common["DAYLIGHT_BENCHMARK_MTU"] = "1500"
        if profile.get("clientTrace"):
            common["DAYLIGHT_BENCHMARK_CLIENT_TRACE"] = "1"
        output = exchange(root, device, common, profile["durationMs"])
        def read(name):
            return json.loads((root / (name + ".json")).read_text())
        client = read("client")
        attempt = client.pop("attemptID")
        row = dict(profile=profile, host=extract_host(output), client=client,
                   network=read("network"), sender=read("media"), receiver=read_session(device, attempt))
        if profile.get("mtu") == 1500:
            row["host"]["quicSummary"] = host_quic_summary(row["sender"].pop("quicPID"))
        if profile.get("clientTrace"):
            # The two processes share one machine's monotonic uptime. Keep only
            # the difference in the trial, never a wall time or a device uptime.
            end = row["receiver"].pop("clientEndUptimeMs")
            row["receiver"]["endOnRouterMs"] = end - row["network"].pop("startUptimeMs")
        validate(row)
        return row


def plan(scenario, repeats, duration, workload=ORIGINAL):
    if scenario == "delay-control":
        profiles = DELAY_CONTROL
    elif scenario == "bandwidth-step":
        if duration < 15:
            raise ValueError("bandwidth-step requires at least 15 seconds to include recovery")
        profiles = BANDWIDTH_STEP
    elif scenario == "all":
        profiles = PROFILES
    else:
        profiles = {scenario: PROFILES[scenario]}
    names = list(profiles)
    # Rotate the order to avoid testing a particular profile only on a cold host.
    # The link indexes its pseudorandom draws by seed + packet number
    # and by ~seed + time slot. Disjoint blocks avoid shifted repeats.
    for i in range(repeats):
        offset = i % len(names)
        for name in names[offset:] + names[:offset]:
            # Preserve the original profile shape for historical comparisons.
            profile = dict(profiles[name], seed=1001 + (i << 40), scenario=name, durationMs=duration * 1000)
            if workload != ORIGINAL:
                profile["workload"] = workload
                profile["markerBits"] = 48
            yield profile


def execute(args):
    device, runtime = simulator(args.simulator)
    OUTPUT.mkdir(parents=True, exist_ok=True)
    schedule = list(plan(args.scenario, args.repeats, args.duration, args.workload))
    build(device)
    meta = metadata(args.simulator, runtime, args.workload)
    folder = OUTPUT / datetime.datetime.now().strftime("%Y%m%d-%H%M%S-%f")
    folder.mkdir()
    log(f"Results: {folder}")
    rows = []
    for index, profile in enumerate(schedule, 1):
        prefix = f"[{index:02}/{len(schedule)}] {profile['scenario']} seed {profile['seed']}"
        log(prefix)
        try:
            row = measure(profile, device)
            c = row["client"]
            log(f"  {c['submissionFps']:.1f} fps, p95 interval {fmt(c.get('intervalP95Ms'))} ms, "
                f"stalls >250 ms: {c['stalls250']}, end: {c.get('unexpectedEnd', 'scheduled')}")
        except (OSError, KeyError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
            log(f"  Incomplete trial: {error}")
            row = {"profile": profile, "failed": type(error).__name__}
        rows.append(row)
        # Persist aggregate results as they arrive. No synthetic secrets or unfiltered logs.
        result = dict(meta, planned=len(schedule), trials=rows)
        (folder / "results.json").write_text(json.dumps(result, indent=2, allow_nan=False) + "\n")
        (folder / "report.md").write_text(markdown(result))
    return result, folder


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scenario", choices=["all", *PROFILES, "delay-control", "bandwidth-step"], default="all",
                        help="all runs six reference profiles. delay-control isolates RTT. "
                             "bandwidth-step tests capacity drops and delayed delivery (15+ seconds)")
    parser.add_argument("--workload", choices=[ORIGINAL, REFERENCE], default=ORIGINAL,
                        help="Use reference-v2 for a clock-driven stream with embedded frame IDs")
    parser.add_argument("--repeats", type=int, default=5, choices=range(1, 21))
    parser.add_argument("--duration", type=int, default=15, metavar="SECONDS", help="12–180 seconds, default 15")
    parser.add_argument("--simulator", choices=["iPhone 18 Pro", "iPhone 17"], default="iPhone 18 Pro")
    parser.add_argument("--report", type=Path, metavar="RESULTS.json", help="Read existing results without streaming")
    parser.add_argument("--compare", metavar="baseline|RESULTS.json", help="Compare matched scenarios and seeds")
    args = parser.parse_args()
    if not 12 <= args.duration <= 180:
        parser.error("--duration must be 12 to 180 seconds")
    try:
        reference = None
        if args.compare:
            path = HERE / "baseline.json" if args.compare == "baseline" else Path(args.compare)
            reference = json.loads(path.read_text())
            if not args.report and reference["workload"] != args.workload:
                raise ValueError("Select a comparison run with the same workload")
        if args.report:
            result, folder = json.loads(args.report.read_text()), None
        else:
            result, folder = execute(args)
        log(markdown(result))
        if reference:
            comparison = compare(reference, result)
            log(comparison)
            if folder:
                (folder / "comparison.md").write_text(comparison)
        if result["planned"] != len(result["trials"]) or any("failed" in row for row in result["trials"]):
            return 1
        if any(row["client"].get("unexpectedEnd") for row in result["trials"]):
            return 2
        return 0
    except KeyboardInterrupt:
        parser.exit(130, "Benchmark interrupted. Finished trials remain labelled as a partial run.\n")
    except (OSError, ValueError, RuntimeError, KeyError, subprocess.TimeoutExpired) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    sys.exit(main())
