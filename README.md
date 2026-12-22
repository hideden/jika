# JIKA

[日本語](README.ja.md)

JIKA lets you use your Mac from your iPhone, iPad or another Mac. Open the terminal tabs running in JIKA on your Mac, see and control the Mac's screen, move files to and from a shared folder, and open sites on the Mac's `localhost`. Devices sign and encrypt connection details. They normally connect directly over WebRTC. If a direct connection fails, they can use a TURN relay you configure. Session content is encrypted end to end on either path.

**Website, downloads and docs: [jika.hideden.dev](https://jika.hideden.dev/en/)**

- iPhone and iPad (iOS 17 or later): [App Store](https://apps.apple.com/app/id6839673618)
- Mac (macOS 14 or later): [Download from the website](https://jika.hideden.dev/en/#download) (signed with Developer ID and notarized)
- How to use JIKA: [User guide](https://jika.hideden.dev/en/docs/), including [Troubleshooting](https://jika.hideden.dev/en/docs/#troubleshooting)
- Questions and bug reports: [GitHub Issues](https://github.com/hideden/jika/issues) or [Discord](https://discord.gg/way3w8HHer)

This repository holds the source of JIKA 1.4.0 (macOS build 158 and iOS build 173), the [exchange server](jika-signaling/), the Cloudflare Worker that relays push notifications, and the website.

JIKA 1.4.0 adds [optional TURN support](https://jika.hideden.dev/en/docs/#turn) for paired devices. Update both apps, then open **Settings → Connections → TURN server** on the receiving Mac. Use Cloudflare Realtime or a custom server such as coturn. TURN is off by default. JIKA does not operate a TURN server. Your provider may charge for relayed traffic.

With the exchange server enabled in Settings → Connections on both devices, you can pair by QR code or invitation code without iCloud or push notifications. Check that every group of the verification code matches on both devices. The server delivers encrypted pairing and connection details. Terminal and screen content never passes through the exchange server. Paired devices can also exchange connection details through iCloud or push notifications. JIKA prefers iCloud when both are available. [Exchange server guide](https://jika.hideden.dev/en/docs/#exchange-server) · [Privacy policy](https://jika.hideden.dev/en/privacy/#signal)

If you can’t connect, choose **Settings → Connections → Connection Test → Run Test** on each device. The STUN servers used for the test see your public IP address and port. [Compare the two test codes](https://jika.hideden.dev/en/docs/#connection-test) to see which network to check and what to try next. The comparison runs on your device.

## Build it yourself

You need a Mac with Xcode. These builds were made with Xcode 27.2. The apps target macOS 14 and iOS/iPadOS 17 or later.

### Check that it compiles

Run these from the repository root. They need no Apple Developer account.

```sh
xcodebuild -project mac/JIKA.xcodeproj -scheme JIKA -configuration Release \
  -destination 'platform=macOS' -derivedDataPath ./DerivedData/mac \
  CODE_SIGNING_ALLOWED=NO build

xcodebuild -project ios/JIKA.xcodeproj -scheme JIKA -configuration Release \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath ./DerivedData/ios \
  CODE_SIGNING_ALLOWED=NO build
```

### Install on your own devices

1. Change the bundle IDs to ones your team can register: `PRODUCT_BUNDLE_IDENTIFIER` (both lines) in [mac/Configuration/App.xcconfig](mac/Configuration/App.xcconfig) and [ios/Configuration/App.xcconfig](ios/Configuration/App.xcconfig), and the iCloud container in [shared/Configuration/CloudKit.xcconfig](shared/Configuration/CloudKit.xcconfig).
2. Open `mac/JIKA.xcodeproj` or `ios/JIKA.xcodeproj` in Xcode, and under **Signing & Capabilities** choose your team.
3. Choose the `JIKA` scheme and your Mac or your connected iPhone/iPad, then choose **Product → Run**.

You can pair and connect a build you sign yourself using [your own exchange server](jika-signaling/). The official push gateway delivers only to the official bundle IDs. For push notifications, deploy your own gateway from [worker/](worker/) and change the gateway URLs and topics in [APNSGateway.swift](shared/JIKA/APNSGateway.swift) and [worker/src/index.js](worker/src/index.js). The helper that keeps a MacBook awake with the lid closed accepts only the official signing team ([MacLidPowerClient.swift](mac/JIKA/MacLidPowerClient.swift)).

### Run the tests

- Apps: open each project in Xcode and choose **Product → Test** with the `JIKA` scheme (an iPhone simulator for iOS). Shared tests are in [shared/JIKATests/](shared/JIKATests/), Mac-only tests in [mac/JIKATests/](mac/JIKATests/).
- Shell helper, after the Release build above: `python3 mac/ShellHelperTests/test_helper.py ./DerivedData/mac/Build/Products/Release/JIKA.app/Contents/MacOS/jika-shell`
- Test the exchange server with Node.js 24 or later using `cd jika-signaling && npm ci && npm test && npm run check`.
- Push gateway (Node.js 22.12 or later): `cd worker && npm ci && npm test && npm run check`

## Repository map

This section is written so that people and AI agents can find their way around. For example, you can give an agent a request like this:

> Using the source at github.com/hideden/jika and my debuglog.txt, find out why my iPhone can't connect to my Mac.

| Path | Contents |
| --- | --- |
| [shared/JIKA/](shared/JIKA/) | Code built into both apps: pairing, signaling, the WebRTC transport, terminal, screen sharing, file transfer, browser, settings, debug log, strings (`Localizable.xcstrings`, English and Japanese) |
| [shared/JIKA/transport.html](shared/JIKA/transport.html) | The WebRTC side: `RTCPeerConnection`, ICE, data channels. It runs in a hidden WebKit view and talks to [Transport.swift](shared/JIKA/Transport.swift) |
| [shared/JIKA/TerminalAssets.bundle/](shared/JIKA/TerminalAssets.bundle/) | xterm.js and its add-ons (with licenses), the terminal page, and the on-screen keyboard |
| [shared/JIKATests/](shared/JIKATests/) | XCTests for both apps. Read them for the expected behavior of pairing, signaling, Connection Test and the debug log |
| [mac/JIKA/](mac/JIKA/) | Mac app: hosting terminals and the screen for other devices, permissions, menu bar, settings, AI integration (MCP) and approvals for the `jika` command |
| [mac/ShellHelper/](mac/ShellHelper/) | `jika-shell`, the C helper that starts shells and relays PTY input and output |
| [mac/JikaCLI/](mac/JikaCLI/), [mac/CommandSocket.swift](mac/CommandSocket.swift), [mac/CommandChannel/](mac/CommandChannel/) | The `jika` command (`jika send`, `open`, `browser`) and its socket to the Mac app |
| [mac/LidPowerHelper/](mac/LidPowerHelper/), [mac/LidPowerProtocol.swift](mac/LidPowerProtocol.swift) | Privileged helper that keeps a MacBook awake with the lid closed |
| [mac/JIKATests/](mac/JIKATests/), [mac/ShellHelperTests/](mac/ShellHelperTests/) | Mac-only tests |
| [mac/Tools/TrackpadProbe/](mac/Tools/TrackpadProbe/) | Development tool for trackpad input; not part of the app |
| [ios/JIKA/](ios/JIKA/) | iPhone and iPad app: home screen, terminal page, keyboards, dictation, app lock, background reconnection |
| `*/Configuration/` | Build settings, bundle IDs, entitlements and `Info.plist` for each app |
| [jika-signaling/](jika-signaling/) | MIT-licensed exchange server for [Cloudflare Workers](jika-signaling/CLOUDFLARE.md) or Node.js. See the [message flow](jika-signaling/FLOW.md) and [protocol](jika-signaling/PROTOCOL.md). |
| [worker/](worker/) | Cloudflare Worker that checks signed requests and forwards them to Apple Push Notification service (APNs). It doesn't store connections |
| [website/](website/) | Source of [jika.hideden.dev](https://jika.hideden.dev/en/) and how it's published |

### Where connection code lives

Devices exchange an Offer and an Answer using one of [six connection methods](shared/JIKA/ConnectionRoute.swift). WebRTC then chooses a path. After a successful exchange via an exchange server, iCloud or push notifications, a failed direct connection can fall back to TURN if the receiving Mac has enabled it.

| Step or method | Files |
| --- | --- |
| Choosing a method, retries, falling back from direct to the exchange server, push or iCloud (viewer side) | [OutgoingConnections.swift](shared/JIKA/OutgoingConnections.swift), [OutgoingDeviceState.swift](shared/JIKA/OutgoingDeviceState.swift), [mac/JIKA/MacConnectTab.swift](mac/JIKA/MacConnectTab.swift), [RecentConnectionRoutes.swift](shared/JIKA/RecentConnectionRoutes.swift) |
| One connection from Offer to Answer to session, on both sides | [SessionModel.swift](shared/JIKA/SessionModel.swift) |
| Pairing and device keys (QR code, invitation code) | [KeyExchangeBridge.swift](shared/JIKA/KeyExchangeBridge.swift), [PairingIdentity.swift](shared/JIKA/PairingIdentity.swift), [ProtectedTrustStore.swift](shared/JIKA/ProtectedTrustStore.swift), `SignalQR*.swift` |
| Invitations and verification via the exchange server | [HandshakeInvite.swift](shared/JIKA/HandshakeInvite.swift), [HandshakeRegistration.swift](shared/JIKA/HandshakeRegistration.swift), [HandshakeSettings.swift](shared/JIKA/HandshakeSettings.swift) |
| Server selection, socket and Mac listener | [SignalingSettings.swift](shared/JIKA/SignalingSettings.swift), [SignalingServer.swift](shared/JIKA/SignalingServer.swift), [SignalSocket.swift](shared/JIKA/SignalSocket.swift), [MacSignalListener.swift](mac/JIKA/MacSignalListener.swift), [MacSignalingService.swift](mac/JIKA/MacSignalingService.swift) |
| Push notifications (paired devices) | [APNSGateway.swift](shared/JIKA/APNSGateway.swift), [PushEnvironment.swift](shared/JIKA/PushEnvironment.swift), [PushProgress.swift](shared/JIKA/PushProgress.swift), [mac/JIKA/MacConnectionNotification.swift](mac/JIKA/MacConnectionNotification.swift), [worker/src/](worker/src/) |
| iCloud (devices on the same Apple Account) | [CloudSignalStore.swift](shared/JIKA/CloudSignalStore.swift), [PersonalDeviceDirectory.swift](shared/JIKA/PersonalDeviceDirectory.swift), [PersonalDiscovery.swift](shared/JIKA/PersonalDiscovery.swift), [PrivateCloudKit.swift](shared/JIKA/PrivateCloudKit.swift) |
| Personal Hotspot and same Wi-Fi (Bonjour, no internet needed) | [HotspotSignaling.swift](shared/JIKA/HotspotSignaling.swift), [LANConnectionRules.swift](shared/JIKA/LANConnectionRules.swift), [LANConnectionMonitor.swift](shared/JIKA/LANConnectionMonitor.swift), [LANInterfaceAddresses.swift](shared/JIKA/LANInterfaceAddresses.swift), [HotspotICEAddresses.swift](shared/JIKA/HotspotICEAddresses.swift), [LocalICEPortProof.swift](shared/JIKA/LocalICEPortProof.swift) |
| Guest invitations (a Mac shared with someone else) | [GuestIdentity.swift](shared/JIKA/GuestIdentity.swift), [GuestConnectionModel.swift](shared/JIKA/GuestConnectionModel.swift), [OutgoingGuests.swift](shared/JIKA/OutgoingGuests.swift), [mac/JIKA/MacGuestReception.swift](mac/JIKA/MacGuestReception.swift) |
| Offer and Answer contents | [RegisteredSignalDescription.swift](shared/JIKA/RegisteredSignalDescription.swift), [JIKAProtocolSDP.swift](shared/JIKA/JIKAProtocolSDP.swift), [JIKAProtocolVersion.swift](shared/JIKA/JIKAProtocolVersion.swift), [SignalCompression.swift](shared/JIKA/SignalCompression.swift) |
| WebRTC, ICE and STUN | [transport.html](shared/JIKA/transport.html), [Transport.swift](shared/JIKA/Transport.swift), [STUNPortObservation.swift](shared/JIKA/STUNPortObservation.swift), [ConnectionStatistics.swift](shared/JIKA/ConnectionStatistics.swift) |
| TURN settings, credentials and fallback | [MacTURNSettings.swift](mac/JIKA/MacTURNSettings.swift) · [MacTURNConfiguration.swift](mac/JIKA/MacTURNConfiguration.swift) · [MacTURNHost.swift](mac/JIKA/MacTURNHost.swift) · [TURNRelay.swift](shared/JIKA/TURNRelay.swift) |
| Connection Test and test code comparison | [NATProbe.swift](shared/JIKA/NATProbe.swift), [STUNBehaviorTest.swift](shared/JIKA/STUNBehaviorTest.swift), [NATGatewayCheck.swift](shared/JIKA/NATGatewayCheck.swift), [NATDiagnosis.swift](shared/JIKA/NATDiagnosis.swift), [nat-check.html](shared/JIKA/nat-check.html) |
| Opening a port on the home router (PCP, NAT-PMP, UPnP) | [GatewayPortMapping.swift](shared/JIKA/GatewayPortMapping.swift), [GatewayDatagramMapper.swift](shared/JIKA/GatewayDatagramMapper.swift), [UPnPPortMapper.swift](shared/JIKA/UPnPPortMapper.swift) |

After a connection opens: terminal ([RemoteTerminalAttachment.swift](shared/JIKA/RemoteTerminalAttachment.swift), [mac/JIKA/ShellHost.swift](mac/JIKA/ShellHost.swift)), screen ([GuestScreenMedia.swift](shared/JIKA/GuestScreenMedia.swift), [mac/JIKA/GuestScreenInput.swift](mac/JIKA/GuestScreenInput.swift)), files ([FileTransferSession.swift](shared/JIKA/FileTransferSession.swift), [mac/JIKA/MacFileTransferHost.swift](mac/JIKA/MacFileTransferHost.swift)), browser (`Browser*.swift`).

### Reading a debug log

Users save the log from **Settings → Support → Debug Log** on iPhone and iPad, or **Settings → Debug Log** on the Mac. The file is named `JIKA-debug-<date>.txt`. JIKA keeps the newest entries in memory, up to 1,000 entries or 8 MB, and clears them when it quits. It's written by `DebugLogStore` in [GuestDiagnostics.swift](shared/JIKA/GuestDiagnostics.swift).

- The first lines give the app version and build, the OS, and when the log was saved. After that, each line is a timestamp in the device’s local time with its UTC offset, an event name and `key=value` fields. Lines indented by two spaces are details: SDP, ICE candidates, WebRTC statistics as JSON.
- A connection involves two devices. A log from each side shows much more than one. `session=<UUID>` is the same on both sides for one attempt. `connection=<id>` groups the `ice.*` lines of one WebRTC connection on one device.
- To find the code that writes an event, search the source for the event name, for example `push.offer.send` or `"ice.failure"`.

Before sharing a log, redact private details such as IP addresses and identifiers. Keep invitation codes, access passes and private keys out of reports.

| Event prefix | What it records | Written in |
| --- | --- | --- |
| `app.launch` | App start | `ios/JIKA/JIKAApp.swift`, `mac/JIKA/JIKAApp.swift` |
| `push.registration`, `push.gateway`, `push.offer`, `push.answer`, `push.enrollment`, `push.notification.received` | Push token, requests to the gateway with their HTTP status, Offer and Answer delivery, pairing | `SessionModel.swift`, `APNSGateway.swift`, `PushProgress.swift`, `GuestDiagnostics.swift` |
| `icloud.offer`, `icloud.answer`, `icloud.share` | iCloud signaling and the device list | `SessionModel.swift`, `CloudSignalStore.swift`, `PersonalDeviceDirectory.swift` |
| `connection.signal.no-receipt` | Fallback to push or iCloud when neither a receipt nor a response arrived over the exchange server | `OutgoingConnections.swift` |
| `direct.attempt`, `direct.skipped`, `direct.fallback`, `direct.lookup`, `direct.listener`, `direct.ice` | Personal Hotspot and same Wi-Fi: whether the network qualified, Bonjour lookup, fallback to the exchange server, push or iCloud | `OutgoingConnections.swift`, `HotspotSignaling.swift`, `Transport.swift` |
| `connection.signal`, `connection.action.failed`, `connection.guest`, `connection.web-content.terminated` | Offer/Answer prepared, the phase where a connection failed, the WebKit process stopping | `SessionModel.swift`, `GuestConnectionModel.swift`, `Transport.swift` |
| `ice.*` (`ice.network`, `ice.state`, `ice.selected`, `ice.stats`, `ice.failure`, `ice.timeout`, …) | WebRTC: local addresses, ICE and connection states, the selected candidate pair, why it failed | `transport.html`, `Transport.swift` |
| `connection.turn.retry`, `connection.turn.failed` | Retrying with TURN and errors preparing a relay connection | `SessionModel.swift` |
| `gateway.mapping`, `ice.gateway` | Port mapping on the router | `GatewayPortMapping.swift`, `transport.html` |
| `viewer.*`, `host.*` | Terminal, screen and input after connecting (viewer = the device in use, host = the Mac being used) | `GuestConnectionModel.swift`, `ScreenStreamView.swift`, `mac/JIKA/GuestScreenInput.swift` |

If you see `ice.failure` or `ice.timeout`, first check whether the receiving Mac replied. If it did and the direct connection failed, check the [TURN settings and connection path](https://jika.hideden.dev/en/docs/#turn). For problems with pairing or getting a reply, see [Troubleshooting](https://jika.hideden.dev/en/docs/#troubleshooting).

The log has IP addresses and other connection details. Don't post it publicly without checking it first.
