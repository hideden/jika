# JIKA の APNs ゲートウェイ

新しい端末登録 QR は Mac が発行し、5分間有効です。読み取った端末は、暗号化した登録要求を署名付きで `POST /exchange/notify` に送ります。Mac は受信した要求を手元の招待と照合し、登録結果を `POST /push` から読み取り側の通知宛先へ返します。登録情報は端末に保存します。

プッシュ通知を使う接続では、操作側の iPhone または Mac が `POST /push` で暗号化した Offer を送り、接続先の Mac が同じ API で Answer を返します。操作側は自身の通知宛先・環境と返信を許す Mac の公開鍵に署名し、Mac は個々の返信の種類・試行 ID・暗号文・有効期限に署名します。Worker はどちらも宛先に合った APNs に転送します。ターミナルと画面共有は WebRTC で直接通信します。

登録用の招待コードとネイティブ版のゲスト招待は、署名付きの招待と暗号化した WebRTC の接続情報を `POST /exchange/notify` に送ります。招待を受けた端末が Offer、発行した Mac が Answer を送ります。Mac は返信時に、招待・試行 ID・返信先に結び付いた許可証を提示します。コード登録の指紋照合とゲストのセッション情報交換は、この直接接続上で行います。Worker は招待や接続ごとの状態を保存しません。

WebSocket を使う旧版は両方の端末を更新し、旧方式で登録したプッシュ通知先は QR または招待コードで登録し直します。マイグレーション `v5` は以前の待ち合わせに使った Durable Object クラス `AnswerRoom` と `KeyExchangeRoom` を削除します。

## 初回の準備

1. Cloudflare で `hideden.dev` のゾーンを有効にします。Worker のデプロイ時にカスタムドメインの DNS と TLS 証明書が設定されます。[Cloudflare のカスタムドメイン](https://developers.cloudflare.com/workers/configuration/routing/custom-domains/)
2. Apple Developer の JIKA 用チームで、配布用の `dev.hideden.jika-mac`、`dev.hideden.jika-ios` と、開発用の `dev.hideden.jika-mac.dev`、`dev.hideden.jika-ios.dev` の各 App ID で Push Notifications を有効にします。Xcode の自動署名でプロファイルを更新してビルドします。[Apple の App ID 設定](https://developer.apple.com/help/account/identifiers/enable-app-capabilities/)
3. 開発用には **Sandbox**、配布用には **Production** の APNs 鍵を使います。Team Scoped 鍵は同じチームで新しく登録した App ID にも対応します。Topic Specific 鍵を使う場合は、Production 鍵に配布用の2 ID、Sandbox 鍵に開発用の2 ID を許可します。旧 Debug 版は配布版と同じ ID を使うため、旧版への通知も届ける場合は Sandbox 鍵で4 ID すべてを許可します。[APNs 鍵の適用範囲](https://developer.apple.com/documentation/usernotifications/establishing-a-token-based-connection-to-apns)
4. Key ID とチームの Team ID を控えます。**Download** で `AuthKey_….p8` をダウンロードし、リポジトリの外で保管します。Apple がダウンロードを許可するのは一度です。[Apple の鍵作成手順](https://developer.apple.com/help/account/keys/create-a-private-key)

## Worker の公開

通知を受信する端末の APNs 環境に合わせて、次の Worker を使います。各 Worker が自身の送信鍵とレート制限を持ちます。`workers.dev` の既定 URL とバージョン別プレビューは両方とも無効です。

| 配布先 | カスタムドメイン | APNs | デプロイ |
| --- | --- | --- | --- |
| リリース | `jika-apns.hideden.dev` | Production | `npm run deploy` |
| 開発 | `jika-apns-dev.hideden.dev` | Sandbox | `npm run deploy:dev` |

このディレクトリで両環境のビルドを確認し、対象のデプロイを実行します。

```sh
npm ci
npm test
npm run check
npx wrangler login
```

作成した各 Worker に `APNS_PRIVATE_KEY`、`APNS_KEY_ID`、`APNS_TEAM_ID` を Secret として設定します。以下は開発用の例です。リリース用は `--env=''` を指定し、Production 用の鍵と Key ID を使います。[Cloudflare の Worker Secrets](https://developers.cloudflare.com/workers/configuration/secrets/)

```sh
npx wrangler secret put APNS_PRIVATE_KEY --env development < "$HOME/Downloads/AuthKey_開発用KeyID.p8"
npx wrangler secret put APNS_KEY_ID --env development
npx wrangler secret put APNS_TEAM_ID --env development
npx wrangler secret list --env development
```

ホストは招待と新しい登録用許可証に自身の Ed25519 公開鍵を含めます。Worker は署名を確かめ、宛先の環境が自身の `APNS_ENVIRONMENT` と一致する要求を受け付けます。両側プッシュで開発版 iPhone からリリース版 Mac に接続する場合、Offer はリリース用、Answer は開発用ゲートウェイを通ります。

新しい開発版は専用の App ID と通知トークンを使います。招待と許可証には、以前のアプリも読める `topic` と、実際の宛先を示す署名済みの `deliveryTopic` が入ります。Worker は Sandbox でのみ、同じプラットフォームの `.dev` を宛先として受け付けます。以前の Debug 版で登録した相手には、新しい開発版で QR または招待コードを交換してください。配布版同士の登録は引き続き使えます。

## 送信と応答

Worker は署名済みの招待または許可証から APNs トークン、アプリ ID、環境、送信者公開鍵を検証します。すべての通知に `content-available: 1` を付け、受信したアプリは利用者がバナーを開く前から要求を処理できます。iOS 宛ては常にバックグラウンド通知・優先度5です。[Apple の通知仕様](https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns) · [バックグラウンド通知の配信](https://developer.apple.com/documentation/usernotifications/pushing-background-updates-to-your-app)

開発・本番とも、Mac 宛てのバナーは `alert`・優先度10で送ります。種類は署名を確認した操作から決まります。

| 操作 | 表示の条件 |
| --- | --- |
| 登録済み端末からの接続要求 | 送信元が `presentation: "connection-alert-v1"` に署名しています。端末名を含めた場合、その名前も署名の対象になり、Worker と Apple に平文で渡ります。 |
| QR・コードによる端末登録、ゲスト招待 | 通知を受け取る Mac の署名済み招待、またはその Mac の返信用許可証に `macAlerts: true` が入っています。 |
| 登録済み端末からの接続応答、QR 登録への応答 | 返信先の許可証に `macAlerts: true` があるか、送信元が `presentation: "mac-reply-alert-v1"` に署名しています。既存のペアも送信元を更新すると接続応答を表示できます。 |

APNs の上限は通知全体で 4096 バイトです。接続要求の端末名が収まらない場合は名前を省き、バナー自体が収まらない場合は暗号化されたデータをバックグラウンド通知で届けます。旧形式の招待・許可証を使い、双方が表示を指定しなかった場合もバックグラウンド通知になります。

| 応答 | 確認すること |
| --- | --- |
| `200 {"accepted":true}` | `/exchange/notify` と `/push` は Apple が通知を受理した時点で返ります。受信側の処理は各端末の「設定 → デバッグログ」で確認できます。 |
| `403 Unauthorized` / `DestinationDenied` | 招待の署名・アプリ ID と、許可証が指定する送信者・宛先を確認します。 |
| `400 InvalidExpiration` | 端末の時刻を確認して接続をやり直します。 |
| `413 PayloadTooLarge` | 登録要求・登録返信・Offer・Answer のそれぞれで APNs ペイロード全体が 4096 バイト以内に収まる必要があります。 |
| `502 BadDeviceToken` / `DeviceTokenNotForTopic` / `Unregistered` | 開発と配布の環境が一致しているか確認し、現在の端末の QR を交換し直します。 |
| `502 InvalidProviderToken` / `TopicDisallowed` | Key ID、Team ID、鍵の環境、許可した Apple のトピックを確認します。 |
| `429` | WAF は送信元 IP ごとに10秒で5回を超えると10秒間ブロックします。Worker の `PushRateLimited` は同じ宛先への通知が60秒で10回を超えたときに返ります。`Retry-After` があれば、その秒数を待ってから接続し直します。 |
| `503 GatewayConfiguration` | その Worker の APNs の Key ID・秘密鍵・Team ID、レート制限用のバインディングを確認します。 |

Worker の署名検証で確認できるのは、発行鍵・宛先トークン・環境が同じ招待に結び付いていることです。その公開鍵の持ち主が宛先トークンを所有するという Apple の証明はありません。APNs に送る通知の頻度を送信元と宛先ごとに制限します。受信した Mac は、自分が発行した有効な招待または登録済み端末の暗号化・署名済み Offer と照合してから応答します。

`hideden.dev` ゾーンの WAF レート制限ルールは、`http.request.uri.path in {"/push" "/exchange/notify"}` に一致するリクエストを Worker の実行前に数えます。送信元 IP ごとに両パス・両環境を合算して10秒で5回、超過時のアクションは10秒間の Block です。同一の外向き IP を使う端末は枠を共有します。ゾーン内の他のホストで同じパスを使う場合も対象です。[Cloudflare WAF のレート制限](https://developers.cloudflare.com/waf/rate-limiting-rules/)

各 Worker は署名検証後、APNs への送信直前に `PUSH_DESTINATION_LIMIT` で通知先のハッシュごとに60秒で10回を上限として数えます。招待、登録、Offer と Answer は通知先が同じなら同じ枠を使います。Cloudflare のカウンターは拠点ごとの近似値です。[Workers の Rate Limiting](https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/)
