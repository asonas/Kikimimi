from collections import Counter
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import align
import make_turns
import score


def span(start, end, **fields):
    return dict(start=start, end=end, **fields)


class AlignmentTests(unittest.TestCase):
    def test_offsets_order_last_heading_and_anonymity(self):
        meta = {"tracks": {"remote": {"firstSampleHostSeconds": 102},
                           "self": {"firstSampleHostSeconds": 100}}}
        live = [dict(id=2, track="remote", text="Beta words", start=4, end=6),
                dict(id=0, track="self", text="Intro", start=0, end=1),
                dict(id=1, track="remote", text="Alpha words", start=0, end=4),
                {"track": "remote"}]
        note = ("# \u6587\u5b57\u8d77\u3053\u3057\n**Old:**Ignored\n"
                "# \u6587\u5b57\u8d77\u3053\u3057\n**Me:**Intro\n"
                "**Alice:**Alpha\nwords\n**Bob\uff1a**Beta words\n")
        ref, segments = align.align(live, {"segments": [
            span(6, 8, speaker="remote"), span(0, 1, speaker="self"),
            span(1, 4.1236, speaker="remote")]}, meta, note, "Me")
        self.assertEqual(segments, [span(4, 6), span(0, 2.124)])
        self.assertEqual(ref["lines"], [span(0, 4, speaker="P1"), span(4, 6, speaker="P2")])
        self.assertEqual(ref["acceptedSeconds"], 6)
        self.assertEqual(ref["namedRemoteSpeakers"], 2)
        self.assertNotIn("Alice", json.dumps(ref))
        self.assertNotIn("words", json.dumps(ref))

    def test_purity_self_and_unmatched(self):
        texts = ["abcdefgh", "ijklmnop", "qrstuvwx", "!!!!"]
        live = [dict(id=i, track="remote", text=text, start=i * 10, end=(i + 1) * 10)
                for i, text in enumerate(texts)]
        note = ("# \u6587\u5b57\u8d77\u3053\u3057\n**Alice:**abcd\n**Bob:**efgh\n"
                "**Me:**ijklmnop\n**Alice:**qrstuvwx")
        meta = {"tracks": {t: {"firstSampleHostSeconds": 10} for t in ("remote", "self")}}
        ref, _ = align.align(live, {"segments": []}, meta, note, "Me")
        for key in ("acceptedSeconds", "selfSeconds", "impureSeconds", "unmatchedSeconds"):
            self.assertEqual(ref[key], 10)
        self.assertEqual(ref["remoteLiveSeconds"], 40)
        self.assertEqual(ref["lines"], [span(20, 30, speaker="P1")])

    def test_normalization(self):
        self.assertEqual(align.normalize("\uff21\uff22\uff11! e\u0301"), "ab1\u00e9")

    def test_short_match_rejected(self):
        meta = {"tracks": {t: {"firstSampleHostSeconds": 0} for t in ("remote", "self")}}
        ref, _ = align.align([dict(id=0, track="remote", start=0, end=4, text="ab")],
                             {"segments": []}, meta,
                             "# \u6587\u5b57\u8d77\u3053\u3057\n**Alice:**ab", "Me")
        self.assertEqual(ref["unmatchedSeconds"], 4)


class ScoreTests(unittest.TestCase):
    def test_one_to_one_many_to_one_split_and_uncovered(self):
        grid = score.reference_grid([span(0, 20, speaker="P1"), span(20, 40, speaker="P2")])
        rows = [span(0, 10, voice=0), span(10, 20, voice=1), span(20, 30, voice=2)]
        result = score.evaluate(grid, rows)
        self.assertEqual(result["oneToOneShare"], .5)
        self.assertEqual(result["manyToOneShare"], .75)
        self.assertEqual(result["oneToOneRecall"], .5)
        self.assertEqual(result["manyToOneRecall"], .75)
        self.assertEqual(result["unlabelledShare"], .25)
        self.assertEqual(result["splitPersons"], 1)
        self.assertEqual(result["mergesNeeded"], 1)
        self.assertEqual(result["mergedVoices"], 0)

    def test_merge_count_and_small_person_denominator(self):
        ref = {"lines": [span(0, 20, speaker="P1"), span(20, 40, speaker="P2"),
                         span(40, 45, speaker="P3")]}
        separation = {"turns": [span(0, 40, voice=0)], "assigned": [0]}
        result = score.score(ref, separation, [span(0, 40)])
        self.assertEqual(result["persons"], 2)
        self.assertEqual(result["smallerPersons"], [dict(person="P3", seconds=5)])
        app = result["variants"]["app"]
        self.assertEqual(app["mergedVoices"], 1)
        self.assertAlmostEqual(app["oneToOneShare"], 20 / 45)
        self.assertAlmostEqual(app["manyToOneShare"], 20 / 45)
        self.assertEqual(app["oneToOneRecall"], .5)
        self.assertAlmostEqual(result["singleVoiceBaseline"], 20 / 45)

    def test_overlap_precedence_and_grid_union(self):
        grid = score.reference_grid([span(0, 20, speaker="P1"), span(10, 30, speaker="P2")])
        self.assertEqual(dict(Counter(grid.values())), {"P1": 2000, "P2": 1000})
        rows = [span(0, 30, voice=0), span(20, 25, voice=1)]
        values = dict(score.coverage(rows, grid))
        self.assertEqual(values[2100], 1)
        self.assertEqual(values[2600], 0)
        self.assertEqual(len(grid), 3000)

    def test_optional_variants_and_label_counts(self):
        ref = {"lines": [span(0, 20, speaker="P1")]}
        segments = [span(0, 20), span(30, 40)]
        sep = {"turns": [span(0, 20, voice=4)], "assigned": [0, 9]}
        result = score.score(ref, sep, segments, {"assigned": [0, 1]},
                             [span(0, 10)], {"assigned": [2]})
        self.assertEqual(result["variants"]["app"]["labels"], 2)
        self.assertEqual(result["variants"]["app"]["labelsAtLeast5Seconds"], 1)
        self.assertEqual(result["variants"]["ceiling"]["oneToOneShare"], 1)
        self.assertEqual(result["variants"]["whisper"]["oneToOneShare"], .5)
        self.assertEqual(result["variants"]["lines"]["oneToOneShare"], 1)

    def test_line_overlap_totals_and_earlier_reference(self):
        rows = score.line_rows([span(0, 20, speaker="P1")],
                               [span(0, 6, voice=8), span(8, 14, voice=8), span(1, 12, voice=9)])
        self.assertEqual(rows[0]["voice"], 8)
        lines = [span(0, 20, speaker="P1"), span(10, 30, speaker="P2")]
        result = score.evaluate(score.reference_grid(lines),
                                [span(0, 20, voice=0), span(10, 30, voice=1)], earliest=True)
        self.assertEqual(result["oneToOneShare"], 1)

    def test_fractional_grid_and_empty(self):
        self.assertEqual(list(score.ticks(span(.005, .025))), [1, 2])
        self.assertEqual(score.evaluate({}, [span(0, 10, voice=1)])["labels"], 1)
        with self.assertRaises(ValueError):
            score.assigned_rows([span(0, 1)], [])

    def test_optimal_mapping_beats_greedy(self):
        grid = score.reference_grid([span(0, 17, speaker="P1"), span(17, 25, speaker="P2")])
        rows = [span(0, 9, voice=0), span(9, 17, voice=1), span(17, 25, voice=0)]
        result = score.evaluate(grid, rows)
        self.assertEqual(result["oneToOneShare"], 16 / 25)
        self.assertEqual(result["manyToOneShare"], 17 / 25)

    def test_small_person_merges_needed(self):
        grid = score.reference_grid([span(0, 9, speaker="P1")])
        # Each voice exceeds five seconds through overlap on different labels
        # only when there are at least ten reference seconds, so a small person
        # can contribute only via voices also covering another person.
        grid.update(score.reference_grid([span(9, 19, speaker="P2")]))
        rows = [span(0, 4.5, voice=0), span(4.5, 9, voice=1),
                span(9, 11, voice=0), span(11, 13, voice=1), span(13, 19, voice=2)]
        result = score.evaluate(grid, rows)
        self.assertEqual(result["mergesNeeded"], 1)
        self.assertEqual(result["splitPersons"], 0)

    def test_turns_and_make_turns(self):
        turns = make_turns.make_turns({"lines": [span(0, 10, speaker="P2")]})
        self.assertEqual(turns, [span(0, 10, voice=1)])
        result = score.turns_only({"turns": turns, "assigned": [0, None]})
        self.assertEqual(result["voices"], 1)
        self.assertEqual(result["topVoiceShare"], 1)
        self.assertEqual(result["assignedLabels"], [0])

    def test_cli_json(self):
        with tempfile.TemporaryDirectory(dir=ROOT / "tests") as directory:
            directory = Path(directory)
            files = {"ref.json": {"lines": [span(0, 20, speaker="P1")]},
                     "sep.json": {"turns": [span(0, 10, voice=3)], "assigned": [0]},
                     "segs.json": [span(0, 10)]}
            for name, data in files.items():
                (directory / name).write_text(json.dumps(data), encoding="utf-8")
            run = subprocess.run([sys.executable, str(ROOT / "score.py"),
                                  "--reference", str(directory / "ref.json"),
                                  "--separation", str(directory / "sep.json"),
                                  "--segments", str(directory / "segs.json"), "--json"],
                                 capture_output=True, text=True, check=True)
            result = json.loads(run.stdout)
            self.assertEqual(result["variants"]["app"]["oneToOneShare"], .5)
            self.assertEqual(result["variants"]["app"]["confusion"]["seconds"], [[10]])


if __name__ == "__main__":
    unittest.main()
