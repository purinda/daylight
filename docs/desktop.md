# Using a remote desktop on your Mac

[Daylight](../README.md) · [Clipboard](clipboard.md) · [Acceptance tests](roadmap.md)

Only a focused stream view sends input. Mac controls, sheets and settings
get normal Mac editing keys.

## Where keys go

| Gesture in the stream | Intended result |
| --- | --- |
| ⌘Tab, ⌘Space, Mission Control, Spaces gestures | Stay on the Mac, including in full screen. |
| ⌘W, ⌘Q, ⌃⌘F | Close the session window, quit Daylight or toggle native full screen locally. Closing disconnects without asking Sunshine to end the app. |
| ⌃⌥Esc or **Release Input** in the Mac menu | Release held keys and buttons, show the Mac pointer and stop forwarding until a click inside the picture. Reserve this even in capture mode. |
| Esc, unreserved physical Control chords, Option+Tab | Send Escape, the original Control chord or Alt+Tab to the host. |
| ⌘C, ⌘X, ⌘V, ⌘A, ⌘Z, ⇧⌘Z, ⌘S, ⌘F in **Editor** | Replace Command with Ctrl and preserve Shift. Only [copy and paste](clipboard.md) can transfer text across devices. |
| ⌘C and ⌘V in **Terminal** | Send Ctrl+Shift+C/V by default. Physical Ctrl+C still interrupts. Disable the other Editor translations here. |

Daylight starts in Editor. Choose the profile that matches the remote
app’s shortcuts in the keyboard menu. Daylight cannot reliably identify
the active app. Hover over the switch for a reminder. Choose Terminal
for shells that use Ctrl+Shift+C to copy. Editor sends Ctrl+C, which can
interrupt a command.
Unmapped Command chords stay local. Editable bindings and a menu for
reserved host shortcuts are future work.

**Clipboard.** Plain ⌘V defaults to [typing Mac text through Sunshine](clipboard.md#sunshine-text-input)
using physical US keys when SSH is unavailable. ⌘C follows the selected
keyboard profile. Disable SSH and turn off typed paste to keep both
shortcuts on the remote desktop. On Linux hosts, enable
[two-way SSH](clipboard.md#using-the-shared-clipboard) to share text in
both directions. **Get Linux Clipboard** fetches text copied through a menu.

**Typing.** Start with physical key positions and a matching host layout.
Test US and a non-US layout for punctuation, dead keys and AltGr. Later, try
[Mac text input](https://developer.apple.com/documentation/appkit/nstextinputclient)
with local composition and one committed string sent through host text input.
Check accented text, emoji and an IME in real apps before offering it. Never
send both the composing keystrokes and the committed text.

## Picture settings

In Daylight 1.2.0, select a saved computer and click the size next to **Picture**.
The summary shows the requested pixels, frame rate and video budget.
Daylight remembers the resolution, bitrate choice, codec preference and
sharpening for that computer. **Forget Computer** clears them.

| Stream at 60 fps | Starting automatic bitrate |
| --- | ---: |
| 720p · 1280 × 720 | 10 Mbps |
| 1080p · 1920 × 1080 (default) | 20 Mbps |
| 1440p · 2560 × 1440 | 40 Mbps |
| 4K · 3840 × 2160 | 80 Mbps |

For crisp text, start with the pixel dimensions of the desktop Sunshine
captures. If the host uses 3440 × 1440, select **Custom** and enter those
numbers. Each dimension must be even and between 2 and 4096 pixels. The
host encoder may have tighter limits. **Match Mac Display** follows the
picker’s screen in backing pixels, fitting larger screens proportionally
within 4096 pixels per axis. Check the requested size before connecting.
Daylight does not change the host display. **Statistics** shows the
received size, which can differ from the request.

**Automatic** estimates the initial bitrate from the pixel count. Sustained
delivery problems can lower the next request by 20 percentage points of
the starting budget. A healthy, busy stream can raise it by 5 points.
Short or idle sessions with insufficient evidence leave it alone. Daylight
keeps adjustments between 40% and 125%, with an automatic range of
1–100 Mbps. It remembers up to 12 recent sizes per computer and ignores
adjustments after 14 days. **Manual** accepts whole numbers from 5 to
150 Mbps and leaves automatic history alone. Neither setting changes
the network request during a stream.

**Sharpening** adjusts edges on the Mac after scaling. Use the toolbar’s
sliders button to compare 25% with Off on a stationary page. Reduce the
amount if thin strokes look harsh. Sharpening cannot recover details
already lost to scaling or compression. Click the picture to recapture input.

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
  for stream resolution, bitrate or fps changes. The host controls display
  mode, desktop scaling and virtual monitors.

## Leaving and returning

Windowed resizing locks to the decoded picture once known.
The window adjusts to changes in aspect ratio and available display space.
Fullscreen fits the entire picture with black bars as needed.

**Session controls in unreleased builds.** Click the light tab at the top
centre or rest the pointer on it for half a second. The tab pulls down and
buttons appear on either side. Moving away early cancels the reveal.
You can resize a remote window along the rest of the top edge and drag
across the tab without opening the controls. Drag the tab itself to move
the Daylight window when outside fullscreen.

On narrow windows, use **…** for the keyboard profile, input, statistics,
fullscreen and disconnect. Menus and panels keep the controls open.
After you leave the controls and close any panels, they hide after 450 ms.
Reduce Motion skips the animation. Video size and position stay the same.
Daylight **1.2.0** still shows a full-width bar when you approach the top
edge. The macOS menu bar may also appear.

After fullscreen exit, Daylight reapplies the current
video aspect ratio or restores the picker’s geometry if the session ended.
Focus loss or a Space switch releases input and cancels pending transfers.
Click the picture to recapture. Sleep or disconnect ends clipboard sharing.

## Recovery

- **Mac sleep** cancels an unfinished connection or stops the stream.
  The remote desktop keeps running. After wake, choose **Connect** to recheck
  the host identity and resume. No connection starts on its own.
- **Display sleep or switching Mac users** releases input and ends two-way
  sharing. A running stream stays connected. Click the picture to regain
  control. An unfinished stream start is cancelled.
- **Network loss** ends the stream when the streaming core reports a
  disconnect. Once the network returns, choose **Connect**. If a launch
  response was lost, Daylight checks what is running before sending
  another request.

[Remembered clipboard accounts](clipboard.md#remembering-a-computer)
reconnect when the new stream starts, or when you click to recapture after
display sleep. A temporary account ends with the SSH connection.

Further audio checks include output-device changes during playback,
volume and mute controls, and recovery without duplicate sound.
