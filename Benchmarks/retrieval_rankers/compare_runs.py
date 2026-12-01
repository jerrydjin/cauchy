#!/usr/bin/env python3
"""Require three ranker runs to agree, then print the comparison."""

import json
import sys
from collections import defaultdict

RANKERS = ["bm25", "rrf", "rrf_bm25_x2", "rrf_bm25_x3", "bm25_top20_rerank"]
LABELS = {
    "bm25": "BM25",
    "rrf": "RRF",
    "rrf_bm25_x2": "RRF x2",
    "rrf_bm25_x3": "RRF x3",
    "bm25_top20_rerank": "rerank 20",
}
TYPES = ["named", "second_named", "paraphrase", "assumption", "notation", "late"]


def load(path):
    with open(path) as handle:
        return json.load(handle)


def signature(report):
    rows = []
    for question in report["questions"]:
        rows.append({
            "id": question["id"],
            "type": question["type"],
            "ranks": question["ranks"],
            "pages": question["pages"],
            "lexical": question["lexical"],
        })
    return rows


def mrr(ranks):
    if not ranks:
        return 0.0
    return sum((1 / rank) if rank else 0 for rank in ranks) / len(ranks)


def hits(ranks, k):
    return sum(1 for rank in ranks if 0 < rank <= k)


def median(values):
    ordered = sorted(values)
    return ordered[len(ordered) // 2]


def main():
    if len(sys.argv) != 4:
        print("usage: compare_runs.py run-1.json run-2.json run-3.json", file=sys.stderr)
        return 1
    reports = [load(path) for path in sys.argv[1:]]
    first = signature(reports[0])
    for index, report in enumerate(reports[1:], start=2):
        if signature(report) != first:
            print(f"run {index} disagrees with run 1", file=sys.stderr)
            return 1
    questions = reports[0]["questions"]
    print(f"questions {len(questions)}  determinism ok: 3 runs, identical pages, ranks, and lexical terms")
    print()
    header = "group n " + " ".join(f"{LABELS[name]}_h1 {LABELS[name]}_h5 {LABELS[name]}_mrr" for name in RANKERS)
    print(header)

    def emit(label, rows):
        cells = [label, str(len(rows))]
        for name in RANKERS:
            ranks = [row["ranks"][name] for row in rows]
            cells.append(f"{hits(ranks, 1)}/{len(rows)}")
            cells.append(f"{hits(ranks, 5)}/{len(rows)}")
            cells.append(f"{mrr(ranks):.4f}")
        print(" ".join(cells))

    emit("all", questions)
    by_type = defaultdict(list)
    by_paper = defaultdict(list)
    for question in questions:
        by_type[question["type"]].append(question)
        by_paper[question["paper"]].append(question)
    for name in TYPES:
        emit(name, by_type[name])
    print()
    for paper in reports[0]["timings"]["papers"]:
        emit(paper["paper"], by_paper[paper["paper"]])

    print()
    print("paraphrase questions")
    for question in by_type["paraphrase"]:
        ranks = " ".join(f"{name}={question['ranks'][name]}" for name in RANKERS)
        print(f"  {question['id']} {question['paper']} {ranks}")

    print()
    print("flips vs BM25 (rank differs)")
    for name in RANKERS:
        if name == "bm25":
            continue
        flips = [row for row in questions if row["ranks"][name] != row["ranks"]["bm25"]]
        print(f"  {name} {len(flips)}")
        for row in flips:
            print(
                f"    {row['id']} {row['paper']} {row['type']} "
                f"bm25={row['ranks']['bm25']} {name}={row['ranks'][name]}"
            )

    print()
    print("build cpu sums")
    bm25_sums = []
    embed_sums = []
    for report in reports:
        papers = report["timings"]["papers"]
        bm25_sums.append(sum(paper["bm25_build_cpu_ms"] for paper in papers))
        embed_sums.append(sum(paper["embed_build_cpu_ms"] for paper in papers))
        print(
            f"  run bm25 {bm25_sums[-1]} embed {embed_sums[-1]}"
        )
    print(f"median bm25 {median(bm25_sums)} embed {median(embed_sums)}")

    content = 0
    rare = 0
    moderate = 0
    short = 0
    for question in questions:
        terms = question["lexical"]["shared_content_terms"]
        if terms:
            content += 1
        if any(term["document_frequency"] == 1 for term in terms):
            rare += 1
        if any(1 <= term["document_frequency"] <= 3 for term in terms):
            moderate += 1
        if question["lexical"]["shared_short_tokens"]:
            short += 1
    print()
    print(
        f"lexical shared_content {content}/{len(questions)} "
        f"df1 {rare}/{len(questions)} df<=3 {moderate}/{len(questions)} "
        f"shared_short {short}/{len(questions)}"
    )
    tilted = moderate * 2 >= len(questions)
    print(f"lexically_tilted {str(tilted).lower()} (precommitted: df<=3 on at least half)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
