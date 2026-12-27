# Reproducing the Daylight streaming baseline

Use these developer tests to compare a change against the rolled-back streaming
code. They exercise the Mac host and iOS client on one Apple silicon Mac. They
do not install anything on a phone, change Wi-Fi, throttle other applications
or contact the public coordinator.

The [baseline report](../Benchmarks/baseline.md) and [per-trial
reference](../Benchmarks/baseline.json) cover the six default profiles.
Streaming behaviour comes from Mac `9deaacf`, iOS `a8cc268` and DaylightKit
`35b4ca2`. The report identifies the instrumented builds. The reference
keeps per-trial aggregate measurements for matched comparisons and omits
the diagnostic event history. Keep this reference fixed while tuning.
See the [unchanged-build repeat and delay control](../Benchmarks/repeatability.md)
for examples of natural variation. The [timed video test](#timed-reference-stream)
has a separate [report](../Benchmarks/reference-v2.md) and
[reference](../Benchmarks/reference-v2.json).

## Quick start

Keep the existing checkouts as siblings named `daylight`, `daylight-ios` and `daylight-kit`.
The Mac host must have its [native dependencies](../README.md) built and the
iOS project needs its own GameStream dependencies. Use full Xcode, Swift,
Python 3.9 or newer and an existing booted iPhone 18 Pro simulator. If another
test owns it, use `--simulator 'iPhone 17'` and keep those results separate.
The tool never selects a physical device or creates a simulator.

```sh
# From the Mac repository
./Scripts/benchmark.sh --scenario all
./Scripts/benchmark.sh --workload reference-v2 --scenario all \
  --compare Benchmarks/reference-v2.json
./Scripts/benchmark.sh --workload reference-v2 --scenario healthy-5g \
  --duration 150 --repeats 1 --compare Benchmarks/reference-v2-150s.json
./Scripts/benchmark.sh --scenario delay-control
./Scripts/benchmark.sh --workload reference-v2 --scenario bandwidth-step \
  --duration 22 --repeats 2
./Scripts/benchmark.sh --scenario congested-5g --compare baseline
./Scripts/benchmark.sh --scenario unstable-mobile --repeats 1 --duration 20
./Scripts/benchmark.sh --scenario healthy-5g --repeats 1 --duration 150 \
  --compare Benchmarks/healthy-5g-150s.json
./Scripts/benchmark.sh --report Benchmarks/baseline.json
# Set RUN to the results folder printed by an earlier five-repeat run.
./Scripts/benchmark.sh --report "$RUN/results.json" --compare baseline
python3 -B -m unittest discover -s Benchmarks
```

The default is five trials per profile and 15 measured seconds per trial.
A run also spends time building, launching, pairing, warming up and stopping.
The CLI accepts 1–20 trials and 12–180 measured seconds. A single trial can
verify wiring but is too short to rank builds. The simulator and host share
hardware. Keep the Mac awake, close heavy workloads and run serially.

Results go to `.build/benchmarks/<run>/`. Read `report.md` for a summary,
`results.json` for per-trial observations and `comparison.md` for paired
changes when a reference is supplied. `--report` reads existing measurements
without launching either app. Each run records commit IDs, checkout status,
OS, CPU, simulator, toolchain, network parameters, codec and timing settings.
Use clean trees for a reproducible reference. Never pool physical-device
results with simulator trials.

## What the tests run

1. The runner builds the release Mac test bundle with `DAYLIGHT_HOST_METRICS`
   and the iOS simulator test target with Swift optimisation enabled and
   `DAYLIGHT_SESSION_DIAGNOSTICS`. The iOS debug configuration keeps the
   test app shell on stand-in services. The fixture explicitly opens the real
   direct connection with an in-memory identity.
2. Each trial starts fresh processes. The host only listens on loopback.
   Pairing, invitation handling, the encrypted connection, video encoding,
   transport feedback, decoding, cursor reports and renderer submission all
   run through Daylight code. Local stand-ins handle account and STUN requests.
   Every profile uses the same **internet streaming path**, including the LAN
   and Wi-Fi delay presets. This isolates link quality from mode changes.
3. A generated 1920 × 1080 desktop scrolls text, rules and charts by three
   rows per supplied picture. It has fixed luma patches and silent stereo
   sound. Work is driven by frame requests, so a throttled sender scrolls
   less wall-clock distance. No user display or physical input is read.
4. The client requests HEVC, 60 fps and a 5 Mbps ceiling. Adaptive bitrate
   remains in control. It waits for at least 10 decoded pictures and a
   cursor. A handshake starts the timed router events. A triangular touch
   stroke at 60 samples/s drives the trackpad and synthetic host pointer.
   The input sink has no system access. File sharing is off for this test.
5. The receiver writes its ending asynchronously. XCTest waits for the
   matching attempt ID. The runner joins the endpoint reports, checks the
   stream negotiation and packet accounting, and discards the temporary
   pairing directory. The aggregate report contains no PINs, addresses,
   pointer coordinates, account details or captured pixels.

## Timed reference stream

Select `--workload reference-v2` for the clock-driven scene. The default
`scroll-v1` still advances the scene once per surface request. The runner
rejects cross-workload comparisons. The source always has the same dimensions
and follows the same motion at a given time. Encoded byte counts vary with
content, compression and rate adaptation.

The Mac starts a monotonic clock when it produces the first surface. A
scene tick is the elapsed time rounded to the nearest 1/60 second. Each
successful surface also gets a unique, consecutive picture number starting
at zero. The source records the tick at that index. A stall can jump ahead
in the scene. Two pulls in the same time slot produce separate pictures
with the same tick. A version that rounded down on every tick proved too
sensitive to small fluctuations in the time of a pull.

The simulated desktop scrolls three pixel rows per tick and moves a white
playhead eight pixels per tick. A 48-bit marker spans 48 cells, each 16 pixels
wide, starting at (600, 24). Each cell has an inverted copy below it. The
six bytes in order are the signature `D7`, two bytes of picture number,
two bytes of tick, and the XOR of the four data bytes with `A5`. Both
16-bit fields are big-endian. The marker is part of the encoded picture.
Transport messages and the streaming protocol are unchanged.

The simulator reads the marker on the pixel buffer at renderer submission.
Insufficient contrast, an unknown signature or a failed check marks the
submission unreadable. Each readable ID and tick must match the source log.
The runner uses the first and last recognised pictures as its boundaries.

- **Source skipped** counts clock slots with no generated picture in the
  common span. **Source repeats** counts additional pictures at a tick.
- **Received IDs** counts distinct pictures submitted to the renderer.
  **Repeats** counts subsequent submissions of an already seen ID.
  **Unmatched IDs** counts generated pictures missing at submission. This
  can include frames discarded before encoding, in transit, while decoding
  or by the renderer's pacing logic. It is not a packet loss count.
- **Read %** is the lowest percentage of readable markers among completed
  trials. An unreadable marker inside the span might explain one unmatched
  picture. The report shows lower and upper bounds and suppresses paired
  picture comparisons when coverage is incomplete.
- **Y dB and UV dB** score moving luma and colour detail separately. Once
  per 15 submissions, compare one luma value and its chroma pair per 4 × 4
  cell in the 384 × 64 patch at (1424, 24) with the expected pattern for
  the tick. Offset samples by row and rotate across all 16 sites. The
  moving patch shifts two pixels each tick. PSNR uses video-range peaks of
  219 for luma and 224 for chroma, with a 100 dB cap. Higher values indicate
  more faithful reproduction in this patch only.

For example, if the Mac generates ticks 17, 18, 18 and 20, that is one
source repeat and one skipped slot. If the iPhone sees pictures 0, 1 and 3,
the second picture of tick 18 is unmatched. The skipped slot at tick 19
does not count as a missing transmission.

The matched span can cover more or less than 900 ticks during a 15-second
run because queued frames take time to arrive. A freeze at the end can
shorten that span. Compare the change in span and the full-window stall
time alongside the rates. The runner divides skipped slots by matched
slots, unmatched pictures by generated pictures, and repeated submissions
by all submissions, then reports paired changes in percentage points.
Picture matching works without synchronised clocks. It cannot measure
physical presentation time.

### Long simulator check

The [150-second timed run](../Benchmarks/reference-v2-150s.json) on the
healthy 5G profile completed on schedule. It averaged 49.9 submissions/s.
Seven gaps exceeded 250 ms and the longest lasted 1.63 seconds. The
decoder reported one queue overflow. The gap count and the overflow count
measure different events. This trial cannot establish why a physical
phone disconnected.

The first and last markers spanned 9,024 ticks. The Mac skipped 314 ticks
and generated 8,710 distinct pictures in that span. All 7,480 submitted
pictures had readable markers. The counters cannot tell us where each of
the other 1,230 pictures dropped out of the pipeline. Run the long check
separately from the five short trials per profile.

### iPhone runs on Wi-Fi and 5G

Install the two development-signed reference builds together. They use
the same app identifiers and pairings as the regular builds. The Mac
offers only **Reference stream**. Both ends require test launch version
`0xf2` before playback. Regular builds use version 1 and cannot join
these sessions. Sunshine and legacy GameStream launches are unavailable.
The Mac sends synthetic video and, if allowed, silence. The test skips
the real display, remote input, clipboard and files. Nothing changes the
device's stored grants or picture preferences.

Both reference routes now use [A+B](../Benchmarks/congestion.md) after
the initial keyframe. The Mac gates video on delivery progress and lowers
the video and audio budgets during congestion. Install the matching iOS
reference build with DaylightKit compact Opus support. The phone needs
no launch environment variables. The five-second picture watchdog and
device transport settings are unchanged. The 1,500-byte IPv4 fixture
limit applies only to the synthetic router in the simulator experiment.

From the Mac checkout with the sibling projects on matching revisions,
set `DAYLIGHT_PUBLIC_ORIGIN` to the usual account service HTTPS origin
and `DEVELOPMENT_TEAM` to the local Apple developer team. These commands
build locally. They do not install or distribute either app.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
python3 -B Benchmarks/test_device_flow.py
DAYLIGHT_HOST_METRICS=1 DAYLIGHT_REFERENCE_STREAM=1 ./Scripts/build-app.sh release --local
(cd ../daylight-ios && xcodebuild build -project Daylight.xcodeproj -scheme Daylight \
  -configuration Release -destination 'generic/platform=iOS' -derivedDataPath build/Device \
  -disableAutomaticPackageResolution DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  DAYLIGHT_ACCOUNT_ORIGIN="$DAYLIGHT_PUBLIC_ORIGIN" \
  'OTHER_SWIFT_FLAGS=$(inherited) -DDAYLIGHT_SESSION_DIAGNOSTICS -DDAYLIGHT_REFERENCE_STREAM')
```

The integration check uses the existing iPhone 18 Pro simulator and
an isolated loopback Mac. Both routes use a five-second timer. These
diagnostic fixtures verify actual rendering and trace alignment, and
their short runs are excluded from physical measurements. The Mac app
is built in `.build/daylight-host-app/reference`. The signed iOS app is
under `build/Device/Build/Products/Release-iphoneos` in the iOS checkout.
To return to regular streaming, build and reinstall both apps without
the reference flags. Keep the same account origin and signing identities.

1. Record the device, OS and build revisions. In **Host This Mac** on the
   paired Mac, enable **Show on Local Network** for the test and start
   hosting. For Wi-Fi, select it under **On this
   network**. For 5G, disable Wi-Fi, check the cellular indicator, then
   use **On your account**. Record the actual session path at both ends.
2. Keep Daylight in the foreground. The iPhone starts the 150-second timer
   on connection, keeps the screen awake during the run, then returns to
   the Mac list. Disconnect ends a run early. Each reconnect is a new
   attempt. The host also limits each playing session to 165 seconds.
3. Rejoin Wi-Fi, unlock the phone and run the report below using its ID
   from `xcrun devicectl list devices`. Stop hosting after testing.

```sh
python3 -B Benchmarks/field.py --phone "$DEVICE_ID"
```

Each app writes one JSON file per attempt in its own
`Library/Caches/DaylightBenchmarks` directory. The Mac records a stream
once it ends. iOS records a provisional interrupted attempt, then replaces
it with the actual outcome. Caches are local and the OS may purge them.
The reader fetches only the phone's benchmark directory into temporary
storage. It compares route, format, start times within ten seconds and
all readable picture markers. Each host trace can match only one run.
Keep both device clocks on automatic time. Failed and incomplete attempts
stay in the report without full-duration scores. If a full run has no
unique match, its iPhone submission rate and gaps are still valid. The
report withholds host, delivery and picture quality scores in that case.

New Mac traces include a `recovery` summary. Check `bufferGuard` and
`emergencyBudget` to verify the enabled policies. Zero pauses and zero
emergency entries mean the policies did not need to intervene. Compare
`guardPauses` with `guardResumes` and `emergencyEntries` with
`emergencyExits` to see whether recovery was still active at the end.
`discardedVideoPackets` counts only unsent video. `minimumVideoKbps`
is the lowest requested rate on a budgeted picture, or zero if none
was queued. Older traces have no recovery summary.

The phone logs its first decoder pixel format (FourCC), conversion count,
sampling time and unreadable marker reasons. Hardware decoders can deliver
compressed surfaces such as `&8v0`. The benchmark reads these through
VideoToolbox on a worker with at most two submissions in flight. A full
queue leaves an unknown marker at the original position and increments
the dropped sample count. That count measures the reader's capacity.
It cannot establish packet loss or a dropped video frame.

The route (local or internet) and the starting network interface are
separate observations. A cellular interface alone cannot establish the
radio generation.

One pair checks the procedure. For comparisons between builds, repeat on
the same device and route, alternating build order. Local discovery and
account connections exercise different paths. A Wi-Fi versus 5G difference
alone cannot be attributed to the radio. A 5 Mbps video target sustained
for 150 seconds is about 94 MB of video before transport overhead and
recovery traffic. It is not a cap on cellular usage.

## Network profiles

The six default profiles live in [profiles.json](../Benchmarks/profiles.json).
These are reproducible stress cases, not population estimates for a carrier.
Delay is split between directions. Capacity is in Mbps per direction.
Jitter is the maximum one-way variation in ms. Loss applies to packets.

| Profile | RTT ms | Jitter ms | Capacity | Loss | Scheduled condition |
|---|---:|---:|---:|---:|---|
| excellent-lan | 5 | 0 | 100 | 0% | Steady |
| typical-wifi | 20 | 3 | 40 | 0.05% | Steady |
| healthy-5g | 150 | 12 | 18 | 0.1% | Steady |
| congested-5g | 150 | 16 | 18 | 0.1% | 1.5 Mbps at 3–7 s. Loss rises to 2% at 3.5–4 and 8–8.4 s |
| unstable-mobile | 175 | 35 | 12 | 0.3% | Blackouts at 4–5.4 and 9.5–10 s |
| long-distance | 300 | 10 | 18 | 0.1% | Steady |

The separate `delay-control` experiment alternates clean 20 ms and 150 ms
links at 18 Mbps per direction. It uses identical content, duration and
settings with zero injected loss, jitter or outages. Check the router's
`queueDrops` and the receiver's missing media before drawing conclusions.
These two profiles stay out of `all` and the original baseline. To repeat
the experiment, compare against the previous delay-control results file.

The two test routers shape encrypted UDP traffic in both directions. During
setup they add base propagation delay only. After warmup, each direction
has its own FIFO, per-datagram serialisation and a 250 ms transmission
queue limit. The pending queue is also bounded to 4,096 datagrams. Jitter
is interpolated between 100 ms samples. The model preserves ordering.
Outages drop new arrivals. Datagrams already in flight can still arrive.
Delay and loss use deterministic counters. Each repeat uses a separate
counter range. The profile order rotates by one per round. Two real QUIC
runs can produce different packet counts, so the same seed guarantees the
same impairment decisions only for identical input traces.

### Sudden bandwidth changes

The optional `bandwidth-step` experiment starts at 100 Mbps per direction,
10 ms RTT, zero jitter and zero random loss. The negotiated video ceiling
stays at 5 Mbps. Each trial lasts at least 15 seconds. A 22-second trial
allows nine seconds to observe recovery after the longer bottleneck.

| Profile | Capacity from second 5 | Return to 100 Mbps | Delivery pause |
|---|---|---|---|
| steady-100m | 100 Mbps | Already at 100 Mbps | None |
| step-1500k | 1.5 Mbps | 13 s | None |
| step-500k | 500 kbps | 13 s | None |
| hold-2500ms | 100 Mbps | Already at 100 Mbps | 6–8.5 s |
| step-1500k-hold | 1.5 Mbps | 13 s | 6–8.5 s |
| brief-500k | 500 kbps | 8.5 s | None |
| brief-1500k-hold | 1.5 Mbps | 8.5 s | 6–8.5 s |

The pause holds packets in both directions after serialisation. At the
end of the pause, buffered packets are released in order. The 250 ms
transmission queue and the pending packet limit still apply. Check
`heldPackets`, `queueDrops` and actual receiver loss separately. The test
exercises the internet transport on loopback. It cannot establish what
happened on a particular Wi-Fi or cellular network.

The sender response table includes unexpected endings. In `results.json`,
`sender.rateSamples` records the video target and cumulative counts for
pictures, held ticks, keyframe requests, force attempts and encoded
keyframes. Samples start when the link is armed and follow a 250 ms
schedule. The first cut time is the first observation below the starting
target. A change can precede that observation. Subtract the first counts
to exclude setup and ignore samples after the client measurement window.
The encoder target alone cannot tell you the wire rate or whether the
client received a complete picture.

### Matched recovery experiment

Run the [40-trial experiment](../Benchmarks/keyframe-recovery.md) from the Mac checkout
using the existing booted simulator and matching DaylightKit diagnostics.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
python3 -Bu Benchmarks/experiment.py
# Use the directory printed by the runner for RUN.
python3 -B Benchmarks/experiment.py --report "$RUN/results.json"
python3 -Bu Benchmarks/experiment.py --resume "$RUN"
```

Use `python3 -Bu Benchmarks/experiment.py --independent` for the
[50-trial follow-up](../Benchmarks/independent-recovery.md). It runs compact
audio and smaller recovery frames separately against the baseline. The
capacity probe compares against delivery-based pacing (A). The retry policy
(B) is off. Check `compactPackets`, `smallRecoverySubmissions` and
`capacityProbes` in the CSV to see which policies actually activated.
A zero means the corresponding change never ran in that trial. The same
report and resume commands work for either experiment.

For the [40-trial combination](../Benchmarks/combined-recovery.md) use
`python3 -Bu Benchmarks/experiment.py --combined`. This requires matching
control diagnostics in DaylightKit. The runner checks the two directional
UDP totals, local write accounting and host control reads. Inspect the raw
`network.directions` for 250 ms buckets. Direction 0 originates at the client
and 1 at the host. The CSV records request and report counts across the
whole session. Those counts can include warmup, while `requests` covers the
armed sender trace only. A processed write is a local completion. Use
`requestsRead` to check what reached the host's control stream.

For the [same schedule with a 1,500-byte IPv4 MTU](../Benchmarks/mtu-recovery.md),
run `python3 -Bu Benchmarks/experiment.py --mtu-1500`. Both benchmark
peers advertise a maximum UDP payload of 1,472 bytes on IPv4 loopback.
The router measures arrivals before applying queue drops. Any oversized
packet invalidates that trial. No system interface setting changes.

In these trials, `sender.rateSamples` reports cumulative media bytes and
datagrams handed to the stack. `localPending` counts callbacks still due
at each poll. In `sender.quic`, use one flow for transport counters because
the two views share a connection. Application bytes are specific to each
flow. Compare media `sentPackets` with arrivals in `network.directions[1]`.
Compare control `applicationReceivedBytes` with the host's reads. Check
`fromMs` and `toMs` since asynchronous samples can slip across bucket
boundaries. Each trial ends without waiting for outstanding reports.

The three CSV columns ending in `AfterHold` cover the first second after
the pause. Router bins cover 8,500 to 9,500 ms, exclusive of the end.
The two host measurements require polls within 50 ms after both boundaries.
Only contiguous QUIC reports qualify. Blank means unavailable or inapplicable.
The runner also checks the finished test host's QUIC summary in the macOS
log. Only numeric fields go into `host.quicSummary`. A blank `hostPTOs`
means the probe-timeout total was unavailable.

To [trace recovery in both directions](../Benchmarks/client-recovery.md),
run `python3 -Bu Benchmarks/experiment.py --client-trace`. This repeats
`--mtu-1500` in the same order with the matching DaylightKit build. It
adds client transfer reports and matches each host recovery picture
to valid video fragments received by the simulator. No payloads are saved.

To [compare the buffer guard and emergency budget](../Benchmarks/congestion.md),
run `python3 -Bu Benchmarks/experiment.py --congestion`. This repeats the
client trace schedule with baseline, buffer (A), emergency (B) and both.
These labels apply only to this comparison. The older A and B flags stay
off. The session CSV adds guard pauses, discarded packets, emergency
transitions and encoder budget counters. A partial keyframe handoff can
include a deliberate discard. Check the guard counters before attributing
missing fragments to the network.

The simulator and router run on the same Mac. Subtract each
`receiver.clientQUIC` sample's `fromAgeMs` and `toAgeMs` from
`receiver.endOnRouterMs` to put it on the router timeline. Client
application bytes refer to the control stream. IP counts can include
other traffic on the connection. `clientSilentMs` is the longest series
of contiguous reports with positive application sends and zero outbound
packets. `unreadDuringSilence` counts unread requests whose local write
completed in those intervals, using differences in cumulative counters.
`sampledUnread` excludes gaps and incomplete final intervals. The receiver
log remains bounded at 64 KiB. A truncated trace invalidates the trial.

`frames.csv` has one row per queued recovery picture and uses one-based
trial numbers. `required` is the data packet count. `released` includes
parity. `shortfall` is the number of missing usable fragments after
accounting for each block separately. A missing block contributes its
full data requirement. A complete handoff can still have zero recorded
arrivals. Trailing parity after successful assembly does not count as late.

The runner verifies the selected policy flags in each sender trace. It writes
`summary.md`, `results.json` and `recovery.csv` under the printed directory.
The CSV includes valid trials with early endings and omits invalid attempts.
Check the summary for invalid counts. Exit 2 indicates observed disconnects.
Resuming requires matching source revisions and fixture settings. Keep the
checkouts clean for comparisons.

Sender times are milliseconds since arming. Receiver times are ages at
teardown. Match keyframes by picture number across endpoints. Compare
durations within each endpoint's own clock. The host counts video and
audio bytes released to QUIC, including parity and excluding QUIC overhead.
The receiver records assembly and decoder wait states separately.

## Interpreting an observation

- **Stability** counts unexpected endings separately from incomplete trials.
  Exit code 1 means a harness, setup, validation or comparison error. Exit
  code 2 means an observed unexpected end in an otherwise valid set. A sample
  that never connects is a failed trial. Keep the failure visible.
- **Video** counts accepted decoder callbacks, pending frames replaced by
  newer ones and actual calls to enqueue a frame. FPS means renderer
  submissions per measured second. Intervals exclude the first and last
  partial gaps. Stall counts include those boundaries. Each gap over 100 ms
  contributes only its excess over 100 ms to stalled time. A long freeze
  can disappear from p95. Check the maximum and count over 250 ms too.
- **Cursor** measures elapsed time inside a synthetic movement that actually
  changes the local cursor model. Corrections measure the distance the cursor
  moves when pending input is reconciled with the host. One logical unit in
  the fixture is one host pixel. Check movement and correction sample counts
  alongside p95. The comparison suppresses cursor timing if fewer than 95%
  of scheduled moves changed the pointer in any matched trial. This is a
  coverage guard, not a performance target. No actual touch, display scanout
  or human reaction is timed.
- **Image fidelity** samples eight static video-range grayscale tiles from
  the renderer four times a second. The luma PSNR peak is 219 and the score
  caps at 100 dB. This detects level errors and compression artefacts in
  the tiles. It cannot establish text legibility, colour fidelity or quality
  of the entire moving picture.
- **Network** distinguishes injected loss across both directions from
  [media gaps and control RTT](host-metrics.md) reported by the endpoints.
  Host collection starts at the first frame and ends at teardown. Client and
  router counters start after warmup. RTT is sampled about every two seconds.
  Percentiles of only a few pings or recoveries are noisy. A missing recovery
  time means no completed sample was available.
- **Decoder queue** reports cumulative overflow events, discarded pictures
  and decode failures from the last available receiver report. They include
  warmup. A full queue can force a wait for a fresh keyframe even when the
  transport reports no skipped pictures. Timing and counts can suggest
  causes to test but cannot attribute an individual stall to an overflow.
  Target bitrate is sampled from host feedback and can fall below the
  requested ceiling.
- **Cost** gives each process's CPU as a percentage of one core and its
  peak resident memory since launch. Host CPU includes the test routers.
  Surface preparation measures building synthetic frames. It excludes real
  screen capture. Audio concealment is a transport counter for synthetic
  silence. These tests do not measure GPU cost, speaker output or battery.

## Deciding whether a change helped

Change one variable. Name the primary metric and the unacceptable regressions
before running. Use identical profile definitions, duration, seeds, simulator
and toolchain. Compare candidate minus reference for each matched seed.
Look at the median and the full range. If signs disagree or the change is
smaller than normal run-to-run variation, repeat before drawing a conclusion.
Reject new disconnects or unexplained missing measurements. Check stalls,
cursor accuracy, image quality and CPU even when throughput improves.

For a connection-lifetime fix, run a separate 150-second trial and follow up
on a physical device. The five short trials cannot validate a two-minute
timeout. Scheduled events run once, even in a longer trial. Keep the long run
out of the short comparison and pass its results path as `--compare` when
repeating the same duration, profile and seed. For actual
finger-to-screen latency, independently time a physical input and a visible
response on the device. Rendering callbacks alone cannot supply that value.
