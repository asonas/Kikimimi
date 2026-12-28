# ADR-0024: 録音後の相手側の声に仮の話者名を付ける

## Status

Accepted — 2026-12-24。

## Context

相手側の Track には、複数の人の発言が入る。同じ「相手」の表示では誰が話したかを読み分けにくい。音声を外部に送らず、利用者が必要な時だけ使える形にする。

## Decision

- asonas が SpeakerKit（pyannote）と、有効にした時だけモデルを取得する方式を選んだ。既定は切にする。録音後の書き起こしの相手側だけに声を付ける。SpeakerKit の公開版は音声ファイル全体をまとめて分ける。録音中の話者つき文字起こしは Argmax の有償版の機能なので、録音中には付けない。
- 声は Segment の任意の `voice` に番号として持ち、「相手A」などの仮の話者名で表示する。声が違う Segment は同じ表示行にまとめない。手修正した文と Lock はそのままにし、その行が受け持つ Segment の声を使う。
- 付け替えは `edits.jsonl` に追記する。統合も分割も「Segment の id の列に声を付ける」同じ記録で表す。統合は該当する声の全 Segment、分割は選んだ行の Segment に付ければよく、取り消し、Markdown の更新、退避も既存の Edit の仕組みを使える。
- 再書き起こしでは Segment の id が入れ替わり、以前の付け替えは効かなくなる。声の番号も変わるので、以前の変更を別人に付けるのを防ぐためである。手修正した文は従来の Lock の規則で残す。
- モデルが無い時も、声の分離に失敗した時も、声なしで文字起こしを保存し、理由を残す。録音後の処理を待たせず、自動の要約も止めない。取得するのは設定をオンにした操作と、明示したダウンロード・再試行だけである。
- 読み込みと実行には、ほかのモデルと共通の `ModelSlot` を使う。処理を取り消しても、実際にモデルを降ろすまで slot を返さない。
- モデルは `argmaxinc/speakerkit-coreml` の revision `556fc52a13327837688f02289457cded017802e9` に固定する。segmenter と embedder は `pyannote-v3/W8A16`、PLDA は `pyannote-v4/W32A32`。取得は 11,243,231 バイトで、同梱しない。導入の印には revision とフォルダを残し、重みの存在と合わせて準備完了を判定する。
- `segments.json` の schemaVersion は 2 のままにする。声と出所は任意のキーで、以前の版は無視できる。`edits.jsonl` の声の変更も、以前の版では replace も revert も無い行として無視できる。

SpeakerKit は macOS 13 以降で動き、Kikimimi の対象である macOS 15 以降・Apple Silicon の範囲に収まる。モデルと元の重みのライセンスは次の通り。SpeakerKit のコードは WhisperKit パッケージの一部で、MIT である。

| 対象 | ライセンス | 出所 |
| --- | --- | --- |
| Argmax の SpeakerKit Core ML models | CC BY 4.0 | https://huggingface.co/argmaxinc/speakerkit-coreml |
| pyannote/segmentation-3.0 | MIT | https://huggingface.co/pyannote/segmentation-3.0 |
| WeSpeaker の VoxCeleb 話者埋め込み | CC BY 4.0 | https://github.com/wenet-e2e/wespeaker |
| VBx の PLDA | Apache-2.0 | https://github.com/BUTSpeechFIT/VBx |

Core ML モデルは元の重みを変換した物で、Kikimimi は変更しない。帰属とライセンスの案内を NOTICE に載せる。

## Alternatives

- 統合を声の番号の対応表として持つ。再書き起こしで番号が変わると別人をまとめるため、採らない。
- `speakers.json` を別に持つ。`transcript.md` が古いかの判定、書き出しの判定、退避の規則を二重に持つ事になるため、採らない。
- モデルの準備を待つ。録音後の書き起こしが止まるため、採らない。

## Consequences

一つの Segment に二人の発言が入ると、重なりの合計が長い方の声になる。Cohere は35秒までの窓なので粗い。録音後のモデルには Whisper を勧める。Cohere については、声が変わる所で区切るよう ADR-0026 で改めた。

音声全体をメモリに読む。16 kHz の Float で1時間約230 MBになる。開発機での実測（2026-12-24、合成音声の3人の会話を繰り返した1時間の音声、ほかの処理と並行）では、導入の確認と声の分離を合わせて約80秒、テストのプロセスの最大メモリは約1.3 GBだった。

同じ会話の44秒だけの音声では、3人のうち1人の二つの発言が別の声に分かれた。1時間に繰り返した音声では3人に分かれた。短い録音では一人が複数の声に分かれる事があり、統合で直す。実際の会議の複数の話者での精度は確かめていない。

モデルは約11 MBで、設定には削除の操作を設けない。同じ人が別の録音で同じ名前になるとは限らない。仮の話者名は本人の識別ではなく、録音の中で読み分けるための物である。
