#!/usr/bin/env python3
"""Median tables for the embedding profile. Reads PerfAudit/out/*.tsv."""

import statistics
import sys
from pathlib import Path


def fields(line):
    parsed = {}
    for part in line.rstrip("\n").split("\t")[1:]:
        if "=" not in part:
            continue
        key, value = part.split("=", 1)
        parsed[key] = value
    return parsed


def load(directory):
    rows = []
    for path in sorted(directory.glob("*.tsv")):
        for line in path.read_text(errors="replace").splitlines():
            if not line.startswith("PERF_"):
                continue
            kind = line.split("\t", 1)[0]
            rows.append((kind, fields(line), path.name))
    return rows


def num(row, key):
    try:
        return float(row[key])
    except (KeyError, ValueError):
        return None


def median(values):
    clean = [value for value in values if value is not None]
    if not clean:
        return None
    return statistics.median(clean)


def fmt(value, digits=3):
    if value is None:
        return ""
    return f"{value:.{digits}f}"


def percentile(values, p):
    if not values:
        return None
    ordered = sorted(values)
    if p <= 0:
        return ordered[0]
    if p >= 1:
        return ordered[-1]
    rank = int(round(p * len(ordered) + 0.499999) )  # ceil(p*n) without importing math.ceil edge
    # nearest-rank: ceil(p * n), 1-based
    import math
    rank = max(1, math.ceil(p * len(ordered)))
    return ordered[rank - 1]


def pearson(xs, ys):
    n = len(xs)
    if n < 3:
        return None
    mx = sum(xs) / n
    my = sum(ys) / n
    num = sum((x - mx) * (y - my) for x, y in zip(xs, ys))
    denx = sum((x - mx) ** 2 for x in xs) ** 0.5
    deny = sum((y - my) ** 2 for y in ys) ** 0.5
    if denx == 0 or deny == 0:
        return None
    return num / (denx * deny)


def fit(xs, ys):
    n = len(xs)
    mx = sum(xs) / n
    my = sum(ys) / n
    varx = sum((x - mx) ** 2 for x in xs)
    if varx == 0:
        return my, 0.0
    slope = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / varx
    return my - slope * mx, slope


def main():
    directory = Path(sys.argv[1] if len(sys.argv) > 1 else "PerfAudit/out")
    rows = load(directory)
    official = {"1", "2", "3"}

    def select(kind, **want):
        found = []
        for row_kind, row, _ in rows:
            if row_kind != kind:
                continue
            if row.get("run") not in official and "run" in want.get("_runs", {"1", "2", "3"}) | set(row.keys()):
                pass
            if row.get("run") not in official:
                continue
            if all(row.get(key) == value for key, value in want.items()):
                found.append(row)
        return found

    lines = []
    def out(text=""):
        lines.append(text)

    hosts = [row for kind, row, _ in rows if kind == "PERF_HOST"]
    if hosts:
        host = hosts[0]
        out(f"Host: {host.get('model')} {host.get('cpu')} ncpu={host.get('ncpu')} active={host.get('active')} mem={host.get('mem_bytes')} os={host.get('os')} arch={host.get('arch')}")
    pdfs = [row for kind, row, _ in rows if kind == "PERF_PDF"]
    if pdfs:
        out(f"PDF: {pdfs[0].get('path')} bytes={pdfs[0].get('bytes')} sha256={pdfs[0].get('sha256')}")
    models = [row for kind, row, _ in rows if kind == "PERF_MODEL" and row.get("tag") == "language_english"]
    if models:
        model = models[0]
        out(f"Model: {model.get('id')} dim={model.get('dim')} revision={model.get('revision')} max_seq={model.get('max_seq')} languages={model.get('languages')} assets={model.get('assets')}")
    out("")

    def build_rows(mode):
        return select("PERF_BUILD", mode=mode)

    stock = build_rows("stock")
    profile = build_rows("profile")
    out("## Build totals (runs 1–3)")
    out("")
    out("| Mode | Run | CPU ms | Wall ms | Thread ms | User ms | Sys ms | Chunks | Pages | QoS | Main |")
    out("| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: |")
    for row in stock + profile:
        out(f"| {row.get('mode')} | {row.get('run')} | {row.get('cpu_ms')} | {row.get('wall_ms')} | {row.get('thread_ms')} | {row.get('user_ms')} | {row.get('sys_ms')} | {row.get('chunks')} | {row.get('pages')} | {row.get('qos')} | {row.get('main')} |")
    out("")
    others = [row for kind, row, _ in rows if kind == "PERF_BUILD" and row.get("run") not in official]
    if others:
        out("Other builds (not in the median):")
        for row in others:
            out(f"  {row.get('mode')} run={row.get('run')} cpu_ms={row.get('cpu_ms')} wall_ms={row.get('wall_ms')} qos={row.get('qos')} chunks={row.get('chunks')}")
        out("")
    out(f"Stock CPU median: {fmt(median([num(row, 'cpu_ms') for row in stock]))} ms")
    out(f"Stock wall median: {fmt(median([num(row, 'wall_ms') for row in stock]))} ms")
    out(f"Profile CPU median: {fmt(median([num(row, 'cpu_ms') for row in profile]))} ms")
    out(f"Profile wall median: {fmt(median([num(row, 'wall_ms') for row in profile]))} ms")
    out("")

    if len(stock) < 3 or len(profile) < 3:
        out(f"INCOMPLETE stock={len(stock)} profile={len(profile)}")
        text = "\n".join(lines) + "\n"
        sys.stdout.write(text)
        return 1

    profile_by_cpu = sorted(profile, key=lambda row: num(row, "cpu_ms") or 0)
    median_run = profile_by_cpu[len(profile_by_cpu) // 2].get("run")
    out(f"Median profile run by CPU: {median_run}")
    out("")

    phases = [row for row in select("PERF_PHASE") if row.get("run") == median_run]
    build_cpu = num(profile_by_cpu[len(profile_by_cpu) // 2], "cpu_ms") or 1
    out("## Exclusive phases, median profile run")
    out("")
    out("| Phase | Kind | Count | CPU ms | % of build CPU | Wall ms | Thread ms | User ms | Sys ms |")
    out("| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    exclusive_cpu = 0.0
    for row in phases:
        cpu = num(row, "cpu_ms") or 0
        if row.get("kind") == "exclusive":
            exclusive_cpu += cpu
        out(f"| {row.get('name')} | {row.get('kind')} | {row.get('count')} | {row.get('cpu_ms')} | {100 * cpu / build_cpu:.2f} | {row.get('wall_ms')} | {row.get('thread_ms')} | {row.get('user_ms')} | {row.get('sys_ms')} |")
    out("")
    out(f"Exclusive sum: {exclusive_cpu:.3f} ms ({100 * exclusive_cpu / build_cpu:.2f}% of build CPU {build_cpu:.3f} ms)")
    out("")

    sums = [row for row in select("PERF_CHUNKSUM") if row.get("run") == median_run]
    out("## Inside the embed loop, median profile run")
    out("")
    out("| Bucket | CPU ms | % of build CPU | Wall ms | Thread ms |")
    out("| --- | ---: | ---: | ---: | ---: |")
    for row in sums:
        cpu = num(row, "cpu_ms") or 0
        out(f"| {row.get('name')} | {row.get('cpu_ms')} | {100 * cpu / build_cpu:.2f} | {row.get('wall_ms')} | {row.get('thread_ms')} |")
    for row in select("PERF_GAP"):
        if row.get("run") == median_run:
            out(f"| {row.get('name')} | {row.get('cpu_ms')} | | | |")
    for row in select("PERF_ACCOUNT"):
        if row.get("run") == median_run:
            out("")
            out(f"Accounted exclusive {row.get('exclusive_cpu_ms')} ms, build {row.get('build_cpu_ms')} ms, unaccounted {row.get('unaccounted_cpu_ms')} ms, {row.get('accounted_pct')}%")
    out("")

    chunks = []
    for kind, row, _ in rows:
        if kind == "PERF_CHUNK" and row.get("run") == median_run and row.get("failed") != "1":
            chunks.append(row)
    infers = [num(row, "infer_cpu_ms") or 0 for row in chunks]
    chars = [num(row, "chars") or 0 for row in chunks]
    tokens = [num(row, "tokens") or 0 for row in chunks]
    out("## Per-chunk inference CPU, median profile run")
    out("")
    out(f"n={len(chunks)} min={fmt(percentile(infers, 0))} median={fmt(percentile(infers, 0.5))} p95={fmt(percentile(infers, 0.95))} max={fmt(percentile(infers, 1))}")
    if chars and infers:
        intercept, slope = fit(chars, infers)
        out(f"Pearson(chars, infer CPU)={pearson(chars, infers):.4f}  fit: infer_ms = {intercept:.4f} + {slope:.6f} * chars")
        out(f"Pearson(tokens, infer CPU)={pearson(tokens, infers):.4f}")
        out(f"chars min/median/p95/max {fmt(percentile(chars, 0), 1)} / {fmt(percentile(chars, 0.5), 1)} / {fmt(percentile(chars, 0.95), 1)} / {fmt(percentile(chars, 1), 1)}")
        out(f"tokens min/median/p95/max {fmt(percentile(tokens, 0), 1)} / {fmt(percentile(tokens, 0.5), 1)} / {fmt(percentile(tokens, 0.95), 1)} / {fmt(percentile(tokens, 1), 1)}")
        ordered = sorted(zip(chars, infers), key=lambda item: item[0])
        width = max(1, len(ordered) // 4)
        out("")
        out("| Char quartile | n | char range | infer CPU median ms | infer CPU sum ms |")
        out("| --- | ---: | --- | ---: | ---: |")
        for index in range(4):
            bucket = ordered[index * width:(index + 1) * width if index < 3 else len(ordered)]
            if not bucket:
                continue
            cpu_values = [item[1] for item in bucket]
            out(f"| Q{index + 1} | {len(bucket)} | {bucket[0][0]:.0f}–{bucket[-1][0]:.0f} | {fmt(statistics.median(cpu_values))} | {fmt(sum(cpu_values))} |")
        total_infer = sum(infers)
        out("")
        out("Skip-shorter-than (sum of measured per-chunk inference CPU, not a separate process):")
        out("")
        out("| Drop if | Dropped chunks | Inference CPU removed ms | Inference CPU kept % |")
        out("| --- | ---: | ---: | ---: |")
        for label, predicate in [
            ("chars < 200", lambda row: (num(row, "chars") or 0) < 200),
            ("chars < 400", lambda row: (num(row, "chars") or 0) < 400),
            ("tokens < 40", lambda row: (num(row, "tokens") or 0) < 40),
            ("tokens < 80", lambda row: (num(row, "tokens") or 0) < 80),
        ]:
            dropped = [row for row in chunks if predicate(row)]
            removed = sum(num(row, "infer_cpu_ms") or 0 for row in dropped)
            kept_pct = 100 * (total_infer - removed) / total_infer if total_infer else 0
            out(f"| {label} | {len(dropped)} | {fmt(removed)} | {kept_pct:.1f} |")
    out("")

    def proto_median(mode, part, key="cpu_ms"):
        values = [num(row, key) for row in select("PERF_PROTO", mode=mode, part=part)]
        return median(values), values

    out("## Prototypes (runs 1–3)")
    out("")
    parts = []
    seen = set()
    for kind, row, _ in rows:
        if kind != "PERF_PROTO" or row.get("run") not in official:
            continue
        key = (row.get("mode"), row.get("part"))
        if key in seen:
            continue
        seen.add(key)
        parts.append(key)
    out("| Mode | Part | CPU median ms | Wall median ms | Thread median ms | Raw CPU |")
    out("| --- | --- | ---: | ---: | ---: | --- |")
    for mode, part in parts:
        cpu, raw = proto_median(mode, part, "cpu_ms")
        wall, _ = proto_median(mode, part, "wall_ms")
        thread, _ = proto_median(mode, part, "thread_ms")
        raw_text = ", ".join(fmt(value) for value in raw)
        out(f"| {mode} | {part} | {fmt(cpu)} | {fmt(wall)} | {fmt(thread)} | {raw_text} |")
    out("")

    def speedup(baseline, candidate):
        if not baseline or not candidate or candidate == 0:
            return None
        return baseline / candidate

    serial_cpu, _ = proto_median("concurrent", "serial_total", "cpu_ms")
    serial_wall, _ = proto_median("concurrent", "serial_wall" if False else "serial_total", "wall_ms")
    conc_cpu, _ = proto_median("concurrent", "concurrent_total", "cpu_ms")
    conc_wall, _ = proto_median("concurrent", "concurrent_total", "wall_ms")
    conc_embed_cpu, _ = proto_median("concurrent", "concurrent_embed", "cpu_ms")
    conc_embed_wall, _ = proto_median("concurrent", "concurrent_embed", "wall_ms")
    serial_embed_cpu, _ = proto_median("concurrent", "serial_embed", "cpu_ms")
    serial_embed_wall, _ = proto_median("concurrent", "serial_embed", "wall_ms")
    sentence_cpu, _ = proto_median("sentence", "sentence_load_and_embed", "cpu_ms")
    sentence_wall, _ = proto_median("sentence", "sentence_load_and_embed", "wall_ms")
    base_cpu, _ = proto_median("grouped", "chunks1000", "cpu_ms")
    base_wall, _ = proto_median("grouped", "chunks1000", "wall_ms")
    out("## Paired speedups")
    out("")
    out(f"Concurrent total CPU speedup vs serial total: {fmt(speedup(serial_cpu, conc_cpu), 2)}x (higher means the candidate uses less CPU)")
    out(f"Concurrent total wall speedup vs serial total: {fmt(speedup(serial_wall, conc_wall), 2)}x")
    out(f"Concurrent embed-only CPU speedup vs serial embed: {fmt(speedup(serial_embed_cpu, conc_embed_cpu), 2)}x")
    out(f"Concurrent embed-only wall speedup vs serial embed: {fmt(speedup(serial_embed_wall, conc_embed_wall), 2)}x")
    out(f"Sentence CPU vs stock build CPU: {fmt(speedup(median([num(row, 'cpu_ms') for row in stock]), sentence_cpu), 2)}x")
    out(f"Sentence wall vs stock build wall: {fmt(speedup(median([num(row, 'wall_ms') for row in stock]), sentence_wall), 2)}x")
    for part in ("floatpool", "merge1600", "merge3200", "page"):
        cpu, _ = proto_median("grouped", part, "cpu_ms")
        wall, _ = proto_median("grouped", part, "wall_ms")
        out(f"Grouped {part} CPU vs chunks1000: {fmt(speedup(base_cpu, cpu), 2)}x  wall {fmt(speedup(base_wall, wall), 2)}x")
    out("")

    out("## Vector identity")
    out("")
    for kind, row, _ in rows:
        if kind == "PERF_COMPARE" and row.get("run") in official:
            out(f"{row.get('mode')} {row.get('part')} run {row.get('run')} max_abs={row.get('max_abs')} top10_same={row.get('top10_same')} { {k: v for k, v in row.items() if 'hash' in k} }")
    out("")
    out("## Synthetic ranking")
    out("")
    for kind, row, _ in rows:
        if kind == "PERF_SYNTHETIC":
            out(f"{row.get('model')} relevant={row.get('relevant')} distractor={row.get('distractor')} winner={row.get('winner')}")
    out("")
    out("## Retrieval digest (profile runs)")
    out("")
    for kind, row, _ in rows:
        if kind == "PERF_DIGEST" and row.get("run") in official:
            out(f"run {row.get('run')} {row.get('query')} sha256={row.get('sha256')} passages={row.get('passages')}")
            out(f"  {row.get('preview')}")
    out("")
    out("## Micro")
    out("")
    for kind, row, _ in rows:
        if kind == "PERF_MICRO":
            out(" ".join(f"{key}={value}" for key, value in row.items()))
    out("")
    notes = [row for kind, row, _ in rows if kind == "PERF_NOTE"]
    errors = [row for kind, row, _ in rows if kind == "PERF_ERROR"]
    if errors:
        out("## Errors")
        for row in errors:
            out(str(row))
    out("")
    out(f"notes={len(notes)} errors={len(errors)}")
    text = "\n".join(lines) + "\n"
    sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
