# Kikimimi

オンライン面接の音声を、自分の声と相手の声を別々のトラックに分けて録音し、Mac の中で文字起こしする macOS アプリです。

- 録音と文字起こしはこの Mac の中で完結します。
- 文字起こしが終わったら、サイドバーの「チャット」で録音を選んで質問できます。録音詳細の「チャット」タブからも同じ履歴を開けます。
- 要約とチャットでは、同意を得てから文字起こし、メモ、URLなどを OpenAI に送ります。チャットでは質問と過去のやりとり、設定に応じて取得したページの本文も送ります。音声は送りません。録音中の要約では、設定に応じて Jev または OpenAI に更新の判定を依頼します。「設定」の「要約とチャット」で同意を取り消せます。
- 文字起こし、要約、チャット、参照URLを Markdown のノートとして書き出せます。アプリでチャットを消去した後も書き出したノートには残るため、必要に応じてノートを更新してください。

## インストール

Apple Silicon の Mac で、macOS 15 以降が必要です。

1. [最新のリリース](https://github.com/asonas/Kikimimi/releases/latest)から `Kikimimi.dmg` をダウンロードします。
2. DMG を開き、Kikimimi をアプリケーションフォルダへドラッグします。

新しいバージョンが出ると、アプリが起動中に知らせます。メニューの Kikimimi > アップデートを確認… からも確認できます。

## 開発

[mise](https://mise.jdx.dev/) と Xcode が必要です。

```bash
mise run test    # core/ のテスト
mise run build   # Debug ビルド
mise run app     # ビルドしたアプリを起動
```

リリースの手順は [docs/release.md](docs/release.md) にあります。

## ライセンス

[Apache License 2.0](LICENSE)
