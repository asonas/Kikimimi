# 文字起こしのモデルを役割ごとに選ぶ（段階1の設計）

状態は実装済み（2026-12-08）。決定の理由は [ADR-0010](../adr/0010-transcription-model-per-role.md) に残した。以下は実装前の設計で、型の素描と手順はその時点の物である。今の形はコードを正とする。

モデル選択の計画のうち、段階1を扱う。段階1の中身は、モデルの型、設定と古い設定からの移行、役割ごとのエンジンの組み立てである。段階2の設定画面は、段階1の型が出す物（モデルごとの状態と導入、役割ごとの選択）までしか考えない。Cohere のエンジン本体はここでは書かない。境界と置き場所、重みについての未決事項だけを書く。

## 決まっている事

- 役割は2つある。録音中（Live transcript、`live.jsonl`）と、録音後（`segments.json`、書き起こしの正本）である。
- 選べるモデルは3つ。Whisper large-v3-turbo（WhisperKit、Core ML）、Cohere Transcribe 2 Nano（450M）、Cohere Transcribe 2（2B）。Cohere は MLX Swift で動かす。
- 既定は、録音中が Nano、録音後が Whisper。更新した既存の利用者も同じ既定になる。例外として、今の `Settings.liveTranscription == false` は「使わない」に移す。
- 録音中の選択は「使わない / Nano / 2B / Whisper」の1つにまとめ、`liveTranscription` の Bool を置き換える。
- 対象を macOS 15 以上の Apple Silicon に限る（今は macOS 14.0 でユニバーサル）。Cohere のための `#available` や `#if arch` の分岐は書かない。
- MLX は RecorderWhisper と同じく専用の SwiftPM ターゲットに置き、RecorderCore は MLX に依存しない。
- Cohere のエンジンは新しく書く。第三者の実装とその著作権表示はリポジトリに入れない。構造の根拠は、Cohere が Hugging Face で公開した参照実装と設定（Apache-2.0）とする。
- 2つのモデルを同時に載せない規則（ADR-0005、`ModelSlot`）は、全エンジンで保つ。

## 要約

統合した形は、モデルを主語にする。`TranscriptionModel` の1つのケースに、エンジンのインスタンスが1つだけ対応する。この対応は、起動時に組み立ての1つの網羅的な `switch` から作る。モデルの導入状態と導入の処理は、今と同じく `TranscriptionService` が1か所で持ち、モデルをキーにする。録音後のジョブは、始まる時点の録音後のモデルのエンジンで動き、出所もそのエンジンから書く。録音中は、録音を始める時に「使わない、または未導入なら nil」の1つの関数でエンジンを選ぶ。区切り方（Whisper の VAD、Cohere の窓）はエンジンの方針のまま残し、出所の `chunking` に記録する。`ModelSlot` は RecorderCore に移して公開し、組み立てで1つ作って全エンジンに渡す。導入時の読み込み（Whisper の prewarm、Cohere の変換）も、この枠の中で行う。

重みは、Cohere の原本（bf16）を固定したリビジョンと sha256 で取り、導入時に1回だけ 8-bit に変換して手元に置く案を勧める。根拠と代わりの案は「重みの入手元」に書いた。

## 1. 今の形

### 概要

書き起こしのポートは、すでにエンジンに依存しない。実装は `WhisperKitEngine` の1つだけで、録音後と録音中が同じモデルを共有している。設定は Whisper の variant 名（`modelVariant`）と、録音中のオン・オフ（`liveTranscription`）を持つ。モデルの状態は1つの `ModelStatus` で、`TranscriptionService` が持つ。録音中の書き起こしも、この1つの状態を見て動くかを決めている。

```mermaid
flowchart LR
  S["SettingsStore<br/>modelVariant, liveTranscription"] --> AE["AppEnvironment.live()"]
  AE -->|variant| W["WhisperKitEngine<br/>Transcriber + ModelProvider<br/>自分の ModelSlot を作る"]
  W -->|"transcriber:, models:"| TS["TranscriptionService<br/>model: ModelStatus, jobs"]
  W -->|"LiveWhisper.liveTranscriber(engine:)"| LT["LiveTranscription"]
  TS -->|"model == .ready"| H["Hooks.transcribingLive(enabled:)"]
  S -->|liveTranscription| H
  H --> RC["RecordingController"]
  TS -->|"segments.json の transcriber"| F[("Session フォルダ")]
  LT -->|"live.jsonl（出所なし）"| F
```

### 主な型

- `Transcriber`（`core/Sources/RecorderCore/Transcript/Transcriber.swift:24-34`）は、Session 単位のポートである。読み込み、Track の順、解放はアダプタの方針で、Core はエンジンの型を見ない。`identity(language:)` が `segments.json` の出所を返す。
- `ModelProvider`（`Transcriber.swift:37-40`）は、`status()` と `install(progress:)` だけを持つ。
- `LiveTranscriber`（`core/Sources/RecorderCore/Transcript/LiveTranscript.swift:7-11`）は、録音1回ごとに作る。`load`、発話ごとの `transcribe`、`unload` を持つ。出所を返すメソッドは無い。
- `TranscriberIdentity`（`core/Sources/RecorderCore/Transcript/Segments.swift:72-82`）は、`engine`、`engineVersion`、`model`、`language`、`chunking` の文字列を持つ。読む側のコードは無い（`rg` で確認）。
- `ModelStatus`（`core/Sources/RecorderCore/Readiness/Readiness.swift:32-38`）は、`notInstalled / downloading / optimizing / ready / failed` である。
- `ModelSlot`（`core/Sources/RecorderWhisper/WhisperKitEngine.swift:26-54`）は、RecorderWhisper の internal な actor である。`WhisperKitEngine` の init が既定値で作る（`WhisperKitEngine.swift:126`）。

### 録音後の書き起こし

1. 組み立て（`App/AppEnvironment.swift:98-100`）が、1つの `WhisperKitEngine` を `transcriber:` と `models:` の両方に渡す。
2. `TranscriptionService` は init で1回だけ `models.status()` を読む（`Transcriber.swift:145-153`）。
3. `schedule()`（`Transcriber.swift:208-225`）は、初期化前か導入中なら `.waiting(.modelNotReady)` にする。それ以外は純粋な `TranscriptionSchedule.next`（`Transcriber.swift:102-114`）に従う。
4. `run()`（`Transcriber.swift:231-275`）は、無音や欠けた Track を除き、固定の `transcriber` を呼ぶ。`SegmentsFile` に `transcriber.identity(language:)` を書く（`Transcriber.swift:261-262`）。エンジンが `.modelNotInstalled` を投げたら、`model = .notInstalled` に戻してジョブを `.queued` に戻す（`Transcriber.swift:270-272`）。
5. Whisper 側（`WhisperKitEngine.swift:143-172`）は、枠を取り、読み込み、remote、self の順に処理して解放する。区切りは WhisperKit の VAD（`core/Sources/RecorderWhisper/WhisperSession.swift:34`）で、出所の `chunking` は `"vad"`（`WhisperKitEngine.swift:139-141`）。

### 録音中の書き起こし

1. `Hooks.transcribingLive(with:enabled:)`（`core/Sources/RecorderCore/Lifecycle/RecordingController.swift:76-81`）が、`enabled()` が真の時だけ `live.begin(ref)` を呼ぶ。
2. 組み立ての `enabled` は `settings.liveTranscription && transcription.model == .ready`（`AppEnvironment.swift:110`）。録音後のモデルの状態で、録音中のモデルの可否を決めている。今は同じモデルなので問題にならない。
3. `begin`（`LiveTranscript.swift:260-319`）が `makeTranscriber()` で `LiveTranscriber` を作り（`:269`）、読み込み、発話ごとに書き起こし、確定した行を `store.appendLiveLine` で追記する（`:295`）。
4. `appendLiveLine`（`core/Sources/RecorderCore/Storage/SessionStore.swift:243-247`）は `LiveLine` をそのまま JSON Lines に書く。どのモデルの行かは残らない。`live.jsonl` を読み戻すコードは無い。

### 2つのモデルを同時に載せない規則

`LiveWhisper.liveTranscriber(engine:)`（`WhisperKitEngine.swift:21-23`）が、エンジンの `slot` を録音中の書き起こしに渡す。録音後のジョブ（`:152`）も録音中の読み込み（`:74`）も、同じ枠を取る。テストは `core/Tests/RecorderWhisperTests/WhisperTranscriptionTests.swift:90-168` にある。

規則の外が1つある。導入時の `prepareModel`（`WhisperKitEngine.swift:320-335`）は、枠を取らずにモデルを読み込む。今は、録音中に導入のボタンを押せない事だけで、2つが重ならないようにしている。

### モデルの導入と状態

- 導入済みかどうかは、`Models/installed.json` の印と、必要なファイルが揃っている事で決まる（`WhisperKitEngine.swift:214-253`）。印は導入の最後に書く（`:316`）。
- Whisper のファイル一覧 `ModelSpec` は、なぜか RecorderCore にある（`core/Sources/RecorderCore/Readiness/SettingsAndSilence.swift:69-79`）。使うのは RecorderWhisper と `Settings` の既定値だけである。
- `TranscriptionService.installModel()`（`Transcriber.swift:174-200`）は、二重の導入をまとめ、進み具合を `model` に写し、終わったら `schedule()` を呼ぶ。
- 画面は `TranscriptionPane`（`App/Settings/TranscriptionPane.swift:31-51`）と、待っている録音の `SavedSessionView`（`App/Main/SavedSessionView.swift:12-20`）が、`transcription.model` と `installModel()` を使う。
- `Readiness.model`（`Readiness.swift:53`）は作られるだけで、アプリのどこからも読まれていない。テスト（`core/Tests/RecorderCoreTests/ReadinessTests.swift:97`）が「モデルは録音を止めない」事を確かめているだけである。

### 設定の読み込み

- `Settings` は UserDefaults の `settings.v1` に1つの JSON で入る（`SettingsAndSilence.swift:16-67`）。
- 自前の `init(from:)` が、後から足した項目を `decodeIfPresent` で読む。`language`、`modelVariant`、`screenCaptureRequested` は必須で、無ければ失敗する（`:52-54`）。
- 読み込みに失敗すると、`SettingsStore` は黙って `Settings()` にする（`:93-94`）。マイクの選択も同意も消える。次に何かを変えた時、その既定値が保存されて元の値を上書きする（`:85-90`）。
- エンコードは合成で、全項目を毎回書く。`nil` の Optional は合成のエンコードでは書かれない。
- Debug と Release は同じ Bundle ID（`project.yml:55`）なので、他の worktree の古い Debug ビルドも同じ設定を読み書きする。

### 出所の記録

- `segments.json` は `transcriber: TranscriberIdentity` を持つ（`Segments.swift:90-99`）。形を変えずに、文字列の中身で Cohere を表せる。
- `meta.json` には出所を書かない、と型の説明にある（`core/Sources/RecorderCore/Domain/SessionMeta.swift:7-8`）。
- `live.jsonl` には出所が無い。

### Cohere について分かっている事

段階0の試作（ブランチ `cohereEngine-prototype`、`prototypes/cohere-swift/`）と、2026-12-08 に Hugging Face の API で確かめた事である。

- 試作は M3（16GB）で測った。Nano は1発話あたり中央値0.11秒、ピーク1.3GB、重み506MB（8-bit）。2B は0.33秒、3.3GB、2.3GB。Whisper turbo は約1.5秒、1.6GB。すべて第三者の 8-bit 変換の重みでの値で、原本の重みでは測っていない。
- 試作の出力は、35秒の窓（5秒重ね）ごとの文だけで、時刻も信頼度も無い。窓をつなぐ処理は空白で区切るので、日本語では重なりの5秒分が繰り返される。
- ファイル全体を窓で処理すると、同じ語の繰り返しが止まらなくなった。発話ごとに処理すると止まらなくなる事は無かったが、出力は5〜18%短かった。
- 語彙を渡す仕組み（Whisper の prompt に当たる物）は無い。
- 原本の重みは bf16 で、Nano の `model.safetensors` が 912,147,414 バイト、2B が 4,294,823,566 バイト。Apache-2.0 で、gated ではない。mel の設定（`processor_config.json`、n_fft 512、窓400、hop 160、128 mel、preemphasis 0.97）はあるが、filterbank のファイルは無い。
- 原本には、単語の時刻を出す頭（alignment head）が入っている。試作はこれを捨てている。
- 原本のリポジトリの `tests/samples.json` には、FLEURS の28クリップ（日本語2本を含む）について、両方の書き起こし方（verbatim、clean）の参照出力、単語時刻、デコーダのプロンプトの ID が入っている。原本と並べて正しさを確かめる材料になる。
- 第三者の 8-bit 変換は、Nano 502,397,326 バイト、2B 2,300,674,510 バイトで、filterbank と窓の `.bin` を含む。BatchNorm を畳み込みに畳み、重みの名前を付け替えている。
- 重みの名前は、Nano の safetensors のヘッダを取って比べた。原本は939個のテンソル（BF16）で、`encoder.layers.0.conv.batch_norm.running_mean` のように BatchNorm の統計を持ち、単語の時刻の頭は `aux_ctc.*` にある。第三者の変換は1497個（F16 と 8-bit の U32）で、`dec.layers.*`、`align.boundary.*` のように名前を付け替え、BatchNorm の項目を持たない。

### 注意点

- 録音中の可否を録音後のモデルの状態で決めている所が3つある。`AppEnvironment.swift:110`、`App/LiveSummaryService.swift:39-40`、`App/Settings/SummaryPane.swift:91`。モデルが役割ごとに分かれると、この3つは黙って意味が変わる。`liveTranscription` を消して、コンパイラに呼び出し元を挙げさせるのが確実である。
- `ReadingPolicy`（`core/Sources/RecorderCore/Transcript/TimelineAndReading.swift:53-79`）は、Whisper の値（`noSpeechProb`、`avgLogprob`、`compressionRatio`）で無音由来の文と繰り返しを捨てる。録音中の行も同じ規則を通る（`LiveTranscript.swift:345-353`）。Cohere がこの3つを中立の値で埋めると、Cohere の一番の弱点である繰り返しが、どこでも捨てられなくなる。
- 未加工の出力を保存し、読む時に捨てる、というのが `segments.json` の方針である（`Segments.swift:56-58`）。Cohere の繰り返しの末尾をアダプタで切ると、この方針に反する。
- `UtteranceCutter`（`LiveTranscript.swift:43-122`）は RecorderCore の internal である。Cohere の録音後を発話ごとに処理するなら、別のターゲットから使えない。
- 録音を始めて約20秒は、録音中のモデルの読み込みを待つ（ADR-0005）。録音後のジョブが走っている時は、そのジョブを取り消して枠が空くのを待つ。

## 2. 候補

2つの候補は、2つの軸で分かれる。モデルの状態を誰が持つか（Core の新しい目録か、今の `TranscriptionService` か）と、録音後の音声の区切り方を誰が持つか（エンジンか、Core か）である。

### 両候補に共通する部分

この部分は候補によらず同じなので、先にまとめる。

モデルの型と設定:

```swift
// core/Sources/RecorderCore/Transcript/TranscriptionModel.swift

/// A speech model the app installs and runs. The raw value is stored in settings: never rename a case.
public enum TranscriptionModel: String, Sendable, Codable, CaseIterable {
    /// Whisper large-v3-turbo through WhisperKit (Core ML).
    case whisperTurbo
    /// Cohere Transcribe 2 Nano (450M) through MLX.
    case cohereNano
    /// Cohere Transcribe 2 (2B) through MLX.
    case cohere2B
}

/// What the live role runs. Stored as one string, "off" or a model's raw value, so a stored "off" is never
/// mistaken for the missing key of a build from before per-role models.
public enum LiveModelChoice: Sendable, Hashable, CaseIterable, Codable {
    case off
    case model(TranscriptionModel)

    /// "off", then every model in `TranscriptionModel` order. Derived, so a new model shows up here by itself.
    public static var allCases: [LiveModelChoice] { [.off] + TranscriptionModel.allCases.map(LiveModelChoice.model) }

    /// Throws on a string this build does not know. `Settings` turns that into the role's default.
    public init(from decoder: any Decoder) throws { fatalError("not implemented") }
    public func encode(to encoder: any Encoder) throws { fatalError("not implemented") }
}
```

```swift
// core/Sources/RecorderCore/Readiness/SettingsAndSilence.swift (changed parts)
public struct Settings: Sendable, Equatable, Codable {
    // ... unchanged fields; `modelVariant` and `liveTranscription` are gone ...

    /// The live transcript's model, or off.
    public var liveModel: LiveModelChoice = .model(.cohereNano)
    /// The model of the transcription after a recording stops: segments.json, the transcript of record.
    public var afterModel: TranscriptionModel = .whisperTurbo
    /// Written, never read. Builds from before per-role models require this key and reset every setting without it.
    private var legacyModelVariant = "openai_whisper-large-v3-v20240930_turbo"

    private enum CodingKeys: String, CodingKey {
        case mic, remote, language, screenCaptureRequested, recordingsRoot, calendarIDs, summaryModel, summaryConsent,
             summaryProvider, exportFolder, autoSummarizeAndExport, fetchReferenceURLs, liveSummary, liveSummaryJudge,
             liveModel, afterModel
        case legacyModelVariant = "modelVariant"
    }
    /// Read only, to derive the models from a blob written before per-role models.
    private enum LegacyKeys: String, CodingKey { case liveTranscription }

    public init(from decoder: any Decoder) throws {
        // ... unchanged fields ...
        // TODO: if the blob has `liveModel`: decode it; a string this build does not know -> .model(.cohereNano).
        //       else (written before per-role models): liveTranscription == true -> .model(.cohereNano), else .off.
        //       An absent `liveTranscription` is false, as today's decoder reads it.
        // TODO: afterModel = decodeIfPresent ?? .whisperTurbo; a string this build does not know -> .whisperTurbo.
        //       Never throw for these keys: a throw here resets the mic and every consent (SettingsStore falls back).
        fatalError("not implemented")
    }
}
```

移行は読み込みの中で毎回導く。保存し直す処理は持たない。`SettingsStore` の `didSet` は init の中では動かないので、次に利用者が何かを変えるまで、古い形の JSON はそのまま残る。読み込むたびに同じ結果になるので、何度起動しても移行は1回分と同じになる。

`ModelSlot` は RecorderCore に移して公開する。

```swift
// core/Sources/RecorderCore/Transcript/ModelSlot.swift (moved from RecorderWhisper/WhisperKitEngine.swift:26-54)
/// One speech model in memory at a time across the app, whatever the engine. Waiters are served in order; a cancelled
/// waiter leaves the line. Only engines use it, one `release()` per successful `acquire()`.
public actor ModelSlot {
    public init() {}
    public var waiting: Int { fatalError("not implemented") }
    public func acquire() async throws { fatalError("not implemented") }
    public func release() { fatalError("not implemented") }
}
```

導入時の読み込みも枠を取る。Whisper の prewarm と、Cohere の変換が当たる。枠を待つ間、状態は `.optimizing` のままにする。

`live.jsonl` の出所は、行ごとに書く。`LiveTranscriber` に `identity(language:)` を足し、`SessionStore.appendLiveLine` に出所を渡す。`meta.json` は出所を持たない決まりなので使わない。表示用の `LiveLine` は変えない。

```swift
// core/Sources/RecorderCore/Transcript/LiveTranscript.swift
public protocol LiveTranscriber: Sendable {
    /// Provenance saved with every line this transcriber makes. Pure; no model load.
    nonisolated func identity(language: String) -> TranscriberIdentity
    func load() async throws
    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO]
    func unload() async
}

// core/Sources/RecorderCore/Storage/SessionStore.swift
/// live.jsonl: one object per line, `LiveLine`'s keys plus `transcriber`. Lines from before per-role models have none
/// (they came from Whisper large-v3-turbo).
public func appendLiveLine(_ ref: SessionRef, _ line: LiveLine, transcriber: TranscriberIdentity) throws {
    fatalError("not implemented")
}
```

1行あたり約150バイト増える（推定）。1時間で約1000行なら約150KBである。

`segments.json` は形を変えない。Cohere は `TranscriberIdentity` の文字列で表す。例を挙げる。

| 項目 | Whisper（今） | Cohere（案） |
|---|---|---|
| `engine` | `whisperkit` | `mlx-swift` |
| `engineVersion` | `1.1.1` | 固定した mlx-swift の版 |
| `model` | `openai_whisper-large-v3-v20240930_turbo` | `CohereLabs/cohere-transcribe-2.0-nano@5c711e6 q8g64 clean`（取得元、リビジョン、量子化、書き起こし方） |
| `chunking` | 録音後 `vad`、録音中 `utterance` | 録音後は測って決めた区切り（`utterance` か `35s/5s`）、録音中 `utterance` |

### 候補A: モデルの目録を Core に置き、区切り方はエンジンが持つ

呼び出し側から見た使い方:

```swift
// App/AppEnvironment.swift
let catalog = TranscriptionModels(engines: engines)          // engines: one per model, see below
let transcription = TranscriptionService(store: store, models: catalog,
    afterModel: { settings.settings.afterModel }, language: { settings.settings.language })
let hooks = RecordingController.Hooks.transcribing(with: transcription)
    .transcribingLive(with: live, transcriber: { catalog.liveTranscriber(for: settings.settings.liveModel) })

// App/Settings/TranscriptionPane.swift (stage 2 builds on this)
catalog.status(of: .cohereNano)        // .notInstalled / .downloading / ...
await catalog.install(.cohereNano)
```

型の素描:

```swift
// core/Sources/RecorderCore/Transcript/TranscriptionModels.swift (candidate A only)

/// One model's engine: install, status, finished sessions, live transcribers. Built with the app's one ModelSlot.
public protocol TranscriptionEngine: Transcriber, ModelProvider {
    nonisolated func liveTranscriber() -> any LiveTranscriber
}

/// Every model the app knows: its one engine and its install status. The only owner of "is model X installed".
@MainActor @Observable
public final class TranscriptionModels {
    /// `make` is the composition root's exhaustive switch, called once per `TranscriptionModel.allCases`.
    public init(engines make: (TranscriptionModel) -> any TranscriptionEngine) { fatalError("not implemented") }
    public func status(of model: TranscriptionModel) -> ModelStatus { fatalError("not implemented") }
    /// Per model, idempotent: a second call waits for the first; an installed model returns at once.
    public func install(_ model: TranscriptionModel) async { fatalError("not implemented") }
    /// nil when the choice is off or its model is not ready.
    public func liveTranscriber(for choice: LiveModelChoice) -> (any LiveTranscriber)? { fatalError("not implemented") }

    /// Core only: the job queue runs sessions on it.
    func engine(_ model: TranscriptionModel) -> any TranscriptionEngine { fatalError("not implemented") }
    /// Core only: a job found this model's files gone (`.modelNotInstalled`).
    func lost(_ model: TranscriptionModel) { fatalError("not implemented") }
}

@MainActor @Observable
public final class TranscriptionService {
    /// `model` and `installModel()` move to `TranscriptionModels`.
    public init(store: SessionStore, models: TranscriptionModels,
                afterModel: @escaping @MainActor () -> TranscriptionModel,
                language: @escaping @MainActor () -> String) { fatalError("not implemented") }
    // TODO: withObservationTracking over afterModel() and models.status(of: afterModel()); onChange re-arms and schedules.
}
```

モジュールとターゲット:

- RecorderCore に `TranscriptionModel.swift`、`TranscriptionModels.swift`、`ModelSlot.swift` が増える。
- RecorderWhisper は `ModelSpec` を受け取り、`WhisperKitEngine` を `TranscriptionEngine` にする。
- RecorderCohere（新規）は RecorderCore と MLX、MLXNN に依存する。
- Cohere の録音後を発話ごとに区切る場合は、`UtteranceCutter` を公開して使う。写すと、区切りの規則が2か所にできる。

組み立てでのエンジンの選び方:

- 起動時に、目録が `TranscriptionModel.allCases` の各ケースについて `make` を1回呼ぶ。組み立ての `switch` が網羅的なので、ケースを足すとエンジンを書くまでコンパイルが通らない。
- 録音後は、`TranscriptionService` がジョブを始める時に `afterModel()` を読み、`models.engine(model)` で動かす。
- 録音中は、フックが録音を始める時に `catalog.liveTranscriber(for:)` を呼ぶ。

`ModelSlot` と `ModelProvider` のモデルごとの扱い:

- 枠は組み立てで1つ作り、全エンジンに渡す。
- 状態は目録がモデルごとに持つ。導入が終わると、目録の状態が変わる。`TranscriptionService` は観測でそれを知り、`schedule()` を呼び直す。
- ジョブの中で `.modelNotInstalled` が出たら、`TranscriptionService` が `models.lost(model)` を呼ぶ。

設定の移行と出所は、共通部分の通り。

危険信号の点検:

| 危険信号 | 判定 |
|---|---|
| 浅いモジュール | 目録は公開3メソッドの後ろに、二重導入のまとめ、進み具合の写し、初期の状態読み、エンジン表、録音中の可否を隠す。深い。 |
| 情報の漏れ | 「ファイルが消えていたら未導入に戻す」という判断が、ジョブ側の検出と目録側の状態の2か所にまたがる（`lost`）。軽い漏れ。 |
| 時系列での分割 | 無い。 |
| 素通しのメソッド | `liveTranscriber(for:)` は可否の規則を持つので素通しではない。 |
| 持ち主の分裂 | 無い。状態は目録だけが書く。 |
| 同じ事に2つのやり方 | 無い。 |
| 外から触れる内部 | `engine(_:)` と `lost(_:)` は internal。`ModelSlot` の `acquire/release` は公開になる（全候補で同じ）。 |
| 手で揃える一覧 | 区切りを発話にするなら、`UtteranceCutter` を公開しないと写しができる。 |

ほかに、目録から `TranscriptionService` への知らせを観測で行うので、読む人は「ジョブの再計画は2つの物の変化で起こる」と覚えておく必要がある。段階2でモデルを消す操作を足すと、目録は走っているジョブを知らないので、使用中のモデルを消せないようにする規則がどちらに属するかが曖昧になる。

### 候補B: Core が全エンジンの区切りを持ち、エンジンは発話だけを受け取る

呼び出し側から見た使い方:

```swift
// App/AppEnvironment.swift
let engines = TranscriptionEngines { model in /* exhaustive switch, see synthesis */ }
let transcription = TranscriptionService(store: store, engines: engines, audio: LiveAudio.trackReader(),
    afterModel: { settings.settings.afterModel }, language: { settings.settings.language })
let hooks = RecordingController.Hooks.transcribing(with: transcription)
    .transcribingLive(with: live, transcriber: { transcription.liveTranscriber(for: settings.settings.liveModel) })
```

型の素描:

```swift
// The session-level `Transcriber` port is deleted. Every engine answers one utterance at a time, in both roles.

/// One model's engine. Engines know nothing about files, chunking or progress.
public protocol SpeechEngine: ModelProvider {
    /// `chunking` is always "utterance": Core cut the audio.
    nonisolated func identity(language: String) -> TranscriberIdentity
    /// load / transcribe(samples) / unload, used by both roles.
    nonisolated func utteranceTranscriber() -> any LiveTranscriber
}

/// Reads a finished track as 16 kHz mono, in order, a bounded window at a time. RecorderAudio implements it.
public protocol TrackAudioReader: Sendable {
    func frames(of url: URL, track: Track) -> AsyncThrowingStream<LiveAudioFrames, any Error>
}

@MainActor @Observable
public final class TranscriptionService {
    public init(store: SessionStore, engines: TranscriptionEngines, audio: any TrackAudioReader,
                afterModel: @escaping @MainActor () -> TranscriptionModel,
                language: @escaping @MainActor () -> String) { fatalError("not implemented") }
    public func status(of model: TranscriptionModel) -> ModelStatus { fatalError("not implemented") }
    public func installModel(_ model: TranscriptionModel) async { fatalError("not implemented") }
    public func liveTranscriber(for choice: LiveModelChoice) -> (any LiveTranscriber)? { fatalError("not implemented") }
    // run(): for each present track, remote first:
    //   for try await frames in audio.frames(of: url, track:) { for u in cutter.ingest(frames) { segments += transcribe(u) } }
    //   segments are placed at the utterance's start; progress = seconds read / track duration (Core owns it).
}
```

モジュールとターゲット:

- RecorderCore から `Transcriber` が消え、`SpeechEngine`、`TrackAudioReader`、`TranscriptionEngines`、`ModelSlot` が入る。
- RecorderAudio に、m4a を 16kHz に変換して窓ごとに渡す読み手が入る。
- RecorderWhisper から `WhisperSession`、進み具合の標本取り、Track の順が消え、発話の処理だけが残る。
- RecorderCohere も発話の処理だけになる。

組み立てでのエンジンの選び方は、統合案と同じ表（`TranscriptionEngines`）を使う。`ModelSlot` は全エンジンで1つ、状態は `TranscriptionService` がモデルをキーにして持つ。設定の移行は共通部分の通り。出所は、両方の役割で `chunking` が `utterance` になる。Whisper の録音後の出所も `vad` から変わる。

危険信号の点検:

| 危険信号 | 判定 |
|---|---|
| 浅いモジュール | エンジンは薄くなり、Core が区切り、進み具合、時刻の配置を隠す。Core 側は深い。 |
| 情報の漏れ | 無い。区切りの規則は `UtteranceCutter` の1か所。 |
| 時系列での分割 | 無い。 |
| 素通しのメソッド | 無い。 |
| 持ち主の分裂 | 無い。 |
| 同じ事に2つのやり方 | 減る。今の2つのポート（Session 単位と発話単位）が1つになる。 |
| 外から触れる内部 | `ModelSlot` の公開は同じ。 |
| 手で揃える一覧 | 無い。 |

危険信号の上では一番きれいだが、製品として大きな後退の恐れがある。Whisper は発話の長さによらず1発話に約1.3〜1.6秒かかる（ADR-0005、M3 Air の測定）。1時間の会議を約1000発話とすると、録音後の Whisper だけで25分前後かかる計算になる（推定。今の VAD の経路の所要時間は手元に測定が無い）。窓をまたぐ文脈も失う。書き起こしの正本の質と速さが変わるので、段階1の範囲を超える。差分も一番大きい。

## 3. 統合

### 選んだ形

候補Aのポートの形（Session 単位の `Transcriber` を残し、区切りはエンジンの方針）を土台にする。Whisper の録音後の経路は一切変えない。

そこに3つを接ぎ木する。

1. 候補Bから、状態の持ち主を `TranscriptionService` のまま残す形を取る。キーをモデルにするだけで、新しいクラスは作らない。導入の完了も、ジョブが見つけた「ファイルが無い」も、同じ物が書く。段階2のモデルを消す操作も、走っているジョブを知っている物に置ける。
2. 候補Aから、モデルごとのエンジンのインスタンスと、それを `allCases` から1回だけ作る表 `TranscriptionEngines` を取る。Whisper のエンジンに Nano を頼むような、ありえない組み合わせを型で書けなくする。
3. 候補Bの「区切りの規則は1か所」を、条件付きで取る。Cohere の録音後を発話で区切ると測定で決まった時は、`UtteranceCutter` を公開して使い、写しは作らない。

### 比較

| | 候補A | 候補B | 統合 |
|---|---|---|---|
| インターフェースの深さ | 目録が深い。`TranscriptionService` は薄くなるが、2つの物の協調を観測でつなぐ。 | Core が深く、エンジンは極めて薄い。 | `TranscriptionService` の公開面は、`model` が `status(of:)` に、`installModel()` が `installModel(_:)` になり、`liveTranscriber(for:)` が1つ増えるだけ。その後ろに、モデルごとの導入、待ち、エンジンの選択、録音中の可否を隠す。 |
| 1つのファイルで追える量 | 規則が `Transcriber.swift` と `TranscriptionModels.swift` に分かれる。 | 規則は `Transcriber.swift` に集まるが、音声の読み手が RecorderAudio に増える。 | 規則（どのモデルで動かすか、未導入なら待つ、導入、録音中の可否）は全部 `Transcriber.swift` にある。どのモデルがどのエンジンかは `AppEnvironment.swift` の1つの `switch`、設定と移行は `SettingsAndSilence.swift`。 |
| 最小の差分 | 新しいクラス1つと、導入のテストの移動。 | `Transcriber` の削除、`run()` の書き直し、Whisper の作り直し、音声の読み手の追加。 | 新しい公開型は `TranscriptionModel`、`LiveModelChoice`、`TranscriptionEngine`、`TranscriptionEngines`、公開になる `ModelSlot`。`TranscriptionService` はその場で変える。 |

### 呼び出し側から見た使い方

```swift
// App/AppEnvironment.swift, live() (changed lines)
let slot = ModelSlot()
let models = support.appendingPathComponent("Models")
let engines = TranscriptionEngines { model in
    switch model {
    case .whisperTurbo: LiveWhisper.engine(base: models, slot: slot, variant: whisperOverride ?? LiveWhisper.turboVariant)
    case .cohereNano: CohereMLX.nano(base: models, slot: slot)
    case .cohere2B: CohereMLX.twoB(base: models, slot: slot)
    }
}
let transcription = TranscriptionService(store: store, engines: engines,
    afterModel: { settings.settings.afterModel }, language: { settings.settings.language })
let live = LiveTranscription(store: store, language: { settings.settings.language })
let hooks = RecordingController.Hooks.transcribing(with: transcription)
    .transcribingLive(with: live, transcriber: { transcription.liveTranscriber(for: settings.settings.liveModel) })
    .summarizingLive(with: liveSummary, of: live, enabled: { bridge.enabled() })
```

```swift
// App/Main/SavedSessionView.swift: the job says which model it waits for
case .waiting(.modelNotReady(let model)):
    Notice(tone: .warning, title: "文字起こしにはモデルのダウンロードが必要です",
           action: .init(label: "ダウンロード", isEnabled: /* as today, on status(of: model) */ true) {
               Task { await env.transcription.installModel(model) }
           })

// App/AutoFollowUp.swift
AutoFollowUpRequirement.missing(modelReady: env.transcription.status(of: env.settings.settings.afterModel) == .ready, ...)

// App/LiveSummaryService.swift: asks about the live model, not the after model
guard case .model(let model) = settings.liveModel else { return ("録音中の文字起こしが「使わない」になっています", .transcription) }
if transcription.status(of: model) != .ready { return ("録音中のモデルの準備ができていません", .transcription) }
```

### 型の素描

共通部分の型（`TranscriptionModel`、`LiveModelChoice`、`Settings`、`ModelSlot`、`LiveTranscriber`、`appendLiveLine`）はそのまま使う。統合で加わる物を挙げる。

```swift
// core/Sources/RecorderCore/Transcript/Transcriber.swift (changed parts)

/// One model's engine: installs and reports its model, transcribes finished sessions, makes live transcribers.
/// Built with the app's one `ModelSlot`; every load it does, install-time loads included, holds that slot.
public protocol TranscriptionEngine: Transcriber, ModelProvider {
    /// A transcriber for one recording. Loads nothing until `load()`.
    nonisolated func liveTranscriber() -> any LiveTranscriber
}

/// Exactly one engine per model, made once at launch. One instance per model is what keeps a model's install and
/// its running work from being duplicated.
public struct TranscriptionEngines: Sendable {
    private let engines: [TranscriptionModel: any TranscriptionEngine]
    /// `make` is the composition root's exhaustive switch, called once for each of `TranscriptionModel.allCases`.
    public init(_ make: (TranscriptionModel) -> any TranscriptionEngine) { fatalError("not implemented") }
    /// Core only: the app reaches engines through `TranscriptionService`.
    subscript(model: TranscriptionModel) -> any TranscriptionEngine { fatalError("not implemented") }
}

public enum TranscriptionJobState: Sendable, Equatable {
    case queued
    case waiting(WaitReason)
    case running(fraction: Double)
    case failed(String)
    case done

    public enum WaitReason: Sendable, Equatable {
        case recordingInProgress
        /// The after-recording model, as chosen when the job was last scheduled, is not installed.
        case modelNotReady(TranscriptionModel)
    }
}

enum TranscriptionSchedule {
    enum Decision: Equatable { case run(UUID), idle, wait(TranscriptionJobState.WaitReason), cancelRunning }
    /// As today, with the after-recording model named in the wait.
    static func next(jobs: [TranscriptionJob], recordingActive: Bool,
                     model: TranscriptionModel, modelReady: Bool) -> Decision { fatalError("not implemented") }
}

@MainActor @Observable
public final class TranscriptionService {
    public private(set) var jobs: [TranscriptionJob] = []
    public var onTranscribed: (@MainActor (SessionRef, TranscriptionOrigin) -> Void)?

    public init(store: SessionStore, engines: TranscriptionEngines,
                afterModel: @escaping @MainActor () -> TranscriptionModel,
                language: @escaping @MainActor () -> String) { fatalError("not implemented") }

    /// Every model's status, read from disk at init. `.notInstalled` until that read finished, as today.
    public func status(of model: TranscriptionModel) -> ModelStatus { fatalError("not implemented") }

    /// Per model and idempotent: a call while that model installs waits for it; an installed model returns at once.
    /// Installing one model never holds back jobs of another.
    public func installModel(_ model: TranscriptionModel) async { fatalError("not implemented") }

    /// The transcriber for one recording, or nil when the choice is off or its model is not ready.
    /// nil means the recording runs without a live transcript, as `liveTranscription == false` did.
    public func liveTranscriber(for choice: LiveModelChoice) -> (any LiveTranscriber)? { fatalError("not implemented") }

    // enqueue(_:origin:), cancel(_:), setRecordingActive(_:): unchanged.

    // Private state and rules:
    //   statuses: [TranscriptionModel: ModelStatus]; installs: [TranscriptionModel: Task<Void, Never>]; a token per model.
    //   schedule(): model = afterModel(); ready = initialized && installs[model] == nil && statuses[model] == .ready.
    //   run(): engine = engines[model] taken once at the start; the identity in segments.json comes from that engine.
    //          A running job finishes on the model it started with, even if the setting changes meanwhile.
    //          `.modelNotInstalled` -> statuses[model] = .notInstalled and the job goes back to `.queued`.
    //   followAfterModel(): withObservationTracking { _ = afterModel() } onChange: { re-arm; schedule() }, so jobs
    //          waiting for one model follow a new choice at once.
}
```

```swift
// core/Sources/RecorderCore/Transcript/LiveTranscript.swift (changed parts)
@MainActor @Observable
public final class LiveTranscription {
    /// The transcriber factory is gone: the caller hands one in per recording.
    public init(store: SessionStore, language: @escaping @MainActor () -> String) { fatalError("not implemented") }
    /// Runs `transcriber` over this recording and saves every closed line with `transcriber.identity(language:)`.
    public func begin(_ ref: SessionRef, transcriber: any LiveTranscriber) -> LiveAudioSink { fatalError("not implemented") }
}

// core/Sources/RecorderCore/Lifecycle/RecordingController.swift (Hooks)
/// `transcriber` returns nil when this recording gets no live transcript. Replaces `enabled:` plus a separate factory,
/// which could disagree about which model was ready.
@MainActor public func transcribingLive(with live: LiveTranscription,
                                        transcriber: @escaping @MainActor () -> (any LiveTranscriber)?) -> Self {
    fatalError("not implemented")   // liveBegin = { ref in transcriber().map { live.begin(ref, transcriber: $0) } }
}
```

```swift
// core/Sources/RecorderWhisper/WhisperKitEngine.swift (changed parts)
public enum LiveWhisper {
    public static let turboVariant = "openai_whisper-large-v3-v20240930_turbo"
    /// `base` = .../Kikimimi/Models. The marker stays at `base/installed.json`, so today's install stays ready.
    public static func engine(base: URL, slot: ModelSlot, variant: String) -> WhisperKitEngine { fatalError("not implemented") }
    // `liveTranscriber(engine:)` is gone: `WhisperKitEngine.liveTranscriber()` replaces it.
}

public actor WhisperKitEngine: TranscriptionEngine {
    /// No default slot: an engine can't be built with a private one.
    init(base: URL, variant: String, slot: ModelSlot, /* download, prewarm, sessionLoader as today */) { fatalError("not implemented") }
    public nonisolated func liveTranscriber() -> any LiveTranscriber { fatalError("not implemented") }
    // performInstall: prewarm (prepareModel) runs between slot.acquire() and slot.release().
}
// `ModelSpec` moves here from RecorderCore (internal), next to the only code that reads it.
```

`Readiness.model` と `ReadinessModel` の `model:` は消す。読む所が無く、モデルが1つでなくなると意味も決まらない。「モデルは録音を止めない」は、入力が無くなる事で構造として守られる。

### Cohere エンジンの境界と置き場所

```swift
// core/Sources/RecorderCohere/CohereEngine.swift
import Foundation
import RecorderCore

public enum CohereMLX {
    /// Each model installs under `base/Cohere/<name>/` with its own `installed.json`. Whisper's marker at
    /// `base/installed.json` is never touched.
    public static func nano(base: URL, slot: ModelSlot) -> CohereEngine { fatalError("not implemented") }
    public static func twoB(base: URL, slot: ModelSlot) -> CohereEngine { fatalError("not implemented") }
}

/// One Cohere Transcribe 2 model. Same lifecycle as WhisperKitEngine: one load per session inside the slot, unloaded
/// before returning, also on throw and cancel. MLX types never leave the session actor behind `CohereSession`.
public actor CohereEngine: TranscriptionEngine {
    public nonisolated func identity(language: String) -> TranscriberIdentity { fatalError("not implemented") }
    /// Reads each track's m4a as 16 kHz mono, a window at a time; segment times are in the file's own time.
    public func transcribe(_ request: TranscribeRequest,
                           progress: @escaping @Sendable (Track, Double) -> Void) async throws -> PerTrack<[EngineSegmentDTO]> {
        fatalError("not implemented")
    }
    public func status() async -> ModelStatus { fatalError("not implemented") }
    /// Download (pinned revision, sha256 per file) -> convert to 8-bit inside the slot -> write the marker last.
    public func install(progress: @escaping @Sendable (ModelStatus) -> Void) async throws { fatalError("not implemented") }
    public nonisolated func liveTranscriber() -> any LiveTranscriber { fatalError("not implemented") }
}

/// Pinned source of one model: repository, revision, files and sha256, local folder name, quantization.
struct CohereSpec: Sendable {
    static let nano: CohereSpec = { fatalError("not implemented") }()
    static let twoB: CohereSpec = { fatalError("not implemented") }()
}

/// Internal boundary: loaded weights. Lets the lifecycle tests run with a fake, without Metal.
protocol CohereSession: Sendable {
    /// At most 35 s of 16 kHz mono. Times relative to the window's first sample.
    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO]
    func unload() async
}
```

ポートの値の埋め方（エンジンを書く時に決め、測って確かめる）:

- `start`、`end` は窓（または発話）の境界を、ファイルの時刻に直した物。
- `avgLogprob` は、出した token の対数確率の平均。
- `compressionRatio` は、Whisper と同じ定義（文の UTF-8 のバイト数を zlib で縮めたバイト数で割った値）で、文から計算する。これで `ReadingPolicy` の繰り返しの規則（2.4）が Cohere にも効く。閾値が日本語の Cohere の出力で働くかは、段階0の暴走した出力で確かめる。
- `noSpeechProb` は 0。Cohere には無音の確率が無い。無音の窓は、デコードせずに飛ばす。
- 繰り返しの末尾は、アダプタでは切らない。未加工の出力を保存し、読む時に捨てる方針に合わせる。窓が35秒だと、繰り返す窓ごと捨てて正しい前半も失う。この損失が、録音後を発話で区切る理由の1つになる。
- 言語の token は、試作のような手書きの表ではなく、`tokenizer.json` から `<|ja|>` を引く。

録音後の区切り方は、エンジンを書く時に測って決める。比べるのは「35秒の窓に、出力の繰り返しを読む時に捨てる規則」と「発話ごと（`UtteranceCutter` を公開して使う）」の2つで、見るのは段階0の会議での暴走の数と、文の長さの差である。原本には単語の時刻の頭があるので、後で窓の中を単語の時刻で区切る道も残る。段階1では使わない。

Swift 6 の言語モードで MLX を使う。試作は Swift 5 モードだった。`MLXArray` を `CohereSession` の actor の外に出さない形にして、今の WhisperKit と同じく、境界で値をコピーする。MLX のキャッシュの上限（`Memory.cacheLimit`）はプロセス全体の設定なので、RecorderCohere の1か所で決める。録音中は 64 MB、録音後は 256 MB とし、役割に応じてセッションの読み込みごとに設定する。

### 重みの入手元

| | Cohere の原本（bf16） | 第三者の 8-bit MLX 変換 |
|---|---|---|
| ダウンロード | Nano 0.91GB、2B 4.29GB | Nano 0.50GB、2B 2.30GB |
| 手元の大きさと実行時のメモリ | 導入時に 8-bit にすれば同じ水準のはず（推定、未測定） | 段階0の測定値そのもの |
| 使用許諾 | Apache-2.0、gated ではない | Apache-2.0（原本から継承）、gated ではない |
| 第三者への依存 | 無い | ある。Hugging Face の第三者の組織が消すと、新しく導入できなくなる |
| 読み込みの複雑さ | 新しく書く層の名前を参照実装に合わせれば、名前の付け替えは要らない。mel の filterbank を `processor_config.json` から作る、8-bit に変換する、BatchNorm を層として持つ、の3つを書く | 第三者の付け替えた名前と、畳み込み済みの BatchNorm に合わせる。その形は第三者のコードにしか書かれていない |
| 正しさの確かめ方 | 原本の `tests/samples.json` の参照出力と比べる | 同じ参照出力と比べられるが、差に第三者の変換の差が混ざる |

原本を、固定したリビジョンと sha256 で取り、導入時に1回だけ 8-bit（affine、group 64）に変換して手元に保存する案を勧める。理由は3つある。

1. 構造の根拠として選んだ参照実装と、重みの名前と形が一致する。新しく書くエンジンの層を参照実装と1対1で比べられる。
2. 公開アプリのダウンロードの経路に第三者が入らない。使用許諾の連鎖も Cohere から直接になる。
3. 変換は導入の `optimizing` の段にきれいに収まる。今の Whisper の prewarm と同じ位置で、新しい状態は要らない。

受け入れる代価もある。ダウンロードは約1.8倍になる。変換のコードを書いて確かめる必要がある。2B の変換は bf16 の 4.29GB を読むので、導入時のメモリのピークが高い（未測定）。そのため変換は枠の中で行う。段階0の速さの値は、自分の変換で測り直す。

変換の段で、測ったピークや参照出力との差が許せないと分かった時は、第三者の 8-bit に切り替える。その場合は URL の差し替えでは済まず、読み込みの書き直しになる。

固定の仕方は次の通り。`https://huggingface.co/<repo>/resolve/<revision>/<file>` を取り、`model.safetensors` は API の `lfs.sha256` と照らす（Nano は `4b59b6ce…`、2B は `fa297096…`、2026-12-08 時点）。小さいファイルは、リビジョンの固定と、エンジンのコミットで記録する sha256 で守る。ダウンロードは URLSession で書く。WhisperKit が間接に持つ Hub のライブラリは使わず、RecorderCohere が WhisperKit の依存に縛られないようにする。

NOTICE には、同梱するソフトウェアとして mlx-swift（MIT）を足す。重みは実行時に取るので、今の Whisper の重みと同じく NOTICE には載せない。参照出力の音声（FLEURS、CC-BY 4.0）はリポジトリに入れず、統合テストの実行時に取る。

### 受け入れるトレードオフ

- モデルごとの状態と導入を `TranscriptionService` に置き、録音中もそこに尋ねる。代わりに新しいクラスと、2つの物の間の知らせを持たずに済む。
- 録音後の区切りをエンジンの方針に残す。代わりに Whisper の経路と書き起こしの正本の質を変えずに済む。区切りの規則が2つ（WhisperKit の VAD と Core の発話）あるのは今と同じである。
- 古いビルドのために `modelVariant` を書き続ける。代わりに、同じ Bundle ID の古い Debug ビルドを開いても、マイクや同意が消えずに済む。古いビルドで設定を変えると、新しいビルドでは古い形として読み直され、録音中の選択は `liveTranscription` から導き直される（開発者だけに起こる）。
- 導入時の読み込みも枠を取る。代わりに、録音中に導入を始めると、録音が終わるまで `optimizing` のまま待つ。逆に、2B の変換が枠を持っている間に録音を始めると、録音はすぐ始まるが、録音中の書き起こしは変換が終わるまで出ない。bf16 の 4.29GB を変換するので、数分かかるかもしれない（推定、未測定）。
- 録音中の書き起こしを入れていた既存の利用者は、更新後に Nano になる。Nano をダウンロードするまで、録音中の書き起こしは出ない。段階1の設定画面は最小なので、気付きにくい。段階2で見えるようにする。

### 退けた案

- 系統ごとのエンジンにモデルを引数で渡す形（1つの Cohere の actor が Nano と 2B を受ける）。Whisper のエンジンに Nano を頼む状態を書けてしまい、実行時の失敗の分岐が増える。共有したい物（MLX の設定）は、ターゲットの中の1か所で足りる。
- 録音中の選択を `TranscriptionModel?` にする形。合成のエンコードが `nil` を書かないので、「使わない」を保存した設定が、次の起動で古い形と区別できなくなり、Nano に戻る。
- 録音中の出所を `meta.json` に書く形。`meta.json` は録音の事実だけを持つ決まり（`SessionMeta.swift:7-8`）に反する。録音の開始で `meta.json` を書く処理も増える。
- 原本の bf16 を読み込みのたびに 8-bit にする形。2B では録音を始めるたびに一時的に大きなメモリを使う（推定）。導入時に1回変換すれば済む。
- `ModelSlot` を、取得した時に返す札で解放する形（二重の解放を型で防ぐ）。良い形だが、今の2つの `holding` のフラグで足りており、段階1の差分を増やす。後で行う。

## 4. 段階1のコミットの順序

各コミットは、単独で `mise run test` が通り、アプリが今と同じか、意図した通りに動く状態で終える。手動の確認でモデルを使う時は、どう導入するかも書いた。DEBUG の `--headless record` は録音のフックを通るので、録音中の書き起こしも動く。ただし状態は表示しないので、`live.jsonl` を見て確かめる。

1. **使われていない `Readiness.model` を消す。** `Readiness`、`ReadinessModel` の `model:`、組み立ての1行。
   - テスト: `mise run test --filter ReadinessTests`、`--filter SetupModelTests`。`modelStatusNeverBlocksRecording` は入力が無くなるので消す。
   - 手動: `mise run build`。
2. **macOS 15、arm64 に上げる。** `core/Package.swift` の `.macOS(.v15)`、`project.yml` の `deploymentTarget` と `LSMinimumSystemVersion` を `"15.0"`、`settings.base` に `ARCHS: arm64`。README の「macOS 14 以降」。ADR-0003 の本文は書き換えず、10 で Status に一行足す。
   - テスト: `mise run test`。
   - 手動: `mise run build` の後、`lipo -archs build/development/Build/Products/Debug/Kikimimi.app/Contents/MacOS/Kikimimi` が `arm64` だけを出す事と、`plutil -extract LSMinimumSystemVersion raw` が `15.0` を出す事。次のリリースの前に、`build/appcast.xml` の `sparkle:minimumSystemVersion` が 15.0 になる事を確かめる。Intel の Mac に arm64 だけの更新が配られないか（`sparkle:hardwareRequirements` が付くか）は、Sparkle の版で確かめる。まだ確かめていない。
3. **`ModelSlot` を RecorderCore に移して公開し、組み立てで1つ作る。** エンジンの init から既定の枠を消す。Whisper の prewarm を枠の中に入れる。
   - テスト: `--filter RecorderWhisperTests`。既存の `liveModelWaitsUntilTheTranscriptionReleasedItsModel`、`theNextRecordingsLiveModelWaitsForTheStoppedOne`、`aCancelledLiveLoadLeavesTheLineWithoutTakingTheModel` が変わらず通る事。新しく `anInstallsPrewarmWaitsWhileAnotherHolderHasTheSlot`。
   - 手動: 今の設定のまま（録音中オン、Whisper は導入済み）で `mise run app` から30秒録音し、録音中の行が出て、止めた後の書き起こしが終わる事。
4. **モデルごとの組み立てを、今の動きのまま入れる。** `TranscriptionModel` はまだ `whisperTurbo` だけ。`LiveModelChoice`、`TranscriptionEngine`、`TranscriptionEngines`、モデルをキーにした `TranscriptionService`、`liveTranscriber(for:)`、`WaitReason.modelNotReady(_)`、フックの `transcriber:`、`LiveTranscription.begin(_:transcriber:)`。組み立ては `afterModel: { .whisperTurbo }`、録音中は `settings.liveTranscription ? .model(.whisperTurbo) : .off` を渡す。画面の呼び出しは機械的に直す。
   - テスト: `--filter TranscriptionServiceTests` の既存のテストを新しい init に直して通す。新しく `liveTranscriberIsNilWhenOffOrNotReady`。
   - 手動: 3と同じ録音で、`segments.json` の `transcriber` が今と同じ（`whisperkit`、`vad`）事。
5. **`live.jsonl` に出所を書く。** `LiveTranscriber.identity(language:)`、`appendLiveLine(_:_:transcriber:)`。
   - テスト: `--filter LiveTranscriptTests` に `savedLiveLinesCarryTheTranscribersIdentity`。
   - 手動: `mise run app --headless record --seconds 30 ...` の後、`jq -c .transcriber live.jsonl` が全行で Whisper の出所を出す事。
6. **RecorderCohere のターゲットと、エンジンの生き死に。** mlx-swift を固定の版で足し、ターゲット、製品、`project.yml` の依存、NOTICE。`ArchitectureTests` の禁止 import に `MLX`、`MLXNN`、`MLXFast` を足す。`CohereEngine` と録音中の transcriber を、偽の `CohereSession` で動く所まで。`TranscriptionModel` に `cohereNano`、`cohere2B` を足し、組み立ての `switch` を広げる。設定はまだ Cohere を指さないので、アプリの動きは変わらない。このコミットの本物の `CohereEngine` は、印が無いので `status()` が `.notInstalled` を返し、`install` は「まだ導入できない」というエラーを投げ、本物のセッションの読み込みも投げる。どの経路からも Cohere の計算には届かない。
   - テスト: `--filter RecorderCohereTests` の生き死にのテスト（後述）。`--filter ArchitectureTests`。`--filter TranscriptionServiceTests` に、モデルが2つ以上ある事を使うテスト（後述の「未導入なら待つ」）。`IR_INTEGRATION=1` の時だけ動く `mlxRunsUnderSwiftTest`（小さな行列の積を1つ計算する）を足し、7 と 8 へ進む関門にする。
   - 手動: Metal Toolchain を入れた状態で `mise run test` と `mise run build` が通る事（mlx-swift の Metal のシェーダを作るため）。`find build/development/Build/Products/Debug/Kikimimi.app -name '*.metallib'` で、シェーダのライブラリが入っている事。
   - 関門が落ちた時（`swift test` の実行時に metallib が見つからない時）の代わりを先に決めておく。テストの実行ファイルの隣に metallib を置く手順を `mise.toml` のタスクに足すか、7 と 8 の統合の確認を、xcodebuild で作ったアプリの DEBUG の headless のコマンドから行う。
7. **Cohere の導入。** 固定したリビジョンの原本を取り、sha256 を照らし、枠の中で 8-bit に変換し、印を最後に書く。ダウンロードと変換は、Whisper の `download` と `prewarm` と同じく、init で差し替えられる関数にする。
   - テスト: `--filter RecorderCohereTests` に、偽のダウンローダと偽の変換で導入のテスト（後述）。これらは MLX を動かさない。本物の変換は、小さな合成の safetensors を使うテストも含めて `IR_INTEGRATION=1` の時だけ動かす。`IR_INTEGRATION=1 mise run test --filter CohereInstallIntegrationTests` で本物の Nano を取る。
   - 手動: 必要なら DEBUG の `--headless install <model>` を足し、`mise run app --headless install cohereNano` が `HEADLESS OK` で終わる事。足さない場合は統合テストだけで確かめる。
8. **Cohere のモデルの計算。** mel（`processor_config.json` から）、encoder、decoder、貪欲なデコード、`tokenizer.json` での復号、ポートの値の埋め方、録音後の区切り方。大きいので、8a（mel と復号、純粋な関数）と 8b（モデルと統合テスト）に分けてよい。
   - テスト: 8a は mel の filterbank と、byte-fallback の token の復号。filterbank の期待値は、参照実装で作った数値を Fixtures に置き、作り方を `generate-fixtures.sh` と同じ形の台本に残す。8b は `IR_INTEGRATION=1 mise run test --filter CohereIntegrationTests` で、原本の `tests/audio` の日本語2本を Nano と 2B で書き起こし、`tests/samples.json` の出力との文字誤り率が閾値（例: 2%）以下である事。2〜10秒の発話の処理時間とピークのメモリを出し、段階0の値（M3 で Nano 0.11秒、2B 0.33秒）と並べる。
   - 手動: なし。アプリの設定はまだ Cohere を指さない。
9. **設定を役割ごとにし、既定を Nano にする。** `liveModel`、`afterModel`、移行。`liveTranscription` と公開の `modelVariant` を消し、`legacyModelVariant` を残す。`ModelSpec` を RecorderWhisper へ移す。組み立ては新しい設定を読み、`IR_MODEL_VARIANT` は Whisper のエンジンだけに効く。`LiveSummaryService`、`SummaryPane`、`AutoFollowUp`、`SetupView`、`SavedSessionView` を直す。`TranscriptionPane` は最小にする（モデルごとの行に今の状態とダウンロードの表示、録音中と録音後の素の Picker を1つずつ）。
   - テスト: `--filter SetupModelTests` に移行のテスト（後述）。`liveTranscriptionIsOffUnlessTurnedOn` は移行のテストに置き換える。
   - 手動:
     1. main の Debug ビルドで録音中を切にして終了し、このビルドを起動すると、録音中が「使わない」、録音後が Whisper である事。
     2. main で録音中を入にしてから、このビルドを起動すると、録音中が Nano（未導入）になる事。30秒録音して `live.jsonl` が作られず、止めた後の書き起こしが Whisper で動く事。
     3. 設定画面から Nano をダウンロードし、ヘッドホンで1〜2分の通話を録音する。録音中の行が出て、`live.jsonl` の出所が Nano、`segments.json` の出所が Whisper である事。
     4. 録音後を Nano にして「文字起こしをやり直す」と、`segments.json` の出所が Nano になる事。
     5. 録音後を未導入の 2B にしてやり直すと、ジョブが 2B を待ち、2B をダウンロードすると1回だけ動く事。
     6. 古い Debug ビルド（例: main）をもう一度開いても、マイクの選択が残っている事。
10. **ADR と用語集。** ADR-0010「文字起こしのモデルを役割ごとに選ぶ」（ADR-0005 の「二つのモデルを同時に載せない」を全エンジンに引き継ぐ事、導入時の読み込みも枠を取る事、重みの入手元）。GLOSSARY に「録音中のモデル」「録音後のモデル」。ADR-0003 の Status に一行（macOS 15 と Apple Silicon、RecorderCohere のターゲット）。ADR-0005 の Status に一行（枠の規則を ADR-0010 が全エンジンに広げた）。
    - テスト: なし。読み合わせ。

## 5. 書くテスト

守りたい振る舞いごとに1行で挙げる。組み立てが同じ枠を渡しているか、enum の raw value、表の subscript のような、実装を写すだけのテストは書かない。

設定の移行（`SetupModelTests`、JSON から `Settings` を読む）:

- 設定が無ければ、録音中は Nano、録音後は Whisper。
- 古い設定で `liveTranscription` が false なら、録音中は使わない。録音後は Whisper。
- 古い設定で `liveTranscription` が true なら、録音中は Nano。
- 古い設定に `liveTranscription` が無ければ、録音中は使わない（利用者の確認待ち）。
- 「使わない」を保存して読み直しても「使わない」のまま（Nano に戻らない）。
- このビルドが知らないモデル名は、その役割の既定になり、マイクなどほかの設定は残る。
- 新しい形の設定を、`language`、`modelVariant`、`screenCaptureRequested` を必須とする古い読み方でも読める（`modelVariant` を書き続ける場合）。

役割ごとのエンジンの選択（`TranscriptionServiceTests`、出所の違う偽のエンジンを2つ使う）:

- 録音後のジョブは、始まった時の録音後のモデルのエンジンで動き、`segments.json` にそのエンジンの出所を書く。
- ジョブの途中で録音後のモデルを変えても、そのジョブは始めたモデルで終わり、出所もそのモデルのまま。
- `liveTranscriber(for:)` は、使わない時と未導入の時は nil、導入済みならそのモデルのエンジンの物を返す。
- 録音中に保存した行には、その行を作った transcriber の出所が付く（`LiveTranscriptTests`）。

2つのモデルを同時に載せない規則（エンジンをまたいで）:

- ほかの誰かが枠を持っている間、Cohere の録音中の読み込みは待ち、解放されたら動く。取り消せば列を離れ、枠を取らない（`RecorderCohereTests`）。
- Cohere の録音後の書き起こしも枠を待ち、終わった時、失敗した時、取り消した時のどれでも、返る前に解放する（`RecorderCohereTests`）。
- 導入時の読み込み（Whisper の prewarm、Cohere の変換）は、枠が空くまで待つ（`ModelInstallationTests`、`RecorderCohereTests`）。
- Whisper の既存のテスト（`WhisperTranscriptionTests.swift:90-168`）は、移した枠でそのまま通る。

選んだモデルが未導入の時の待ち（`TranscriptionServiceTests`）:

- 録音後のモデルが未導入なら、ほかのモデルが導入済みでも、ジョブは `.modelNotReady(そのモデル)` で待つ。
- そのモデルの導入が終わると、待っていたジョブが1回だけ動く。同じモデルの導入を2回呼んでも、ダウンロードは1回。
- 録音後の選択を導入済みのモデルに変えると、待っていたジョブがすぐ動く。
- ジョブの中でそのモデルのファイルが無いと分かったら、そのモデルの状態だけが未導入に戻り、ジョブは待ちに戻る。ほかのモデルの状態は変わらない。

Cohere の導入（`RecorderCohereTests`、偽のダウンローダと偽の変換。MLX は動かさない）:

- 印は最後に書く。ダウンロード、照合、変換のどこで失敗しても、取り消しても、印は無い。
- sha256 が合わなければ失敗し、印は無い。
- Cohere の導入の前後で、`Models/installed.json`（今の Whisper の導入）は変わらず、Whisper の状態は ready のまま。

## 6. 決まった事（2026-12-08）

1. 重みは、Cohere の原本を固定したリビジョンと sha256 で取り、導入時に 8-bit に変換する。
2. 録音中の文字起こしを切っていた設定と、`liveTranscription` のキーが無い設定は、録音中を「使わない」にする。入れていた設定は Nano にする。新しく入れた時の既定は Nano。
3. 同じ Bundle ID の古いビルドが設定を読めるように、`modelVariant` を書き続ける。
4. 段階1と段階2の間にはリリースしない。
5. Cohere の書き起こし方は整文（clean）にする。
