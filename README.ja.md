# JIKA

[English](README.md)

JIKA は、iPhone・iPad や別の Mac から Mac を操作するアプリです。Mac 版 JIKA で開いているターミナルのタブの表示と入力を共有し、Mac の画面を表示して操作し、共有フォルダとファイルを受け渡し、Mac の `localhost` で動くサイトを開けます。接続情報は署名・暗号化して交換します。端末どうしは通常 WebRTC で直接つながり、直結できない場合は自分で設定した TURN サーバーを使えます。通信内容はどちらの経路でも端末間で暗号化されます。

**公式サイト・ダウンロード・使い方：[jika.hideden.dev](https://jika.hideden.dev/)**

- iPhone・iPad（iOS 17 以降）：[App Store](https://apps.apple.com/app/id6839673618)
- Mac（macOS 14 以降）：[公式サイトからダウンロード](https://jika.hideden.dev/#download)（Developer ID で署名し、公証済み）
- 使い方：[ドキュメント](https://jika.hideden.dev/docs/)（[困ったときは](https://jika.hideden.dev/docs/#troubleshooting)）
- 質問・不具合の報告：[GitHub Issues](https://github.com/hideden/jika/issues) または [Discord](https://discord.gg/way3w8HHer)

このリポジトリには、JIKA 1.4.0（macOS ビルド 158、iOS ビルド 173）のソース、[交換サーバー](jika-signaling/)、プッシュ通知を中継する Cloudflare Worker、公式サイトを収録しています。

JIKA 1.4.0 では、登録済みの端末からの接続で [TURN 中継](https://jika.hideden.dev/docs/#turn) を使えます。両方の JIKA を更新し、接続先の Mac だけで **設定 → 接続設定 → TURN サーバー** を開きます。Cloudflare Realtime または coturn などのカスタムサーバーに対応します。初期設定はオフです。JIKA は TURN サーバーを提供していません。利用するサービスによっては通信料がかかります。

両方の端末で「設定 → 接続設定 → 交換サーバー」をオンにすると、iCloud やプッシュ通知を使わずに QR コードや招待コードで登録できます。照合コードがすべて一致することを両方で確認してください。交換サーバーは登録や接続のための暗号化した情報を届けます。ターミナルや画面の内容は交換サーバーを通りません。交換サーバーを使わない場合、登録済みの端末は iCloud やプッシュ通知でも接続情報を交換できます。両方が使えるときは iCloud を優先します。 [交換サーバーの使い方](https://jika.hideden.dev/docs/#exchange-server) · [プライバシーポリシー](https://jika.hideden.dev/privacy/#signal)

接続できないときは、各端末で **設定 → 接続設定 → 接続診断 → 診断を開始** を選びます。診断に使う STUN サーバーには公開 IP アドレスとポートが伝わります。[2台の診断コードを比較](https://jika.hideden.dev/docs/#connection-test)すると、どちらの回線で何を確認すればよいかがわかります。比較は端末内で行います。

## 自分でビルドする

Xcode をインストールした Mac が必要です。配布版のビルドには Xcode 27.2 を使っています。対応 OS は macOS 14 以降、iOS・iPadOS 17 以降です。

### コンパイルできるか確かめる

リポジトリのルートで実行します。Apple Developer アカウントは不要です。

```sh
xcodebuild -project mac/JIKA.xcodeproj -scheme JIKA -configuration Release \
  -destination 'platform=macOS' -derivedDataPath ./DerivedData/mac \
  CODE_SIGNING_ALLOWED=NO build

xcodebuild -project ios/JIKA.xcodeproj -scheme JIKA -configuration Release \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath ./DerivedData/ios \
  CODE_SIGNING_ALLOWED=NO build
```

### 自分の端末にインストールする

1. Bundle ID を自分のチームで登録できるものに変えます。[mac/Configuration/App.xcconfig](mac/Configuration/App.xcconfig) と [ios/Configuration/App.xcconfig](ios/Configuration/App.xcconfig) の `PRODUCT_BUNDLE_IDENTIFIER`（2行とも）と、[shared/Configuration/CloudKit.xcconfig](shared/Configuration/CloudKit.xcconfig) の iCloud コンテナです。
2. Xcode で `mac/JIKA.xcodeproj` または `ios/JIKA.xcodeproj` を開き、**Signing & Capabilities** で自分のチームを選びます。
3. スキーム `JIKA` と、Mac またはつないだ iPhone・iPad を選び、**Product → Run** を実行します。

自分で署名したアプリでも[独自の交換サーバー](jika-signaling/)を使って登録・接続できます。公式の通知ゲートウェイの配信先は公式の Bundle ID に限られます。プッシュ通知を使う場合は [worker/](worker/) から自分のゲートウェイをデプロイし、[APNSGateway.swift](shared/JIKA/APNSGateway.swift) と [worker/src/index.js](worker/src/index.js) のゲートウェイ URL とトピックを変えてください。MacBook のふたを閉じてもスリープさせないヘルパーは、公式の署名チームのアプリだけを受け付けます（[MacLidPowerClient.swift](mac/JIKA/MacLidPowerClient.swift)）。

### テストを実行する

- アプリ：各プロジェクトを Xcode で開き、スキーム `JIKA` で **Product → Test** を実行します（iOS は iPhone シミュレータを選びます）。共通のテストは [shared/JIKATests/](shared/JIKATests/)、Mac 専用のテストは [mac/JIKATests/](mac/JIKATests/) にあります。
- シェルヘルパー（上の Release ビルドのあと）：`python3 mac/ShellHelperTests/test_helper.py ./DerivedData/mac/Build/Products/Release/JIKA.app/Contents/MacOS/jika-shell`
- 交換サーバー（Node.js 24 以降）で `cd jika-signaling && npm ci && npm test && npm run check` を実行します。
- 通知ゲートウェイ（Node.js 22.12 以降）：`cd worker && npm ci && npm test && npm run check`

## リポジトリの構成

人と AI エージェントがソースの場所を探せるように書いています。たとえば、エージェントに次のように頼めます。

> github.com/hideden/jika のソースと debuglog.txt を参照して、接続できない原因を調査して。

| パス | 内容 |
| --- | --- |
| [shared/JIKA/](shared/JIKA/) | 両アプリに組み込む共通コード：端末の登録、接続情報の交換、WebRTC の通信、ターミナル、画面共有、ファイル転送、ブラウザ、設定、デバッグログ、文言（`Localizable.xcstrings`、英語・日本語） |
| [shared/JIKA/transport.html](shared/JIKA/transport.html) | WebRTC の処理：`RTCPeerConnection`、ICE、データチャネル。非表示の WebKit ビューで動き、[Transport.swift](shared/JIKA/Transport.swift) とやり取りします |
| [shared/JIKA/TerminalAssets.bundle/](shared/JIKA/TerminalAssets.bundle/) | xterm.js とアドオン（ライセンス付き）、ターミナルのページ、画面上のキーボード |
| [shared/JIKATests/](shared/JIKATests/) | 両アプリの XCTest。登録・接続情報の交換・接続診断・デバッグログの期待する動作はここで確かめられます |
| [mac/JIKA/](mac/JIKA/) | Mac アプリ：ほかの端末へのターミナルと画面の提供、操作の許可、メニューバー、設定、AI 連携（MCP）と `jika` コマンドの承認 |
| [mac/ShellHelper/](mac/ShellHelper/) | シェルを起動し、PTY の入出力を受け渡す C のヘルパー `jika-shell` |
| [mac/JikaCLI/](mac/JikaCLI/)、[mac/CommandSocket.swift](mac/CommandSocket.swift)、[mac/CommandChannel/](mac/CommandChannel/) | `jika` コマンド（`jika send`・`open`・`browser`）と、Mac アプリとの間のソケット |
| [mac/LidPowerHelper/](mac/LidPowerHelper/)、[mac/LidPowerProtocol.swift](mac/LidPowerProtocol.swift) | MacBook のふたを閉じてもスリープさせない特権ヘルパー |
| [mac/JIKATests/](mac/JIKATests/)、[mac/ShellHelperTests/](mac/ShellHelperTests/) | Mac 専用のテスト |
| [mac/Tools/TrackpadProbe/](mac/Tools/TrackpadProbe/) | トラックパッド入力を調べる開発用ツール（アプリには含みません） |
| [ios/JIKA/](ios/JIKA/) | iPhone・iPad アプリ：ホーム画面、ターミナルの画面、キーボード、音声入力、アプリのロック、バックグラウンドからの再接続 |
| `*/Configuration/` | 各アプリのビルド設定、Bundle ID、Entitlements、`Info.plist` |
| [jika-signaling/](jika-signaling/) | 交換サーバー（MIT）。[Cloudflare Workers](jika-signaling/CLOUDFLARE.md) または Node.js で運用できます。[通信の流れ](jika-signaling/FLOW.md)と[プロトコル](jika-signaling/PROTOCOL.md) |
| [worker/](worker/) | 署名付きのリクエストを検証して Apple Push Notification service（APNs）に転送する Cloudflare Worker。接続の状態は保存しません |
| [website/](website/) | [jika.hideden.dev](https://jika.hideden.dev/) のソースと公開手順 |

### 接続まわりのコード

[6つの接続方法](shared/JIKA/ConnectionRoute.swift) のいずれかで Offer と Answer を交換した後、WebRTC が通信経路を選びます。交換サーバー、iCloud、プッシュ通知で接続情報を交換して直結に失敗した場合に、接続先の Mac が許可した TURN サーバーを試します。

| 段階・接続方法 | ファイル |
| --- | --- |
| 接続方法の選択、再試行、直結から交換サーバー・プッシュ通知・iCloud への切り替え（操作する側） | [OutgoingConnections.swift](shared/JIKA/OutgoingConnections.swift)、[OutgoingDeviceState.swift](shared/JIKA/OutgoingDeviceState.swift)、[mac/JIKA/MacConnectTab.swift](mac/JIKA/MacConnectTab.swift)、[RecentConnectionRoutes.swift](shared/JIKA/RecentConnectionRoutes.swift) |
| Offer から Answer、セッション開始までの1回の接続（両側） | [SessionModel.swift](shared/JIKA/SessionModel.swift) |
| 端末の登録と鍵（QR コード、招待コード） | [KeyExchangeBridge.swift](shared/JIKA/KeyExchangeBridge.swift)、[PairingIdentity.swift](shared/JIKA/PairingIdentity.swift)、[ProtectedTrustStore.swift](shared/JIKA/ProtectedTrustStore.swift)、`SignalQR*.swift` |
| 交換サーバーでの招待と照合 | [HandshakeInvite.swift](shared/JIKA/HandshakeInvite.swift), [HandshakeRegistration.swift](shared/JIKA/HandshakeRegistration.swift), [HandshakeSettings.swift](shared/JIKA/HandshakeSettings.swift) |
| 交換サーバーの選択、通信、Mac の待ち受け | [SignalingSettings.swift](shared/JIKA/SignalingSettings.swift), [SignalingServer.swift](shared/JIKA/SignalingServer.swift), [SignalSocket.swift](shared/JIKA/SignalSocket.swift), [MacSignalListener.swift](mac/JIKA/MacSignalListener.swift), [MacSignalingService.swift](mac/JIKA/MacSignalingService.swift) |
| プッシュ通知（登録済みの端末） | [APNSGateway.swift](shared/JIKA/APNSGateway.swift)、[PushEnvironment.swift](shared/JIKA/PushEnvironment.swift)、[PushProgress.swift](shared/JIKA/PushProgress.swift)、[mac/JIKA/MacConnectionNotification.swift](mac/JIKA/MacConnectionNotification.swift)、[worker/src/](worker/src/) |
| iCloud（同じ Apple Account の端末） | [CloudSignalStore.swift](shared/JIKA/CloudSignalStore.swift)、[PersonalDeviceDirectory.swift](shared/JIKA/PersonalDeviceDirectory.swift)、[PersonalDiscovery.swift](shared/JIKA/PersonalDiscovery.swift)、[PrivateCloudKit.swift](shared/JIKA/PrivateCloudKit.swift) |
| テザリング・同じネットワークでの直結（Bonjour、インターネット不要） | [HotspotSignaling.swift](shared/JIKA/HotspotSignaling.swift)、[LANConnectionRules.swift](shared/JIKA/LANConnectionRules.swift)、[LANConnectionMonitor.swift](shared/JIKA/LANConnectionMonitor.swift)、[LANInterfaceAddresses.swift](shared/JIKA/LANInterfaceAddresses.swift)、[HotspotICEAddresses.swift](shared/JIKA/HotspotICEAddresses.swift)、[LocalICEPortProof.swift](shared/JIKA/LocalICEPortProof.swift) |
| ゲスト招待（ほかの人と共有する Mac） | [GuestIdentity.swift](shared/JIKA/GuestIdentity.swift)、[GuestConnectionModel.swift](shared/JIKA/GuestConnectionModel.swift)、[OutgoingGuests.swift](shared/JIKA/OutgoingGuests.swift)、[mac/JIKA/MacGuestReception.swift](mac/JIKA/MacGuestReception.swift) |
| Offer・Answer の中身 | [RegisteredSignalDescription.swift](shared/JIKA/RegisteredSignalDescription.swift)、[JIKAProtocolSDP.swift](shared/JIKA/JIKAProtocolSDP.swift)、[JIKAProtocolVersion.swift](shared/JIKA/JIKAProtocolVersion.swift)、[SignalCompression.swift](shared/JIKA/SignalCompression.swift) |
| WebRTC、ICE、STUN | [transport.html](shared/JIKA/transport.html)、[Transport.swift](shared/JIKA/Transport.swift)、[STUNPortObservation.swift](shared/JIKA/STUNPortObservation.swift)、[ConnectionStatistics.swift](shared/JIKA/ConnectionStatistics.swift) |
| TURN の設定、認証情報の発行、接続の切り替え | [MacTURNSettings.swift](mac/JIKA/MacTURNSettings.swift) · [MacTURNConfiguration.swift](mac/JIKA/MacTURNConfiguration.swift) · [MacTURNHost.swift](mac/JIKA/MacTURNHost.swift) · [TURNRelay.swift](shared/JIKA/TURNRelay.swift) |
| 接続診断と診断コードの比較 | [NATProbe.swift](shared/JIKA/NATProbe.swift)、[STUNBehaviorTest.swift](shared/JIKA/STUNBehaviorTest.swift)、[NATGatewayCheck.swift](shared/JIKA/NATGatewayCheck.swift)、[NATDiagnosis.swift](shared/JIKA/NATDiagnosis.swift)、[nat-check.html](shared/JIKA/nat-check.html) |
| 家庭用ルーターのポート開放（PCP、NAT-PMP、UPnP） | [GatewayPortMapping.swift](shared/JIKA/GatewayPortMapping.swift)、[GatewayDatagramMapper.swift](shared/JIKA/GatewayDatagramMapper.swift)、[UPnPPortMapper.swift](shared/JIKA/UPnPPortMapper.swift) |

接続したあとの処理：ターミナル（[RemoteTerminalAttachment.swift](shared/JIKA/RemoteTerminalAttachment.swift)、[mac/JIKA/ShellHost.swift](mac/JIKA/ShellHost.swift)）、画面（[GuestScreenMedia.swift](shared/JIKA/GuestScreenMedia.swift)、[mac/JIKA/GuestScreenInput.swift](mac/JIKA/GuestScreenInput.swift)）、ファイル（[FileTransferSession.swift](shared/JIKA/FileTransferSession.swift)、[mac/JIKA/MacFileTransferHost.swift](mac/JIKA/MacFileTransferHost.swift)）、ブラウザ（`Browser*.swift`）。

### デバッグログの読み方

ログは、iPhone・iPad では「設定」→「サポート」→「デバッグログ」、Mac では「設定」→「デバッグログ」の「ログを保存」で書き出します。ファイル名は `JIKA-debug-<日時>.txt` です。ログはメモリ上にだけあり、最大1,000件・合計8 MBを上限に新しいものから保持し、JIKA を終了すると消えます。記録するのは [GuestDiagnostics.swift](shared/JIKA/GuestDiagnostics.swift) の `DebugLogStore` です。

- 先頭の数行は、アプリのバージョンとビルド、OS、書き出した日時です。そのあとの各行は、端末の現地時刻（UTC からの時差付き）、イベント名、`key=value` の項目です。2文字下げた行は詳細で、SDP、ICE 候補、WebRTC の統計（JSON）が入ります。
- 接続には2台の端末が関わります。両側のログがあると、片側だけよりずっと多くのことが分かります。`session=<UUID>` は1回の試行で両側に共通です。`connection=<id>` は、片側の端末で1本の WebRTC 接続に属する `ice.*` の行をまとめます。
- イベントを書いているコードは、イベント名でソースを検索すると見つかります（例：`push.offer.send`、`"ice.failure"`）。

ログを共有する前に、IP アドレス、識別子など、公開したくない情報を伏せてください。招待コードや利用パス、秘密鍵は送らないでください。

| イベント名の先頭 | 記録する内容 | 書いている場所 |
| --- | --- | --- |
| `app.launch` | アプリの起動 | `ios/JIKA/JIKAApp.swift`、`mac/JIKA/JIKAApp.swift` |
| `push.registration`、`push.gateway`、`push.offer`、`push.answer`、`push.enrollment`、`push.notification.received` | 通知トークン、ゲートウェイへのリクエストと HTTP ステータス、Offer・Answer の配送、端末の登録 | `SessionModel.swift`、`APNSGateway.swift`、`PushProgress.swift`、`GuestDiagnostics.swift` |
| `icloud.offer`、`icloud.answer`、`icloud.share` | iCloud での接続情報の交換と端末の一覧 | `SessionModel.swift`、`CloudSignalStore.swift`、`PersonalDeviceDirectory.swift` |
| `connection.signal.no-receipt` | 交換サーバー経由で受領確認も応答も届かず、通知または iCloud に切り替えたときの経路 | `OutgoingConnections.swift` |
| `direct.attempt`、`direct.skipped`、`direct.fallback`、`direct.lookup`、`direct.listener`、`direct.ice` | テザリング・同じネットワークでの直結：ネットワークが条件に合ったか、Bonjour での検索、交換サーバー・プッシュ通知・iCloud への切り替え | `OutgoingConnections.swift`、`HotspotSignaling.swift`、`Transport.swift` |
| `connection.signal`、`connection.action.failed`、`connection.guest`、`connection.web-content.terminated` | Offer・Answer の準備、接続が失敗した段階、WebKit プロセスの停止 | `SessionModel.swift`、`GuestConnectionModel.swift`、`Transport.swift` |
| `ice.*`（`ice.network`、`ice.state`、`ice.selected`、`ice.stats`、`ice.failure`、`ice.timeout` など） | WebRTC：手元のアドレス、ICE と接続の状態、選ばれた候補の組、失敗の理由 | `transport.html`、`Transport.swift` |
| `connection.turn.retry`、`connection.turn.failed` | TURN での再試行と準備中のエラー | `SessionModel.swift` |
| `gateway.mapping`、`ice.gateway` | ルーターでのポート開放 | `GatewayPortMapping.swift`、`transport.html` |
| `viewer.*`、`host.*` | 接続後のターミナル・画面・入力（viewer は操作する側、host は操作される Mac） | `GuestConnectionModel.swift`、`ScreenStreamView.swift`、`mac/JIKA/GuestScreenInput.swift` |

`ice.failure` や `ice.timeout` が出たときは、まず接続先の Mac から応答があったかを確認します。応答後に直結できなければ、[TURN の設定と接続経路](https://jika.hideden.dev/docs/#turn)を確認してください。登録や応答の段階で止まる場合は[接続のトラブルシューティング](https://jika.hideden.dev/docs/#troubleshooting)を参照してください。

ログには IP アドレスなどの接続情報が含まれます。公開の場に貼る前に中身を確認してください。
