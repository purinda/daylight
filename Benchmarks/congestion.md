# Host recovery under congestion

On 27 December 2026, **B and A+B both finished 10/10 simulated sessions**.
A+B had the most consistent recovery at 500 kbps. Its longest gap stayed
under one second in all five trials. B alone did so twice. At 1.5 Mbps
with a forced pause they had identical median longest gaps. B alone
returned to normal settings sooner in both scenarios.

Keep A+B as the candidate for severe congestion and B as the comparison.
A longer run should test readable text, real audio and repeated bandwidth
changes before choosing a default. Five runs per condition on loopback
cannot establish a field failure rate.

## Matched results

Each cell summarises five trials. The gap is the median of the longest
interval between renderer submissions in each trial, including initial
and terminal gaps. It includes disconnects. A gap may exceed five seconds
because the watchdog tracks decode progress and checks it periodically.
Drops are median router queue drops per observed session. Early endings
shorten the observation window. The final column totals decoded recovery
keyframes divided by all recovery keyframes queued during measurement.

| Path | Policy | Finished | Gap (ms) | Drops | Requests read / sent | Decoded / queued |
|---|---|---:|---:|---:|---:|---:|
| 500 kbps | Baseline | 0/5 | 5,090 | 988 | 61/85 | 0/15 |
| 500 kbps | A | 0/5 | 5,367 | 46 | 85/85 | 0/5 |
| 500 kbps | B | 5/5 | 1,333 | 37 | 29/29 | 5/5 |
| 500 kbps | A+B | 5/5 | 833 | 30 | 15/15 | 5/5 |
| 1.5 Mbps + pause | Baseline | 1/5 | 5,355 | 678 | 70/70 | 3/16 |
| 1.5 Mbps + pause | A | 5/5 | 2,967 | 0 | 20/20 | 5/5 |
| 1.5 Mbps + pause | B | 5/5 | 2,633 | 0 | 10/10 | 5/5 |
| 1.5 Mbps + pause | A+B | 5/5 | 2,633 | 0 | 11/11 | 5/5 |

All 14 early endings were picture stalls. All 24 unread recovery requests
occurred in the five 500 kbps baseline sessions. The client completed
every local request write. Only those five trials showed outbound QUIC
silence during client writes. Transport counters cannot identify the
fate of a particular encrypted packet.

At 500 kbps, A delivered every request but left a large recovery picture
behind normal audio. Each picture needed 136–162 data fragments. The
sender released only 29–31 packets including parity and the receiver saw
27 in each case. A partial handoff can include deliberate discards by the
guard. At the same bandwidth, B and A+B reduced median first recovery
picture size to 16,784 and 20,832 bytes respectively, down from 151,001
bytes at baseline. All 20 budgeted keyframes across both paths fit the
soft size target and decoded.

## What it cost

These are medians for B and A+B. All four groups ran the full 22 seconds.
The first decode is for a matched recovery keyframe after the bandwidth
drop at 5 s or after the scheduled pause ends at 8.5 s. It can differ from
the longest gap. Exit time measures how long emergency mode persisted
after the 100 Mbps link returned at 13 s.

| Path | Policy | First decode (ms) | Exit time (s) | Whole-run submissions/s | Last ~2 s decoded fps |
|---|---|---:|---:|---:|---:|
| 500 kbps | B | 1,660 | 4.77 | 24.2 | 60.0 |
| 500 kbps | A+B | 1,077 | 5.17 | 23.5 | 60.0 |
| 1.5 Mbps + pause | B | 505 | 1.66 | 30.8 | 60.0 |
| 1.5 Mbps + pause | A+B | 673 | 1.97 | 30.8 | 60.0 |

A+B shortened the longest gap against B on four of five matched 500 kbps
runs. Its range was 767–933 ms, compared with 767–2,483 ms for B. At
1.5 Mbps the ranges were 2,600–3,250 ms and 2,616–2,717 ms respectively.
The deliberate 2,500 ms pause dominates those gaps. Returning to 60 fps
does not mean full quality recovered. Median final video target at
500 kbps was 1,481 kbps in both groups, below the 5 Mbps ceiling.

## Policies

These are host experiments enabled only in the instrumented test fixture.
They observe actual receiver reports, without access to router events.
Both use a delivery-based pacing limit during congestion. This comparison
measures each policy as a whole. It cannot assign the improvement to
individual ingredients such as audio or filtering.

- **Baseline** keeps the existing bitrate controller, pacing and audio.
- **A (buffer)** holds video after 300 ms without progress on outstanding
  traffic, or when standing delay reaches 40 ms and submissions beyond
  receiver progress exceed both 20 kB and roughly 350 ms of delivery.
  It drops only unsent video, lets audio continue and forces a fresh
  keyframe when reported progress crosses the pause boundary. Already
  submitted QUIC datagrams cannot be recalled. A retains the normal
  video floor and uses a 420 kbps floor for the congestion pacing limit.
- **B (emergency)** lowers that pacing floor to 300 kbps, switches to
  compact audio and can lower the video target below 1 Mbps. It reserves
  room for audio and overhead, limits ordinary submissions to 5, 10 or
  15 fps and uses one second of the remaining video budget as a soft
  keyframe target. Luma averaging reduces spatial detail on keyframes
  and subsequent pictures. Only the synthetic timing marker is protected
  from coarse averaging. The moving detail patches receive the filter.
  Compact audio measured 40 kbps including media headers on the silent
  fixture. This says nothing about fidelity with speech or music.
- **A+B (both)** uses the guard with the emergency budget. Both policies
  lift their common limit by 25% after 800 ms of clean progress and at
  most once per 500 ms thereafter. Transition events mark state changes
  before the pacer is updated. Use subsequent feedback for effective rates.

## Reproduction and evidence

Run `python3 -Bu Benchmarks/experiment.py --congestion` as described in
[the benchmark guide](../docs/benchmarks.md#matched-recovery-experiment).
The run used clean revisions Daylight `c855231`, DaylightKit `fa1907f`
and iOS `ee3393d` on `feature/smooth-streaming`. The synthetic Mac host
and iPhone 18 Pro simulator ran on the same M4 Pro with Xcode 27.3.
The [previous trace schedule](client-recovery.md) supplied the same five
seeds, rotating trial order and network profiles. Baseline was rerun.

The reference-v2 workload negotiated 1080p60 HEVC with 5 Mbps maximum
video. Each direction started at 100 Mbps, with 10 ms round-trip time,
250 ms FIFO capacity and no injected random loss. The link was capped
from 5 to 13 seconds. The second scenario also held both directions
from 6 to 8.5 seconds. The five-second picture watchdog and 1,500-byte
IPv4 MTU were unchanged. All 537,656 router arrivals stayed within the
1,472-byte UDP payload ceiling. No trials were excluded or repeated.
One setup check before the measured build is outside the comparison.

- [Session counters](congestion-recovery.csv) and [individual recovery
  pictures](congestion-frames.csv) are generated from the recorded trials.
  Trial numbers start at one in execution order.
- [Playback measurements](congestion-playback.csv) use the same IDs.
  `frames` counts renderer submissions. `stalledMs` sums time above
  100 ms per gap, including deliberate low cadence. `firstKeyframeBytes`
  uses the first queued picture. `firstPostMs` uses receiver end time on
  the router clock minus the matching decode event age and the applicable
  5,000 or 8,500 ms boundary. `firstRequestWaitMs` measures the interval
  from the first request to the next matched keyframe decode.
  `compactMs` counts 5 ms per compact packet. `restorationMs` subtracts
  13,000 ms from the last emergency exit. `last2sFps` uses the final
  receiver sample and the sample nearest two seconds earlier for completed
  sessions. `finalKbps` is the final encoder target. All submitted frame
  markers were readable. Luma PSNR samples only delivered pictures, so
  sessions missing a difficult interval can look artificially good.
  Blank cells mean no applicable observation.
