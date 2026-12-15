#!/bin/sh
# Package the native release build for this Mac's architecture.
set -eu
cd "$(dirname "$0")/.."
./Scripts/build-app.sh release
version=$(plutil -extract CFBundleShortVersionString raw Packaging/Info.plist)
cd "build/$version"
arch=$(lipo -archs Daylight.app/Contents/MacOS/Daylight)
archive="Daylight-$version-$arch.zip"
ditto -c -k --sequesterRsrc --keepParent Daylight.app "$archive"
shasum -a 256 "$archive" > "$archive.sha256"
shasum -a 256 -c "$archive.sha256"
echo "Packaged $PWD/$archive and $archive.sha256"
