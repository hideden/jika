# JIKA 公式サイト

[日本語](https://jika.hideden.dev/)と[英語](https://jika.hideden.dev/en/)のトップページ、画像、キーボードデモは `dist/` にあります。ローカルで表示するには、このディレクトリで次のコマンドを実行し、ブラウザで `http://localhost:8000/` を開きます。

```sh
python3 -m http.server 8000 --bind 127.0.0.1 --directory dist
```

## 使い方とサポートの更新

新機能はトップの案内と `docs/#whats-new` に載せ、詳しい操作手順へリンクします。`support/` には症状別の対処と問い合わせ先をまとめています。`dist/` の日本語版と `dist/en/` の英語版を一緒に更新し、変更したページの `sitemap.xml` の日付も更新します。

ガイドの検索は `assets/help.js` がページ内の見出しと本文を読み取ります。本文にない検索語は該当する `details` の `data-search` に追加できます。アプリからのリンクや言語切り替えに使うため、既存の `id` は残し、新しい項目にも両言語で同じ `id` を付けます。

公開前に `python3 check-links.py` を実行すると、サイト内のリンク先、両言語の `id` の対応、配布ファイル名と一覧の対応をオフラインで確認できます。

## アクセス解析タグを追加させない設定

`dist/_headers` では、トップと末尾が `/` の各ページに `Cache-Control: public, no-transform, max-age=0, must-revalidate` を指定しています。[Cloudflare Web Analytics の自動挿入](https://developers.cloudflare.com/web-analytics/get-started/)を防ぎ、ブラウザには引き続き更新の確認を求めます。新しい HTML ページを末尾が `/` 以外の URL で公開するときは、そのパスにも同じ設定を追加してください。

公開後はブラウザのネットワークタブで、トップやガイド、接続診断の比較ページを再読み込みし、`static.cloudflareinsights.com` や `/cdn-cgi/rum` への通信がないことを確認します。

## 接続診断

日本語は `/nat/`、英語は `/en/nat/` で開けます。どちらもアプリに同梱する `shared/JIKA/nat-check.html` と同じファイルです。比較は利用者のブラウザ内で動作します。入力内容をサーバーに送るフォームや分析用スクリプトはありません。

アプリ側のページを更新するときは、JIKA のソースのルートで以下のようにして、両言語のファイルに同じ内容を反映します。

```sh
cp shared/JIKA/nat-check.html website/dist/nat/index.html
cp shared/JIKA/nat-check.html website/dist/en/nat/index.html
```

両言語のファイルがアプリと一致するかは、リポジトリのルートで確認できます。

```sh
cmp shared/JIKA/nat-check.html website/dist/nat/index.html
cmp shared/JIKA/nat-check.html website/dist/en/nat/index.html
```

## 公開

Cloudflare Workers Static Assets は `dist/` 全体を配信します。公開済みの Mac 版 ZIP のファイル名と SHA-256 は [downloads.sha256](downloads.sha256) に記録しています。次のコマンドは不足している ZIP を公式サイトから取得し、すべてのハッシュが一致したらサイトを公開します。手元に保管した配布版は、先に同名で `dist/downloads/` に置いても検証できます。

```sh
./restore-downloads.sh && npx wrangler@4.168.0 deploy --config wrangler.jsonc
```

新しい Mac 版を追加するときは、公証済みの配布 ZIP を `dist/downloads/` に置き、そのファイル名と SHA-256 を一覧に追記します。`dist/index.html` と `dist/en/index.html` のダウンロードリンク、ビルド番号、表示サイズを更新してから上のコマンドを実行します。既存の行を残すと以前の直接リンクも引き続き利用できます。

## JIKA 1.4.0 のソースと配布ファイル

- [1.4.0](https://github.com/hideden/jika/tree/1.4.0) は iPhone・iPad 版 173 と Mac 版 158 に対応します。公式ダウンロードは [JIKA-1.4.0-build158-macOS.zip](https://jika.hideden.dev/downloads/JIKA-1.4.0-build158-macOS.zip) です。
- [TURN の設定](https://jika.hideden.dev/docs/#turn)は接続先の Mac だけで行います。[Cloudflare Realtime](https://jika.hideden.dev/docs/#turn-cloudflare)、[カスタムサーバー](https://jika.hideden.dev/docs/#turn-custom)、[接続経路の確認](https://jika.hideden.dev/docs/#turn-check)、[トラブルシューティング](https://jika.hideden.dev/support/#turn)はそれぞれの見出しに直接リンクできます。
- 登録や接続情報の交換については[交換サーバー](https://jika.hideden.dev/docs/#exchange-server)と[独自交換サーバー](https://jika.hideden.dev/docs/#custom-server)、情報の扱いについては[交換サーバーのポリシー](https://jika.hideden.dev/privacy/#signal)と[TURN のポリシー](https://jika.hideden.dev/privacy/#turn)を参照してください。

### 以前の配布物

- [1.3.0](https://github.com/hideden/jika/tree/1.3.0) は iPhone・iPad 版 172 と Mac 版 156 のソースです。
- [1.3.1](https://github.com/hideden/jika/tree/1.3.1) は Mac 版 157 のソースです。交換サーバーとの通信が切れたときにアプリが終了することがある問題を修正しました。
- `JIKA-1.3.1-build157-macOS.zip` と旧リンクの `JIKA-1.3.0-build156-macOS.zip` は、どちらも修正版 157 を配信しています。両ファイルの SHA-256 が同じなのはこのためです。調査時にはアプリ本体またはログに表示されるビルド番号を確認します。
