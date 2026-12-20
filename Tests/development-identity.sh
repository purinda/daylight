#!/bin/sh
# Exercise the same selector used by local builds without accessing Keychain.
set -eu
cd "$(dirname "$0")/.."

first=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
second=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
one="  1) $first \"Apple Development: Example User (A123)\""
two="  2) $second \"Apple Development: Example User (B456)\""
distribution="  3) $second \"Developer ID Application: Example User (C789)\""

select_identity() {
    printf '%s\n' "$1" | DAYLIGHT_DEVELOPMENT_IDENTITY="${2-}" awk -f Scripts/development-identity.awk
}

reject_identity() {
    if select_identity "$@" 2>/dev/null; then
        echo "Unexpected signing identity" >&2
        exit 1
    fi
}

[ "$(select_identity "$distribution
$one
$one
     3 valid identities found")" = "$first" ]
[ "$(select_identity "$one
$two" bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)" = "$second" ]
reject_identity '     0 valid identities found'
reject_identity "$distribution"
reject_identity "$one
$two"
reject_identity "$one" "$second"
reject_identity "$one" "Apple Development"
reject_identity "$one" "AAAA"
reject_identity "$one" "-"
reject_identity "  1) BAD \"Apple Development: Short\""
echo "Development identity checks passed."
