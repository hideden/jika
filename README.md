# JIKA

**[JIKA 公式サイト・ダウンロード — jika.hideden.dev](https://jika.hideden.dev/)**

[公式サイトのソースと公開手順](website/)

JIKA は、許可した iPhone・iPad または Mac から、別の Mac のターミナルや画面を操作できるアプリです。ファイルの送受信や、接続先の Mac を経由した Web 閲覧もできます。

このリポジトリには macOS 版 1.0.0（ビルド 141）、iOS 版 1.0.0（ビルド 157）のアプリ実装と、APNs 通知を中継する Cloudflare Worker を収録しています。両アプリは [shared/](shared/) の同じ通信実装をビルドします。

iCloud は同じ Apple Account の端末間で利用できます。以前のバージョンで発行した共有招待は、所有者が更新版を開いて iCloud に接続すると失効します。[旧招待の失効処理](shared/JIKA/LegacyCloudShareRetirement.swift)

## 接続をコードで追う

1. **端末登録と鍵の保管**　登録する端末が QR や招待コードで何を渡し、受信側がどの鍵・署名・有効期限を照合するかは [KeyExchangeBridge.swift](shared/JIKA/KeyExchangeBridge.swift) で確認できます。登録済みの相手の識別と、自端末の秘密鍵をキーチェーンから読み込む処理は [PairingIdentity.swift](shared/JIKA/PairingIdentity.swift) にあります。
2. **接続情報の交換**　登録済みの端末は、WebRTC の接続情報（Offer・Answer）を暗号化・署名して交換します。CloudKit に保存するフィールドは [CloudSignalStore.swift](shared/JIKA/CloudSignalStore.swift)、APNs ゲートウェイへのリクエストは [APNSGateway.swift](shared/JIKA/APNSGateway.swift) にあります。iPhone のテザリング、または設定で許可した SSID・デフォルトゲートウェイ上では、登録した端末を Bonjour で探します。直結時はローカルの IP アドレスで Offer・Answer を交換します。[ネットワーク判定](shared/JIKA/LANConnectionRules.swift)・[ローカルでの接続処理](shared/JIKA/HotspotSignaling.swift)。手動ゲスト接続では、相手の鍵をまだ知らない最初の Offer は署名付きの平文で渡し、Answer を暗号化します。[GuestIdentity.swift](shared/JIKA/GuestIdentity.swift)
3. **通知の中継**　Worker は署名と宛先を検証して APNs に転送します。通知先の端末トークン・トピック・環境や、バナーに指定した端末名は中継側でも読み取れます。宛先ごとの回数制限は APNs への送信直前に適用します。[リクエスト検証](worker/src/index.js)・[回数制限](worker/src/push-limit.js)・[APNs 送信](worker/src/apns.js)
4. **接続後の通信と操作権限**　ターミナルの入出力と画面共有には端末間の WebRTC 接続を使います。ICE・STUN とデータチャネルの構成は [transport.html](shared/JIKA/transport.html)、アプリとの受け渡しは [Transport.swift](shared/JIKA/Transport.swift) にあります。Mac でどの操作を許可するかは [セッション管理](shared/JIKA/SessionModel.swift) と [画面入力](mac/JIKA/GuestScreenInput.swift)、シェルの起動と PTY 入出力は [ShellHost.swift](mac/JIKA/ShellHost.swift) と [シェルヘルパー](mac/ShellHelper/main.c) で追えます。

このソースで検証できるのはアプリと Worker の実装です。配布バイナリの来歴や、稼働中の Cloudflare ゾーン・Apple 側の設定との一致を確認するには、別途それぞれの署名・デプロイ記録が必要です。

## 手元でビルドしてテストする

### macOS・iOS

対象は macOS 14 以降と iOS・iPadOS 17 以降です。以下は macOS 上の Xcode 27.2 で、配布用の署名資格情報を使わずにビルドする例です。リポジトリのルートで実行します。

```sh
xcodebuild -project mac/JIKA.xcodeproj -scheme JIKA -configuration Release \
  -destination 'platform=macOS' -derivedDataPath ./DerivedData/mac \
  CODE_SIGNING_ALLOWED=NO build

xcodebuild -project ios/JIKA.xcodeproj -scheme JIKA -configuration Release \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath ./DerivedData/ios \
  CODE_SIGNING_ALLOWED=NO build
```

XCTest は各プロジェクトを Xcode で開き、スキーム `JIKA` で **Product → Test** を実行します。iOS では iPhone シミュレータを選びます。[共通テスト](shared/JIKATests/)に鍵交換、ゲスト招待、署名検証の事例があり、[Mac 専用テスト](mac/JIKATests/)では画面入力とシェルの動作を確認できます。macOS 版のビルド後は PTY ヘルパーも単体で検証できます。

```sh
python3 mac/ShellHelperTests/test_helper.py \
  ./DerivedData/mac/Build/Products/Release/JIKA.app/Contents/MacOS/jika-shell
```

### APNs ゲートウェイ

Node.js 22.12 以降と npm を使用します。テストは APNs の応答をローカルで代行します。`npm run check` は本番用・開発用の両方の設定で Wrangler の dry-run を実行します。

```sh
cd worker
npm ci
npm test
npm run check
```

署名付きの実機で APNs や CloudKit を使う場合は、自分の Apple Developer チームとプロビジョニングを用意し、両アプリと Worker の Bundle ID・トピック・コンテナを対応させてください。Worker のドメインとレート制限の名前空間には設定例を収録しています。[Worker 設定](worker/wrangler.jsonc)

端末表示に使う xterm.js とアドオンのライセンスは、対応する JavaScript ファイルと同じ [TerminalAssets.bundle](shared/JIKA/TerminalAssets.bundle/) にあります。
