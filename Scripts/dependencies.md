# Daylight streaming dependencies

From the repository root on macOS, use Xcode with the macOS SDK, CMake, Perl,
make and curl. The first preparation downloads archives from GitHub, verifies
each SHA-256 before extraction and compiles static libraries locally for the
current Mac and macOS 14. No system installation or Git checkout is involved.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
Scripts/prepare-dependencies.sh
swift test --scratch-path .build/stream-engine --filter DaylightStreamTests
```

All SwiftPM scratch paths use the same streaming archive and headers in
`.build/daylight-deps`. Preparation is cached and serialised across builds.
It also collects the upstream notices in `.build/daylight-deps/licenses`.
The app build runs preparation automatically. Run it manually before invoking
SwiftPM directly after a clean checkout or deleting `.build`. Detailed compiler
output is in `.build/daylight-deps/build.log`. Set `CMAKE_BUILD_PARALLEL_LEVEL`
to limit parallel compilation.

| Source | Role | Upstream licence |
| --- | --- | --- |
| [moonlight-common-c bf0fe07](https://github.com/moonlight-stream/moonlight-common-c/tree/bf0fe07b3df9b1250c9627bbebe18c30c7b5118b) | Pairing and GameStream transport | GPLv3 |
| [cgutman/enet dc2b340](https://github.com/cgutman/enet/tree/dc2b340ad5014bdda041b331a118410569475e04) | Core-specific ENet ABI | MIT |
| [nanors 5438d0e](https://github.com/sleepybishop/nanors/tree/5438d0e7a3740edd3986b3d844a0988113bfa228) | Client packet recovery and host video parity | MIT |
| [OpenSSL 4.1.1](https://github.com/openssl/openssl/tree/openssl-4.1.1) | libcrypto for the core and pairing | Apache 2.0 |
| [Expat 2.11.0](https://github.com/libexpat/libexpat/tree/R_2_11_0) | Pairing XML | MIT |
| [Opus 1.6.1](https://github.com/xiph/opus/tree/v1.6.1) | Audio decoding and synthetic host encoding | BSD 3-Clause |

Keep the core and its exact ENet and nanors pins together. The preparation
script is the build recipe and checksum record. Before distributing a linked
app, review licence compatibility and corresponding source delivery for
the actual build. This list describes third-party software only.

## Embedded host on Apple silicon

Install Rust and Cargo 1.85 or newer and Python 3. The preparation script
also runs [prepare-host.sh](prepare-host.sh) on arm64. Cargo builds the
[host library](../Rust/daylight-host/Cargo.toml) with its checked-in lockfile.
RustCrypto `sha2` verifies file contents. [host-notices.py](host-notices.py)
collects the dependencies’ MIT texts from Cargo metadata for the app bundle.
Native Intel client builds omit this library.

After Rust edits, rerun `Scripts/prepare-host.sh` before calling SwiftPM
directly. SwiftPM tracks the archive digest in `.build/daylight-host/archive.h`
to relink a changed library. `Scripts/prepare-host.sh --check` also runs
rustfmt, Clippy and the debug and release Rust suites. A build through
`Scripts/build-app.sh` always prepares both libraries automatically.
