# Shared Clipboard

[Daylight](../README.md) · [Shortcut profiles](desktop.md) · [Roadmap](roadmap.md)

Daylight 0.9.4 supports Mac text input through Sunshine by default.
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

1. Select a US keyboard layout on Linux and turn off Caps Lock. Copy
   `actual` on the Mac. Click the Linux desktop to capture input and focus
   **a blank editor document**. Avoid a shell prompt.
2. Press ⌘V once. Daylight sends physical key presses and releases with
   Shift when needed. The word should appear on one line. The Linux
   clipboard stays unchanged. No SSH login or helper is needed.
3. Line breaks and tabs can run commands or move focus. Daylight requires
   a second ⌘V within four seconds with the same Mac clipboard. A CRLF
   pair sends one Return. Holding the key down does not confirm. Changing
   focus, capture or profile cancels pending confirmation.
4. To use only Linux shortcuts, choose **Disable SSH** if connected and
   switch off **Type Mac text when SSH is unavailable**. This setting
   persists on the Mac. Click the picture to resume control.

Typed paste checks the entire input before the first key. It supports up
to 1,024 UTF-8 bytes of printable US ASCII plus confirmed tabs and line
breaks. Use SSH for other plain text or if your keyboard layout differs.
Daylight avoids the [Unicode input path](moonlight-core.md#clipboard)
that can leave hexadecimal digits and extra Returns in some Linux apps.

**Text queued for Linux** means that local typing started. Sunshine
provides no insertion acknowledgement. Keep the editor focused and wait
for typing to finish. A key press, click, profile change, capture loss
or disconnect can interrupt the sequence. A prefix may have arrived.
Inspect the destination before trying again. Daylight never automatically
replays a partial transfer or changes the transfer method mid-gesture.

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

Use the **account currently logged in to the Linux desktop**. A working
SSH user key proves your identity to Linux. Before that, the Mac must trust
the Linux host key at the exact address saved in Daylight. A hostname
and its IP address can have separate known-host entries.

1. At a trusted terminal on the Linux computer, check the public SSH
   host key fingerprint. For an ED25519 key, run the following command.

   ```sh
   ssh-keygen -l -E sha256 -f /etc/ssh/ssh_host_ed25519_key.pub
   ```

   If the Mac reports another key type, check the matching host **public**
   key on Linux or obtain its fingerprint from the administrator.
2. In **Clipboard**, check the username and open **Check SSH in Mac
   Terminal**. Select the generated command and run it yourself in
   Terminal on this Mac. The example below uses a fictional account and
   address. The app never runs this interactive setup step.

   ```sh
   ssh -F /dev/null -o StrictHostKeyChecking=ask -o PreferredAuthentications=publickey -l linuxuser -- studio.local true
   ```

3. Compare the key type and entire SHA256 fingerprint independently.
   Accept a new key only when both match. Stop if the key changed, was
   revoked or does not match. Investigate with the administrator. Never
   bypass the check or remove unrelated keys.
4. Check that the same account can run Python 3.8+ without an interactive
   password or passphrase prompt. Adapt the account and address here.

   ```sh
   ssh -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=yes -o PreferredAuthentications=publickey -l linuxuser -- studio.local python3 --version
   ```

5. Choose **Retry**. If account authentication fails, check the username,
   authorized public key on Linux and default key or SSH agent on the Mac.
   For a timeout or refusal, verify the exact address and SSH availability
   on port 22. A missing desktop session requires logging in graphically
   with the same Linux account.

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
changing focus do not fetch either clipboard. SSH sharing accepts nonempty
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
- With SSH off, starting and unavailable, check literal keys for `actual`,
  capitals, numbers and punctuation. Verify no Ctrl+V, Unicode input
  sequence, duplicate Return or Linux clipboard change. Test expiry,
  repeats, protected clipboard types and cancellation during typing.
  A non-ASCII suffix or a 1,025-byte input must leave the field empty.
