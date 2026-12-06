# JIKA for iOS

iPhone・iPadから、登録したMacや招待を受けたMacのターミナルと画面共有を利用するクライアントです。このソースは TestFlight 0.8.0（ビルド155）に対応します。アプリ本体は `ios/JIKA/`、Macと共通の実装は `shared/JIKA/` にあります。

登録済みの Mac との通信中に iOS がアプリを終了した場合、次にアプリを開くと同じセッションへの再接続を試みます。ターミナルでは選択していたタブに戻り、画面共有では Mac 側の現在の許可を確認してから映像を再開します。[再接続処理](../shared/JIKA/OutgoingConnections.swift)

## シミュレータ向けのビルド

macOS上でXcodeとiOS Simulator SDKを用意し、リポジトリのルートから実行します。検証に用いた環境はXcode 27.2、アプリの最小対応OSはiOS 17です。

```sh
xcodebuild -project ios/JIKA.xcodeproj -scheme JIKA -configuration Release \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO build
```

ペアリングやゲスト招待のテストは、Xcodeで `ios/JIKA.xcodeproj` を開き、JIKAスキームとiPhoneシミュレータを選び、**Product → Test** で実行できます。テストのソースは `shared/JIKATests/` にあります。

## 通信処理を確認する

| 見たい処理 | ファイル（`shared/JIKA/` 以下） |
| --- | --- |
| 登録済みの相手に送るOffer・Answerの暗号化、署名、受信済みOfferの管理 | `PairingIdentity.swift`、`RegisteredSignalDescription.swift` |
| QR・コードによる鍵交換、ゲスト招待、手動交換の各メッセージ | `KeyExchangeBridge.swift`、`GuestIdentity.swift` |
| 通知ゲートウェイへ渡す宛先・ペイロードと環境の選択 | `APNSGateway.swift`、`PushEnvironment.swift` |
| CloudKitへ書き込む情報とその読み出し | `PersonalDeviceDirectory.swift`、`CloudSignalStore.swift` |
| WebRTCのICE候補、STUN設定、データチャネルを介した通信 | `SessionModel.swift`、`Transport.swift`、`transport.html` |

登録済みの接続ではOffer・Answerを署名して暗号化します。手動ゲスト接続では、最初のOfferに相手の公開鍵がまだないため署名付き平文を使い、Answerを暗号化します。Mac側での権限の検証と実際のターミナル・画面共有処理は [mac/](../mac/)、通知中継の処理は [worker/](../worker/) で確認できます。

## 実機で検証する場合

このコピーでは署名チームの指定を外しています。配布版のBundle ID、CloudKitコンテナ名、APNsトピック、ゲートウェイURLは、通信先と判定条件を確認できるようソースに残しています。他の開発チームで端末間の通信を再現する場合は、アプリの署名と権限を用意し、両端のアプリとゲートウェイでトピック・コンテナ・宛先の設定をそろえてください。ターミナル表示で使うxterm.jsとアドオンのライセンスは `shared/JIKA/TerminalAssets.bundle/` に同梱しています。
