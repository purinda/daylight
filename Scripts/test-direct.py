#!/usr/bin/env python3
"""Run the opt-in Mac/Rust contract tests against disposable loopback servers."""
import argparse
from contextlib import contextmanager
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

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--apple", action="store_true", help="Check the Mac sign-in contract without contacting Apple")
options = parser.parse_args()

root = Path(__file__).resolve().parents[1]
server = Path(os.environ.get("DAYLIGHT_COORDINATOR_DIR", root.parent / "daylight-coordinator"))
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
              if item.get("executable") and item["target"]["name"] == "daylight-coordinator")


@contextmanager
def service(command):
    """Runs one loopback server for as long as the tests need it."""
    with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, text=True) as process:
        try:
            yield process
        finally:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()


def ports(process, *names):
    """The loopback ports in the server's first lines, such as `stun=127.0.0.1:3478`."""
    if not select.select([process.stdout], [], [], 10)[0]:
        sys.exit(f"The {names[0]} server did not start")
    lines = [re.match(rf"{name}=127\.0\.0\.1:(\d+)\b", process.stdout.readline()) for name in names]
    if not all(lines):
        sys.exit(f"Expected a loopback server for {' and '.join(names)}")
    return [line.group(1) for line in lines]


with tempfile.TemporaryDirectory(prefix="daylight-tests-") as directory:
    command = [binary, "--bind", "127.0.0.1:0", "--discovery", "127.0.0.1:0"]
    if options.apple:
        example = server / "deploy/kubernetes/examples/apple-config.example.json"
        apple = json.loads(example.read_text())
        key = Path(directory) / "test.p8"
        subprocess.run(["openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256",
                        "-out", key], check=True)
        apple.update(private_key_path=str(key), database_path=str(Path(directory) / "sessions.sqlite3"))
        config = Path(directory) / "apple.json"
        config.write_text(json.dumps(apple))
        command.extend(["--apple-config", config])
        selection = "CoordinatorLoginTests"
        env["DAYLIGHT_TEST_APPLE_ORIGIN"] = apple["public_origin"]
        env["DAYLIGHT_TEST_APPLE_SERVICE"] = apple["service_id"]
    else:
        credentials = Path(directory) / "devices.json"
        accounts = []
        for role, account in (("HOST", "alice"), ("CLIENT", "alice"), ("OTHER", "bob")):
            token = secrets.token_hex(32)
            env[f"DAYLIGHT_TEST_{role}_TOKEN"] = token
            accounts.append({"account": account, "token": token})
        with os.fdopen(os.open(credentials, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w") as config:
            json.dump(accounts, config)

        command.extend(["--accounts", credentials])
        selection = "Direct[A-Za-z]+Tests|Account(Discovery|HostList|Presence)Tests"

    stun_command = [sys.executable, "Scripts/loopback-stun.py", "--port", "0"]
    with service(command) as coordinator, service(stun_command) as stun:
        _, env["DAYLIGHT_TEST_DISCOVERY_PORT"] = ports(coordinator, "udp", "discovery")
        [env["DAYLIGHT_TEST_STUN_PORT"]] = ports(stun, "stun")
        subprocess.run(["swift", "test", "--scratch-path", ".build/daylight-host-swift",
                        "-Xswiftc", "-DDAYLIGHT_COORDINATOR_TESTS", "--filter",
                        selection],
                       env=env, check=True)
