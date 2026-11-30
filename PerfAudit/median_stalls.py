#!/usr/bin/env python3
"""Median of three stalls-mode PERF logs. Exits 1 when a result mismatches."""

import statistics
import sys

KEYS = [
    "stalls.structure.before.blocked_ms",
    "stalls.structure.before.max_hang_ms",
    "stalls.structure.after.blocked_ms",
    "stalls.structure.after.max_hang_ms",
    "stalls.bibliography.before.blocked_ms",
    "stalls.bibliography.before.max_hang_ms",
    "stalls.bibliography.after.blocked_ms",
    "stalls.bibliography.after.max_hang_ms",
    "stalls.thumbnails.before.blocked_ms",
    "stalls.thumbnails.before.max_hang_ms",
    "stalls.thumbnails.after.blocked_ms",
    "stalls.thumbnails.after.max_hang_ms",
    "stalls.structure.match",
    "stalls.bibliography.match",
    "stalls.thumbnails.match",
]


def parse(path):
    values = {}
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            parts = line.rstrip("\n").split("\t")
            if len(parts) >= 3 and parts[0] == "PERF" and parts[1] in KEYS:
                values[parts[1]] = float(parts[2])
    return values


def main():
    paths = sys.argv[1:]
    runs = [parse(path) for path in paths]
    failed = len(runs) != 3
    print("| metric | " + " | ".join(f"run {i + 1}" for i in range(len(runs))) + " | median |")
    print("| --- | " + " | ".join("---" for _ in runs) + " | --- |")
    for key in KEYS:
        vals = []
        for run in runs:
            if key not in run:
                failed = True
                vals.append(None)
            else:
                vals.append(run[key])
        cells = ["—" if value is None else f"{value:.3f}" for value in vals]
        present = [value for value in vals if value is not None]
        med = f"{statistics.median(present):.3f}" if present else "—"
        print(f"| `{key}` | " + " | ".join(cells) + f" | {med} |")
        if key.endswith(".match") and any(value != 1 for value in present):
            failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
