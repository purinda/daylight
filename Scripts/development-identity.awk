# Read "security find-identity -v -p codesigning". Use the full fingerprint
# so codesign cannot select a different key by a partial name match.
BEGIN {
    requested = toupper(ENVIRON["DAYLIGHT_DEVELOPMENT_IDENTITY"])
}

$1 ~ /^[0-9]+\)$/ && length($2) == 40 && $2 ~ /^[[:xdigit:]]+$/ &&
        $3 == "\"Apple" && $4 == "Development:" {
    fingerprint = toupper($2)
    if ((requested == "" || requested == fingerprint) && !seen[fingerprint]++) {
        selected = fingerprint
        count++
    }
}

END {
    if (count == 1) {
        print selected
        exit 0
    }
    if (requested != "")
        print "DAYLIGHT_DEVELOPMENT_IDENTITY must match a valid Apple Development fingerprint." > "/dev/stderr"
    else if (count > 1)
        print "Multiple Apple Development identities. Set DAYLIGHT_DEVELOPMENT_IDENTITY to the desired fingerprint." > "/dev/stderr"
    else
        print "No Apple Development identity. Check Xcode > Settings > Apple Accounts > Manage Certificates." > "/dev/stderr"
    print "List signing fingerprints with security find-identity -v -p codesigning." > "/dev/stderr"
    exit 1
}
