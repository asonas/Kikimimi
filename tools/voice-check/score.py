"""Score anonymous speaker labels on a 10 ms reference grid."""
import argparse
from collections import Counter, defaultdict
import heapq
import json
import math

from common import interval, load, main_guard


def ticks(row):
    start, end = interval(row)
    # Evaluate half-open intervals at grid points t = k / 100.
    return range(max(0, math.ceil(start * 100 - 1e-8)),
                 max(0, math.ceil(end * 100 - 1e-8)))


def reference_grid(lines):
    grid = {}
    for row in sorted(lines, key=lambda r: r["start"]):
        for tick in ticks(row):
            grid.setdefault(tick, row["speaker"])
    return grid


def coverage(rows, grid):
    """Latest start wins; equal starts use the later input row."""
    ordered = sorted(enumerate(rows), key=lambda pair: pair[1]["start"])
    active, position = [], 0
    for tick in sorted(grid):
        time = tick / 100
        while position < len(ordered) and ordered[position][1]["start"] <= time + 1e-10:
            index, row = ordered[position]
            heapq.heappush(active, (-row["start"], -index, row["end"], row.get("voice")))
            position += 1
        while active and active[0][2] <= time + 1e-10:
            heapq.heappop(active)
        yield tick, active[0][3] if active else None


def assigned_rows(segments, assigned):
    if len(segments) != len(assigned):
        raise ValueError("Assignment count differs from segment count")
    return [dict(start=row["start"], end=row["end"], voice=voice)
            for row, voice in zip(segments, assigned)]


def line_rows(lines, turns):
    result = []
    ordered = sorted(turns, key=lambda r: r["start"])
    for row in lines:
        overlap = Counter()
        for turn in ordered:
            amount = max(0, min(row["end"], turn["end"]) - max(row["start"], turn["start"]))
            if amount and turn.get("voice") is not None:
                overlap[turn["voice"]] += amount
        voice = max(overlap, key=overlap.get) if overlap else None
        result.append(dict(start=row["start"], end=row["end"], voice=voice))
    return result


def optimal(matrix, persons, voices, totals, eligible):
    """Maximize correct ticks, breaking ties by macro recall of eligible persons."""
    if len(persons) > 12 or len(voices) > 30:
        raise ValueError("Optimal mapping supports at most 12 persons and 30 voices")
    dp = {0: (0, 0.0)}
    for voice in voices:
        updated = dict(dp)
        for mask, (correct, recall) in dp.items():
            for i, person in enumerate(persons):
                if mask & (1 << i):
                    continue
                amount = matrix[person][voice]
                if not amount:
                    continue
                candidate = (correct + amount, recall + (amount / totals[person] if person in eligible else 0))
                target = mask | (1 << i)
                if candidate > updated.get(target, (-1, -1)):
                    updated[target] = candidate
        dp = updated
    return max(dp.values())


def evaluate(grid, rows, earliest=False):
    for row in rows:
        interval(row)
        voice = row.get("voice")
        if voice is not None and (isinstance(voice, bool) or not isinstance(voice, int)):
            raise ValueError("Voice must be an integer or null")
    voices = sorted({r["voice"] for r in rows if r.get("voice") is not None})
    totals = Counter(grid.values())
    persons = sorted(totals)
    eligible = {p for p in persons if totals[p] >= 1000}
    matrix = {p: Counter() for p in persons}
    unlabelled = 0
    if earliest:
        # Reference line winners must agree with reference_grid, including ties.
        hypothesis = {}
        for row in sorted(rows, key=lambda r: r["start"]):
            for tick in ticks(row):
                if tick in grid:
                    hypothesis.setdefault(tick, row["voice"])
        samples = ((t, hypothesis.get(t)) for t in grid)
    else:
        samples = coverage(rows, grid)
    for tick, voice in samples:
        if voice is None:
            unlabelled += 1
        else:
            matrix[grid[tick]][voice] += 1
    voice_totals = {v: sum(matrix[p][v] for p in persons) for v in voices}
    best, recall = optimal(matrix, persons, voices, totals, eligible)
    mapping = {v: max(persons, key=lambda p: matrix[p][v]) for v in voices} if persons else {}
    many = sum(matrix[p][v] for v, p in mapping.items())
    many_recall = sum(sum(matrix[p][v] for v in voices if mapping[v] == p) / totals[p]
                      for p in eligible)
    splits = sum(sum(matrix[p][v] >= 500 and matrix[p][v] >= .05 * totals[p]
                     for v in voices) >= 2 for p in eligible)
    merges = sum(sum(matrix[p][v] >= 500 and matrix[p][v] >= .2 * totals[p]
                     for p in eligible) >= 2 for v in voices)
    needed = sum(max(0, sum(voice_totals[v] >= 500 and mapping.get(v) == p
                            for v in voices) - 1) for p in persons)
    denominator = len(grid)
    return dict(labels=len(voices), labelsAtLeast5Seconds=sum(n >= 500 for n in voice_totals.values()),
                oneToOneShare=best / denominator if denominator else 0,
                manyToOneShare=many / denominator if denominator else 0,
                oneToOneRecall=recall / len(eligible) if eligible else 0,
                manyToOneRecall=many_recall / len(eligible) if eligible else 0,
                unlabelledShare=unlabelled / denominator if denominator else 0,
                splitPersons=splits, mergedVoices=merges, mergesNeeded=needed,
                confusion=dict(persons=persons, voices=voices,
                               seconds=[[matrix[p][v] / 100 for v in voices] for p in persons]))


def score(reference, separation, segments, ceiling=None, whisper_segments=None, whisper_assigned=None):
    lines = reference["lines"]
    grid = reference_grid(lines)
    totals = Counter(grid.values())
    variants = {"app": assigned_rows(segments, separation["assigned"]),
                "turns": separation["turns"], "lines": line_rows(lines, separation["turns"])}
    if ceiling is not None:
        variants["ceiling"] = assigned_rows(segments, ceiling["assigned"])
    if (whisper_segments is None) != (whisper_assigned is None):
        raise ValueError("Both Whisper inputs are required")
    if whisper_segments is not None:
        variants["whisper"] = assigned_rows(whisper_segments, whisper_assigned["assigned"])
    return dict(referenceSeconds=len(grid) / 100,
                persons=sum(n >= 1000 for n in totals.values()),
                smallerPersons=[dict(person=p, seconds=n / 100) for p, n in sorted(totals.items()) if n < 1000],
                singleVoiceBaseline=max(totals.values(), default=0) / len(grid) if grid else 0,
                variants={name: evaluate(grid, rows, earliest=name == "lines") for name, rows in variants.items()})


def turns_only(separation):
    turns = separation["turns"]
    # Union intervals per voice so overlapping turns do not double-count one voice.
    grouped = defaultdict(list)
    for turn in turns:
        grouped[turn["voice"]].append(interval(turn))
    seconds = {}
    for voice, spans in sorted(grouped.items()):
        total, previous_end = 0.0, -math.inf
        for start, end in sorted(spans):
            total += max(0, end - max(start, previous_end))
            previous_end = max(previous_end, end)
        seconds[voice] = total
    total = sum(seconds.values())
    return dict(voices=len(seconds), secondsPerVoice=seconds,
                topVoiceShare=max(seconds.values(), default=0) / total if total else 0,
                assignedLabels=sorted({v for v in separation.get("assigned", []) if v is not None}),
                assignedHasUnlabelled=None in separation.get("assigned", []))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("reference", "separation", "segments", "ceiling", "whisper-segments", "whisper-assigned", "turns-only"):
        parser.add_argument("--" + option)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    if args.turns_only:
        result = turns_only(load(args.turns_only))
    else:
        if not all((args.reference, args.separation, args.segments)):
            parser.error("--reference, --separation, and --segments are required")
        result = score(load(args.reference), load(args.separation), load(args.segments),
                       load(args.ceiling) if args.ceiling else None,
                       load(args.whisper_segments) if args.whisper_segments else None,
                       load(args.whisper_assigned) if args.whisper_assigned else None)
    if not args.json:
        for variant in result.get("variants", {}).values():
            variant.pop("confusion")
    print(json.dumps(result, indent=2, sort_keys=True, allow_nan=False))


if __name__ == "__main__":
    main_guard(main)
