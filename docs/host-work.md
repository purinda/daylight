# Host engineering notes

[Architecture](host-architecture.md) · [Tasks](host-milestones.md)

## Native hosting controls · 20 December 2026

The approved [hosting walkthrough](mockups/README.md#hosting-walkthrough)
is implemented in the local Apple silicon build. Follow the
[two-Mac test](../README.md#test-from-another-mac). The host starts off
and discovery stays off unless selected. The first test should use the
host’s numeric Wi-Fi or Ethernet address and view-only access. Use the same
local build on both Macs to match the client and host tested together.

The signed app detected the local displays and network, rejected this
Mac’s own address and accepted an example peer on the same subnet. That
check stopped before requesting permissions or opening listeners. Native
tests exercised navigation, real PIN exchange, streaming and negotiated
transfer controls with generated media, isolated Keychain substitutes,
private pasteboards and temporary files on loopback. To render the SwiftUI
views in light and dark mode, set `DAYLIGHT_HOST_RENDERS` to an absolute
output directory and run the hosting tests.

Verify Keychain access across launches, screen exclusions, input, audio,
Bonjour and stock Moonlight using actual devices. The client-side
consent and transfer controls still need design and implementation. Today
the [session tests](../Tests/DaylightHostingTests/ApplicationSessionTests.swift)
perform that opt-in explicitly. The native host keeps those actions off
until a client joins the sharing channel. See the [open items](host-milestones.md).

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

For a short end-to-end check on Apple silicon, run the
[Mac app session tests](../README.md#embedded-mac-host). These pair the
actual client and embedded host on loopback without opening an app window.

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

## 23:53 AEDT · Sharing during live video

The actual Daylight client obtained a ticket through its pinned control
connection and established a separate mutually authenticated TLS 1.3
channel. Both endpoints exchanged Unicode through isolated pasteboards and
concurrently transferred 2,097,199 and 1,048,577 bytes. The client decoded
more frames during the exchange. The tests rejected a second paired device,
ticket reuse, premature access, overwrites and sensitive pasteboard types.
They exercised decline, cancellation and teardown on simulated sleep.

Two Rust regression tests reproduced a race where a valid chunk or response
arriving after cancellation could end all sharing. The channel now drains
valid in-flight messages within bounded state and rejects invalid ones.
The live test reuses each endpoint’s original pasteboard so its change
count remains monotonic. Clipboard exchange continued after cancellation.

One earlier release run hit a transient failure in the existing client
transport timeout test. It returned a network error on a 200 ms fixture.
Ten isolated release reruns passed. No timeout or assertion was relaxed.

The full debug and release suites each passed 304 Swift and 46 Rust tests.
All 18 Linux helper tests passed.

## 23:55 AEDT · First 30-minute review

Reviewed the control, stream and sharing commits and checked the 30-minute
schedule. The client now sends a key pair, an absolute position, mouse
press and release, and horizontal and vertical scrolling over encrypted
ENet during the live test. Rust decoded each event into a recording device.
Simulating sleep caused one release. No real events were posted. Next
are native input mapping, selected-display capture and system audio.
Remote input and system audio each require an independent local grant.
Host display selection must never fall back to another screen.

## 00:00 AEDT · Fresh consent

A review before enabling capture found that the early synthetic host
kept sharing directions and the test input device for the entire run.
Each launch and resume now consumes one local decision for a specific
paired certificate. Tried a different trusted peer, reusing a decision,
a revoked peer, an expired decision and an expired sharing ticket. All
were denied. Injected monotonic time avoids sleeping through the deadlines.
Pre-start control messages cannot keep the media handshake open indefinitely.
The focused run included the live stream tests and both native adapter
test suites using synthetic data. No user-facing prompts were added.

## 00:03 AEDT · Mac capture, audio and input adapters

Selected-display capture, independent system audio and input are now
connected to the stream lifetime. The actual client decoded frames through
the display adapter using an injected sample producer. Injecting a blank
status returned the host to available and released the capture and input
device once. The adapter never queried real displays. The Mac input tests
used a private event source and recorded events without posting them.

The low-delay stereo Opus encoder passed generated tone and silence checks
through the existing client decoder. An initial test signal had a DC offset
on one channel. Centering both channels retained the original silence
threshold. The pinned client audio queue uses millisecond timestamp
increments. The host now follows that clock. Debug and release each passed
79 focused tests including the in-memory identity store checks. Clang
syntax checks also passed with warnings treated as errors.

Still unverified are the actual Mac permission prompts, desktop pixels,
audio output, event delivery, device changes and target-specific keyboard
shortcuts. Input follows system focus and audio is system-wide. Sharing
one display does not create an isolated workspace.

## 00:06 AEDT · Remembering paired clients

A second runtime reopened a generated host identity on new ports. The
original Daylight client authenticated without another PIN. An unused
desktop grant from the first run did not transfer. A third run refused the
revoked certificate. Locked, corrupt and unwritable stores failed closed.
A failed revocation stopped hosting and prevented a new listener until
the same runtime could retry it. Pending retries do not survive quitting,
so a failed save must be reported to the operator.

All 15 focused pairing and persistence tests passed in debug and release.
Tests used a generated memory store. The Keychain adapter stays opt-in and
has not accessed this Mac’s Keychain. Verify a signed build and signing
entitlements before product activation.

## 00:06 AEDT · Simultaneous file transfer and input

Run the developer-only load check with
`DAYLIGHT_HOST_LOAD_TEST=1 swift test -c release --scratch-path .build/daylight-host-swift --filter LiveSharingTests`.
It measures client input enqueue to host recording and clipboard send
through the receiving pasteboard write. It counts samples only while both
destinations are partially written. All data is synthetic. No measurements
are exposed in the app.

Three release runs transferred 64 MiB each way concurrently in 353–358 ms.
Each pair of received files matched the originals. Video advanced 16–21
frames during sampling. The six or seven samples per run are a small
loopback baseline, not a LAN latency guarantee. The per-run median input
time ranged from 2.2 to 3.7 ms. Clipboard medians ranged from 12 to 19 ms,
with the slowest samples reaching 42–52 ms. Investigate how much bulk data
is queued ahead of clipboard frames before setting a performance target.

## 00:09 AEDT · Storage limits

All 11 native file tests passed. The new preallocation checks inject a
full-disk error and a short reservation. Both paths deny the transfer and
remove only their own incomplete file. No disk was filled for testing.

## 00:11 AEDT · Bounded file traffic

Local network send completion was allowing a file to queue ahead of
clipboard data. Enabling TCP_NODELAY alone still produced 44–49 ms
clipboard outliers, so that experiment was removed. A receiver now reports
progress every 256 KiB. Rust limits unacknowledged data to 512 KiB per
direction, and Swift waits for local completion and peer capacity before
reading more. Clipboard traffic can continue while a sender waits.

Three more 64 MiB duplex release runs took 376–391 ms, up from 353–358 ms.
The client advanced 22–23 frames during sampling. Each run recorded 38–40
samples per direction. Clipboard medians were 1.35–1.89 ms and p95 values
were 1.91–2.57 ms. Median input was 3.56–4.23 ms. Keep this trade-off for
the local prototype and reassess throughput and delay on the LAN. All
six received files matched their synthetic sources.

## 00:12 AEDT · Local Mac build

`./Scripts/build-app.sh release --local` produced an arm64 Daylight.app
under `.build/daylight-host-app/release`. Its local signature and property
list passed verification. The only executable is Daylight and all dynamic
libraries resolve to system paths. The bundle contains dependency notices.
It was not opened or installed. It shares the installed app’s identity,
so running it would also use the existing client settings. The local
bundle retains the repository version and the host remains dormant.

## 00:18 AEDT · Video recovery under controlled loss

The host now uses the pinned nanors library already linked into Daylight.
A test transport discarded the first encrypted datagram of every 720p
picture after encoding. The real Moonlight client in Daylight reconstructed
video and the hardware decoder reached ten pictures. The client counted
parity with zero invalid parity packets. The standard 720p, 1440p and 4K
tests and the blanked-display teardown test still passed. Oversized frames
above 848 data packets use the original data-only format.

The full Swift suites each passed 337 tests. Both Rust modes passed 63
tests. All 18 Linux tests passed. The C sources passed strict syntax checks.
The local arm64 bundle was rebuilt and verified. No independent Moonlight
installation, real screen, real event target or physical LAN was used.

## 00:24 AEDT · Approval after the request arrives

The client used to pre-supply the PIN to a test callback. The host can
now wait for the local operator after a complete initial pairing request
arrives. A real client waited more than five seconds while another client
queried server status and a competing pairing was refused. The first
client then paired and launched using the certificate listed by the host.
The pairing tests also exercised malformed requests, wrong and stale
decisions, operator rejection, 90-second expiry, disconnect, late replies,
stop and restart. No approval screen was added.

## 00:25 AEDT · Second 30-minute review

The full run passed 345 Swift tests and 63 Rust tests in each of debug
and release, plus 18 Linux helper tests. Rust formatting, Clippy, strict C
syntax checks, the repository diff check and local arm64 bundle verification
passed. The earlier transient client timeout did not recur. Hosting is
working in the same-Mac test setup. The installed app was left unchanged.
The largest remaining delivery gap is off-device connectivity.

## Next network work

Keep the default app dormant. Introduce a selected local IPv4 address
and a permitted peer as explicit inputs to the transport. Exercise the
plumbing on loopback before any physical network trial. Keep server
metadata, RTSP URL, SDP, the control connections, all UDP sockets and the
sharing endpoint consistent. Derive the sharing address from the verified
control connection. Require the selected peer and launch credentials on
the media channels. Propagate listener failure to the entire host. No
wildcard binds or public discovery during unattended checks.

A later operator test should cover LAN discovery on the chosen interface,
a separate Moonlight client, real permissions, persistent Keychain access,
physical display capture, audio and actual event posting. User-facing
controls and approval still require the agreed design walkthrough.

## 00:30 AEDT · Listener failure

Previously, losing one listener could leave Rust reporting an available
or busy host with only some ports working. The control queue now ends
the entire run on listener failure, waiting or unexpected cancellation.
It ignores late callbacks after restart. A new loopback test launches
through the real paired Daylight client, cancels each of the four
listeners in turn and checks that the old authorization is unusable.
Each restart uses the same isolated memory store. The focused release
run passed all 25 tests, including actual encrypted video playback and
two-way sharing. No system network settings changed.

## 00:33 AEDT · Bound addresses in GameStream

Rust now records the host address, HTTPS port and optional RTSP port once
per start. Discovery, launch, resume, encrypted RTSP target checks and
the SDP origin use that address. An incoming Host header cannot select
a destination. The first address policy accepts canonical private IPv4
literals and 127.0.0.1. Existing outbound Sunshine connections are unchanged.
Private addresses in these tests are data only. All listeners still bind
to loopback. The checks covered the numeric byte order from Swift through
C to Rust, disabled RTSP and the client's encrypted placeholder target.
Both builds passed 64 Rust and 21 focused Swift tests each. Formatting,
Clippy and strict C checks passed.

## 00:35 AEDT · Sharing destination

The client now reuses the selected numeric address after matching it
against pinned HTTPS metadata. The ticket cannot name another destination.
Names and public addresses are still unavailable for this extension. The
private address and redirect tests used scripted in-memory HTTP replies.
Both builds passed 24 focused client and sharing tests, including two-way
clipboard and files during actual loopback video playback.

## 00:38 AEDT · Media interface and source restrictions

Audio, video and ENet now require the selected local address and interface
index. ENet filters source addresses before processing datagrams and
pins the source port on a successful connection. Audio and video still
require independent launch probes from the configured peer. The adapter
rejects missing interfaces, invalid subnet masks and non-unicast peers.
All active sockets in these checks used lo0. The missing-interface test
used an invalid index with a loopback address. Nine focused debug and ten
focused release tests passed, including 4K, deliberate packet loss and
two-way sharing. The C adapter passed strict compilation checks.

## 00:45 AEDT · Select one network for the entire host

The internal start path accepts one explicitly selected Ethernet or Wi-Fi
interface and one controller on its private IPv4 subnet. It requires a
configured identity store. Only a future operator action may select this
path. Every automated network test used 127.0.0.1 and ephemeral ports.
The subnet checks used fabricated interface records, including a compact
mask. A missing interface prevented startup. Simulated removal during
an authenticated video stream revoked sharing on both sides and released
held input, after real two-way text and file exchange with isolated data.

The complete run passed 358 Swift and 64 Rust tests in each configuration,
plus 18 Linux helper tests. Formatting, Clippy, strict C and arm64 bundle
checks passed. No host UI, public listener, discovery announcement or
installed app changes. Still pending are physical LAN tests, real Mac
permissions, a signed identity store trial and stock Moonlight. Next
local tasks are audio loss recovery and discovery with isolated fixtures.

## 00:51 AEDT · Recover encrypted audio after packet loss

Before the change, deliberately removing both middle audio packets from
every four-packet block produced 145 failed recoveries and zero recovered
packets in the production Moonlight queue. Rust now builds two repair
datagrams from each block of four encrypted Opus payloads. The existing
nanors adapter uses the audio coefficients expected by the pinned client.
There is no additional dependency. The real client reported at least
eight recovered packets with zero invalid or unrecoverable blocks in
each test. Six additional release repetitions passed. Tests also covered
5 and 10 ms framing, exact parity contents and sequence and clock wrap.

Both configurations passed all 361 Swift and 66 Rust tests. All 18 Linux
helper tests, formatting, Clippy, strict C checks and the isolated arm64
app verification passed. Three release load runs each moved 64 MiB in
each direction concurrently during video and audio. Each pair finished
in 374–384 ms with 21–22 additional decoded pictures. Per-run median
clipboard time ranged from 1.43 to 1.77 ms across the two directions
and median input time from 3.08 to 3.99 ms. These are synthetic loopback
measurements with 38–41 samples per run. Actual audio quality and physical
network performance have yet to be tested.

For the next check, work on selected-interface discovery. Keep registration
off by default. Exercise its lifetime and failure handling with an injected
registrar and synthetic interface records only. Never advertise a service
on this Mac during the unattended tests. Keep actual LAN, Keychain,
display and input permission checks for a separate operator session.

## 01:00 AEDT · Selected-interface discovery

Added optional Bonjour registration for the embedded host. The default
remains off. The system registrar refuses loopback, and no service was
advertised. The tests supplied an in-memory registrar that saw the actual
ephemeral HTTP port, then used Daylight’s production client to check
the host, pair and launch on that port. Registration failure, conflict,
timeout, cancellation and withdrawal after launch all stopped hosting.
Releasing the runtime withdrew the registration on the control queue.
Late notifications did not stop a subsequent run.

All 15 focused debug and 24 focused release tests passed. The release
selection included a live encrypted desktop, both clipboard directions
and both file directions. The next gap is that Bonjour returns a local
hostname while the sharing channel deliberately requires a verified
numeric address. Derive that address from the authenticated control
connection before enabling sharing for discovered computers. Keep the
existing outbound Sunshine workflow and the permission dialog unchanged.

## 01:10 AEDT · Keep discovered streams and sharing on the paired address

A paired Daylight server now identifies the extension after mutual TLS.
The client takes its numeric address from the verified connection and
checks the host metadata before using it for launch, resume, encrypted
RTSP and sharing. The name is never resolved again during that launch.
The existing Sunshine path keeps its hostname. Simulated DNS results
covered address mismatches, redirects, downgrade, another ticket peer
and an anonymous claim of Daylight support. Live loopback tests exercised
the actual Network.framework peer address with both clipboard and file
directions. Real Bonjour and multiple network interfaces still need a
physical-device test.

During development a release build sent a resume request for an idle
host. The existing startup test reproduced it three times while debug
passed. The client now selects one action from the latest authenticated
status and uses it for both the request and reply parser. All 22 release
startup tests passed on five consecutive runs. The complete debug and
release builds each passed 371 Swift and 66 Rust tests. Clippy, formatting,
strict C checks and 18 Linux tests passed. The isolated arm64 bundle passed
signature, property list, licence and linked-library checks. No app was
installed or opened. Next measure sustained moving pictures on loopback.

## 01:16 AEDT · Motion through the embedded host and client

Added a developer-only moving surface fixture with a per-picture counter.
An initial attempt to read decoded luma as planar bytes failed because
VideoToolbox returns a compressed IOSurface on this Mac. The test now
reads the small marker through Core Image and checks both complementary
rows. Counters track missing pictures before decoder submission separately
from submissions missed by the polling loop.

Five focused debug tests and seven release tests passed. Two extended
release runs each requested 60 FPS and spent 30 seconds per resolution
on an authenticated loopback connection. The final run calculated FPS
over the interval between the first and last observed pictures.

| H.264 | Requested budget | Measured FPS | Median | p95 | Observations |
| --- | --- | --- | --- | --- | --- |
| 2560 × 1440 | 35 Mbps | 60.00 | 11.94 ms | 13.24 ms | 1,800 |
| 3840 × 2160 | 60 Mbps | 53.83 | 21.17 ms | 22.32 ms | 1,613 |

Both runs stayed at nominal thermal state. There were no measured gaps
before decoder submission. At 4K one submission per run went unobserved.
The first run measured 56.63 FPS at 4K. Neither reached 60 consistently at
4K. Times include the observation delay and exclude screen capture and
presentation. The two endpoints share one Mac and the synthetic source
also runs on the host media queue. These numbers cannot isolate the
bottleneck or predict two-device performance. Keep 4K qualification open.
Next exercise hardware HEVC against the production decoder before adding
it to the negotiated stream formats.

## 01:19 AEDT · Hardware HEVC encoding

The Mac encoder produced HEVC Main at 1440p and 4K. Daylight’s actual
decoder showed the expected image orientation and size for an initial
IDR, a dependent picture and another forced IDR. The parameter sets and
slice headers fit inside the smallest permitted packet. Malformed and
multilayer HEVC headers were rejected. All 17 focused debug and 19
focused release tests passed, including existing H.264 streaming, video
and audio loss, and the release sharing checks. The host still advertises
H.264 only. Next pin the packetiser to the negotiated codec, validate the
HEVC prefix and exercise the actual hardware bytes through the Rust ABI.

## 01:23 AEDT · Codec-specific packetisation and review

Rust now keeps one format per video packetiser. The existing constructors
retain their H.264 contract. The new constructor accepts the two supported
ANNOUNCE format numbers. Tests rejected unknown formats, truncated HEVC
headers, mixed codecs, invalid layers and incorrect parameter ordering.
The Swift tests passed real H.264 and HEVC hardware output through Rust
at 512 bytes per packet with the production parity callback. The HEVC
decoder and packetisation checks use the same encoded bytes independently.
An HEVC session over RTSP remains the next milestone.

The complete debug and release suites each passed 67 Rust and 374 Swift
tests. Both included the existing encrypted H.264 client and host, both
clipboard and file directions, and teardown on simulated interface loss.
All 18 Linux tests, Rust formatting, Clippy, strict C checks, diff checks
and local arm64 bundle verification passed. No host was published. No UI
or installed copy changed.

For the next review, trace the pinned client’s VideoFormats.c and
SdpGenerator.c. It checks a VPS prefix in the authenticated SDP response
and the HEVC capability bit. Use a hardware capability check before
offering HEVC, preserve H.264 fallback and reject any codec absent from the
offer. Pass the chosen format through RTSP to both the encoder and Rust
packetiser. Verify the actual received codec, recovery and motion at both
resolutions with the Daylight client on loopback. Physical LAN discovery,
real capture, input and Keychain permissions remain deferred.

## 01:28 AEDT · HEVC capability check

The pinned client selects HEVC when the paired capability mask includes
bit 8 and the encrypted session description carries a VPS prefix. Added
an optional host probe that encodes a generated 4K surface and extracts
the actual VPS. A failed probe leaves H.264 available. This checks basic
hardware output without qualifying sustained performance. Rust now accepts
the additional capability only when an RTSP endpoint exists, keeps it
fixed for that run and clears it on stop. The original C entry point
retains H.264. The initial Swift check exposed a missing test import,
which was corrected. All 68 Rust tests and 14 focused Swift tests passed
in both build modes. Next wire the probe into explicit startup and verify
the selected format through the whole encrypted stream.

## 01:34 AEDT · Encrypted HEVC sessions

Daylight’s client negotiated HEVC Main through the real Moonlight core,
received video from the Rust packetiser and decoded moving pictures at
1440p and 4K. The test checks the codec delivered to the decoder. H.264
remained available when either peer declined HEVC or hardware probing
failed. Stopping during a delayed probe and restarting could not revive
the previous run. Conflicting announcements and unsupported video modes
were rejected. Both codecs recovered after the first encrypted datagram
of every picture was deliberately dropped in separate 720p tests.
All 32 focused tests passed in each build mode.

These sequential release runs used the same synthetic motion fixture for
30 seconds per mode, requesting 60 FPS at 35 Mbps and 60 Mbps respectively.

| Codec | Size | Measured FPS | Median | p95 | Observations |
| --- | --- | --- | --- | --- | --- |
| HEVC | 2560 × 1440 | 60.00 | 23.15 ms | 25.91 ms | 1,799 |
| HEVC | 3840 × 2160 | 59.99 | 24.33 ms | 26.10 ms | 1,799 |
| H.264 | 2560 × 1440 | 59.99 | 11.35 ms | 12.99 ms | 1,799 |
| H.264 | 3840 × 2160 | 55.21 | 20.85 ms | 22.10 ms | 1,654 |

No gaps were detected before decoder submission. One H.264 4K submission
went unobserved. Peak thermal state was nominal. HEVC sustained 60 FPS
at 4K in this run with higher surface-to-decoder delay. The internal host
request for HEVC remains opt-in. This is insufficient evidence to change
product defaults. Next check simultaneous HEVC motion, input, clipboard
and file transfers, then verify replacement identities and an occupied
host with an actual paired controller on loopback.

## 01:36 AEDT · Sharing under 4K HEVC load

The 4K test uses generated motion and rejects any codec other than HEVC
before decoding. It exercises recorded input, clipboard echo suppression,
Unicode text on two isolated pasteboards, two simultaneous file offers,
decline, cancellation and sleep. All three live sharing tests passed in
debug and release.

With `DAYLIGHT_HOST_LOAD_TEST=1`, three additional release runs each
transferred 64 MiB in both directions while HEVC continued decoding.
Every received file matched its source. Both transfers finished in
369–379 ms per run. Each run captured 36–39 input and clipboard samples
during the interval when both destinations were still being written.
The p95 delay to the recording input device was 5.64–6.14 ms. Clipboard
p95 including applying to the other pasteboard was 1.81–2.14 ms toward
the client and 1.89–2.00 ms toward the host. These figures cover same-Mac
loopback only. The installed app and system pasteboard were untouched.

## 01:39 AEDT · Occupied desktops and changed certificates

A second paired controller with a fresh local grant could neither resume
nor cancel another controller’s active desktop. Revoking the second
controller preserved the first controller’s input, clipboard and file
session. A new synthetic host with the same UUID, same name and new
certificate failed the client’s checks for both desktop and sharing.
Explicit pairing updated the pin and required fresh authorization.

One combined debug run reported network errors after about five seconds
in a lookup and a separate pairing exchange. The underlying POSIX code
was absent from the XCTest description. All five isolated repetitions
of each affected test and the changed-certificate test passed. Repeating
the complete selection passed all 16 tests in debug and release. There
is no confirmed cause for the transient connection failures. No timeouts,
retry rules or assertions were relaxed. Next revoke the active controller
mid-transfer and verify staging cleanup and clipboard denial at both ends.

## 01:43 AEDT · Revoke during simultaneous writes

The integration test now observes nonzero partial files on both sides
of a live 16 MiB exchange before revoking the active paired controller.
Both staging entries disappeared, neither target was published and both
sources remained byte-for-byte intact. The input sink released once,
neither end could send or apply clipboard text, the controller was
forgotten and the host returned to available. The same clipboard denial
checks passed after simulated sleep and link loss. All 15 focused tests
passed in both modes plus four more release revocation runs. Next check
a live resume with narrower grants and a fresh authenticated channel.

## 01:47 AEDT · Live resume and one-way consent

Resumed a live 1440p HEVC stream as a 720p H.264 stream using the
production client, fresh credentials and a narrower local decision.
The old input device released once. Both sides lost their original
sharing grants and the client could obtain no sharing ticket before
the replacement stream delivered a picture. Only host-to-client text
had matching grants. That direction succeeded on isolated pasteboards.
The reverse direction failed for new local content and neither side
received file permission. Disconnect returned the host to available.

Both complete suites passed 386 Swift and 68 Rust tests per mode, plus
18 Linux tests. Clippy, formatting, strict C checks, diff checks and
local arm64 bundle verification passed. The earlier network failures did
not recur in the full run. Next test a complete picture loss where
parity cannot repair the stream.

## 01:51 AEDT · Loss beyond parity recovery

After ten decoded moving pictures the loopback test now drops an entire
encrypted picture including its parity, while reporting success to the
local sender. For both H.264 and HEVC the client received a new keyframe
with parameter sets and decoded ten more pictures within three seconds
on the same connection. The 17 focused tests passed in debug and release.
Four more release repetitions passed. This verifies recovery at the
decoder, without attributing the keyframe to a particular control packet.

Next check sustained local video send failure. The current lifetime
deadline after the initial picture is renewed by control traffic alone.

## 01:54 AEDT · Stop a session when local video output stalls

Reproduced a live control session keeping input and both sharing
directions active after twelve seconds of failed video sends. The client
kept its audio and authenticated control channels open throughout.
The host previously used one deadline, renewed by control traffic.

I assumed the existing ten-second startup allowance should also apply
to sustained loss of local video output, independently of control.
Only a complete picture accepted by the local sender renews it. With
that change the same test released input once, closed both ends of
sharing and returned the host to available with pairing intact. A static
desktop still supplies frames. Delivery beyond the UDP sender is unknown.

All 18 focused tests passed in both build modes without warnings.
The isolated arm64 app rebuilt and passed signature, plist, notice,
executable and dependency checks. The installed app remains unchanged.
Next exercise temporary send interruptions across more than ten seconds
of healthy media, confirm keyframe recovery and repeat the full suites.

## 02:02 AEDT · Repeated video interruptions

The client recovered from a partial picture followed by two local send
errors, on both H.264 and HEVC. In the extended release runs each
connection stayed open through eleven seconds of good media and recovered
a second time. Whole-picture loss also passed both rounds. Each recovery
included a fresh random-access picture with parameter sets followed by
ten decoded pictures within three seconds.

Both debug and release passed 389 Swift and 68 Rust tests each. All 18
Linux tests, Rust formatting and Clippy, strict C checks and isolated arm64
bundle checks passed. The shell initially treated an empty warning search
after debug as failure. Release and packaging ran separately with the
warning scan corrected. No build or test assertion changed for that.

Next check clipboard actions delayed across a newer delivery, a completed
write or a change of session. The current adapter takes any string while
the receive permission is active.

## 02:05 AEDT · Clipboard approval belongs to one delivery

Reproduced two unwanted writes on isolated pasteboards with the live
client. Reapplying an already consumed message succeeded and approving
an earlier message after its replacement also changed the board.
Rust already rejected wire replay. The Mac adapter had discarded message
identity and accepted arbitrary text from its caller.

I assumed delayed approval should apply only to the newest pending
delivery. The receive API now requires that exact object and a current
pasteboard count. Local changes can be reviewed and retried. A second
intentional copy of identical text gets its own approval. Tests cover
the two regressions, opposite directions, identical content on resume,
revocation, sleep and link loss. Linux clipboard behaviour is unchanged.

All 13 focused tests passed in both modes. Three release runs transferred
64 MiB each way during 4K HEVC motion in 365–381 ms. Each run collected
36–37 complete samples. Clipboard p95 was 1.81–2.21 ms and recorded input
p95 was 5.86–5.97 ms. Next check whether a delayed file decision can be
applied to a transfer with the same number in another session.

## 02:08 AEDT · File approval follows the exact offer

Reproduced an old file number authorizing a new transfer. The test used
two successive streams with the same paired certificate, first sequence,
name and size but different synthetic contents. The receiver accepted
the old decision and published the new bytes before the fix.

Each local transfer now carries session and direction alongside the wire
sequence. Accept, decline and cancel reject stale decisions before file
I/O. Cancellation uses the direction already on the ID. A fresh decision
still publishes the verified file and confirms receipt. No wire change.
This assumes every new stream requires distinct file decisions.

Both modes passed 25 focused tests. Three 4K HEVC runs transferred 64 MiB
in each direction in 365–368 ms, with 36–37 input and clipboard samples
per run. Next close the gap between the documented sharing lifetime and
the actual listener. Enabling sharing currently opens its TLS port at host
startup, even before there are grants. The gate already denies tickets
until the approved desktop is sending pictures.

## 02:15 AEDT · Sharing ports exist only for outstanding tickets

Reproduced the sharing port opening at host startup and remaining open
with no local grants and after a successful binding. Ticket denial already
worked. I assumed an idle host and a streaming-only client should expose
no sharing port, and each ticket should expire ten seconds after its
port becomes ready. The verified HTTPS request now waits for its own
listener without blocking other control traffic. A replacement retires
the old ticket. Successful negotiation keeps just the authenticated pipe.

All 30 focused tests passed in debug and release without warnings. They
observed the real listener states on loopback, including expiry without a
connection, replacement and a bound session that kept its grants after
the port closed. Simulated creation failure allowed another request.
Unexpected loss of a required listener still stopped the host. The new
tests use the same controller startup as video and live sharing tests.

Next isolate an unanswered file offer. The existing timeout closes the
whole sharing channel and can interrupt clipboard and the opposite file.

## 02:23 AEDT · File timeouts preserve the rest of the session

Reproduced an unanswered offer clearing all four permissions at both
ends. With the production watchdog running, advancing the injected host
clock by 61 seconds left neither peer able to share, and no cancellation
event arrived. I assumed an idle transfer should expire independently
while the shared TLS channel can still deliver control frames.

The host and client now cancel only the stalled transfer and refresh the
send deadline when an offer is accepted. A blocked TLS write or failure
to queue cancellation still closes sharing. In both directions, the newer
opposite offer survived, clipboard worked both ways, the file arrived
intact, recorded input still worked and video continued.

Debug and release each passed 393 Swift and 68 Rust tests. The 18 Linux
tests, formatting, Clippy, strict C checks, diff checks and isolated arm64
bundle checks passed. Two more release timeout runs passed. Three 4K HEVC
runs transferred 64 MiB in each direction in 367–368 ms and measured
36–38 complete samples apiece. Clipboard p95 was 1.78–2.29 ms and recorded
input p95 was 5.67–5.88 ms. This was private loopback with synthetic media
and isolated pasteboards and files. No installation or publication.

A further 30 seconds at each HEVC resolution measured 60.00 fps with
no missing pictures before the decoder and no missed submissions.
Source-ready to observed decoded frame p50/p95 was 24.21/26.28 ms at
1440p and 24.20/26.30 ms at 4K. Thermal state remained nominal.

Next exercise source changes between offer and acceptance and a late
destination collision in the live file exchange. The file adapter tests
cover these failures individually. Confirm the other direction, clipboard
and streaming survive and a new offer can complete on the same channel.

## 02:29 AEDT · Live file conflicts

The live test changes an offered host file before the client accepts
it. In the opposite direction the test creates a competing local entry
after observing a nonempty staging file during a 16 MiB transfer. Each
side received cancellation. Local edits survived, the staging file was
removed, clipboard worked both ways and the opposite offer completed.
A new offer then published the correct bytes on the same connection.
Video and recorded input continued. These tests use private fixtures.

The existing implementation handled both cases. All 18 focused tests
passed in debug and release with four additional release repetitions.
Next exercise clipboard delivery during a deliberately delayed disk
write. The current receiver stops reading every frame on its TLS channel
until each file write completes.

## 02:35 AEDT · Keep sharing responsive during storage delays

Holding the first 64 KiB staging write on a paired stream reproduced a
five-second clipboard timeout. The client waited on disk before reading
the next TLS frame and both file directions used the same worker. Reads
and writes now run independently. The receiver keeps processing messages
while a bounded batch drains and only returns credit for staged bytes.

With the first client write or final host flush held, clipboard completed
both ways, a whole file returned the other way, video advanced and recorded
input arrived. No file was published early. The 28 focused tests passed
in both configurations plus three more release runs of the stalled
storage case. Three 4K HEVC release runs moved 64 MiB each way in
351–365 ms on loopback. Clipboard p95 stayed at or below 2.2 ms and
recorded input p95 below 6 ms during those transfers. These are synthetic
local timings. Next check revocation while a file worker is blocked.

## 02:41 AEDT · Revocation while the filesystem is blocked

Before the change, holding either the host's reservation or its final
flush prevented revocation from returning. Recorded input was still held
after two seconds in both tests. The host control queue now invalidates
the offer and grants without synchronously joining the storage worker.
Only the in-flight filesystem operation can delay staging cleanup. The
worker checks cancellation between 64 KiB writes and a late callback
cannot publish. The final metadata and atomic publish still run together
with the grant check, so the tests do not bound a stalled rename.

An intermediate run caught a race between remote cancellation and
removal of a partial file. A receiver now signals local cancellation
only when its own cleanup has finished. The test checks the destination
immediately, waits for both endpoints and verifies the entire directory.
A separate debug run saw one connection failure at sharing startup and
two subsequent lookup failures before any delayed storage operation.
The next run did not reproduce those connection failures. The same
symptoms occurred at 01:39. Keep the existing deadlines, authentication
and assertions and collect better failure details on repeated starts.

After the cleanup fix, all 31 focused tests passed in both configurations
with no warnings. Six additional release runs passed across both held
operations. Revocation and input release finished before storage resumed,
the unfinished file disappeared and the selected source was unchanged.

## 02:45 AEDT · Repeated reconnects with the real controller

The new loopback test keeps one pairing and host run. Every cycle first
attempts to launch without approval, expects a rejection, obtains a new
local grant and decodes at least ten pictures through the real client.
It exercises recorded input, two clipboard writes and a file transfer
before stopping only media. Both sharing endpoints must lose access and
held input must be released once. The four ordinary cycles alternate
H.264 and HEVC and transfer 0, 1, 524288 and 524289 bytes. The longer
mode repeats that sequence eight times. Test diagnostics now preserve
the numeric reason for a lookup or pairing network failure without
printing addresses, credentials or content.

All ten focused tests passed in debug and release, including 32 cycles
in each configuration (22.37 and 22.42 seconds). The earlier transient
connection failure did not recur. These tests cannot establish its
cause. Next cancel and replace an incoming offer on a live channel
while the old storage operation is still suspended.

## 02:48 AEDT · Replace a cancelled file on the same live channel

The receiving peer cancelled at reservation and during the first write.
The sending peer cancelled during the final flush. Each time a distinct
offer of equal length arrived for the same destination before the old
worker resumed. Clipboard went both ways and a third file arrived in the
opposite direction during the pause. The destination stayed absent until
release. Only the replacement contents were published. The original
source was intact and no staging entry remained.

The test passed in both configurations and three more release runs.
Three 4K HEVC load runs with 64 MiB each way took 348–355 ms. Recorded
input p95 was at most 6.1 ms and clipboard p95 at most 2.1 ms. These
loopback timings do not measure display-to-display latency.

## 02:54 AEDT · Integration check and next boundary

All 401 Swift tests and 68 Rust tests passed in each of debug and release.
The 18 Linux tests, strict C11 checks, Rust formatting and Clippy passed.
The local release bundle verified as arm64 with one executable, valid
signature, plist and dependency notices and only system dynamic libraries.
A final release run of the 32-cycle reconnect check passed in 23.47 seconds.
This work used only isolated loopback peers, generated pictures, recording
input, private pasteboards and temporary files. No installation, public
listener, live screen access or UI work was involved.

Next exercise the reverse teardown order. Interrupt only the sharing
connection while two files are active. Verify both partials are discarded,
the desktop and input continue, pending clipboard writes are denied and
a second sharing ticket cannot reuse the old approval. HostRun.sharing()
currently returns the gate's retained session until media teardown. Check
whether a disconnected session can still be mistaken for a live one.
Keep the single-use binding rule even if the handle is withdrawn early.
Physical network, actual capture, signed Keychain, stock Moonlight and UI
checks remain separate gates.

## 02:59 AEDT · Sharing loss with a healthy desktop

The real client dropped its TLS connection in one test. The host stopped
sharing in the other. Both reproduced a stale host session handle even
though the Rust grants were disabled and both 16 MiB transfers stopped.
The ticket issuer now consumes the unused approval on a successful Rust
binding and releases that session on close. A late close cannot clear a
replacement session. The host requires a new authorized launch or resume
before issuing another sharing ticket.

Both tests confirmed removal of incomplete files, preservation of the two
sources, rejection of pending clipboard writes and refusal of another
ticket. The paired certificate remained trusted. Video and recorded input
continued until simulated sleep. All 20 focused tests passed in debug
and release plus four additional release runs. Next verify an in-flight
file can still send its receipt during a full clipboard send queue.

## 03:04 AEDT · Reserve space for active file traffic

Holding a TLS write callback and filling the eight pending slots with
clipboard messages reproduced three distinct problems. File cancellation
returned busy, a transfer lost its staging file when it tried to grant
credit, and a completed receive timed out waiting for its receipt event.
The queue now reserves five more slots for work on the two active files.
It checks for receipt capacity before publication and preserves message
order. An unsent clipboard change can retry after the queue drains.

All 17 focused tests passed in debug and release. Five additional release
runs exercised the authenticated transport with delayed write completions,
including a changed source, receiver cancellation, progress and a receipt.
Three more live 4K HEVC runs moved 64 MiB both ways in 347–349 ms on
loopback. Recorded input p95 was under 5.9 ms and clipboard p95 under
2.1 ms. Next trace physical keyboard and pointer events from the real
Daylight client through the encrypted stream into the Mac adapter, using
a private event source and a recording closure in place of system posting.

## 03:07 AEDT · Client mapping through the native Mac adapter

The real client now has a loopback test that routes synthetic AppKit
events through encrypted control and Rust into MacInput. The adapter
records Core Graphics field values. It never posts to the system or
requests permissions. With a 1280 × 960 client viewport, 1280 × 720 video
and a 1440 × 900 synthetic display at (−1440, −120), both sets of bars
ignored clicks. A drag reached (−1, 779). Keypad Enter, right Shift,
a letter, a wheel tick and a precise horizontal scroll survived the trip.
Both client disconnect and certificate revocation released the mouse,
letter and modifier exactly once in that order.

The 32 focused tests passed in debug and release plus five more release
runs of this path. Real desktop posting and shortcut policy remain
untested. Next change the synthetic display bounds during a held drag
without another input packet. MacInput currently checks bounds and
permission only on an incoming event.

## 03:11 AEDT · Retire idle input after a display or permission change

Before the fix, changing either simulated display bounds or posting
permission while Shift, A and a drag were held went unnoticed for two
seconds. Restoring access let that same grant deliver another keystroke.
The existing media clock now checks input authority every 250 ms as well
as the Mac adapter checking every event. A detected change retires that
device for the stream. A display change releases held input. Losing
permission clears state without trying to post. The display and permission
checks use injected values in tests. A change shorter than one idle check
interval can go unobserved. No change was made to shipped client shortcuts.

All 35 focused tests passed in debug and release plus five additional
release runs. Video continued through both simulated changes. Next check
the complete stereo path with synthetic samples and the production client
decoder, routing the result only to memory so no test tones reach speakers.

## 03:15 AEDT · Stereo end to end with and without packet loss

The test feeds synthetic stereo Core Media samples to DisplayCapture
and checks decoded PCM after host Opus encoding, encryption, UDP delivery,
client recovery and decryption. The test driver replaces the client's
audio device callbacks with a memory sink using the production decoder
and preroll buffer. The initial build rejected a captured C callback.
Explicit static callbacks now borrow the pointers synchronously under
the decoder lock. No device receives the generated signal.

The client recognized distinct 1 and 2 kHz channels, a swap when switching
from planar to interleaved input and silence after the producer stopped.
Each phase required five matching decoded blocks. This also passed while
dropping two of every four encrypted data packets with video playing.
The client reported at least eight more recovered packets during that
check and no invalid packets or failed recoveries. Capture stopped once
and the test decoder was released. All 17 focused tests passed in debug
and release plus four extra release runs per stereo case. Actual system
capture, physical speaker playback and listening quality remain untested.

## 03:18 AEDT · Extended release checks

Two 30-second samples per codec used a synthetic moving desktop, one
paired host and the real client on the same Mac. Delay runs from the
source-ready timestamp to observing the decoded frame.

| Codec | Resolution | Measured FPS | Median | p95 |
| --- | --- | --- | --- | --- |
| HEVC | 2560 × 1440 | 60.00 | 23.43 ms | 27.12 ms |
| HEVC | 3840 × 2160 | 59.99 | 24.81 ms | 26.29 ms |
| H.264 | 2560 × 1440 | 59.99 | 11.79 ms | 13.29 ms |
| H.264 | 3840 × 2160 | 53.86 | 21.14 ms | 22.25 ms |

No gaps before the decoder, missed submissions or failed recoveries were
observed. Peak thermal state was nominal. H.264 at 4K again fell short of
60 FPS. These counts cannot distinguish a late source, timer scheduling,
encoder throughput or backpressure. Capture and physical presentation
are outside these measurements. No defaults were changed.

The 32-cycle reconnect test passed again in 23.45 seconds. Three more
64 MiB simultaneous transfers each way during 4K HEVC took 347–351 ms.
Recorded input p95 stayed below 6.1 ms and clipboard p95 under 2.1 ms.

## 03:24 AEDT · Full verification and unresolved startup errors

Release passed all 411 Swift tests. Debug passed 407 of 411 on the
first run. Four loopback starts failed after roughly five seconds. The
codec restriction, stale file approval and idle input tests failed at
lookup. Native input failed while pairing. XCTest printed the POSIX type
without a numeric code. All four passed together on immediate debug
retest. A separate debug run of all 18 loopback stream tests also passed.
This remains intermittent. No timeout, retry or assertion changed.

Rust formatting, Clippy, all 68 Rust tests per configuration, strict C11,
18 Linux tests and the local arm64 single-executable release bundle checks
passed. Signature, plist, dependency notices and system linkage were
verified. No installation, publication, live capture, real input posting,
public listener or shared clipboard was involved.

Next extend sanitized network diagnostics to every loopback setup and
launch. The current helper only covers live sharing and the repeated
reconnect case. Reproduce the intermittent network error with
the numeric code before deciding on any transport change. Also exercise
disconnect during capture startup, before a first frame or sharing grant.

## 03:30 AEDT · Loopback startup diagnostics

Reproduced XCTest losing a numeric Darwin error in two intentionally
failing test probes. The original error survives on the XCTest issue.
All host fixtures that use the real pairing and streaming client now
report numeric transport reasons there, including the startup phase and
attempt when available. The probe failures still failed normally.
Replaced the probes with tests of bridged errors and ignored details.

All 34 focused debug tests passed. A debug run of 32 reconnects with
input, clipboard and file checks took 22.96 seconds. The live host-side
sharing stop also passed. No intermittent startup error occurred in
those runs. Keep the original network deadlines and retry rules while
gathering evidence. The diagnostics change is confined to tests.

## 03:33 AEDT · Capture interrupted before the first picture

Three new tests passed in debug and release with a paired Daylight
controller and the embedded host. Held the ScreenCaptureKit start
completion on an isolated session while injecting valid samples. Tested
client disconnect, a start error and the real ten-second deadline.
No pictures, audio packets, input devices or sharing tickets escaped.
All three stopped once, cleared queued pixels and PCM, preserved pairing
and refused to reuse the grant. An explicitly approved retry decoded
pictures and exchanged text and files both ways despite old callbacks.

The tests stub the native producer and keep the audio decoder in memory.
No real display or pasteboard was read. Host-initiated failure took
roughly two seconds longer than client disconnect. Next check the
client termination callback directly when the host ends a stream.

## 03:38 AEDT · Let the controller know when hosting stops

Reproduced a missing termination callback on sleep, a blank display and
failed capture startup. The host destroyed the ENet socket without telling
the controller. Tests that immediately stopped the client masked this.

The media queue now sends one authenticated closure on the established
control channel before destroying it. The client receives its standard
early-end reason before a picture or graceful closure after video. This
is best effort. A missing peer, lost datagram or unavailable link cannot
delay local shutdown. No plaintext control, extra listener or retry.

All 26 focused tests passed in each configuration and strict C11 passed.
Sleep, revocation, simulated interface loss, replacement, video stall,
blanking and startup failure verified the actual controller callback.
Only closing the sharing channel left video and input live. The debug
capture failure and retry test took 1.22 seconds, down from 3.24 seconds
before the change. Timing includes the retry and private sharing checks.

## 03:45 AEDT · Preserve video time across missed submissions

A real controller saw only normal 1,500-tick spacing after a 250 ms
blocked sender. Its 90 kHz clock fell 221 ms behind elapsed time. The host
was counting successful submissions even when Dispatch had combined many
timer events. The encoder now uses the elapsed timer intervals, including
backpressure. It still takes one current surface. The Rust packetiser
continues to assign independent picture numbers.

The regression passed on the real decoder with contiguous picture numbers
and a timestamp gap of at least 200 ms. Nine focused tests passed in each
configuration. Four additional release repetitions of the stall passed.
Two longer release runs sampled 30 seconds per codec and resolution.
The second run separated missing frame numbers from timestamp errors.

| Codec | Size | FPS | p95 ready to observed | RTP elapsed minus observed interval |
| --- | --- | --- | --- | --- |
| H.264 | 1440p | 60.00 | 13.23 ms | 35.55 ms |
| H.264 | 4K | 53.72 | 22.31 ms | 9.46 ms |
| HEVC | 1440p | 59.97 | 26.49 ms | 3.57 ms |
| HEVC | 4K | 59.98 | 26.51 ms | 6.23 ms |

No duplicate or backward timestamp was seen. The motion interval showed
no missing submissions. In both 1440p runs the client callback spanning
warmup recorded one discontinuity before the measured interval. The
second run placed a frame number gap at picture six for both codecs.
Neither 4K run showed that gap. Investigate cold decoder startup and the
audio clock under load separately. H.264 still misses 60 fps at 4K.

## 03:52 AEDT · Full verification and sharing load

Through commit `8089d95` all 418 Swift tests passed in debug and release,
including 158 hosting tests per build. Both Rust configurations passed
68 tests each. Formatting, Clippy, strict C11 and 18 Linux tests passed.
The local arm64 bundle passed signature, plist, single executable,
dependency notice and system linkage checks. No installation, external
publication, LAN listeners, physical display capture or UI changes.

The same pairing completed 32 more release reconnects in 22.94 seconds.
With 4K HEVC active, three simultaneous 64 MiB transfers each way took
350–352 ms. Input p95 stayed under 6.1 ms and both clipboard directions
under 2.1 ms. The intermittent transport failure did not recur. Keep the
test diagnostics until an actual numeric reason is observed.

Seven of eight fresh release test processes saw a picture number gap at
frame six on the first 1440p stream. None saw one on the subsequent 4K
stream. These were warmup events and need separate investigation from
the sustained performance measurements.

## 03:54 AEDT · Identify the first-stream picture gap

Added test-only observation of the real decoder submission result, time
in the first submission, last request for a keyframe and first accepted
keyframe after that request. Rejected one picture deliberately after ten
decoded pictures. The client requested another keyframe and resumed on
the same authenticated connection. All four focused tests passed in
debug and release after this test-only change.

Ran eight more isolated release processes, alternating H.264 and HEVC.
All eight first 1440p streams requested a decoder refresh at picture four.
Seven accepted a keyframe at picture six and one at picture seven. First
submission took 42.72–44.10 ms for H.264 and 53.98–55.99 ms for HEVC.
The subsequent 4K streams took 8.45–9.48 ms and requested no refresh.
All timestamps advanced. A refresh during decoder startup explains the
gap. The callback alone cannot distinguish a full decoder queue from
another local submission failure. Resolution and startup order remain
confounded.

Next vary the starting resolution and measure decoder admission during
warmup. Keep the bound of three pending frames and check both codecs
before changing any scheduling. Also measure audio delivery while the
media queue is busy, particularly at 4K H.264. Preserve the isolated
loopback setup and leave installed Daylight and permissions unchanged.

## 04:03 AEDT · Bound cold decoder backpressure

Repeated fresh release launches with 1440p and 4K first, in both codecs.
All eight processes requested a keyframe at picture four on the first
stream only. A temporary local probe showed three outstanding client
decodes, no completed surface and no decode error in all eight cases.
The client was resetting a healthy decoder while it was warming up.

Waiting only for the first completion shifted some rejections to picture
five. The final policy starts one 16 ms budget with the first submission
after configuration and ends it early if the queue drains. No wait is
added while capacity is available. Errors, expired waits and steady
overload still request a keyframe. The decoder never admits a fourth
picture. The temporary tracing was removed.

Thirteen focused tests passed in debug and release, including deadline,
stale callback, failed completion, steady overload and explicit recovery
checks. Sixteen fresh release processes each streamed both resolutions.
None of those 32 streams requested a refresh or showed a frame number gap
or a non-advancing timestamp. This covers the shared Daylight decoder on
loopback. The existing Linux Sunshine endpoint has not been exercised.

## 04:08 AEDT · Preserve audio when media polls run late

The real client discarded an initial window of audio for resynchronisation,
so the first measurement sometimes ended before two reads. The fixture
now waits for decoded samples and measures delivery through the client’s
memory-only stereo decoder. A controlled series of 24 short video delays
left 454 ms of audio missing over roughly two seconds. Even unmodified
4K H.264 motion fell 413 ms short during a brief release sample.

Dispatch combined timer events while the queue was busy. Polling once
per callback sent only one Opus packet. Processing up to 20 ms of elapsed
packets per poll still left 51 ms missing in the controlled case. The
final cap uses the client's 30 ms playback headroom. The host seals each
packet separately and preserves parity boundaries.

All 13 focused tests passed in debug and release. Four additional release
runs with 24 injected delays each stayed within 50 ms. The 4K H.264
sample was within 8 ms, although the longest gap between 10 ms reads
was still 19.61 ms. Next isolate slow video preparation from the audio
and input clock, then repeat the measurements.

## 04:14 AEDT · Keep video preparation off the audio and input clock

Holding one video read after the client had a picture caused a recorded
pointer move to time out after two seconds. Reading and submitting the
surface occupied the same serial queue that delivers input and audio.
Input handling itself could also request extra surfaces.

A serial video worker now prepares only the newest requested picture.
Input and outgoing frames use a cheap availability check on the media
queue. One outstanding surface read can finish after stop. The retired
encoder refuses it. The regression checks continued audio, a recorded
move and just one blocked read. It then resumes delivery or revokes the
controller, verifies termination and releases the late read.

Five debug and 22 release checks passed. Two extended release runs
measured each resolution for 30 seconds per codec on the same Mac.
Both codecs sustained about 60 fps at 1440p. At 4K H.264 achieved 54.67
fps and HEVC 60.00 fps. The p95 interval from surface preparation to
client observation was 21.99 ms and 26.49 ms respectively. All four
samples had zero frame number gaps, invalid timestamps and refresh
requests. Decoded audio tracked elapsed time within 1.3 ms over each
sample. The longest gap between 10 ms reads reached 19.90 ms. These
figures exclude live capture, output devices and the physical network.
Next exercise both 4K codecs with simultaneous file and clipboard traffic.

## 04:15 AEDT · Exercise both 4K codecs with live sharing

Separated the motion fixture from codec selection. The same authenticated
pairing, clipboard, file and sleep checks now cover 4K H.264 and HEVC as
well as the static 720p case. The extended run observes the in-memory
client audio decoder and video timestamps alongside transfer progress.
All three tests passed in debug and release.

Three alternating release runs per 4K codec transferred 64 MiB each way
and verified both files byte for byte. Both files completed in 348–352 ms
per run. While both writes were in progress each run recorded 36–40
complete input and two-way clipboard samples, 20–21 new pictures and
34 decoded stereo blocks. No frame number gaps or invalid timestamps
were observed. The longest audio gap was 11.26 ms. The highest per-run
p95 was 6.08 ms for recorded input, 2.28 ms for clipboard to the client
and 2.14 ms to the host. The 720p load check passed too. These are
short same-Mac measurements using temporary files and private pasteboards.

## 04:21 AEDT · Identified the intermittent lookup error

During the first full debug run the idle-offer test failed opening
the authenticated sharing channel. Four more live sharing tests failed
during lookup after about five seconds. The new diagnostics captured
`LOOKUP`, attempt 1, Darwin POSIX 48 (`EADDRINUSE`, address already in
use) on all four. The first sharing failure only reported a connection
error. It could have a different cause. All 426 debug tests passed on
the next full run without any change to code, settings or timeouts.

The number identifies a local socket conflict. It does not establish
which socket conflicted or whether a specific listener or client port
was involved. Next exercise an intentionally occupied local endpoint
with an isolated loopback fixture. Distinguish an unsent connection
from a post-send failure and capture the numeric reason during sharing
setup too. Preserve the single-send rule for pairing, launch, resume,
cancel and sharing tickets. Avoid blanket retries and port reuse.

## 04:24 AEDT · Combined verification after scheduling changes

The repeat full check passed formatting, Clippy, 68 Rust and 426 Swift
tests in each of debug and release. The Swift total includes 163 host
tests per configuration. Strict C11 checks and 18 Linux helper tests
passed. The local arm64 release bundle has one executable, only system
dynamic dependencies and the host dependency notices. Its signature
and property list verified. It was neither opened nor installed.

The release client completed 32 authenticated reconnects in 23.16 s
with fresh permissions, input, clipboard and file checks. Three extra
blocked-video runs verified resume and revocation. Four fresh release
processes exercised eight streams across both resolution orders and
codecs. All eight had advancing timestamps, consecutive pictures and
zero requests for a new keyframe. The intermittent address conflict
above remains open. All exercises used loopback and isolated fixtures.

## 04:34 AEDT · Replace an occupied source port before sending

Reproduced the five-second lookup failure with a loopback listener
holding the requested client port. The original client reached
`LOOKUP`, attempt 1, POSIX 48 and never sent a request. A separate
loopback probe showed that two fresh connections with automatic port
selection could inherit the conflict after the initial forced bind.
A fresh Network.framework privacy context connected immediately.
Conversely, a previously successful path could mask a forced conflict.
The regression uses a private context for each test. These observations
explain how the error can persist. They do not identify the socket in
the earlier intermittent failures or establish a cause on Linux.

The control client now replaces the socket once on this exact failure
before sending, with new TLS state and the original absolute deadline.
No port reuse or listener changes. The original error survives persistent
conflicts. A failure after submission cannot trigger this path.

All 67 focused tests passed in debug and release. Five further release
runs each passed an occupied lookup followed by an occupied authenticated
launch, encrypted video and disconnect. Persistent conflicts and an
unexpected server certificate both failed as required in all five runs.
Next cover the dedicated sharing connection before sending its ticket.

## 04:40 AEDT · Recover sharing setup without resending the ticket

A forced sharing source-port conflict previously produced a generic
connection error and failed the live test. The dedicated TLS connection
now uses the same one-replacement policy as control. Only the opening
phase can signal a conflict. The caller sends the ticket after the pin,
client identity and negotiated protocol all pass. Transport failures
during opening retain a numeric POSIX or TLS reason for test diagnostics.
The listener and its ticket expiry stay unchanged.

All 41 focused tests passed in debug and release. The new test forces
two blocked sockets, verifies that sharing has not started, then opens
the same invitation after one more collision. It exchanges text and
files both ways while 4K HEVC plays and rejects a subsequent replay.
Three extra release runs each verified simultaneous 64 MiB transfers
both ways in 350–353 ms. Audio and video advanced with no frame gaps.
Across the runs, p95 recorded input was at most 5.63 ms. Clipboard p95
was at most 2.17 ms to the client and 2.03 ms to the host. Three extra
runs each verified pin rejection and cancellation during a stalled TLS
handshake on the replacement socket. These are private loopback results.

## 04:42 AEDT · Isolated the 4K H.264 throughput limit

Paced the existing synthetic motion source and hardware encoder at
60 Hz without any network, packetiser or decoder. The timestamp and
ordering assertions passed in debug and release. The ten-second release
run delivered 545 H.264 pictures and 599 HEVC pictures. Neither encoder
rejected a submission for backpressure or lost a submitted picture.

H.264 took 0.97 ms to draw and 17.34 ms inside the submission call at
the median. Its output callback arrived at 17.27 ms. The call alone
exceeded a 16.67 ms frame interval, accounting for the roughly 54.5 fps
seen on loopback. HEVC returned from submission in 0.66 ms and delivered
the encoded picture after 21.83 ms at the median. It can overlap work.
Next measure alternatives on synthetic content and preserve the current
quality settings until the visual trade-off is understood.

## 04:47 AEDT · H.264 alternatives and desktop text

Evaluated two temporary H.264 settings in private release tests. The
VideoToolbox speed preference still measured 54.22 fps at 4K. Standard
real-time High profile with zero frame delay and reordering disabled
returned quickly and reached 59.86 fps in a short sample. Over 30 seconds
at 4K it fell to 34.50 fps, lost 759 source pictures before decoding and
reached 100.64 ms p95 from ready surface to observed picture.

Removed both experimental settings. The unchanged low-latency encoder
then sustained 60.00 fps at 1440p and 54.67 fps at 4K over 30 seconds
each, with no source gaps and p95 of 12.73 and 22.04 ms respectively.
Keep the current configuration. Brief samples alone could have led to
the wrong choice. The 4K H.264 throughput limit remains open.

Added a moving-stream check with a stationary patch of small dark and
light text. The measured strong edges retained their sign and at least
half their contrast at 1440p and 4K in both codecs, reported as 100.00%
in these debug and release runs. The half-width control fell below 75%.
This only assesses the specified luminance transitions after decoding.
Real capture scaling, colour, UI rendering and other machines still
need separate verification. Thirteen related tests passed per build,
then both text checks passed again with a fresh source per codec.

## 04:54 AEDT · Verification after source port recovery

The complete debug and release checks passed on their first run with
these changes. Each configuration passed 68 Rust and 439 Swift tests,
including 173 host tests. Formatting, Clippy, strict C11 and all 18 Linux
helper tests passed. Verified the locally built arm64 app signature,
property list, dependency notices, system linkage and single executable.
It remains uninstalled with hosting off.

The release client then completed 32 authenticated reconnect cycles in
23.60 seconds. Nine additional moving 4K runs, three per codec plus three
HEVC runs with deliberately occupied ports, each verified 64 MiB in
both directions, input and both clipboard directions. Elapsed transfers
were 347–354 ms with no frame number gaps. All per-run p95 samples
were under 5.9 ms for recorded input and 2.3 ms for clipboard.

No unexpected transport error surfaced in this pass. Continue watching
for numeric errors across full runs. Next exercise an interrupted control
connection during resume on an occupied desktop. Verify that an unsent
request leaves the prior stream intact and a missing response after
submission never causes a second resume or reuses a sharing decision.
Physical LAN, real permission prompts, signed Keychain persistence,
stock Moonlight and the host interface remain outside these fixtures.

## 05:01 AEDT · Interrupting a live resume

Added two authenticated loopback cases. With both local socket attempts
blocked before submission, the current desktop kept decoding and accepted
recorded input, Unicode text and a file in each direction. An explicit
retry used the original, still valid local decision once.

In the second case the replacement socket reached the host. The fixture
discarded a successful resume reply at the client boundary. The client
sent no second request. The host released old input and both sharing
endpoints, refused sharing before PLAY and expired the idle replacement
on its real 20-second timer. Both cases required the new narrower text
grant for sharing. All 29 focused tests passed in each configuration.

This simulates loss after a successful write. Next check whether the host
can release a pending desktop sooner when its own response write fails,
without interrupting a newer stream or one already playing.

## 05:08 AEDT · Known failure while sending a stream reply

Reproduced a host-side gap independently of the client-side loss test.
An injected failure of the final launch or resume write left Rust in
session after two seconds. A stalled write did the same after eight
seconds, beyond the five-second control deadline. In all three cases a
new request incorrectly had to resume an abandoned session.

The host now associates cleanup with the specific pending response.
A failed write or deadline releases the reservation on the control
queue. A successful write retains the original PLAY deadline because
the host still cannot know whether the client processed the reply.
A failed response never restores a prior stream or a spent approval.

The fixture replaces only the socket write result, after authenticated
negotiation and allocation. A delayed error from the old launch left
the waiting replacement intact. After a second delayed error during
playback, the controller still sent input and both peers exchanged
clipboard text and files. Listener checks cover an oversized reply and
concurrent shutdown with two writes and a PIN decision outstanding.
All 40 related tests passed in debug and release.

## 05:11 AEDT · Resuming during two final file flushes

Held both storage workers with a 512 KiB plus one byte file incoming
at each end of the live desktop. The same controller resumed on a fresh
approval and selected both destinations again. The new transfers reached
their receipts before either old flush returned. Moving one new file
inside the fixture left a vacant path where stale publication would
have been visible. Both staging entries disappeared, neither new file
changed and the vacant path stayed empty. Recorded input and private
Unicode clipboard transfers worked across the transition. Eight focused
tests passed per configuration.

The next gap is an authenticated RTSP negotiation that cannot finish.
Check known reply failures separately from untrusted or stale traffic.

## 05:15 AEDT · Release an abandoned RTSP setup

The real client reported the expected RTSP failure when the host could
not write OPTIONS or ANNOUNCE. Before the fix the host still reported
an occupied desktop in both cases and selected resume on the next attempt.

A failed setup write now retires only the current negotiation while
its next sequence is unchanged. A terminal error after authentication
also retires it. An unrelated record failed without affecting the
legitimate controller. Delaying the OPTIONS write error until after a
successful DESCRIBE left the negotiation intact. A malformed authenticated
step then ended it exactly once. A fresh launch required a new decision
and reached the client decoder and an approved text channel.

PLAY hands responsibility to media startup. The pending negotiation
cleanup deliberately stops there. The tests used isolated keys and
ephemeral loopback ports. No physical network or screen was involved.
All 15 focused tests passed in debug and release.

## 05:24 AEDT · Combined verification after handshake recovery

Both complete builds passed 451 Swift tests including 185 host tests,
and 68 Rust tests apiece. Formatting, Clippy, strict C11 and the 18
Linux helper checks passed. The isolated arm64 application passed
local signature, property list, dependency notice, system linkage and
single executable checks. It remains uninstalled with hosting off.

The release runner repeated eight delivery and storage scenarios 34
times in total without failure. It then completed 32 authenticated
reconnects in 23.09 seconds. Nine moving 4K runs covered H.264, HEVC
and HEVC with an occupied client port. In each run both sides verified
64 MiB, sent clipboard text both ways and exercised recorded input.
Transfers took 350–355 ms with no frame number gaps. Across those short
samples, the highest per-run p95 was 5.87 ms for input and 2.13 ms for
clipboard. These are loopback observations with synthetic media.

Two additional release runs each passed the real five-second stalled
write deadline and the 20-second missing-PLAY deadline. No unexpected
network error appeared in this pass.

Next test the boundary between HTTP and RTSP. Inject a late failure of
the original launch reply after an authenticated OPTIONS has succeeded
but before PLAY. The HTTP cleanup currently checks only whether PLAY
is pending. Verify it leaves an advancing handshake intact without
extending the original deadline. Then test a missing PLAY reply before
the media connection starts, including cleanup without capture or input.
Keep physical LAN, live permission prompts, signed Keychain persistence,
stock Moonlight and the host interface for separately attended testing.

## 05:29 AEDT · HTTP write errors during authenticated RTSP setup

Reproduced the pending race. Reporting a delayed launch error at OPTIONS
or a delayed resume error at ANNOUNCE interrupted the real client with
RTSP error 54. Cleanup only checked whether the stream had reached PLAY.

The original control reply now uses the same handshake identity and
expected sequence check as each RTSP reply. Unauthenticated traffic
cannot disarm cleanup. A successful OPTIONS supersedes the HTTP callback
without rescheduling the existing PLAY deadline. After both injected
errors the client decoded video, exercised recorded input and exchanged
Unicode clipboard text and files in both directions. All 20 focused
tests passed in debug and release, including repeated cleanup, reset,
failed writes and the real deadline without PLAY.

## 05:34 AEDT · PLAY delivery and media ownership

A failed PLAY write left the desktop occupied beyond two seconds and
the next client attempt selected resume. The final write now reports
failure to the matching stream. Its media queue releases an unconfirmed
start and ignores the error after authenticated control has arrived.
The latter test injected failure at source creation before the first
picture. Input, two-way clipboard and both file transfers still worked.

A separate fixture reported a successful write without returning any
bytes to the client. The original ten-second media deadline released
the reservation. Neither missing reply opened capture, created input
or issued a sharing ticket. The same pairing worked after fresh approval.
All 23 related tests passed per build.

Next check the final sharing acknowledgement. The current host exposes
its session as soon as Rust accepts the ticket. A pending grant reply
might occupy the pipe's only write slot or escape the setup timeout.

## 05:39 AEDT · Keep sharing private until its grant reply completes

Held the host's write completion after the test client received the
real grant bytes. The old host exposed the channel while its only send
slot was busy and still exposed it after seven seconds. The binding
itself had already spent the one-time Rust approval. An initial resume
assertion also ran after its fixture stopped the replacement stream.
Moved that check inside the live interval.

The gate keeps the binding private until the grant reply completes.
The same five-second deadline covers the hello and the reply. The
ordinary clipboard and file payloads use their existing transport.
The first client copy sent before confirmation arrived when reading
started. Both directions then delivered text and files larger than
the credit window. Expiry and failed writes kept desktop input alive
without restoring the spent grant. Completing an old write after
resume could not publish the previous channel.
All 39 related tests passed in debug and release.

## 05:43 AEDT · Client cancellation while binding sharing

When a controller cancelled while waiting for the grant, closing the
pipe made the client report a denial. Reproduced this against the
embedded host by withholding the grant. The client now preserves
CancellationError and closes any session returned concurrently. A
successful handshake cancels the setup timer on the pipe queue before
the caller resumes.

The loopback test cancelled once before opening a socket and then
used that untouched invitation. Cancelling again with the grant pending
left the one-time approval spent, kept sharing closed and preserved
recorded input on the desktop. All 24 focused tests passed per build.

## 05:47 AEDT · Observe the raw control test sockets

The first full debug pass timed out on four assertions in two control
tests. Neither the deferred PIN nor the incomplete request produced
the expected callbacks. Both fixtures queued bytes without observing
connection setup, so the error code was unavailable. A source port
collision is plausible but unconfirmed.

The partial HTTP and RTSP fixtures now wait for a ready loopback
connection and report setup errors. They use the production connector
to replace one occupied source port before sending any bytes. Their
request deadlines and cancellation assertions are unchanged. Forced
temporary and persistent collisions verified one delivered request
and the original address-in-use error respectively. All 23 related
tests passed in debug and release. Repeating the full checks.

## 05:55 AEDT · Full handshake checks and cancel ownership

At adf1836 the second full run passed all 462 Swift tests, including
196 hosting tests, and 68 Rust tests in each build mode. Formatting,
Clippy, strict C11 checks and 18 Linux helper tests passed. The offline
arm64 app build passed strict local signature, plist, dependency notice
and linkage checks. Its only executable was Daylight. The bundle stayed
in the build directory.

A separate two-controller test then reproduced a 403 on the approved
client's first launch after rejected cancellations. Rust correctly
refused the idle cancellations, but the Swift adapter interpreted
the unchanged available state as a disconnect and erased the local
approval. It now requires a transition from in session to available.

All ten focused tests passed in debug and release after the change.
The selected controller decoded the desktop after both refusals.
Another paired device could not interrupt input or two-way text and
file transfers. The owner's cancellation ended playback, released
input and sharing and invalidated an unused resume approval.

Next repeat the full suite and local build including this last change.
Exercise the handshake failures repeatedly, then run 32 reconnects
and the nine 64 MiB simultaneous transfers during moving 4K streams.
Check both codecs and forced sharing port conflicts. Continue to use
loopback, generated media, recorded input and isolated pasteboards.

## 06:06 AEDT · Full checks after the cancellation fix

At cc0a56d all 463 Swift tests, including 197 hosting tests, and 68 Rust
tests passed in each build mode. Formatting, Clippy, strict C11 and
the 18 Linux checks passed. The offline local arm64 bundle contained
one executable, system dependencies and the Rust notices. Its signature
and property list verified. No installation or public listener.

All 44 repeated release handshake cases passed. The real Daylight
client reconnected 32 times in 22.94 seconds. Nine moving 4K runs
covered H.264, HEVC and HEVC with an occupied sharing source port.
Each exchanged 64 MiB per direction simultaneously in 347–363 ms.
No frame number gaps appeared. The highest per-run p95 was 5.96 ms
for recorded input and 2.23 ms for clipboard. These short samples
measure this Mac on loopback with synthetic pictures and private data.

Next check a ticket request delayed across resume or reconnect on the
same certificate. The current request identifies the paired host and
controller but does not identify the particular launch.

## 06:27 AEDT · Scope sharing requests to the desktop that started them

Paused a verified ticket request before sending it over HTTPS. After
resume or reconnect on the same pairing, releasing the old request
obtained a ticket for the new desktop and displaced its valid invitation.
The new connection then failed with connection refused (61). Requests
without a usable launch identifier also succeeded.

The client now retains the host, verified address and existing GameStream
request UUID from each successful launch or resume. The host matches
that UUID before replacing any sharing listener. The client checks
the echoed identifier before using a ticket. This assumes a fresh
request UUID for each launch, which Daylight generates. Certificate
verification, per-stream approval and the secret one-use ticket are
unchanged. Earlier internal builds without this check can stream but
cannot exchange sharing tickets with this version.

All 18 related tests passed per build. Released stale requests returned
401 without displacing the new invitation. Both replacement desktops
accepted input and exchanged text and files in both directions. Three
missing or malformed identifier cases still streamed and accepted
recorded input. An in-memory fixture rejected a missing or mismatched
echo. Running the full suite and sustained transfer checks next.

## 06:36 AEDT · Launch correlation under load

With 7aa434b the full run passed 467 Swift tests including 200 hosting
tests and 68 Rust tests in each mode. Formatting, Clippy, strict C11,
18 Linux helper tests and the isolated arm64 app checks passed.
All 44 repeated setup failure cases passed. The same controller
completed 32 reconnects in 23.21 seconds. Nine synthetic moving 4K
runs exchanged 64 MiB each way in 349–354 ms. No frame number gaps
appeared. Peak per-run p95 was 6.05 ms for input and 2.18 ms for
clipboard. These are loopback measurements.

Checking normal quit while a storage operation is still in flight.
Closing sharing schedules staging removal and returns immediately.
The app's exit decision currently considers the outbound session only.

## 06:38 AEDT · Wait for private staging cleanup on normal quit

The delegate returned terminateNow with a private partial file still
present in three loopback tests. One paused a reservation, one closed
sharing during a write and one stopped then restarted the host during
a final flush. The process stayed alive in the fixture so the worker
could finish. No termination event was sent to the desktop.

The runtime now counts pending cleanup across channels and host runs.
Quit closes the session, input and all listeners immediately. The
delegate waits asynchronously for pending staging cleanup as well as
outbound disconnect before replying to AppKit. Idle quit still returns
immediately. The hosting test target links the existing app target to
exercise this decision without adding any runtime dependency.

All three tests now saw a single deferred reply after removal, intact
sources, no published destination and no late clipboard write. All 30
related tests passed in debug and release. A blocked drive can delay
normal quit. Forced termination or a failed unlink can still leave a
private file behind. Tests used generated files and isolated pasteboards.

## 06:49 AEDT · Separate control silence from a slow first picture

With 14c9c79 both builds passed 470 Swift tests including 203 hosting
tests and 68 Rust tests each. Formatting, Clippy, strict C11, 18 Linux
helper tests and the local arm64 bundle checks passed. The 28 repeated
shutdown, ticket and cancellation tests also passed. In four 30-second
synthetic runs, H.264 reached 60.00 fps at 1440p and 54.84 at 4K. HEVC
reached 59.97 and 59.98 respectively. No frame number gaps or invalid
timestamps were observed. These rates cover only this Mac on loopback.

Holding the capture callback for five seconds exposed a timeout error.
The client sent authenticated control three seconds into startup.
Withholding subsequent control records ended the stream after just
7.01 seconds of silence. The host had ignored those first three seconds
of traffic while waiting for video.

The first authenticated start now sets separate ten-second deadlines.
Valid control renews its own deadline during startup without extending
the wait for a first picture. Video can only renew its own deadline.
The first complete keyframe still gates input and sharing. The new
loopback fixture keeps ENet and UDP probes active, decodes generated
video, exchanges clipboard and files both ways and checks input release,
closure of sharing, graceful termination and preserved pairing.

All 16 related tests passed in debug and release, including the original
first-picture and video stall deadlines. Three more release runs of the
new case passed. Next check interruption during storage work when the
Mac sleeps, the display sleeps or the active session changes.

## 06:54 AEDT · Returning while a file is still blocked

Exercised the actual client and host with a private notification center.
Simulated sleep during file reservation, display sleep during a write
and user switching during the final flush. Wake or reactivation arrived
while storage was still blocked. The host had released input and sharing
by the time the handlers returned. The client observed graceful stream
termination. Old clipboard actions failed, the source remained intact,
the staging file disappeared and no destination was published. The host
stayed off. These tests cover the handlers, with physical sleep and user
switching still pending.

All 14 related tests passed in debug and release, followed by 15 release
repetitions of the new cases. With c842bc1 the same controller completed
32 reconnects in 23.15 seconds. Nine moving 4K runs exchanged 64 MiB each
way in 349–356 ms with no frame number gaps. The highest per-run p95 was
6.00 ms for recorded input and 2.37 ms for clipboard. These are private
loopback figures with generated content and isolated pasteboards.

Next run the combined checks including these four new tests. Continue
with private fixtures only. Live capture, real permissions, the signed
Keychain, LAN, a separate Moonlight client and host UI remain open.

## 07:09 AEDT · Delayed and newly concealed clipboard text

At 2bed2ba the combined run passed 474 Swift tests, including 207
hosting tests, plus 68 Rust tests per build. Clippy, formatting, strict
C11, 18 Linux helper tests and local arm64 bundle checks passed.

Two new tests reproduced problems with the embedded sharing adapter.
It requested text on the main thread on both peers. A simulated provider
also marked text concealed while supplying it. That did not change the
pasteboard count and the text reached the other isolated endpoint.
Only generated text and private pasteboards were used.

The adapter now resolves promised text on a worker and checks sensitive
types again when the main actor receives the result. The send API
is asynchronous. It rejects another read while busy, checks cancellation
and revalidates the grant before sending. An outstanding provider call
can still take time to finish. Revocation releases input and closes
sharing immediately. The Linux SSH path and UI are unchanged.

The tests moved 32 KiB of combining characters and emoji byte for byte
in both directions and rejected one extra byte. A mixed selection with
a file URL or a concealed item never requested text. During paused reads
the client still received video, input reached the recorder and files
moved both ways. Opposite copies, cancellation with a retry of the same
selection and revocation all rejected the original late result.

All 29 distinct focused tests passed in both modes, including the two
previous failures. Next run the full suite, repeat the provider cases
and recheck clipboard latency during concurrent 4K file transfers.

## 07:22 AEDT · Clipboard load and SDR rendering

At df23d9e each build passed 480 Swift tests including 213 hosting
tests, and 68 Rust tests. Formatting, Clippy, strict C11, the 18 Linux
helper tests and local arm64 app checks passed. No installation. All 30
repeated clipboard tests passed. The client completed 32 reconnects in
22.69 seconds. In nine runs with moving 4K content and simultaneous
64 MiB transfers each way the highest per-run p95 was 2.34 ms for
clipboard and 6.10 ms for recorded input. No frame number gaps appeared.
These are loopback measurements on one Mac.

The new test took generated NV12 through the production stream and the
client's Metal renderer into a private texture. It checked both codecs
at 1440p and 4K, with sharpening off and at maximum. The decoded matrix,
primaries and transfer function were Rec. 709. Black and white reached
the expected endpoints. The largest difference in rounded channel means
at flat patch centres was zero. Substituting the Rec. 601 matrix in the
reference changed a channel by 28 levels. No encoder change was needed.

All 25 related tests passed in each build and four fresh release runs
reproduced the color results. This does not measure real capture, fine
colored lettering, a physical display or LAN performance. Next include
the new test in the combined run and finish private readiness checks.
The in-app controls and permission journey remain deferred.

## 07:31 AEDT · Observe socket release before the controller exits

The initial fixture could see the three media sockets, but its count
of listening descriptors missed active Network.framework endpoints.
Changed the TCP check to bind a temporary socket to each known loopback
address without listening or connecting. Each address must be busy
while in use, then available again. UDP checks use only this process's
loopback descriptors, identified before client media starts.

All 15 focused tests passed in both builds and 30 additional release
runs passed. The actual app delegate stopped the embedded host before
PLAY, with an unused sharing invitation and after two-way clipboard and
file exchange. All three media sockets disappeared before client stop.
HTTP, HTTPS and RTSP ports became reusable. A consumed invitation also
released its port during the stream. The client received graceful
termination and lost sharing permissions.

These are delegate checks inside XCTest. The installed app was untouched.
A signed app exit on a real network is still pending. Next run all checks
with the new socket and Metal color tests included.

## 07:43 AEDT · Keep invitations available after app startup

At `6fbf141`, 484 Swift tests including 217 host tests and 68 Rust tests
passed in each configuration. Rust formatting, Clippy, strict C11, 18
Linux helper tests and local arm64 app checks passed.

The lower-level stream tests kept the verified Daylight request, but the
Mac app discarded it when preparing the desktop. The session model now
retains the ability to request a ticket for that launch until disconnect.
It cancels outstanding requests and rejects stale results. No sharing
starts automatically. The existing Sunshine clipboard path is unchanged.

The new offscreen tests pair once through the app and reconnect from
1440p H.264 to 4K HEVC. They check decoded frames, audio, recorded input,
two-way Unicode copies and files, disconnect and revocation. Holding a
real ticket reply exercised duplicate requests, cancellation and retry
on the same desktop and after reconnect. All 37 focused tests passed
in each build and 15 separate release runs passed.

The fixture makes grant decisions and connects the sharing channel.
Operator controls and live device permissions remain deferred. Next
run the full checks including the new app tests.

## 07:53 AEDT · Combined Mac app and host verification

At `b69a6cd` both debug and release passed 487 Swift tests including 220
host tests, plus 68 Rust tests each. Rust formatting and Clippy, strict
C11 and 18 Linux helper tests passed. The offline local app build passed
signature and plist checks. It contained a single arm64 executable, the
host dependency notices and only system dynamic dependencies. No copy
was installed or launched.

Added and ran the short README procedure. All three release session tests
passed. A developer can now repeat the Mac app pairing, encrypted stream,
two-way sharing and teardown checks without interacting with a real
desktop. There is still no way to start hosting from the app window.

Starting with 4K in fresh release processes, 30 seconds per size yielded
54.64 fps H.264 and 59.92 fps HEVC at 4K, then 60.00 and 59.98 at 1440p.
Neither decoder saw a gap in frame numbers. The separate ten-second 4K
encoder checks produced 540 and 599 pictures respectively. Median H.264
submission time was 17.41 ms, still over a 60 Hz frame interval.

One 4K HEVC run showed a 65.44 ms gap between decoded audio blocks and
a 29.99 ms shortfall across the sample. This used the in-memory decoder
without a playback device. Repeat in the other resolution order and
check audio on real devices before drawing conclusions about playback.

## 07:59 AEDT · Final loopback measurements

Starting at 1440p, H.264 delivered 60.00 fps and HEVC delivered 59.97.
At 4K the respective rates were 54.60 and 59.99 fps. Each sample ran
for 30 seconds with no frame number gaps or invalid timestamps. The
longest 4K HEVC audio gap this time was 12.79 ms.

All 32 reconnects on one pairing passed. Across nine moving 4K runs the
peers each sent a 64 MiB file at the same time, verified both files and
exchanged clipboard text while input, audio and video continued. There
were 331 samples during the overlapping transfers and no frame number
gaps. The highest per-run p95 was 2.35 ms for clipboard and 5.95 ms for
recorded input. These measurements exclude the LAN and physical devices.

Fifteen more app session runs and four Metal color runs passed. Seven
fresh short HEVC runs starting at 4K had audio gaps of at most 11.97 ms.
The earlier 65.44 ms gap remains unexplained. Check extended audio timing
and actual playback when testing on two devices.
