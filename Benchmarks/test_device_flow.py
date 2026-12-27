"""Opt-in integration check for the two dedicated apps using a booted simulator."""
import json
from pathlib import Path
import tempfile

from benchmark import OUTPUT, build, exchange, simulator
from field import match


def exercise(device, route, picture=None):
    with tempfile.TemporaryDirectory(prefix="field-", dir=OUTPUT) as scratch:
        root = Path(scratch)
        common = {"DAYLIGHT_OTHER_CLIENT": scratch, "DAYLIGHT_REFERENCE_STREAM": "1",
                  "DAYLIGHT_OTHER_CLIENT_INTERNET": "1" if route == "internet" else "0"}
        exchange(root, device, common, 5000, field=True)
        client, host = (json.loads((root / f"field-{side}.json").read_text()) for side in ("client", "host"))
        _, result = match(client, [host])
        recovery = host["recovery"]
        if recovery["bufferGuard"] is not True or recovery["emergencyBudget"] is not True:
            raise RuntimeError(f"{route} did not arm both congestion policies")
        if (client["path"] != route or client["outcome"] != "shortRun" or
                not 4900 <= client["durationMs"] < 7000 or result["unreadable"] or host["sendErrors"]):
            raise RuntimeError(f"{route} did not produce a clean timed reference session")
        if picture is not None:
            (root / "field-picture.png").rename(picture)
        print(f"{route}: {result['uniqueReceived']} distinct picture IDs, "
              f"{result['coverage']:.2f}% readable, automatic stop at {client['durationMs']:.0f} ms", flush=True)


if __name__ == "__main__":
    target, _ = simulator("iPhone 18 Pro")
    OUTPUT.mkdir(parents=True, exist_ok=True)
    build(target, field=True)
    for path in ("lan", "internet"):
        exercise(target, path)
