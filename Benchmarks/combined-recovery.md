# Combining compact audio, smaller keyframes and delivery-based pacing

**Keep these changes experimental.** At 500 kbps the combination finished two
runs where all three controls timed out. Those two runs still froze for 4.45
and 4.68 seconds. After a 2.5-second interruption at 1.5 Mbps, the combination
finished only once. Smaller keyframes alone finished four times, matching
the [earlier independent comparison](independent-recovery.md).

## Forty matched trials

| Link | Policy | Finished | Median longest gap | Median p95 queue | Recovery frames queued → handed to QUIC → decoded | Runs with fewer requests read than sent |
|---|---|---:|---:|---:|---:|---:|
| 500 kbps | Baseline | 0/5 | 5.14 s | 2,849 ms | 18 → 15 → 0 | 2 |
| 500 kbps | Pacing A | 0/5 | 5.44 s | 240 ms | 5 → 0 → 0 | 0 |
| 500 kbps | Smaller keyframes | 0/5 | 5.13 s | 2,927 ms | 30 → 30 → 0 | 0 |
| 500 kbps | Combined | 2/5 | 5.33 s | 227 ms | 12 → 10 → 4 | 0 |
| 1.5 Mbps with pause | Baseline | 1/5 | 5.13 s | 436 ms | 15 → 14 → 3 | 0 |
| 1.5 Mbps with pause | Pacing A | 2/5 | 5.05 s | 208 ms | 5 → 3 → 3 | 3 |
| 1.5 Mbps with pause | Smaller keyframes | 4/5 | 4.15 s | 1,175 ms | 26 → 26 → 17 | 1 |
| 1.5 Mbps with pause | Combined | 1/5 | 5.06 s | 232 ms | 8 → 6 → 1 | 4 |

All 40 trials were valid. Ten finished the scheduled 22 seconds and decoded
59.65–60.18 fps in the final window after bandwidth returned. Thirty hit the
unchanged five-second picture timeout. The [per-trial CSV](combined-recovery.csv)
includes every run in execution order. There were no retries or exclusions.

Medians include all five repetitions per group. The gap measures time between
renderer submissions, including boundary gaps. The watchdog measures decoder
progress on a different clock, so a completed run can have a submission gap
above five seconds. Queue delay comes from receiver feedback. Frame counts
match picture IDs across endpoints, excluding startup. Handoff is the final
datagram released to QUIC. Only the receiver can establish decode success.

## Where progress stopped

The client recorded 574 keyframe requests and 574 successful local write
callbacks. The Mac read 534 requests and its media sender handled all 534.
The simulated router recorded zero queue drops from client to Mac. Its
counters include all encrypted UDP traffic, so individual requests cannot
be identified in router packets.

- **Twenty timeouts with every request accounted for.** All twenty ended
  waiting for keyframe assembly without a decoder overflow. This includes
  all three failed combined runs at 500 kbps. Focus on the delivery of
  the replacement frame for this group.
- **Ten timeouts with fewer requests read.** These account for the 40
  missing requests. All four combined timeouts on the interrupted link
  are in this group. Six trials had no client packets forwarded in the
  last two seconds or longer. No client control writes had an outstanding
  callback or a reported error at teardown. A local callback cannot
  establish remote receipt.
- **Decoder overflow alone does not explain the failures.** Three of the
  ten timeouts with missing requests recorded an overflow. One completed
  session also saw an overflow. The other seven timeouts in this group
  happened without one.

Trial 29 (pacing A, 1.5 Mbps) most clearly shows the feedback problem. The
client's network stack processed 13 requests locally. The Mac read six.
The last feedback write completed locally 100 ms before client teardown.
The router had forwarded no client traffic for 5,677 ms and the Mac had
seen no feedback for 5,675 ms at their respective endpoints. That gap
warrants tracing client QUIC output through the local forwarding path.
The data cannot distinguish transport buffering, a stalled forwarder or
a failure elsewhere before router arrival. The timing of the earlier
trial 35 cannot be reconstructed with these new counters.

## Method and scope

27 December 2026, Sydney. Mac `7020cfb`, DaylightKit `8c38b2e`, iOS
`ee3393d`, all clean on `feature/smooth-streaming`. Apple M4 Pro, Xcode
27.3 and the existing iPhone 18 Pro simulator on iOS 27.3. Run
`python3 -Bu Benchmarks/experiment.py --combined` in the Mac checkout.

The loopback internet path used the reference-v2 scene at HEVC 1080p60
with a 5 Mbps video ceiling, 1 Mbps minimum and silent stereo audio.
Capacity began at 100 Mbps per direction with 10 ms RTT, fell to the
listed rate from second 5 to 13, then returned to 100 Mbps. On the
1.5 Mbps link packets were held both ways from second 6 to 8.5.
No random loss or jitter was added. The runner alternated paths and
rotated policies over five matched repetitions. Five repeats and a
simulated network cannot establish a physical Wi-Fi or 5G success rate.

Combined used pacing A, compact audio and reduced luma detail on forced
recovery frames. All ten combined runs sent compact packets at 40 kbps
while active, including Daylight headers. Real audio can require more.
All ten submitted filtered recovery frames. Compact audio omits repair
packets, and the first recovered picture can appear blocky. Retry
suppression and extra capacity probing stayed off throughout.

## Rollback boundaries

The fixture selects these policies only during diagnostic experiments.
The installed applications were untouched. The same feature branch holds
earlier cursor, monitor and App Nap changes. Preserve those commits.

| Scope to remove | Last Mac revision before that scope | Last DaylightKit revision before that scope |
|---|---|---|
| Combined comparison and extra control tracing | `62bc129` | `1dbc8b1` |
| Independent changes and the combined comparison | `6ec996e` | `c776951` |
| Keyframe experiments starting after the bandwidth-step harness | `182cc8f` | `7f89102` |

These are boundaries for reverting the later experimental commits in
reverse order, including their reports. The iOS app repository stayed at
`ee3393d` throughout these comparisons.
