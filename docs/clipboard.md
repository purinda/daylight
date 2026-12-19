# Shared Clipboard

[Daylight](../README.md) · [Shortcut profiles](desktop.md) · [Roadmap](roadmap.md)

For two Apple silicon Macs running the current Daylight source build, use
[Mac-to-Mac sharing](../README.md#mac-to-mac-sharing). New text syncs
automatically in the directions the host allows, and ⌘C and ⌘V use the Mac
shortcuts on the remote desktop. Neither SSH nor simulated typing is involved.

The rest of this guide covers Sunshine. Daylight supports Mac text input
through Sunshine by default. Two-way clipboard access on that connection
requires Linux. Enable SSH once per computer or just for the current stream.

Click the top-centre handle or rest the pointer on it for half a second.
The **Clipboard** button appears to the left of the handle, even in narrow
windows. Hover over it for status or click to change settings.

| Current state | ⌘C in Daylight | ⌘V in Daylight |
| --- | --- | --- |
| SSH off, connecting or unavailable | Copy on the remote desktop | Type Mac text via Sunshine |
| SSH unavailable and typed paste switched off | Copy on the remote desktop | Paste the remote clipboard |
| SSH ready on Linux | Copy selected text to the Mac | Set the remote clipboard from the Mac and send one paste shortcut |

The right arrow points from Mac to host, the left from host to Mac.
A solid arrow indicates an available route and a dashed arrow indicates an
inactive one. An amber warning marks an SSH failure. Open the panel for
the reason. A fresh ⌘V can still use Sunshine. Daylight chooses once per
gesture and never retries a failed SSH transfer as typed input.

## Sunshine text input

1. Select a US keyboard layout on the host and turn off Caps Lock. Copy
   `actual` on the Mac. Click the remote desktop to capture input and focus
   **a blank editor document**. Avoid a shell prompt.
2. Press ⌘V once. Daylight sends physical key presses and releases with
   Shift when needed. The word should appear on one line. The remote
   clipboard stays unchanged. No SSH login or helper is needed.
3. Line breaks and tabs can run commands or move focus. Daylight requires
   a second ⌘V within four seconds with the same Mac clipboard. A CRLF
   pair sends one Return. Holding the key down does not confirm. Changing
   focus, capture or profile cancels pending confirmation.
4. To keep both shortcuts on the host, choose **Disable SSH** if connected and
   switch off **Type Mac text when SSH is unavailable**. This setting
   persists on the Mac. Click the picture to resume control.

Typed paste checks the entire input before the first key. It supports up
to 1,024 UTF-8 bytes of printable US ASCII plus confirmed tabs and line
breaks. On Linux hosts, use SSH for other plain text or if your keyboard layout differs.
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

1. In the stream, click the handle at the top, then **Clipboard**. Check
   that the address is the Linux computer you intend to use. For a new
   address, start on a trusted network. See [first-use SSH](#first-use-ssh).
2. Enter the username of the account logged in to the Linux desktop.
   Choose **Enable & Remember** for automatic sharing or **Just Once** for
   temporary access. SSH public-key login and Python 3.8 or later must
   already work for that account. Daylight never asks for an SSH password.
3. Wait for **Ready · X11** or **Ready · Wayland**. Close the popover and
   click the picture to control Linux. Pick **Editor** for Ctrl+C/V or
   **Terminal** for Ctrl+Shift+C/V. Physical Ctrl+C still interrupts
   terminal jobs.

| Task | Action |
| --- | --- |
| Linux to Mac | Select Linux text and press ⌘C. Wait for **Copied to Mac** before switching apps and pasting with ⌘V. |
| Mac to Linux | Copy in the Mac app. Return to Daylight, click to recapture, focus the destination and press ⌘V. |
| Copy from a Linux menu | Choose **Get Linux Clipboard** in the sharing panel. Wait for confirmation before closing it. |
| Keep both shortcuts on Linux | Choose **Disable SSH** and turn off typed Mac text. The keyboard profile still applies. |

Choose **Retry** after fixing an SSH issue. SSH failure leaves streaming
available and the typed paste preference in effect for new gestures.

## Remembering a computer

Use **Daylight → Settings…** (⌘,) to select a saved computer,
enter the Linux desktop username, turn on **Connect automatically** and
click **Save**. Changes apply to that computer’s active stream or the next
time you connect. If you’re upgrading from a version before 1.1.1,
enter the username once. Those versions kept it only in the open window.

Daylight stores the username, Sunshine address and port, and startup
choice in this Mac user’s app preferences under the saved Sunshine ID.
It saves no password, private key or clipboard data there. The SSH channel
opens only after the paired computer starts streaming. Connecting does
not read either clipboard. Automatic sharing uses the same gestures and
transfer limits as manual sharing.

- **Disable SSH** stops sharing and turns off automatic connections. The
  username stays available. **Forget Account** in Settings clears it too.
- **Just Once** leaves saved settings unchanged. Use **Remember** while
  connected to keep using that account on later streams.
- Forgetting the computer or replacing its pairing clears the clipboard
  account. SSH host keys stay in their existing trust stores.

## First-use SSH

Sunshine pairing and SSH host verification are independent. The Linux
computer’s **host key** identifies its SSH server. Your **user key** lets
you log in to your Linux account.

- Daylight checks the SSH keys already trusted by OpenSSH on this Mac.
  If you previously connected in Terminal using this exact address, you
  don’t need to approve it again. A hostname and its IP address can have
  separate trust records.
- For a new address, explicitly enabling SSH lets Daylight remember the
  first host key it sees. When configured in Settings before connecting,
  this permission applies to the first attempt. Later automatic attempts
  require a trusted key. Daylight stores one key per
  address in `~/Library/Application Support/Daylight/SSH/` for the current
  Mac user. It leaves `~/.ssh/known_hosts` and system files unchanged.
- The key stays on the Mac across sessions, even if account login then
  fails. Clipboard sharing itself ends with the stream. The connection
  carrying the helper and clipboard data requires a matching key.

**The first key for a new address is trusted without independent verification.**
Someone impersonating the SSH server during that first connection could
supply a key that Daylight remembers.
Use a trusted network and check the saved address before enabling sharing.
If you need independent verification, have the administrator establish
the correct OpenSSH trust record on this Mac first.

## SSH troubleshooting

| Message or symptom | What to check |
| --- | --- |
| Host key changed or revoked | Stop. Verify the computer and its current host key with the administrator over a separate trusted channel. Daylight won’t replace the key automatically. Keep host checks enabled and leave existing trust records intact while investigating. |
| No trusted SSH key found | Automatic login stopped. Verify the computer and address on a trusted network before choosing **Retry** to allow first use. |
| Couldn’t verify or save the key | Check that your Mac account can access Daylight’s Application Support folder. SSH sharing stays unavailable until the key can be verified and stored. |
| SSH key login failed | Check the Linux username, its authorized public key, and the default identity or SSH agent on this Mac. A working password login alone is insufficient. |
| Connection refused or timed out | Check the exact saved address and that Linux accepts SSH on port 22. |
| Python or desktop unavailable | Confirm `python3` is available to noninteractive SSH sessions and that the same user is logged in graphically. |

After resolving the problem, choose **Retry**. Daylight does not use the
SSH connection to transfer text until the helper is ready.

Daylight uses the system SSH client, standard SSH port, known hosts and
default identities or keys already in the Mac SSH agent. SSH aliases,
custom ports, jump hosts and forwarding in SSH config do not apply.
The helper is sent over standard input. Its code comes from the signed
app bundle. Check the [Linux helper requirements](../Linux/README.md)
for the desktop session.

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
  A stale acknowledgement must not cause a paste. Check both remembered
  and temporary sharing after restarting the app. Only the remembered
  account should connect, with no automatic transfer of text.
- With isolated test keys, verify that a known host connects without a
  prompt and a new host is remembered only after enabling SSH. Reconnect
  and confirm that changed and revoked keys, an unwritable trust file and
  a failed account login all prevent sharing. Confirm that OpenSSH’s own
  known-hosts files stay unchanged.
- Test unavailable backends, oversized text, delayed replies and timeouts.
  Verify visible errors and no replay via text input.
  Test **Disable SSH** and a fresh **Retry** without interrupting the stream.
- With SSH off, starting and unavailable, check literal keys for `actual`,
  capitals, numbers and punctuation. Verify no Ctrl+V, Unicode input
  sequence, duplicate Return or Linux clipboard change. Test expiry,
  repeats, protected clipboard types and cancellation during typing.
  A non-ASCII suffix or a 1,025-byte input must leave the field empty.
