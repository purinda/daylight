# Host engineering notes

[Architecture](host-architecture.md) · [Tasks](host-milestones.md)

## Overnight assumptions, 19–20 December 2026, Sydney

- Aim for a working in-process client and host on this Mac first. Use the
  production Swift client and Moonlight library from integration tests.
  Keep the installed app and its settings intact. Defer the hosting UI,
  actual local PIN entry, real pasteboard access and external publication.
- Limit network exercises to IPv4 loopback and ephemeral ports. Keep the
  shipping app dormant. Use generated identities and an isolated client
  trust store. Require fresh approval across test host lifetimes until the
  separate host Keychain store is ready.
- Use Apple Network.framework and Security for the Mac transport and
  credential operations. Rust remains the session authority and owns
  protocol responses, negotiated stream parameters and sharing state.
  Use synthetic frames and test data before requesting capture or input
  permissions. Keep real desktop data out of these checks.
- Review progress every 30 minutes through 08:00 Sydney time. Record
  milestones and blockers here so a later session can resume from the
  existing checkout. Keep all commits local.

## Verified before network integration

The library starts stopped, is linked statically in the arm64 app and
stops on quit, sleep or user switch. The Rust and Swift suites use shared
metadata fixtures. The sharing tests exercise in-memory peers. Debug and
release each passed 22 Rust and 256 Swift tests. All 18 Linux helper tests
passed. The application does not yet expose a host control.

## Reproduction

Use Xcode and run the [project checks](../README.md#tests). During development,
run `Scripts/prepare-host.sh` after Rust edits and
`swift test --scratch-path .build/daylight-host-swift --filter DaylightHostingTests`
for the Mac host checks. The default client test target also exercises quit.

## 23:31 AEDT · Loopback control

Daylight’s production lookup, pairing and session clients reached the
embedded Rust host via a Mac Network.framework adapter. The test supplied
the PIN to a one-time local approval callback. Both peers checked actual
certificates over TLS. Wrong PIN rejection, retry, launch, resume with fresh
keys, cancel and live revocation passed. The handoff used a reserved test
port. No RTSP stream was claimed or sent. Launch without an endpoint
returned an error and left the host available. There were 61 focused Swift
passes and 27 Rust passes in each Rust build mode. Host keys and trusted
peers are in memory for these tests.

## 23:40 AEDT · Encrypted synthetic desktop

The Daylight client completed PIN pairing and encrypted RTSP, then opened
ENet control and received encrypted H.264 through Moonlight. The client’s
real VideoToolbox decoder produced at least ten frames at each of 1280×720,
2560×1440 and 3840×2160. The same host accepted a new connection after
each disconnect. All 35 focused Swift tests and 34 Rust tests passed in
debug and release. The codec tests also checked picture orientation,
keyframes, backpressure and encrypted stereo Opus packet decoding.

The test source is a generated pattern with silent audio. These short
loopback checks establish interoperability, without qualifying sustained
frame rate, display capture, keyboard or mouse control, network loss,
LAN access or an independent Moonlight build. No user screen was captured.
