#!/usr/bin/env python3
"""Write public coordinator locations to a built Info.plist before signing."""
from ipaddress import IPv4Address
import os
from pathlib import Path
import plistlib
import re
import sys


def configuration(origin, rendezvous):
    if not origin and not rendezvous:
        return {}
    # Apple registers the exact HTTPS origin and callback. No extra path,
    # user info, private port, query, or non-ASCII alternative spelling.
    host = origin.removeprefix("https://")
    labels = host.split(".")
    if (host == origin or len(host) > 253 or len(labels) < 2 or labels[-1].isdigit()
            or any(not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
                   for label in labels)):
        raise ValueError("DAYLIGHT_PUBLIC_ORIGIN must be an HTTPS origin with a DNS name")
    address, _, port = rendezvous.partition(":")
    try:
        ip = IPv4Address(address)
    except ValueError:
        raise ValueError("DAYLIGHT_PUBLIC_RENDEZVOUS requires a public IPv4 address") from None
    if (not ip.is_global or ip.is_multicast or ip.is_reserved
            or not re.fullmatch("[1-9][0-9]{3,4}", port) or not 1024 <= int(port) <= 65535):
        raise ValueError("DAYLIGHT_PUBLIC_RENDEZVOUS must be a public IPv4:port")
    return {"DaylightAccountOrigin": origin, "DaylightRendezvous": rendezvous}


def main(path):
    settings = configuration(os.environ.get("DAYLIGHT_PUBLIC_ORIGIN", ""),
                             os.environ.get("DAYLIGHT_PUBLIC_RENDEZVOUS", ""))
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
