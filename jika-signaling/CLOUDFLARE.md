# Cloudflare で独自交換サーバーを運用する

English instructions follow the Japanese guide.

受け側の Mac と、操作する iPhone、iPad または別の Mac を用意します。未登録の端末同士でも独自交換サーバーだけで登録と接続情報の交換ができます。独自ドメイン、APNs の鍵、開発者のアカウントは不要です。Cloudflare の Workers と SQLite Durable Objects を使います。[利用量と料金の目安](COST.md) も確認してください。

## 1　配布物を展開する

Node.js 24 以降と npm を用意し、このファイルと `package.json` がある `jika-exchange-server` フォルダで実行します。

```sh
node --version
npm ci
npm test
npx wrangler login
npx wrangler whoami
cp -n wrangler.jsonc wrangler.local.jsonc
```

ブラウザで自分の Cloudflare アカウントへのアクセスを許可します。複数のアカウントがある場合は対象を確認し、必要に応じてローカル設定のトップレベルに `account_id` を指定します。既存の `wrangler.local.jsonc` は上書きしません。

## 2　接続先の名前を決める

Cloudflare の Workers & Pages で自分の `workers.dev` サブドメインを確認します。初めて使う場合は先に作成します。[Cloudflare の手順](https://developers.cloudflare.com/workers/configuration/routing/workers-dev/)

| 設定項目 | 記入例 |
|---|---|
| 未使用の Worker 名 | `home-jika` |
| 自分のサブドメイン | `my-account.workers.dev` |
| Mac に入力するホスト名 | `home-jika.my-account.workers.dev` |
| `SIGNAL_URL` | `wss://home-jika.my-account.workers.dev/v1/signal` |

以下では `my-account` を自分の値に置き換えます。自分のドメインを使うときは [Custom Domain](https://developers.cloudflare.com/workers/configuration/routing/custom-domains/) を割り当て、初めからその URL で設定します。交換先 URL を変えると使用する鍵も変わります。

## 3　Mac から専用の公開鍵を取り出す

1. 両端の JIKA で「設定 → 接続設定」を開き、「交換サーバー」をオンにします。
2. 両方で **独自交換サーバー** を選びます。選んだ時点で JIKA交換サーバーは使われません。
3. 受け側の Mac の「サーバーURL」に手順2のホスト名を入力し、「このサーバー用の公開鍵を表示」→「公開鍵をコピー」を押します。43文字の公開鍵です。公開が終わるまで設定画面を開いておきます。

ここで必要なのは Mac が生成した専用の公開鍵だけです。端末の指紋、設定コード、通知トークン、秘密鍵は使いません。

## 4　手元の設定を編集して公開する

`wrangler.local.jsonc` の既存の `name` と `vars` を次の例に合わせます。例の名前、URL、公開鍵は必ず置き換えてください。ファイルの残りは維持します。

```json
{
  "name": "home-jika",
  "vars": {
    "SIGNAL_URL": "wss://home-jika.my-account.workers.dev/v1/signal",
    "JIKA_ROOMS": "ここにMacからコピーした43文字の公開鍵",
    "JIKA_ISSUER": ""
  }
}
```

- `durable_objects` の `ROOMS`、`migrations` の `new_sqlite_classes`、`ratelimits` の `UPGRADES` が必要です。同じアカウントでほかの Rate Limiting バインディングを使っている場合は `namespace_id` の重複を避けます。
- `JIKA_ROOMS` は複数台ならカンマ区切りです。専用の公開鍵の許可リストを使うため、利用パスは不要です。両方の変数が空のままでは接続を受け付けません。`JIKA_ADMISSION` は追加しません。
- 開発用と本番用を分けるときは、Worker 名、URL、専用公開鍵、制限の名前空間をそれぞれ分けます。`wrangler.local.jsonc` を公開リポジトリに含めないでください。

```sh
npx wrangler deploy --config wrangler.local.jsonc --dry-run
npx wrangler deploy --config wrangler.local.jsonc
```

1行目はローカル確認、2行目は公開操作です。公開後はアクセスに応じて Cloudflare の利用枠を消費します。出力されたホスト名と手順2で決めたホスト名が一致することを確認します。

## 5　未登録の端末を招待する

1. 受け側の Mac で「URLを保存」を押します。「交換サーバー」がオンなら、登録済みの端末からの接続を自動で待ち受けます。初めての登録では「待ち受け対象の端末がありません」と表示されても、そのまま次に進めます。
2. 操作する端末でも「交換サーバー」をオンにします。既定のサーバーとして使う場合は同じ URL を保存します。招待からこの Mac だけの URL を読み取ることもできます。独自交換サーバーだけで登録したいときは、発行前に両端のプッシュ通知と iCloud をオフにします。
3. Mac の「このMacを共有 → 新しい端末を追加」から QR か招待コードを発行します。操作側で「新しいMacに接続」を開き、5分以内に読み取るか貼り付けてください。QR とそこからコピーした招待コードを合わせて1台限りです。通知先がある場合は招待に含まれるため、相手だけに渡します。
4. Mac と URL を確認して「登録をリクエスト」を押します。手順4の許可リストを使う場合、利用パスは空欄です。両画面で照合コードが全組一致したときだけ、Mac で「一致しているので承認」、相手の端末で「一致しているので登録する」を押します。Mac の「アクセス許可」で許可する操作を選びます。別の端末を登録するには「次の端末を招待」を押します。複数の Mac から同じ Worker に別々の招待を同時に出せます。
5. 登録した Mac の設定が自動で保存されます。ホームに戻り、iPhone・iPad は登録先の長押し、別の Mac は接続先の画面から「交換サーバーで接続」を選びます。通常のタップでは利用可能なローカル直結が優先されます。 両端が通知を使える場合、承認後に通知先と送信許可を端末間で暗号化して交換します。受領確認がない場合に使う通知は別の公式通知ゲートウェイを通ります。

## 6　登録済みの Mac の交換先を変更する

再登録は不要です。両端で同じ独自交換サーバーの URL を保存したうえで、受け側の Mac の「このMacの待ち受け」から「登録済み端末用のQRと設定コード」を開きます。発信側の「接続設定 → Macの交換先を追加」で QR を読むか設定コードを貼り付け、Mac とホスト名を確認して保存します。この操作は初回登録の招待とは別です。

「交換サーバー」をオフにすると発信と待ち受けが止まり、この経路で開始した接続も終了します。オンに戻すと保存した設定で再開します。STUN やほかの経路の通信は各設定に従います。

## 困ったときと更新

| 症状 | 確認するところ |
|---|---|
| ブラウザで開いても画面が出ない | WebSocket 専用です。`/v1/signal` への通常の GET は 426、それ以外のパスは 404 です。未設定時は 503 になることがあります。 |
| 招待を読み取れない | 両端の JIKA を同じ環境の対応版に更新し、QR または招待コードを発行し直します。登録済み端末用の設定コードとは異なります。 |
| 接続を拒否された | 許可リスト、ホスト名、末尾の `/v1/signal` を確認します。既定ポート、末尾のスラッシュ、クエリーを付けません。 |
| 接続できない・受領確認がない | Mac が起きていて JIKA が待ち受け中か、同じ環境の JIKA か、端末登録が有効か確認します。登録済みの相手で受領確認も応答もなければ、発信端末は利用可能な iCloud か APNs の一方で再試行します。 |
| 応答は届くが直結できない | 接続診断で両方の回線を確認します。この Worker には中継機能がありません。必要なら受信側 Mac の「接続設定」で別途 TURN サーバーを設定します。 |
| アクセスを止めたい | 特定の端末からのアクセスを止めるには、Mac で相手の登録を解除します。Mac 全体を外す場合はその公開鍵を削除して再デプロイします。既存の接続を止めるには端末側で切断します。 |

0.7.0 の手順は QR・招待コードの統合と通知の設定に対応します。[交換の流れ](FLOW.md)も参照してください。初回登録は両端のアプリが処理します。既存の v1 サーバーを更新する必要はありません。0.4.0 からは両端が対応していれば Trickle ICE が自動で有効になります。候補を同じ WebSocket で追加送信するため、別のドメインやデータベースの設定は不要です。旧クライアントもこれまでどおり使えます。専用の試験鍵で検証する場合は、[README の疎通確認](README.md)のコマンドに `--trickle` を付けると双方向の候補転送を確認できます。

更新時は同じ Worker 名、URL と許可リストでテストとデプロイを繰り返します。Worker を更新すると待ち受けが一時的に切れることがあります。廃止する場合は両端の設定を変更してから、Cloudflare ダッシュボードで対象 Worker と紐づくルートを確認してください。

## English — deploy your own Cloudflare Worker

Pairing works with existing v1 servers. Update both apps to use a single invitation for pairing and optional push setup. Version 0.4.0 and later support Trickle ICE on the same WebSocket when both devices opt in. Older clients continue to exchange a complete offer and answer. No additional service or database is required. With a dedicated test key, add `--trickle` to the [smoke test](README.md) to verify that candidate updates travel in both directions.

1. Install Node.js 24 or later. In the extracted `jika-exchange-server` folder, run `npm ci`, `npm test`, `npx wrangler login` and `npx wrangler whoami`. Confirm the intended account.
2. Copy `wrangler.jsonc` to `wrangler.local.jsonc`. Pick an unused Worker name and find your account’s [workers.dev subdomain](https://developers.cloudflare.com/workers/configuration/routing/workers-dev/). For Worker `home-jika` and subdomain `my-account.workers.dev`, the endpoint is `wss://home-jika.my-account.workers.dev/v1/signal`. Substitute your own values.
3. On both devices, open **Settings → Connections**, enable **Exchange server**, and select **Custom exchange server**. On the receiving Mac, enter your hostname in **Server URL**, choose **Show public key for this server** and copy the 43-character public key. Leave Settings open until deployment finishes.
4. Edit the existing `name`, `vars.SIGNAL_URL` and `vars.JIKA_ROOMS` fields. Set `JIKA_ROOMS` to the copied public key. Use commas for multiple Macs. Leave `JIKA_ISSUER` empty and keep the bindings, SQLite migration and rate limit. Choose a unique rate limit namespace if you have other Workers. Never upload private keys or APNs credentials.
5. Run `npx wrangler deploy --config wrangler.local.jsonc --dry-run`. Check the output. Publish with `npx wrangler deploy --config wrangler.local.jsonc`. Cloudflare usage limits and charges apply.
6. Choose **Save URL** on the Mac. Enable the exchange server on the other device. The Mac listens automatically when **Exchange server** is on. For a **new device**, open **Share This Mac → Add a New Device** on the Mac and choose **Show QR Code** or **Issue Invitation Code**. On the other device, scan the QR code or paste its invitation code within five minutes. Verify the Mac and URL, leave the access pass blank for this allowlist and choose **Request pairing**. Each QR code pairs one device. Compare every group in the code and choose **Codes match, approve** on the Mac and **Codes match, pair devices** on the caller. To pair another device, choose **Invite another device** for a fresh QR code. Other Macs can issue separate invitations on the same Worker at the same time. Review Access Permissions on the receiving Mac. JIKA saves this server for the Mac. To pair using only your server, disable push and iCloud on both devices before issuing the invitation. Otherwise, a push-enabled invite includes the Mac’s push destination. Share it privately. If both devices support and enable push and have destinations, they exchange encrypted destinations and grants after both users approve. Actual push delivery uses the separate JIKA push gateway and Apple.
7. For **paired devices**, save the same server URL on both devices, then choose **QR and setup codes for paired devices** on the Mac. Choose **Add a Mac’s server** on the other device, scan or paste the setup code, check the Mac and hostname and save. No new pairing invitation is required.
8. Choose **Connect via exchange server** to test. A browser GET is not a WebSocket test.
9. If rejected, check the exact URL and allowlist. A changed hostname needs a new public key and setup code. If the answer arrives but the direct connection fails, check both networks. The Worker does not relay session data. You can configure a separate TURN server in Connection Settings on the receiving Mac. Turning off **Exchange server** stops listening and ends sessions started through the server. To revoke access for a device, unpair it. Update the allowlist and redeploy if you need to remove a Mac.
