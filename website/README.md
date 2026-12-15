# JIKA 公式サイト

[日本語](https://jika.hideden.dev/)と[英語](https://jika.hideden.dev/en/)のトップページ、画像、キーボードデモは `dist/` にあります。ローカルで表示するには、このディレクトリで次のコマンドを実行し、ブラウザで `http://localhost:8000/` を開きます。

```sh
python3 -m http.server 8000 --bind 127.0.0.1 --directory dist
```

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
