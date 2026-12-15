# Roadmap and acceptance tests

[Daylight](../README.md) · [Desktop](desktop.md) · [Architecture](architecture.md) · [Clipboard](clipboard.md)

These are proposed milestones. No client tests or benchmarks have run.

## Delivery order

| Step | Acceptance test |
| --- | --- |
| 0. Prove Linux copy | Run the [small clipboard experiment](clipboard.md#first-experiment) on the intended desktop. Record the exact session and passing cases or the permission barrier. A blocked session rules out that integration until solved. Continue with stock streaming. |
| 1. One stock desktop | Add a host by address, pair, choose an advertised desktop and reach an interactive hardware-decoded H.264 picture with stereo audio. Disconnect and resume without a second PIN or helper. Reject a wrong PIN and a changed certificate. Cancel a stalled start and retry successfully. Capture the first performance baseline. |
| 2. Daily editing | Complete the [desktop checks](#desktop-checks) in a window and full screen. Meet the [performance targets](#performance-validation) on the reference setup. Resolve input loss and stalls before adding more integrations. |
| 3. Copy to Mac | Repeat step 0 through the actual session. Copy from a Linux editor and terminal, switch to Notes and paste. Require one exact write per copy. Test a newer Mac copy, loss of focus, denied access and helper loss. Verify no late overwrite, clipboard content in logs or stream interruption. |
| 4. Paste to Linux | Opt in separately. Paste text into an editor and a terminal with the appropriate profile. Verify a single paste after acknowledgement, zero echoes and zero synthetic typing. Reject oversized data, untrusted peers and replayed messages. Repeat with the companion absent and confirm Linux-only editing still works. |

## Desktop checks

- Select, drag and scroll in both axes. Repeat at every picture corner, after
  resizing and when moving between Retina and standard displays. Bars ignore
  clicks. The pointer hits the same targets. Check text at 1:1 and fit scales.
- Copy in both profiles, interrupt a test command with physical Ctrl+C and
  switch apps while holding Shift. Verify ⌘Tab, the release chord and Spaces
  remain local. No key or button stays down. Repeat typing with a second layout.
- Switch speakers to headphones, mute and unmute. Run ten sleep/wake and
  network-drop cycles. Recover the same session or give a clear retry action.
  Check for duplicate audio, stuck input, resumed clipboard grants and leaked
  decoder sessions. A cancelled retry must stay cancelled.

## Performance validation

Use the same Mac, Linux machine, Sunshine build and wired LAN for Daylight and
Moonlight Qt. Record hardware, OS, compositor, encoder, display refresh, bitrate,
RTT and packet loss. Start at 1920×1080, H.264 SDR, 60 fps on a 60 Hz display.
Warm up for one minute, then run three five-minute passes of the same typing,
scrolling and continuous-motion workload per client.

| Proposed initial target | How to measure |
| --- | --- |
| Input to visible change, p95 ≤ 60 ms | Film a key indicator and a deterministic on-screen response together at ≥240 fps for 100 presses per client. Report median and p95. RTT alone cannot measure this. |
| Client video delay, p95 ≤ 33 ms | Timestamp frame assembly, decode submit/completion and [actual presentation](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime) on a common monotonic timeline. Measure assembly completion to presentation and report each component. |
| Smooth 60 fps | During continuous motion, target p95 gaps ≤ 20 ms between distinct presented frames and fewer than 1% missed frame slots. Count network loss, decode failures, replacements and repeats separately. |
| Lightweight sustained use | With Instruments, compare CPU, GPU time, energy, memory and queue depths. Target median CPU use ≤ 1.1 times Qt's, no growing queues, no sustained memory growth and zero audio underruns during a 30-minute run. |

Repeat on Wi-Fi, with jitter and loss, at higher pixel counts and on a
high-refresh display. Report these separately. Check recovery and pacing
before tuning buffers. Record whether each miss starts at the host, network,
decoder or display, or remains unexplained.

## Later experiments

Test composed text and IMEs, then HEVC for sharper high-resolution work at
limited bandwidth. Investigate host-assisted mode changes and display selection
only where the host can advertise, apply and restore a mode safely. Defer
multiple simultaneous displays, file drops, image clipboard and microphone
forwarding until there is a clear permission model and a measured use case.
