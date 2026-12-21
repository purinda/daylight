#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
first=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
second=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
identities="  1) $first \"Apple Development: Example (TEAM)\"
  2) $second \"Developer ID Application: Example Pty Ltd (TEAM)\"
  3) CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC \"Developer ID Installer: Example Pty Ltd (TEAM)\""

select_distribution() {
    printf '%s\n' "$identities" | DAYLIGHT_DISTRIBUTION_IDENTITY="$1" awk -f Scripts/distribution-identity.awk
}

[ "$(select_distribution bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)" = "$second" ]
for value in '' - "$first" CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC BBBB 'Developer ID Application'; do
    if select_distribution "$value" 2>/dev/null; then
        echo 'Unexpected distribution identity' >&2
        exit 1
    fi
done
if DAYLIGHT_DISTRIBUTION_IDENTITY= ./Scripts/build-app.sh release --distribution >/dev/null 2>&1; then
    echo 'Distribution build must require a certificate' >&2
    exit 1
fi
if ./Scripts/build-app.sh debug --distribution >/dev/null 2>&1; then
    echo 'Distribution must reject debug builds' >&2
    exit 1
fi
if DAYLIGHT_NOTARY_PROFILE= ./Scripts/notarize-app.sh --submit >/dev/null 2>&1 ||
    ./Scripts/notarize-app.sh >/dev/null 2>&1; then
    echo 'Notarization must require both submission intent and a Keychain profile' >&2
    exit 1
fi
echo 'Distribution identity checks passed.'
