# Using the Linux desktop on a Mac

[Daylight](../README.md) · [Clipboard](clipboard.md) · [Acceptance tests](roadmap.md)

These are proposed defaults for one stream. Only a focused stream view sends
input. Mac controls, sheets and settings always get normal Mac editing keys.

## Where keys go

| Gesture in the stream | Intended result |
| --- | --- |
| ⌘Tab, ⌘Space, Mission Control, Spaces gestures | Stay on the Mac, including in full screen. |
| ⌘W, ⌘Q, ⌃⌘F | Close the session window, quit Daylight or toggle native full screen locally. Closing disconnects without asking Sunshine to end the app. |
| ⌃⌥Esc or **Release Input** in the Mac menu | Release held keys and buttons, show the Mac pointer and stop forwarding until a click inside the picture. Reserve this even in capture mode. |
| Esc, unreserved physical Control chords, Option+Tab | Send Escape, the original Control chord or Alt+Tab to Linux. |
| ⌘C, ⌘X, ⌘V, ⌘A, ⌘Z, ⇧⌘Z, ⌘S, ⌘F in **Editor** | Replace Command with Linux Ctrl and preserve Shift. Only [copy and paste](clipboard.md) can transfer text across devices. |
| ⌘C and ⌘V in **Terminal** | Send Ctrl+Shift+C/V by default. Physical Ctrl+C still interrupts. Disable the other Editor translations here. |

Start in Editor. Show the current profile on the window and in a full-screen
overlay, with a quick switch and editable bindings. The stream gives us pixels
without reliable Linux app identity. Switching profiles is manual. Warn about
Ctrl+C on first use and offer **Send Linux Shortcut** for chords macOS reserves.
Unmapped Command chords stay local. Resolve shortcuts before sending modifiers
and remember the mapping until key-up, even if a profile changes.

**Shared Clipboard.** With [sharing enabled](clipboard.md#using-the-shared-clipboard),
copy in Linux with ⌘C and paste in a Mac app with ⌘V, or copy in a Mac app
with ⌘C and paste in Linux with ⌘V. Both profiles support both directions.
Use **Paste Linux Clipboard** to paste a Linux-only copy. With sharing off,
the profile's copy and paste shortcuts stay entirely on Linux.

**Typing.** Start with physical key positions and a matching Linux layout.
Test US and a non-US layout for punctuation, dead keys and AltGr. Later, try
[Mac text input](https://developer.apple.com/documentation/appkit/nstextinputclient)
with local composition and one committed string sent through host text input.
Check accented text, emoji and an IME in real apps before offering it. Never
send both the composing keystrokes and the committed text.

## Pointer and picture

- Default to an absolute pointer. Map AppKit points through the visible video
  rectangle using the [core's coordinate rules](moonlight-core.md#picture-and-input).
  Exclude Mac letterbox bars and leave encoded padding to Sunshine.
  Keep a drag active to the edge and deliver button-up even outside the picture.
  Check for a double cursor when the host draws its own. Offer relative capture
  for apps that need it, with the same local escape.
- Respect Mac scroll direction exactly once. Preserve fine vertical and
  horizontal trackpad deltas and momentum where supported. Accumulate fractional
  wheel steps otherwise. Cancel momentum on blur. Leave system gestures local.
- Size the Metal drawable in backing pixels, recomputing on resize, display
  change and full-screen transitions. Fit the stream without stretching.
  Offer 1:1 pixels for text inspection. Retina rendering cannot restore detail
  missing from a low-resolution stream. A higher stream mode costs bandwidth
  and decode time. Fit the actual decoded size even when the host sends fewer
  pixels than requested. Resizing changes only local presentation. Reconnect
  for stream resolution, bitrate or fps changes. Linux display mode, desktop
  scaling and virtual monitors remain host decisions.

## Leaving and returning

Use a normal macOS full-screen Space. On focus loss or a Space switch, release
input and pause clipboard exchange. Keep stereo audio playing with local volume
and mute controls. Follow output-device changes without restarting video.

On sleep, lock or link loss, stop forwarding, silence and flush audio, discard
pending transfers and show the disconnected state on return. Try a bounded,
cancellable reconnect after wake or network recovery. Recheck host identity and
session state before resuming. Offer a fresh launch if the session ended.
Require a click to recapture and fresh consent to share text after disconnect.
