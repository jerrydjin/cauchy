#!/usr/bin/env python3
"""Median of three open-cost runs. Prints build CPU, build wall, the ask
after the index exists, and idle CPU during the post-build sleep."""

import json
import sys
from pathlib import Path


def median(values: list[int]) -> int:
    ordered = sorted(values)
    return ordered[len(ordered) // 2]


def ms(nanos: int) -> int:
    return int(round(nanos / 1_000_000))


def load(path: Path) -> dict:
    return json.loads(path.read_text())


def main() -> int:
    paths = [Path(arg) for arg in sys.argv[1:]]
    if len(paths) != 3:
        print("usage: summarize.py run1.json run2.json run3.json", file=sys.stderr)
        return 2
    runs = [load(path) for path in paths]
    labels = {run["label"] for run in runs}
    if len(labels) != 1:
        print(f"mixed labels {labels}", file=sys.stderr)
        return 2
    ids = [paper["id"] for paper in runs[0]["papers"]]
    for run in runs[1:]:
        if [paper["id"] for paper in run["papers"]] != ids:
            print("paper order differs", file=sys.stderr)
            return 2

    print(f"label {runs[0]['label']} papers {len(ids)} idle_ms {runs[0]['idleMs']}")
    print("scope build_cpu_ms build_wall_ms ask_wall_ms first_ask_wall_ms idle_cpu_ms")
    sums = []
    for index, run in enumerate(runs, start=1):
        papers = run["papers"]
        row = {
            "build_cpu": sum(paper["buildCPUNs"] for paper in papers),
            "build_wall": sum(paper["buildWallNs"] for paper in papers),
            "ask_wall": sum(paper["askWallNs"] for paper in papers),
            "first_ask": sum(paper["firstAskWallNs"] for paper in papers),
            "idle_cpu": sum(paper["idleCPUNs"] for paper in papers),
        }
        sums.append(row)
        print(
            f"run{index}_sum {ms(row['build_cpu'])} {ms(row['build_wall'])} "
            f"{ms(row['ask_wall'])} {ms(row['first_ask'])} {ms(row['idle_cpu'])}"
        )
    print(
        "median_sum "
        + " ".join(
            str(ms(median([row[key] for row in sums])))
            for key in ("build_cpu", "build_wall", "ask_wall", "first_ask", "idle_cpu")
        )
    )
    if len(ids) > 1:
        run_medians = []
        for run in runs:
            walls = sorted(paper["firstAskWallNs"] for paper in run["papers"])
            run_medians.append(walls[len(walls) // 2])
        print(f"median_of_run_median_first_ask_wall_ms {ms(median(run_medians))}")
    else:
        paper_id = ids[0]
        samples = {key: [] for key in ("buildCPUNs", "buildWallNs", "askWallNs", "firstAskWallNs", "idleCPUNs")}
        pages = []
        for run in runs:
            paper = run["papers"][0]
            pages.append(paper["pages"])
            for key in samples:
                samples[key].append(paper[key])
        print(
            f"paper {paper_id} pages {pages[0]} "
            f"build_cpu_ms {ms(median(samples['buildCPUNs']))} "
            f"build_wall_ms {ms(median(samples['buildWallNs']))} "
            f"ask_wall_ms {ms(median(samples['askWallNs']))} "
            f"first_ask_wall_ms {ms(median(samples['firstAskWallNs']))} "
            f"idle_cpu_ms {ms(median(samples['idleCPUNs']))}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
