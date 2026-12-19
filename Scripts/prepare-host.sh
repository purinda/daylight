#!/bin/sh
# Link one native Rust library into the Apple silicon build of Daylight.
set -eu
cd "$(dirname "$0")/.."
case "$*" in
    ""|--check) ;;
    *) echo "Usage: $0 [--check]" >&2; exit 2 ;;
esac
[ "$(uname -m)" = arm64 ] || exit 0
if ! command -v cargo >/dev/null 2>&1; then
    if ! command -v rustup >/dev/null 2>&1; then
        echo "Building Daylight on Apple silicon requires Rust and Cargo 1.85 or newer." >&2
        exit 1
    fi
    cargo_path=$(rustup which cargo)
    export PATH="$(dirname "$cargo_path"):$PATH"
fi
manifest=Rust/daylight-host/Cargo.toml
out=.build/daylight-host
target=aarch64-apple-darwin
export MACOSX_DEPLOYMENT_TARGET=14.0
# Some rustup toolchains keep rust-objcopy's LLVM dylib in the sysroot.
rustlib="$(rustc --print sysroot)/lib"
if [ -f "$rustlib/libLLVM.dylib" ]; then
    export DYLD_LIBRARY_PATH="$rustlib${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
fi
if [ "${1:-}" = --check ]; then
    cargo fmt --manifest-path "$manifest" --check
    cargo clippy --locked --manifest-path "$manifest" --target "$target" --target-dir "$out" --all-targets -- -D warnings
    cargo test --locked --manifest-path "$manifest" --target "$target" --target-dir "$out"
    cargo test --locked --release --manifest-path "$manifest" --target "$target" --target-dir "$out"
fi
cargo build --locked --release --manifest-path "$manifest" --target "$target" --target-dir "$out"
archive=$out/$target/release/libdaylight_host.a
cargo metadata --locked --format-version=1 --filter-platform "$target" --manifest-path "$manifest" |
    python3 Scripts/host-notices.py "$out/notices.txt"

# Use a content stamp so incremental SwiftPM builds relink after Rust edits.
digest=$(shasum -a 256 < "$archive" | cut -d' ' -f1)
[ "${#digest}" = 64 ] || exit 1
stamp="#define DAYLIGHT_HOST_ARCHIVE_SHA256 \"$digest\""
if [ ! -f "$out/archive.h" ] || [ "$(cat "$out/archive.h")" != "$stamp" ]; then
    printf '%s\n' "$stamp" > "$out/archive.h.$$"
    mv "$out/archive.h.$$" "$out/archive.h"
fi
