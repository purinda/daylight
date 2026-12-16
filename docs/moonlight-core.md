# What the streaming core provides

[Daylight](../README.md) · [Architecture](architecture.md) · [Clipboard](clipboard.md) · [Desktop](desktop.md) · [Statistics](performance.md)

Source audit, 16 December 2026. These findings cover
[moonlight-common-c `bf0fe07`](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/Limelight.h),
Sunshine [stable `v2026.914.233613`](https://github.com/SunshineStream/Sunshine/blob/v2026.914.233613/src/nvhttp.cpp#L1691-L1704)
and [master `9ddaadc`](https://github.com/SunshineStream/Sunshine/blob/9ddaadcd2dd2b30b16aa48191b992dfd44fe4bb2/src/nvhttp.cpp#L1767-L1780).
No builds or runtime tests were performed. Recheck the affected decisions
when upgrading.

## Integration

Use the unchanged core with its pinned modified ENet (`dc2b340`) and nanors
(`5438d0e`). Follow the [CMake build](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/CMakeLists.txt#L8-L75)
with C11, Expat and OpenSSL. The [PSA pairing helpers](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/PlatformCrypto.c#L742-L855)
are stubs. [Global connection state](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/Connection.c#L3-L37)
limits Daylight to one stream per process. This design and an independent
clipboard companion need no core fork.

## Clipboard

Stock common-c exposes neither clipboard reception nor a general data channel.
[`LiSendUtf8TextEvent`](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/InputStream.c#L914-L956)
queues simulated keyboard input without confirming insertion. Neither audited
Sunshine route table above registers `/actions/clipboard`.

The pull request summaries refer to an older text-only design.
[Common-c #155](https://github.com/moonlight-stream/moonlight-common-c/pull/155)
now has [MIME offer, request and data callbacks](https://github.com/Wouze/moonlight-common-c/blob/d5f2dc67dcb472959f88ac9dc79227c27dab94cb/src/Limelight.h#L526-L546)
and [matching send functions](https://github.com/Wouze/moonlight-common-c/blob/d5f2dc67dcb472959f88ac9dc79227c27dab94cb/src/Limelight.h#L790-L797).
[Sunshine #5782](https://github.com/SunshineStream/Sunshine/pull/5782)
uses [X11 and XFixes](https://github.com/Wouze/Sunshine/blob/14e4226a69402b3ff720164922c3ee4f8725f77c/src/platform/linux/clipboard.cpp#L655-L675)
without native Wayland support. The proposals are unmerged, use different
core revisions and have not been tested together here. The first usable
desktop release requires [both directions](clipboard.md#acceptance-in-both-directions).
Use the opt-in plain-text companion until a compatible upstream capability
can be negotiated and verified.

## Picture and input

- Daylight 1.1.0 offers H.264 plus 8-bit HEVC Main in **Automatic** mode
  when the Mac supports hardware HEVC decode and Sunshine advertises
  [the corresponding codec bit](https://github.com/SunshineStream/Sunshine/blob/v2026.914.233613/src/nvhttp.cpp#L1172-L1182).
  The [core checks the RTSP offer](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/VideoFormats.c#L9-L66).
  Decode the format reported to the renderer. Both formats use SDR 4:2:0.
  Choose **H.264 only** before connecting to exclude HEVC.
- Send [key transitions](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/Limelight.h#L748-L764) for physical
  input. Daylight owns [shortcut profiles](desktop.md#where-keys-go), text
  composition, input release and macOS window behaviour.
- Keep the launch or resume mode consistent with [`STREAM_CONFIGURATION`](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/Connection.c#L255-L350)
  and the [requested viewport and fps](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/SdpGenerator.c#L196-L202).
  Resolution, bitrate and fps have no live setters. Reconnect to change them.
  [Sunshine can cap the encode size](https://github.com/SunshineStream/Sunshine/blob/9ddaadcd2dd2b30b16aa48191b992dfd44fe4bb2/src/rtsp.cpp#L1147-L1164).
  Fit the actual decoded frame when resizing the Mac window.
- Map the picture excluding local bars to `[0, W−1] × [0, H−1]` from the top
  left. Pass full decoded dimensions `W, H` as signed 16-bit values (2–32767) to
  [`LiSendMousePositionEvent`](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/InputStream.c#L675-L764).
  The core subtracts one on the wire. [Sunshine handles encoded padding and monitor offsets](https://github.com/SunshineStream/Sunshine/blob/9ddaadcd2dd2b30b16aa48191b992dfd44fe4bb2/src/input.cpp#L835-L883).
- [High-resolution scroll](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/Limelight.h#L883-L898)
  uses 120 units per detent on both axes. Daylight accumulates fractions
  and handles momentum. There is no independent cursor-shape callback.
- [Negotiated 4:4:4](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/VideoFormats.c#L9-L66)
  may improve coloured text. Verify host encoding and Mac hardware decoding
  before offering it. Retain 4:2:0 as the fallback.

## Statistics

The regular panel uses only the RTT estimate from this table, alongside
Daylight's decoded size and presented frame rate. The remaining fields
inform [debug diagnostics](performance.md#measurement-boundaries).

| Source | Interpretation for Daylight |
| --- | --- |
| [`DECODE_UNIT`](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/Limelight.h#L158-L209) | `enqueueTimeUs − receiveTimeUs` spans first buffer to assembly on the local core clock. `presentationTimeUs` is media time. `frameHostProcessingLatency` is host-reported in tenths of a millisecond, with zero meaning unavailable. |
| [`LiGetEstimatedRttInfo`](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/ControlStream.c#L1519-L1548) | On success, report cached RTT and [smoothed deviation](https://github.com/cgutman/enet/blob/dc2b340ad5014bdda041b331a118410569475e04/protocol.c#L870-L895) in ms. Neither measures video packet jitter. |
| [Pending frame counts](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/Limelight.h#L914-L926) | Direct submission bypasses the corresponding core queue. Measure Daylight's own video and audio queues independently. |
| [RTP counters](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/Limelight.h#L928-L956) | Compute deltas modulo 2³² per session. Reset the baseline on reconnect. The [video queue](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/RtpVideoQueue.c#L699-L724) counts declared block sizes. Its [stats reader](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/RtpVideoQueue.c#L813-L826) exposes four fields that never increment in this revision. |

Mark video `packetCountFecRecovered`, `packetCountFecFailed`, `packetCountOOS`
and `packetCountInvalid` **unavailable**. These counters establish neither zero
loss nor an exact loss rate. Validate any replacement against known packet
loss before enabling it in the debug inspector.
