#!/usr/bin/env python3
"""A STUN server for one Mac, so that tests and development need no public one.

It answers binding requests (RFC 8489) over IPv4 on loopback only.
"""
import argparse
import signal
import socket
import struct
import sys

COOKIE = 0x2112A442
HEADER = struct.Struct("!HHI12s")


def answer(request, sender):
    """The reply that tells `sender` the address and port it was seen from."""
    if len(request) < HEADER.size:
        return None
    kind, length, cookie, transaction = HEADER.unpack_from(request)
    if kind != 0x0001 or cookie != COOKIE or length != len(request) - HEADER.size:
        return None
    address, port = sender
    number = int.from_bytes(socket.inet_aton(address), "big")
    mapped = struct.pack("!HHBBHI", 0x0020, 8, 0, 0x01, port ^ (COOKIE >> 16), number ^ COOKIE)
    return HEADER.pack(0x0101, len(mapped), COOKIE, transaction) + mapped


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=3478, help="0 picks a free one (default: %(default)s)")
    options = parser.parse_args()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit())
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as server:
        server.bind(("127.0.0.1", options.port))
        print(f"stun=127.0.0.1:{server.getsockname()[1]}", flush=True)
        while True:
            request, sender = server.recvfrom(2048)
            reply = answer(request, sender)
            if reply:
                server.sendto(reply, sender)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
