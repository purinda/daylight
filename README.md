# Daylight

Daylight is a native macOS client in development for Linux desktops running
[Sunshine](https://github.com/SunshineStream/Sunshine). This first build can
**discover, check, save and forget computers**. Pairing, streaming, remote
input, clipboard sharing and session statistics are still planned.

## Daylight 0.9.0

[Daylight 0.9.0](https://github.com/purinda/daylight/releases/tag/v0.9.0)
targets Apple silicon Macs running macOS 14 or newer. Download the ZIP and
matching checksum to the same folder. In that folder, verify with
`shasum -a 256 -c Daylight-0.9.0-arm64.zip.sha256`, then unzip and
open Daylight in Finder. The app is ad-hoc signed and unnotarized, so macOS
may warn or block launch. You can also build it from source below.

Testing so far covers automated checks with local fixtures, DNS-SD and a
loopback server. A real Linux Sunshine session remains untested.

## Build and open

On macOS 14 or newer with Swift 5.10 or newer and the macOS SDK, run from
the project root

```sh
./Scripts/build-app.sh
open build/Daylight.app
```

You can also double-click `build/Daylight.app` in Finder. The script builds
for this Mac, packages the artwork and network privacy declarations, and
ad-hoc signs the bundle for local use. Pass `debug` for a debug build.
No installation, signing account or third-party packages are required.
To build a versioned ZIP and checksum under `build/` for this Mac's
architecture, run `./Scripts/package-app.sh`.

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

Daylight stores the reported UUID, display name and endpoint in
`~/Library/Application Support/Daylight/Computers.json`. It does not store
credentials. The saved list does not indicate live reachability. To remove
an entry locally, select it and choose **… → Forget Computer**. Duplicate IDs
and changed identities at saved addresses never silently replace entries.

### If discovery is empty

- Check Sunshine is advertising on the same network. Guest Wi-Fi, VPNs,
  routed subnets or multicast filtering can hide Bonjour announcements.
  **Retry** restarts browsing. Manual entry is always available.
- If macOS lists Daylight under **System Settings → Privacy & Security →
  Local Network**, check its permission. Manual entry still requires network
  access. If a check fails, confirm the host and HTTP port are reachable.
  Daylight permits local networking without a blanket transport exception.

## Tests

Run `swift test` with Xcode's Swift toolchain. If the standalone command line
tools cannot find XCTest, use a per-command developer directory

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift test
```

The default suite uses isolated fixtures and a loopback HTTP server. To
exercise DNS-SD on this Mac only, add
`-Xswiftc -DDAYLIGHT_LOCAL_DNSSD_TESTS --filter LocalBonjour`. These tests
advertise temporary services, check removal and take a discovered computer
through Add, server lookup, saving, reopening and forgetting.

## Mockups and plans

The [offline prototype](docs/mockups/index.html) illustrates future sessions
with fictional data. Open it locally in a browser. The [host picker](docs/mockups/01-hosts.png),
[Linux desktop](docs/mockups/02-desktop.png) and [simple statistics](docs/mockups/03-statistics.png)
are design references. The [developer mockup](docs/mockups/README.md)
shows the detailed diagnostics and benchmarks planned for debug builds only.

The first usable streaming release requires [plain-text clipboard sharing](docs/clipboard.md)
in both directions. The [desktop guide](docs/desktop.md), [architecture](docs/architecture.md),
[streaming core audit](docs/moonlight-core.md), [performance plan](docs/performance.md)
and [roadmap](docs/roadmap.md) describe the proposed design and release tests.
