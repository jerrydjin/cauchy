#!/usr/bin/env python3
"""Fail unless three retrieval-check runs return the same pages and ranks.

Timings are reported and are not part of the equality check. MRR is the mean
of 1/rank over questions, with a miss (rank 0) contributing 0.
"""

import json
import sys
from collections import defaultdict
from pathlib import Path


def load(path: str) -> dict:
    return json.loads(Path(path).read_text())


def signature(payload: dict) -> list:
    rows = []
    for question in payload["questions"]:
        rows.append({
            "id": question["id"],
            "paper": question["paper"],
            "pages": question["pages"],
            "rank": question["rank"],
        })
    return rows


def rate(ranks: list[int], cutoff: int) -> tuple[int, int]:
    hits = sum(1 for rank in ranks if 0 < rank <= cutoff)
    return hits, len(ranks)


def mrr(ranks: list[int]) -> float:
    if not ranks:
        return 0.0
    return sum((1.0 / rank) if rank else 0.0 for rank in ranks) / len(ranks)


def fmt_rate(hits: int, total: int) -> str:
    return f"{hits}/{total} ({hits / total:.3f})" if total else "0/0"


def fmt_mrr(ranks: list[int]) -> str:
    return f"{mrr(ranks):.4f}"


def summarize(payload: dict) -> str:
    questions = payload["questions"]
    lines = []
    lines.append(f"questions {len(questions)} papers {len({q['paper'] for q in questions})}")
    ranks = [q["rank"] for q in questions]
    lines.append(
        "total  "
        f"hit@1 {fmt_rate(*rate(ranks, 1))}  "
        f"hit@5 {fmt_rate(*rate(ranks, 5))}  "
        f"MRR {fmt_mrr(ranks)}"
    )
    lines.append("")
    lines.append("paper cohort n hit@1 hit@5 mrr")
    by_paper: dict[str, list] = defaultdict(list)
    for question in questions:
        by_paper[question["paper"]].append(question)
    for paper, rows in by_paper.items():
        paper_ranks = [row["rank"] for row in rows]
        lines.append(
            f"{paper} {rows[0]['cohort']} {len(rows)} "
            f"{fmt_rate(*rate(paper_ranks, 1))} {fmt_rate(*rate(paper_ranks, 5))} {fmt_mrr(paper_ranks)}"
        )
    return "\n".join(lines)


def timing_table(payloads: list[dict]) -> str:
    lines = ["", "build timings (not part of the equality check)"]
    lines.append("run sum_build_cpu_ms sum_build_wall_ms median_first_ask_wall_ms")
    per_run_cpu = []
    per_run_wall = []
    per_run_ask = []
    for index, payload in enumerate(payloads, start=1):
        papers = payload["timings"]["papers"]
        cpu = sum(paper["build_cpu_ms"] for paper in papers)
        wall = sum(paper["build_wall_ms"] for paper in papers)
        asks = sorted(paper["first_ask_wall_ms"] for paper in papers)
        median_ask = asks[len(asks) // 2]
        per_run_cpu.append(cpu)
        per_run_wall.append(wall)
        per_run_ask.append(median_ask)
        lines.append(f"{index} {cpu} {wall} {median_ask}")
    def median(values: list[int]) -> int:
        ordered = sorted(values)
        return ordered[len(ordered) // 2]
    lines.append(
        f"median {median(per_run_cpu)} {median(per_run_wall)} {median(per_run_ask)}"
    )
    return "\n".join(lines)


def main() -> None:
    if len(sys.argv) != 4:
        raise SystemExit("usage: compare_runs.py run1.json run2.json run3.json")
    payloads = [load(path) for path in sys.argv[1:]]
    signatures = [signature(payload) for payload in payloads]
    if not signatures[0] == signatures[1] == signatures[2]:
        print("retrieval results differ across runs", file=sys.stderr)
        for index, rows in enumerate(signatures, start=1):
            print(f"--- run {index} ---", file=sys.stderr)
            print(json.dumps(rows, indent=2), file=sys.stderr)
        raise SystemExit(1)
    print(summarize(payloads[0]))
    print(timing_table(payloads))
    print("determinism ok: 3 runs, identical pages and ranks")
    questions = payloads[0]["questions"]
    ranks = [question["rank"] for question in questions]
    hit5, total = rate(ranks, 5)
    score = mrr(ranks)
    # The published baseline MRR 0.5514 is this set's exact 0.551388...
    # rounded to four decimals. Compare the printed figure, not a cutoff
    # one ulp above the value that produced it.
    if hit5 < 57 or total != 72 or round(score, 4) < 0.5514:
        raise SystemExit(f"below the BM25 baseline: hit@5 {hit5}/{total} MRR {score:.4f}")
    floor = {
        "2610.20976": 4,
        "2610.21341": 5,
        "2610.19333": 5,
        "2610.13792": 6,
        "2610.14991": 4,
        "2610.21627": 5,
        "2301.02591": 5,
        "2301.13423": 5,
        "2201.01899": 2,
        "2102.00901": 5,
        "2501.06662": 5,
        "2301.02670": 6,
    }
    by_paper = defaultdict(list)
    for question in questions:
        by_paper[question["paper"]].append(question["rank"])
    for paper, paper_ranks in by_paper.items():
        hits, _ = rate(paper_ranks, 5)
        if hits < floor[paper]:
            raise SystemExit(f"{paper} hit@5 {hits}/6 is below the BM25 baseline {floor[paper]}/6")


if __name__ == "__main__":
    main()
