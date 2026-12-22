# JIKA for macOS

[English](README.md) · [リポジトリの概要](../README.ja.md)

Mac 版には2つの役割があります。1つは、許可した端末にこの Mac を使わせることです。JIKA で開いているターミナルのタブ、画面、共有フォルダ、`localhost` のサイトを提供します。もう1つは、iPhone 版と同じように別の Mac に接続することです。このフォルダには Mac 専用のコードがあります。端末の登録、接続情報の交換、WebRTC の通信は iOS 版と共通で、[../shared/JIKA/](../shared/JIKA/) にあります。

このソースは macOS 版 1.4.0（ビルド 158）です。[Mac 版のダウンロードページ](https://jika.hideden.dev/#download)

登録済みの端末から直結できない場合は、接続先の Mac で「設定」→「接続設定」→「TURN サーバー」を開きます。[Cloudflare またはカスタムサーバーの設定手順](https://jika.hideden.dev/docs/#turn)を参照してください。設定と認証情報の管理は [MacTURNConfiguration.swift](JIKA/MacTURNConfiguration.swift)、接続時の処理は [MacTURNHost.swift](JIKA/MacTURNHost.swift) にあります。

「このMacを共有 → 新しい端末を追加」で招待を発行し、両方で照合コードを確かめてから承認します。登録後は「設定 → 接続設定 → このMacの待ち受け」で交換サーバーの状態を確認できます。 [交換サーバーの使い方](https://jika.hideden.dev/docs/#exchange-server)

**設定 → 接続設定 → 接続診断** で「診断を開始」を選ぶと、端末を登録する前でも回線を調べられます。「ルーターの機能も確認」は初期設定でオフです。オンにするとルーターの応答を確認します。ポートの開放や設定変更は行いません。

手元の Mac のマイク音声を送るには、接続先の Mac（macOS 14.2 以降）の JIKA で「画面共有中に相手のマイクを受け取る」を許可します。手元の共有画面でマイクをオンにして、接続先のアプリで入力に「JIKA Microphone」を選びます。

## ビルド

macOS 14 以降と Xcode が必要です（配布版は Xcode 27.2 でビルドしています）。リポジトリのルートで次を実行すると、署名せずにコンパイルできます。

```sh
xcodebuild -project mac/JIKA.xcodeproj -scheme JIKA -configuration Release \
  -destination 'platform=macOS' -derivedDataPath ./DerivedData/mac \
  CODE_SIGNING_ALLOWED=NO build
```

アプリは `DerivedData/mac/Build/Products/Release/JIKA.app` にできます。中には3つのヘルパーを組み込みます。それぞれプロジェクト内の別ターゲットです。

| プログラム | ソース | 役割 |
| --- | --- | --- |
| `jika-shell` | [ShellHelper/main.c](ShellHelper/main.c) | シェルを起動し、PTY の入出力を受け渡す |
| `jika` | [JikaCLI/main.swift](JikaCLI/main.swift) | `jika send`・`open`・`browser` コマンド。[CommandSocket.swift](CommandSocket.swift) でアプリとやり取りする |
| `jika-lid-power` | [LidPowerHelper/](LidPowerHelper/) | MacBook のふたを閉じてもスリープさせない特権ヘルパー（[LidPowerProtocol.swift](LidPowerProtocol.swift)） |

自分で署名して手元の Mac で動かすには、[自分の端末にインストールする](../README.ja.md#自分の端末にインストールする)を参照してください。

## macOS の許可

| 許可 | 使う機能 | コード |
| --- | --- | --- |
| 画面収録とシステムオーディオ録音 | 画面と音声の共有 | [GuestScreenMedia.swift](../shared/JIKA/GuestScreenMedia.swift) |
| マイク | 共有画面でマイクをオンにしたとき、手元の Mac の音声を接続先の Mac に送信 | [MacScreenMicrophoneCapture.swift](JIKA/MacScreenMicrophoneCapture.swift) |
| アクセシビリティ | 画面共有の「操作」（ほかの端末からのクリックやキー入力）、操作先の Mac に ⌘Tab などのシステムショートカットを送ること | [JIKA/GuestScreenInput.swift](JIKA/GuestScreenInput.swift) |
| ログイン項目（バックグラウンド実行） | ふたを閉じても使うためのヘルパー。初回に管理者が許可します | [JIKA/MacLidPowerClient.swift](JIKA/MacLidPowerClient.swift) |
| 通知 | 端末からの接続要求 | [JIKA/JIKAApp.swift](JIKA/JIKAApp.swift)、[JIKA/MacConnectionNotification.swift](JIKA/MacConnectionNotification.swift) |
| ローカルネットワーク、位置情報 | テザリング・同じ Wi-Fi での直結と、接続診断での任意のルーター確認。位置情報は Wi-Fi 名を読むためだけに使います | [LANConnectionMonitor.swift](../shared/JIKA/LANConnectionMonitor.swift)、[HotspotSignaling.swift](../shared/JIKA/HotspotSignaling.swift)、[NATGatewayCheck.swift](../shared/JIKA/NATGatewayCheck.swift) |
| カメラ | 登録用 QR コードの読み取り | [QRScanner.swift](../shared/JIKA/QRScanner.swift) |

新しく登録した端末もゲストも、最初はすべての機能がオフです。Mac の持ち主が「このMacを共有」→「アクセス許可」で、端末ごとに使わせる機能を選びます。許可の判定は [SessionModel.swift](../shared/JIKA/SessionModel.swift) と [JIKA/MacGuestReception.swift](JIKA/MacGuestReception.swift) にあります。

## ソースの構成

| 分野 | [JIKA/](JIKA/) 内のファイル |
| --- | --- |
| アプリ、ウインドウ、メニューバー、設定 | `JIKAApp.swift`（起動、通知、プッシュで届く Offer）、`ContentView.swift`、`MacDashboard.swift`、`MacHomeSidebar.swift`、`MenuBarIcon.swift`、`MacApplicationMenu.swift`、`MacPreferencesView.swift` |
| この Mac を使う端末：登録、接続要求、アクセス許可 | `MacReceiveTab.swift`、`MacConnections.swift`、`MacConnectionNotification.swift`、`MacDeviceRegistrationSheet.swift`、`MacGuestReception.swift`、`ManualGuestHostSteps.swift` |
| 交換サーバーの待ち受け | `MacSignalListener.swift`, `MacSignalingService.swift`, `SignalHostSettings.swift` |
| ターミナルの共有 | `ShellHost.swift`、`LocalTerminalSession.swift`、`TerminalWorkspace.swift`、`TerminalGridWindowGeometry.swift`、`MacTerminalFindBar.swift` |
| 画面の共有 | `ScreenHostControls.swift`、`GuestScreenInput.swift`、`MacScreenAudioPreference.swift`、`MacScreenClipboard.swift`、`GuestDisplayWake.swift`、`MacDisplayAwakeController.swift` |
| ファイルとブラウザの共有 | `MacFileTransferHost.swift`、`MacSharedFolderControls.swift`、`MacFileReturns.swift`、`MacGatekeeper.swift`、`MacBrowserPermissions.swift` |
| この Mac から別の Mac を使う | `MacConnectTab.swift`、`MacOutgoingDeviceList.swift`、`MacPeerToolTab.swift`、`MacConnectedDeviceBadge.swift`、`MacRemoteControlSurface.swift`、`MacScreenEventCapture.swift`、`MacVirtualTrackpad.swift`、`MacScreenShortcutPreferences.swift`、`MacScreenShortcutSettings.swift`、`MacFileBrowser.swift`、`MacBrowserChrome.swift` |
| `jika` コマンドと AI 連携（MCP） | `MacMCPService.swift`、`MCPClient.swift`、`MCPSocket.swift`、`MCPTool.swift`、`MCPCommonOperations.swift`、`MCPSettings.swift`、`CommandApproval.swift`、`TrustedTerminals.swift` |
| ふたを閉じて使う | `MacClosedLidSession.swift`、`MacLidPowerClient.swift` |
| その他 | `LANGatewayNeighbors.swift`（同じネットワークでの直結に使うルーターの特定）、`MacOpenSourceLicenses.swift` |

接続できない原因を調べるときは、[接続まわりのコード](../README.ja.md#接続まわりのコード)と[デバッグログの読み方](../README.ja.md#デバッグログの読み方)から始めてください。

## テスト

Xcode で `mac/JIKA.xcodeproj` を開き、スキーム `JIKA` で **Product → Test** を実行します。[../shared/JIKATests/](../shared/JIKATests/) の共通テストと、[JIKATests/](JIKATests/) の Mac 専用テストが動きます。

ヘルパーには個別のテストがあります。リポジトリのルートで実行します。

```sh
# シェルヘルパー（上の Release ビルドのあと）
python3 mac/ShellHelperTests/test_helper.py \
  ./DerivedData/mac/Build/Products/Release/JIKA.app/Contents/MacOS/jika-shell

# ふたを閉じたときの電源制御（偽の pmset を使うので管理者権限は不要）
python3 mac/ShellHelperTests/test_closed_lid.py
```

[Tools/TrackpadProbe/](Tools/TrackpadProbe/) は仮想トラックパッドを調べる開発用ツールで、アプリには含みません。
