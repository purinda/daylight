# Daylight streaming measurements

2026-12-26T08:00:42.306537+00:00 · Apple M4 Pro · iPhone 18 Pro simulator · 1920x1080 HEVC 60 fps 5000 kbps · reference-v2

daylight c91d753c16 | daylight-ios 3240d84ed8 | daylight-kit 35b4ca28c5

Trials recorded 30/30. Each column uses the median of completed trials, including per-trial percentiles, unless marked as a total, range, minimum or worst value.

## Stability and pacing

| Profile | Completed | Unexpected ends | Invalid | FPS | p95 interval ms | Worst gap ms | Gaps >250 ms | RTT ms | p95 queue ms |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| excellent-lan | 5/5 | 0 | 0 | 57.1 | 33.2 | 33.8 | 0 | 6.3 | 0.0 |
| typical-wifi | 5/5 | 0 | 0 | 55.9 | 33.3 | 34.5 | 0 | 21.5 | 4.0 |
| healthy-5g | 5/5 | 0 | 0 | 45.3 | 33.4 | 1466.8 | 10 | 154.2 | 80.0 |
| congested-5g | 5/5 | 0 | 0 | 30.7 | 50.0 | 3083.3 | 26 | 151.7 | 1350.0 |
| unstable-mobile | 5/5 | 0 | 0 | 18.9 | 100.2 | 4233.3 | 24 | 211.7 | 548.0 |
| long-distance | 5/5 | 0 | 0 | 46.4 | 33.4 | 666.7 | 5 | 304.3 | 116.0 |

Gaps over 250 ms are totals across all completed trials. FPS counts frames submitted to the renderer. Stalled time counts excess above 100 ms per gap.

## Media loss and recovery

| Profile | Missing media % | Skipped frames | Concealed audio | Total recoveries | Request to decode ms | p95 ms |
|---|---:|---:|---:|---:|---:|---:|
| excellent-lan | 0.00 | 0 | 0 | 0 | — | — |
| typical-wifi | 0.05 | 0 | 0 | 0 | — | — |
| healthy-5g | 0.06 | 0 | 11 | 6 | 820.0 | 820.0 |
| congested-5g | 0.75 | 63 | 58 | 13 | 1330.0 | 1896.0 |
| unstable-mobile | 9.17 | 202 | 22 | 17 | 988.0 | 2466.0 |
| long-distance | 0.06 | 0 | 4 | 5 | 433.0 | 433.0 |

Missing media comes from endpoint feedback. It can differ from the loss injected into the link. Only completed recoveries have timings. A dash means no sample. Small counts make p95 noisy.

## Encoder target and decoder queue

| Profile | Target kbps | Queue overflows | Pictures discarded | Decode failures |
|---|---:|---:|---:|---:|
| excellent-lan | 5000.0 | 0.0 | 0.0 | 0.0 |
| typical-wifi | 5000.0 | 0.0 | 0.0 | 0.0 |
| healthy-5g | 1000.0 | 1.0 | 37.0 | 0.0 |
| congested-5g | 1000.0 | 1.0 | 37.0 | 0.0 |
| unstable-mobile | 1000.0 | 1.0 | 47.0 | 0.0 |
| long-distance | 1000.0 | 2.0 | 80.0 | 0.0 |

Each trial uses the last available cumulative receiver counters, including warmup. Queue overflows count occasions when an incoming picture had no room to wait. Discarded pictures can also include those waiting for a keyframe.

## Responsiveness, fidelity and cost

| Profile | Startup ms | Excess stall ms | p95 cursor ms | p95 correction px | Luma dB | p95 host ms | Host CPU % | Client CPU % |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| excellent-lan | 583.1 | 0.0 | 0.155 | 1.00 | 70.4 | 15.4 | 22.6 | 35.2 |
| typical-wifi | 659.3 | 0.0 | 0.147 | 1.00 | 70.5 | 16.0 | 23.2 | 35.5 |
| healthy-5g | 1652.1 | 933.2 | 0.169 | 1.00 | 54.5 | 15.8 | 22.3 | 36.5 |
| congested-5g | 1666.9 | 4566.8 | 0.172 | 1.00 | 49.6 | 16.3 | 21.2 | 30.1 |
| unstable-mobile | 1852.4 | 7187.0 | 0.192 | 1.00 | 52.8 | 16.5 | 19.4 | 27.2 |
| long-distance | 2860.7 | 955.3 | 0.165 | 1.00 | 55.1 | 15.8 | 22.2 | 36.8 |

Cursor timing ends at the local UI update. Neither cursor nor frame timing confirms screen presentation. Luma PSNR covers fixed patches only. CPU uses 100% per core and includes test overhead.

## Trial variation and sample coverage

| Profile | FPS range | Min cursor moves % | Corrections | Patch samples | Pending frames replaced |
|---|---:|---:|---:|---:|---:|
| excellent-lan | 55.9–58.5 | 100.0 | 899 | 60 | 44 |
| typical-wifi | 55.3–58.5 | 100.0 | 891 | 60 | 61 |
| healthy-5g | 41.7–48.5 | 100.0 | 822 | 60 | 127 |
| congested-5g | 28.9–39.9 | 100.0 | 586 | 60 | 144 |
| unstable-mobile | 17.0–23.4 | 100.0 | 459 | 60 | 172 |
| long-distance | 44.9–50.1 | 100.0 | 806 | 60 | 131 |

Cursor coverage is the fraction of scheduled positions that moved the local pointer. Comparisons with less than 95% coverage omit cursor timing.

The host samples from the first frame through teardown. Client and network measurement start after warmup. These are synthetic links and a simulator. See docs/benchmarks.md for limits.

## Clock and moving detail

| Profile | Slots | Source skipped | Source repeats | Received IDs | Unmatched IDs | Repeats | Unreadable | Read % | Samples | Y dB | UV dB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| excellent-lan | 4493 | 1 | 1 | 4285 | 208 | 0 | 0 | 100.00 | 288 | 59.2 | 42.4 |
| typical-wifi | 4494 | 2 | 2 | 4242 | 252 | 0 | 0 | 100.00 | 285 | 58.1 | 42.4 |
| healthy-5g | 4639 | 410 | 9 | 3419 | 819 | 0 | 0 | 100.00 | 230 | 50.9 | 39.4 |
| congested-5g | 4591 | 989 | 4 | 2393 | 1213 | 0 | 0 | 100.00 | 161 | 48.2 | 36.8 |
| unstable-mobile | 4565 | 1151 | 4 | 1448 | 1970 | 0 | 0 | 100.00 | 98 | 48.5 | 38.0 |
| long-distance | 4648 | 353 | 0 | 3544 | 751 | 0 | 0 | 100.00 | 239 | 51.3 | 39.7 |

Counts are totals across completed trials. Read % is the lowest marker coverage. Y and UV are median moving-patch PSNR. Higher is better.

Attribution covers the first through last readable submitted ID in each trial. Source skipped counts 60 Hz slots never produced. Unmatched IDs were produced but never identified at submission. Unreadable markers widen the bounds. Check full-window gaps too. These counts cannot isolate packet loss or measure one-way latency.
