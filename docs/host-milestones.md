# Daylight host delivery

[Architecture](host-architecture.md) · [Work notes](host-work.md) · [Client roadmap](roadmap.md)

A checked item has implementation and verification in this checkout. The
host starts off. The [local test build](../README.md#test-from-another-mac)
exposes the approved controls on Apple silicon.

## 1. Library and session ownership

- [x] Build a library-only Rust crate on Apple silicon.
- [x] Test explicit start, single-controller admission, stale callbacks, revocation and idempotent shutdown.
- [x] Negotiate four independent sharing permissions from the approved rights for the active device.

## 2. Bidirectional sharing core

- [x] Round-trip bounded UTF-8 clipboard messages in both directions and reject echoes or replay.
- [x] Offer, accept, decline, cancel and verify bounded streamed files in both directions.
- [x] Test the versioned message format, malformed input and session teardown with transfers in flight.

## 3. Embedded integration and client compatibility

- [x] Generate server metadata and a Desktop application list with anonymous access restrictions.
- [x] Link the Rust archive into Apple silicon builds. Test the Swift lifetime boundary, stop on sleep and quit, and keep the client unchanged.
- [x] Parse actual host responses with the Swift client and check debug and release builds.

The Rust suite checks the exact XML bytes consumed by Swift fixtures.
The Swift tests call the real host lifecycle through the C ABI. No network
service starts as part of this milestone.

## 4. Trusted LAN control

- [x] Implement an independent host identity and Keychain adapter. Verify persistence, revocation and storage failures with generated credentials in memory.
- [ ] Confirm host Keychain access across restarts and upgrades in a signed Mac build.
- [x] Bind bounded HTTP and mutual TLS on loopback. Check PIN approval, expiry, throttling and revocation against the real client and protocol tests.
- [x] Check launch, resume and cancel through the real Daylight client on loopback with the embedded RTSP listener. Reject launch when no endpoint is available.
- [x] Recover from an occupied client source port before lookup and authenticated launch. Verify the original deadline, certificate checks, cancellation and no replay after submission.
- [x] Interrupt resume before submission and after host acceptance. Check live media, input, both sharing directions, retirement of old grants and expiry without PLAY.
- [x] Release a pending session on a failed or stalled launch or resume reply. Keep pairing and protect a replacement or a desktop that has reached PLAY from late errors.
- [x] Abandon terminal authenticated RTSP setup failures. Verify failed OPTIONS and ANNOUNCE replies, an unrelated record and an error delayed past DESCRIBE.
- [x] Ignore late launch and resume write errors once authenticated RTSP setup has begun. Keep HTTP cleanup active across unrelated probes.
- [x] Release failed PLAY writes before media authentication, preserve an authenticated start and verify the timeout on an undetected lost reply.
- [x] Isolate one-shot test authorizations from saved host access. Reject reuse by another paired device.
- [x] Preserve launch approval after rejected cancellation. End a live desktop, input, sharing and pending resume approval only on a successful owner cancellation.
- [x] Hold one complete pairing request for a local decision, exercise delayed approval, rejection, expiry and stop, and select trusted clients from the host.
- [x] End the host run if any control, RTSP or sharing listener stops working. Restart without retaining session grants.
- [x] Carry an explicitly selected interface, address and peer through control, RTSP, media and sharing. Simulate link loss during a live loopback stream.
- [ ] Verify physical Ethernet and Wi-Fi binding, rejection of another device, address changes and cable removal with a separate controller.
- [x] Implement opt-in Bonjour registration on the selected interface. Test confirmation, conflict, failure, expiry and withdrawal with an isolated registrar.
- [x] Bind a discovered Daylight name to the verified control connection for launch, resume and sharing. Reject redirects and preserve Sunshine connections.
- [ ] Verify discovery from a second device and test pairing approval with the host operator present.
- [x] Exercise launch, resume, cancel, an occupied host, a changed certificate and listener teardown on loopback.
- [x] Reconnect repeatedly on the same pairing. Verify media disconnect releases input and closes both sharing endpoints, and every launch requires a fresh grant.
- [x] Notify the authenticated client on host shutdown, revocation, resume and capture failure. Check the client’s termination callback before local teardown.
- [ ] Repeat those lifecycle and trust checks on a physical LAN with Moonlight.

## 5. Live sharing transport and Mac adapters

- [x] Bind an encrypted extension to one verified controller and stream. Test expiry, ticket reuse, wrong identities, protocol confusion and a stream without extensions.
- [x] Bind ticket requests to one launch. Reject a delayed request after resume or reconnect without displacing the replacement's ticket. Verify two-way clipboard and file exchange on the new stream.
- [x] Retain the verified invitation request through Mac app startup. Exercise pairing, explicit sharing in both directions, cancellation, disconnect and reconnect through the app's session model with isolated data.
- [x] Open a sharing port only for an approved ticket. Close it on expiry, replacement or successful binding. Verify failed creation, retry and unexpected listener loss.
- [x] Withhold host sharing until its grant reply finishes. Test the first queued copy, failed and stalled writes, a delayed completion after resume and one-time approval.
- [x] Preserve client cancellation while awaiting sharing confirmation. Keep an unsent ticket usable and a bound ticket spent without interrupting desktop input.
- [x] Replace a conflicting sharing socket before sending its ticket. Verify cancellation during TLS, host pinning and live two-way sharing with the original invitation.
- [x] Connect both clipboard directions to a pasteboard adapter. Test consent, change counts and sensitive types using isolated pasteboards.
- [x] Resolve promised text off the main thread, recheck concealed types and exercise both directions at 32 KiB. Test changed, cancelled and revoked reads while video, input and files continue.
- [x] Bind each clipboard write to the latest authenticated delivery. Reject replay, superseded decisions and deliveries from a previous stream.
- [x] Connect file offers to explicit URLs, bounded queues and private staging. Verify no overwrite, source changes, cancellation, receiver acknowledgement and cleanup.
- [x] Reject delayed file actions from another session, endpoint or direction before touching the selected destination.
- [x] Exercise a changed source and a late destination collision over live sharing. Preserve local edits and complete fresh transfers in both directions.
- [x] Time out an unanswered offer in either direction without interrupting clipboard, the other file or the desktop.
- [x] Inject full-disk and partial-reservation failures. Verify staging cleanup and preservation of other files.
- [ ] Exercise a stock Moonlight client without extensions.
- [x] Run two Daylight endpoints under load. Measure input and clipboard latency while transferring a large file in each direction.
- [x] Bound file data awaiting receiver confirmation and repeat the clipboard latency checks under load on loopback.
- [x] Hold TLS write completions with eight queued clipboard messages. Preserve file receipts, credit and cancellation in both directions and retry the unsent copy.
- [x] Pause real staging writes and final flush during a live transfer. Verify clipboard, input, video and the opposite transfer continue before releasing the disk worker.
- [x] Revoke the active controller during a blocked reservation and a final flush. Verify input is released before storage resumes and no late file is published.
- [x] Exercise sleep, display sleep and user switch notifications during blocked file operations. Verify a quick return cannot resume the stream, restore clipboard access or publish a file.
- [x] Cancel a blocked reservation, write or flush and offer a replacement to the same destination. Check both clipboard directions and the opposite file transfer while the original worker waits.
- [x] Resume a desktop during blocked final file flushes on both peers. Select the same destinations again and check that old workers cannot overwrite or recreate either file.
- [x] Defer normal quit until pending host file cleanup finishes. Check a blocked reservation, a cancelled write and a prior host run's flush with the app delegate on loopback.
- [x] Verify release of all three UDP media sockets and four TCP listener ports on loopback quit. Exercise pre-PLAY, a pending invitation and active two-way sharing before client teardown.
- [x] Check clipboard, simultaneous file transfers and recorded input while the real client decodes audio and moving 4K H.264 and HEVC on loopback.
- [x] Revoke a controller while both peers write files. Verify cleanup, input release, removal of trust and rejection of stale clipboard actions.
- [x] Drop the sharing connection or stop sharing locally during simultaneous transfers. Retire the handle, reject another ticket and verify video, input and trust continue.
- [x] Resume a live stream with a new codec and narrower permissions. Verify that only the freshly negotiated clipboard direction works.
- [ ] Repeat the measurements across a real network.

## 6. Streaming and input

- [x] Deliver a synthetic H.264 desktop through encrypted RTSP, ENet control and UDP media to Daylight’s unmodified Moonlight client core. Check 720p, 1440p, 4K and automatic release after disconnect.
- [x] Exercise stereo Opus with synthetic silence and the encrypted RTP packet format.
- [x] Implement video parity and recover through the actual Daylight decoder when the first encrypted packet of every picture goes missing.
- [x] Recover on H.264 and HEVC after a whole picture and its parity are lost, without reconnecting.
- [x] Reject a picture in the client decoder callback. Verify that the real client requests a keyframe and resumes playback on the same session.
- [x] End the session and release input and sharing on sustained local video send failure despite active control traffic.
- [x] Recover after partial sends and repeated local errors in H.264 and HEVC. Cross the video timeout with healthy traffic and recover again.
- [x] Add audio parity and recover two missing encrypted Opus packets per block through the client’s actual audio queue on loopback.
- [x] Bound audio catch-up after delayed polling and measure client sample delivery under repeated video stalls and moving H.264 and HEVC.
- [x] Check captured stereo through encrypted transport, recovery and the client decoder in memory. Verify both sample layouts, channel swaps and silence after the producer stops.
- [ ] Measure audio and video recovery on a physical LAN and verify against a separately installed Moonlight client.
- [x] Implement the ScreenCaptureKit source, feed generated Core Media samples through the adapter and hardware H.264 stream, and stop on a blank screen.
- [x] Interrupt capture startup by disconnecting, failing or missing the first picture deadline. Reject late callbacks and verify fresh input and sharing grants are required.
- [x] Track the last authenticated control record through slow capture startup. Expire control silence independently of video and sharing, with no input before the first picture.
- [ ] Verify actual display capture and permissions on an unlocked Mac with the operator present.
- [x] Decode keyboard, pointer and scrolling control messages from the real Daylight client into a recording device. Exercise release on sleep.
- [x] Route synthetic AppKit input through encrypted control to the Mac adapter. Record key positions, scrolling and drag coordinates and verify held input release after disconnect and revocation.
- [x] Detect changed bounds and permission loss during an idle held drag. Retire input for the stream, avoid posting after permission loss and verify video continues.
- [x] Add Mac input and system audio adapters. Verify synthetic stereo through the client decoder, permission failures, coordinates, held input release and cancellation with isolated fixtures.
- [ ] Exercise live audio, keyboard and mouse events with user consent. Verify all stop paths, key repeat and target-specific Command shortcuts.
- [x] Measure H.264 latency, submission gaps and thermal state at 1440p and 4K with moving synthetic pictures on loopback.
- [x] Isolate 4K hardware submission and callback timings from transport and decoding. Check presentation timestamps against paced inputs for both codecs.
- [x] Verify small text edges at 1440p and 4K with both codecs, moving synthetic content and a downsampled control.
- [x] Check video range, Rec. 709 metadata and flat colors through the client's offscreen Metal renderer at 1440p and 4K. Test both codecs with sharpening off and at maximum against a wrong-matrix control.
- [x] Drain cold decoder startup within a shared 16 ms budget. Verify the three-picture limit, failure paths and both resolution orders with H.264 and HEVC.
- [x] Preserve video presentation time over missed timer intervals while keeping the transmitted picture numbers consecutive. Check the real client after a 250 ms stall.
- [x] Keep audio, recorded input and revocation responsive during a blocked video read. Check both resumption and late completion after revocation on loopback.
- [x] Verify hardware HEVC Main at 1440p and 4K through Daylight’s decoder, including forced keyframes.
- [x] Packetise hardware HEVC and H.264 at the smallest negotiated packet size with real parity. Reject unsupported formats and malformed prefixes.
- [x] Negotiate HEVC with the real client, keep H.264 when either peer declines HEVC, and repeat motion and recovery checks.
- [ ] Qualify sustained HEVC and 4K with two devices, real display motion, packet loss and thermal measurements.

## 7. Product and release gates

- [x] Prepare [side-by-side renders](mockups/compare.html) and an [offline walkthrough](mockups/hosting/index.html) for hosting, pairing, session approval, sharing and recovery.
- [x] Approve the [hosting journey](mockups/README.md#hosting-walkthrough) and add the native sidebar, display, network, allowed IP and opt-in discovery controls.
- [x] Exercise host PIN decisions, permission denial, single-use approval, cancellation, expiry, disconnect, sleep and device removal with the real Daylight client on loopback.
- [x] Render native hosting and transfer sheets in light and dark appearances, including compact layouts and recovery. Verify address validation in the signed local build.
- [x] Exclude the operator app from display capture, filter tagged input to Daylight and test held key release during sheet presentation with a recording sink.
- [ ] Confirm screen exclusions, sheet isolation and input resumption on a live Mac, including native file panels and multiple displays.
- [x] Make the host IP filter optional. Bind pairing, sharing, media and session control to the actual initiating peer.
- [x] Join the authenticated Daylight sharing channel from the Mac client. Verify new text and files in both directions, limited access, disabled sharing, cancellation and automatic private downloads on loopback.
- [x] Render the [saved access walkthrough](mockups/access/compare.html) for new and previously paired devices.
- [x] Save permissions per certificate at pairing and allow reconnects while hosting is on. Require a one-time review for older pairings before listening.
- [x] Verify live access changes, view-only client input, rejected stale edits, failed saves, two clients at the same address, and reconnects across host restarts on loopback.
- [ ] Verify the native file picker, Downloads permissions and clipboard on two physical Macs.
- [ ] Test real devices, stock Moonlight compatibility, native sharing, reconnects, sleep, quit and client regressions. Confirm no background process or open listener after exit.
- [ ] Review licensing, corresponding source, dependency notices, codec terms, privacy declarations and signing before distribution.
