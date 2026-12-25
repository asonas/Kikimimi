# Offline speaker evaluation

Compare SpeakerKit turns, the app's stored segment assignments, and optional
Whisper segment assignments against anonymous reference speakers. Python needs
only the standard library and supports Python 3.9 or later. Swift requires
macOS 15 and Swift 6.0 or later.

Recordings, transcripts, and raw results must never be committed. Keep all such
files in `private/` (ignored here) or another private location. Reference output
contains anonymous labels and times only; alignment reads names and text into
memory. No transcript text is printed or exported by the Swift executable.

## Prepare the executable

Run from `tools/voice-check`. The source symlinks reuse the app's implementations
without depending on the core package or MLX. The lockfile copies WhisperKit and
swift-argument-parser pins from core; swift-numerics belongs to MLX and is omitted.

```sh
swift build -c release
mkdir -p private
.build/release/voice-check install --models private/models
```

Building may fetch Swift packages. `install` explicitly downloads the separator
model. Neither is part of an offline evaluation run. For offline use, prepare
the executable and model files beforehand. `--models` is the same base directory
used by `LiveWhisper` (including its install marker), not a model weights folder.
Whisper turbo must already be installed through the app if using `transcribe`;
the tool never installs it. Supply only the remote audio file.

## Align and evaluate

```sh
python3 align.py --live private/live.jsonl --segments private/segments.json --meta private/meta.json --named private/note.md --self-name 'Your Name' --out-reference private/ref.json --out-segments private/segs.json
.build/release/voice-check separate --models private/models --audio private/remote.m4a --segments private/segs.json --out private/sep.json
python3 score.py --reference private/ref.json --separation private/sep.json --segments private/segs.json --json
python3 score.py --turns-only private/sep.json
```

Alignment uses the last transcript heading, Unicode letter/number normalization,
and monotone character matches of at least two characters. Acceptance requires
three matched characters, 40% coverage, and 80% speaker purity. Self matches are
excluded. Anonymous P1, P2, ... labels follow descending accepted duration.
Alignment coverage summaries sum line durations; evaluation uses their union.
Reference quality depends on the two transcripts agreeing; inspect coverage
before interpreting separation scores.

To measure the assignment ceiling and optionally evaluate Whisper boundaries:

```sh
python3 make_turns.py --reference private/ref.json --out private/true-turns.json
.build/release/voice-check assign --turns private/true-turns.json --segments private/segs.json --out private/ceiling.json
.build/release/voice-check transcribe --models private/models --audio private/remote.m4a --out private/w.json
.build/release/voice-check assign --turns private/sep-turns.json --segments private/w.json --out private/a.json
python3 score.py --reference private/ref.json --separation private/sep.json --segments private/segs.json --ceiling private/ceiling.json --whisper-segments private/w.json --whisper-assigned private/a.json --json
```

For `sep-turns.json`, copy only the `turns` array from `sep.json`; `assign` accepts
an array, not the separation envelope. All segment arrays contain only `start`
and `end` in remote track seconds. `assign` renumbers winning voices exactly as
the app does. Segment order is preserved, including unsorted input.

## Metrics

The grid samples half-open intervals at multiples of 10 ms. Earlier reference
starts win overlaps (input order breaks ties); later hypothesis starts win
(later input order breaks ties). The `lines` variant uses the same reference
overlap precedence, choosing each line's greatest summed overlap with turns.
Uncovered or null labels are wrong and remain in the denominator.

Shares use all reference seconds. One-to-one mapping maximizes correct time;
many-to-one maps each voice to its largest person total. Recall is the average
per-person recall under those mappings. Only persons with at least 10 seconds
count toward person, split, merge, and recall statistics. Smaller persons are
reported separately and remain in the denominator and mapping optimization.
Equal-score one-to-one mappings favor higher eligible-person recall.

Splits require two voices with at least 5 seconds and 5% of a person's time each.
Merged voices need at least 5 seconds and 20% of each of two eligible persons'
times. Merges needed counts excess voices with at least 5 reference seconds
mapped to each person by the many-to-one mapping, including smaller persons. Labels anywhere
include labels outside the reference; the 5-second count uses only reference
coverage. JSON includes confusion seconds with explicit person and voice axes.
The optimal mapping supports at most 12 persons and 30 voices.

`--turns-only` unions overlapping turns per voice and reports each voice's time,
the largest voice's share of summed voice time, and distinct assigned labels.
These diagnostics do not need a reference.

Run synthetic tests from the repository root:

```sh
python3 -m unittest discover tools/voice-check/tests
```
