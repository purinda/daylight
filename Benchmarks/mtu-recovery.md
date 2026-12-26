# QUIC recovery with a 1,500-byte IPv4 limit

**Keep streaming defaults unchanged.** Of 40 valid sessions, 13 reached
22 seconds and 27 hit the existing five-second picture timeout. The
[previous comparison](combined-recovery.md) finished 10. Six matched
trials changed from timeout to completion, three went the other way and
31 kept their outcome. The gains came from the paused 1.5 Mbps path
(8 → 12 of 20). At 500 kbps, completions fell from two to one.

## Matched results

| Link | Policy | Previous finishes | MTU 1500 finishes | Median longest gap | Requests read / attempted | Keyframes queued → handed off → decoded |
|---|---|---:|---:|---:|---:|---:|
| 500 kbps | Baseline | 0/5 | 0/5 | 5.05 s | 76/89 | 18 → 17 → 0 |
| 500 kbps | Pacing A | 0/5 | 0/5 | 5.34 s | 87/87 | 5 → 0 → 0 |
| 500 kbps | Smaller keyframes | 0/5 | 0/5 | 5.05 s | 63/82 | 22 → 22 → 0 |
| 500 kbps | Combined | 2/5 | 1/5 | 5.04 s | 99/99 | 10 → 9 → 2 |
| 1.5 Mbps + pause | Baseline | 1/5 | 0/5 | 5.14 s | 42/54 | 12 → 11 → 0 |
| 1.5 Mbps + pause | Pacing A | 2/5 | 4/5 | 2.28 s | 45/49 | 6 → 6 → 4 |
| 1.5 Mbps + pause | Smaller keyframes | 4/5 | 4/5 | 2.88 s | 51/52 | 14 → 14 → 7 |
| 1.5 Mbps + pause | Combined | 1/5 | 4/5 | 2.28 s | 29/33 | 8 → 7 → 6 |

Trial numbers follow the [CSV](mtu-recovery.csv), starting at 1. Only the
previous finishes column uses the earlier run. Each gap is the median
of five worst renderer submission gaps, including timeouts. Counts are
totals. Handoff means the host passed the final datagram to QUIC. Only
the client can establish whether a picture decoded.

Completion can hide a poor result. Trial 19, the only 500 kbps finish,
had a 5.017 s submission gap. The watchdog measures decoder progress on
a different clock. Trial 36 stayed connected but decoded only two frames
in its final 5.7 s (0.35 fps). The other twelve finishes decoded
59.82–60.00 fps in their final windows.

## Where progress stopped

The client completed 545 local request writes without a reported error.
The Mac read 492 and dispatched all 492 to its sender. Matching picture
IDs in order showed a missing suffix of 53 requests across 13 timeouts.
Of those 53, 32 were already over one second old at teardown. The router
recorded zero client-to-host queue drops. One trial ended with a partial
control message whose type is unknown. The counts identify a gap before
dispatch. They cannot tell us which encrypted packet carried a request.

**After the 2.5-second pause**, compare new host packets at router ingress
from 8.5 to 9.5 s. Packets released from the hold do not count as new.

| First second after release | Sessions | Finished | Fewer requests read than written |
|---|---:|---:|---:|
| No host packets | 5 | 0 | 5 |
| Host packets arrived | 15 | 12 | 1 |

The earlier run had ten silent sessions in this window. In the new five
(trials 15, 24, 27, 29 and 34), the sender handed off 55,399–313,168
media bytes. Network.framework reported zero outgoing IP packets and the
router saw zero host arrivals. The control stream still received
3,311–4,617 application bytes in those host intervals. That puts the
outbound pause between application handoff and network emission while
inbound control was still moving. In trial 24 the host then emitted
322 packets in roughly 250 ms around second 11. The router saw all 322
and dropped 281 from its queue. Silence and subsequent queue loss are
separate observations.

**Fourteen timeouts had every request accounted for.** All 27 timeouts
ended waiting for keyframe assembly. At 500 kbps, pacing A alone queued
five recovery frames and never handed off a complete one. Smaller
keyframes alone handed off 22 and none decoded. A retry-only change
would leave both problems unresolved.

## Diagnostic limits

The host collected 4,614 asynchronous [transfer reports](https://developer.apple.com/documentation/network/nwconnection/datatransferreport/pathreport)
across control and media. Transport counts can overlap between the two
views. Compare one view with router arrivals, allowing for poll timing.
Local pending callbacks do not measure QUIC bytes in flight. The public
[QUIC metadata](https://developer.apple.com/documentation/network/nwprotocolquic/metadata)
does not expose individual acknowledgements or the congestion window.

After teardown, the system log provided 27 host summaries and no client
summaries. The 13 missing host summaries correspond exactly to the 13
sessions with unread requests. All available summaries had zero
DATA_BLOCKED and STREAM_DATA_BLOCKED counts. Three probe timeouts
occurred in both finished and failed trials. [QUIC probe timeouts](https://www.rfc-editor.org/rfc/rfc9002.html#section-6.2)
are compatible with a recovery delay, but these data cannot establish
a particular timer, congestion-control decision or client-side cause.

The next diagnostic step would be to match client control writes to the
client's own transport reports and router ingress, especially in trials
like 24. Track complete recovery-frame delivery and sustained decode
after restoration separately from session survival.

## Reproduction

Run `python3 -Bu Benchmarks/experiment.py --mtu-1500` using the
[benchmark instructions](../docs/benchmarks.md#matched-recovery-experiment).
On 27 December 2026 the clean feature branch used Mac `100255b`,
DaylightKit `267b249` and iOS `ee3393d`, on an M4 Pro, Xcode 27.3 and
the iPhone 18 Pro simulator running iOS 27.3. The paired [UDP receive
limit](https://developer.apple.com/documentation/network/nwprotocolquic/options/maxudppayloadsize)
of 1,472 bytes allows 20 bytes of IPv4 and 8 of UDP headers. Across
401,301 measured arrivals the maximum payload was 1,472 bytes from the
host and 1,228 from the client. None exceeded the limit. The application
datagram size, router accounting and system MTU stayed unchanged.

The same reference-v2 workload used 1080p60 HEVC, a 5 Mbps video
ceiling, a 1 Mbps floor and silent stereo audio. Both directions started
at 100 Mbps with 10 ms RTT and a 250 ms FIFO. The cap applied from
5 to 13 s. The 1.5 Mbps path also held traffic both ways from 6 to
8.5 s. There was no injected random loss or jitter. Combined enabled
delivery-based pacing A, compact audio and smaller recovery frames.
Retry suppression and capacity probing stayed off. All seeds, policies
and trial order matched the previous schedule. No retries or exclusions.

The MTU limit and diagnostics changed together. Five repetitions per
group on loopback cannot isolate an MTU effect or predict physical 5G
performance. The pre-experiment revisions are Mac `66ccb71` and
DaylightKit `8c38b2e`. The iOS checkout did not change.
