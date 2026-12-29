"""Small JSON and interval helpers shared by the offline commands."""
import json
import math
import sys


def load(path):
    with open(path, encoding="utf-8") as stream:
        return json.load(stream)


def save(path, value):
    with open(path, "w", encoding="utf-8") as stream:
        json.dump(value, stream, ensure_ascii=True, indent=2, allow_nan=False)
        stream.write("\n")


def interval(row):
    start, end = row["start"], row["end"]
    if (isinstance(start, bool) or isinstance(end, bool)
            or not isinstance(start, (float, int)) or not isinstance(end, (float, int))
            or not math.isfinite(start) or not math.isfinite(end) or end < start):
        raise ValueError("Invalid interval")
    return start, end


def main_guard(main):
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, OverflowError):
        # Do not echo input content, names, or transcript text in diagnostics.
        print("Error: invalid input or inaccessible file", file=sys.stderr)
        sys.exit(1)
