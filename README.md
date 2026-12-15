# Daylight

Daylight is a proposed macOS-only client for a Linux desktop running
[Sunshine](https://github.com/SunshineStream/Sunshine). The goal is to move
between a remote editor, a Linux terminal and Mac apps with familiar shortcuts,
crisp text and predictable input.

**Design stage.** Explore the [offline prototype](docs/mockups/index.html)
by opening it locally in a desktop browser. The planned client remains a
native Mac app. The preview uses fictional computers, clipboard text and
statistics. There is no streaming client or Linux companion to install.

[Saved computers](docs/mockups/01-hosts.png) ·
[Linux desktop](docs/mockups/02-desktop.png) ·
[Session statistics](docs/mockups/03-statistics.png)

## A first session

1. Add the Linux machine by address. Daylight shows a PIN to enter in Sunshine.
   Choose **Desktop** if the host offers it.
2. On a supported host, enable **Shared Clipboard** for this session. Scroll
   with two fingers, select a line in a Linux editor and press ⌘C. When
   **Copied to Mac** appears, switch to Notes with ⌘Tab and paste with ⌘V.
3. Edit the line in Notes and copy it with ⌘C. Return to Daylight, focus the
   Linux editor and press ⌘V to paste the edit. Select the **Terminal** profile
   for terminal copy and paste so ⌘C leaves the running job alone.
4. Go full screen or disconnect. Disconnecting leaves the remote task running
   where the host permits it.

## What comes first

**The first usable desktop release requires plain-text copy and paste in both
directions.** Test [the shared clipboard](docs/clipboard.md) both ways before
building the streaming window. Stock Sunshine provides the streaming baseline.
Without a compatible host capability or an optional Linux user-session helper,
Daylight offers streaming only. Each desktop keeps its own clipboard.

The first usable client should make one desktop feel responsive all day.
[Desktop behaviour](docs/desktop.md) defines where keys go, how to release
input and what happens across displays, Spaces and sleep.
[Architecture](docs/architecture.md) covers the Swift client and Moonlight core.
The [source audit](docs/moonlight-core.md) records which features the pinned
core and Sunshine versions support and where Daylight needs its own solution.
[Session statistics](docs/performance.md) show stream resolution, frame rate
and network round trip. Detailed diagnostics and benchmark tools stay in
debug builds. The [roadmap](docs/roadmap.md) sets the release criteria.
