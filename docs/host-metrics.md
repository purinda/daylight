# Measuring an iPhone session on the Mac host

Use a locally signed, optimised build for comparisons. Debug builds also
contain the recorder. Distribution builds omit it. The runtime switch is
per process and off by default. Quit any other copy of Daylight first.

```sh
DAYLIGHT_PUBLIC_ORIGIN=https://api.daylight-rd.app DAYLIGHT_HOST_METRICS=1 \
  ./Scripts/build-app.sh release --local
log=$(mktemp "$PWD/.build/host-metrics.XXXXXXXX")
open -n --env DAYLIGHT_HOST_METRICS=1 --stdout "$log" \
  "$PWD/.build/daylight-host-app/release/Daylight.app"
tail -f "$log"
```

Choose Host This Mac and start hosting. Use the paired iPhone to make one
local connection over Wi-Fi, then disconnect, turn off Wi-Fi and connect
through the account on cellular. Confirm the iPhone's radio type yourself.
The Mac distinguishes the local and internet connection routes. It cannot
tell whether the peer used Wi-Fi, 4G or 5G. Keep display, codec, frame rate,
bitrate ceiling, device positions and on-screen activity comparable. Restore
Wi-Fi after testing. Quit the test build to stop recording new sessions.

A line of JSON appears at first picture, every 30 seconds, and at disconnect
or five minutes, whichever comes first. Each line is cumulative for that
session. Use the final line, never the average of the progress lines. After
five minutes the desktop keeps streaming. The recorder collects no screen
contents, input events, IP addresses, device identifiers or locations. The
file stays on this Mac. When enabled, the Mac asks the paired client for recovery timing over
the existing encrypted control stream. A supporting client returns a
four-byte timing message per completed recovery. Older clients ignore
the request. No information goes to the coordinator.

## Reading a result

- **roundTripMS** measures the time between the Mac scheduling a control
  ping and receiving its matching pong on the encrypted session. It includes
  queueing and both devices' scheduling. Only matched replies count. A new
  ping replaces an unanswered ping every two seconds and increments
  **missedPings**. A ping still pending at the end is excluded.
- **rttChangeMS** measures absolute differences between consecutive RTTs.
  A missed ping breaks the series. This describes RTT variation.
- **queueMS** comes from the client's media feedback. It estimates additional
  queueing above the recent minimum one-way delay. The clocks need no sync.
- **hostFrameMS** times the host's video work from scheduling the latest
  surface read until the encoder output reaches the sender queue. This
  excludes acquisition of the displayed screen, transmission, decoding
  and presentation. A frame dropped before output has no duration sample.
- **idleTicks** counts checks that intentionally skipped encoding an unchanged
  display. A stationary desktop should have many of these. **pacerSkippedTicks**
  counts checks deferred because queued video exceeded a frame interval.
  Neither counter measures missing packets or what the client presented.
- **keyframeSendMS** measures time from queuing a complete keyframe until
  the host hands its last datagram to the transport. Only completed samples
  after the initial picture count. **acceleratedKeyframes** counts keyframes
  that started with extra pacing headroom, including probes cut short.
- **keyframeBytes** measures compressed picture sizes before packetisation.
  **targetKbps** and **pacingKbps** sample the video target and base wire
  pacing rate at each feedback report. **stackBlockedMS** sums completed
  waits for a transport send slot, excluding time spent waiting for pacing.
- **requestToDecodeMS** runs on the client clock from the first unanswered
  keyframe request through decoding a picture at or beyond the requested
  frame. This includes retries and late repairs. It excludes display refresh.
- **missing** counts media datagram gaps through the highest sequence seen
  in the last report. Divide by **datagrams** for the estimated loss fraction.
  Late arrivals can fill gaps. The count excludes outstanding datagrams
  beyond the last reported sequence. **recoveredPackets** and **skippedFrames**
  are cumulative client counters. **concealedAudio** counts missing audio
  packets replaced by the client during playback. Missing fields mean no
  usable observations.

Distributions report the number of samples, the median (averaging the middle
pair for even counts) and the nearest-rank 95th and 99th percentiles. Compare like
measurements. RTT and host frame work cannot establish tap-to-display latency.

## Reporting a route

Use confirmed cities or regions volunteered by the testers. State straight-line
distance as an approximation between the two city centres. Routing, queuing,
carrier gateways and VPNs prevent inferring that distance from RTT alone.
A same-location cellular test demonstrates internet performance on that
network. It does not establish intercontinental performance.
