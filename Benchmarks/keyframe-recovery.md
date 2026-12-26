# Keyframe recovery on constrained links

We measured 40 sessions on 27 December 2026 in Sydney. All 40 had matching
host and receiver traces. Nine finished the scheduled 22 seconds. The other
31 ended after five seconds without a new decoded picture. All 31 were
waiting to assemble a keyframe, with zero recorded decoder overflows.

**Keep the current builds.** Delivery-based pacing reduced queue delay, but
neither policy kept a 500 kbps stream alive. At 1.5 Mbps the combined trial
finished most often. We could not attribute the difference to the retry policy.

## Observations

| Link | Policy | Finished | Ended near 60 fps | Median longest gap | Median p95 queue | Frames queued → handed to QUIC → decoded |
|---|---|---:|---:|---:|---:|---:|
| 500 kbps | Baseline | 0/5 | 0/5 | 5.15 s | 2,867 ms | 19 → 18 → 0 |
| 500 kbps | A | 0/5 | 0/5 | 5.35 s | 235 ms | 5 → 0 → 0 |
| 500 kbps | B | 0/5 | 0/5 | 5.04 s | 2,842 ms | 12 → 11 → 0 |
| 500 kbps | A+B | 0/5 | 0/5 | 5.34 s | 235 ms | 5 → 0 → 0 |
| 1.5 Mbps with pause | Baseline | 1/5 | 1/5 | 5.06 s | 864 ms | 17 → 16 → 3 |
| 1.5 Mbps with pause | A | 2/5 | 2/5 | 5.03 s | 239 ms | 5 → 2 → 2 |
| 1.5 Mbps with pause | B | 1/5 | 1/5 | 5.03 s | 239 ms | 11 → 11 → 2 |
| 1.5 Mbps with pause | A+B | 5/5 | 4/5 | 2.30 s | 216 ms | 7 → 6 → 6 |

Medians use all five trials, including truncated sessions. Gaps measure
renderer submissions. Queue delay comes from endpoint feedback. The last
column counts recovery keyframes across the five trials, excluding startup.
We matched pictures by ID. The final decoder rate uses the last roughly
six seconds of each completed session, after the link recovered. Eight
finished at 59.99–60.18 fps. One A+B run finished at 0.35 fps with 210 KB of
video still queued. Decoded frames do not establish physical presentation.

[Per-trial observations](keyframe-recovery.csv) include the number of
replacements queued before feedback passed the previous keyframe's last
sequence. A later sequence can belong to audio or another picture. It
does not confirm delivery of the whole keyframe.

## What the traces tell us

- At 500 kbps, the host handed off 369–370 kbps of audio including padding
  and parity. If delivered continuously, that would leave at most about
  82 KB for video in five seconds, before transport overhead. The 41
  recovery frames were 140–177 KB each before video packet overhead.
  A and A+B finished handing off zero of ten recovery frames. The other
  policies handed off 29 of 31, yet the receiver assembled none.
- At 1.5 Mbps with the pause, A+B reduced the median longest gap to 2.30 s.
  Replaying the ten A+B traces through the Mac retry policy using recorded
  requests, keyframe events and sequence progress at millisecond precision
  produced the same decisions with B disabled. These runs do not establish
  an independent benefit from B. Five repetitions leave substantial
  uncertainty about success rates.
- The physical Wi-Fi incident included a decoder overflow and discarded
  complete pictures. Its cause remains open. The simulator used the
  internet path on loopback and did not reproduce that full failure sequence.

## Method

Mac `be37d95`, iOS `ee3393d`, DaylightKit `c776951`. Apple M4 Pro, Xcode
27.3, iPhone 18 Pro simulator on iOS 27.3. HEVC 1080p60 with a 5 Mbps video
ceiling, 1 Mbps minimum, audio enabled and the same five-second watchdog.

The link started at 100 Mbps per direction with 10 ms RTT. From second 5
to 13 it dropped to 500 kbps or 1.5 Mbps. On the latter we also held packets
in both directions from second 6 to 8.5. There was no added random loss or
jitter. The five matched seeds index **repetitions** here. Packet timing
and queue drops still depend on the running system. We rotated policy order
and alternated paths. No results were discarded or retried.

A uses estimated delivered capacity to pace during overload. It clears the
limit on fresh, clean delivery more than 20% above it. B suppresses stale
requests until receiver sequence progress or 1.5 seconds after handoff.
Newer loss can override the wait. Both are opt-in benchmark switches.

The next measurement should isolate the audio budget and the size of the
recovery picture independently, keeping the current watchdog and reporting
final decode rate. Neither change was part of this experiment.
