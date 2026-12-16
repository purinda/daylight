# Daylight

Daylight is a native Mac client for Linux desktops running
[Sunshine](https://github.com/SunshineStream/Sunshine). **0.9.3** streams
your desktop with stereo sound, keyboard and pointer input, and
[Mac paste through Sunshine](#shared-clipboard). Two-way sharing is optional.

The [0.9.0 download](https://github.com/purinda/daylight/releases/tag/v0.9.0)
supports discovery and saving computers only. Build 0.9.3 locally. When
ready to switch, disconnect and quit the older copy before opening 0.9.3.
Saved computers carry over.

## Build and open

Use macOS 14 or newer, Xcode with Swift 5.10 or newer, CMake, Perl and Make.
Run from the project root with the Xcode toolchain selected for this shell.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./Scripts/build-app.sh
open build/0.9.3/Daylight.app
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
4. Type in a blank Linux editor, move the pointer, scroll and check stereo
   playback. Click the small top handle or hover at the top edge for the
   session controls. Drag the handle to move the window. The controls hide
   in both windowed and fullscreen sessions without resizing the picture.
5. The keyboard menu selects **Editor** for Linux Ctrl shortcuts or
   **Terminal** for Ctrl+Shift+C/V. Physical Ctrl+C can interrupt a process.
   See [clipboard routing](#shared-clipboard) for ⌘V. Press **⌃⌥Esc** or
   click the pointer button to release input. Click the picture to recapture.
   **Statistics** shows decoded size, presented frame rate and network round
   trip when available.
6. Click the power button, close the window or quit to disconnect. Daylight
   leaves Desktop running on Linux. Click **Connect** again to resume.

Use **… → Pair Again** only after verifying a changed server independently.
**… → Forget Computer** removes credentials and the saved entry from this
Mac. To revoke the Mac on Linux, remove it from Sunshine’s paired devices.

## Shared Clipboard

**Mac → Linux works through Sunshine by default.** Copy a short piece of
plain text on the Mac, click into a blank Linux editor and press ⌘V.
Daylight queues text input for the focused app. The Linux clipboard stays
unchanged. No SSH setup or Linux helper is needed. For line breaks or tabs,
press ⌘V again within four seconds only if you intend to send them.

The app must support Linux Unicode input. Some apps may treat input as
shortcuts or Enter. Avoid secrets because Sunshine debug logs and clipboard
history can retain text. [Read the input limitations](docs/clipboard.md#sunshine-text-input)
before testing in a terminal. Without SSH, ⌘C copies within Linux.

Hover over **Clipboard** in the session bar to check both directions. A
solid arrow is available, a dashed arrow is inactive and a warning triangle
explains an SSH issue on hover or click. To keep shortcuts on Linux, disable
SSH and turn off **Type Mac text when SSH is unavailable**. Daylight remembers
this preference.

**Linux → Mac and two-way sharing** require an existing trusted SSH key login,
Python 3.8+ and a supported X11 or Wayland session. No Linux installation is
needed. Follow [first-use SSH setup](docs/clipboard.md#first-use-ssh), then
open **Clipboard**, enter the Linux desktop username and choose **Enable for
This Session**. Once ready, close the panel and click the desktop. Press ⌘C
on selected Linux text and wait for **Copied to Mac**. ⌘V now uses the
Linux clipboard and the selected keyboard profile. Both paths accept up to
32 KiB of plain text.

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
