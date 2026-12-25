"""Convert anonymous reference lines to turns for voice-check assign."""
import argparse
import re
from common import interval, load, main_guard, save


def make_turns(reference):
    turns = []
    for row in reference["lines"]:
        start, end = interval(row)
        if not re.fullmatch(r"P[1-9][0-9]*", row["speaker"]):
            raise ValueError("Invalid anonymous speaker")
        turns.append(dict(start=start, end=end, voice=int(row["speaker"][1:]) - 1))
    return turns


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()
    save(args.out, make_turns(load(args.reference)))


if __name__ == "__main__":
    main_guard(main)
