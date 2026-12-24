# droplet for iPhone (native app)

A native SwiftUI app that does what the iPhone web app (`site/app/`) does and a bit more. It
speaks exactly the same protocol (docs/iphone.md): WebRTC Direct straight to your own devices,
with no server in between. So it works with the Linux and Mac agent and the Android app as
they are today, with no change on their side.

What it adds over the web app:

- **It finds your devices by itself.** It listens for their `_droplet-peer._tcp` announcement on
  the Wi-Fi and keeps each paired device's address up to date. A device whose address changed is
  still reached, with no new QR code.
- **Original files.** Photos and videos go as they are (HEIC stays HEIC), streamed from disk,
  so a large video never has to fit in memory.
- **Received files show in the Files app**, under On My iPhone, then droplet, then Received.
- **Its key lives in the Keychain**, on this iPhone only.
- **droplet in the Share sheet.** Share photos, videos, files, links or text from any app,
  tick one device or several and tap Send. Photos go as the original (HEIC, RAW or the video),
  not a converted JPEG.
- **Save to Photos.** A received photo or video has Save, then Save to Photos (or Save to
  Files). A setting on the home screen saves them to Photos as they arrive. Either way the file
  stays in Files too.
- **It finishes in the background.** A transfer keeps going for the half minute or so iOS
  allows after you leave droplet. If it can't finish in time, it stops cleanly and starts again
  when you open droplet.

Stages 1 and 2 are here. Not yet: taking part in the full mesh as a peer.

## The Share sheet

The first time, the Share sheet may not show droplet in its row of apps: scroll to the end of
the row, tap **More**, then turn on **droplet** (and drag it up to keep it near the front).

1. In Photos, Files, Safari or any app, tap **Share** and pick **droplet**.
2. Tick the devices to send to (a single paired device is ticked already) and tap **Send**.
3. droplet opens and sends it as soon as the devices are connected. A device that isn't on
   the Wi-Fi now gets it the next time it is, while droplet is open (its card on the home
   screen says how many things are waiting for it).

How it works: a Share extension has little memory (about 120 MB) and only lives while its
sheet is up, so it doesn't connect to anything. It copies what you shared into the **App
Group** (storage the app and its extension share), writes a small job (what and to which
devices) and opens droplet with `droplet://send`. The app sends each item, notes it in the job
and deletes the job once every device has it. The app keeps a short list of paired devices
in the App Group for the sheet to show: fingerprint, name and Pause only, never the key or
addresses. If iOS won't let the extension open droplet, the job just waits until you open it.

### With SideStore or AltStore (free Apple ID)

They keep the extension and the App Group. They give both new ids because a free Apple ID
can't use `dev.droplet.app`: the app becomes `dev.droplet.app.<TEAMID>`, the extension
`dev.droplet.app.<TEAMID>.share` and the group `group.dev.droplet.app.<TEAMID>` (TEAMID is
your Apple ID's team). droplet finds its group at run time, from the provisioning profile
it was signed with, so this needs nothing from you. What you see and the limits:

- When you install, SideStore may ask what to do with the app's extensions: choose **Keep
  All** (or **Keep**). If they're removed, droplet works but isn't in the Share sheet.
- The app and its extension count as **2 of the 10 app ids** a free Apple ID can register in
  a week. Installing again or refreshing reuses them.
- The App Group is registered on your Apple ID the first time. Nothing to do.
- Refreshing every 7 days keeps the extension too.
- If the sheet says droplet "can't pass things from the Share sheet to the app on this
  install", the App Group wasn't set up: install again with SideStore and keep the extensions.

The .ipa is built unsigned and then signed **ad hoc** in CI (no certificate) only so the app
and the extension carry their entitlements (the App Group). SideStore, AltStore and
Sideloadly read those when they sign it for real; without them they wouldn't set up the group.

## Transfers in the background

iOS gives an app about 30 seconds after it leaves the screen. droplet uses them
(`beginBackgroundTask`) when a file is going either way: it finishes in that time if it can,
and closes the connections once nothing is left. If time runs out, files from this iPhone are
held and start again when you come back to droplet. The devices' own outboxes send theirs
again.

There's no resume from the middle of a file: the protocol (docs/iphone.md §3.3) has no ranged
resume. Adding one would mean changing the agent and the Android app. A file that breaks
starts again from the beginning. What resumes is the list: things shared from other apps go
one by one. Each one sent is remembered, so a broken connection carries on from the next.

## The parts

| | |
|---|---|
| `project.yml` | the Xcode project, generated by [XcodeGen](https://github.com/yonaskolb/XcodeGen). No `.xcodeproj` is committed. |
| `DropletKit/` | the protocol as a Swift package, with no WebRTC or UI: identity, pairing and the 4-digit code, the pairing link, the SDP answer, messages, files, Pause and permissions, the store. Its tests run on a simulator in CI. |
| `DropletKit/Tests/make-vectors.mjs` | writes `vectors.json` from the web app's own JavaScript, so the Swift port is checked against exactly what the web app does (`node ios/DropletKit/Tests/make-vectors.mjs`). |
| `Droplet/Sources/RTCConnector.swift` | WebRTC Direct, as `rtc.js`: an offer, the device's answer written from the QR code (ICE-lite on its UDP port, its DTLS fingerprint pinned), one data channel negotiated as id 0. WebRTC is [stasel/WebRTC](https://github.com/stasel/WebRTC) 158.0.0 through Swift Package Manager. |
| `Droplet/Sources/PeerFinder.swift` | finding paired devices on the Wi-Fi (Network.framework). |
| `Droplet/Sources/AppModel.swift` | the connections and everything the screens show (as `app.js`). |
| `Droplet/Sources/*View.swift` | the screens, in the Droplet look (purple, true black in dark mode, pebbles). |
| `Droplet/Sources/PhotoSaver.swift` | Save to Photos (add only: droplet never reads the library). |
| `DropletShare/` | the Share extension: what's shared, the devices to tick and Send. |
| `Shared/SharedBox.swift` | the App Group: finding it, the device list and the jobs. Built into both the app and the extension. |
| `DropletUITests/` | a UI test that opens the app on a simulator and checks the first-run screen. |
| `Droplet/Fonts/` | Bricolage Grotesque and Plus Jakarta Sans, with their SIL Open Font License files. |

## How it's built (there's no Mac)

Everything is built by GitHub Actions on a macOS runner: `.github/workflows/ios.yml`. It runs on
every pull request that touches `ios/` and can be started by hand (Actions, then iOS, then
Run workflow). It:

1. installs XcodeGen and generates `Droplet.xcodeproj` from `project.yml`;
2. runs DropletKit's tests on an iPhone simulator;
3. runs the UI test (opens the app on the simulator, checks the first-run screen);
4. builds the app and its Share extension for a real iPhone **without signing**
   (`CODE_SIGNING_ALLOWED=NO`), then signs them ad hoc only to carry their entitlements;
5. puts `droplet.app` in a `Payload` folder and zips it as `droplet-ios-unsigned.ipa`;
6. uploads it as the artifact **droplet-ios-unsigned**.

On a Mac you could do the same by hand: `brew install xcodegen`, `cd ios`, `xcodegen generate`,
then open `Droplet.xcodeproj`.

## Getting the .ipa

1. On GitHub, open the repository, then **Actions**, then **iOS** on the left.
2. Click the newest run with a green tick.
3. At the bottom, under **Artifacts**, click **droplet-ios-unsigned**. A zip downloads.
4. Unzip it. Inside is `droplet-ios-unsigned.ipa`.

An unsigned .ipa can't be installed as it is: something has to sign it for your iPhone. With a
free Apple ID, SideStore (below), AltStore or Sideloadly can.

## Installing it with SideStore (free Apple ID)

SideStore signs apps on the iPhone itself with your own Apple ID. Apps signed with a free
Apple ID work for **7 days**, then need refreshing (it takes one tap).

You need: the iPhone, a computer for the first setup only (Windows, Mac or Linux), a USB
cable and an Apple ID (a new one just for this is fine).

**First time only: set up SideStore**

1. On the computer, follow the official guide at https://docs.sidestore.io (Installation). It
   installs SideStore on the iPhone and makes a "pairing file" so SideStore can work without
   the computer afterwards.
2. On the iPhone: **Settings**, **Privacy & Security**, **Developer Mode**, turn it on and
   restart when asked (iOS 16 and later).
3. On the iPhone: **Settings**, **General**, **VPN & Device Management**, tap your Apple ID
   and **Trust** it.
4. Install **LocalDevVPN** (or the VPN app the SideStore guide names) from the App Store and
   turn it on. SideStore needs it to sign apps on the phone.

**Install droplet**

1. Get `droplet-ios-unsigned.ipa` onto the iPhone: AirDrop it, save it to iCloud Drive, or
   download the artifact zip on the iPhone in Safari and open it in Files (tap it to unzip).
2. Open **SideStore**, go to **My Apps** and tap **+** at the top.
3. Pick `droplet-ios-unsigned.ipa` in the Files window.
4. Sign in with your Apple ID if it asks. If it asks about the app's extensions, choose
   **Keep All**: that's droplet in the Share sheet. Wait while it signs and installs.
5. droplet is on your Home Screen. Open it.
6. The first time you pair, iOS asks if droplet may **find devices on your local network**:
   tap **Allow**. It asks for the **camera** when you scan a QR code: tap **OK**.

**Every 7 days: refresh**

1. Make sure the VPN app is on.
2. Open **SideStore**, **My Apps** and tap **Refresh All** (or the number of days left next
   to droplet). Your devices, messages and files stay.
3. SideStore can do this by itself in the background: in SideStore's settings, turn on
   **Background Refresh** and keep the VPN on.

If you forget and it expires, droplet won't open until you refresh it. Nothing is lost.

**A new version**

Download the new .ipa from Actions and install it the same way (**+** in My Apps). It replaces
the old one and keeps your devices.

Free Apple IDs allow 3 sideloaded apps at once (SideStore counts as one) and 10 new app ids
a week. droplet uses 2 app ids: the app and its Share extension.

## Later: TestFlight and the App Store

The workflow stays unsigned until these exist. Then a second job can sign and upload.

1. **An Apple Developer Program membership** (paid, yearly) for the team that will own it.
2. **Register the bundle id** `dev.droplet.app` (Certificates, Identifiers and Profiles,
   Identifiers) and create the app in App Store Connect with it.
3. **An App Store Connect API key** (Users and Access, Integrations, App Store Connect API,
   role App Manager), stored as repository secrets:
   - `APP_STORE_CONNECT_KEY_ID`
   - `APP_STORE_CONNECT_ISSUER_ID`
   - `APP_STORE_CONNECT_KEY_P8` (the .p8 file's contents)
   - `APPLE_TEAM_ID`

   With these, `xcodebuild -allowProvisioningUpdates -authenticationKeyPath …` can sign with
   cloud-managed certificates, `xcodebuild -exportArchive` makes a signed .ipa, and
   `xcrun altool --upload-app` (or `fastlane pilot`) sends it to TestFlight. Set
   `DEVELOPMENT_TEAM` in `project.yml` and raise `CURRENT_PROJECT_VERSION` for every upload.
4. **The icon rule**: the 1024 by 1024 App Store icon must have no transparency (no alpha
   channel). `Droplet/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png` is RGB already, drawn
   from `branding/droplet.svg` full bleed (iOS rounds the corners itself).
5. **Export compliance**: `ITSAppUsesNonExemptEncryption` is `NO` in the Info.plist (droplet
   uses only the encryption built into iOS and WebRTC for its own connections), so App Store
   Connect won't ask on each upload. Check this answer once with whoever owns the account.
6. **Privacy**: App Store Connect asks for a privacy policy link and the "App Privacy" answers
   (droplet collects nothing: everything stays on your devices).

## Known gaps and what needs a real iPhone

The protocol core is tested in CI but nothing here has run on a real iPhone yet. To check on
a phone:

- connecting to the agent and an Android phone (WebRTC Direct from native libwebrtc on iOS);
- the Local Network permission prompt and what happens if it's refused;
- the QR camera on a computer screen;
- a large photo or video both ways and Save to Files;
- finding a device after its address changed (`PeerFinder`).
- the Share sheet from Photos (that a HEIC, a RAW and a video arrive as the original), Files,
  Safari (a link) and Notes (text), to one device and to several;
- that SideStore keeps the extension and sets up the App Group. That the extension opens
  droplet afterwards (iOS may refuse; then the job waits for the next open);
- a large share (many photos, a long video) within the extension's memory;
- Save to Photos and the automatic setting, with the permission granted and refused;
- leaving droplet in the middle of a large file: it finishes within the time iOS gives, or
  stops and starts again on return.

Protocol notes from porting (see also docs/iphone.md):

- A device's mDNS announcement gives its mesh port (TCP). The QR code gives its iPhone port
  (UDP). They're the same number by default (1739) but nothing says they must be, so the app
  takes only the **address** from the announcement and keeps the UDP port from the QR code.
- To learn an announced device's address, Network.framework opens a TCP connection to its mesh
  port and closes it at once. The device sees a connection that never starts TLS.
- The web app and this app check a file's size only at `file-end`. This app also stops writing
  once more bytes arrive than the file said, so a bad sender can't fill the phone.
