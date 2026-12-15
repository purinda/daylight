#!/bin/sh
# Package the native release build for this Mac's architecture.
set -eu
cd "$(dirname "$0")/.."
./Scripts/build-app.sh release
cd build
version=$(plutil -extract CFBundleShortVersionString raw Daylight.app/Contents/Info.plist)
arch=$(lipo -archs Daylight.app/Contents/MacOS/Daylight)
archive="Daylight-$version-$arch.zip"
ditto -c -k --sequesterRsrc --keepParent Daylight.app "$archive"
shasum -a 256 "$archive" > "$archive.sha256"
shasum -a 256 -c "$archive.sha256"
echo "Packaged $PWD/$archive and $archive.sha256"
