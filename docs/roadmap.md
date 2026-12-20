# Roadmap and acceptance tests

[Daylight](../README.md) · [Desktop](desktop.md) · [Architecture](architecture.md) · [Clipboard](clipboard.md) · [Performance](performance.md)

## Validation results

### Daylight 1.3.0

On 20 December 2026, all 544 Swift tests passed in the release build on
Apple silicon. The 68 Rust tests passed in both debug and release builds.
The Rust formatting and Clippy checks and all 18 Linux helper tests passed.

The Mac client and embedded host paired on loopback, streamed generated
video, reconnected and exchanged text and files in both directions.
Tests covered saved device permissions, revocation and a simulated two-minute
visit to System Settings before pairing. The PIN timer starts only when a
device requests pairing.

These tests used isolated pasteboards, generated credentials and temporary
downloads. Live screen capture, input and file transfers between physical
Macs and compatibility with stock Moonlight need separate verification.

### Daylight 1.2.1

On 17 December 2026, all 250 Swift tests passed in both debug and release
builds on Apple silicon. All 18 Python tests for the Linux helper passed.

Tests with hidden macOS windows and simulated pointer events covered the
half-second hover, immediate click and auto-hide timing. They checked that
dragging across the handle leaves the controls closed and that the rest of
the top edge stays available to the remote desktop. Local fixtures covered
windowed and simulated fullscreen sessions, including a narrow window.
Live resizing over a Sunshine connection remains unverified for this release.

### Daylight 1.2.0

All 240 Swift tests passed in both debug and release builds. All 18 Linux
helper tests passed. The picture tests covered resolution requests, saved
settings, automatic bitrate adjustments, scaling and Metal sharpening.
These checks used local fixtures and test images. Actual stream resolution
and frame rate depend on the host and network.

### Daylight 1.1.0

Daylight 1.1.0 was tested on Apple silicon with isolated fixtures. The
[test commands](../README.md#tests) cover the Swift and Python suites.
The repeated process runs and real Linux display checks were separate.

| Check | Result |
| --- | --- |
| First Connect | 100 of 100 fresh clients reached a verified launch or resume on the first attempt against loopback Sunshine fixtures. Ten independent test processes each paired once and recreated the client ten times with the same in-memory pairing. Five processes used debug builds and five used optimized builds. |
| Interrupted startup | Closing the connection before any HTTP reply now permits one retry of the initial status check. A truncated reply fails. Dropping a launch reply never triggered another automatic launch. Explicit reconnect found the running desktop and resumed. |
| Recovery | Ten simulated Mac sleep/wake cycles and ten stream-loss callbacks each allowed manual reconnect. Each stream stopped once, released input, dropped pending clipboard actions and ignored stale callbacks. Sleep during startup also passed. |
| HEVC and H.264 | Tested five host, client and negotiated format combinations at the streaming callback boundary. Locally encoded 1080p and 720p frames passed VideoToolbox decoding, size changes and Metal orientation checks for both codecs. |
| Text sharing | Isolated Debian 12 Xvfb with xclip and headless Sway with wl-clipboard each passed 20 exact transfers per direction through Daylight’s Swift clipboard code and Linux helper. The test used an in-memory Mac clipboard and a local pipe in place of SSH. Native Wayland ran with XWayland disabled. |

A separate app test loaded the 1.0 saved-computer format with a custom
Bonjour port. A single Connect started the simulated stream and left the
saved record unchanged.

The Linux helper also passed 20 transfers each way per desktop with
explicit display settings, then another 20 each way with automatic display
discovery. Cases included Unicode, multiple lines, a 32 KiB payload,
unchanged selections, rejection of non-text data and release on disconnect.
Wayland coverage is limited to Sway's data-control protocol.

## Remaining validation

- Quit the previous build, open the new app and click **Connect** once
  on a saved Bonjour host. Record macOS Local Network and Keychain prompts,
  any error code and attempt number, and time to first picture. Repeat with
  a fresh Add Computer flow. Loopback tests cannot exercise macOS identity
  changes after an update.
- Check **Automatic** against an HEVC-capable Sunshine host. Confirm the
  codec in Sunshine's log. Repeat with **H.264 only**. Check physical
  sleep and network loss using the [desktop checks](#desktop-checks).
- Verify the [full clipboard path](clipboard.md#first-experiment) with real
  editors and terminals over a trusted SSH session on each target desktop.
- Collect a repeatable performance baseline with developer-only tools.
  See the [performance targets](#performance-targets) for the measurements to collect.

## Milestone checks

| Step | Acceptance test |
| --- | --- |
| 0. Prove the shared clipboard | Run the [two-way experiment](clipboard.md#first-experiment) on the intended Linux session. Require 20 exact pastes each way and pass the conflict, focus and failure cases below. Record any access barrier. Stock streaming work can proceed while clipboard support is unresolved. |
| 1. First streaming build | Pair by address, open an advertised desktop and reach hardware-decoded H.264 video with stereo audio and input. Disconnect and resume without a second PIN or helper. Reject wrong PINs and changed certificates. Cancel a stalled start and retry. Pass the [statistics tests](performance.md#acceptance-tests) and record the first baseline in a debug build. |
| 2. Integrated desktop | Enable Shared Clipboard, complete the [clipboard checks](#clipboard-checks) and [desktop checks](#desktop-checks) and repeat internal performance tests after streaming changes. |
| 3. First usable release | Demonstrate both clipboard directions on the intended Linux desktop and every other supported setup. List streaming-only combinations. Meet the [performance targets](#performance-targets) and pass the recovery checks without data loss or stuck input. |

## Clipboard checks

Run the [full acceptance cases](clipboard.md#acceptance-in-both-directions)
in both directions using the Editor and Terminal profiles. Verify Unicode and
multiline text, rapid successive copies, conflicting changes, focus switches,
failed transfers and zero echoes. Require one paste per successful gesture
and none after cancellation or timeout. Reject oversized data, replayed
messages and untrusted peers. Confirm no clipboard content in Daylight logs
and no automatic retry of an SSH transfer. Test typed paste separately in a
blank editor. Choose **Disable SSH** and turn off typed paste, then verify
shortcuts stay on the host and input, video and audio continue uninterrupted.

## Desktop checks

- Select, drag and scroll in both axes. Check all four picture corners after
  resizing, moving between Retina and standard displays and receiving a
  smaller frame than requested. Mac bars ignore clicks. The pointer reaches
  both far edges. Check text at 1:1 and fit scales.
- Copy in both profiles, interrupt a test command with physical Ctrl+C and
  switch apps while holding Shift. Verify ⌘Tab, the release chord and Spaces
  remain local. No key or button stays down. Repeat typing with a second layout.
- Switch speakers to headphones, mute and unmute. Run ten sleep/wake and
  network-drop cycles. Recover the same session or give a clear retry action.
  Check for duplicate audio, stuck input and leaked decoder sessions.
  Only a remembered clipboard account should reconnect. Check that no
  text transfers without a gesture. A cancelled retry must stay cancelled.

## Performance targets

Run [developer benchmarks](performance.md#developer-benchmarks) on the wired
1080p60 reference setup. Compare like-for-like Daylight debug builds. Report
missing data and repeat incomplete runs. Verify separately that releases
contain only the three session readings and no benchmark tools.

- Target p95 local input handling ≤ 2 ms for ordinary forwarded keys and p95
  client video delay ≤ 33 ms from complete frame callback to actual presentation.
- During steady motion, target p95 gaps ≤ 20 ms between distinct presented
  frames and fewer than 1% missed 60 Hz slots. Count slots without a new frame
  over total slots in the measured interval. Inspect the breakdown by cause.
- Extend the motion run with audio to 30 minutes. Require zero underruns,
  bounded queues and no sustained memory growth. Investigate regressions in
  CPU or GPU time outside the observed variation between runs.

## Later experiments

Test composed text and IMEs. Investigate host-assisted mode changes and
display selection only where the host can advertise, apply and restore a
mode safely.

Stock Sunshine's [RTSP negotiation](https://github.com/SunshineStream/Sunshine/blob/v2026.914.233613/src/rtsp.cpp)
and [stream transport](https://github.com/SunshineStream/Sunshine/blob/v2026.914.233613/src/stream.cpp)
provide no supported client path for file transfer, image clipboard or
microphone forwarding. The [clipboard proposal](https://github.com/SunshineStream/Sunshine/pull/5782)
and [microphone proposal](https://github.com/SunshineStream/Sunshine/pull/4078)
do not ship in that version. Revisit these features when a native protocol
is available. Keep optional SSH sharing limited to plain text.
