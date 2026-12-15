# Daylight

Daylight is a proposed macOS-only client for a Linux desktop running
[Sunshine](https://github.com/SunshineStream/Sunshine). The goal is to move
between a remote editor, a Linux terminal and Mac apps with familiar shortcuts,
crisp text and predictable input.

**Design stage.** This repository contains plans only. There is no client or
Linux companion to install. All behaviours and performance targets are proposed.

## A first session

1. Add the Linux machine by address. Daylight shows a PIN to enter in Sunshine.
   Choose **Desktop** if the host offers it.
2. Work in a resizable Mac window and scroll with two fingers. If the host
   supports sharing, enable **Copy to Mac** for this session.
3. Select a line in a Linux editor and press ⌘C. When **Copied to Mac** appears,
   press ⌘Tab to switch to Notes and paste with ⌘V. In a terminal, select the
   Terminal shortcut profile first so ⌘C copies instead of interrupting a job.
4. Return to Daylight, go full screen or disconnect. Disconnecting leaves the
   remote task running where the host permits it.

## What comes first

The first experiment is [getting text from Linux to the Mac](docs/clipboard.md).
Stock Sunshine provides the streaming baseline. Cross-device copy needs a
compatible host capability or an optional helper in the Linux login session.
Without either, copy and paste stay inside Linux and streaming still works.

The first usable client should make one desktop feel responsive all day.
[Desktop behaviour](docs/desktop.md) defines where keys go, how to release
input and what happens across displays, Spaces and sleep.
[Architecture](docs/architecture.md) lays out the native Swift client and its
Moonlight boundary. The [roadmap and test plan](docs/roadmap.md) define how
to demonstrate each step before adding richer integrations.
