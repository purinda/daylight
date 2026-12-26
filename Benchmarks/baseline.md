# Daylight streaming baseline

Five 15-second trials per simulated link with the rolled-back stream settings.
The [method](../docs/benchmarks.md) explains the workload, timing boundaries
and [reference data](baseline.json). No physical iPhone or carrier network
was involved.

All five healthy 5G trials recorded a full decoder queue once, including
four trials with no skipped frames in the transport counters. The five runs
had six gaps over 250 ms and six completed keyframe recoveries. The totals
alone cannot establish whether each recovery caused a specific gap.

2026-12-26T07:01:51.510861+00:00 · Apple M4 Pro · iPhone 18 Pro simulator · 1920x1080 HEVC 60 fps 5000 kbps

daylight 79f5ba2acf | daylight-ios 3bc31ad378 | daylight-kit 35b4ca28c5

Trials recorded 30/30. Each column uses the median of completed trials, including per-trial percentiles, unless marked as a total, range, minimum or worst value.

## Stability and pacing

| Profile | Completed | Unexpected ends | Invalid | FPS | p95 interval ms | Worst gap ms | Gaps >250 ms | RTT ms | p95 queue ms |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| excellent-lan | 5/5 | 0 | 0 | 58.0 | 16.9 | 33.6 | 0 | 5.8 | 0.0 |
| typical-wifi | 5/5 | 0 | 0 | 58.5 | 16.9 | 34.0 | 0 | 21.3 | 4.0 |
| healthy-5g | 5/5 | 0 | 0 | 48.1 | 33.4 | 1150.2 | 6 | 152.7 | 95.0 |
| congested-5g | 5/5 | 0 | 0 | 32.4 | 50.1 | 3033.4 | 18 | 168.7 | 1165.0 |
| unstable-mobile | 5/5 | 0 | 0 | 20.9 | 100.0 | 3933.4 | 20 | 234.9 | 467.0 |
| long-distance | 5/5 | 0 | 0 | 48.6 | 33.4 | 667.3 | 5 | 305.6 | 110.0 |

Gaps over 250 ms are totals across all completed trials. FPS counts frames submitted to the renderer. Stalled time counts excess above 100 ms per gap.

## Media loss and recovery

| Profile | Missing media % | Skipped frames | Concealed audio | Total recoveries | Request to decode ms | p95 ms |
|---|---:|---:|---:|---:|---:|---:|
| excellent-lan | 0.00 | 0 | 0 | 0 | — | — |
| typical-wifi | 0.05 | 0 | 0 | 0 | — | — |
| healthy-5g | 0.07 | 0 | 16 | 6 | 807.0 | 811.0 |
| congested-5g | 2.05 | 101 | 49 | 12 | 1221.0 | 1684.0 |
| unstable-mobile | 8.28 | 229 | 29 | 17 | 1083.0 | 2317.0 |
| long-distance | 0.05 | 0 | 4 | 5 | 282.0 | 282.0 |

Missing media comes from endpoint feedback. It can differ from the loss injected into the link. Only completed recoveries have timings. A dash means no sample. Small counts make p95 noisy.

## Encoder target and decoder queue

| Profile | Target kbps | Queue overflows | Pictures discarded | Decode failures |
|---|---:|---:|---:|---:|
| excellent-lan | 5000.0 | 0.0 | 0.0 | 0.0 |
| typical-wifi | 5000.0 | 0.0 | 0.0 | 0.0 |
| healthy-5g | 1000.0 | 1.0 | 37.0 | 0.0 |
| congested-5g | 1000.0 | 1.0 | 37.0 | 0.0 |
| unstable-mobile | 1000.0 | 1.0 | 46.0 | 0.0 |
| long-distance | 1000.0 | 2.0 | 80.0 | 0.0 |

Each trial uses the last available cumulative receiver counters, including warmup. Queue overflows count occasions when an incoming picture had no room to wait. Discarded pictures can also include those waiting for a keyframe.

## Responsiveness, fidelity and cost

| Profile | Startup ms | Excess stall ms | p95 cursor ms | p95 correction px | Luma dB | p95 host ms | Host CPU % | Client CPU % |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| excellent-lan | 540.5 | 0.0 | 0.160 | 1.00 | 68.4 | 16.0 | 23.2 | 36.3 |
| typical-wifi | 636.3 | 0.0 | 0.159 | 1.00 | 68.4 | 15.8 | 22.3 | 36.1 |
| healthy-5g | 1684.3 | 783.9 | 0.179 | 1.00 | 60.1 | 15.8 | 23.0 | 37.0 |
| congested-5g | 1658.3 | 3817.0 | 0.185 | 1.00 | 57.5 | 16.0 | 20.1 | 31.3 |
| unstable-mobile | 1868.4 | 7117.6 | 0.187 | 1.00 | 58.6 | 16.0 | 18.9 | 27.2 |
| long-distance | 2829.3 | 767.4 | 0.176 | 1.00 | 59.9 | 16.0 | 22.3 | 37.1 |

Cursor timing ends at the local UI update. Neither cursor nor frame timing confirms screen presentation. Luma PSNR covers fixed patches only. CPU uses 100% per core and includes test overhead.

## Trial variation and sample coverage

| Profile | FPS range | Min cursor moves % | Corrections | Patch samples | Pending frames replaced |
|---|---:|---:|---:|---:|---:|
| excellent-lan | 56.1–59.6 | 100.0 | 898 | 60 | 29 |
| typical-wifi | 56.5–58.8 | 100.0 | 823 | 60 | 23 |
| healthy-5g | 42.9–51.1 | 100.0 | 834 | 60 | 113 |
| congested-5g | 29.9–35.0 | 100.0 | 574 | 60 | 145 |
| unstable-mobile | 15.9–27.6 | 100.0 | 475 | 60 | 170 |
| long-distance | 46.0–49.5 | 100.0 | 831 | 60 | 130 |

Cursor coverage is the fraction of scheduled positions that moved the local pointer. Comparisons with less than 95% coverage omit cursor timing.

The host samples from the first frame through teardown. Client and network measurement start after warmup. These are synthetic links and a simulator. See docs/benchmarks.md for limits.

## Separate 150-second healthy 5G trial

The [longer trial](healthy-5g-150s.json) ran past the two-minute mark and
ended on schedule. It averaged 50.6 frame submissions per second. Four gaps
exceeded 250 ms, with a maximum of 1.37 s. The receiver reported one decoder
queue overflow, 33 skipped pictures and three completed recoveries. Median
control RTT was 150.8 ms. This one run cannot rule out intermittent disconnects
on a physical cellular connection. It is excluded from the tables above.
