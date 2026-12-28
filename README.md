<h1 align="center">
  <img src="docs/assets/daylight.png" alt="" width="64" height="64" valign="middle"> Daylight
</h1>

<p align="center">
  <a href="https://github.com/purinda/daylight/releases/tag/v1.5.0"><img src="https://img.shields.io/badge/release-v1.5.0-117D87?logo=github&amp;logoColor=white" alt="Release 1.5.0"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-176FA4?logo=apple&amp;logoColor=white" alt="macOS 14 or later">
  <img src="https://img.shields.io/badge/Apple%20silicon-arm64-245B73" alt="Apple silicon, arm64">
  <a href="https://github.com/SunshineStream/Sunshine"><img src="https://img.shields.io/badge/host-Sunshine-CC603C" alt="Host running Sunshine"></a>
</p>

<h2 align="center">Remote desktop for Mac and Sunshine</h2>

<p align="center">
  Host your Mac or connect to another desktop with hardware-accelerated video, stereo audio and familiar Mac shortcuts.
</p>

<h3 align="center">
  <a href="https://github.com/purinda/daylight/releases/download/v1.5.0/Daylight-1.5.0-arm64.zip"><ins>Download Daylight 1.5.0</ins></a>
  &nbsp;·&nbsp; <a href="#get-started"><ins>Get started →</ins></a>
</h3>

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/screenshots/controls.jpg">
    <img src="docs/screenshots/daylight.png" alt="An earlier Daylight build opens a saved computer, displays a remote text editor, reveals the previous session toolbar and shows two-way clipboard settings." width="100%">
  </picture>
</p>

<p align="center">
  <sub>15-second tour and screenshots from an earlier build · Sample computers and a simulated desktop with the previous toolbar</sub><br>
  <a href="docs/screenshots/discover.jpg">Discovery</a> ·
  <a href="docs/screenshots/computers.jpg">Computers</a> ·
  <a href="docs/screenshots/desktop.jpg">Desktop</a> ·
  <a href="docs/screenshots/controls.jpg">Session controls</a> ·
  <a href="docs/screenshots/clipboard.jpg">Clipboard</a> ·
  <a href="docs/screenshots/settings.jpg">Settings</a>
</p>

## Get started

On an Apple silicon Mac running macOS 14 or later,
[download the ZIP](https://github.com/purinda/daylight/releases/download/v1.5.0/Daylight-1.5.0-arm64.zip).
Quit any earlier copy, unzip the download and move **Daylight** to Applications.
Nerdstorm Pty Ltd signs this download with Developer ID and Apple has notarized it.
If you used an earlier build, macOS may ask for permission to share your screen or control your Mac again.

- **For iPhone and iPad**, turn on **Host This Mac** and pair on the same network.
  The mobile client can receive stereo sound, copy text and send files in either
  direction when the host allows it. Files sent to your Mac go to **Downloads → Daylight**.

- **Between two Macs**, install Daylight on both and choose
  [Host This Mac](#embedded-mac-host) on the Mac you want to control.
  [Clipboard and file sharing](#mac-to-mac-sharing) work in both directions
  without SSH.
- **For [Sunshine](https://github.com/SunshineStream/Sunshine)**, start a host
  with H.264 and an application named **Desktop**. [Add your computer](#add-a-computer)
  and [pair with Sunshine](#pair-and-test-a-desktop), or select a saved computer
  and click **Connect**. The [Sunshine clipboard](#shared-clipboard) uses SSH
  for two-way text on Linux.

[Release notes](https://github.com/purinda/daylight/releases/tag/v1.5.0) ·
[SHA-256 checksum](https://github.com/purinda/daylight/releases/download/v1.5.0/Daylight-1.5.0-arm64.zip.sha256) ·
[Build from source](#build-and-open) · [Test results](docs/roadmap.md#validation-results)

[Direct connections and account discovery](docs/direct-connections.md) explains local pairing and how two signed-in devices find each other.
The [network diagram](docs/direct-connections.md#how-a-client-device-reaches-a-mac) shows how a client device reaches a Mac from another network without port forwarding. Some networks prevent a direct connection.

## New in 1.5.0

- Pick up where you left off with a [last screen thumbnail](#last-screen-thumbnails)
  for each paired computer. Turn off **Remember Last Screen** to clear the
  picture and stop saving it on this Mac.
- Choose which display to share first on a Mac with multiple screens. A
  [compatible iPhone or iPad can switch displays](#switching-displays-from-iphone-or-ipad)
  without disconnecting. Paired devices can see every display offered by the host.
- Supported mobile clients can draw the pointer locally, so it can move
  between video frames. Daylight also keeps the Mac host active during
  playback and reduces repeated frames on a still desktop.

## Build and open

Use macOS 14 or newer, Xcode with Swift 5.10 or newer, CMake, Perl and Make.
Apple silicon builds also need Rust and Cargo 1.85 or newer and Python 3.
Run from the project root with the Xcode toolchain selected for this shell.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./Scripts/build-app.sh
open build/1.5.0/Daylight.app
```

The first build uses [the dependency script](Scripts/prepare-dependencies.sh)
to download and verify pinned source archives, then builds the static
streaming libraries under `.build/daylight-deps`. Subsequent builds reuse
them. See the [dependency list](Scripts/dependencies.md) for details.
The local build and ZIP made by these commands use ad hoc signing. These scripts do
not install or notarize the app. Run `./Scripts/build-app.sh debug` for a debug
build or `./Scripts/package-app.sh` for a ZIP and checksum.

For a public download, follow the [Developer ID release checklist](docs/distribution.md).

### Licence and source

Daylight is licensed under the [GNU General Public License, version 3 only](LICENSE)
(`GPL-3.0-only`). The app includes the licence and third-party notices in
`Contents/Resources/Licenses`. Third-party components retain their own licences.

For the release build, use the [1.5.0 source](https://github.com/purinda/daylight/archive/refs/tags/v1.5.0.zip)
and the [build instructions](#build-and-open). Set `DAYLIGHT_PUBLIC_ORIGIN=https://api.daylight-rd.app`
for the same account service as the download. The [native dependency list](Scripts/dependencies.md)
and [Cargo lockfile](Rust/daylight-host/Cargo.lock) identify the exact sources
used by the build.

### Sign local builds with Apple Development

For repeated host tests, use the same Apple Development certificate on
this Mac. In Xcode, open **Settings → Apple Accounts**, select your team
and open **Manage Certificates**. Use an existing Apple Development
identity or create one with **+**. A certificate marked **Not in Keychain**
is missing its local signing identity.

```sh
security find-identity -v -p codesigning
./Scripts/build-app.sh release --local
open .build/daylight-host-app/release/Daylight.app
```

With one valid Apple Development identity the build selects it automatically.
With several, set `DAYLIGHT_DEVELOPMENT_IDENTITY` to the full 40-character
fingerprint printed by `security`. The build stops if the selected identity
is unavailable. To explicitly test without a certificate, use
`./Scripts/build-app.sh release --local --adhoc`. Ad hoc builds can require
new permissions after every change.

Quit other copies before testing. macOS may request Screen Recording,
input or Keychain access once when the signature changes. After a restart,
make sure the same build reopened. Keep using the same signed copy for
the [two-Mac test](#test-from-another-mac).

## Add a computer

1. In Daylight, choose **Add Computer** or press ⌘N.
   This starts Bonjour discovery for `_nvstream._tcp` on the local network.
   Allow local network access if macOS asks.
2. Choose an advertised computer and check its address and port. Alternatively,
   enter a hostname or IP address such as `studio.local`, `192.0.2.8:47989`
   or `[2001:db8::1]:47989`. Use the GameStream HTTP port, normally 47989.
3. Click **Add**. Only then does Daylight request `/serverinfo` over HTTP
   from the selected endpoint. It expects a valid Sunshine UUID. Closing the
   sheet stops discovery and cancels any pending lookup. The server's reply
   is unencrypted and unauthenticated. Use a network you trust.

The saved list records the reported UUID, display name and endpoint in
`~/Library/Application Support/Daylight/Computers.json`. It does not
indicate live reachability. Duplicate IDs and changed identities at saved
addresses never silently replace entries.

## Pair and test a desktop

1. Connect both computers to the same trusted network. Check that Sunshine
   can capture the desktop, send input and encode H.264.
2. Select the computer in Daylight and click **Pair**. Sign in to
   Sunshine’s web interface, open **PIN**, enter the code shown on the
   Mac and confirm the device name. A successful pairing changes the Mac
   action to **Connect**. Pairing keys and the server certificate are stored
   in this Mac’s Keychain.
3. Start at **1080p** and 60 fps, or choose **720p** for slower links.
   For higher resolutions, see [Sharper desktop text](#sharper-desktop-text).
   Leave **Video** on **Automatic** to use HEVC when
   Sunshine advertises it and the Mac supports hardware decoding.
   Choose **H.264 only** for compatibility. Click **Connect** to verify the
   paired computer and launch or resume Desktop. If another application
   is running, finish it in Sunshine first.
4. Type in a blank document on the remote desktop, move the pointer,
   scroll and check stereo playback. Rest the pointer on the handle at the
   top centre for half a second or click it to open the controls immediately.
   The rest of the top edge stays available for resizing remote windows.
   Drag the handle to move the Daylight window outside fullscreen.
   In narrow windows, use **…** for more controls.
   The Daylight window keeps the video’s aspect ratio when resized.
   Fullscreen fits the whole picture, adding black bars if needed.
5. The keyboard menu selects **Editor** for Ctrl shortcuts or
   **Terminal** for Ctrl+Shift+C/V. Physical Ctrl+C can interrupt a process.
   See [clipboard routing](#shared-clipboard) for ⌘V. Press **⌃⌥Esc** or
   click the pointer button to release input. Click the picture to recapture.
   **Statistics** shows decoded size, presented frame rate and network round
   trip when available.
6. Click the power button, close the window or quit to disconnect. Daylight
   leaves the remote desktop running. Click **Connect** to resume, including
   after Mac sleep or a lost connection. A remembered clipboard account
   reconnects automatically.

Use **… → Pair Again** only after verifying a changed server independently.
**… → Forget Computer** removes credentials and the saved entry from this
Mac. To revoke access, remove the Mac from Sunshine’s paired devices.

## Last screen thumbnails

After a session, Daylight keeps a small still image of the last display you
viewed. The **Last session** preview is on by default for each paired
computer. It can show sensitive content to anyone who can see the computer
list on this Mac. It stays in this Mac’s local cache and never goes to the
account service or your other clients.

Select the computer and turn off **… → Remember Last Screen** to clear the
thumbnail and stop saving it. Turning it back on takes effect on the next
session. Forgetting or replacing the pairing clears the old image. If no
picture arrived, the last good image stays unless access was revoked.

## Sharper desktop text

Daylight saves picture settings for each computer. Select a computer
and click the size beside **Picture**.

- Choose **1440p** or **4K** at 60 fps, use **Match Mac Display** for the
  screen showing the picker, or enter the remote desktop’s exact pixel
  dimensions under **Custom**.
- **Automatic** learns from previous sessions to suggest a bitrate for
  the next connection. Choose **Manual** to enter 5–150 Mbps. Save and
  connect to apply the new size and bitrate.
- Daylight uses high-quality scaling when the picture is resized. During
  a stream, click the sliders button to adjust **Sharpening** live with
  Metal. Start at 25% and move left to turn it off.

For extra detail, match the stream to the resolution Sunshine captures.
A 4K stream of a 1080p desktop still contains only 1080p detail. Set the
display resolution on the host separately. Daylight leaves the host display
unchanged and does not create virtual monitors. Check **Statistics** for
the actual received size.

See [picture settings](docs/desktop.md#picture-settings) for the starting
bitrates and how Daylight adjusts them between sessions.

## Shared Clipboard

**Mac → remote desktop** uses ordinary Sunshine keyboard events by default.
Select a US keyboard layout on the host, copy `actual` on the Mac, focus a
blank document on the remote desktop and press ⌘V. This types the text
without changing the remote clipboard or requiring SSH.
Test with Caps Lock off. Keep the destination focused and let typing
finish before using the mouse or keyboard.

Typed paste accepts up to 1,024 bytes of printable US ASCII. For line
breaks or tabs, press ⌘V again within four seconds only if you intend to
send them. Enter can run a command. For Unicode or larger transfers on
Linux, use two-way sharing. [Typed paste limits](docs/clipboard.md#sunshine-text-input)
explain what to check if typing stops early. Without SSH, ⌘C copies within
the remote desktop.

Hover over **Clipboard** in the session bar to check both directions. A
solid arrow is available, a dashed arrow is inactive and a warning triangle
explains an SSH issue on hover or click. To keep both shortcuts on the
host, disable SSH and turn off **Type Mac text when SSH is unavailable**.
Daylight remembers this preference.

**Two-way sharing** requires a Linux host with a supported X11 or Wayland
desktop, SSH key login and Python 3.8 or later. Open **Clipboard** during
a stream, enter the desktop username and choose **Enable & Remember**.
Daylight reconnects automatically when you next stream that computer.
Use **Just Once** for temporary sharing.

To configure sharing before connecting, open **Daylight → Settings…** (⌘,),
choose the computer, enter the username, turn on **Connect automatically**
and click **Save**. **Disable SSH** in the stream stops sharing and turns off
automatic connections. **Forget Account** in Settings also clears the username.

Once ready, close the panel and click the desktop. Select text, press ⌘C
and wait for **Copied to Mac**. ⌘V now uses the remote clipboard and the
selected keyboard profile. Each direction supports up to 32 KiB of UTF-8
plain text.

Daylight honors existing SSH host keys. For a new address, enabling sharing
uses [trust on first use](docs/clipboard.md#first-use-ssh). Daylight remembers
the first key it receives in its own protected storage on this Mac. There
is no independent identity check on that first connection, so use a trusted
network. Changed or revoked keys block SSH. Disconnecting closes the SSH
channel. The [saved account](docs/clipboard.md#remembering-a-computer) and
host key stay on this Mac. Reconnecting never transfers text by itself.

## Troubleshooting

- For an empty list, check Sunshine is advertising on the same network.
  Guest Wi-Fi, VPNs and multicast filtering can hide Bonjour announcements.
  **Retry** restarts browsing. Manual entry is always available.
- If macOS asks for local network access, allow Daylight. If the alert
  shows `LOOKUP-LAN`, check **System Settings → Privacy & Security →
  Local Network** and try again. Manual entry also requires access. macOS
  may ask again after an update if the signing identity changes. For repeated
  tests, [sign local builds with Apple Development](#sign-local-builds-with-apple-development).
  [Apple’s TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)
  explains how macOS tracks app identity. If access is allowed, check the
  saved address and HTTP port.
- For an expired PIN, cancel the pending request in Sunshine and start a
  fresh pairing. If macOS asks for Keychain access after a rebuild, verify
  that the prompt names the Daylight copy you built.
- If **Connect** fails, note the step, code and attempt number before
  dismissing the alert. Daylight retries the initial status check once
  for transient network failures. It never automatically repeats a launch
  or resume request. A `LOOKUP` error occurs while checking Sunshine,
  before Daylight attempts to launch or resume Desktop. Check that the Mac
  can reach the saved address and port. For a `.local` name, make sure the
  network allows Bonjour. If a launch or resume was unconfirmed, check
  Sunshine’s running session before trying again.
- If clipboard sharing fails, check the error beside the attempted username.
  For a key login failure, confirm the Linux desktop account and its
  authorized Mac key. For a changed or revoked host key, stop and verify
  the server independently. See [SSH troubleshooting](docs/clipboard.md#ssh-troubleshooting).
- For a blank picture, check Sunshine’s display and encoder logs. For missing
  input, check Sunshine’s input permissions and click the picture to recapture.
  Reconnect with **H.264 only** to rule out an incompatible HEVC encoder.
  Daylight uses SDR video, stereo Opus and one stream per Mac
  process. Resolution and codec changes require reconnecting.

## Tests

With the same Xcode environment, run

```sh
./Scripts/prepare-dependencies.sh
./Tests/development-identity.sh
./Scripts/prepare-host.sh --check   # Apple silicon, requires rustfmt and Clippy
swift test --scratch-path .build/daylight-tests
python3 -B -m unittest discover -s Linux
```

Automated tests use fixtures and local media or loopback servers. They do
not verify capture, playback or input against your Sunshine host. To
exercise DNS-SD on this Mac only, add
`-Xswiftc -DDAYLIGHT_LOCAL_DNSSD_TESTS --filter LocalBonjour`. These tests
advertise temporary services, check removal and take a discovered computer
through Add, server lookup, saving, reopening and forgetting.

## Embedded Mac host

**Host This Mac** runs inside Daylight and starts off. You can host one
connection at a time. Keep Daylight open while you use the other Mac.
Only pair devices you trust. Their access stays in effect across sessions
whenever hosting is on.

### Test from another Mac

1. Open Daylight 1.5.0 on both Macs. Connect them to the same trusted
   private network. On the host, choose **Host This Mac** and select the
   starting display and network. Leave the optional IP field empty to accept requests
   from any IPv4 address reaching that interface, or enter the other Mac’s
   IPv4 address to restrict it. Both modes require pairing. Keep
   **Show on Local Network** off for a direct test.
2. Click **Start Hosting**. Daylight checks Screen Recording first, then
   keyboard and mouse control, before pairing begins. If prompted, click
   **Open System Settings…** and allow Daylight access. For keyboard and
   mouse control on macOS 27.3, this opens
   [System & App Protection Override](https://support.apple.com/en-us/149699).
   Return to Daylight and click **Start Hosting** again. If macOS requires
   a restart, reopen the same build.

   If you skip keyboard and mouse access, Daylight offers **Start Without
   Control** only when no paired device has both **Allow Connections** and
   **Keyboard and mouse** enabled. Review saved access in **Paired Devices…**.
   Allow local network access if prompted and check that the firewall allows
   incoming connections to Daylight.
3. On the other Mac, choose **Add Computer**, enter the **host’s** IPv4 address
   shown next to the network, add it and choose **Pair**. On the host, check
   the requesting device and enter the four-digit PIN within 90 seconds.
   New devices start with connections, keyboard and mouse, audio and both
   directions for clipboard and files enabled. **Start Without Control**
   turns off only **Keyboard and mouse** for new devices. Review the switches
   and choose **Pair & Allow**. If macOS revokes control during pairing,
   restore access in System Settings or turn off **Keyboard and mouse**.
   If the PIN expires, leave hosting on and choose **Pair** again on the other
   Mac to request a new PIN.
4. Choose **Connect** on the other Mac. Disconnect and connect again.
   Daylight uses the saved settings without asking on either Mac. Start
   at 1080p, 60 fps, SDR. Only one controller can stream at a time.
5. In **Paired Devices…**, try turning off keyboard and mouse for the
   connected device. **Save & Disconnect** ends that stream and cancels
   unfinished transfers. On reconnect, input stays on the client. Editing
   a different device leaves the current stream running.
6. **End Session** disconnects the device and keeps hosting available.
   **Stop Hosting**, closing the main window, quitting, sleep or switching
   users ends hosting. Pairings stay in the Mac Keychain. Use **Paired
   Devices…** to check a fingerprint, choose between devices or forget one.

**Allow Connections** blocks or restores access without losing other
settings. **Forget Device…** removes the pairing. Devices paired before
saved access need one review on the host before it opens to connections.
Turn on **Allow Connections** for the ones you trust, then choose
**Save & Start Hosting**. After saving, use this build or a newer compatible
build to read the updated Keychain record.

If the selected network or active display disappears, review the selection and start
hosting again. If port 47989 is busy, check for another active host. After
quitting an older build, allow about 30 seconds for a recently closed
connection to expire before trying **Start Hosting** again.
Keep sensitive windows and notifications off all displays available to the
client. Keyboard and mouse access lets a trusted peer operate apps on this Mac.

### Switching displays from iPhone or iPad

With a single display, Daylight starts sharing that screen automatically
when you start hosting. With multiple displays, select a thumbnail under
**Start sharing with** before starting the Mac host.
If Screen Recording access is still pending, Daylight shows numbered tiles.
An authorised iPhone or iPad can view any of the listed displays, including
when keyboard and mouse access is disabled. Open **Display** in the session
toolbar and choose a screen. Each connection starts on the Mac’s choice.

If a switch fails, the previous screen stays active. Try again from the alert.
Unplugging the active screen ends sharing. If you connect a new display,
restart hosting to make it available. The menu appears only when a compatible
Daylight host offers multiple displays. Sunshine and existing Mac clients
keep their previous controls.

### Mac-to-Mac sharing

The Daylight client joins automatically after the first picture. Open
**Clipboard & Files** in the session bar to see the directions allowed by
the host. No item needs a separate confirmation.

- Copy fresh plain text on either Mac and paste it on the other. Existing
  clipboard contents stay local. Text over 32 KiB, file URLs and items
  marked sensitive are skipped. Other apps may copy unmarked secrets.
  Use **Stop Sharing…** before copying private text.
- Choose **Send File…** on either Mac to send one regular file up to 8 GiB.
  The receiving Mac saves it in `~/Downloads/Daylight`, keeps both copies
  on a name collision and leaves the file closed. If macOS asks, allow
  Downloads access. A shared or linked Daylight folder cannot be used.
- Once the other device confirms the save, the sender shows the folder
  under **Sent to**. On a Mac, open **Finder → Downloads → Daylight**.
  On an iPhone or iPad, open **Files → Browse → On My iPhone** or
  **On My iPad**, then **Daylight → Received**. If an older client
  doesn't identify its folder, the hosting Mac lists all three paths.
- Cancel a transfer or stop sharing on either Mac without ending the desktop.
  Reconnect to restart sharing. A failed sharing request leaves video running.

Stock Moonlight compatibility and a physical two-device session still need
verification.

To exercise the host on one Apple silicon Mac, use the Xcode environment
above and run

```sh
./Scripts/prepare-dependencies.sh
swift test -c release --scratch-path .build/daylight-host-swift \
  --filter 'ApplicationSessionTests|HostPanelModelTests|HostNavigationTests|LoopbackStreamTests/testHostPanel'
```

These tests drive the app's session model through PIN pairing, an encrypted
1440p H.264 stream and a 4K HEVC reconnect. They exchange clipboard text and
files in both directions and check cancellation and revocation. Both endpoints
run inside the tests on loopback. They use generated pictures, in-memory
audio, recorded input, private pasteboards and temporary files.

See the [architecture](docs/host-architecture.md) and
[delivery checklist](docs/host-milestones.md).

## Mockups and plans

Open the [interactive mockups](docs/mockups/index.html) locally in a browser.
The [computer picker](docs/mockups/01-hosts.png), [desktop controls](docs/mockups/02-desktop.png)
and [statistics](docs/mockups/03-statistics.png) use one set of components
modelled on the Mac app.

[Compare the client and host designs](docs/mockups/compare.html)
or try [Host This Mac](docs/mockups/hosting/index.html) with fictional devices.
The [walkthrough](docs/mockups/README.md) covers pairing, consent and recovery.
All actions in the walkthrough are simulated.

Validate [both clipboard directions](docs/clipboard.md#first-experiment)
on each target desktop. The [desktop guide](docs/desktop.md), [architecture](docs/architecture.md),
[streaming core audit](docs/moonlight-core.md), [performance plan](docs/performance.md)
and [roadmap](docs/roadmap.md) describe the proposed design and release tests.

Run the [streaming benchmarks](docs/benchmarks.md) to compare the Mac host
and iOS client with the [rollback baseline](Benchmarks/baseline.md).
