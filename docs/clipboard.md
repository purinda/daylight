# Shared Clipboard

[Daylight](../README.md) · [Shortcut profiles](desktop.md) · [Roadmap](roadmap.md)

The first usable desktop release requires plain text in **both directions**.
Each supported setup must pass the same tests for Linux → Mac and Mac → Linux.

## Using the shared clipboard

Sharing starts **Off**. Offer **Shared Clipboard** for the current session
once both directions are available. Name the host, explain that clipboard
history may retain secrets and show when sharing is active. Transfer text
only in response to a user action. Connecting or changing focus moves nothing.

| Task | What happens |
| --- | --- |
| Copy in Linux and paste on the Mac | In Daylight, select text and press ⌘C. Arm a one-shot watch, then send the [profile's copy shortcut](desktop.md). Write the new Linux text once to [NSPasteboard](https://developer.apple.com/documentation/appkit/nspasteboard). After **Copied to Mac**, switch to a Mac app and press ⌘V normally. |
| Copy on the Mac and paste in Linux | Copy in a Mac app with ⌘C. Focus the Linux destination in Daylight and press ⌘V. Read the Mac pasteboard once. Wait for Linux to confirm it can serve that exact clipboard generation, then send the profile's paste shortcut once. |

While sharing, **Fetch Linux Clipboard** retrieves a copy made through a
Linux menu. **Paste Linux Clipboard** uses the existing host contents without
reading the Mac. With sharing off or unsupported, show **Streaming only** and
keep both desktops' normal local clipboard behaviour.

## What the host can do

Upstream review, 16 December 2026. Recheck the actual host and client versions
before choosing a transport.

- [Moonlight Qt's keyboard handler](https://github.com/moonlight-stream/moonlight-qt/blob/master/app/streaming/input/keyboard.cpp)
  calls `LiSendUtf8TextEvent` to type text into the focused host app.
  [Sunshine handles it as input](https://github.com/SunshineStream/Sunshine/blob/master/src/input.cpp).
  It neither reads the host clipboard nor sets it.
- [Sunshine's route table](https://github.com/SunshineStream/Sunshine/blob/master/src/nvhttp.cpp)
  has no `/actions/clipboard` route despite the claim in
  [Qt #2122](https://github.com/moonlight-stream/moonlight-qt/pull/2122).
  [Apollo's Linux clipboard functions](https://github.com/ClassicOldSong/Apollo/blob/master/src/platform/linux/misc.cpp)
  are placeholders.
- [Sunshine #5782](https://github.com/SunshineStream/Sunshine/pull/5782)
  proposes opt-in X11 text exchange alongside
  [common-c #155](https://github.com/moonlight-stream/moonlight-common-c/pull/155)
  and [Qt #2019](https://github.com/moonlight-stream/moonlight-qt/pull/2019).
  These are open proposals. Treat stock hosts as streaming-only for this feature.

## First experiment

Before building the stream, connect a foreground Mac test window to a small
process in the logged-in Linux desktop over host-verified, authenticated SSH
on a test LAN. Use synthetic data. Exercise both read and write on each end.
Arm a Linux copy from the Mac test window, copy on Linux and paste into
TextEdit. Edit and copy in TextEdit, return to the test window to transfer,
then paste on Linux by hand. This isolates clipboard access from remote input.

| Session under test | What to establish |
| --- | --- |
| X11 | Observe [CLIPBOARD](https://www.x.org/releases/current/doc/xorg-docs/icccm/icccm.html) owner changes and request UTF-8. Take ownership for writes and serve requests until ownership changes. Ignore PRIMARY selection. Test an owner exiting before the read. |
| Wayland | [Core selection offers](https://github.com/wayland-mirror/wayland/blob/main/protocol/wayland.xml) depend on keyboard focus. Test whether the compositor permits background reading and writing through a mechanism such as [ext-data-control](https://github.com/wayland-mirror/wayland-protocols/blob/main/staging/ext-data-control/ext-data-control-v1.xml). Check native and XWayland apps separately. |

Record the desktop, compositor, version and permissions. The intended host
environment is unknown. Mark read-only, write-only and denied setups as
streaming only. Document which access failed before considering alternatives.

## Acceptance in both directions

Run these cases in the experiment and repeat them through the finished stream
with normal shortcuts. Use a terminal editor with an inert buffer for pastes.

- Require **20 exact pastes each way** across editor and terminal. Include
  emoji, combining accents, non-Latin scripts, multiline text and repeated
  identical copies. Verify one destination write per successful transfer.
- Copy A, B and C rapidly, delay replies and replay acknowledgements. Require
  the final paste to yield C without echoes or duplicates. Change the destination
  clipboard during transfer and verify the newer local copy survives.
- Switch Mac apps before completion, change the Linux target, release input
  and reconnect. Check that focus alone transfers nothing and cancelled
  requests never paste when focus returns.
- Deny access, drop the connection before delivery and lose an acknowledgement
  after delivery. Expect a visible failure, no paste or typing, no automatic
  retry and a successful fresh request after recovery.

## Trust and lifetime

Prefer a released, negotiated upstream capability if it meets the same privacy
requirements. Otherwise run an optional companion as the desktop user. Pair it
separately with explicit approval on Linux, mutually authenticate and encrypt
the channel, and bind short-lived requests to one host, login and stream.
Sunshine pairing alone grants no companion access.

Use non-empty UTF-8 plain text up to 32 KiB or a smaller negotiated limit.
Reject malformed, oversized and non-text offers. Tag requests with session,
origin, sequence and expiry. Ignore echoes of our own writes and superseded
replies. Record the destination's [Mac change count](https://developer.apple.com/documentation/appkit/nspasteboard/changecount)
or Linux ownership generation when the request starts. Recheck before writing
and abort on conflict.

Cancel on blur, input release or a new target selection. Recheck focus before
forwarding paste. Pixels alone cannot prove which Linux app has focus. Test
host-side focus changes and document any remaining race. Revoke sharing on
lock, sleep or disconnect. On failure or timeout, suppress the pending paste
and show the error. A lost acknowledgement may leave text on Linux. Never
roll back over newer data or type as a fallback. Discard temporary buffers,
keep no history and log no clipboard contents. Helper failure leaves the
stream usable.
