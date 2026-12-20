#!/usr/bin/env python3
"""Run the opt-in Mac/Rust contract tests against one disposable loopback process."""
import json
import os
from pathlib import Path
import re
import secrets
import select
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
server = Path(os.environ.get("DAYLIGHT_COORDINATOR_DIR", root.parent / "daylight-cordinator"))
if not (server / "Cargo.toml").is_file():
    sys.exit("Set DAYLIGHT_COORDINATOR_DIR to the coordinator source directory.")
os.chdir(root)
env = os.environ.copy()
env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
env.pop("DAYLIGHT_ADMIN_TOKEN", None)
if os.uname().machine != "arm64" or sys.platform != "darwin":
    sys.exit("The embedded host integration tests require an Apple silicon Mac.")
if not shutil.which("cargo"):
    cargo = subprocess.check_output(["rustup", "which", "cargo"], text=True).strip()
    env["PATH"] = str(Path(cargo).parent) + os.pathsep + env["PATH"]
subprocess.run(["./Scripts/prepare-dependencies.sh"], env=env, check=True)
build = subprocess.check_output(["cargo", "build", "--locked", "--message-format=json-render-diagnostics"],
                                cwd=server, env=env, text=True)
binary = next(item["executable"] for item in map(json.loads, build.splitlines())
              if item.get("executable") and item["target"]["name"] == "daylight-cordinator")
with tempfile.TemporaryDirectory(prefix="daylight-tests-") as directory:
    credentials = Path(directory) / "devices.json"
    accounts = []
    for role, account in (("HOST", "alice"), ("CLIENT", "alice"), ("OTHER", "bob")):
        token = secrets.token_hex(32)
        env[f"DAYLIGHT_TEST_{role}_TOKEN"] = token
        accounts.append({"account": account, "token": token})
    with os.fdopen(os.open(credentials, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w") as config:
        json.dump(accounts, config)

    command = [binary, "--bind", "127.0.0.1:0", "--discovery", "127.0.0.1:0", "--accounts", credentials]
    with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, text=True) as process:
        try:
            if not select.select([process.stdout], [], [], 10)[0]:
                sys.exit("Coordinator did not start")
            port = re.match(r"udp=127\.0\.0\.1:(\d+) ", process.stdout.readline())
            if not port:
                sys.exit("Expected a loopback coordinator")
            discovery = re.fullmatch(r"discovery=127\.0\.0\.1:(\d+)", process.stdout.readline().strip())
            if not discovery:
                sys.exit("Expected a loopback device directory")
            env["DAYLIGHT_TEST_DISCOVERY_PORT"] = discovery.group(1)
            env["DAYLIGHT_TEST_UDP_PORT"] = port.group(1)
            subprocess.run(["swift", "test", "--scratch-path", ".build/daylight-host-swift",
                            "-Xswiftc", "-DDAYLIGHT_COORDINATOR_TESTS", "--filter",
                            "Direct(Rendezvous|Session|Transport|PeerIdentity|Recovery|Video[A-Za-z]+)Tests|Account(Discovery|HostList|Presence)Tests"],
                           env=env, check=True)
        finally:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
