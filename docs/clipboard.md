# Copy across the session

[Daylight](../README.md) · [Shortcut profiles](desktop.md) · [Roadmap](roadmap.md)

The first success is copying a line in Linux and pasting it into a Mac app
with ⌘V. Test this before building the streaming window.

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

Use two temporary test programs and synthetic text on a test LAN. Send a
single clipboard change from the logged-in Linux user's session over a
host-verified, authenticated SSH connection to a foreground Mac receiver.
Write to [NSPasteboard.general](https://developer.apple.com/documentation/appkit/nspasteboard)
and paste into TextEdit. This isolates desktop access from streaming and
leaves the production transport undecided.

| Session under test | What to establish |
| --- | --- |
| X11 | Watch [CLIPBOARD](https://www.x.org/releases/current/doc/xorg-docs/icccm/icccm.html) owner changes and request UTF-8. Selecting text in PRIMARY alone must do nothing. Test an owner that exits before the read. |
| Wayland | Record compositor, version and permissions. [Core selection offers](https://github.com/wayland-mirror/wayland/blob/main/protocol/wayland.xml) depend on keyboard focus. Test whether the compositor permits a background mechanism such as [ext-data-control](https://github.com/wayland-mirror/wayland-protocols/blob/main/staging/ext-data-control/ext-data-control-v1.xml). Test native and XWayland apps separately. |

The host desktop and session type are still unknown. Record both, then try
20 copies across an editor and terminal, including repeated text, emoji,
combining accents and multiple lines. Require 20 exact pastes, zero stale writes
and zero writes after cancellation. Time the copy gesture to Mac confirmation
using a single camera viewing both displays. If background access is denied,
test a user-invoked host action or mark the direction unavailable. Report
results per desktop and session type before claiming support.

## Proposed interaction

Sharing starts **Off**. Offer each direction separately for this session,
show the host and active permissions, and explain that copied text may contain
secrets and may enter system clipboard history. Never sync existing contents
on connect. Leave normal Linux shortcuts available when sharing is off.

1. **Copy to Mac first.** On ⌘C, record the Mac pasteboard change count. Ask
   the helper to watch for one new Linux clipboard change with a short timeout.
   Once ready, send the [profile's copy chord](desktop.md).
   On receipt, check that the stream still has focus and the Mac pasteboard's
   [change count](https://developer.apple.com/documentation/appkit/nspasteboard/changecount)
   has not advanced. Write once and show **Copied to Mac**. A timeout or
   conflict leaves the Mac pasteboard alone. Offer **Fetch Linux Clipboard**
   for a copy made via a context menu or a missed change.
2. **Paste from Mac next.** Read plain text only on ⌘V in the stream.
   Wait for confirmation that Linux owns and can serve the new text, then
   send the profile's paste chord once. On failure, show **Paste unavailable**
   and send no keys. **Paste Linux Clipboard** always sends just the Linux
   shortcut and never reads the Mac pasteboard. Never fall back to typing,
   especially into a shell.

## Trust and lifetime

Prefer a released, negotiated upstream capability if it meets the same privacy
requirements. Otherwise run an optional companion as the desktop user. Pair it
separately with explicit approval on Linux, mutually authenticate and encrypt
the channel, and bind short-lived requests to one host, login and stream.
Sunshine pairing alone grants no companion access.

Start with non-empty UTF-8 plain text up to 32 KiB or a smaller negotiated
limit. Reject malformed, oversized and non-text offers without truncation.
Tag writes with session, origin and sequence. Ignore own writes, duplicate
replies and expired requests. Cancel on blur or input release and revoke on
lock, sleep or disconnect. Drop temporary buffers and keep no history. Never log
clipboard data on either device. A failed helper must leave the stream usable.
