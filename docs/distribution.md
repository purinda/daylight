# Distributing Daylight outside the Mac App Store

Use the distribution path for public downloads. Local builds and the
existing ad hoc ZIP remain separate. Nothing submits to Apple during a
normal build, test or local package operation.

## Before building

1. Use the approved release commit and check the version and build number
   in `Packaging/Info.plist`. Check the corresponding source, dependency
   notices and privacy disclosures for that version.
2. Install the team's **Developer ID Application** certificate and its
   matching private key in the signing Mac's Keychain. List the available
   identities with `security find-identity -v -p codesigning`. Use the
   complete 40-character fingerprint for the intended team.
3. Select Xcode and create a named notarytool Keychain profile once on
   the signing Mac. Enter the credentials at the prompts. Never submit
   the Sign in with Apple private key to the notary service.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export DAYLIGHT_DISTRIBUTION_IDENTITY='replace-with-full-fingerprint'
export DAYLIGHT_NOTARY_PROFILE=daylight-distribution
xcrun notarytool store-credentials "$DAYLIGHT_NOTARY_PROFILE"
```

## Verify Daylight's Apple configuration

Nerdstorm Pty Ltd has registered `app.daylight.mac` as the primary App ID
for Sign in with Apple. Its associated web Services ID is
`org.nerdstorm.daylight.signin`. Use that Services ID as the coordinator's
Apple client ID. The native app keeps its existing bundle identifier.

Apple excludes the [native capability from Developer ID distribution](https://developer.apple.com/forums/thread/793244).
The downloadable app therefore opens Apple's web flow in
`ASWebAuthenticationSession`. Apple also lists an
[App Store prerequisite for web authentication](https://developer.apple.com/documentation/signinwithapple/configuring-your-environment-for-sign-in-with-apple).
Confirm eligibility before release. Creating an App ID alone cannot verify it.

The [Services ID](https://developer.apple.com/help/account/capabilities/configure-sign-in-with-apple-for-the-web/)
has website domain `daylight.nerdstorm.org` and return URL
`https://daylight.nerdstorm.org/v1/auth/apple/callback`.
Before publishing, complete a real sign-in and verify that the Mac receives
a session and can sign out. Loading Apple's sign-in page only checks the
start of the flow. A private Sign in with Apple key belongs only in the coordinator's
secret store. The Mac accepts only the coordinator's one-use callback ticket
and exchanges it over HTTPS with a locally generated verifier.

## Coordinator configuration

An account-enabled build needs two public addresses at **build time**.
Set `DAYLIGHT_PUBLIC_ORIGIN` to `https://daylight.nerdstorm.org` without
a trailing slash. Set `DAYLIGHT_PUBLIC_RENDEZVOUS` to the router's stable
public IPv4 address followed by `:47990`. The router forwards that UDP port
to MetalLB. The Cloudflare addresses returned by DNS serve HTTPS only.
The return URL registered with Apple must be the same origin followed by
`/v1/auth/apple/callback`.

The build writes only the two addresses to the app's Info.plist before
signing. Omitting both leaves a local build without a public endpoint.
Changing either requires rebuilding and signing the app. Keep the Apple
private key, operator credentials and per-device tokens out of the bundle.

The standalone signing check is `./Scripts/build-app.sh release --distribution`.
It builds for the current architecture, enables the hardened runtime and
requests an Apple timestamp. The standard build script stops if it cannot
match the specified distribution identity.

## Notarize an approved release

`./Scripts/notarize-app.sh --submit` rebuilds and uploads the signed app
to Apple. The script waits for acceptance, attaches and validates the
ticket, checks the code signature and macOS distribution policy, then
packages the app and verifies the ZIP checksum in
`build/distribution/<version>/`. Only distribute the ZIP produced by a
successful run. No command in the script publishes to GitHub.

If Apple rejects the app, inspect the request with
`xcrun notarytool log <request-id> --keychain-profile "$DAYLIGHT_NOTARY_PROFILE"`.
Resolve the reported issue before submitting a new build. Verify the actual
download on a second Mac, including first launch, Keychain, capture and input
permissions, sign-in and sign-out, local pairing and a stream on a different
network. Test an upgrade from the previous public build as well.

See Apple's [Developer ID certificates](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/)
and [notarization guide](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).
