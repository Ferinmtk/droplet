# DropletMesh

A Swift package that makes the iPhone app a full peer on Droplet's mesh, like the Android
app: it pairs with the other devices directly, talks to them over mutual TLS and sends
messages, links, the clipboard, rings and files both ways, with no hub. The protocol is
[docs/mesh.md](../../docs/mesh.md) §9; the Linux agent (`agent/droplet_agent/mesh/`) is the
reference and the tests run against it.

It uses only Apple's frameworks: Network (the listener, connections and Bonjour), Security
(the Keychain and TLS) and CryptoKit. iOS 16 or later (macOS 13 for the tests).

## What's in it

| file | what |
|---|---|
| `Identity.swift`, `DER.swift` | the P-256 key, made in the Keychain and the self-signed certificate (§9.1). The fingerprint is the SHA-256 of the certificate's DER, 64 lowercase hex |
| `TLS.swift`, `Connection.swift` | mutual TLS with fingerprint pinning in the handshake, as client and server (§9.2) |
| `HTTP.swift`, `WebSocket.swift` | the little HTTP/1.1 and RFC 6455 framing the mesh port speaks |
| `PairingMath.swift`, `Pairing.swift` | pairing with the 4-digit code, both as the one asking and the one answering (§9.3) |
| `Trust.swift`, `Perms.swift` | the trust list, your device or someone else's, a switch per capability, Pause (§3, §9.9) |
| `Link.swift` | the WebSocket link: hello and welcome, pings, close (§9.4) |
| `Files.swift` | offers, serving with Range, downloading with resume, cancel (§9.5, §9.11). Files are streamed to and from disk, never held whole in memory |
| `Stores.swift` | the outbox (kept on disk, sent in order when the peer is reachable), chat history, received files, progress |
| `Discovery.swift` | announcing and browsing `_droplet-peer._tcp` with the same TXT records (§2) |
| `Node.swift` | `MeshNode`, which ties it together and the events the app shows |

## Using it

```swift
import DropletMesh

var config = MeshConfig(
    directory: appSupport.appendingPathComponent("mesh"),     // trust list, outbox, chat, partial files
    downloads: documents.appendingPathComponent("Droplet"),   // received files
    deviceName: "Ferin's iPhone")
config.caps = []                  // what the phone offers (docs/remote.md names)
let node = try MeshNode(config: config)
node.onEvent = { event in         // on the main queue (node.eventQueue)
    switch event {
    case .pairingRequest(let r):  // show r.name and r.code; ask "your device or someone else's?"
        try? node.pairAnswer(r.request, accept: true, relation: .own)
    case .message(let m, let from): break   // a chat message
    case .link(let m, let from, let open): break   // open it if `open`, else an Open button
    case .fileReceived(let url, let from): break
    case .ring(let from): break               // play the ring
    case .clipboard(let text, let from): UIPasteboard.general.string = text
    case .remote(let msg, let from): break    // input, media, cmd, rpc: answer an rpc with node.reply(to:_:)
    case .transfer(let t): break              // progress: t.percent, t.rate, t.eta
    case .job(let job): break                 // a send's state: queued, sending, done, failed
    case .nearby(let peers): break            // devices announcing themselves, to pair with
    default: break
    }
}
try await node.start()
```

Pairing from the phone (the usual way: the phone has the screen to compare codes on):

```swift
let og = try await node.pairStart(peer)              // a NearbyPeer or host:port with pairStart(host:port:expect:)
// show og.code; the other device shows the same code
node.pairConfirm(og.request, true, relation: .own)   // the owner says they match
let state = await node.pairResult(og.request)        // .accepted once the other side said yes too
```

Sending (each goes direct or waits in the outbox until the device is reachable):

```swift
try node.sendText(fp, "hello")
try node.sendFile(fp, url)                            // see "Files" below
let how = try await node.sendLink(fp, "https://…")    // a link or a message to an older peer
try await node.ring(fp)                               // live: fails if the device isn't reachable now
try await node.clip(fp, text)
try node.cancel(jobOrTransferID)
try await node.unpair(fp)
```

Permissions: `node.setPerms(fp, relation:allow:paused:)`, `node.pauseEverything(_:)`,
`node.remotePermission(fp)` (what the other device said it allows from you, to grey things
out), `node.trust.all()` for the device list (with `label`, `relation`, `allow`, `paused`),
`node.rename(_:)` and `node.setNickname(_:_:)`.

With a hub, pass its roster (`GET /api/mesh/roster`) to `node.applyRoster(_:hubID:)` and
post `node.announceBody(lan:)` to `/api/mesh/announce`; the hub's devices are then trusted
without pairing. Routing through the hub (§5 routes 3 and 4) is left to the app: the package
only sends directly and keeps the rest in its outbox.

### Files

A file is sent from where it is, not copied, so it has to stay there until its job is done.
Copy what the document picker or the share sheet hands over (those URLs are temporary) into
the app's own storage first and pass `cleanup: true` to delete the copy once it's delivered.

### What the app needs in Info.plist

The app (not this package) must declare these or iOS refuses to browse or announce on the
local network:

```xml
<key>NSLocalNetworkUsageDescription</key>
<string>Droplet talks directly to your other devices on this Wi-Fi.</string>
<key>NSBonjourServices</key>
<array>
    <string>_droplet-peer._tcp</string>
</array>
```

iOS asks the user the first time the node starts. If they say no, nothing on the LAN works:
show that and point to Settings → Privacy → Local Network.

## The foreground and the background

iOS suspends an app soon after it leaves the screen and a suspended app has no sockets: it
can't listen, keep a link or serve a file. So:

- Call `start()` when the app becomes active and `stop()` when it goes to the background
  (`scenePhase` `.active` and `.background`). `stop()` closes the port and the links; the
  trust list, outbox and partial downloads stay on disk and the next `start()` carries on.
- While the phone is in the background, other devices see it as away: their messages and
  files wait in *their* outboxes and arrive when the app is opened again. Rings and the
  clipboard sent while it's away fail at once on the sender, as for any unreachable device.
- A transfer cut off by the app going to the background resumes from where it stopped when
  it's offered again (a file coming in) or retried (a file going out).
- To finish a short send after the user leaves the app, wrap it in
  `UIApplication.beginBackgroundTask` (about 30 seconds). There's no way to keep the mesh port
  open longer: iOS has no background mode for a local server.
- Push notifications for messages while the app is closed would need the hub (it can push);
  the mesh alone can't wake the phone.

## Accepting pairing requests

Network.framework has no public switch for "ask for a client certificate but don't require
one", which the answering side of pairing needs (the asking device has no trusted certificate
yet, §4). Security exports the function (`sec_protocol_options_set_peer_authentication_optional`)
without a public header, so `MeshConfig.acceptIncomingPairing` (on by default) looks it up at
run time. If App Review objects, set it to false: the phone then requires a certificate from
every client, links and files still work both ways and pairing is always started from the
phone (which is where the code is compared anyway).

## Tests

```sh
cd ios/DropletMesh
swift test                                                # unit tests and two nodes over loopback
python3 -m venv /tmp/v && /tmp/v/bin/pip install ../../agent
DROPLET_TEST_AGENT_PY=/tmp/v/bin/python swift test        # and the interop tests with the Linux agent
```

CI (`.github/workflows/ios-mesh.yml`) runs both on a macOS runner, with the agent from the
same commit and a keychain of its own for the identities the tests make.

- **Unit:** pairing codes against the reference's vectors, commitments and transcripts,
  the permission matrix, names, links and file names, HTTP heads, byte ranges, WebSocket
  framing, the certificate profile and signatures and the TLS rules (fingerprints both
  ways, a stranger refused, no certificate allowed only for pairing).
- **Two phones** (`NodeTests`): pairing, text, ring, clipboard and files both ways, rename,
  nicknames, unpair, someone else's device, Pause and resume, cancel.
- **Interop** (`InteropTests`, against `droplet-agent run --dry-run`): TLS both ways and
  strangers refused, pairing started from either side with matching codes, text, ring,
  clipboard and a link both ways, files both ways, unpair and a 20 MB file that resumes after
  the agent is killed part-way.

## Not done yet

- Routes through the hub and its mailbox (the app can add them with its hub client).
- Notification mirroring: iOS doesn't let an app read other apps' notifications. Showing a
  computer's `notify` arrives as a `.remote` event if the app wants it.
- The hotspot gateway probe (§9.10): an iPhone serving a hotspot is the gateway and a
  computer on it finds the phone by asking the gateway (that side is in the agent already);
  the phone doesn't probe its own gateway.
- The agent lists `os` values it knows in mDNS (`android`, `windows`, `linux`, `macos`), so it
  shows this phone's `ios` as blank there until `discovery.py` learns it; the hello carries it
  fine.
