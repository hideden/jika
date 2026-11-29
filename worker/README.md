# JIKA APNs ゲートウェイ

JIKA の端末登録と接続の際に、Cloudflare Worker が署名済みの要求を検証し、暗号化された接続情報を Apple Push Notification service (APNs) に渡します。ターミナルの入出力や画面共有の映像は両端末の WebRTC 接続を通ります。

## 手元で確かめる

Node.js 22.12 以上と npm を使います。次のコマンドで依存関係を固定バージョンでインストールし、テストと本番・開発両環境のバンドル確認を実行できます。

```sh
npm ci
npm test
npm run check
```

テストは一時的な署名鍵を生成し、APNs の応答をローカルで代行します。最後の統合テストは Miniflare がループバックアドレスで待ち受けるため、ローカルポートを開ける環境で実行してください。`npm run check` は Wrangler の dry-run です。どちらの確認にも Apple や Cloudflare のアカウントは不要です。

## 検証の入口

| 実装 | 確認できること |
| --- | --- |
| [src/index.js](src/index.js) | `POST /push` で登録済み端末間の Offer・Answer と登録応答を、`POST /exchange/notify` で招待に基づく登録・接続要求と応答を検証します。許可証と送信者の Ed25519 署名、宛先環境、期限、要求サイズを照合します。 |
| [src/apns.js](src/apns.js) | Apple の署名鍵で ES256 プロバイダートークンを生成し、宛先の環境に応じて本番または Sandbox の APNs に送ります。生成したトークンは Worker インスタンスのメモリで最長45分間再利用します。 |
| [src/push-limit.js](src/push-limit.js) | 宛先の環境、トピック、端末トークンから SHA-256 ハッシュを作り、Cloudflare のレート制限に渡します。制限超過時は 429、制限サービスの障害時は 503 で送信を止めます。 |
| [test/](test/) | 本番と Sandbox の分離、署名・期限・返信先の検証、APNs 宛先と通知内容、サイズ制限、宛先別レート制限を確認できます。通知の文言は [アプリの日英の翻訳](../shared/JIKA/) と照合します。 |

Worker が扱う平文には、通知先の端末トークン・トピック・環境、署名検証用の公開鍵、要求の種類や有効期限が含まれます。Mac に表示する接続要求に端末名が指定された場合、その名前も Worker と APNs に渡ります。暗号化と復号の実装は iOS・Mac 側のソースで確認できます。署名は許可証と宛先の対応を検証します。APNs トークンの所有権が Apple によって証明されるわけではありません。

この実装にはメッセージやセッションを保存するデータベースはありません。宛先別の頻度カウンターは Cloudflare が管理します。`observability.enabled` は `false` です。Cloudflare・Apple のインフラ側でのログの扱いは、このソースから検証できる範囲の外です。

## 設定の範囲

[wrangler.jsonc](wrangler.jsonc) は独立した環境用の設定例です。実際のゾーン、Worker 名、レート制限の名前空間は例示値に置き換えています。既存デプロイの Durable Objects 削除履歴は省略しています。両環境の宛先制限は 60 秒に 10 回で、実行時に Durable Objects、KV、D1 のバインディングは使いません。ゾーン側の送信元 IP 制限は Cloudflare 側で管理する別設定です。

通知先のアプリを検証するため、JIKA の公開 Bundle ID はそのままです。独自の環境に配備する場合は、自分が管理するドメイン・アプリのトピックに合わせ、環境ごとに `APNS_KEY_ID`、`APNS_TEAM_ID`、`APNS_PRIVATE_KEY` を Worker Secrets に設定してください。
