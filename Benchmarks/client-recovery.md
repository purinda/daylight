# Client QUIC transmission and recovery-frame delivery

**The client sometimes accepted control writes without emitting a packet.
Twelve disconnects still occurred with every request read by the Mac.**
Track both control transmission and complete video delivery before changing
any streaming policy or timeout.

Of 40 valid simulator trials, 10 finished, 29 hit the five-second picture
watchdog and one hit the separate control timeout. [The previous run](mtu-recovery.md)
finished 13. Six matched trials went from a finish to a timeout, three went
the other way and 31 kept their outcome. Only diagnostics changed. This
comparison cannot separate normal timing variation from instrumentation
overhead. It says nothing about the success rate on a physical 5G connection.

## What happened to the requests

The client reported successful local completion for 553 recovery writes.
The Mac read 482 and dispatched all 482. Matching picture numbers in send
order left **71 trailing requests unread across 18 sessions**. The simulated
router recorded no client-to-host queue drops or forwarding errors.

- In all 18 sessions the client had a continuous pause of at least 500 ms
  with positive application sends and zero outbound IP packets. None of the
  22 sessions with every request read had such a long pause. This threshold
  describes the observed data and is not a proposed timeout.
- Of 71 unread requests, 67 completed locally in fully sampled intervals.
  **58** completed in intervals with application writes, zero outbound
  packets and zero transport bytes. Nine completed in intervals that also
  contained traffic. The remaining four fell outside the sampled changes.
  Independently, 46 were requested over 100 ms after the router saw its last
  client packet. Those groups overlap.
- Across the [28 client pauses](client-silence.csv), the router saw zero
  client arrivals in all 110 fully enclosed 250 ms bins. Counts exclude
  partial edge bins. In 15 pauses the client still received traffic while
  completing at least one unread request. No encrypted packet can be
  attributed to an individual request.
- In trial 13 the client decoded two recovery frames, then the control
  channel timed out after 11.46 seconds without a host control message.
  The existing ten-second silence check runs every two seconds. Its
  `receiver.origin` was `controlTimeout`. The generic client outcome in
  the CSV is `lost`. The other 29 failures ended waiting for assembly.

These observations locate a pause between local acceptance and IP emission.
The transfer counters do not expose individual acknowledgements, congestion
windows or timer decisions. The host's probe-timeout summary was absent in
exactly the 18 sessions with unread requests. A zero retransmission counter
in these reports cannot rule out transport recovery.

## Where the recovery pictures stopped

The [per-frame CSV](client-frames.csv) accounts for all **93** recovery
pictures queued after warmup. The host released only part of 10, including
eight for which it released fewer packets than the minimum needed. Of the
83 fully handed off, 34 had no valid fragment recorded on the client, 32
had too few usable fragments and 17 assembled. **All 17 assembled pictures
decoded.** Six used repair data to make up for missing data fragments. No
late or rejected fragments were recorded for these pictures. Missing valid
fragments do not identify the exact point at which a packet was lost.

| Link | Policy | Previous finishes | Finishes | Requests read / attempted | Partial handoff | No arrival | Short | Decoded |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 500 kbps | Baseline | 0/5 | 0/5 | 63/90 | 0 | 8 | 6 | 0 |
| 500 kbps | Pacing A | 0/5 | 0/5 | 91/91 | 5 | 0 | 0 | 0 |
| 500 kbps | Smaller keyframes | 0/5 | 0/5 | 74/90 | 0 | 19 | 5 | 0 |
| 500 kbps | Combined | 1/5 | 1/5 | 99/99 | 2 | 0 | 6 | 2 |
| 1.5 Mbps + pause | Baseline | 0/5 | 0/5 | 42/48 | 0 | 3 | 8 | 0 |
| 1.5 Mbps + pause | Pacing A | 4/5 | 3/5 | 36/44 | 2 | 0 | 0 | 3 |
| 1.5 Mbps + pause | Smaller keyframes | 4/5 | 4/5 | 54/55 | 0 | 1 | 7 | 8 |
| 1.5 Mbps + pause | Combined | 4/5 | 2/5 | 23/36 | 1 | 3 | 0 | 4 |

**At 500 kbps**, pacing A alone delivered all 91 requests. In each of the
five trials its one recovery picture needed 137–158 fragments. The pacer
released only 68–89 by teardown. The original audio averaged about 369 kbps
over the session. The final total pacing target was 412–478 kbps. These
measurements cover different periods, so subtracting one from the other
would not give an exact video budget. In the eight trials with unread
requests, the busiest 250 ms of the bottleneck saw a median 718 host
packets arrive, compared with 148 in the other twelve. Bursts also occurred
without missing requests. Trial 19 was the sole 500 kbps finish and still
had a 4.63 s renderer gap.

**At 1.5 Mbps with a pause**, nine hosts emitted no IP packets in the
first second after release, despite handing 53,958–313,852 bytes to QUIC.
All nine later showed client transmission pauses and disconnected. The
first observed client pauses began 0.92–2.41 s after release. Of the other
11 trials, nine finished. Host silence can therefore precede client silence.
The evidence does not identify why the stack held the traffic.

## How to reproduce and check

Run `python3 -Bu Benchmarks/experiment.py --client-trace` following
[the runner instructions](../docs/benchmarks.md#matched-recovery-experiment).
The [session CSV](client-recovery.csv) lists trials in execution order,
starting at 1. For the pause table, group contiguous client intervals
with positive control application bytes and no outbound packets or
transport bytes. Difference cumulative completion counts across adjacent
samples. Check only direction 0 arrival bins fully contained in each pause.
No reports were truncated. The final 2–251 ms of each trial had no complete
client report and are excluded from interval attribution.

The 27 December 2026 run used Mac `e7882f9`, DaylightKit `fa1907f` and
iOS `ee3393d`, all clean on `feature/smooth-streaming`. The existing
iPhone 18 Pro simulator and synthetic Mac host ran on an M4 Pro with
Xcode 27.3. The 22-second reference-v2 workload used HEVC 1080p60,
5 Mbps maximum video, 1 Mbps minimum, 10 ms RTT and a 250 ms FIFO per
direction. Capacity dropped from 100 Mbps at 5 s and returned at 13 s.
The 1.5 Mbps case held traffic both ways from 6 to 8.5 s. Five matched
repetitions per policy and path used the previous seeds and order.
All 370,257 UDP arrivals fit the 1,472-byte payload limit. No retries or
exclusions. A separate setup check is outside this run.

For the next controlled experiment, isolate the host's ability to release
a complete recoverable picture within the existing deadline. Separately
test whether a host transmission pause precedes a client pause under a
repeatable interruption. Score request delivery, usable fragments, time to
first decode and sustained decode after recovery alongside completion.
