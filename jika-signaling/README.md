# JIKA交換サーバー（独自運用版）

JIKAの接続情報を交換するサーバーです。iCloudやプッシュ通知（APNs）の代わりに使えます。自分の Cloudflare アカウントで Workers と Durable Objects を使って運用できます。VPS 向けの Node.js 版も同梱しています。

**0.7.0 · MIT**　[Cloudflare Worker への公開手順](CLOUDFLARE.md)、[JIKA での設定・初回登録](INTEGRATION.md)、[宛先の決まり方・交換内容・ホスト不在時の動作](FLOW.md) を参照してください。Mac で「独自交換サーバー」を設定し、相手側で招待の URL を確認すると、JIKA交換サーバーを経由せずに初回登録から接続まで行えます。既存の v1 サーバーでも利用できます。配布物に JIKA 本体、公式の運用設定、アカウント情報や秘密鍵は含みません。

**English**　[Deploy a Cloudflare Worker and pair your devices](CLOUDFLARE.md). Choose your server on the Mac and confirm the URL in the QR code or invitation code on the other device. Pairing and connection details, including optional Trickle ICE updates, are encrypted between devices. If both devices also enable push and have a destination, they exchange encrypted push destinations and grants after approval. Disable push and iCloud before issuing an invitation to use only your exchange server for pairing. Session traffic normally travels directly between devices. The receiving Mac can use a separately configured TURN service if direct ICE fails. Existing v1 servers work without changes.

| 知りたいこと | 参照先 |
|---|---|
| サーバー費用と構成を比較する | [Cloudflare と VPS の試算](COST.md) |
| 自前の互換サーバーやクライアントを作る | [通信仕様 v1](PROTOCOL.md) |
| 新しい端末を登録する・登録済みの端末で使う | [組み込み方と実機確認](INTEGRATION.md) |

## 何がサーバーを通るか

1. 初回登録では受け側の Mac が相手1台だけに有効な招待を発行します。登録用公開鍵や承認情報を端末間で署名・暗号化し、両画面の照合コードを確認します。 両端で通知も設定する場合は、双方の承認後に暗号化した通知先と送信許可も交換します。
2. 登録後、受け側の Mac は独自交換サーバーでは1本、JIKA交換サーバーでは接続を受け付ける登録端末ごとに1本の WebSocket（WSS）で待ち受けます。
3. 発信する iPhone や別の Mac は、接続するときだけ同じサーバーに WSS を開きます。Mac は許可した相手の Offer を検証して、受領確認と Answer を返します。
4. 両端とサーバーが対応していれば、候補の収集が終わる前に応答できます。後から見つかった候補を同じ WSS で暗号化して送り、候補交換が終わると発信側の WSS を閉じます。従来版が含まれる場合は候補をまとめて交換し、応答時に閉じます。
5. 双方は WebRTC で通常は直接通信します。受信側 Mac に独自の TURN サーバーを設定した場合、直結失敗後にそのサーバー経由での接続を試せます。待ち受ける Mac の WSS は次の要求に備えて残ります。

APNs のサーバー、Apple の認証鍵、開発者のアカウントやサービスは、この交換には不要です。ターミナル、映像、音声、ファイル、ブラウザの通信は扱いません。交換サーバー自体には TURN、オフラインのメッセージ預かり、ユーザー検索の機能はありません。Mac がスリープ中、アプリが終了中、またはネットワークが直接通信を許さない場合は接続に失敗し得ます。

## 最初の動作確認

Node.js 24 以降と npm を用意し、このディレクトリで実行します。試験用の鍵は配布フォルダーの外に生成します。以下は macOS / Linux の例です。

```sh
npm ci
npm test
KEYDIR=$(mktemp -d)
ROOM=$(node tools/keys.js new "$KEYDIR/test-mac.pem")
printf '公開鍵 %s\n試験用の鍵の保管先 %s\n' "$ROOM" "$KEYDIR"
export SIGNAL_URL=ws://127.0.0.1:8787/v1/signal
export JIKA_ROOMS="$ROOM"
npm start
```

起動したまま、同じディレクトリの別のターミナルで次を実行します。ファイル名の前のパスを上で表示された保管先に置き換えてください。

```sh
node tools/smoke.js ws://127.0.0.1:8787/v1/signal /path/to/test-mac.pem
node tools/smoke.js ws://127.0.0.1:8787/v1/signal /path/to/test-mac.pem --trickle
```

`OK` が出ると、待ち受けの認証、Ping、接続要求、受領確認、応答、切断まで成功です。2行目は追加の候補を双方向で転送できることも確かめます。ダミーのデータを使い、実際の WebRTC 接続は行いません。**このコマンドは同じ鍵で待ち受け中の接続を置き換えます。専用の試験鍵だけを使ってください。** 終了は起動側で Ctrl+C を押します。使い終わった試験公開鍵は運用設定から外してください。

## Cloudflare に自分用のサーバーを置く

[Cloudflare Worker への公開手順](CLOUDFLARE.md) では実際の Mac から公開鍵をコピーするところから説明します。以下は [Wrangler](https://developers.cloudflare.com/workers/wrangler/) を使い、JIKA なしで試験鍵から動作確認する場合の手順です。APNs 用とは別の Worker 名、ホスト名、DO 名前空間を使用してください。Cloudflare アカウント自体は共用できます。

1. `npm ci` の後、`npx wrangler login` で自分のアカウントにログインします。
2. `cp -n wrangler.jsonc wrangler.local.jsonc` で手元の設定を作り、コピーしたファイルを編集します。`name` は未使用の Worker 名にします。`vars.SIGNAL_URL` は実際に使う正規の URL、例えば `wss://jika-exchange-server.your-subdomain.workers.dev/v1/signal` にします。独自ドメインならそのホスト名を指定し、別途ドメインを Worker に割り当てます。
3. `vars.JIKA_ROOMS` に試験用の**公開鍵**を設定します。複数ならカンマで区切ります。秘密鍵、パス、APNs トークンは記載しません。`ratelimits` の `namespace_id` は同じアカウントの別用途と重複しない数字の文字列にします。`new_sqlite_classes` と `ROOMS` の設定を維持してください。
4. まず下の1行目でバンドルとバインディングを確認します。2行目を実行すると自分の Cloudflare に公開され、利用量に応じた料金が発生し得ます。

```sh
npx wrangler deploy --config wrangler.local.jsonc --dry-run
npx wrangler deploy --config wrangler.local.jsonc
```

5. 設定した WSS の URL と手元の試験用秘密鍵ファイルを `node tools/smoke.js` に渡して確認します。実運用に移るときは許可する Mac の専用公開鍵に入れ替え、同じ設定ファイルで再デプロイします。登録端末の設定方法は [JIKA での使い方](INTEGRATION.md) を参照してください。

配布時のテンプレートでは許可リストと発行者の両方が空です。このままでは接続を受け付けません。`npm run check` はテンプレートのビルド確認だけを行います。`npm test` は Cloudflare のローカル実行環境でも通信を試験します。いずれも公開操作はありません。

## VPS または既存のサーバーに置く

本番用依存パッケージは `ws` だけです。外部からは HTTPS 対応のリバースプロキシを通し、Node.js は同じマシンの IPv4 ループバックに限定します。

```sh
npm ci --omit=dev
export SIGNAL_URL=wss://signal.example.org/v1/signal
export JIKA_ROOMS='ここをMacの専用公開鍵に置換'
export PORT=8787
npm start
```

公開名を自分のドメインに置き換え、DNS を設定します。以下は [Caddy の設定例](https://caddyserver.com/docs/caddyfile/directives/reverse_proxy) です。WebSocket Upgrade と元の Host を渡し、外部に 8787 番ポートを開けないでください。

```caddyfile
signal.example.org {
    reverse_proxy 127.0.0.1:8787
}
```

専用の非特権ユーザーで起動し、OS のサービス管理で再起動を設定してください。初期構成は1プロセスです。Node.js 側は無通信が180秒続くと接続を解放します。プロキシ側のアイドル制限も Ping 間隔より長くします。

## 鍵とアクセス制御

- `SIGNAL_URL` は両端が署名対象に含めます。`wss://ホスト名/v1/signal` の形式を使い、末尾のスラッシュ、クエリー、既定ポート `:443` は付けません。平文の `ws://` が使えるのは開発時の `127.0.0.1` だけです。
- `JIKA_ROOMS` は待ち受けを許す Mac の公開鍵一覧です。Mac 自身が接続後、発信を許可する端末の専用公開鍵を最大64件登録します。両端とも接続ごとに専用の鍵の所持を証明します。JIKA の登録用公開鍵やペアリングコードをこの変数に入れないでください。
- `node tools/keys.js public FILE` で専用 PEM の公開鍵だけを表示できます。`new` は既存ファイルを上書きしません。秘密鍵ファイルは暗号化されていないので、運用鍵は安全な保管先に置きます。
- 小規模な個人利用では許可リストが簡単です。Worker の[環境変数の上限](https://developers.cloudflare.com/workers/platform/limits/)は1変数5 KB なので、おおむね100台を超える運用には次の発行方式を推奨します。

### 任意の運用者発行パス

運用者の手元で専用の発行鍵を作ります。表示された**公開鍵だけ**を `JIKA_ISSUER` に設定します。パス必須の運用なら `JIKA_ROOMS` は空にします。許可リストにある Mac はパスなしで入れます。

```sh
node tools/keys.js new /secure/path/issuer.pem
node tools/keys.js issue /secure/path/issuer.pem wss://signal.example.org/v1/signal "$ROOM" 30
```

2行目は指定した Mac の部屋に30日間使えるパスを発行します。発行可能な期間は1〜365日です。Mac と許可する発信端末の両方に、信頼できる経路で渡します。試験時は `JIKA_PASS` 環境変数で疎通確認コマンドに渡せます。公開リポジトリ、URL、通常のアクセスログに残さないでください。発行鍵をサーバーへ配置する必要はありません。

パスは新規接続時に確認され、有効期限内に再利用できます。期限が切れても接続済みのソケットは自動では切れません。発信端末を外すときは Mac 側の許可を取り消し、更新した一覧で待ち受け直します。ルームを廃止する場合は許可リストからの削除と既発行パスの扱いの両方を確認してください。パスごとの即時失効台帳はありません。

### サーバーの利用許可と端末の招待の違い

**JIKA交換サーバー** は、運営者への事前申請や利用パスなしで使えます。登録済みの端末は、端末の組み合わせと方向ごとに同じ専用鍵を生成できます。**独自交換サーバー** では運営者が Mac の公開鍵を許可リストに追加するか、利用パスを発行できます。サーバーを一般開放すると第三者の利用も運用者の利用枠や料金に影響します。[通信仕様](PROTOCOL.md) の公開用設定は配布テンプレートでは無効です。

**初回登録の招待** は両サービスとも受け側の Mac が発行します。1枚の QR・招待コードにつき1台、発行から最長5分間です。Mac が最初の有効な登録要求を受けると、その試行に限って照合と承認を進めます。登録完了・中止・失効後に別の端末を登録するには新しい招待を発行してください。同じサーバーで別々の Mac が同時に招待できます。各端末が登録できる相手は合計64台です。1つの部屋で発信側が同時に開ける短い接続は最大16本で、別途、接続頻度の制限もあります。これらは QR の利用回数とは独立しています。 招待に含まれる一時鍵と Mac の通知先（通知が利用可能な場合）は、招待を受け取った人が読めます。信頼できる経路で本人にだけ渡してください。

## プライバシーと制限

- **暗号化して通るもの**　初回登録時の公開鍵と承認情報、両端で通知も設定する場合の通知先と相手専用の送信許可、接続時の IP アドレスやポートの候補、接続用の一時的な認証情報などが入った Offer と Answer、追加の候補と収集終了の通知。JIKA交換サーバーは宛先に中継するだけで、JIKA のサーバープログラムは本文や接続履歴を保存しません。未着分の保管や後からの配信も行いません。
- **配送時に見えるもの**　送信元 IP、時刻、通信量、交換専用の公開鍵と署名、配送時の認証に使う乱数や要求 ID、受領確認、追加送信の有無や回数など。運営者は、登録要求と承認確認などを共通の配送先と招待用公開鍵で関連付けられます。端末名、招待 QR の内容そのもの、端末の秘密鍵は渡しません。APNs の通知先と送信許可は暗号文の中にだけ入ります。実際に通知を使うときは、別の通知ゲートウェイと Apple が配送先を扱います。独自交換サーバーで利用パスを使う場合は、そのサーバーに送ります。
- **一時的な処理**　接続中は公開鍵や許可する相手などの配送情報を WebSocket に関連付け、休止中も保持します。未認証の接続と発信側の交換には30秒の期限があり、待ち受けは接続中続きます。期限管理用のアラーム時刻や利用回数の制限に必要な状態も扱います。30秒はログの保存期間を意味しません。
- **運用者の範囲**　Worker の Observability は既定で無効です。[Cloudflare](https://www.cloudflare.com/privacypolicy/) などのインフラ事業者は、配信や不正利用対策のために通信のメタデータを処理・保管する場合があります。自前運用では運用者がログやプロキシの設定も確認し、利用者に説明してください。

本物の JIKA の接続情報かどうかを検証するのは端末です。サーバーは暗号文の形式、サイズ、送り先、回数を制限します。任意の通信を中継する API はありません。互換実装でも署名や権限の検証を省略しないでください。

## ライセンス

この配布物は [MIT License](LICENSE) です。著作権表示と許諾文を保持してください。JIKA 本体のソース、第三者の依存パッケージにはそれぞれの条件が適用されます。
