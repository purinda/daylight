#!/usr/bin/env python3
"""Run the opt-in Mac/Rust contract tests against one disposable loopback process."""
import os
from pathlib import Path
import re
import select
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
server = Path(os.environ.get("DAYLIGHT_COORDINATOR_DIR", root.parent / "daylight-cordinator"))
if not (server / "Cargo.toml").is_file():
    sys.exit("Set DAYLIGHT_COORDINATOR_DIR to the coordinator source directory.")
os.chdir(root)
env = os.environ.copy()
env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
env.pop("DAYLIGHT_ADMIN_TOKEN", None)
cargo = subprocess.check_output(["rustup", "which", "cargo"], text=True).strip()
env["PATH"] = str(Path(cargo).parent) + os.pathsep + env["PATH"]
subprocess.run(["cargo", "build", "--locked"], cwd=server, env=env, check=True)
binary = server / "target/debug/daylight-cordinator"
with subprocess.Popen([binary, "--bind", "127.0.0.1:0", "--admin", "127.0.0.1:0"],
                      env=env, stdout=subprocess.PIPE, text=True) as process:
    try:
        if not select.select([process.stdout], [], [], 10)[0]:
            sys.exit("Coordinator did not start")
        port = re.match(r"udp=127\.0\.0\.1:(\d+) ", process.stdout.readline())
        if not port:
            sys.exit("Expected a loopback coordinator")
        env["DAYLIGHT_TEST_UDP_PORT"] = port.group(1)
        subprocess.run(["swift", "test", "--scratch-path", ".build/daylight-host-swift",
                        "-Xswiftc", "-DDAYLIGHT_COORDINATOR_TESTS", "--filter",
                        "DirectRendezvousTests|DirectSessionTests|DirectPeerIdentityTests|AccountDiscoveryTests"],
                       env=env, check=True)
    finally:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
