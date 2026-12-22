# JIKA for iPhone・iPad

[English](README.md) · [リポジトリの概要](../README.ja.md)

iPhone・iPad 版は、自分の Mac や、ゲストとして招待された Mac に接続するアプリです。Mac のターミナル、画面、共有フォルダ、`localhost` を使います。iPhone 自身を共有する機能はありません。このフォルダには、iPhone・iPad の画面、キーボード、音声入力のコードがあります。端末の登録、接続情報の交換、WebRTC の通信、ターミナルの表示、画面共有のビューアは Mac 版と共通で、[../shared/JIKA/](../shared/JIKA/) にあります。

このソースは iOS 版 1.4.0（ビルド 173）です。[App Store の製品ページ](https://apps.apple.com/app/id6839673618)

「新しいMacに接続」で招待を読み取り、接続先と照合コードを両方で確かめます。登録後は接続先を長押しすると「交換サーバーで接続」を選べます。 [交換サーバーの使い方](https://jika.hideden.dev/docs/#exchange-server)

直結できない場合は、登録済みの Mac に設定した [TURN サーバー](https://jika.hideden.dev/docs/#turn) を使えます。iPhone・iPad に認証情報を入力する必要はありません。「接続の詳細」で実際の経路を確認できます。

**設定 → 接続設定 → 接続診断** で「診断を開始」を選ぶと、端末を登録する前でも回線を調べられます。「ルーターの機能も確認」は初期設定でオフです。オンにするとルーターの応答を確認します。ポートの開放や設定変更は行いません。

iPhone や iPad のマイク音声を送るには、接続先の Mac（macOS 14.2 以降）の JIKA で「画面共有中に相手のマイクを受け取る」を許可します。手元の共有画面でマイクをオンにして、Mac のアプリで入力に「JIKA Microphone」を選びます。

登録済みの Mac に接続している間に iOS が JIKA を終了した場合、次に開くと同じ Mac への再接続を試みます。ターミナルでは開いていたタブに戻ります。画面共有では、Mac 側の現在のアクセス許可を確かめてから画面を再び表示します。[OutgoingConnections.swift](../shared/JIKA/OutgoingConnections.swift) の `ViewerResumeTarget` と [JIKA/PhoneConnectionLifecycle.swift](JIKA/PhoneConnectionLifecycle.swift) を参照してください。

## ビルド

Xcode と iOS Simulator SDK を入れた Mac が必要です（配布版は Xcode 27.2 でビルドしています）。対応 OS は iOS・iPadOS 17 以降です。リポジトリのルートで次を実行すると、シミュレータ向けに署名せずにコンパイルできます。

```sh
xcodebuild -project ios/JIKA.xcodeproj -scheme JIKA -configuration Release \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath ./DerivedData/ios \
  CODE_SIGNING_ALLOWED=NO build
```

自分で署名して手元の iPhone・iPad で動かすには、[自分の端末にインストールする](../README.ja.md#自分の端末にインストールする)を参照してください。

## iOS の許可

| 許可 | 使う機能 | コード |
| --- | --- | --- |
| ローカルネットワーク | テザリング・同じ Wi-Fi での直結と、接続診断での任意のルーター確認 | [HotspotSignaling.swift](../shared/JIKA/HotspotSignaling.swift)、[NATGatewayCheck.swift](../shared/JIKA/NATGatewayCheck.swift) |
| 位置情報（正確な位置情報） | 同じネットワークでの直結に使う Wi-Fi 名の読み取り。位置情報を保存・送信することはありません | [LANConnectionMonitor.swift](../shared/JIKA/LANConnectionMonitor.swift) |
| カメラ | 登録用 QR コードの読み取り | [QRScanner.swift](../shared/JIKA/QRScanner.swift) |
| マイク | 共有画面でマイクをオンにしたとき、iPhone や iPad の音声を接続先の Mac に送信 | [ScreenMicrophoneCapture.swift](JIKA/ScreenMicrophoneCapture.swift) |
| マイク、音声認識 | 端末上で音声を下書きにしてから入力する機能 | [JIKA/VoiceDraftEditor.swift](JIKA/VoiceDraftEditor.swift) |
| Face ID | アプリのロック | [JIKA/PhoneAppLock.swift](JIKA/PhoneAppLock.swift) |

Mac が Answer や登録の返信をプッシュ通知で返せるように、リモート通知も登録します（[JIKA/JIKAApp.swift](JIKA/JIKAApp.swift)）。プライバシーの申告は [JIKA/PrivacyInfo.xcprivacy](JIKA/PrivacyInfo.xcprivacy) にあります。

## ソースの構成

| 分野 | [JIKA/](JIKA/) 内のファイル |
| --- | --- |
| アプリ、ホーム画面、設定 | `JIKAApp.swift`、`ContentView.swift`、`PhoneDeviceHome.swift`、`PhoneHomeHeader.swift`、`PhoneAboutSettings.swift`（サポート、デバッグログ、バージョン） |
| 端末の登録とゲスト招待 | `PhonePushRegistration.swift`、`PhoneExchangeView.swift` |
| 交換サーバーでの登録と再接続 | [HandshakeRegistration.swift](../shared/JIKA/HandshakeRegistration.swift), [RecentConnectionRoutes.swift](../shared/JIKA/RecentConnectionRoutes.swift) |
| バックグラウンドへの移行と再接続 | `PhoneConnectionLifecycle.swift` |
| ターミナル | `TerminalPage.swift`、`PhoneTerminalTabStrip.swift`、`TerminalKeyboardInsets.swift`、`TerminalKeyboardPreferences.swift`、`DockedKeyboardAvoidance.swift` |
| キーボードとレイアウト | `SplitKeyboard.swift`、`SplitAccessoryBar.swift`、`KeyboardLayoutLibrary.swift`、`KeyboardLayoutLibraryView.swift`、`KeyboardLayoutSession.swift`、`KeyboardLayoutDisplay.swift`、`KeyboardDefinitionValidator.swift`、`KeyboardImportFailure.swift`。キー自体は [../shared/JIKA/TerminalAssets.bundle/](../shared/JIKA/TerminalAssets.bundle/) の Web ページです |
| 画面共有 | `GuestRemoteControls.swift`、`ScreenKeyboardInput.swift`、`ScreenRepeatKeyboard.swift`、`ScreenAccessoryInput.swift`、`ScreenSwipeMode.swift`、`ScreenThumbnailStore.swift`、`ScreenKeyboardIcon.swift` |
| ペーストと文字入力 | `RemotePasteKey.swift`、`RemotePasteHistory.swift`、`PasteHistorySettings.swift`、`PasswordInputEditor.swift`、`BrowserKeyboardInput.swift` |
| 音声入力 | `VoiceDraftEditor.swift`、`VoiceDraftAnalyzer.swift`、`VoiceDraftKeyboard.swift`、`VoiceDraftLocalInput.swift`、`VoiceDraftReadyCue.swift`、`DraftPanelPlacement.swift` |
| ファイル | `PhoneFileBrowser.swift` |
| アプリのロック | `PhoneAppLock.swift`、`PhoneAppLockOverlay.swift` |

接続できない原因を調べるときは、[接続まわりのコード](../README.ja.md#接続まわりのコード)と[デバッグログの読み方](../README.ja.md#デバッグログの読み方)から始めてください。

## テスト

Xcode で `ios/JIKA.xcodeproj` を開き、スキーム `JIKA` と iPhone シミュレータを選んで **Product → Test** を実行します。テストは [../shared/JIKATests/](../shared/JIKATests/) にあります。
