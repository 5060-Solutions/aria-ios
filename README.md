<p align="center">
  <img src="docs/images/icon.png" alt="Aria" width="112" height="112" />
</p>

<h1 align="center">Aria for iPhone</h1>

<p align="center">
  <strong>Your business phone line, on your iPhone.</strong><br/>
  Part of <a href="https://github.com/5060-Solutions/aria">Aria</a>, the softphone for every device, by <a href="https://5060solutions.com">5060 Solutions</a>.
</p>

<p align="center">
  <a href="https://apps.apple.com/app/id6840804628"><img src="https://tools.applemediaservices.com/api/badges/download-on-the-app-store/black/en-us?size=250x83" alt="Download on the App Store" height="48" /></a>
</p>

<table>
  <tr>
    <td align="center" width="25%"><img src="docs/images/in-call.webp" alt="A call with Marcus Chen, marked Encrypted, with call quality Good" width="190" /><br/><sub>Encrypted calls</sub></td>
    <td align="center" width="25%"><img src="docs/images/call-waiting.webp" alt="A second call ringing during a call, with Decline, End and Answer, and Hold and Answer" width="190" /><br/><sub>Call waiting</sub></td>
    <td align="center" width="25%"><img src="docs/images/messages-thread.webp" alt="A text thread with sent and received messages and delivery status" width="190" /><br/><sub>Business texting</sub></td>
    <td align="center" width="25%"><img src="docs/images/move-to.webp" alt="The Move to sheet on a call, listing a desk phone and Aria on Mac" width="190" /><br/><sub>Move a call to your desk</sub></td>
  </tr>
</table>

## What it does

Aria puts your business extension on your iPhone. Calls ring like ordinary phone calls, on the lock screen and through the iPhone's own call screen, and they go out on your business number, not your personal one.

- **Calls that feel native**: CallKit and VoIP push, so calls ring even when the app is closed
- **Encrypted calls**: the padlock appears only when the call audio really is encrypted (SRTP)
- **Call waiting, conference and transfer**: hold and answer, swap, merge into a three-way call, transfer
- **Move a live call** to your desk phone or computer, or pull one from them, without hanging up
- **Business texting** (SMS and MMS) on the numbers assigned to you
- **Visual voicemail** with a badge on the app icon for new messages
- **QR setup**: scan the code from your administrator, nothing to type
- English, Spanish, German and French; light and dark
- **One-to-one video** with a private preview and a separate Share video button
- **Searchable settings** for calls, account details, security and codec preferences
- **Privacy** with app lock, encrypted history and recordings, and an option to require encrypted calls

<table>
  <tr>
    <td align="center" width="25%"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/dialer-dark.webp" /><img src="docs/images/dialer-light.webp" alt="The dialer" width="190" /></picture><br/><sub>Dialer</sub></td>
    <td align="center" width="25%"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/voicemail-playing-dark.webp" /><img src="docs/images/voicemail-playing-light.webp" alt="The voicemail list with one message playing" width="190" /></picture><br/><sub>Visual voicemail</sub></td>
    <td align="center" width="25%"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/history-dark.webp" /><img src="docs/images/history-light.webp" alt="Recent calls" width="190" /></picture><br/><sub>History</sub></td>
    <td align="center" width="25%"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/contacts-dark.webp" /><img src="docs/images/contacts-light.webp" alt="Contacts with search" width="190" /></picture><br/><sub>Contacts</sub></td>
  </tr>
</table>

**Requires** an iPhone with iOS 26 or later and an extension on an Aria PBX, such as [AriaRoute](https://ariaroute.com), the hosted cloud PBX from 5060 Solutions. Your administrator gives you a setup QR code or link.

## Choose an outgoing line

To add a second line, open **Settings → Account → Add account** and sign in to the other extension. The menu changes to **Accounts** once you have more than one. Every connected line can ring, whichever one you use for outgoing calls.

With two or more accounts, tap **From** above the keypad to choose the line for new calls. Aria remembers your choice after restarting. With one account, the picker disappears automatically.

Incoming calls show a name or number. With several accounts, **On Support** tells you which line rang. A private call has no number, contact photo or callback action.

Returning a call from **History** uses the line that rang. If Sales and Support both have extension 204, returning a missed call on Support uses Support and keeps the SIP destination when available. Your **From** choice for the next new call stays the same.

<table>
  <tr>
    <td align="center"><img src="docs/images/outgoing-lines.png" width="212" alt="Two connected lines in the outgoing call picker on iPhone" /><br/><strong>Choose before you call</strong></td>
    <td align="center"><img src="docs/images/calling-accounts.png" width="212" alt="Accounts settings on iPhone with two extensions and Add account" /><br/><strong>Manage your accounts</strong></td>
  </tr>
</table>

You can hold one call and answer another across lines. To merge calls or complete an attended transfer, use the same account for both calls. Voicemail, messages and the paired watch stay with the primary account. Adding a line requires a PBX and push gateway with multiple-account support.

## For businesses

Aria is free for personal and other non-commercial use. Businesses can get per-seat commercial licenses, branded and custom builds, and [AriaRoute](https://ariaroute.com), where Aria is at its best. Write to [sales@5060solutions.com](mailto:sales@5060solutions.com).

Aria is also on [macOS, Windows and Linux](https://github.com/5060-Solutions/aria) and [Android](https://github.com/5060-Solutions/aria-android).

---

# Development

Native iOS softphone built with SwiftUI, CallKit, and PushKit. Uses [aria-mobile-core](https://github.com/5060-Solutions/aria-mobile-core) (Rust via UniFFI) for SIP signaling and RTP media.

## Implementation notes

- **CallKit integration** -- incoming calls show the native iOS call UI, even from lock screen
- **PushKit VoIP push** -- instant wake on incoming calls via APNs VoIP push
- **Full dial pad** -- T9 layout with haptic feedback
- **Mid-call controls** -- mute, hold, speaker, DTMF keypad, blind transfer, encrypted-media indicator
- **Contacts integration** -- search and call from iOS contacts (CNContactStore)
- **Call history** -- incoming, outgoing and missed calls, stored on device; tap to call back
- **Messages** -- business texting (SMS/MMS) on the numbers a seat is assigned: conversations per inbox with unread state, threads with delivery status, photos, a segment counter, live refresh (WebSocket plus a 15 s poll), and notification taps that open the thread. Uses the extension-login JWT against `/api/v1/tenants/{id}/messaging/...`
- **Call move** -- a banner ("Call with X on Desk phone · Move here") when a call is live on another of your devices, and "Move to…" in the call's menu. The PBX swaps the device leg and the far party stays connected; this app never sends or accepts SIP `Replaces`. "Move here" pulls the call (the core's `pull_call`, a call to `*11` the PBX answers at once), shown as the pulled call's party, with "Moving call here…" until it is up; a busy call (491) is pulled once more after a second, and a call the PBX node does not hold (404, the other node of a cluster) is moved with the API instead. A move this phone asked for is answered straight away, with no ringing screen (it needs `moveId` in the VoIP push, see below). A call that moves away ends with "Moved to <device>" ("another device" when unknown), and a call whose audio is recovering after a network change shows "Reconnecting…"; the core plays the cues
- **A call coming back** -- when a move cannot finish and the device the call was on has already let go, the PBX rings the call back to all your devices (`X-Aria-Returning`). It rings as the other party, and the incoming screen and CallKit add "Your call is coming back". An emergency call keeps coming back until it is answered.
- **Call handoff** -- Settings → Calls & video → Call handoff: suggest nearby calls, move a call when you leave, and an opt-in, off-by-default Bluetooth LE hint. This phone only scans (iOS cannot advertise a token) for the service UUID in `docs/ble-proximity.md` of aria-cloud-pbx, and reports what it hears; reliable while the app is open or a call is up; with the app in the background it is best effort and has no heartbeat, since iOS decides when a scan delivers anything and Aria only reports what it hears then (`bluetooth-central`, which a call handed off from a locked iPhone needs). The PBX's answer to every report is honored: turning Bluetooth off on another device or the web stops the scan. Wi-Fi is reported as a SHA-256 of the interface's subnet, never the SSID, so no Location permission is needed
- **Hold for me** -- in the call's overflow menu on an answered outgoing call: the PBX waits on hold and rings you when a person answers. A card and a Live Activity show the wait, and Settings → Calls & video → Hold for me sets the default greeting. Hidden unless `GET /api/v1/me` lists `hold_for_me` in `features`
- **Voicemail** -- list, play, mark read and delete messages via the Aria PBX API
- **QR provisioning** -- scan, review the server it points to, then sign in
- **Outgoing calls** -- routed through the push gateway B2BUA
- **On-device transcription** -- optional, device builds with `AI=1` only

### Push payload for a moved call

The PBX's INVITE for a move carries `X-Aria-Move: <move_id>`. The app reads it from the VoIP push (`moveId`, optionally `moveFrom` with the label of the device the call leaves), because PushKit needs the call reported before anything is fetched. The push gateway must add those keys to the push for an INVITE with that header.

### Hold for me

Every Hold for me surface is hidden until the PBX offers it (`features` contains `"hold_for_me"`). The call screen shows a wait card, and the `AriaHoldActivity` extension shows the Live Activity on the Lock Screen and in the Dynamic Island. When the far party is back, the PBX rings the phone with `X-Aria-Hold-Return`, and the incoming screen says "They're back" with what the assistant heard.

Alert pushes with `data.type == "hold_wait"` and `aps.category` `HOLD_WAIT` get a "Call again" action that redials `remote_number`; a plain tap opens the app to a banner with the same button. The category is always registered and does nothing unless a PBX that supports Hold for me sends such a push.

For whoever signs the build: register the App ID `com.solutions5060.aria.ios.holdactivity` (the Live Activity extension) and give it a provisioning profile. No App Group is needed.

## Finding a setting

On iPhone, open the gear on the dialer. On iPad, choose **Settings** in the sidebar. Search for **Opus** to open codec preferences, **DND** for Do Not Disturb or **camera** for video calls. Back returns to your results.

Open **Account** for connection details and sign-out. If your company directory supports photos, **Your Photo** lets you change your picture or confirm its removal.

## Audio codecs

Opus, G.711 µ-law and G.711 A-law are enabled by default. To add G.722
wideband audio, enable it in **Settings → Advanced → Codecs** and move it below Opus.
G.722 uses 16 kHz audio with an 8 kHz RTP clock. Existing codec choices
stay in place after an upgrade. G.729 is also available on compatible routes.

## One-to-one video

Video is off by default. Turn on **Allow video calls** in **Settings → Calls & video** and use the video
button beside Call on the keypad or choose a video answer inside the app. Ordinary
answers keep the call audio-only. Both phones and any anchoring PBX relay
must agree on video. An audio-only answer keeps the voice call connected.

When the call connects, tap the video tile to open the controls. If you also have a desk phone, the device picker moves to the top of the dialer when video is available.

**Preview camera** opens a local preview after permission. Only **Share
video** sends camera frames. **Stop video**, dismissing the panel, hold
and leaving the foreground stop sharing. Returning to the call needs a
new Share action. Check the encryption label on the video panel.

AVFoundation and VideoToolbox handle H.264 constrained baseline at level 3.1. The camera targets 640 × 360 or 360 × 640 at up to 24 fps.
Build with [Aria Mobile Core](https://github.com/5060-Solutions/aria-mobile-core) and regenerate
bindings and native libraries together. For example, from this checkout
run `RUST_DIR=../aria-mobile-core AI=0 ./build-rust.sh debug`.

`CallVideoTests` exercises H.264 encode, transport format and decode in the simulator. Use an iPhone for capture and interruption checks.

## Requirements

- iOS 26.0+ (the deployment target in `project.yml`)
- Xcode 16+
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)
- Rust toolchain with iOS targets:
  ```bash
  rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
  ```

## Building

### 1. Build the Rust core

With `aria-mobile-core` checked out next to this repo (or point `RUST_DIR` at
another checkout, e.g. `RUST_DIR=../_wt-core-ios ./build-rust.sh`):

```bash
./build-rust.sh            # release; ./build-rust.sh debug for a debug core
AI=1 ./build-rust.sh       # also compile on-device transcription (device slice only)
```

This builds the static libraries, writes `AriaMobileCore.xcframework` at the
repo root and regenerates the UniFFI Swift bindings in `AriaSoftphone/Bridge/`.
The app links the real core; there is no stub bridge.

### 2. Generate the project and build

```bash
xcodegen generate
xcodebuild -project AriaSoftphone.xcodeproj -scheme AriaSoftphone \
  -destination 'platform=iOS Simulator,name=iPhone 17' build
xcodebuild -project AriaSoftphone.xcodeproj -scheme AriaSoftphone \
  -destination 'platform=iOS Simulator,name=iPhone 17' test
```

`project.yml` is the source of truth; regenerate after changing it. The
simulator slice is arm64 only.

### 3. Entitlements

The app requires:
- `aps-environment` -- set from `APS_ENVIRONMENT`: `development` for Debug, `production` for Release. It also covers the regular APNs token the app registers for text-message alerts (sent to the gateway as `alert_token`); PushKit stays the call path.
- Background modes: audio, bluetooth-central (the opt-in proximity scan), voip (VoIP pushes via PushKit need only the Push
  Notifications capability and the `voip` background mode; every push is
  reported to CallKit)

## Apple Watch

`AriaWatch` is a watchOS 26 app embedded in the iPhone app (it lands at
`Aria.app/Watch/AriaWatch.app`). It links `AriaKit` only: no engine, no
CallKit, no push. Set up from the iPhone (on its own by default, or from Settings), it shows voicemail, recent
calls, texts, internal chat and forwarding, and places calls on another of
your devices.
Its strings live in `AriaWatch/Resources/Localizable.xcstrings`; the watch
tests check that every string has de, es and fr translations and uses
American English.

```bash
xcodegen generate
xcodebuild -project AriaSoftphone.xcodeproj -scheme AriaWatch \
  -destination 'platform=watchOS Simulator,name=Aria Watch S11' \
  -derivedDataPath build/dd build
xcodebuild -project AriaSoftphone.xcodeproj -scheme AriaWatch \
  -destination 'platform=watchOS Simulator,name=Aria Watch S11' \
  -derivedDataPath build/dd test
```

Create the simulator once with `xcrun simctl create "Aria Watch S11"
com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-11-46mm
com.apple.CoreSimulator.SimRuntime.watchOS-27-2`.

Before a signed build or TestFlight upload, Josh has to create in the Apple
developer account: the App ID `com.solutions5060.aria.ios.watchkitapp`, the
widget App ID `com.solutions5060.aria.ios.watchkitapp.widgets` and the App
Group `group.com.solutions5060.aria.watch` (watch targets only), and the App
Store profiles `scripts/testflight-release.sh` exports the watch app and
widget with: "Aria iOS Watch App Store" and "Aria iOS Watch Widgets App Store"
(override with `ARIA_WATCH_PROFILE` and `ARIA_WATCH_WIDGET_PROFILE`), both with
the App Group. Without them the TestFlight export fails. The PBX also
has to accept the device platform `watchos`; until it does, watch registration
answers 400, which is recorded and is not a pairing failure.

The complication (`AriaWatchWidgets`, unread voicemail and missed calls) reads
the numbers the watch app stores in the App Group, so both watch App IDs need
the App Groups capability with `group.com.solutions5060.aria.watch` before a
signed build. The watch app asks the system for a background refresh every 30
minutes; watchOS decides when it actually runs, so the complication can lag.
Add the complication from the watch face editor (Aria, in the complication
list) to check it on a device; the simulator does not always offer it.

## Architecture

```
AriaSoftphone/
  App/
    AriaSoftphoneApp.swift    -- App entry, PushKit registration, session restore
    ContentView.swift          -- Setup flow and tabs (Dialer, Contacts, History, Voicemail, Messages, Settings)
    SipEngineManager.swift     -- Owns the Rust engine; restore, registration, event handler
  CallKit/
    CallManager.swift          -- CXProviderDelegate, call lifecycle, audio route
  Push/
    PushHandler.swift          -- PKPushRegistryDelegate, VoIP push processing
  Bridge/
    aria_mobile.swift          -- UniFFI-generated bindings (written by build-rust.sh)
  Services/
    AccountSettings.swift      -- Stored account and its defaults
    AccountSession.swift       -- PBX login, gateway registration, sign-out
    AudioBridge.swift          -- AVAudioEngine <-> core PCM, started by CallKit
    CallHistoryStore.swift     -- On-device call history
    VoicemailService.swift     -- Voicemail via the Aria PBX API
    MessagingService.swift     -- SMS/MMS inboxes, threads, live refresh (REST + WebSocket)
    PbxApiClient.swift         -- Aria PBX REST client
    KeychainStore.swift        -- Secrets
  Views/
    Dialer/ Call/ Contacts/ Voicemail/ Messages/ Settings/
AriaSoftphoneTests/            -- Unit tests
```

## Ecosystem

| Component | Repository |
|-----------|-----------|
| Desktop softphone | [aria](https://github.com/5060-Solutions/aria) |
| RTP media engine | [rtp-engine](https://github.com/5060-Solutions/rtp-engine) |
| Push gateway | [aria-push-gateway](https://github.com/5060-Solutions/aria-push-gateway) |
| Mobile core (Rust) | [aria-mobile-core](https://github.com/5060-Solutions/aria-mobile-core) |
| **iOS app** | **aria-ios** |
| Android app | [aria-android](https://github.com/5060-Solutions/aria-android) |

## License

Proprietary: free for personal and other non-commercial use; commercial use needs a license from 5060 Solutions ([sales@5060solutions.com](mailto:sales@5060solutions.com)). See [LICENSE](LICENSE).

## Uploading to TestFlight

Official TestFlight builds include AI Voice. On a trusted release machine,
set `ARIA_MOBILE_STORE_TOOLS` to the absolute path of the approved store
scripts directory. Use Python 3.12 or later and clean checkouts of the app,
core and store tooling. Local simulator builds and apps with their own bundle
identifiers can build independently.

```sh
scripts/testflight-release.sh --dry-run       # check the signing setup only
scripts/testflight-release.sh                 # prepare, archive and upload
scripts/testflight-release.sh --skip-core     # reuse a matching store project
```

The script builds an isolated store project. `--skip-core` checks the source
revisions and native library hashes before reusing it. Before Xcode uploads
the archive, the script checks the bundled models, native code, phone
settings and version numbers across the app, watch and extensions. Missing
components stop the upload.

Xcode signs the archive automatically. Export uses the Apple Distribution
certificate in the keychain and the four App Store provisioning profiles.
Put `ARIA_ASC_KEY_ID`, `ARIA_ASC_ISSUER_ID` and `ARIA_ASC_KEY` (the path to
the `.p8` file) in `~/.config/aria/app-store/api.env`. A `v1.2.0` or
`v1.2.0-beta.3` tag selects version 1.2.0. The build number uses the UTC
date and minute. Internal testers receive the build after Apple finishes
processing. App Review submission is a separate step.
