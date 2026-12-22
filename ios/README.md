# JIKA for iPhone and iPad

[日本語](README.ja.md) · [Repository overview](../README.md)

The iPhone and iPad app connects to your Macs and to Macs that invited you as a guest. It uses the Mac's terminal, screen, shared folder and `localhost`; it doesn't share the iPhone itself. This folder holds the iPhone and iPad screens, keyboards and dictation. Pairing, signaling, the WebRTC transport, the terminal view and the screen viewer are shared with the Mac app in [../shared/JIKA/](../shared/JIKA/).

This source is JIKA for iOS 1.4.0 (build 173). [App Store listing](https://apps.apple.com/app/id6839673618).

Scan the invitation to add a Mac. Check the server address and compare the verification codes on both devices. Once paired, touch and hold the Mac to connect via the exchange server. [Exchange server guide](https://jika.hideden.dev/en/docs/#exchange-server)

If a direct connection fails, a paired device can use the [TURN relay configured on the Mac](https://jika.hideden.dev/en/docs/#turn). No TURN credentials are entered on the iPhone or iPad. Open **Connection Details** to check the active path.

Choose **Settings → Connections → Connection Test → Run Test** to check your network, even before pairing. **Also check the router** is off by default. When enabled, it checks for replies from the router without opening ports or changing settings.

To send your iPhone or iPad microphone to the Mac you are viewing, first allow incoming microphones in JIKA on that Mac (macOS 14.2 or later). Turn on microphone sharing in the viewer, then select **JIKA Microphone** in the receiving Mac app.

If iOS ends JIKA while it's connected to a paired Mac, JIKA tries to reconnect to the same Mac the next time you open it. It returns to the terminal tab you had open. For screen sharing, it checks the Mac's current permissions before showing the screen again. See `ViewerResumeTarget` in [OutgoingConnections.swift](../shared/JIKA/OutgoingConnections.swift) and [JIKA/PhoneConnectionLifecycle.swift](JIKA/PhoneConnectionLifecycle.swift).

## Build

You need a Mac with Xcode and the iOS Simulator SDK (the release was built with Xcode 27.2). The app supports iOS and iPadOS 17 or later. From the repository root, this compiles the app for the simulator without signing:

```sh
xcodebuild -project ios/JIKA.xcodeproj -scheme JIKA -configuration Release \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath ./DerivedData/ios \
  CODE_SIGNING_ALLOWED=NO build
```

To run your own signed build on your iPhone or iPad, see [Install on your own devices](../README.md#install-on-your-own-devices).

## iOS permissions

| Permission | Used for | Code |
| --- | --- | --- |
| Local Network | Direct connections over Personal Hotspot or the same Wi-Fi and the optional router check in Connection Test | [HotspotSignaling.swift](../shared/JIKA/HotspotSignaling.swift), [NATGatewayCheck.swift](../shared/JIKA/NATGatewayCheck.swift) |
| Location (Precise) | Reading the Wi-Fi name for same-network connections. JIKA doesn't keep or send your location | [LANConnectionMonitor.swift](../shared/JIKA/LANConnectionMonitor.swift) |
| Camera | Scanning a pairing QR code | [QRScanner.swift](../shared/JIKA/QRScanner.swift) |
| Microphone | Sending your voice to the Mac you are viewing when you turn on microphone sharing | [ScreenMicrophoneCapture.swift](JIKA/ScreenMicrophoneCapture.swift) |
| Microphone and Speech Recognition | Dictating a draft on the device before inserting it | [JIKA/VoiceDraftEditor.swift](JIKA/VoiceDraftEditor.swift) |
| Face ID | App Lock | [JIKA/PhoneAppLock.swift](JIKA/PhoneAppLock.swift) |

The app also registers for remote notifications ([JIKA/JIKAApp.swift](JIKA/JIKAApp.swift)) so a Mac can send its Answer and pairing replies by push. Privacy details are in [JIKA/PrivacyInfo.xcprivacy](JIKA/PrivacyInfo.xcprivacy).

## Source map

| Area | Files in [JIKA/](JIKA/) |
| --- | --- |
| App, home screen, settings | `JIKAApp.swift`, `ContentView.swift`, `PhoneDeviceHome.swift`, `PhoneHomeHeader.swift`, `PhoneAboutSettings.swift` (Support, Debug Log, version) |
| Pairing and guest invitations | `PhonePushRegistration.swift`, `PhoneExchangeView.swift` |
| Pairing via the exchange server and reconnecting | [HandshakeRegistration.swift](../shared/JIKA/HandshakeRegistration.swift), [RecentConnectionRoutes.swift](../shared/JIKA/RecentConnectionRoutes.swift) |
| Leaving the foreground and reconnecting | `PhoneConnectionLifecycle.swift` |
| Terminal | `TerminalPage.swift`, `PhoneTerminalTabStrip.swift`, `TerminalKeyboardInsets.swift`, `TerminalKeyboardPreferences.swift`, `DockedKeyboardAvoidance.swift` |
| Keyboards and layouts | `SplitKeyboard.swift`, `SplitAccessoryBar.swift`, `KeyboardLayoutLibrary.swift`, `KeyboardLayoutLibraryView.swift`, `KeyboardLayoutSession.swift`, `KeyboardLayoutDisplay.swift`, `KeyboardDefinitionValidator.swift`, `KeyboardImportFailure.swift`. The keys themselves are web pages in [../shared/JIKA/TerminalAssets.bundle/](../shared/JIKA/TerminalAssets.bundle/) |
| Screen sharing | `GuestRemoteControls.swift`, `ScreenKeyboardInput.swift`, `ScreenRepeatKeyboard.swift`, `ScreenAccessoryInput.swift`, `ScreenSwipeMode.swift`, `ScreenThumbnailStore.swift`, `ScreenKeyboardIcon.swift` |
| Paste and text entry | `RemotePasteKey.swift`, `RemotePasteHistory.swift`, `PasteHistorySettings.swift`, `PasswordInputEditor.swift`, `BrowserKeyboardInput.swift` |
| Dictation | `VoiceDraftEditor.swift`, `VoiceDraftAnalyzer.swift`, `VoiceDraftKeyboard.swift`, `VoiceDraftLocalInput.swift`, `VoiceDraftReadyCue.swift`, `DraftPanelPlacement.swift` |
| Files | `PhoneFileBrowser.swift` |
| App Lock | `PhoneAppLock.swift`, `PhoneAppLockOverlay.swift` |

For connection problems, start with [Where connection code lives](../README.md#where-connection-code-lives) and [Reading a debug log](../README.md#reading-a-debug-log).

## Tests

Open `ios/JIKA.xcodeproj` in Xcode, choose the `JIKA` scheme and an iPhone simulator, then choose **Product → Test**. The tests are in [../shared/JIKATests/](../shared/JIKATests/).
