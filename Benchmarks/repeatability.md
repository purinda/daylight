# Repeatability and a clean-link test

On 26 December 2026 we repeated the [baseline](baseline.md) without
changing streaming behaviour. We used the same M4 Pro, iPhone 18 Pro
simulator, Xcode 27.3, iOS 27.3, HEVC 1080p60 and 5 Mbps ceiling. All
41 sessions ended on schedule. The [observations](repeatability.csv)
are per-trial aggregates for `scroll-v1`. Keep these separate from the
clock-driven scene and physical devices.

## What happens when only propagation delay changes?

We alternated five 15-second trials per link with 18 Mbps per direction,
no added jitter, no random drops and no outages. Both groups recorded
zero simulated queue drops and zero missing media datagrams in the
receiver feedback.

| Nominal RTT | Trials with gaps over 250 ms | Trials with decoder overflow | Median encoder target | Worst renderer gap |
|---|---:|---:|---:|---:|
| 20 ms | 0/5 | 0/5 | 5,000 kbps | 50 ms |
| 150 ms | 5/5 | 5/5 | 1,053 kbps | 817 ms |

Each 150 ms trial recorded one long gap and one overflow. This reproduces
the symptom with delay alone in this fixture. The measurements do not
establish the order of those events or the cause of a real device disconnect.
The target is the rate requested of the encoder. It does not measure the
capacity available on the link.

## How much do unchanged trials vary?

The ranges below show individual repeat minus original changes for the same
five seeds per profile. FPS counts renderer submissions. Gap counts are totals.

| Profile | Original median FPS | Repeat median FPS | Paired FPS range | Original gaps >250 ms | Repeat gaps >250 ms |
|---|---:|---:|---:|---:|---:|
| Excellent LAN | 58.0 | 57.2 | −5.1 to +2.1 | 0 | 0 |
| Typical Wi-Fi | 58.5 | 57.9 | −1.2 to +0.8 | 0 | 0 |
| Healthy 5G | 48.1 | 47.6 | −3.5 to +1.7 | 6 | 6 |
| Congested 5G | 32.4 | 32.7 | −6.2 to +1.8 | 18 | 20 |
| Unstable mobile | 20.9 | 22.7 | −2.2 to +6.3 | 20 | 16 |
| Long distance | 48.6 | 48.5 | −3.2 to +3.7 | 5 | 5 |

Individual changes went in both directions on every profile. Five pairs
describe observed variation and cannot establish a fixed pass threshold.
The separate 150-second healthy 5G repeat had three long gaps, a maximum
of 1.23 s and 50.8 FPS. Neither 150-second trial disconnected.

## Reproduce

Follow the [runner instructions](../docs/benchmarks.md). The short repeat
used Mac `5cd6cef`, the long repeat and delay experiment used `5021498`.
Both used iOS `626f684` and DaylightKit `35b4ca2`. There were no changes
to the host or client media path between these runs.

```sh
./Scripts/benchmark.sh --scenario all --compare baseline
./Scripts/benchmark.sh --scenario healthy-5g --duration 150 --repeats 1 \
  --compare Benchmarks/healthy-5g-150s.json
./Scripts/benchmark.sh --scenario delay-control
```
