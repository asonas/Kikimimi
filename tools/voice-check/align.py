"""Align private transcript text in memory and export anonymous reference times."""
import argparse
from collections import Counter, defaultdict
import difflib
import json
import math
import re
import unicodedata

from common import interval, load, main_guard, save


def normalize(text):
    return "".join(c for c in unicodedata.normalize("NFKC", text).lower()
                   if unicodedata.category(c)[0] in "LN")


def named_turns(note):
    lines = note.splitlines()
    headings = [i for i, line in enumerate(lines)
                if re.match(r"^\s{0,3}#{1,6}\s+", line)
                and line.rstrip("* ").endswith("\u6587\u5b57\u8d77\u3053\u3057")]
    if not headings:
        raise ValueError("Missing transcript heading")
    turns = []
    current = None
    for line in lines[headings[-1] + 1:]:
        match = re.match(r"^\*\*(.+?)[:\uff1a]\*\*(.*)$", line)
        if match:
            current = [match[1].strip(), match[2]]
            turns.append(current)
        elif re.match(r"^\s{0,3}#{1,6}\s+", line):
            current = None
        elif line.strip() and current is not None:
            current[1] += " " + line.strip()
    return turns


def align(live, segments, meta, note, self_name):
    hosts = {t: meta["tracks"][t]["firstSampleHostSeconds"] for t in ("remote", "self")}
    if not all(isinstance(v, (int, float)) and math.isfinite(v)
               for v in hosts.values()):
        raise ValueError("Invalid track offset")
    origin = min(hosts.values())
    offsets = {t: v - origin for t, v in hosts.items()}
    output_segments = []
    for row in segments["segments"]:
        if row["speaker"] == "remote":
            start, end = interval(row)
            output_segments.append({"start": max(0, round(start - offsets["remote"], 3)),
                                    "end": max(0, round(end - offsets["remote"], 3))})
    valid = []
    for row in live:
        if not isinstance(row, dict) or not {"id", "track", "start", "end", "text"} <= row.keys():
            continue
        if row["track"] not in offsets:
            continue
        interval(row)
        valid.append(row)
    valid.sort(key=lambda r: r["start"] + offsets[r["track"]])
    live_chars, line_ids, lengths = [], [], []
    for i, row in enumerate(valid):
        chars = normalize(row["text"])
        live_chars.extend(chars)
        line_ids.extend([i] * len(chars))
        lengths.append(len(chars))
    named_chars, owners = [], []
    counts = Counter()
    for name, text in named_turns(note):
        chars = normalize(text)
        counts[name] += len(chars)
        named_chars.extend(chars)
        owners.extend([name] * len(chars))
    votes = defaultdict(Counter)
    matcher = difflib.SequenceMatcher(None, "".join(live_chars), "".join(named_chars), autojunk=False)
    for block in matcher.get_matching_blocks():
        if block.size >= 2:
            for j in range(block.size):
                votes[line_ids[block.a + j]][owners[block.b + j]] += 1
    summary = dict(remoteLiveSeconds=0.0, acceptedSeconds=0.0, selfSeconds=0.0,
                   impureSeconds=0.0, unmatchedSeconds=0.0,
                   namedRemoteSpeakers=sum(name != self_name for name in counts),
                   namedCharsPerSpeaker=sorted((n for name, n in counts.items()
                                                if name != self_name), reverse=True))
    accepted, times = [], Counter()
    for i, row in enumerate(valid):
        if row["track"] != "remote":
            continue
        seconds = row["end"] - row["start"]
        summary["remoteLiveSeconds"] += seconds
        matched = sum(votes[i].values())
        if matched < 3 or matched < 0.4 * lengths[i]:
            summary["unmatchedSeconds"] += seconds
            continue
        name, top = votes[i].most_common(1)[0]
        if top < 0.8 * matched:
            summary["impureSeconds"] += seconds
        elif name == self_name:
            summary["selfSeconds"] += seconds
        else:
            summary["acceptedSeconds"] += seconds
            times[name] += seconds
            accepted.append((row, name))
    numbers = {name: "P%d" % (i + 1) for i, name in enumerate(sorted(times, key=lambda n: -times[n]))}
    summary["lines"] = [{"start": row["start"], "end": row["end"], "speaker": numbers[name]}
                        for row, name in accepted]
    return summary, output_segments


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("live", "segments", "meta", "named", "self-name", "out-reference", "out-segments"):
        parser.add_argument("--" + name, required=True)
    args = parser.parse_args()
    with open(args.live, encoding="utf-8") as stream:
        live = [json.loads(line) for line in stream if line.strip()]
    with open(args.named, encoding="utf-8") as stream:
        note = stream.read()
    reference, segments = align(live, load(args.segments), load(args.meta), note, args.self_name)
    save(args.out_reference, reference)
    save(args.out_segments, segments)
    print(json.dumps({k: v for k, v in reference.items() if k != "lines"}, sort_keys=True))


if __name__ == "__main__":
    main_guard(main)
