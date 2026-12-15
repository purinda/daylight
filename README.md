# Daylight

Daylight is a native Mac client for Linux desktops running
[Sunshine](https://github.com/SunshineStream/Sunshine). **0.9.2** streams
your desktop with stereo sound, keyboard and pointer input, fullscreen
controls that hide and optional [two-way text sharing](#shared-clipboard).

The [0.9.0 download](https://github.com/purinda/daylight/releases/tag/v0.9.0)
supports discovery and saving computers only. Build 0.9.2 locally. When
ready to switch, disconnect and quit the older copy before opening 0.9.2.
Saved computers carry over.

## Build and open

Use macOS 14 or newer, Xcode with Swift 5.10 or newer, CMake, Perl and Make.
Run from the project root with the Xcode toolchain selected for this shell.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./Scripts/build-app.sh
open build/0.9.2/Daylight.app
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
   for slower links. Click **Connect**. Each connection verifies the paired
   identity and launches or resumes Desktop. If another application is
   running, finish it in Sunshine first.
4. Type in a Linux editor, move the pointer, scroll and check stereo playback.
   **Editor** maps common Command shortcuts to Linux Ctrl shortcuts. In a
   terminal, choose **Terminal** to send Ctrl-Shift-C/V for ⌘C/⌘V. Physical
   Ctrl-C still interrupts. The clipboards stay separate until you opt in.
5. Press **⌃⌥Esc** or click **Release Input** to return control to macOS.
   Click the picture to capture again. Use the full-screen button or
   resize the window to fit the picture. In fullscreen, move the pointer
   to the top edge to reveal the controls over the picture. **Statistics**
   shows decoded size, presented frame rate and estimated network round
   trip when available.
6. **Disconnect**, close the window or quit to end the Mac stream. Daylight
   leaves Desktop running on Linux. Click **Connect** again to resume.

Use **… → Pair Again** only after verifying a changed server independently.
**… → Forget Computer** removes credentials and the saved entry from this
Mac. To revoke the Mac on Linux, remove it from Sunshine’s paired devices.

## Shared Clipboard

Sharing is off for every new stream. It needs the logged-in Linux desktop
user’s **existing SSH key login**, Python 3.8+ and a supported X11 or Wayland
session. Sunshine pairing cannot grant clipboard access. Daylight runs its
bundled helper through SSH without installing files or a service on Linux.

1. In Mac Terminal, verify the SSH host key for the exact address saved in
   Daylight against a fingerprint from the Linux computer. Check that
   key-based login works without a password. [Setup and limitations](docs/clipboard.md)
   cover unrecognized keys and unsupported desktops.
2. While streaming, choose **Clipboard**, enter your Linux username and
   select **Enable for This Session**. Wait for **Ready**. Close the panel
   and click the desktop to control it again.
3. Select Linux text and press ⌘C. Wait for **Copied to Mac**, then switch
   to a Mac app and paste. For the other direction, copy text on the Mac,
   return to Daylight, focus the Linux destination and press ⌘V.
4. Use **Get Linux Clipboard** for text copied with a Linux menu. Choose
   **Disable** to restore Linux-only shortcuts. An enabled but unavailable
   connection blocks ⌘C/V so a failed transfer cannot paste stale text.

Only plain text up to 32 KiB is supported. Clipboard managers on either
computer may retain copied text. Avoid transferring secrets.

## Troubleshooting

- For an empty list, check Sunshine is advertising on the same network.
  Guest Wi-Fi, VPNs and multicast filtering can hide Bonjour announcements.
  **Retry** restarts browsing. Manual entry is always available.
- If macOS lists Daylight under **System Settings → Privacy & Security →
  Local Network**, check its permission. Manual entry still requires network
  access. If a check fails, confirm the host and HTTP port are reachable.
  Daylight permits local networking without a blanket transport exception.
- For an expired PIN, cancel the pending request in Sunshine and start a
  fresh pairing. If macOS asks for Keychain access after a rebuild, verify
  that the prompt names the Daylight copy you built.
- For a blank picture, check Sunshine’s display and encoder logs. For missing
  input, check Linux input permissions and click the picture to recapture.
  The current data path uses H.264 SDR, stereo Opus and one stream per Mac
  process. Resolution changes require reconnecting.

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

The [offline prototype](docs/mockups/index.html) illustrates the design
with fictional data. Open it locally in a browser. The [host picker](docs/mockups/01-hosts.png),
[Linux desktop](docs/mockups/02-desktop.png) and [simple statistics](docs/mockups/03-statistics.png)
are design references. The [developer mockup](docs/mockups/README.md)
shows the detailed diagnostics and benchmarks planned for debug builds only.

Validate [both clipboard directions](docs/clipboard.md#first-experiment)
on each target desktop. The [desktop guide](docs/desktop.md), [architecture](docs/architecture.md),
[streaming core audit](docs/moonlight-core.md), [performance plan](docs/performance.md)
and [roadmap](docs/roadmap.md) describe the proposed design and release tests.
