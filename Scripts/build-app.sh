#!/bin/sh
# Build a Finder-ready native bundle for this Mac.
set -eu
cd "$(dirname "$0")/.."
configuration=${1:-release}
case "$configuration" in
  debug|release) ;;
  *) echo "Usage: $0 [debug|release]" >&2; exit 2 ;;
esac

./Scripts/prepare-dependencies.sh
scratch=${DAYLIGHT_SCRATCH_PATH:-.build/app}
swift build --scratch-path "$scratch" -c "$configuration" --product Daylight
bin=$(swift build --scratch-path "$scratch" -c "$configuration" --show-bin-path)
version=$(plutil -extract CFBundleShortVersionString raw Packaging/Info.plist)
app=build/$version/Daylight.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/Licenses"
# Replace the signed executable in one rename so a running copy keeps its own image.
executable=$(mktemp "$app/Contents/MacOS/Daylight.XXXXXXXX")
install -m 755 "$bin/Daylight" "$executable"
if [ "$configuration" = release ]; then
  # SwiftPM retains local source paths in debug symbols. Strip the bundled copy only.
  if codesign --display "$executable" 2>/dev/null; then
    codesign --remove-signature "$executable"
  fi
  xcrun strip -S -x "$executable"
fi
mv "$executable" "$app/Contents/MacOS/Daylight"
install -m 644 Packaging/Info.plist "$app/Contents/"
install -m 644 Packaging/Daylight.icns docs/mockups/alpine-dawn.png "$app/Contents/Resources/"
install -m 644 Linux/daylight_clipboard.py "$app/Contents/Resources/"
install -m 644 .build/daylight-deps/licenses/*.txt "$app/Contents/Resources/Licenses/"
if [ "$(uname -m)" = arm64 ]; then
  install -m 644 .build/daylight-host/notices.txt "$app/Contents/Resources/Licenses/daylight-host-dependencies.txt"
fi
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"

echo "Built $PWD/$app"
