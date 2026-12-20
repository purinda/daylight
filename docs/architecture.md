# Client architecture

[Daylight](../README.md) · [Desktop behaviour](desktop.md) · [Validation](roadmap.md) · [Embedded host](host-architecture.md)

## Why Swift and a small C boundary

Use Swift for the macOS client. SwiftUI suits saved hosts, pairing screens and
settings. An AppKit window gives direct control of keyboard events, pointer
capture, backing scale and Spaces. Keep window management on the main thread
and move media work off it. Swift versus C++ or Rust is unbenchmarked here.
Profile the actual pipeline before moving work across another language boundary.

Use [moonlight-common-c](https://github.com/moonlight-stream/moonlight-common-c)
for GameStream transport, packet recovery, media callbacks and input. Start
with the [audited core and its submodule pins](moonlight-core.md#integration).
Its modified ENet has incompatible API and ABI changes for IPv6 and
retransmission. Keep a thin C bridge for callback lifetimes, buffer ownership
and mapping errors into Swift.
[Moonlight Qt](https://github.com/moonlight-stream/moonlight-qt) is a protocol
and behaviour reference. A Mac-only app can use native views and media APIs
without taking on Qt, SDL or the full FFmpeg rendering stack.

Daylight is licensed under [GPLv3 only](../LICENSE). The app bundles
Daylight’s licence alongside the [Moonlight core’s licence](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/LICENSE.txt)
and the other dependency notices. See [licence and source](../README.md#licence-and-source)
for the matching release source and build instructions.

## From address to first frame

One session controller serialises lifecycle transitions. It reports pairing,
starting, streaming, reconnecting and failure states to the UI. See the
[core API](https://github.com/moonlight-stream/moonlight-common-c/blob/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b/src/Limelight.h)
and Qt's [pairing loop](https://github.com/moonlight-stream/moonlight-qt/blob/master/app/backend/nvpairingmanager.cpp),
[HTTP client](https://github.com/moonlight-stream/moonlight-qt/blob/master/app/backend/nvhttp.cpp)
and [stream startup](https://github.com/moonlight-stream/moonlight-qt/blob/master/app/streaming/session.cpp).

1. Query `/serverinfo` at the selected address. Treat discovery data as
   untrusted. Generate a client identity and store the private key in
   [Keychain](https://developer.apple.com/documentation/security/keychain-services).
   Show a one-time pairing PIN for entry in Sunshine.
2. Allocate the C pairing context. While `LiNextPairingStep` returns
   `LI_PS_SEND_REQ`, Swift performs the specified HTTP or HTTPS request and
   passes the response body back. Honour the requested method and timeout.
   Use the client identity and temporary host certificate pin for pairing TLS.
   Persist that pin only on `LI_PS_OK`. On cancellation or transport failure,
   feed the failure back for cleanup. Free requests and context on all paths.
3. For all paired requests, verify the saved host pin and present the client
   certificate over HTTPS. Stop on identity change and require deliberate re-pairing.
   Fetch `/applist` and check what is already running. Never replace a different
   running app silently. **Forget Host** removes local trust and companion grants.
4. Select a mutually supported mode and generate fresh input key material.
   Send `/launch` or `/resume` over authenticated HTTPS. Pass the same stream
   configuration, server details and returned RTSP session URL when available
   to `LiStartConnection` with the media and connection callbacks.
   Exclude PINs, keys, query strings, input and response bodies from diagnostics.

## Streaming paths

| Path | Proposed responsibilities |
| --- | --- |
| Input | AppKit resolves [local shortcuts and profiles](desktop.md) first. An ordered sender forwards key transitions, pointer positions and high-resolution scroll events through the core without waiting for a frame. |
| Decode | Offer H.264 and, where [supported](moonlight-core.md#picture-and-input), HEVC Main. The renderer setup callback selects the Annex B parser. Copy borrowed bytes before returning. Build a format description from SPS/PPS plus VPS for HEVC and submit length-prefixed samples to [VideoToolbox](https://developer.apple.com/documentation/videotoolbox/vtdecompressionsession). Request a keyframe after a decode failure. |
| Render | Map decoded Core Video pixel buffers to Metal textures with [CVMetalTextureCache](https://developer.apple.com/documentation/corevideo/cvmetaltexturecache) to avoid copying decoded frames through the CPU. Convert colour and scale on the GPU. Retain surfaces through GPU completion. |
| Presentation | Drive presentation from the display clock. Hold at most one ready decoded frame, replacing stale output with newer frames. Bound in-flight decode work. Preserve compressed reference dependencies and request a keyframe after loss of decoder state. Prefer a repeated frame over steadily increasing latency. |
| Audio | Decode negotiated [Opus multistream](https://www.opus-codec.org/docs/opus_api-1.5/group__opus__multistream.html) packets with libopus into a bounded PCM ring. Core Audio pulls samples without waiting, allocating or logging. Start with stereo. Count underruns, watch A/V drift and refill after output changes. |

Implementation references include Qt's [Metal renderer](https://github.com/moonlight-stream/moonlight-qt/blob/master/app/streaming/video/ffmpeg-renderers/vt_metal.mm)
for texture lifetimes and Moonlight iOS's [VideoDecoderRenderer](https://github.com/moonlight-stream/moonlight-ios/blob/master/Limelight/Stream/VideoDecoderRenderer.m)
for sample preparation.

## Session services

**Fullscreen transitions** leave the exit frame to AppKit. Clear the
video aspect lock with 1 × 1 content resize increments on entry. Setting
a zero aspect ratio can leave AppKit in ratio mode with a zero denominator.
On exit, wait until the native notification returns before refitting the
latest picture or restoring the picker. Cancel pending work on reentry
or window close.

**Clipboard routing** chooses one path per explicit gesture in a
captured stream. When SSH is unavailable, ⌘C follows the selected keyboard profile.
⌘V reads eligible Mac text only if typed paste is enabled. Preflight
the entire [typed paste](clipboard.md#sunshine-text-input) as US keyboard
input, at most 1,024 bytes. Keep confirmation metadata for line breaks
and tabs without retaining text. Send paced, balanced key events while
the same session has focus. Stop on user input, loss of capture or a
failed send. Only local acceptance is observable.

Store the clipboard username and startup choice per Sunshine UUID, scoped
to the saved endpoint. Reconnect only after authenticated stream startup.
An explicit enable action can enroll a new SSH host key. Enabling in
Settings before streaming allows first use on the next attempt only.
Subsequent automatic connections require existing trust. Respect
OpenSSH trust records and save new keys in Daylight’s own local storage.
Fail closed on changed or revoked keys or a storage error. See
[SSH trust and first contact](clipboard.md#first-use-ssh).

With SSH ready, route ⌘C through the temporary helper to NSPasteboard.
Route ⌘V from NSPasteboard to the Linux clipboard and wait for acknowledgement
before forwarding paste. Serialise [clipboard transactions](clipboard.md)
off the media queues. Cancel on focus loss. An SSH write failure must never
trigger typed input for the same gesture.

**[Session statistics](performance.md)** read the decoded size, presented
frame count and estimated network round trip while the panel is visible.
Compile detailed instrumentation, benchmarks and export only into debug
builds, starting with the first stream. In those builds a background worker
correlates bounded timing samples off the media threads.

## Ending a session

Run blocking start and stop on a dedicated worker. Allow one connection at a
time. On cancellation, call `LiInterruptConnection` from another thread and
wait for `LiStartConnection` to return before retrying.
For a live session, release input if possible, stop accepting new work and
call `LiStopConnection` once. Keep callback contexts alive through teardown,
drain outstanding media work and ignore late events from earlier sessions.
Disconnect must never issue `/cancel` automatically.
