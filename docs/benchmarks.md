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
./Scripts/benchmark.sh --scenario delay-control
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

## Network profiles

The source of truth is [profiles.json](../Benchmarks/profiles.json).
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
