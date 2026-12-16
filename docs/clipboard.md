# Shared Clipboard

[Daylight](../README.md) · [Shortcut profiles](desktop.md) · [Roadmap](roadmap.md)

Daylight 0.9.3 supports Mac text input through Sunshine by default.
For two-way clipboard access, enable an optional SSH connection per stream.
Click the top handle or hover at the top edge to reveal the session bar.
Hover over the clipboard icon for status or click to change settings.

| Current state | ⌘C in Daylight | ⌘V in Daylight |
| --- | --- | --- |
| SSH off, connecting or unavailable | Copy within Linux | Type Mac text via Sunshine |
| SSH unavailable and typed paste switched off | Copy within Linux | Paste the Linux clipboard |
| SSH ready | Copy Linux text to the Mac | Set the Linux clipboard from the Mac and send one Linux paste shortcut |

The right arrow points from Mac to Linux, the left from Linux to Mac.
A solid arrow indicates an available route and a dashed arrow indicates an
inactive one. An amber warning marks an SSH failure. Open the panel for
the reason. A fresh ⌘V can still use Sunshine. Daylight chooses once per
gesture and never retries a failed SSH transfer as typed input.

## Sunshine text input

1. Copy a short test phrase on the Mac. Click the Linux desktop to capture
   input and focus a **blank editor document**. Avoid a shell prompt.
2. Press ⌘V once. **Text queued for Linux** means that the local stream
   accepted the input. Check the editor for the actual result. No Linux
   clipboard change, SSH login or helper is needed.
3. Line breaks and tabs can run commands or move focus. Daylight asks for
   a second ⌘V within four seconds with the same Mac clipboard. Holding
   the key down does not confirm. A focus, capture or profile change
   cancels the pending confirmation.
4. For incompatible apps, open **Clipboard** and turn off **Type Mac text
   when SSH is unavailable**. This setting persists on the Mac. If SSH
   sharing is active, choose **Disable SSH** first. Close the panel and
   click the desktop to resume control.

[Sunshine text input](moonlight-core.md#clipboard) depends on the Linux
application and input method. The [Linux libvirtualhid backend](https://github.com/LizardByte/libvirtualhid/blob/master/src/platform/linux/uhid_backend.cpp#L890-L922)
can generate Ctrl+Shift+U, hexadecimal digits and Enter for each Unicode
scalar. Apps without Unicode entry support may interpret those keys or
Enter as actions, even for a single line. Sunshine provides no insertion
acknowledgement. Avoid sensitive text because Sunshine debug logs may
include it.

## Two-way transport

The [stock streaming protocol](moonlight-core.md#clipboard) has no shared
clipboard endpoint. Daylight sends a temporary helper to the Linux desktop
user over a separate SSH connection. It requires no new service, installed
files or listening port.

The draft [Sunshine change for X11](https://github.com/SunshineStream/Sunshine/pull/5782)
depends on the open [common-c clipboard proposal](https://github.com/moonlight-stream/moonlight-common-c/pull/155).
Neither is required by Daylight. A future native path would need compatible
host and client support and a way to negotiate it before use.

## Using the shared clipboard

1. Verify [SSH access](#first-use-ssh) from this Mac before enabling sharing.
2. In the stream, choose **Clipboard**. In fullscreen, move to the top edge
   to reveal the controls. Check the computer and enter the username for the
   graphical Linux session. Choose **Enable for This Session**. Daylight
   does not collect an SSH password or private key.
3. Check the reported backend. Close the popover and click the picture to
   control Linux. Pick **Editor** for Ctrl+C/V or **Terminal** for
   Ctrl+Shift+C/V. Physical Ctrl+C still interrupts terminal jobs.

| Task | Action |
| --- | --- |
| Linux to Mac | Select Linux text and press ⌘C. Wait for **Copied to Mac** before switching apps and pasting with ⌘V. |
| Mac to Linux | Copy in the Mac app. Return to Daylight, click to recapture, focus the destination and press ⌘V. |
| Copy from a Linux menu | Choose **Get Linux Clipboard** in the sharing panel. Wait for confirmation before closing it. |
| Keep both shortcuts on Linux | Choose **Disable SSH** and turn off typed Mac text. The keyboard profile still applies. |

Choose **Retry** after fixing an SSH issue. SSH failure leaves streaming
available and the typed paste preference in effect for new gestures.

## First-use SSH

Use the computer's actual host name or IP shown in the popover, without
the Sunshine port. Replace both example values below. In Mac Terminal, use
the first command only if you need to establish host trust. Independently
compare the SSH host key fingerprint with the Linux computer or its
administrator before accepting a new key. Stop on an unexpected change.

```sh
ssh -F /dev/null -l linuxuser studio.local
```

After exiting that shell, check that the same account can run Python 3.8+
using public-key authentication without a prompt.

```sh
ssh -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=yes -o PreferredAuthentications=publickey -l linuxuser studio.local python3 --version
```

Daylight uses the system SSH client, standard SSH port, known hosts and
default identities or keys already in the Mac SSH agent. SSH aliases,
custom ports, jump hosts and forwarding in SSH config do not apply.
The helper is sent over standard input. Its code comes from the signed
app bundle. Sunshine pairing and SSH trust are independent. Check the
[Linux helper requirements](../Linux/README.md) for the desktop session.

- **X11** uses the CLIPBOARD selection. Selecting text into PRIMARY alone
  does not update it. The helper needs access to the desktop's X server.
- **Wayland** requires compositor access to a supported data-control
  protocol. If native access is unavailable the helper can try X11 through
  XWayland. Verify native and XWayland apps separately. Some desktops
  restrict background access or do not bridge both selections.

## Trust and lifetime

Only explicit actions transfer text. Connecting, returning to Daylight and
changing focus do not fetch either clipboard. Sharing accepts nonempty
UTF-8 plain text up to 32 KiB. Images, file lists and rich formatting are
outside this version. Clipboard history on either computer can retain
sensitive information. Avoid copying secrets while sharing.

With SSH ready, the helper records the current Linux selection generation
before the Mac sends a remote copy shortcut for ⌘C. A later read waits
for a change. For ⌘V, Daylight reads the Mac text, waits for Linux to acknowledge clipboard
ownership, then sends one paste shortcut. Acknowledgement does not prove
which Linux application received the paste. Keep the destination focused
until the action finishes.

The Mac checks its pasteboard change count during transfer. There is no
continuous mirroring or echo of incoming writes. A second shortcut while
busy can be rejected. Changing keyboard profile, losing capture or leaving
the app cancels pending transfers. Cancellation or a lost reply after a
Linux write can leave that text on Linux. Never retry a paste automatically.
Disabling sharing, ending the stream or sleeping the Mac closes sharing.

## First experiment

Use two text editors and synthetic text. Try both directions in the table
above, including a copy made with the Linux menu. Repeat with a Linux
terminal editor using an inert buffer. Check **Editor** and **Terminal**,
standard input release and fullscreen. Record the actual backend and Linux
desktop. A successful SSH login alone cannot establish clipboard support.

## Acceptance in both directions

- Require **20 exact pastes each way** on each intended desktop. Include
  emoji, combining accents, non-Latin scripts, multiline text and repeated
  identical copies. Verify one destination write per successful transfer.
- Copy A, B and C rapidly. Verify no echoes, duplicate chords or delayed
  replays. Allow an explicit busy error, then repeat C when ready.
- Change the Mac clipboard mid-transfer. Verify a newer Mac copy survives.
  Exercise Linux owner changes and a clipboard manager during a read.
- Blur, release and recapture, switch profiles, or reconnect while waiting.
  A stale acknowledgement must not cause a paste. Reconnect with sharing off.
- Test rejected host keys, unavailable backends, oversized text, delayed
  replies and timeouts. Verify visible errors and no replay via text input.
  Test **Disable SSH** and a fresh **Retry** without interrupting the stream.
- Separately test Sunshine with SSH off, starting and unavailable. Verify
  one queued send per confirmed gesture, no Ctrl+V alongside it and no
  Linux clipboard change. Test expiry, repeats, protected Mac clipboard
  types, line breaks, tabs, capture loss and the off switch.
