# Measuring Daylight

[Daylight](../README.md) · [Streaming paths](architecture.md#streaming-paths) · [Release tests](roadmap.md)

Build the following tools into the **first streaming build**. Use one Daylight
collector for everyday diagnosis and repeatable runs. All budgets below are
initial targets awaiting measurement.

## In the app

Open **View → Session Statistics** in a window or full screen. Show presented
fps, client video delay, frame gaps, drops, network estimates and audio
underruns for the last 30 seconds. Refresh once a second. Provide a keyboard
shortcut, VoiceOver labels, units and a text table alongside any graphs.
Opening the overlay must leave capture and pacing unchanged.

Expand a stage to see sample count, median, p95 and p99 for durations, plus
counts and rates for discrete events. Label values **measured on Mac**,
**host reported**, **estimated** or **unavailable**. Exclude missing samples
from percentiles, show coverage and flag small samples.

## Measurement boundaries

Timestamp local events on one monotonic Mac clock. Convert platform times
to that timebase only after verifying their units and origin. Assign each
incoming frame a session generation and sequence number. Carry it through
asynchronous decode, Metal submission and presentation, even if callbacks
arrive out of order. Start a fresh segment on reconnect, wake or mode change.
Use the [audited transport fields](moonlight-core.md#statistics) only as
supplemental data. Keep core assembly time separate from Daylight's callback
timings. Media timestamps cannot confirm display.

| Signal | What Daylight records |
| --- | --- |
| Local input | AppKit handler entry to routing decision, then to return from the transport enqueue call. Separate forwarded events, local actions and failures. This stops before network delivery. |
| Network | Show estimated RTT and smoothed deviation when available. Mark video packet jitter, exact loss and recovery counts unavailable on the audited core. Frame arrival variation includes host and scheduling effects. Never count a frame gap as packet loss. |
| Host | Keep any reported capture or processing durations separate. Never subtract timestamps from unsynchronised host and Mac clocks. |
| Decode and queues | From complete frame callback to decoder submission, submission to decoded buffer callback, then buffer ready to Metal commit. Sample queue depths and high-water marks. |
| Display | Measure Metal commit to actual [drawable presentation](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime). **Client video delay** spans receipt of a complete encoded frame to presentation of that same frame. Treat zero or missing presentation times as unconfirmed. GPU completion alone cannot confirm display. |
| Pacing | Count distinct presented frames per second and intervals between them. Track replacements, decode failures, render failures, repeats and unknown outcomes separately. Attribute each lost frame once, keeping upstream loss counters separate. |
| Audio | Measure packet callback to PCM ready, buffered milliseconds from ring occupancy and sample rate, and underruns or overruns. Estimate A/V drift only with a shared media timeline. |
| Resources | Sample process CPU time per elapsed second, memory footprint and available [GPU execution time](https://developer.apple.com/documentation/metal/mtlcommandbuffer/gpuendtime). State that 100% CPU means one fully occupied core. |

**True input-to-visible latency is unavailable from these client events.**
Neither RTT nor the first frame after input establishes when a specific change
became visible. Optionally film a physical input indicator and a deterministic
screen response together to validate end-to-end latency independently.

## Run a benchmark

1. Choose **Session → Run Benchmark**. Record the Daylight build, Mac model,
   OS, host build and encoder if known, network type, codec, bitrate, requested
   and decoded frame sizes, frame rate, display refresh, window mode and power
   state. Start with wired LAN, H.264 SDR at 1920×1080, 20 Mbps, 60 fps and
   a 60 Hz display.
2. Use the same versioned 60 fps motion clip playing on the host. Warm up for
   30 seconds and measure for two minutes. Run the guided input exercise
   separately with 100 manual key presses in a test editor. Never replay input.
   Flag interrupted runs or mode changes. Repeat three times per configuration.
3. Save summaries locally. Offer deletion and manual JSON export. Include schema
   version, workload, settings, durations, units, counts, coverage and
   percentiles. Compare matched Daylight runs side by side. Flag differences
   in setup and show the spread across repeats. Keep Wi-Fi and higher
   resolutions in separate groups.
4. Change one variable and repeat. If ready-to-commit delay rises while decode
   stays flat, try submitting earlier in the display cycle. Keep a change if the
   improvement exceeds run variation without worsening drops or audio.

## Cost and privacy

Use preallocated per-producer rings, counters and fixed-size histograms.
On overflow count lost measurements and continue streaming. No locks, heap
allocation, disk writes or waiting in the collection path. Aggregate off the
media threads. Discard raw samples after aggregation. Never record keystrokes,
pointer locations, clipboard contents, media, credentials or host addresses.
No automatic upload.

## Acceptance tests

- Feed known timestamps, reordered frames, missing presentations and a
  reconnect into the collector. Verify stage durations, percentile bins,
  missing counts and isolation between sessions. Induce one audio underrun
  and one frame replacement and check each appears once.
- Simulate a counter wrap and reconnect. Confirm unsupported video counters
  remain unavailable in the overlay and export, even during known packet loss.
- Force overflow and verify bounded memory and uninterrupted playback. Compare
  matched builds with collection enabled and disabled using an independent
  profiler. Target less than one additional percentage point of CPU use and
  no measurable increase in missed frames.
- Check keyboard and VoiceOver access, then compare a saved summary to its
  export. Verify that sensitive fields are absent and missing metrics retain
  their labels. Changing the refresh rate should flag an unmatched run.
