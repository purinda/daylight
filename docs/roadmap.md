# Roadmap and acceptance tests

[Daylight](../README.md) · [Desktop](desktop.md) · [Architecture](architecture.md) · [Clipboard](clipboard.md) · [Performance](performance.md)

Daylight 1.0.0 includes pairing, streaming, optional two-way text sharing
and simple session statistics. The checks below describe what to verify
on a real desktop. Automated tests cover the client and helper.

## Remaining validation

- Check the first connection after an update on macOS, including a saved
  Bonjour hostname and a fresh Add Computer flow. If a lookup fails,
  record the error code and attempt number.
- Exercise both clipboard directions in real X11 and Wayland apps, then
  check keyboard layouts, display changes, sleep and reconnect.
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
Linux-only shortcuts and uninterrupted input, video and audio.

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
  Check for duplicate audio, stuck input, resumed clipboard grants and leaked
  decoder sessions. A cancelled retry must stay cancelled.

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

Test composed text and IMEs, then HEVC for sharper high-resolution work at
limited bandwidth. Investigate host-assisted mode changes and display selection
only where the host can advertise, apply and restore a mode safely. Defer
multiple simultaneous displays, file drops, image clipboard and microphone
forwarding until there is a clear permission model and a measured use case.
