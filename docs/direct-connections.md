# Direct connections and account discovery

Account-enabled builds let you find your own Macs with Sign in with Apple.
Two paired Apple silicon Macs can open a direct desktop. After a signed
invitation, the host checks the device's saved access. The Macs carry
video, audio, input, clipboard and files on one authenticated QUIC
connection. So far this has run only between two endpoints on one Mac.
**Connect always tries the local network first.** When a saved Mac is
unreachable locally, Daylight can offer a direct internet connection.
You can use the local network while signed out. Existing saved computers,
permissions and pairing keys are unchanged.

## How a client device reaches a Mac

![Network diagram of a client device and a Mac on different networks. Each sends out through its own router. A public STUN server tells each its own public address, and the Daylight coordinator passes a signed request and the reply between them over HTTPS. The two then open one encrypted link straight between them.](assets/direct-connection.svg)

A client device is whatever you connect from: a Mac, an iPad or an iPhone.
Only a Mac can use this route today. iPad and iPhone are to follow.

**Neither side has to act as a public server, and neither router needs a
forwarded port.** Both sides send outwards first. When they send to each
other at the same moment, each router takes the other side's packets for
replies and lets them in. This is called UDP hole punching. So far it has run
only between two endpoints on one Mac, not across real routers.

| Part | What it has to allow |
| --- | --- |
| The client's network and the Mac's | Outgoing HTTPS and outgoing UDP. |
| The coordinator | Incoming HTTPS, on its own domain name. Whoever runs it sets this up once, for everyone. |
| The STUN server | Nothing to set up. Daylight uses Cloudflare's public one, `stun.cloudflare.com`, which is free and needs no account. |

A router gives each device a temporary public address and port, which the
device can't see for itself. [STUN](https://www.rfc-editor.org/rfc/rfc8489) is
the standard way to ask. Each side sends one small UDP packet and the answer
says where it came from. It has to be UDP, from the same socket the link will
use, because the router gives every socket a port of its own. The two signed
messages that swap the addresses go over HTTPS.

Cloudflare's STUN server sees the two public addresses and nothing about the
account, the pairing or the other side. The coordinator passes the addresses
on, so it can see them too, but it can't change them unnoticed because each
side signs its own.

The Mac is still the end that accepts the link and decides what the client
device may do. It accepts only through the opening made for that one attempt,
and only from a device it's already paired with.

There is no relay, so some networks can't connect this way. Examples are
networks that block UDP, and routers that use a different port for each
destination. The current path is IPv4 only. See the
[lifecycle below](#direct-connection-lifecycle) for each step in detail and
[remaining work](#remaining-work) for what still has to be tested.

## Sign in with Apple

**Add Computer** sits below your saved computers. **Sign in with Apple**
appears at the bottom of the sidebar on an Apple silicon build with
[the coordinator's address configured](distribution.md#coordinator-configuration).
This address is part of the signed app. A runtime environment variable
cannot redirect an account-enabled app to another sign-in service.

1. Sign in on each Mac with the same Apple Account. Daylight opens Apple's
   page in a private browser session. Cancel to stay signed out.
2. Start Hosting on the host. Its name and host ID are visible to other
   Macs signed in to this account. The signed-in Mac skips its own listing.
3. Pair once on the LAN using the existing PIN flow. Choose **Connect**
   to try the LAN first. Accept **Try Over the Internet** to attempt a
   direct connection if the local attempt fails.
4. **Sign Out** removes account listings and stops accepting new internet
   requests on this Mac. Local pairings stay intact. It does not disconnect
   an existing peer stream. Stop the session separately to end it.

Each login issues a distinct coordinator session valid for up to 30 days.
Only the device's session and expiry are stored in its local login Keychain,
keyed by HTTPS origin. An unavailable directory can be retried without losing
the login. Expiry or an authentication rejection clears the account route.
If offline sign-out cannot be confirmed, the local credential is removed
but the previous session can remain valid on the server until expiry.
The coordinator does not currently receive Apple revocation notifications.

The web gateway can see directory requests, host names and session tokens.
Never log request paths, query strings, credentials, callback forms or bodies.
The coordinator is outside the desktop, clipboard and file data path.
See the coordinator's `docs/apple-auth.md` for the wire format, verification,
limits and operational controls.

## Find another Mac

The coordinator project lives alongside this checkout in
`../daylight-coordinator`. Its `docs/architecture.md` is the product-facing guide.
See its README for the local test credential file and
`docs/dashboard.md` for owner access. The coordinator is a separate service.
Daylight's embedded host still runs only while the app is open.

| Today on a local network | With an account directory configured |
| --- | --- |
| Start Hosting enables the selected local interface and optional Bonjour advertising. | After a successful start, Daylight also publishes this Mac’s name and host UUID to its account. This works independently of Bonjour. |
| Saved computers stay in the sidebar. Add Computer can discover local hosts. | The same list marks saved Macs **Online** by UUID and shows additional online Macs under **On your account**. A host’s name from the directory never replaces the saved name or address. |
| First pairing uses the existing PIN flow. | **Pair on Local Network…** opens Add Computer. Select the intended local Mac, add it and pair by PIN. An account listing grants no permissions. |
| The local address does not answer. | A paired Daylight Mac online on this account can offer **Try Over the Internet**. **Cancel** leaves the saved address and pairing unchanged. |
| The account directory is unavailable. | Online status clears and **Retry** refreshes the list. Adding, pairing and connecting over the LAN continue to work. |

Each device uses a different temporary token. The server resolves that
credential to an account. The device cannot choose an account by name.
Publishing runs about every ten seconds. Stop Hosting asks the directory to
remove the listing. A failed withdrawal, crash or abrupt quit leaves at most
a 30-second lease from the last update. Clients refresh while the picker is
visible, so an expired entry can remain on screen until their next refresh.

## Connect on the same network

While hosting, a Mac also answers paired devices on its own network with no
account, directory or coordinator. The Mac client doesn't use this yet. Its
local connections still use GameStream.

1. The device signs a wake request with its pairing key, in a context used
   only for waking. The request names the host and carries a timestamp and a
   random nonce. The device sends it straight to UDP port 47989 on the
   host's address. That is the number of the GameStream HTTP port,
   so a device that knows only the address or the existing Bonjour service
   needs nothing else. There is no separate Bonjour service.
2. The host reads requests only on the interface and address chosen for
   hosting, and applies **Allowed Local IP** first. It then makes the same
   checks as for an [invitation](#direct-connection-lifecycle), and drops
   anything that fails without a reply. It accepts each request once.
3. The host listens on a new UDP port for that device alone, for six
   seconds. It answers with that port, signed with its pairing key in a
   context used only for answers.
   `LocalWakeAnswer` documents the format. The answer is shorter than the
   request, so a forged source address can't turn the host on someone else.
4. A device that hears nothing sends the same bytes again from the same
   port, and gets the same answer while the host still listens.
5. The device opens the QUIC link from the address it asked from, on any
   port. iOS doesn't always let an app choose the port, and no router
   between them depends on it. Both ends present their pairing certificates
   and pin each other's, in place of the one-off certificates and signed
   messages of the internet route. Session keys are new for every link.
6. Anyone at that address can reach the new port, but only the device's
   certificate opens the link. A connection that fails is dropped, and the
   host waits on for the device. It has at most eight unproven at once, and
   a new one replaces the oldest, so connections held open can't keep the
   device out.

From there it is the same link as one opened over the internet, from step 6
of the [lifecycle below](#direct-connection-lifecycle), with the same saved
access and one-controller rule. The host shows the device's local address.
GameStream can't resume or cancel a desktop that is on a direct link.

Requests are signed but not encrypted. Someone on the same network can see
which pairing asks and when, though not its name, and someone in the path
can block an attempt. Neither can connect or read the session. Networks that
keep devices apart, such as many guest networks, block local connections.

If another program has UDP port 47989, hosting doesn't start and reports
the port as in use.

## Retry a connection

The prompt is specific to a failed initial reachability check. A timeout,
missing local name or unreachable address can qualify. An explicit permission
denial, a changed certificate, a rejected launch or an interrupted stream
cannot. Ordinary Sunshine hosts and unpaired listings have no internet retry.
An older pairing can identify a Daylight Mac on the LAN without recording
that it supports direct connections. These pairings still work locally.
Pair again on the LAN to enable internet retry for that Mac.

Choosing **Try Over the Internet** checks the pairing and online listing
again, then sends a signed request to the paired host.
The host must still be running and the directory must accept the request for
that account. Cancelling while connecting stops the attempt. A temporary
connection failure can offer **Retry Over the Internet**. The next new
connection starts locally again.

**Allowed Local IP** filters local pairing and connections. An authenticated
internet connection can come from any public IP address. A paired device on
a mobile network can reconnect after an address change. This does not
guarantee that an active stream survives a network change. To block a device
on both routes, disable its connection access in **Paired Devices**.
The host labels an active internet session **Direct internet connection**.
It never shows the local IP filter as the remote device's address.

## Check the integration locally

From the root of this repository on an Apple silicon Mac with Xcode, Rust,
Cargo and the [native build prerequisites](../README.md#build-and-open), run

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./Scripts/test-direct.py
./Scripts/test-direct.py --apple
```

The runner builds the two projects, creates synthetic device credentials
in a temporary private directory and starts the coordinator on ephemeral
loopback ports with the dashboard disabled. `Scripts/loopback-stun.py` stands
in for the public STUN server, so no test leaves this Mac. The runner runs the
optional Swift tests and stops both servers. Override `DAYLIGHT_COORDINATOR_DIR` if the sibling
project is elsewhere. With `--apple` the runner generates a throwaway test
key with OpenSSL and starts the real coordinator in Apple mode. The Mac
checks the authorization URL, posts a simulated cancellation and verifies
that an unknown session cannot be restored. No request goes to Apple.
The ordinary Swift test suite needs no coordinator.

To exercise the sidebar manually, start the sibling server with its
`--accounts` option and one test token per device. On another Mac, use a
verified SSH tunnel from local port 47992 to the directory’s loopback port
47992 on the server. Keep the dashboard on its separate, owner-only listener.
Run the following in Bash or Zsh on each Mac. Enter each device's own
temporary token at the hidden prompt. Never use the dashboard password.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./Scripts/build-app.sh debug --local
(
  printf 'Test device token '
  IFS= read -rs DAYLIGHT_DEVICE_TOKEN
  printf '\\n'
  export DAYLIGHT_DEVICE_TOKEN DAYLIGHT_DISCOVERY_URL=http://127.0.0.1:47992
  # For internet retry, both Macs need a STUN server.
  export DAYLIGHT_STUN=stun.cloudflare.com:3478
  .build/daylight-host-app/debug/Daylight.app/Contents/MacOS/Daylight
)
```

Start Hosting on one Mac and check the other Mac’s sidebar. Stop Hosting and
check that the indicator disappears. For a test on one Mac, run
`./Scripts/loopback-stun.py` and set `DAYLIGHT_STUN=127.0.0.1:3478` instead.
A build that uses a loopback server connects only over loopback. Start hosting
again, pair on the LAN, then move the client off that LAN, check the saved Mac is online
and choose **Connect**. Verify that **Cancel** returns to the picker. Repeat
and choose **Try Over the Internet**. The host should show the direct
connection, and ending it should leave hosting available.

Omitting `DAYLIGHT_STUN` keeps account discovery only. Omitting the
directory credentials returns to local-only mode. This test path is available
only in debug builds with no signed account address. It accepts HTTPS origins or HTTP
on an explicit unprivileged port at 127.0.0.1. It refuses redirects.

## Direct connection lifecycle

1. The client acquires a cancellable lease on the pairing and starts the
   attempt's 12-second deadline. It makes a certificate for this attempt only,
   opens one UDP socket and asks the STUN server for that socket's public IPv4
   address and port. The deadline, forgetting the host, a newer attempt or
   cancelling the attempt ends it at once, whatever it is waiting for, and a
   reply that arrives late goes no further.
2. The client signs an invitation with its pairing key, in a context used only
   for invitations. It names the host, the time, the client's public address
   and the fingerprint of the new certificate. `DirectInvitation` documents
   the format. The account directory queues it for that host without
   verifying it, and withdraws it exactly once if the attempt ends.
3. The host, which waits for requests over HTTPS, verifies the invitation
   against its own pairing records, so only a paired device with connection
   access can make the host act. It checks only the device the invitation
   names, using that device's certificate, and loads no key of its own for one
   it has not verified. Invitations more than 60 seconds from the host's
   clock, replayed, meant for another host or from an unknown device are
   dropped without a reply. The host remembers each accepted one for its whole
   window, holding at most 16 per device so that one device cannot crowd out
   the others. At most four attempts run at once and further invitations are
   dropped until the client retries. A newer one from the same device replaces
   its older one. The coordinator cannot enroll or approve a device, and the
   local address filter applies only to the LAN path.
4. The host takes its own lease, socket and certificate, asks the STUN server
   for its own public address and signs an acceptance, which names the
   invitation it answers. The client collects it from the directory over HTTPS
   and checks it with the host's pinned key. Nobody sends to an address before
   checking the signature on it. Both then send to each other from the sockets
   they asked with, which opens both routers, until each has heard the other
   name this meeting. The socket then hands its local port to QUIC.
5. Network.framework checks both certificate fingerprints on one TLS 1.3
   connection. Reliable control and up to 1,152 bytes per media datagram
   share the path. The coordinator sees timing, addresses and a stable pair
   identifier. It does not handle any of the encrypted session payloads.
6. The link by itself grants nothing. On the control stream the client asks
   for a size, frame rate, codec, bitrates, audio and sharing. The host
   applies the same saved access, one-controller rule and Rust session state
   as a LAN launch. It answers with the configuration it will use, or refuses
   with a reason: blocked, busy, invalid request, unsupported version or
   unavailable. Capture starts only once the client's receiver is reading
   and it asks to play. As on LAN, input reaches the desktop only once the
   first picture, a keyframe, has been sent, and input sent before then is
   dropped rather than replayed. If that picture has not left ten seconds
   after the client asked to play, the desktop ends as a media failure and is
   freed.
7. Video and audio travel as paced datagrams carrying the existing GameStream
   packets and parity. A lost picture brings a rate-limited keyframe. If the
   lost picture had no parity, the host lowers the bitrate first, so the
   keyframe sent in answer has parity. A repeated request that arrives while
   that keyframe is still being sent, or within 500 ms after it left, is
   taken as answered. A later one brings another keyframe, so losing the
   answer cannot stop recovery. At most eight pictures, about 133 ms at 60
   frames a second, wait for the client's decoder. A picture that finds no
   room drops the waiting chain, and decoding resumes at the next keyframe,
   which the client asks for. Reports and keyframe requests never wait behind
   a slow decode. If pictures stop decoding while other media still arrives,
   the client asks for a keyframe every second. It ends the desktop when no
   picture has decoded 10 seconds after it started, or 5 seconds after the
   last one, so input never goes on behind a frozen picture.
   The client puts audio back in order and waits for a missing packet only until
   it is evidently late. It then rebuilds the packet from its block's parity
   if four of the block's six packets have arrived, and conceals it with Opus
   otherwise. The client feeds the existing playback queue and reads how much
   audio waits from that queue itself, so switching to an output that reads
   less at a time cannot cut the sound. An output that reads up to 4,096
   frames at a time still gets whole reads, from a queue of 8,192 frames.
   The LAN stream keeps its queue of 4,096. Audio delay grows with the read:
   on a steady simulated path, about 60 ms at 512 frames and about 245 ms at
   4,096. Input travels on the control stream in moonlight's own byte format.
   A client may ask on that stream where the host's pointer is, so that a
   view zoomed in on part of the desktop can follow it. The host then sends
   the pointer's place in the picture whenever it changes, at most sixty
   times a second and never with more than one on its way. It sends none
   until asked, and says only that the pointer is elsewhere while it is on a
   display that isn't shared.

   Clients able to render a cursor locally may send media message `01 06`
   immediately before PLAY. A host with input permission and a compatible
   display switches off cursor capture for this session only. Its first
   `01 07` record confirms this choice. The client must wait for that record
   before drawing an overlay. An older host or a view-only session keeps the
   cursor in the video. The choice cannot change during playback.

   Each record carries the click point relative to the whole picture, a
   standard shape, visibility, display dimensions in Mac points and the
   number of ordered input messages processed since PLAY, including keys.
   The client can apply only movement still in flight. This also lets an
   external mouse move the pointer without waiting for another picture.
   Custom cursor artwork stays on the host. Unrecognised cursors use an
   arrow and the host hides the overlay on other displays. macOS does not
   expose all cursor-hiding states through supported public APIs.

   Clipboard and files use one more stream of the same connection, bound by
   the same gate and Rust grant check as on LAN, and only in directions both
   Macs allow. Cancelling a wait for that stream ends only that wait, and a
   client that cancels before opening it can still open it later.
8. Either side says why a desktop ended: the client stopped, the host ended
   it, access changed, hosting stopped, media failed, a protocol error, or the
   link was lost. Changing access or stopping hosting stops media, input and
   sharing before the change returns. A launch still waiting to be decided
   when its link ends gains nothing. The link then carries only the reason,
   for up to 300 ms, and closing it ends sharing at both ends even when the
   network is already gone. Both ends ping every two seconds. The client
   treats media that stops while the host is also silent as a lost link,
   about five seconds after the network goes. The host gives up after ten
   seconds of silence. A client that reconnects sooner gets its desktop back:
   the host ends that device's old desktop and sharing as the new link
   arrives, and the new link's launch starts afresh. Releasing the client's
   session ends its desktop as stopping it would. No ending waits for a
   picture still being decoded: the host, the link, audio and the owner
   learn of it at once, and the receiver's last bitrate suggestion stays
   readable as the desktop ends and afterwards.

The video path uses VideoToolbox, the existing Rust GameStream packetizer and
the existing nanors recovery format. The receiver bounds reordering to three
frames, validates the reconstructed Annex B prefix for the chosen codec and
waits for a keyframe after an unrecoverable gap. Tests use generated frames
and synthetic input and sharing peers. No user display, input, clipboard or
file is touched.

The direct host asks VideoToolbox for a maximum keyframe interval of two
minutes. The first picture and explicit recovery requests still force a
keyframe. On a still desktop the host checks for fresh capture at the
negotiated rate. After a new surface it allows three refinement passes
spaced at least 30, 60 and 120 ms apart, then refreshes every 250 ms on
the next available tick. This keeps the decoder active with audio off.
A new capture or recovery request can use the very next tick, subject to
encoder and network backpressure.

The sender normally paces datagrams at up to 2.5 times the target bitrate.
A large keyframe can briefly refill the pacing bucket faster when recent
delivery was steady and both loss and queueing stayed low. The probe lasts
at most 60 ms, doubles the normal rate at most and adds at most 64 KiB of
credit per second. It ends with that picture or sooner if conditions worsen.
The initial burst and number of outstanding sends stay bounded as before.
Audio still goes first. At startup or after the path shows a capacity
limit, keyframes use the normal rate.

Video bitrate adapts to the path. Every 100 ms the client reports on the
control stream the newest datagram sequence, the datagrams and bytes received
so far, and the standing queue: how far the interval's least one-way delay
sits above the least of the last ten seconds. The host logs the bytes it
released by sequence and measures loss in bytes, so small audio datagrams
cannot hide lost video. It judges loss over the last second's reports, and
for signs of overload also over the newest one, and acts only when the
datagrams counted make the loss clear, so random loss cannot drive the rate
down by chance. Its controller follows WebRTC's congestion control. A
standing queue above 30 ms with delivery falling behind the sender, clear
loss with a short queue, or loss that rises clearly soon after growth drops
the target to 85% of fresh measured delivery. A short delivery measurement
can identify a sudden bottleneck before enough datagrams arrive to estimate
loss. A delay shift during an idle desktop cannot lock pacing to audio throughput. Other clear loss above 10% cuts it in proportion, and any other
clear loss or queue holds it. Loss that stays steady without a queue may come
from a policer, so the target then drops to 85% of what the path delivered
for three seconds. It stays there if the loss clears and returns if it does
not, and each failed probe doubles the wait before the next, from 10 seconds
up to a minute. Two clean seconds grow the target by 8% a second, never
beyond 1.5 times what the encoder uses, and reports that stop cut it by 30% a
second. The target never exceeds the user's bitrate, and never falls below 5%
of it, at least 1 Mbps, unless the session started lower. Once the path has
shown its capacity the pacer releases no faster, so keyframes wait in the
host rather than overflow the path.

Parity covers only pictures of at most 848 data packets, about 0.94 MB, and
VideoToolbox cannot keep pictures within that. At 4K and 150 Mbps on this
Mac, keyframes reached 1.9 MB and busy ordinary pictures went over too. On a
clean path such pictures arrive whole. On a lossy one, any lost datagram
loses the picture, and the keyframe sent in answer is lost the same way. LAN
has the same limit, since it uses the same packetizer. A keyframe request
therefore counts as the loss of an unprotected picture when the newest
keyframe the client saw, or a later picture, went out without parity and the
client has since reported datagrams missing, so a decoder that refuses a
picture on a clean path lowers nothing. Before the answering keyframe is
encoded, the target drops until pictures like the largest recent one would
fill 90% of the limit, never below the floor, and a ceiling holds it there.
The ceiling lifts after ten seconds without another such loss. Each such loss
within a minute of a lift doubles the next hold, up to a minute. One loss
never cuts twice, whichever rule acts on it first.

These bitrate figures are simulated and in memory, not network results. A
2 Mbps bottleneck under a 4 Mbps session is met within 230 ms and settles at
1.0 to 1.13 Mbps with at most 0.6% loss. Simulated 6 Mbps tail-drop,
deep-buffer, managed-queue and policed paths settle at 90 to 91% of capacity
with at most 0.57% loss, including a policer below the starting rate. Random
loss up to 1.5% lets the rate grow as on a clean path, and 3 to 8% holds a
mean of 98% of the rate between probes. With the real encoder and decoder
over a simulated link losing 1% of datagrams, a 4K session at 150 Mbps lost
its first keyframe, dropped once to 65.5 Mbps and then decoded 60 fps with
every picture keeping parity. Without loss it kept 150 Mbps.

### Sound on the wire

The host sends sound only if the client asked for it at launch and its saved
access allows it. Each packet is one datagram on the audio channel, after the
media envelope. Numbers are big-endian. Sound is 48 kHz stereo Opus at a
constant 192 kb/s, 5 ms to a packet.

| Packet | Bytes |
| --- | --- |
| Data, 140 bytes | `80 61`, sequence (2), timestamp in milliseconds (4), four zeros, then 128 bytes of payload |
| Repair, 152 bytes | `80 7f`, sequence (2), the block's timestamp (4), four zeros, then the repair header and 128 bytes of repair |
| Repair header, 12 bytes | which of the two it is, 0 or 1 (1), `61`, the block's first sequence (2), the block's timestamp (4), four zeros |

A payload is the Opus packet and then padding: each padding byte holds the
number of padding bytes, from 1 to 127. The timestamp grows by 5 a packet.

Four data packets make a block, whose first sequence is divisible by four. Two
repair packets follow it, and any two of the six can be lost. A repair packet
borrows the sequence of one of the next two data packets, so tell them apart by
the second byte. Each repair byte is the sum of the same byte of the four
payloads, padding included, each multiplied by its number here:

| Repair | Payload 0 | Payload 1 | Payload 2 | Payload 3 |
| --- | --- | --- | --- | --- |
| 0 | `77` | `40` | `38` | `0e` |
| 1 | `c7` | `a7` | `0d` | `6c` |

Sums and products are in GF(2⁸) with the polynomial `11d`, so a sum is an
exclusive or. These numbers are GameStream's for sound. Video's differ.
`Tests/DaylightHostingTests/Fixtures/audio-repair-v1.json` has a whole block.

## Measurement on a real connection

The [Mac host measurement guide](host-metrics.md) covers local and internet
sessions, including how to interpret round trips and media feedback.

## Loopback results

`DirectDesktopTests` run the whole path on one Apple M4 Pro with macOS 27.3:
a relay delivers the signed invitation, the embedded host admits the device
with saved access, and its encoder, pacer and parity feed the client's
hardware decoder over loopback QUIC. Grey noise keeps the encoder at its full
bitrate. A lossy UDP path stands in for the network. **None of these figures
crossed a real network or router.**

| Case | Result |
| --- | --- |
| 1440p H.264, 35 Mb/s | 59.9–60.0 fps decoded, 41 Mb/s on the wire, first picture 0.46–0.50 s after Connect |
| 4K HEVC, 60 Mb/s | 53–54 fps decoded (48 with builds running), 79–82 Mb/s on the wire, first picture 0.64–0.72 s |
| 1440p with the real directory and a local STUN server, while other work ran on the Mac | 43–58.5 fps, first picture 0.49–0.88 s from the direct attempt, excluding the local lookup and prompt |
| 2% random loss each way, 1440p at 20 Mb/s | 60 fps; parity rebuilt 156–177 packets in 3 s with no keyframe request |
| 3 s of silence | Desktop kept; pictures resumed 1.1 s after the path returned, after one keyframe request |
| Network lost | Client ended with a lost link after 5.2 s, the host after 11.5–11.7 s; a new connection then opened normally |
| Network lost, client reconnects at once | Desktop and sharing back 0.54–0.58 s after the client noticed. The host held the old desktop until the new link arrived, then ended it and its sharing |
| Access changed | Client ended with `revoked`; that device's later requests were ignored |
| Hosting stopped or Mac asleep | Client ended with that reason; the desktop opened again once hosting resumed |

Input and both sharing directions ran on the same link as 1440p and 4K video.
Client audio playback is tested in virtual time over steady, jittery, lossy,
stalled and drifting paths, and through an impaired in-memory link into a
simulated output device that reads from 256 to 8,192 frames at a time, or
changes its read size while it plays. Nothing plays on a real device in tests.
`./Scripts/test-direct.py` runs the direct suites, including tests with the
local Rust coordinator. `DirectRetryJourneyTests` connects the native client
and host models with separate device credentials. It checks that cancelling
leaves the host idle, a stale prompt cannot connect, and a fresh acceptance
opens a view-only desktop without changing the saved local endpoint.

## Remaining work

- [x] Issue and revoke per-device sessions through Sign in with Apple.
- [ ] Complete Apple's web service registration, deploy the coordinator
  and verify live login, revocation and direct streaming on separate networks.
- [x] Queue signed connection requests in the account directory.
- [x] Offer an internet retry for an unreachable local Mac and label the
  direct session on its host.
- [x] Adapt the bitrate during a direct session from loss and delay, capped by
  the user's choice.
- [x] Find a policer slower than the starting rate, with a bounded probe
  below the delivered rate.
- [x] Lower the bitrate when a picture without parity is lost, so the
  answering keyframe has parity.
- [ ] Decide whether to give parity to pictures beyond 848 data packets. It
  needs a direct-only packetizer mode and a new direct media format version,
  and is the only way to keep the full 4K bitrate on a lossy path.
- [ ] Stop one device from exhausting the host core's launch-key history.
  After 65,536 launches in one app run, LAN or direct, every launch fails
  until the app restarts. The fix awaits a decision.
- [x] Apply **Allowed Local IP** only on the LAN. A blocked device's
  invitation gets no response, so the device sees an unreachable host.
- [ ] Check a connection on the same network between two devices. So far it
  has run only on loopback, not through a real network interface, the macOS
  firewall or Local Network access.
- [ ] Test separate Macs and routers, blocked UDP, port-dependent NATs and
  the oldest supported macOS. The current IPv4 path has no relay fallback.
- [ ] Measure sustained frame rate and latency across real networks.
- [ ] Typing Mac text as keystrokes needs moonlight's text session, so it is
  off for direct desktops. The shared clipboard works.
- [ ] Decide whether the LAN stream should use the larger audio queue. Today
  an output that reads 4,096 frames at a time never gets a whole read on LAN.
  Direct desktops already use 8,192 frames.
- [ ] Lower the audio delay on outputs that read thousands of frames at a
  time. It needs playback timed to the output's reads.

## Mobile recovery and live display selection

On internet HEVC streams, supported hardware receives a half-second burst
budget of 1.5 times the average target over that interval, with a minimum
scaled by pixel count to preserve text during recovery. The network pacer
still limits delivery. The host falls back to average bitrate control if
the encoder rejects the limit. H.264 and local encoding are unchanged.

The iOS receiver checks for unresolved gaps every 100 ms. A dependency
missing for 100 ms can prompt recovery while still accepting late repair.
New pieces of an arriving keyframe defer repeats up to the existing stall
deadline. The [host metrics](host-metrics.md) build uses optional media
kinds 8 and 9 for request-to-decode timing.

The following optional version 1 media messages use the paired connection’s
ordered control stream. Multi-byte values are big-endian. Message numbers
below are decimal. Older peers ignore the extension.

| Kind | Direction | Payload after version and kind |
| --- | --- | --- |
| 10 | Client to host | Request display list after playback begins |
| 11 | Host to client | Active token, count, then token, byte length and UTF-8 name per display |
| 12 | Client to host | Target token and 32-bit request serial |
| 13 | Host to client | Token, serial, success byte and 32-bit first frame number |
| 14 | Client to host | Token and serial acknowledging decode |

The list contains at most ten entries. Tokens, lengths and counts occupy
one byte each. A token is a nonzero run-local identifier. Names use up to
96 UTF-8 bytes. The host validates each token against the original list
and currently available screens. Newly connected monitors require a new run.

The host releases held input while opening the other capture. The old
stream continues during warm-up. A failure or two-second preparation
timeout keeps the previous display. A successful handoff begins with a
keyframe in the same sequence. Audio, sharing and connection state persist.
Both ends hold input until the client decodes that frame or a newer one.
The host then reopens the input device on the new display only if control
was already authorised. A missing confirmation ends the session after
six seconds. The client also ends an unanswered handoff after eight seconds.
