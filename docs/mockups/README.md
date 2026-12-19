# Daylight mockups

Open [Computers](index.html) locally. Select Studio, adjust Picture, then
Connect. The controls below the window switch between examples. They belong
to the prototype. All samples reset on reload. No system clipboard, files,
network or device permissions are used.

| Entry | What to try |
| --- | --- |
| [Saved access per device](access/compare.html) | Compare session approvals with the proposed pairing, saved controls and direct connection. |
| [Paired Devices](access/index.html) | Edit Orchid and Cedar independently, then switch to Sharing to connect as Orchid. |
| [Computers](index.html) | Discover or add a sample computer. Pair with Orchid, or edit Studio’s picture and connect. |
| [Desktop](session-controls/index.html) | [Control guide](session-controls/README.md) for the pull-down bar, example clipboard and keyboard profiles. |
| [Clipboard, files and host access](sharing/compare.html) | Compare the current and proposed Mac controls. Each screenshot opens that step in the interactive mockup. |
| [Client sharing](sharing/index.html) | Try automatic two-way text sync and file receipt, then stop sharing without leaving the desktop. |
| [Host sharing](index.html?view=auto-access) | Approve directions once and connect the sample client. |
| [Optional IP](index.html?view=any-ip) | Try hosting with the field empty or restrict requests to one address. |
| [Host This Mac](hosting/index.html) | Start the host, approve a device and share sample text and files. |
| [Design comparison](compare.html) | Seven side-by-side views of the original client and approved Apple silicon hosting journey. Click any image to try that screen. |
| [Debug](debug.html) | Example timing trace and simulated benchmark. The ordinary prototype never loads debug.js. |

## Proposed saved access

The [interactive comparison](access/compare.html) shows the Mac host
and Mac client together. The sample host is Harbor. The client is Orchid.
The two sides use the same permissions in this walkthrough. Switch between
**Hosting** and **Sharing** below the window to try both sides. Opening a
different sample state or reloading starts that example from scratch.

| Earlier session approvals | Proposed saved settings |
| --- | --- |
| The host pairs a device, then approves access on every connection. | On the [first pairing](index.html?view=device-pin), the host sees all seven options on. Changes are saved against the client’s certificate. The device can reconnect while hosting is on. |
| The client chooses clipboard and file directions again. | On the [client](index.html?view=saved-connect), **Connect** opens the desktop with the saved permissions. Only new plain text syncs. Incoming files save to `Downloads/Daylight` and stay closed. |
| The host can forget a paired device to remove access. | The host can also block a device without forgetting it. [Older pairings](index.html?view=device-upgrade) start blocked and get one review before hosting. Cancel leaves hosting off. |

1. On [Harbor](index.html?view=device-setup), choose **Start Hosting**.
   Advertising is off. Leave **Allowed Device IP** blank or specify a
   single client. On the sample Ethernet network Orchid uses
   `192.168.1.42` and Cedar uses `192.168.1.58`. An IP filter applies in
   addition to pairing.
2. Click **Pair Orchid** below the window. Check the address and expand
   **Certificate** to see the full sample fingerprint. Enter **4826** and
   choose **Pair & Allow**. To limit access, change any option first.
   Turn off **Allow Connections** to pair without allowing access.
   Decline, an incorrect PIN or a timeout leaves the device unpaired.
3. Click **Sharing** below the window, then **Connect**. Try a sample
   copy before opening **Clipboard & Files**. **Stop Sharing** cancels
   unfinished transfers and pauses sharing for this connection. The next
   connection uses the saved settings again.
4. Switch back to **Hosting** and open **Paired Devices**. Change access
   for Orchid. **Save & Disconnect** immediately ends the affected session
   and cancels transfers. Reconnect to use the new permissions. Editing
   Cedar leaves Orchid connected. To compare both devices, start from
   [two saved clients](index.html?view=device-ready). Only one client can
   be connected at a time.
5. To block future connections, turn off **Allow Connections** and save.
   To restore access, turn it back on. **Forget Device** removes the
   pairing and its settings, so a fresh PIN is required. **End Session**
   allows reconnection. **Stop Hosting** keeps the pairing but takes the
   host offline. Hosting requires Daylight to stay open.

[Host options](access/devices.png) · [First pairing](access/pairing.png) ·
[Client panel](access/client.png) · [Limited permissions](36-saved-limited.png)

## Earlier per-session sharing design

The [review](sharing/compare.html) uses two sample Macs. Orchid is the
client and Harbor is the host. The two examples run independently. They
simulate the other device and leave the native app and network unchanged.

| Current | Proposed |
| --- | --- |
| The clipboard button offers Sunshine paste and the Linux SSH setup. | On a verified Daylight session the same button opens **Clipboard & Files**. Sunshine keeps its existing controls. |
| The host asks about each item. | Each Mac approves directions once per connection. New clipboard text syncs automatically and incoming files save without prompts. |
| **Start Hosting** needs the other device’s address. | A blank **Allowed Device IP** permits pairing requests from any IP that can reach the selected interface. One IPv4 address restricts requests to that device address. |

1. Open [client sharing](sharing/index.html). Select any combination of
   send and receive for clipboard and files. All four start off. Choose
   **Allow for This Session**. The sample host permits all four. Try
   [limited permissions](index.html?view=sharing-partial) for a host that
   only sends text and receives files.
2. Use **Copy sample** on either Mac below the window. With both directions
   enabled, the two [sample clipboards](sharing/demo.png) update together.
   Click the editor to capture input. Copy a line with ⌘C on Harbor or
   use ⌘V there after copying on this Mac. Only new plain text syncs.
   Existing contents stay put on connection. Empty, protected and over
   32 KiB items are skipped. A synced write never triggers another send.
3. Choose **Send File…** to send just the selected file. **File from Harbor**
   simulates an incoming transfer. The receiver automatically saves to
   `Downloads/Daylight`, keeps files closed and adds a number to
   [duplicate names](index.html?view=sharing-collision). Try [simultaneous
   transfers](index.html?view=sharing-progress) and cancel either independently.
4. **Stop Sharing…** cancels unfinished transfers and keeps the desktop
   open. A new connection needs fresh approvals. If the initial request
   [fails before joining](index.html?view=sharing-retry), try again on
   the same desktop.
5. Try [host setup](index.html?view=any-ip). Blank includes whitespace.
   There is no implicit subnet filter. A typed restriction survives a
   network change. Correct an invalid entry or clear it to start. Discovery
   starts off independently. The host still verifies the requesting device’s
   PIN and approves each session. The example PIN is **4826**. In
   [Allow a Session](index.html?view=auto-access), choose directions,
   click **Allow Once**, then **Connect as Orchid**.

[Client comparison](sharing/client.png) · [Directions](sharing/directions.png) ·
[Automatic clipboard](sharing/automatic.png) · [Transfers](sharing/transfers.png) ·
[Host approval](sharing/approval.png) · [Host comparison](sharing/host.png)

## Current hosting walkthrough

This baseline preserves the current per-item prompts for comparison. Use
[the proposed host](index.html?view=any-ip) to try automatic sharing.

The [native build](../../README.md#test-from-another-mac) adds **Host This Mac**
below the saved computers on Apple silicon. Outgoing connections
to Sunshine keep their current picture settings, keyboard controls and
SSH clipboard. The controls below the window simulate another device or
load a sample state. They appear only in the walkthrough. The native host
identifies paired devices by a short certificate fingerprint. The simulated
client also demonstrates transfers while the outgoing Mac UI is pending.

1. Open [Hosting](hosting/index.html) or use **Open walkthrough** in the
   comparison and select **Host This Mac**. Choose a display, interface
   and one permitted IP address. The example uses Harbor and Orchid on a
   /24 LAN. Advertising is opt-in. Click **Start Hosting**.
2. Below the window, click **Request Pairing**. Enter Orchid’s sample PIN
   **4826** on Harbor within 90 seconds. A wrong PIN, denial or timeout
   requires a fresh request. Only pairing is remembered. Names in this
   sample are illustrative labels for the paired identities.
3. Choose **Allow Session…**. The selected display is visible for that
   session. Keyboard and mouse, system audio and four independent sharing
   directions default off. Choose **Allow Once**, then **Connect as Orchid**
   below the window within 60 seconds. **Let Expire** simulates a timeout.
4. Try **Send Text…** and **Send File…**. Use **Offer Text** and **Offer
   File** below the window to simulate Orchid sending to Harbor. The sample
   client accepts only the approved directions. Each transfer requires a
   decision. Folder and file choices are fictional. Run one transfer each
   way and cancel either independently.
5. **Session Details… → Stop Sharing** leaves the desktop connected.
   **End Session** keeps hosting available. **Stop Hosting** closes the
   host. **Paired Devices… → Forget…** removes trust and ends the session.
   No settings survive reloading the prototype.

Use **Show a state…** for denied screen recording, a dropped network,
expired approval, a duplicate file name or a Moonlight connection without
Daylight sharing. **Open System Settings…** simulates returning with
permission granted. Hosting must be restarted explicitly. To recover
from a file collision, choose a different folder.

[Setup](05-hosting.png) · [Pairing](06-pairing.png) · [Permissions](07-access.png) ·
[Connected](08-connected.png) · [File offer](09-file.png) · [Network loss](10-network.png)

## Shared implementation

The picker follows [ComputerPicker](../../Sources/Daylight/ComputerPicker.swift).
The single [desktop](session.js) follows [SessionControlBar](../../Sources/Daylight/SessionControlBar.swift),
[StreamControls](../../Sources/Daylight/StreamControls.swift) and
[ClipboardControls](../../Sources/Daylight/ClipboardControls.swift).
[Components](components.js) supplies icons, fields, rows, menus, sheets and the
sharpening slider. [Appearance](daylight.css) supplies light and dark system
colours, type and opaque surfaces. These are HTML equivalents of the native
views. The Mac app does not load these files.

## Verification

With Xcode selected, run `swift Scripts/mockups.swift check` from the project
root for the offscreen WebKit interactions. Run `swift Scripts/mockups.swift`
to also regenerate the saved renders. Pass a scene name such as `desktop`
to regenerate just one. Use `swift Scripts/mockups.swift sharing-check`
for the client sharing flow and `swift Scripts/mockups.swift sharing-review`
to rebuild the side-by-side images after rendering their source scenes.
Use `sharing-demo` for the sample clipboard walkthrough image.
The client detail renders focus on the toolbar and its active controls.
Use `device-check` and `saved-check` to exercise the saved access walkthrough.
Use `access-review` to regenerate its comparisons after rendering the scenes.

[Picker](01-hosts.png) · [Desktop](02-desktop.png) ·
[Statistics](03-statistics.png) · [Debug statistics](04-debug-statistics.png)

## Wallpaper

The [Alpine Dawn illustration](alpine-dawn.png) was generated with the
built-in imagegen tool. The original PNG is used across the prototypes.

> Create a single original wallpaper illustration in a very wide 16:9 landscape
> format, 2560 × 1440 or higher. A serene luminous alpine lake just as the sun
> rises, an exceptionally beautiful mid-century travel art print meets a
> contemporary finely textured editorial landscape painting. A perfect softly
> glowing pale gold sun disk centred at 74% across and 34% down from the top,
> above distant hazy serrated mountain peaks, reflected as broken bands of warm
> light in the lake below. Delicate sweeping bands of peach and coral clouds in
> a luminous pale apricot and soft rose sky grading into faint cool mist-blue at
> the top. Layer after layer of angular mountain ridges fading in atmospheric
> haze, sunlit warm flanks, deep teal-blue shadows and cool blue distant peaks.
> Strong sweeping diagonals of dark forested ridges frame the lake. Individual
> elegant pine silhouettes, a taller cluster along the far left edge, smaller
> dark pines on the far right. Quiet expanse of rippled turquoise and inky blue
> water across the lower third and tiny tree-covered headlands. Rich petrol,
> deep ink navy, mineral teal, salmon and warm apricot. Intricate organic
> gouache detail inside large confident shapes, subtle tactile screenprinted
> grain, soft distant light, strong graphic contours and an elegant calm
> composition. Premium desktop wallpaper, full bleed to every edge. No
> interface, text, letters, logos, signatures, frames or borders. No people,
> boats, buildings, animals, roads or vehicles. No photography, 3D render,
> mockup or flat vector
> gradients.
