# Embedded Daylight host

[Delivery checklist](host-milestones.md) · [Existing client](architecture.md) · [Linux clipboard](clipboard.md)

Daylight hosts **one Mac desktop for one paired controller** on the LAN.
The host runs inside the open Daylight app on Apple silicon and macOS 14 or
later. The [checklist](host-milestones.md) distinguishes implemented code from
the remaining device checks. The app opens with hosting off.
[Two-Mac test instructions](../README.md#test-from-another-mac)

## Boundaries and lifetime

- Swift owns the app lifetime, macOS permissions, Keychain, display selection,
  pasteboard and user-selected files. It links `daylight-host` as a Rust
  static library behind an opaque C handle. The main actor owns the lifetime.
  A serial control queue owns the handle and the Apple network and pairing
  adapters. Media buffers stay on bounded worker queues.
- Rust owns the host state, admission, GameStream control and transport, and
  the two sharing protocols. Keep transport parsing separate from policy.
  The existing outbound client retains its own Moonlight connection and
  saved computers. Its pairing material grants no incoming access.
- The host has no executable target, helper, agent, subprocess or login item.
  Only **Start Hosting** makes the host available. Switching focus to another
  app or selecting a saved computer keeps hosting alive.
  Stop, main window close, sleep, session switch and quit invalidate the session, withdraw
  discovery, close sockets, cancel transfers, stop capture, release pressed
  input and drain workers. Wake requires another explicit start.

| Event | State afterwards | Invariant |
| --- | --- | --- |
| Create or stop | Stopped | No active session or grants |
| Start | Available | Publish only after all listeners are ready |
| Admit verified controller | In session | One identity and one fresh local session handle |
| Disconnect or revoke controller | Available | Late callbacks from the old session are rejected |
| Start failure | Stopped | Unwind partial resources before reporting failure |

Session handles guard in-process work only. Network authentication is a
separate boundary. A name, address, query parameter or local session handle
can never authenticate a peer. Keep device trust separate from ephemeral
access to the display, input, clipboard and files.

## Network selection

The internal host API takes a [route](../Sources/DaylightHosting/HostRoute.swift)
for one run. Loopback uses 127.0.0.1 and ephemeral ports. The LAN
path requires a host identity store, an explicitly selected Ethernet or
Wi-Fi interface and its private IPv4 address. Leaving the device IP blank
allows any unicast IPv4 source that can reach that interface, including
sources on routed networks. Entering a single numeric IPv4 address limits
local connections to that source. Invalid entries prevent hosting from starting.
The [direct internet path](direct-connections.md#retry-a-connection) uses
the paired device identity and its saved access regardless of public IP.
HTTP uses TCP port 47989 on that interface. [Direct connections on the same
network](direct-connections.md#connect-on-the-same-network) are requested on
UDP port 47989 and get a temporary port each. HTTPS and RTSP use ephemeral
ports on the same address. Sharing uses a temporary port per ticket.
The launch URL, server metadata and SDP origin use only those local
settings.

Network.framework restricts each TCP listener to the selected interface
and address. Daylight applies the optional IP filter before reading requests.
HTTPS offers TLS 1.3 and the TLS 1.2 suites with forward secrecy. RSA key
transport is off, so no connection can make the pairing key decrypt
something. That key also authenticates direct connections.
Each pairing exchange stays bound to the initiating connection's source.
The authenticated launch fixes the peer address for RTSP, cancellation,
sharing and media for that session. Pairing and device authorization still
apply regardless of the IP filter.

ENet, audio and video bind the same local address and use IP_BOUND_IF.
Each socket accepts only the launch peer. ENet checks the address before
processing a datagram and pins the source port after the connection token
succeeds. Audio and video each verify their own probe before pinning the
return port.

The control queue checks the link at startup, on admission and once a
second during hosting. Losing the interface, address or subnet, or a
required listener becoming unavailable, ends the run and revokes its
grants. It never switches to a different interface. A fresh start is
required. The loopback tests simulate link loss during live sharing.
Actual LAN binding and discovery still need a separate device trial.

### Recovering from an occupied client port

When a control or sharing connection reports `EADDRINUSE` before sending any
request, the [client connector](../Sources/DaylightHosts/TCPConnector.swift)
can replace the socket once. The replacement uses a new Network.framework
privacy context because a cached path can retain the conflicting source
port. It keeps the destination and original deadline, rebuilds the TLS
checks and lets the system choose an ephemeral port. A second conflict
returns the original numeric error. The connector never enables port
reuse, changes a host listener or resends a submitted request. Local
network permission handling remains separate.

The sharing connector finishes before the client sends its single-use
ticket. If socket setup fails twice, the same unused invitation remains
valid until its original expiry. A failure after TLS readiness ends the
channel and cannot start another attempt. The [loopback tests](../Tests/DaylightHostingTests/PortConflictTests.swift)
verify this ordering with both ends of a live stream. Test diagnostics
can report the phase and numeric socket or TLS error without addresses,
credentials or clipboard contents.

The same boundary applies to [interrupted resume requests](../Tests/DaylightHostingTests/InterruptedResumeTests.swift).
When both socket attempts fail before submission, the original desktop,
input and sharing remain live. Once the host accepts a resume it releases the old
input and sharing grants. A client that loses the reply cannot infer
whether the host committed the change. It never replays the request.
The host starts a 20-second deadline for RTSP PLAY on acceptance.
A successful write leaves that deadline in force. A new launch needs
a fresh decision even on the same pairing.

## Optional network discovery

The internal LAN start API takes an explicit advertising choice. It
defaults off. The system [Bonjour adapter](../Sources/DaylightHosting/HostDiscovery.swift)
requires a selected LAN interface. It registers `_nvstream._tcp` in
`local.` on that interface only, with the Mac’s computer name and the
bound HTTP port. The name must fit in 63 UTF-8 bytes. Name conflicts
fail startup. The system provides the local hostname. No custom TXT
data, client IDs, ticket or key material is published.

Advertising reveals the service to other devices on the same network.
The source-address check and pairing still apply to connections. All
startup listeners must be ready and Rust must have its metadata before the
registration starts. The call waits up to five seconds for confirmation.
A refusal, timeout, cancellation or later loss ends the host run.
Stopping withdraws the record before closing the ports. Tests inject an
in-memory registrar and keep system advertising off.

Discovery supplies a name, never proof of identity. Every `/serverinfo`
reply carries `DaylightHostVersion=1`, so a device that hasn’t paired can
show the steps for a Daylight host rather than for Sunshine. Hosts up to
1.3.0 send it only once paired. Any computer can send it, so before
pairing it chooses wording and nothing else. After verifying the
certificate, UUID, HTTPS port and pairing, the client compares `LocalIP`
with the address of that TLS connection. A `.local` name must lead to
a private IPv4 address. An explicit numeric address must match exactly,
including for the private loopback fixtures. The client uses that address
for the remaining requests, encrypted RTSP, media and sharing for this
launch. A changed address or an unencrypted stream URL aborts startup.
Existing Sunshine hosts without the marker keep their original endpoint.

## Host identity and trust

The host can use a dedicated identity store. A run without one uses fresh
credentials and forgets paired clients on stop. A configured store saves
the Mac UUID, host credentials and at most 32 unique paired leaf
certificates with their independent permissions in one bounded, versioned
record. PINs, session keys and sharing tickets stay transient. A matching final TLS proof
must be saved before the server confirms pairing. An invalid or locked
store prevents listener startup. A failed revocation write ends hosting
immediately and is retried before the same runtime can listen again.
This pending retry is in memory. A failed write must be reported and
resolved before quitting to guarantee the change survives a process exit.

The Mac app uses the default local Keychain service `app.daylight.mac.host`,
separate from outgoing Sunshine pairings. The local build has no provisioned
access group. macOS can ask for access after a rebuild. A denial stops startup
without changing the identity. Opening Paired Devices while stopped never
creates an identity. Real Keychain access still needs a test with the app.
Loopback tests inject a memory store with generated certificates and
exercise restart, contention, failed writes and revocation.

The version 2 record binds each permission set to the full certificate.
Version 1 records remain readable. Reading alone never rewrites a record.
Before opening any listener the app requires one review for pairings
that have no saved decision. Connections for these devices start disabled.
Saving replaces the existing Keychain item atomically. Earlier builds that
only support version 1 cannot read the updated record. If saving fails,
hosting stays off. Resolve Keychain access, reopen Paired Devices in the
current build, review the previous settings and retry. Keep the existing
identity so paired clients can still recognise the host.

### Pairing with a local operator

After parsing a complete initial certificate request, the host can wait
up to 90 seconds for one local decision. The ordinary five-second deadline
still covers incomplete requests. While a decision is pending the host can
answer other requests. The prompt data consists of a one-time local ID
and a certificate fingerprint. It contains no PIN. A competing request
cannot take its place. Disconnect, decline, expiry, stop or a failed
certificate reply clear the pending state. The client must still complete
the normal PIN challenge and prove certificate possession over TLS. The
host exposes its own paired certificate list for selecting a controller.
The protocol tests simulate both decisions. A separate native test renders
the actual sheets while the client performs this exchange on loopback.

### Host controls

Once an authenticated stream's media source starts, its sender holds a
macOS user-initiated activity to keep App Nap from delaying the media
timers when the window is covered. This applies to direct and GameStream
sessions, including the generated benchmark. The activity survives a
display switch and ends with the stream, even on cancellation or failure.
Listening and pairing hold no activity. Normal display and system sleep
remain enabled.

The app delegate owns a single [host model](../Sources/DaylightHosting/HostPanelModel.swift).
The [panel](../Sources/DaylightHosting/HostPanel.swift) enumerates displays
and active private LANs while visible. With one display, the Mac selects it
automatically and skips preview capture. With multiple displays, select
the thumbnail of the screen to share first. With existing Screen Recording
permission, Daylight refreshes the small local previews on return to the
app and when the display configuration changes. It excludes its own
windows and keeps the images in memory only while the picker is visible.
Numbered choices work without permission or if capture fails. With no
displays, the panel explains why hosting is unavailable. Editing the allowed IP or opening
the panel never starts a listener. Starting requests screen access,
opens the Keychain identity and binds the chosen route. Startup can be
cancelled while the Keychain is waiting. Discovery is opt-in for the run.

The control queue returns an activity update every 250 ms while hosting.
Each operator action invalidates older pending reads. The local pairing ID
links the PIN decision to the final TLS proof and saved certificate. The UI
shows the first eight hexadecimal digits of its SHA-256 fingerprint as a
device label. Only the full certificate can authorise a stream.

**Pair & Allow** saves the initial rights after the final PIN proof. New
devices start with all seven switches on. **Pair Only** saves a blocked
device with its other preferences intact. Pairing the same certificate
again preserves existing restrictions. **Paired Devices** can edit the
rights of multiple clients in a single save, even while hosting is off.
Saving changes for the current controller ends its session immediately.
An older button action cannot cancel a different session because each
launch gets a new local UUID. macOS permissions are checked separately.
Clipboard and file controls reflect the permissions negotiated
with the connected peer. Both Macs display transfers and allow cancellation.
The client joins automatically and shows the result in **Clipboard & Files**.
**Stop Sharing** invalidates the ticket and channel. **End Session** also
stops the media and input. Both keep pairing and the listener intact.

## Moonlight compatibility

1. Use a stable, random host UUID and a Keychain-backed host identity.
   Advertise `_nvstream._tcp` only on selected LAN interfaces. HTTP
   `/serverinfo` exposes limited metadata. Use the GameStream pairing
   exchange with explicit local PIN approval, expiry, rate limits and
   certificate verification. Persist trust only on success. Require an
   authenticated paired certificate for application and session requests.
2. Offer one application named `Desktop`. Support secure launch, resume
   and cancel for its owner. Reject a second controller. Use the state
   strings and fields parsed by [Daylight's client](../Sources/DaylightPairing/SunshineSessionClient.swift).
   Negotiate RTSP and the media, control, input and recovery channels with
   real Moonlight clients. Fail closed on unsupported security modes.
3. Prove a synthetic H.264 SDR stream first. Then feed ScreenCaptureKit
   pixel buffers directly into low-latency VideoToolbox hardware encoding.
   Add stereo Opus, keyboard and pointer via Core Graphics. Gate each native
   facility on its own macOS permissions. Add HEVC and 4K after measuring
   queue depth, dropped frames and capture-to-send latency. Advertise only
   modes that have passed negotiation and hardware checks.

No Sunshine installation, game launcher, WAN forwarding or web admin
interface is required. The embedded host is original code based on protocol
observations and interoperability tests. It shares Daylight’s [GPLv3 licence](../LICENSE).
The [dependency list](../Scripts/dependencies.md) describes the native and
Rust libraries and how the build collects their notices.

### Current loopback stream

The [client integration test](../Tests/DaylightHostingTests/LoopbackStreamTests.swift)
pairs with an in-process host on ephemeral loopback ports. Network.framework
handles HTTP and mutual TLS. A successful launch installs the session in
Rust, then passes the validated mode and key material to a single Mac
transport. The client negotiates encrypted RTSP before the host starts
the live encoder. Only a valid encrypted control start and the corresponding
UDP probes enable media transmission.

While [RTSP setup](../Sources/DaylightHosting/RTSPListener.swift) is in
progress, a failed reply releases the pending desktop only if the same
handshake is still waiting for the same next step. An authenticated
request that consumes a sequence and then fails validation also ends
setup. Empty probes, framing errors and records that fail authentication
cannot cancel another controller's launch. Once PLAY succeeds the media
transport owns the start and inactivity deadlines. A known failure to
write the PLAY reply releases the reservation unless the controller
has already started authenticated media control. When the host sees a
successful write but no media start, the ten-second media deadline
still applies. Neither case can open capture, accept input or grant
sharing without the corresponding authenticated startup steps.

The host accepts either a synthetic source or an explicitly selected
display. Rust packetises Annex B H.264 or HEVC into GameStream RTP. The Mac
transport encrypts video and stereo Opus, and uses the same pinned ENet
library as the client with its own server instance. Missing frames can
trigger a fresh keyframe request. Resume replaces the transport and its counters. Disconnect, failed
startup, inactivity or stop retire the transport. A fresh launch key is
required each time.

When the host ends an authenticated stream, it flushes a single encrypted
GameStream termination message over the existing ENet control channel.
The controller can distinguish a host closure after a picture from a
failure before any picture arrived. The host never waits for an
acknowledgement or sends a plaintext fallback. If the controller has
already disconnected, there is no recipient. A lost datagram or physical
link failure still relies on the controller's own timeout. Closing only
the sharing connection leaves the desktop running.

### Video negotiation

H.264 remains the default. Enabling HEVC on an explicit host start runs
a [hardware check](../Sources/DaylightHosting/HEVCOffer.swift) before
opening listeners. It encodes one synthetic 4K picture, waits up to two
seconds for output and retains only a bounded video parameter set (VPS).
If this fails, the host continues with H.264. Stop, sleep and cancellation
invalidate the pending run. No display is accessed during this check.

For a successful probe Rust adds HEVC Main to the codec mask for this run.
The encrypted RTSP description uses the VPS prefix as the GameStream
capability marker. The controller selects one profile in ANNOUNCE. The
host rejects unsupported formats, HEVC without a matching offer and
client declaration, HDR and 4:4:4. A controller can still choose H.264.
PLAY passes the same validated parameters to the encoder and packetiser.
If live encoder setup fails, the stream ends and a fresh launch is needed.

The [hardware encoder](../Sources/DaylightHosting/HostVideoEncoder.swift)
produces HEVC Main, 8-bit SDR. It requests no frame reordering,
zero frame delay and closed GOPs. Each HEVC IDR starts with ordered VPS,
SPS and PPS units. The encoder requires hardware acceleration and rejects
malformed or multilayer headers. The [Rust packetiser](../Rust/daylight-host/src/video.rs)
accepts one fixed bitstream format for its lifetime. Format 0 selects
H.264 and format 1 selects HEVC. It checks that the required headers fit
in the first data packet before emitting anything. Both formats use the
same parity and packet boundaries. Tests check the codec delivered to
Daylight’s decoder, including when either peer requires H.264.

### Video presentation timing

The host starts the video clock at the first ready surface. It counts
all elapsed frame intervals when Dispatch combines timer events or the
encoder is full. The next submission uses the newest surface once.
RTP timestamps follow elapsed intervals at 90 kHz. Rust assigns
consecutive picture numbers independently so a missed encoding
opportunity does not tell the receiver that a transmitted frame was lost.

Each stream has a serial video worker inside Daylight. It reads a surface
and submits it to VideoToolbox. Only one such job can run at a time.
Ticks arriving in the meantime replace the requested timestamp without
queuing surfaces. The encoder separately limits pending pictures to three.
The media queue retains control of the network, audio, input and deadlines.
It checks surface availability without requesting another frame. Input
starts only after a complete keyframe using the dimensions verified by
the encoder. Teardown retires the encoder and packetizer even if a
surface read is still pending. A late read cannot transmit a picture.
The [blocked video test](../Tests/DaylightHostingTests/DelayedVideoTests.swift)
exercises both resuming and revoking that stream while audio and input
continue.

The [timing test](../Tests/DaylightHostingTests/LoopbackTiming.swift)
pauses the media sender for 250 ms. It checks the timestamp gap and
picture numbers in the real client decoder callback. The motion tests
compare the elapsed RTP time with the interval between the first and last
client submissions. Variable encode, delivery and decode delays affect
the endpoints of this measurement. The probe also measures the first
decoder submission and identifies a refresh request and the next accepted
keyframe. A test rejects one compressed picture after playback starts
and checks that decoding resumes over the same connection.

The Daylight decoder allows three pending pictures. During a cold start,
the first batch shares a 16 ms deadline starting with the first submission
to VideoToolbox after configuration. If all three slots are occupied,
only the decoder thread can wait for a completion until this deadline.
The wait ends permanently for this configuration when the queue drains
or the deadline passes. Decode errors and sustained overload still request
a keyframe. The network and display threads never wait on that gate.

### Measuring moving pictures

The [motion fixture](../Tests/DaylightHostingTests/MotionFixture.swift)
draws a scrolling panel and complementary rows of sequence bits into a
bounded pool of synthetic surfaces. It timestamps each ready picture on
the host, then reads the bits from the decoded surface with Core Image.
The one-millisecond polling interval and scheduling delay contribute to
the measured latency. Display capture, rendering and physical networks
are outside this interval. Source sequence gaps before decoder submission
are counted separately from submissions the observer missed. The fixture
also records the client's recovery counters and the peak thermal state.

The normal suite samples both resolutions briefly. For 30 seconds each
at 1440p and 4K, run the release test on an idle Apple silicon Mac.

```sh
DAYLIGHT_HOST_VIDEO_LOAD_TEST=1 swift test -c release \
  --scratch-path .build/daylight-host-swift \
  --filter 'LoopbackStreamTests/test(HEVC)?MotionThroughEncryptedDesktopStream'
```

To compare cold starts, run each codec in a fresh test process and repeat
with `DAYLIGHT_HOST_4K_FIRST=1` to reverse the resolution order. The first
submission includes setting up the client decoder. Subsequent streams
share the same process and can have lower setup costs.

The extended run stops on serious thermal pressure or a stalled stream.
These measurements cover low-complexity motion on one Mac. Qualification
still requires moving desktop content, separate devices and longer runs.

The [desktop text regression](../Tests/DaylightHostingTests/DesktopTextTests.swift)
adds six rows of 11–16 pixel monospaced text to the stationary part of
the moving image. It renders identical crops from the input and decoded
surfaces. Horizontal changes of at least 96 grayscale levels count as
strong edges. More than 95% must retain their polarity and at least half
their original contrast. An intentionally downsampled control must retain
less than 75%. This checks one-to-one detail at the decoder. It does not
measure chroma, capture scaling, display rendering or perceived legibility.

The [SDR color test](../Tests/DaylightHostingTests/DesktopColorTests.swift)
checks the path through the client's Metal presenter into an offscreen
sRGB texture. The source draws six neutral and six colored patches into
moving video-range NV12 at 1440p and 4K. An explicitly tagged Rec. 709
reference checks that video black and white reach the sRGB endpoints.
Rendering the same values with a Rec. 601 matrix must change a channel
by more than 12 levels so a matrix error cannot pass unnoticed.

For both H.264 and HEVC the test verifies the decoded Rec. 709 matrix,
primaries and transfer function. With sharpening off and at maximum,
each channel's mean over the central 8 × 8 pixels of a patch must be
within eight levels of the reference on a 0–255 scale. The test covers
flat colors at native resolution. It leaves fine chroma detail, real
display capture, monitor calibration and HDR outside the measurement.

To isolate compression from the rest of the stream, the [paced encoder
test](../Tests/DaylightHostingTests/EncoderTiming.swift) feeds the same
4K motion fixture to each hardware encoder at 60 Hz. It checks ordered
timestamps against the submitted pictures. It reports median and p95
times for drawing, the synchronous submission call, and delivery from
the ready surface to the encoded output callback. Delivery can precede
the return of the call. Skipped clock ticks, backpressure and missing
outputs are counted separately. For ten seconds per codec, run

```sh
DAYLIGHT_HOST_VIDEO_LOAD_TEST=1 swift test -c release \
  --scratch-path .build/daylight-host-swift \
  --filter HostVideoEncoderTests/testPaced4KEncoderOutputKeepsSourceTimestamps
```

### Video packet loss

The negotiated profile requires video recovery and two or more parity
packets. The encoder gets 80% of the requested bitrate to leave room for
recovery traffic. Rust arranges each video frame in up to four blocks,
each with up to 212 data packets plus 20% parity rounded up, with at least
two parity packets. The existing pinned nanors library operates on the
complete clear packets, including zero padding on a short final packet.
Every data and parity packet is then encrypted separately. The host
reuses one bounded buffer and never reuses a sequence number on retry.

Frames requiring more than 848 data packets use the client's data-only
layout. Above 4,092 data packets the packetizer requests a fresh keyframe.
These limits need measurement with high-motion 4K content. The
[loss test](../Tests/DaylightHostingTests/LoopbackStreamTests.swift)
discards the first encrypted datagram of every synthetic picture and
checks decoded pictures and the client’s parity counters. A second test
drops a whole picture including every parity packet after the stream is
running. The sender sees local success. For H.264 and HEVC the client
must receive a new random-access picture with all parameter sets and
decode ten more pictures within three seconds without reconnecting.
The local failure test delivers one datagram, reports a failed send
partway through the picture and rejects the next two attempts. The Rust
packetiser must retire the interrupted block and wait for a keyframe.
To repeat both kinds of interruption on the same connection after
eleven seconds of successful sends, use the extended tests.

```sh
DAYLIGHT_HOST_VIDEO_LOAD_TEST=1 swift test -c release \
  --scratch-path .build/daylight-host-swift \
  --filter 'LoopbackStreamTests/testClientRecoversAfter(TemporaryVideoSendFailures|LosingAnEntirePictureIncludingParity)'
```

Sustained loss on an actual LAN still needs measurement.

### Local authorization

For each launch or resume the [control queue](../Sources/DaylightHosting/HostRuntime.swift)
checks the authenticated controller's certificate against the current
saved settings. A blocked controller receives a 403. A second controller
cannot replace the current one. The operator chooses a starting display.
[HostDisplays](../Sources/DaylightHosting/HostDisplays.swift) fixes the set
of available screens when hosting starts. Each direct session can switch
among them. Unplugging a screen removes it from that set until hosting
restarts. A lost active screen ends sharing. The desktop factory uses the
saved input and audio switches and scopes the four sharing directions to
this stream. The launch reply tells
verified Daylight clients whether to capture local input via `DaylightInput`.
The host enforces the same limit even when a client ignores the hint.
The isolated media tests can still use explicit one-shot grants. That
path is disabled for every run using saved permissions.

The Swift adapter tears down a cancelled desktop only when Rust moves
from in session to available. An anonymous request, a cancellation from
another controller or a delayed request after disconnect cannot clear
another controller's rights. A successful owner cancellation retires
input and sharing but preserves the saved settings.

Each accepted launch or resume owns a [control reply](../Sources/DaylightHosting/HostRequestListener.swift).
Until the first authenticated OPTIONS, a failed HTTP reply or five-second
exchange timeout releases the pending media sockets and Rust session.
The next connection consults the saved settings again. Once the
controller advances to RTSP, a delayed HTTP error cannot interrupt it.
The [delivery tests](../Tests/DaylightHostingTests/StreamReplyTests.swift)
exercise this boundary after OPTIONS and ANNOUNCE. The 20-second PLAY
deadline still runs from acceptance, independent of progress or delayed
write callbacks.

### Selected display and system audio

After the encrypted control start and both UDP probes, the Mac adapter
preflights Screen Recording and looks up only the selected display ID.
The capture filter excludes Daylight’s process, including new approval
windows. A remote input source tags its events so the local AppKit monitor
can discard remote actions aimed at Daylight. While a sheet is open the
media queue pauses input and releases held keys and drags. These controls
do not isolate other apps on the Mac. Only grant input to a trusted device.
A missing display, denied permission, blanked screen, capture failure or
ten seconds without the first picture ends the session. Another monitor
is never selected automatically mid-session. The optional direct display
messages allow an explicit switch from iPhone or iPad. ScreenCaptureKit
retains the aspect ratio and captures the cursor unless the client renders
it locally. It supplies video-range NV12 SDR
surfaces directly to VideoToolbox. The media clock pulls the latest
surface, including on a static desktop. Shutdown rejects late callbacks.

The [startup tests](../Tests/DaylightHostingTests/LoopbackStartup.swift)
hold the native capture completion while valid video and audio samples
arrive. No samples leave the host and no input device or sharing ticket
is available before startup succeeds. Client disconnect, capture failure
and the ten-second deadline each stop the capture once and clear both
queues. The tests deliver old callbacks while the next authorized stream
is sharing text and files in both directions.

The authenticated start arms two independent ten-second deadlines.
Valid controller messages renew control liveness during capture startup
and playback. They cannot extend startup or submit input before
the first complete keyframe. Sending every datagram of a picture
successfully renews the video deadline only. The first keyframe never
resets the age of the last controller message. Either expiry ends
capture, releases input and closes both sharing directions. Pairing
survives, but another launch requires fresh local authorization. This
bounds stalls with no local video output. It cannot distinguish a repeated
surface from an idle desktop or confirm presentation on the receiver.

The [control silence test](../Tests/DaylightHostingTests/LoopbackStartup.swift)
holds capture, then stops forwarding encrypted controller records while
still servicing ENet and UDP. It releases capture two seconds later.
Video, clipboard and file transfers cannot keep the session alive after
ten seconds of silence. The recording device sees no key pressed during
setup or through the interruption.

Audio is an independent grant. ScreenCaptureKit excludes Daylight’s audio
and never requests the microphone. The adapter bounds stereo PCM buffering
at 60 ms, dropping oldest samples on overflow and padding underflow with
silence. The Opus encoder uses 48 kHz stereo and 192 kbps constant bitrate
for fixed-size 5 or 10 ms packets. The GameStream timestamp advances in
milliseconds. The host sends silence without an audio grant.

A delayed media poll can cover several audio intervals. The host encodes
each elapsed interval up to 30 ms per poll, the spare capacity allowed
before the client playback queue trims old audio. The limit is six 5 ms
packets or three 10 ms packets. Every packet retains its own sequence,
timestamp, encryption and parity position. A longer pause can still cause
audible loss. The host never tries to replay an unlimited backlog.

Motion tests also time stereo delivery in memory after the client’s
initial audio resynchronisation. They compare elapsed time between full
480-frame reads with the amount of decoded audio and record the longest
gap. This measures the arrival of decoded samples. The physical output
device and its render clock are outside the test.

### Audio packet loss

The [Rust audio packetizer](../Rust/daylight-host/src/audio.rs) groups
four consecutive encrypted Opus payloads with the same source identifier
and duration. Each audio packet goes out immediately. After the fourth,
the host sends two repair packets using the GameStream audio matrix in
the existing nanors adapter. The parity covers the encrypted payload only.
The receiver can rebuild the original RTP headers from the block sequence,
timestamp and source. Repair packets do not advance the audio clock.

Tests check 5 and 10 ms packets, exact parity bytes, counter wraparound,
invalid sizes and inconsistent timestamps. The live loopback test drops
both middle audio packets in every group of four. It checks recovery and
invalid packet counts in the real Moonlight client audio queue.

The [stereo integration tests](../Tests/DaylightHostingTests/LoopbackAudio.swift)
feed synthetic Core Media samples to the capture adapter. They check two
distinct tones, swap channels between planar and interleaved layouts and
wait for silence after the source stops. The tests repeat the checks
with two lost data packets per block while video continues. The actual
client decoder writes to a bounded memory buffer. These tests never send
tones to an audio device. A listening test with actual system audio
remains open.

### Host input

A control message must first pass authentication and the replay window.
Only after the encrypted stream startup does the host pass input payloads
to the [Rust parser](../Rust/daylight-host/src/input.rs). It accepts key
transitions, absolute and relative motion, five mouse buttons, both
scroll axes and typed text. Unsupported controllers and malformed messages cannot create
events. The host creates an input device only for controllers with input
enabled. The media queue owns the device and
releases held input on every teardown, including resume and sleep.
Only the first successfully sent keyframe enables the input device and
sharing. The Mac device preflights event posting and checks display bounds
and permission on each event. The media clock also rechecks these every
250 ms while input is enabled. A detected change permanently retires the
device for this stream, even if the controller is idle. The host releases
held keys and buttons if it still has posting permission. Otherwise it
clears local state without posting. Video can continue independently.
Movement uses the aspect-fit image and
ignores clicks in the bars. The client integration test uses a recording
device. The [Mac adapter test](../Tests/DaylightHostingTests/LiveMacInput.swift)
also routes synthetic AppKit input through the client, encrypted control,
Rust parser and Mac adapter. It records Core Graphics values in memory,
without posting events to the desktop. It checks separate client and
host aspect fitting, a display with a negative origin, a held drag and
key release after disconnect and revocation. Keyboard input on a real
display affects the system’s focused app.
Selecting one display does not isolate system audio or keyboard focus.

A phone sends characters rather than key positions. A text payload uses
GameStream’s UTF-8 text type, `0x17`, and carries up to 248 bytes. The
parser refuses control characters and AppKit’s function-key codes, so
Return, Tab, Escape and arrows must be sent as keys. The Mac types each
character as itself, whatever layout is selected. It names the key that
types the character in the [selected layout](../Sources/DaylightHosting/KeyboardLayout.swift),
if there is one, for apps that read key codes. While a modifier is held, a
character stands for its key instead, so C with Command is Copy on every
layout. Letters ignore their case there, because a phone capitalizes by
itself. A character without a key presses nothing. No release has shipped
the [direct connection](direct-connections.md) without text, so its version
stays 1. Earlier hosts ignore text on a LAN stream.

## Two independent sharing features

Daylight peers negotiate a versioned extension after authentication. Use a
separate encrypted, mutually authenticated channel bound to the **same
paired identity and live stream** with a fresh single-use session binding.
No discovery packet, URL or log carries secrets. Do not put private messages
in GameStream input, simulate typing, or fall back to SSH for this extension.
Ordinary Moonlight clients can stream without joining this extension.
Existing connections to Sunshine on Linux keep their current behaviour.

A paired client requests a ticket from `/daylight-share` over the pinned
control channel. The client rechecks the verified numeric endpoint from
the launch against the paired host and the connection that delivered the
ticket. Neither an anonymous lookup nor an extra hostname in the ticket
can redirect the connection. Only the owner of the active, authenticated
stream can obtain a ticket. A new ticket invalidates the previous one. The
separate TLS 1.3 connection requires both peer certificates, the ALPN
identifier `daylight-sharing/1` and the 32-byte random ticket within ten
seconds. The first message carries version, local grants and ticket. The
response carries version and host grants. Each message on this connection
has a four-byte big-endian length capped at 65,558 bytes. Only one successful
binding is allowed per stream.

The [client](../Sources/DaylightPairing/SunshineSessionClient.swift)
generates a fresh GameStream request UUID for every launch and resume.
It keeps that UUID, the host ID and the verified endpoint together for
sharing. The ticket query carries `version=1` and `launch` with the
32 hexadecimal digits sent as `uuid` on the launch or resume. The
[host](../Sources/DaylightHosting/SharingGate.swift) matches this value
before opening or replacing a listener. The client requires an identical
`launch` field in the ticket reply. The UUID correlates requests only.
The certificate, local decision, live stream and single-use ticket are
still required. No media key or ticket goes into this query.

Mac clients include the optional field `destination=macDownloads` on the
authenticated ticket request. The host binds this folder hint to that
ticket alone. Missing and unknown values leave the destination unspecified.
The hint only helps the sender locate a completed transfer and never selects
a path or changes permissions. [Direct desktops](direct-connections.md#file-destination)
carry an equivalent hint on their own control stream.

For example, a controller can resume while an old request is still
waiting for HTTPS. Even though the certificate and address are unchanged,
the old request cannot replace the new invitation or use its grants.
The [loopback tests](../Tests/DaylightHostingTests/SharingRequestTests.swift)
cover both resume and disconnect followed by a new launch. Controllers
that omit the request UUID can still stream. A missing or mismatched
launch reference disables the optional sharing exchange with older
development builds. Ordinary Sunshine sessions keep their existing wire
format and never request this extension.

The host opens the extension listener only for a verified request from
the active controller after the first picture and a local sharing grant.
The HTTPS reply waits for that port to be ready. A failure to create the
listener leaves the desktop running and the owner may request a fresh
ticket. Expiry, replacement, failed reply or teardown closes the port.
On a successful binding the host keeps the authenticated connection and
closes the listener and all other pending connections. Unexpected loss of
a required listener still stops the host.

For both clipboard and files, local send requires peer receive, and local
receive requires peer send. The host uses this device's saved directions.
The Daylight client requests all four directions for the authenticated
desktop and uses only the subset the host grants. Revoke immediately on either end,
invalidate pending work and require fresh grants on reconnect. The local
adapter must check the live session again before each asynchronous side
effect. Separate control and bulk queues so a file cannot stall input,
video or paste. Bound frame lengths before allocating. Close the extension
on malformed framing without taking down the desktop.

The five-second deadline after TLS admission covers the client hello
and the host grant reply together. Rust spends the authorization when
the binding succeeds. The host exposes the session only after the grant
reply finishes writing. That keeps its single write slot free for the
first copy or file offer. The client may receive the grant sooner. Its
first message waits on the ordered connection until the host starts
reading. A failed or stalled reply closes the channel. A late completion
cannot publish a previous binding after a desktop resume.

Cancelling the client's connection attempt closes the pending pipe
and returns cancellation to the caller. Before ticket submission the
original invitation is still usable until its expiry. After binding,
cancellation cannot restore the approval. The client never retries
a submitted ticket.

If the client drops the channel or the host ends
sharing, both endpoints discard unfinished files and block outstanding
clipboard decisions. The host removes the closed session handle. The
paired identity, media and input remain active. Getting another ticket
requires a fresh authorized launch or resume.

### Invitations from the Mac app

The app's `PreparedStream` retains a way to request an invitation only
when the verified peer supports Daylight sharing. It captures the pairing
client, host ID, numeric endpoint and launch ID. The stream URL and input
key material stay in the startup closure. An ordinary Sunshine connection
does not offer a native invitation.

[ClientSharing](../Sources/DaylightHosting/ClientSharing.swift) starts once
per verified Daylight desktop. It waits up to eight seconds for a picture
before calling `SessionModel.sharingInvitation()`. Only one request can be
outstanding and its launch must still be current when it returns. Before
ticket submission a transient failure offers **Try Again**. Denial or loss
of an established channel leaves the desktop running. Changing users or
sleeping the display ends sharing. Disconnect and quit cancel the join,
stop clipboard observation and drain file cleanup before another desktop
can start. A stopped channel stays off until reconnect.

`ApplicationSessionTests` drives pairing, startup, the invitation and
shutdown through the Mac app's session model. It uses an offscreen decoder,
in-memory audio, recorded input, private pasteboards and temporary files.
It exercises both the low-level ticket lifecycle and the automatic app
path with full, one-way and disabled sharing.

### Reconnecting on the same pairing

The [app tests](../Tests/DaylightHostingTests/ApplicationSessionTests.swift)
reconnect without a prompt after stopping sharing, edit a live client's
rights, and check view-only input, limited sharing and disabled sharing.
The [saved access tests](../Tests/DaylightHostingTests/SavedAccessTests.swift)
cover two clients at the same IP and reconnection after restarting the host.

The separate one-shot media test keeps the host and certificate pair alive. Each cycle
first verifies that launch without a fresh local grant is denied. It
then starts a new authorized desktop, alternates H.264 and HEVC, exercises
recorded input, copies text in both directions and transfers a file. The
client stops media while its sharing connection stays open. The host must
release input and close sharing at both ends before the next launch.

The usual four cycles cover empty, one-byte, 512 KiB and 512 KiB plus one
byte files. Run 32 consecutive cycles with the same checks using

```sh
DAYLIGHT_HOST_RECONNECT_TEST=1 swift test -c release \
  --scratch-path .build/daylight-host-swift \
  --filter LoopbackStreamTests/testReconnectClosesSharingAndRequiresNewGrantsOnEachStream
```

### Clipboard

Both endpoints run the same [sharing model](../Sources/DaylightHosting/HostSharingModel.swift).
For a permitted sender, record the change count at attachment and check it
every 100 ms. Send only new plain UTF-8 text up to 32 KiB. Preserve newlines
and Unicode. Mark incoming writes with an anonymous pasteboard type so
another Daylight connection on this Mac cannot relay them. Track a per-sender
sequence for the session and suppress reflection of remote pasteboard writes.
Never log contents or poll the clipboard while disabled. The Mac adapter
uses pasteboard change counts, rejects sensitive types and ignores its
own writes. A future iOS adapter must honour platform paste permissions.
A file URL on the clipboard grants no file access.

An app can promise text and supply it only when another app reads it.
The [Mac adapter](../Sources/DaylightClipboard/SharingPasteboard.swift)
records the selected pasteboard name and change count, checks the
types and asks for the string on a worker. It checks for sensitive
types again on return because an owner can add a concealed type without
changing the count. A selection containing a file URL or a concealed
item is excluded in full.

Each endpoint permits one outstanding provider read. Another send
reports busy before requesting any text. Cancellation, a changed
selection or lost permission prevents the late result from entering the
channel. A provider already servicing a request can still take time to
return. The [loopback tests](../Tests/DaylightHostingTests/DelayedClipboardTests.swift)
hold this read during video, recorded input, file transfers, an opposite
copy and revocation. A cancelled read can retry the same selection.

Each received text event carries a distinct local delivery object. The
session keeps a weak reference to the latest one and requires it when
the main actor applies an approved write. This keeps text out of session
history. A successful write consumes that delivery. An explicit retry
after a local pasteboard change must supply the new change count. If a
new message arrives, the older action expires. For example, copying the
same word twice creates two deliveries. Only the second can still be
applied, even across a resume with the same controller and sequence.

### File transfer

Both peers may offer a single named file in either direction using the local
file picker. Send just a display name and length before acceptance. An enabled
receiver automatically reserves capacity in `~/Downloads/Daylight`. Open the
directory without following symlinks, require private permissions and local
ownership, and decline the offer if those checks fail. The peer cannot
choose a path, enumerate a directory or request an arbitrary local file.
Enforce a size cap, bounded chunks, ordered offsets and end-to-end SHA-256.
Cancel on truncation, overflow, digest mismatch, timeout, revocation or
disconnect. Limit concurrency and give clipboard traffic priority.

The local transfer ID combines the session, direction and sender's
sequence. Only the sequence crosses the wire. For example, two peers
can offer file 1 at the same time. The receiving Mac can accept only its
incoming offer. The outgoing transfer and an earlier session's file 1
cannot authorize that destination. Cancellation derives the direction
from the same local ID.

The Mac adapter reads only explicitly selected regular files and refuses
symlink traversal. A receiver reserves storage in a private staging file
beside its chosen destination. After verification and flush, it rechecks
the grant and publishes atomically without overwrite. Unfinished files
are removed on failure. The receiver never auto-opens an item. It reports
completion only after committing the file. Directory sync and implicit file
access are out of scope.

If the selected source changes before acceptance, both peers receive
cancellation. The sender can offer the current version again. Automatic
downloads use a numbered name on collision, even when another file appears
during transfer. A caller that explicitly specifies an exact destination
gets a cancellation on collision. Both paths preserve the existing file.

The watchdog checks every five seconds. After
60 seconds without progress it cancels the affected transfer, including
an unanswered offer. A newer transfer going the other way and clipboard
remain available. If a TLS write itself stalls or cancellation cannot be
sent, the sharing channel closes. The desktop continues independently.

Revocation invalidates the incoming offer on the control queue. It never
waits for a reservation, a staged write or a flush to finish before
stopping the stream and releasing input. A worker checks cancellation
between chunks. If a filesystem operation is already in progress, its
private staging entry can remain until that operation returns. Cleanup
runs on the same serial worker. A late reservation cannot accept an offer
and a late flush cannot authorize publication. For a cancelled transfer
on a live channel, the sender can learn of cancellation immediately. The
receiver signals local cancellation after its worker finishes cleanup.
The final grant check and atomic publication still run together on the
control queue.

The [live sharing tests](../Tests/DaylightHostingTests/LiveSharingTests.swift)
also send sleep, display sleep and user switch notifications through a
private notification center. Each test signals wake or return while an
incoming file operation is still blocked. Input and sharing are already
disabled when the notification handlers return. Releasing the worker
removes the staged file. The host stays stopped. These tests cover
notification handling without suspending macOS or changing users.

### Quitting with an unfinished file

The [host runtime](../Sources/DaylightHosting/HostRuntime.swift) tracks
cleanup of private incoming files across sharing channels and host
restarts. Closing a session registers its outstanding reservation or
cancelled destination before returning. A normal app quit shuts down
listeners, media, sharing and input immediately. If file cleanup is
pending, the [app delegate](../Sources/Daylight/DaylightApp.swift)
defers its reply to AppKit until the workers have finished and any
outbound session has disconnected. The main thread stays responsive
during that wait. An idle host with no pending work adds no delay.

The [quit tests](../Tests/DaylightHostingTests/QuitSharingTests.swift)
pause a reservation, a write after sharing closes and a final flush
from a previous host run. They exercise the delegate's reply in memory.
A stalled disk can delay normal quit. Forced termination, a crash or
a filesystem refusing deletion can still leave a private partial file.
Daylight does not scan user directories on startup.

The [socket lifetime tests](../Tests/DaylightHostingTests/HostShutdownTests.swift)
call the app delegate's quit decision before PLAY, with a pending sharing
ticket and with both sharing directions active. They check that this test
process releases its three media sockets and that the HTTP, HTTPS, RTSP
and sharing ports can be bound again on loopback. The sharing port must
also become reusable once the invitation is consumed, while text and
files still flow over the accepted connection. The checks keep the
controller running so its own teardown cannot mask host cleanup.

### Reusing a destination after resume

A [live resume](../Tests/DaylightHostingTests/ResumeSharingTests.swift)
can start fresh transfers while the old storage workers finish. The
receiver must select each destination again. Even when both peers pick
the same paths, an old flush cannot replace a new file or recreate a
file that the user has since moved.

## Verification boundaries

Use deterministic Rust tests with synthetic identities, text and file
bytes. Exercise both directions, denial, partial failure and stale work.
Run Swift tests against the actual static archive, including the existing
client parsers and app shutdown. Use loopback fixtures before opening a
LAN listener. Require separate real-device runs for pairing, capture,
latency, input release, pasteboard and filesystem permissions. Keep all
diagnostics free of keys, PINs, text, names, paths and file contents.

The [live sharing tests](../Tests/DaylightHostingTests/LiveSharingTests.swift)
pair the actual Daylight client and in-process host. To send 64 MiB each
way while they stream synthetic 4K motion in H.264 and HEVC, run

```sh
DAYLIGHT_HOST_LOAD_TEST=1 swift test -c release \
  --scratch-path .build/daylight-host-swift \
  --filter 'LiveSharingTests/testTwoWayClipboardAndFilesWith4K'
```

Samples count only when both temporary files are partially written
before and after a recorded input event and two clipboard updates.
The test checks that video and decoded stereo advance in that interval
and verifies both received files byte for byte. Audio timing covers
the transfer from acceptance through the final receipts. Video frame
number gaps cover the entire connection up to those receipts.

## Sharing protocol v1

The initial limits are 32 KiB of plain text, a 255-byte UTF-8 display name,
8 GiB per file and 64 KiB per chunk. Each endpoint can have one outgoing
and one incoming file. These are protocol limits, never an automatic disk
reservation. A receiver may decline a smaller offer.

Each frame begins with version `1` and a kind (one byte each), followed by
a four-byte tail length and an eight-byte nonzero ID. Integers are unsigned
and big-endian. The length excludes the 14-byte header. A file ID belongs
to its sender and increases for each offer. Clipboard sequences start at
one per sender and must be contiguous. The [codec](../Rust/daylight-host/src/wire.rs)
enforces the kind-specific length before reading the tail.

| Kind | ID | Tail |
| --- | --- | --- |
| 1 | Clipboard sequence | Nonempty UTF-8 without NUL |
| 2 | New file | Eight-byte file size and display name |
| 3 or 4 | Offered file | Empty for accept or decline |
| 5 | Accepted file | Eight-byte offset and nonempty chunk |
| 6 | Streamed file | 32-byte SHA-256 of the exact advertised contents |
| 7 | Verified file | Empty acknowledgement after local publication |
| 8 or 9 | Active file | Empty cancellation by sender or receiver |
| 10 | Accepted file | Eight-byte cumulative offset written to private staging |

Local socket completion says nothing about how many bytes the receiver
has processed. A sender pauses file reads when the next 64 KiB chunk
would exceed 512 KiB of unacknowledged data. The receiver reports its
cumulative offset after a successful write crossing each 256 KiB boundary.
Only strictly increasing offsets within sent data restore capacity.
Clipboard and control frames can continue while file reads pause. A
progress message never signals publication or replaces the final digest
and commit acknowledgement. The limits apply independently per direction.

New user actions stop entering the send queue at eight pending frames.
A busy clipboard request can retry the same pasteboard change because
it did not consume a sequence number. Five additional slots cover work
on files already in progress. The sender may need a chunk or finish and
a cancellation. The receiver can report two progress boundaries and a
commit or cancellation. Messages retain wire order. The receiver checks
capacity for its receipt before publishing. A broken connection can
still prevent an acknowledgement from reaching the sender.

The receiver keeps reading the ordered channel during disk work so that
clipboard and control messages can pass. Rust bounds outstanding bytes
before the Mac adapter buffers them. Each direction has a separate serial
worker. The receiver combines small arrivals into one pending batch while
one batch is being written. Individual writes stay within 64 KiB. Only
bytes successfully staged restore credit. After digest verification, the
receiver drains any remaining bytes, flushes, rechecks the session grant
and publishes before acknowledging the file.

The Rust state machine checks the sequence, phase and digest independently
of TLS. After cancellation, valid messages already in flight are consumed
without publication. Invalid offsets, duplicates and unrelated IDs still
fail closed. Closing the extension invalidates all grants for that session.
The [live sharing test](../Tests/DaylightHostingTests/LiveSharingTests.swift)
uses the actual Daylight client during video playback with isolated
pasteboards and temporary files. It supplies local decisions in code.
The app-level tests also exercise automatic receipt and revocation through
the native host and client models.
