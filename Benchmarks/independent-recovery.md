# Isolated recovery tests under network congestion

**Keep the installed builds.** All 25 sessions failed at 500 kbps. At 1.5 Mbps
with a pause, smaller keyframes gave the most completions, four of five
versus zero of five on the baseline. Even those four sessions froze for
2.85–4.33 seconds. The sample is too small to predict a real 5G success rate.

## Results

All 50 trials were valid. Twelve finished the scheduled 22 seconds. Eleven
returned to at least 55 decoded frames per second in the final window. The
other 38 triggered the unchanged five-second timeout for a stalled picture.

| Link | Policy | Finished | Ended ≥55 fps | Median longest gap | Median p95 queue | Keyframes queued → handed to QUIC → decoded |
|---|---|---:|---:|---:|---:|---:|
| 500 kbps | Baseline | 0/5 | 0/5 | 5.05 s | 2,796 ms | 20 → 16 → 0 |
| 500 kbps | Compact audio | 0/5 | 0/5 | 5.04 s | 2,323 ms | 21 → 18 → 0 |
| 500 kbps | Smaller keyframes | 0/5 | 0/5 | 5.05 s | 2,869 ms | 27 → 26 → 0 |
| 500 kbps | Pacing A | 0/5 | 0/5 | 5.41 s | 245 ms | 5 → 0 → 0 |
| 500 kbps | A with probe enabled | 0/5 | 0/5 | 5.36 s | 235 ms | 5 → 0 → 0 |
| 1.5 Mbps with pause | Baseline | 0/5 | 0/5 | 5.37 s | 454 ms | 13 → 13 → 0 |
| 1.5 Mbps with pause | Compact audio | 2/5 | 2/5 | 5.04 s | 233 ms | 11 → 11 → 6 |
| 1.5 Mbps with pause | Smaller keyframes | 4/5 | 4/5 | 4.32 s | 1,168 ms | 27 → 27 → 17 |
| 1.5 Mbps with pause | Pacing A | 3/5 | 2/5 | 4.37 s | 194 ms | 6 → 4 → 4 |
| 1.5 Mbps with pause | A with probe enabled | 3/5 | 3/5 | 2.28 s | 197 ms | 5 → 4 → 3 |

[Each trial in run order](independent-recovery.csv) includes early endings.
Gap and queue medians include all five runs. Gaps span renderer submissions,
including boundary gaps. Queue delay comes from endpoint feedback. Final fps
uses the last roughly six seconds of each completed run after link restoration.
It measures decoding, not physical display refresh. Recovery frame counts
exclude startup and match receiver events to sender picture IDs. A handoff
means the sender released the last datagram to QUIC. It cannot prove delivery.

## What changed in each comparison

1. **Compact audio versus baseline.** All ten trials switched to unpadded
   stereo Opus with an 8 kHz audio bandwidth, a 64 kbps payload ceiling and
   no repair packets. The reference scene supplies silence. While active,
   compact packets used 40 kbps including Daylight headers, compared with
   about 370 kbps for normal audio. Both exclude transport overhead. Real
   sound can take up to 99.2 kbps in this mode. Removing repair packets
   trades away protection against audio loss. The rate savings alone did
   not restore a single picture at 500 kbps.
2. **Smaller keyframes versus baseline.** All ten trials reduced luma
   detail on forced recovery frames while keeping 1080p dimensions and
   chroma. Median encoded size across queued recovery pictures fell from
   151 to 39 KB at 500 kbps and from 171 to 41 KB at 1.5 Mbps. At 500 kbps
   the receiver assembled none of 26 fully handed-off smaller frames.
   At 1.5 Mbps the four finishes ended at 58.60–59.82 fps. Queue delay
   increased and the recovery picture can look blocky. Filter submissions
   are counted separately from picture IDs.
3. **Capacity probe versus pacing A.** Both pace from measured delivery.
   The probe looks for at least 250 ms of clean, near-saturated delivery
   before offering 12.5% more capacity. It requires a measured gain of
   at least 7.5% to keep the increase. **Zero probes fired in ten trials.**
   The three successful probe-enabled runs cleared the cap through A's
   existing rule. Differences between these two groups cannot be credited
   to probing. A deterministic controller test exercised the probe and
   rollback. Trial 42, running A alone, ended capped at 733 kbps and
   decoded only 0.53 fps in the final window. This is the state to
   reproduce in a controlled test before drawing conclusions about probes.

## Two failure patterns

Of 38 timeouts, 35 ended waiting for keyframe assembly only. Two waited
for both assembly and decoding. One waited for decoding alone. Those last
three each recorded a decoder queue overflow. Seven of the twelve completed
runs also recorded an overflow.

Trial 35 (compact audio, 1.5 Mbps, seed 3298534884329) is useful for
investigating the second pattern. Across two receiver samples 500 ms apart
around link restoration, the datagram count jumped from 3,839 to 6,051.
The receiver decoded picture 526, recorded one overflow and discarded 226
pictures. It logged five more keyframe requests, each reporting picture
754 as the newest seen. The last feedback seen by the host was at 9.44 seconds.
The host logged no corresponding requests before the session ended at
18.15 seconds. These observations cannot locate where progress stopped.
Trace request delivery and feedback alongside the decoder queue before
changing the timeout or attributing a physical Wi-Fi failure to this path.

## Reproduction

27 December 2026, Sydney. Mac `64291b0`, iOS `ee3393d`, DaylightKit
`1dbc8b1`, all clean. Apple M4 Pro, Xcode 27.3 and iPhone 18 Pro simulator
on iOS 27.3. The [runner](../docs/benchmarks.md#matched-recovery-experiment)
used `--independent` with the same reference-v2 scene and conditions as the
[previous experiment](keyframe-recovery.md). HEVC 1080p60, 5 Mbps video
ceiling, 1 Mbps minimum, audio enabled. The test host and simulator used
the direct internet transport over loopback. No physical network or
installed device build was used.

Each link began at 100 Mbps per direction with 10 ms RTT. From second 5 to
13 the link dropped to 500 kbps or 1.5 Mbps. The latter also held packets
in both directions from second 6 to 8.5. Each pause held at least 188
packets. No random loss or jitter was added. Each of five repetitions
rotated policy order. The seeds label repetitions, while actual queue drops
depend on timing. There were no discarded or retried trials.

The three changes ran separately. Compact audio and smaller frames used
ordinary pacing. The probe requires A, so A was rerun as its control.
Retry policy B was disabled throughout. Only the diagnostic fixture can
select the new policies. The timeout remained five seconds after the
first decoded picture.
