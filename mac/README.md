# JIKA for macOS

JIKA は macOS のターミナルと画面を、許可した iPhone・iPad または Mac から利用するためのアプリです。このリポジトリには macOS 版 0.8.0（ビルド 135）の実装、シェルヘルパー、両アプリで共有する通信コード、セキュリティに関係するテストを収録しています。

MacBook の「ふたを閉じてもスリープしない」を使うには、初回に管理者がシステム設定の「ログイン項目と機能拡張」で JIKA のバックグラウンド実行を許可します。共有中だけ有効にするか、JIKA の起動中は有効にするかを選べます。有効な間は Apple メニューからのスリープも抑止します。[電源管理ヘルパーの実装](LidPowerHelper/)

## ビルド

macOS 14 以降が対象です。Xcode を使用し、リポジトリのルートで次を実行すると、Apple Developer アカウントへのサインインや配布用の証明書を使わずに Release ビルドをコンパイルできます。

```sh
xcodebuild -project mac/JIKA.xcodeproj -scheme JIKA \
  -configuration Release -destination 'platform=macOS' \
  -derivedDataPath ./DerivedData CODE_SIGNING_ALLOWED=NO build
```

アプリは `DerivedData/Build/Products/Release/JIKA.app` に生成されます。端末表示に使う xterm.js とアドオンは [TerminalAssets.bundle](../shared/JIKA/TerminalAssets.bundle) にライセンスとともに収録しています。

署名して実機で通信を試す場合は、Xcode の Signing & Capabilities で自分のチームを選んでください。APNs と CloudKit を自分の環境で使うには、そのチームが所有するアプリ ID、CloudKit コンテナ、対応するプロビジョニングプロファイルが必要です。通知ゲートウェイ、APNs topic、コンテナ識別子はクライアント・相手端末・ゲートウェイ間で揃えます。配布版が使用する公開のサービス名はソース内で確認できます。

## セキュリティを検証する

| 確認したいこと | 実装 |
| --- | --- |
| 登録端末の鍵をどう保持し、署名・暗号化された Offer と Answer をどう検証するか | [PairingIdentity.swift](../shared/JIKA/PairingIdentity.swift)、[RegisteredSignalDescription.swift](../shared/JIKA/RegisteredSignalDescription.swift) |
| 招待コードの検証、ゲスト接続での鍵交換と承認 | [KeyExchangeBridge.swift](../shared/JIKA/KeyExchangeBridge.swift)、[GuestIdentity.swift](../shared/JIKA/GuestIdentity.swift)、[MacGuestReception.swift](JIKA/MacGuestReception.swift) |
| 接続準備で Apple や外部サービスへ送るデータ | [APNSGateway.swift](../shared/JIKA/APNSGateway.swift)、[CloudSignalStore.swift](../shared/JIKA/CloudSignalStore.swift)、[SessionModel.swift](../shared/JIKA/SessionModel.swift) |
| WebRTC の設定、データチャネル、Swift と WebKit 間で受け渡すメッセージ | [Transport.swift](../shared/JIKA/Transport.swift)、[transport.html](../shared/JIKA/transport.html) |
| 画面共有の許可・失効、macOS に渡す入力イベントの制約 | [GuestScreenInput.swift](JIKA/GuestScreenInput.swift)、[ScreenHostControls.swift](JIKA/ScreenHostControls.swift)、[GuestScreenMedia.swift](../shared/JIKA/GuestScreenMedia.swift) |
| ターミナルのアクセス権、シェルプロセスの起動と終了、PTY 入出力 | [SessionModel.swift](../shared/JIKA/SessionModel.swift)、[ShellHost.swift](JIKA/ShellHost.swift)、[main.c](ShellHelper/main.c) |
| ローカルに記録する診断情報と書き出し内容 | [GuestDiagnostics.swift](../shared/JIKA/GuestDiagnostics.swift) |

Xcode で `mac/JIKA.xcodeproj` を開き、スキーム `JIKA` の Product → Test で [共通テスト](../shared/JIKATests) と [Mac 専用テスト](JIKATests) を実行できます。ヘルパーの PTY と終了処理は Release ビルド後に Python 3 から個別に確認できます。

```sh
python3 mac/ShellHelperTests/test_helper.py \
  ./DerivedData/Build/Products/Release/JIKA.app/Contents/MacOS/jika-shell
```
