#!/bin/sh
# Build a Finder-ready native bundle for this Mac.
set -eu
cd "$(dirname "$0")/.."
configuration=release
case "${1-}" in
  debug|release) configuration=$1; shift ;;
esac
identity=-
distribution=false
if [ "${1-}" = --local ]; then
  shift
  scratch=${DAYLIGHT_SCRATCH_PATH:-.build/daylight-host-swift}
  app=.build/daylight-host-app/$configuration/Daylight.app
  if [ "$#" -eq 0 ]; then
    # Resolve before building so a missing private key can't replace a
    # previously signed app with a build that loses its privacy grants.
    identities=$(security find-identity -v -p codesigning)
    identity=$(printf '%s\n' "$identities" | awk -f Scripts/development-identity.awk)
  elif [ "$#" -eq 1 ] && [ "$1" = --adhoc ]; then
    shift
  fi
elif [ "$configuration" = release ] && [ "$#" -eq 1 ] && [ "$1" = --distribution ]; then
  shift
  distribution=true
  identities=$(security find-identity -v -p codesigning)
  identity=$(printf '%s\n' "$identities" | awk -f Scripts/distribution-identity.awk)
  scratch=${DAYLIGHT_SCRATCH_PATH:-.build/daylight-host-swift}
  version=$(plutil -extract CFBundleShortVersionString raw Packaging/Info.plist)
  app=build/distribution/$version/Daylight.app
elif [ "$#" -eq 0 ]; then
  scratch=${DAYLIGHT_SCRATCH_PATH:-.build/app}
  version=$(plutil -extract CFBundleShortVersionString raw Packaging/Info.plist)
  app=build/$version/Daylight.app
fi
if [ "$#" -ne 0 ]; then
  echo "Usage: $0 [debug|release] [--local [--adhoc]] or $0 release --distribution" >&2
  exit 2
fi

if [ "${DAYLIGHT_REFERENCE_STREAM:-}" = 1 ]; then
  if [ "$identity" = - ] || [ "$distribution" = true ] || [ "$configuration" != release ] ||
     [ "${DAYLIGHT_HOST_METRICS:-}" != 1 ]; then
    echo "The generated desktop requires DAYLIGHT_HOST_METRICS=1 and release --local with a development signature." >&2
    exit 2
  fi
  # Never leave a test-only desktop in the normal local build location.
  app=.build/daylight-host-app/reference/Daylight.app
fi

./Scripts/prepare-dependencies.sh
# Opt in to host measurements on an optimised local build only. Distribution
# builds never include the recorder, even if the variable is set in the shell.
if [ "${DAYLIGHT_HOST_METRICS:-}" = 1 ] && [ "$identity" != - ] && [ "$distribution" = false ]; then
  set -- -Xswiftc -DDAYLIGHT_HOST_METRICS
  if [ "${DAYLIGHT_REFERENCE_STREAM:-}" = 1 ]; then
    set -- "$@" -Xswiftc -DDAYLIGHT_REFERENCE_STREAM
  fi
fi
swift build --scratch-path "$scratch" -c "$configuration" --product Daylight "$@"
bin=$(swift build --scratch-path "$scratch" -c "$configuration" --show-bin-path)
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
if [ -n "${DAYLIGHT_PUBLIC_ORIGIN-}" ]; then
  python3 Scripts/account-config.py "$app/Contents/Info.plist"
fi
install -m 644 Packaging/Daylight.icns docs/mockups/alpine-dawn.png "$app/Contents/Resources/"
install -m 644 Linux/daylight_clipboard.py "$app/Contents/Resources/"
install -m 644 LICENSE "$app/Contents/Resources/Licenses/Daylight.txt"
install -m 644 .build/daylight-deps/licenses/*.txt "$app/Contents/Resources/Licenses/"
if [ "$(uname -m)" = arm64 ]; then
  install -m 644 .build/daylight-host/notices.txt "$app/Contents/Resources/Licenses/daylight-host-dependencies.txt"
fi
plutil -lint "$app/Contents/Info.plist"
if [ "$distribution" = true ]; then
  codesign --force --sign "$identity" --options runtime --timestamp "$app"
else
  codesign --force --sign "$identity" --timestamp=none "$app"
fi
if [ "$identity" = - ]; then
  codesign --verify --strict "$app"
else
  # Check the exact leaf and Apple chain without changing the designated
  # requirement macOS uses to recognize future builds.
  requirement="anchor apple generic and identifier \"app.daylight.mac\" and certificate leaf = H\"$identity\""
  codesign --verify --strict -R="$requirement" "$app"
  if [ "$distribution" = true ]; then
    echo "Verified Developer ID Application signing. Notarization is still required."
  else
    echo "Verified Apple Development signing."
  fi
fi

echo "Built $PWD/$app"
