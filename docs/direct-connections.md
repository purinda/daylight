# Direct connections and account discovery

This branch adds opt-in account discovery to the Mac debug build. It also
implements a direct connection and video path tested between two endpoints on
one Apple silicon Mac. **Connect still starts the existing LAN session.**
Users of the release build keep their existing saved computers and pairing flow.
No account is created, no coordinator address is built in, and there is no
migration of saved devices or credentials.

## Find another Mac

The coordinator project lives alongside this checkout in
`../daylight-cordinator`. Its `docs/architecture.md` is the product-facing guide.
See its README for the local test credential file and
`docs/dashboard.md` for owner access. The coordinator is a separate service.
Daylight's embedded host still runs only while the app is open.

| Today on a local network | With an account directory configured |
| --- | --- |
| Start Hosting enables the selected local interface and optional Bonjour advertising. | After a successful start, Daylight also publishes this Mac’s name and host UUID to its account. This works independently of Bonjour. |
| Saved computers stay in the sidebar. Add Computer can discover local hosts. | The same list marks saved Macs **Online** by UUID and shows additional online Macs under **On your account**. A host’s name from the directory never replaces the saved name or address. |
| First pairing uses the existing PIN flow. | **Pair on Local Network…** opens Add Computer. Select the intended local Mac, add it and pair by PIN. An account listing grants no permissions. |
| Saved connections remain local. | A directory error clears online status and offers **Retry**. Adding, pairing and connecting over the LAN continue to work. |

Each device uses a different temporary token. The server resolves that
credential to an account. The device cannot choose an account by name.
Publishing runs about every ten seconds. Stop Hosting asks the directory to
remove the listing. A failed withdrawal, crash or abrupt quit leaves at most
a 30-second lease from the last update. Clients refresh while the picker is
visible, so an expired entry can remain on screen until their next refresh.

## Check the integration locally

From the root of this repository on an Apple silicon Mac with Xcode, Rust,
Cargo and the [native build prerequisites](../README.md#build-and-open), run

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./Scripts/test-direct.py
```

The runner builds the two projects, creates synthetic device credentials
in a temporary private directory and starts the coordinator on ephemeral
loopback ports with the dashboard disabled. It runs the optional Swift tests
and stops the service. Override `DAYLIGHT_COORDINATOR_DIR` if the sibling
project is elsewhere. The ordinary Swift test suite needs no coordinator.

To exercise the sidebar manually, start the sibling server with its
`--accounts` option and one test token per device. On another Mac, use a
verified SSH tunnel from local port 47992 to the directory’s loopback port
47992 on the server. Keep the dashboard on its separate, owner-only listener.
Run the following in Bash or Zsh on each Mac. Enter each device's own
temporary token at the hidden prompt. Never use the dashboard password.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./Scripts/build-app.sh debug --local
(
  printf 'Test device token '
  IFS= read -rs DAYLIGHT_DEVICE_TOKEN
  printf '\\n'
  export DAYLIGHT_DEVICE_TOKEN DAYLIGHT_DISCOVERY_URL=http://127.0.0.1:47992
  .build/daylight-host-app/debug/Daylight.app/Contents/MacOS/Daylight
)
```

Start Hosting on one Mac and check the other Mac’s sidebar. Stop Hosting and
check that the indicator disappears. Start without the two environment
variables to return to local-only mode. Production sign-in and secure token
provisioning are still needed. The debug app accepts HTTPS origins or HTTP
on an explicit unprivileged port at 127.0.0.1. It refuses redirects.

## Direct connection lifecycle

1. A paired client and active host each acquire a cancellable lease. The
   host checks its current pairing, connection permission and source
   restriction. The coordinator cannot enroll or approve a device.
2. The peers use the existing pairing certificates to derive a shared
   lookup identifier. They sign their observed IPv4 address and UDP port,
   timestamp, random attempt ID and fresh TLS certificate fingerprint.
   The host and client have different signature contexts.
3. The coordinator supplies address hints. Each peer checks the signature
   with the pinned key before probing the address. Both peers must exchange
   matching probes before the socket hands its local port to QUIC.
4. Network.framework checks both certificate fingerprints on one TLS 1.3
   connection. Reliable control and up to 1,152 bytes per media datagram
   share the path. The coordinator sees timing, addresses and a stable pair
   identifier. It does not handle any of the encrypted session payloads.
5. Stopping the host, changing the peer’s permissions or forgetting it
   revokes the lease and tears down the connection. The direct link by itself
   cannot launch capture, accept input or open sharing.

The video test uses VideoToolbox, the existing Rust GameStream packetizer
and the existing nanors recovery format. The receiver bounds reordering to
three frames, validates the reconstructed Annex B prefix for the chosen codec
and waits for a keyframe after an unrecoverable gap. The integrated test
compares each HEVC access unit byte for byte and checks the decoded size.
It uses generated frames. No user display is captured.

## Remaining work

- [ ] Provision and revoke per-device credentials through sign-in. Use a
  protected directory service for deployment. No public deployment exists.
- [ ] Coordinate connection requests for a specific paired host and client,
  and route Connect through normal host admission and per-device access checks.
  Keep the existing LAN and Sunshine paths working.
- [ ] Wire continuous display capture, keyframe requests, audio, input and
  sharing to the direct connection. Exercise loss, sleep and reconnect.
- [ ] Test separate Macs and routers, blocked UDP, port-dependent NATs and
  the oldest supported macOS. The current IPv4 path has no relay fallback.
- [ ] Measure sustained frame rate, latency and loss at 1440p and 4K. The
  current automatic bitrate chooses a starting rate and learns for the next
  connection. Live adjustment needs receiver feedback and an encoder update.
