#!/usr/bin/env python3
"""Write the public account directory's origin to a built Info.plist before signing."""
import os
from pathlib import Path
import plistlib
import re
import sys


def configuration(origin):
    if not origin:
        return {}
    # Apple registers the exact HTTPS origin and callback. No extra path,
    # user info, private port, query, or non-ASCII alternative spelling.
    host = origin.removeprefix("https://")
    labels = host.split(".")
    if (host == origin or len(host) > 253 or len(labels) < 2 or labels[-1].isdigit()
            or any(not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
                   for label in labels)):
        raise ValueError("DAYLIGHT_PUBLIC_ORIGIN must be an HTTPS origin with a DNS name")
    return {"DaylightAccountOrigin": origin}


def main(path):
    settings = configuration(os.environ.get("DAYLIGHT_PUBLIC_ORIGIN", ""))
    if not settings:
        return
    info = plistlib.loads(path.read_bytes())
    info.update(settings)
    path.write_bytes(plistlib.dumps(info, sort_keys=False))


if __name__ == "__main__":
    try:
        main(Path(sys.argv[1]))
    except ValueError as error:
        sys.exit(str(error))
