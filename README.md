<h1 align="center">
  <img src="docs/assets/daylight.png" alt="" width="64" height="64" valign="middle"> Daylight
</h1>

<p align="center">
  <a href="https://github.com/purinda/daylight/releases/tag/v1.1.1"><img src="https://img.shields.io/badge/release-v1.1.1-117D87?logo=github&amp;logoColor=white" alt="Release 1.1.1"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-176FA4?logo=apple&amp;logoColor=white" alt="macOS 14 or later">
  <img src="https://img.shields.io/badge/Apple%20silicon-arm64-245B73" alt="Apple silicon, arm64">
  <a href="https://github.com/SunshineStream/Sunshine"><img src="https://img.shields.io/badge/host-Sunshine%20on%20Linux-CC603C?logo=linux&amp;logoColor=white" alt="Host running Sunshine on Linux"></a>
</p>

<h2 align="center">Your Linux desktop on your Mac.</h2>

<p align="center">
  Daylight is a native macOS client built for low-latency streaming with <a href="https://github.com/SunshineStream/Sunshine">Sunshine</a>.<br>
  Use familiar Mac shortcuts in Linux apps, stream stereo audio and <a href="#shared-clipboard">copy text both ways</a>.
</p>

<h3 align="center">
  <a href="https://github.com/purinda/daylight/releases/download/v1.1.1/Daylight-1.1.1-arm64.zip"><ins>Download Daylight 1.1.1</ins></a>
  &nbsp;·&nbsp; <a href="#get-started"><ins>Get started →</ins></a>
</h3>

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/screenshots/controls.jpg">
    <img src="docs/screenshots/daylight.png" alt="Daylight opens a saved computer, displays a Linux editor, reveals the session toolbar and shows two-way clipboard settings." width="100%">
  </picture>
</p>

<p align="center">
  <sub>15-second tour · Native Daylight screens with sample computers and a simulated Linux desktop</sub><br>
  <a href="docs/screenshots/discover.jpg">Discovery</a> ·
  <a href="docs/screenshots/computers.jpg">Computers</a> ·
  <a href="docs/screenshots/desktop.jpg">Desktop</a> ·
  <a href="docs/screenshots/controls.jpg">Session controls</a> ·
  <a href="docs/screenshots/clipboard.jpg">Clipboard</a> ·
  <a href="docs/screenshots/settings.jpg">Settings</a>
</p>

## Get started

1. Start Sunshine on Linux. On an Apple silicon Mac running macOS 14 or later,
   [download the ZIP](https://github.com/purinda/daylight/releases/download/v1.1.1/Daylight-1.1.1-arm64.zip).
2. Quit any earlier copy, unzip the download and open **Daylight**. The app
   is signed locally and has not been notarized, so macOS may show a warning.
3. [Add your computer](#add-a-computer) and [pair with Sunshine](#pair-and-test-a-desktop).
   If you're upgrading, select your saved computer and click **Connect**.

[Release notes](https://github.com/purinda/daylight/releases/tag/v1.1.1) ·
[SHA-256 checksum](https://github.com/purinda/daylight/releases/download/v1.1.1/Daylight-1.1.1-arm64.zip.sha256) ·
[Build from source](#build-and-open) · [Test results](docs/roadmap.md#validation-results)

## Build and open

Use macOS 14 or newer, Xcode with Swift 5.10 or newer, CMake, Perl and Make.
Run from the project root with the Xcode toolchain selected for this shell.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./Scripts/build-app.sh
open build/1.1.1/Daylight.app
```

The first build uses [the dependency script](Scripts/prepare-dependencies.sh)
to download and verify pinned source archives, then builds the static
streaming libraries under `.build/daylight-deps`. Subsequent builds reuse
them. See the [dependency list](Scripts/dependencies.md) for details.
The build script signs the app locally for this Mac. It does
not install or notarize it. Run `./Scripts/build-app.sh debug` for a debug
build or `./Scripts/package-app.sh` for a ZIP and checksum. Third-party
notices are in the bundle under `Contents/Resources/Licenses`. Review
[licensing and source obligations](docs/architecture.md) before distribution.

## Add a computer

1. Start Sunshine on Linux. In Daylight choose **Add Computer** or press ⌘N.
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

1. On Linux, check that Sunshine can capture the logged-in desktop, send
   input and encode H.264. Its application list needs an entry named
   **Desktop**. Start on a trusted LAN with both computers on the same network.
2. Select the computer in Daylight and click **Pair**. On Linux, sign in
   to Sunshine’s web interface, open **PIN**, enter the code shown on the
   Mac and confirm the device name. A successful pairing changes the Mac
   action to **Connect**. Pairing keys and the server certificate are stored
   in this Mac’s Keychain.
3. Choose **1080p** at 60 fps and 20 Mbps, or **720p** at 60 fps and 10 Mbps
   for slower links. Leave **Video** on **Automatic** to use HEVC when
   Sunshine advertises it and the Mac supports hardware decoding.
   Choose **H.264 only** for compatibility. Click **Connect** to verify the
   paired computer and launch or resume Desktop. If another application
   is running, finish it in Sunshine first.
4. Type in a blank Linux editor, move the pointer, scroll and check stereo
   playback. Click the small top handle or hover at the top edge for the
   session controls. Drag the handle to move the window. Resizing follows
   the shape of the received video. Fullscreen fits the whole picture,
   adding black bars if needed. Hover near the top or over the handle to
   reveal controls without resizing the stream.
5. The keyboard menu selects **Editor** for Linux Ctrl shortcuts or
   **Terminal** for Ctrl+Shift+C/V. Physical Ctrl+C can interrupt a process.
   See [clipboard routing](#shared-clipboard) for ⌘V. Press **⌃⌥Esc** or
   click the pointer button to release input. Click the picture to recapture.
   **Statistics** shows decoded size, presented frame rate and network round
   trip when available.
6. Click the power button, close the window or quit to disconnect. Daylight
   leaves Desktop running on Linux. Click **Connect** to resume, including
   after Mac sleep or a lost connection. A remembered clipboard account
   reconnects automatically.

Use **… → Pair Again** only after verifying a changed server independently.
**… → Forget Computer** removes credentials and the saved entry from this
Mac. To revoke the Mac on Linux, remove it from Sunshine’s paired devices.

## Shared Clipboard

**Mac → Linux** uses ordinary Sunshine keyboard events by default. Select
a US keyboard layout on Linux, copy `actual` on the Mac, focus a blank Linux
editor and press ⌘V. The Linux clipboard stays unchanged. No SSH setup or
Linux helper is needed. Test with Caps Lock off. Keep the destination
focused and let typing finish before using the mouse or keyboard.

Typed paste accepts up to 1,024 bytes of printable US ASCII. For line
breaks or tabs, press ⌘V again within four seconds only if you intend to
send them. Enter can run a command. For Unicode or larger transfers, use
SSH. [Typed paste limits](docs/clipboard.md#sunshine-text-input) explain
what to check if typing stops early. Without SSH, ⌘C copies within Linux.

Hover over **Clipboard** in the session bar to check both directions. A
solid arrow is available, a dashed arrow is inactive and a warning triangle
explains an SSH issue on hover or click. To keep shortcuts on Linux, disable
SSH and turn off **Type Mac text when SSH is unavailable**. Daylight remembers
this preference.

**Linux → Mac and two-way sharing** require SSH key login, Python 3.8+
and a supported X11 or Wayland desktop. Open **Clipboard** during
a stream, enter the Linux desktop username and choose **Enable & Remember**.
Daylight reconnects automatically when you next stream that computer.
Use **Just Once** for temporary sharing.

To configure sharing before connecting, open **Daylight → Settings…** (⌘,),
choose the computer, enter the Linux username, turn on **Connect automatically**
and click **Save**. **Disable SSH** in the stream stops sharing and turns off
automatic connections. **Forget Account** in Settings also clears the username.

Once ready, close the panel and click the desktop. Press ⌘C on
selected Linux text and wait for **Copied to Mac**. ⌘V now uses the Linux
clipboard and the selected keyboard profile. Each direction supports up to
32 KiB of UTF-8 plain text.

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
  may ask again after an update because these local builds use ad hoc
  signatures.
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
  input, check Linux input permissions and click the picture to recapture.
  Reconnect with **H.264 only** to rule out an incompatible HEVC encoder.
  Daylight uses SDR video, stereo Opus and one stream per Mac
  process. Resolution and codec changes require reconnecting.

## Tests

With the same Xcode environment, run

```sh
./Scripts/prepare-dependencies.sh
swift test --scratch-path .build/daylight-tests
python3 -B -m unittest discover -s Linux
```

Automated tests use fixtures and local media or loopback servers. They do
not verify capture, playback or input against your Linux computer. To
exercise DNS-SD on this Mac only, add
`-Xswiftc -DDAYLIGHT_LOCAL_DNSSD_TESTS --filter LocalBonjour`. These tests
advertise temporary services, check removal and take a discovered computer
through Add, server lookup, saving, reopening and forgetting.

## Mockups and plans

Try the [session controls mockup](docs/mockups/session-controls/index.html)
to explore the handle, keyboard menu and clipboard directions offline.

The [original prototype](docs/mockups/index.html) illustrates the design
with fictional data. Open it locally in a browser. The [host picker](docs/mockups/01-hosts.png),
[Linux desktop](docs/mockups/02-desktop.png) and [simple statistics](docs/mockups/03-statistics.png)
are design references. The [developer mockup](docs/mockups/README.md)
shows the detailed diagnostics and benchmarks planned for debug builds only.

Validate [both clipboard directions](docs/clipboard.md#first-experiment)
on each target desktop. The [desktop guide](docs/desktop.md), [architecture](docs/architecture.md),
[streaming core audit](docs/moonlight-core.md), [performance plan](docs/performance.md)
and [roadmap](docs/roadmap.md) describe the proposed design and release tests.
