#!/bin/sh
# Build a Finder-ready native bundle for this Mac.
set -eu
cd "$(dirname "$0")/.."
configuration=${1:-release}
case "$configuration" in
  debug|release) ;;
  *) echo "Usage: $0 [debug|release]" >&2; exit 2 ;;
esac

swift build -c "$configuration" --product Daylight
bin=$(swift build -c "$configuration" --show-bin-path)
app=build/Daylight.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin/Daylight" "$app/Contents/MacOS/"
install -m 644 Packaging/Info.plist "$app/Contents/"
install -m 644 Packaging/Daylight.icns docs/mockups/alpine-dawn.png "$app/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"

echo "Built $PWD/$app"
