# Daylight clipboard helper

[Shared Clipboard](../docs/clipboard.md) explains setup on the Mac. No
Daylight installation is needed on Linux. When you enable sharing, Daylight
sends this script through an authenticated SSH session to Python 3 on the
desktop account. It runs in memory until the channel closes. It opens no
listening port and creates no files or desktop windows that take focus.

## Host requirements

- A logged-in graphical session, Python 3.8+ including `ctypes`, and
  existing SSH access with a verified host key and noninteractive public-key
  login. Use the Linux desktop user's account.
- **X11** requires `libX11.so.6`, `libXfixes.so.3` and access to the display.
  The helper watches ownership of CLIPBOARD, ignoring PRIMARY.
- **Wayland** requires a single seat with compositor access to
  [ext-data-control-v1](https://wayland.app/protocols/ext-data-control-v1)
  or [wlr-data-control](https://wayland.app/protocols/wlr-data-control-unstable-v1).
  When neither protocol is advertised the helper can use an accessible
  XWayland display. An `x11` result verifies only the X selection. Some
  desktops restrict background access or do not bridge native apps.

Discovery uses `DISPLAY`, `XAUTHORITY`, `WAYLAND_DISPLAY` and `XDG_RUNTIME_DIR`
from the login and, when available, the systemd user manager. Wayland
sockets must be under `/run/user/<uid>`. If a display name is missing, the
helper can use a unique user-owned socket. The X11 fallback also needs a
user-owned authority file. Conflicting settings or ambiguous sockets can
prevent sharing. SSH X forwarding is ignored. Streaming works independently.

## Transfer limits

Only nonempty UTF-8 plain text up to 32 KiB without NUL bytes is supported.
For ⌘C the helper watches for a new selection before Daylight sends the
shortcut. The read waits up to 1.5 seconds. Repeated copies work when the
app offers the selection again. Use **Get Linux Clipboard** if it doesn't.
Any app can change the selection during that interval.

For ⌘V the helper confirms clipboard ownership before Daylight sends the
shortcut. Keep the destination focused. The helper cannot verify that the
intended app received the paste.

## Check both directions

Use disposable text and an empty editor document. Clipboard managers may
retain transferred content. Avoid pasting test text into a shell prompt.

1. Enable sharing and check the reported backend. In **Editor**, select
   Linux text, press ⌘C, wait for confirmation and paste in a Mac editor.
   Try repeated identical copies, emoji, combining accents and blank lines.
2. Edit the Mac text, copy it, focus the Linux editor and press ⌘V once.
   Confirm a single exact insertion. In a terminal use **Terminal** for
   Ctrl+Shift+C/V. Editor uses Ctrl+C/V.
3. With no new copy, confirm that stale text never replaces the Mac
   clipboard. Use **Get Linux Clipboard** to fetch an existing selection.
   Try a non-text selection and more than 32 KiB. Both should fail.
4. On Wayland repeat in native and XWayland apps. Disable sharing and
   reconnect. The helper relinquishes text it owns when the channel closes.

## Offline tests

From the repository root run `python3 -B -m unittest discover -s Linux -v`.
The fixtures exercise the SSH stdin framing, simulated X11 events and a
Wayland peer over a private socket pair. They need no live desktop or SSH.
