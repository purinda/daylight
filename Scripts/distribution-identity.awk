# Select exactly the Developer ID Application fingerprint supplied by the
# release operator. Never fall back to a development or installer identity.
BEGIN {
    requested = toupper(ENVIRON["DAYLIGHT_DISTRIBUTION_IDENTITY"])
}
$1 ~ /^[0-9]+\)$/ && length($2) == 40 && $2 ~ /^[[:xdigit:]]+$/ &&
        $3 == "\"Developer" && $4 == "ID" && $5 == "Application:" &&
        toupper($2) == requested {
    found = 1
}
END {
    if (!found) {
        print "Set DAYLIGHT_DISTRIBUTION_IDENTITY to a valid Developer ID Application fingerprint." > "/dev/stderr"
        exit 1
    }
    print requested
}
