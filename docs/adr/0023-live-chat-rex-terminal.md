# ADR-0023: 録音中のチャットを、Rex の端末の Claude Code でも答えられるようにする

## Status

Accepted — 2026-12-22。[ADR-0021](0021-live-chat-herdr-terminal.md) の方式に、端末のアプリの選択肢を1つ足す。ファイルでの受け渡し、フォルダの確認への答え方、道具の扱い、許可待ちの見せ方は ADR-0021 のままである。

## Context

利用者は Rex でも Claude Code を使う。Rex の端末は、付属の命令 `rex` で操作できる。2026-12-22 に、この Mac の Rex 1.0.1 と Claude Code 2.1.354 で、環境変数を `HOME` と `PATH=/usr/bin:/bin` だけにして確かめた。

- `rex block call program_status` が、Claude Code の状態（`working`、`blocked`、`done`、`idle`）と、待っている理由を返す。フォルダの確認では `blocked` と `trust this folder` になり、Herdr と同じ手順で答えられた。
- `hc get` と違い、終わった番の数は返さない。
- 状態の変化を待つ命令は無い。`rex wait` が待つのは端末の終了である。
- 起動してすぐ失敗したプログラムのタブは、開いたまま残る。正常に終わったプログラムのタブは閉じる。

## Decision

- 設定の「Claude Codeを動かす場所」に「Rexの端末」を足す。`rex` が見つからない時は、選んであっても「アプリの中」で動かす。
- `rex` は、`~/Library/Application Support/com.superlogical.rex` の現在の版、`/Applications/Rex.app` の中の順に探す。
- チャットの処理（`TerminalChat`）は Herdr と共通にし、端末の操作だけを `HerdrCLI` と `RexCLI` に分ける。フォルダは `Application Support/Kikimimi/RexChat` で、Herdr とは別にする。
- 端末は、この Mac の Rex.app が開いているセッションに、フォーカスを移さずに新しいタブとして開く。アプリが無ければサーバーの最初のセッションを使い、セッションが1つも無ければ作る。
- 端末のブロックに `kikimimi-chat` のラベルを付ける。アプリが異常終了して残った端末は、このラベルで探して閉じる。タブではなくブロックを閉じるので、利用者が同じタブに足したペインは残る。
- 番の終わりは、状態が `working` から `done`、`idle`、`error` に変わった時として、アプリが数える。状態は0.3秒おきに見る。
- 「Rex で確認する」は、`rex focus` でそのタブを選び、Rex.app を前に出す。
- 「（端末）で使うモデル」の設定は Herdr と共有する。どちらも利用者のアカウントの Claude Code だからである。保存の鍵は `liveChatHerdrModel` のまま変えない。

## Consequences

- ADR-0021 の Consequences は、Rex でも同じである。
- Rex.app が複数のセッションを開いている時、どれを表示しているかは分からない。別のセッションを表示していると、「Rex で確認する」はそのセッションのタブを選ぶが、画面は切り替わらない。セッションの切り替えには、既定で切れている Rex の Remote Control が要る。
- 0.3秒より短い番は数え損ねることがある。回答のファイルは読めるので、影響するのは何も書かずに終わった番だけで、その時は時間切れとして扱う。
- `rex` の JSON の形に頼っている。
