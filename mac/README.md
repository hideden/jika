# JIKA for macOS

[日本語](README.ja.md) · [Repository overview](../README.md)

The Mac app has two jobs. It shares this Mac with devices you allow: the terminal tabs open in JIKA, the screen, a shared folder and sites on `localhost`. It also connects to other Macs, the same way the iPhone app does. This folder holds the Mac-only code. Pairing, signaling and the WebRTC transport are shared with the iOS app in [../shared/JIKA/](../shared/JIKA/).

This source is JIKA for macOS 1.4.0 (build 158). [Mac download page](https://jika.hideden.dev/en/#download).

If a paired device cannot connect directly, open **Settings → Connections → TURN server** on the receiving Mac. See [Cloudflare and custom TURN setup](https://jika.hideden.dev/en/docs/#turn), [credential storage](JIKA/MacTURNConfiguration.swift) and [connection handling](JIKA/MacTURNHost.swift).

Create an invitation on the sharing Mac, then compare the verification codes before approving on both devices. Check the Mac’s listener in Settings → Connections after pairing. [Exchange server guide](https://jika.hideden.dev/en/docs/#exchange-server)

Choose **Settings → Connections → Connection Test → Run Test** to check your network, even before pairing. **Also check the router** is off by default. When enabled, it checks for replies from the router without opening ports or changing settings.

To send your Mac’s microphone while viewing another Mac, first allow incoming microphones in JIKA on the receiving Mac (macOS 14.2 or later). Turn on microphone sharing in the viewer, then select **JIKA Microphone** in the receiving app.

## Build

You need macOS 14 or later and Xcode (the release was built with Xcode 27.2). From the repository root, this compiles the app without signing:

```sh
xcodebuild -project mac/JIKA.xcodeproj -scheme JIKA -configuration Release \
  -destination 'platform=macOS' -derivedDataPath ./DerivedData/mac \
  CODE_SIGNING_ALLOWED=NO build
```

The app is built at `DerivedData/mac/Build/Products/Release/JIKA.app`. It embeds three helper programs, each its own target in the project:

| Program | Source | What it does |
| --- | --- | --- |
| `jika-shell` | [ShellHelper/main.c](ShellHelper/main.c) | Starts each shell and relays its PTY input and output |
| `jika` | [JikaCLI/main.swift](JikaCLI/main.swift) | The `jika send`, `open` and `browser` commands, which talk to the app over [CommandSocket.swift](CommandSocket.swift) |
| `jika-lid-power` | [LidPowerHelper/](LidPowerHelper/) | Privileged helper that keeps a MacBook awake with the lid closed ([LidPowerProtocol.swift](LidPowerProtocol.swift)) |

To run your own signed build on your Mac, see [Install on your own devices](../README.md#install-on-your-own-devices).

## macOS permissions

| Permission | Used for | Code |
| --- | --- | --- |
| Screen & System Audio Recording | Sharing the screen and its sound | [GuestScreenMedia.swift](../shared/JIKA/GuestScreenMedia.swift) |
| Microphone | Sending your Mac’s microphone to the Mac you are viewing when you turn on microphone sharing | [MacScreenMicrophoneCapture.swift](JIKA/MacScreenMicrophoneCapture.swift) |
| Accessibility | Screen Sharing Control (clicks and keys from another device), and sending system shortcuts such as ⌘Tab to a Mac you are using | [JIKA/GuestScreenInput.swift](JIKA/GuestScreenInput.swift) |
| Login Items (background) | The lid-closed helper; an administrator allows it once | [JIKA/MacLidPowerClient.swift](JIKA/MacLidPowerClient.swift) |
| Notifications | Connection requests from devices | [JIKA/JIKAApp.swift](JIKA/JIKAApp.swift), [JIKA/MacConnectionNotification.swift](JIKA/MacConnectionNotification.swift) |
| Local Network, Location | Direct connections over Personal Hotspot or the same Wi-Fi and the optional router check in Connection Test. Location is only for reading the Wi-Fi name | [LANConnectionMonitor.swift](../shared/JIKA/LANConnectionMonitor.swift), [HotspotSignaling.swift](../shared/JIKA/HotspotSignaling.swift), [NATGatewayCheck.swift](../shared/JIKA/NATGatewayCheck.swift) |
| Camera | Scanning a pairing QR code | [QRScanner.swift](../shared/JIKA/QRScanner.swift) |

Every newly paired device and every guest starts with all features off. The Mac owner chooses what each device may use under **Share This Mac → Permissions**. These grants are enforced in [SessionModel.swift](../shared/JIKA/SessionModel.swift) and [JIKA/MacGuestReception.swift](JIKA/MacGuestReception.swift).

## Source map

| Area | Files in [JIKA/](JIKA/) |
| --- | --- |
| App, windows, menu bar, settings | `JIKAApp.swift` (launch, notifications, incoming push offers), `ContentView.swift`, `MacDashboard.swift`, `MacHomeSidebar.swift`, `MenuBarIcon.swift`, `MacApplicationMenu.swift`, `MacPreferencesView.swift` |
| Devices that use this Mac: pairing, requests, permissions | `MacReceiveTab.swift`, `MacConnections.swift`, `MacConnectionNotification.swift`, `MacDeviceRegistrationSheet.swift`, `MacGuestReception.swift`, `ManualGuestHostSteps.swift` |
| Exchange server listener | `MacSignalListener.swift`, `MacSignalingService.swift`, `SignalHostSettings.swift` |
| Sharing terminals | `ShellHost.swift`, `LocalTerminalSession.swift`, `TerminalWorkspace.swift`, `TerminalGridWindowGeometry.swift`, `MacTerminalFindBar.swift` |
| Sharing the screen | `ScreenHostControls.swift`, `GuestScreenInput.swift`, `MacScreenAudioPreference.swift`, `MacScreenClipboard.swift`, `GuestDisplayWake.swift`, `MacDisplayAwakeController.swift` |
| Sharing files and the browser | `MacFileTransferHost.swift`, `MacSharedFolderControls.swift`, `MacFileReturns.swift`, `MacGatekeeper.swift`, `MacBrowserPermissions.swift` |
| Using another Mac from this one | `MacConnectTab.swift`, `MacOutgoingDeviceList.swift`, `MacPeerToolTab.swift`, `MacConnectedDeviceBadge.swift`, `MacRemoteControlSurface.swift`, `MacScreenEventCapture.swift`, `MacVirtualTrackpad.swift`, `MacScreenShortcutPreferences.swift`, `MacScreenShortcutSettings.swift`, `MacFileBrowser.swift`, `MacBrowserChrome.swift` |
| `jika` command and AI integration (MCP) | `MacMCPService.swift`, `MCPClient.swift`, `MCPSocket.swift`, `MCPTool.swift`, `MCPCommonOperations.swift`, `MCPSettings.swift`, `CommandApproval.swift`, `TrustedTerminals.swift` |
| Lid closed | `MacClosedLidSession.swift`, `MacLidPowerClient.swift` |
| Other | `LANGatewayNeighbors.swift` (finding the router for same-network connections), `MacOpenSourceLicenses.swift` |

For connection problems, start with [Where connection code lives](../README.md#where-connection-code-lives) and [Reading a debug log](../README.md#reading-a-debug-log).

## Tests

Open `mac/JIKA.xcodeproj` in Xcode and choose **Product → Test** with the `JIKA` scheme. This runs the shared tests in [../shared/JIKATests/](../shared/JIKATests/) and the Mac-only tests in [JIKATests/](JIKATests/).

The helpers have their own tests. Run them from the repository root:

```sh
# The shell helper, after the Release build above
python3 mac/ShellHelperTests/test_helper.py \
  ./DerivedData/mac/Build/Products/Release/JIKA.app/Contents/MacOS/jika-shell

# The lid-closed policy, against a fake pmset (no administrator rights needed)
python3 mac/ShellHelperTests/test_closed_lid.py
```

[Tools/TrackpadProbe/](Tools/TrackpadProbe/) is a development tool for the virtual trackpad and isn't part of the app.
