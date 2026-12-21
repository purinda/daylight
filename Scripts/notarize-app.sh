#!/bin/sh
# Explicit operator action. The ordinary package script never submits to Apple.
set -eu
cd "$(dirname "$0")/.."
if [ "$#" -ne 1 ] || [ "$1" != --submit ]; then
  echo "Usage: $0 --submit" >&2
  exit 2
fi
: "${DAYLIGHT_NOTARY_PROFILE:?Set the name of the notarytool Keychain profile.}"
./Scripts/build-app.sh release --distribution
version=$(plutil -extract CFBundleShortVersionString raw Packaging/Info.plist)
cd "build/distribution/$version"
app=Daylight.app
arch=$(lipo -archs "$app/Contents/MacOS/Daylight")
archive="Daylight-$version-$arch.zip"
submission=$(mktemp -d ./submission.XXXXXXXX)
trap 'rm -f "$submission/upload.zip" "$submission/result.json"; rmdir "$submission"' EXIT
ditto -c -k --keepParent "$app" "$submission/upload.zip"
xcrun notarytool submit "$submission/upload.zip" --keychain-profile "$DAYLIGHT_NOTARY_PROFILE" \
  --wait --output-format json > "$submission/result.json"
status=$(plutil -extract status raw "$submission/result.json")
request=$(plutil -extract id raw "$submission/result.json")
printf 'Notarization %s %s\n' "$request" "$status"
[ "$status" = Accepted ] || exit 1
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --strict --deep "$app"
syspolicy_check distribution "$app"
ditto -c -k --sequesterRsrc --keepParent "$app" "$archive"
shasum -a 256 "$archive" > "$archive.sha256"
shasum -a 256 -c "$archive.sha256"
echo "Ready for distribution at $PWD/$archive"
