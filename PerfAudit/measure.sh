#!/bin/bash
# Same-runner before/after for the source reference index.
# Before is origin/main's LLMReferenceIndexBuilder.swift. After is this tree.
# Release build, arXiv 2609.00233, three runs, median. The built index is
# compared on that paper and the other PDFs in PerfAudit/papers.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(pwd)"
out="$root/PerfAudit/out"
papers="$root/PerfAudit/papers"
mkdir -p "$out" "$papers"

git fetch --depth 1 origin main

primary="2609.00233"
src="Cauchy/Services/LLMReferenceIndexBuilder.swift"
fmt="Cauchy/Services/LaTeXFormatter.swift"
backup="$(mktemp)"
fmtbackup="$(mktemp)"
cp "$src" "$backup"
cp "$fmt" "$fmtbackup"
restore() { cp "$backup" "$src"; cp "$fmtbackup" "$fmt"; }
trap restore EXIT

echo "BUILD before $(git rev-parse origin/main)"
git show "origin/main:$src" > "$src"
git show "origin/main:$fmt" > "$fmt"
bash PerfAudit/build.sh
cp "$(cat "$out/binary-path.txt")" "$out/cauchy-before"

echo "BUILD after $(git rev-parse HEAD)"
restore
trap - EXIT
PERF_AUDIT_KEEP_STAGE=1 bash PerfAudit/build.sh
cp "$(cat "$out/binary-path.txt")" "$out/cauchy-after"

run_one() {
  local tag="$1" mode="$2" paper="$3" n="$4"
  local bin="$out/cauchy-$tag"
  local tsv="$out/${tag}-${paper}-run${n}.tsv"
  local dump="$out/${tag}-${paper}-run${n}.json"
  local timing="$out/${tag}-${paper}-run${n}.time"
  /usr/bin/time -l "$bin" \
    --mode "$mode" \
    --pdf "$papers/${paper}.pdf" \
    --dump "$dump" \
    > "$tsv" 2> "$timing"
  echo "RAN $tag $paper run $n"
}

# Interleave so neither binary keeps a warmer file cache for every run.
for n in 1 2 3; do
  run_one before open "$primary" "$n"
  run_one after open "$primary" "$n"
done

# One extra pass that attributes the indexer. It does not write a dump the
# equality check compares, and it is not part of the median.
for tag in before after; do
  "$out/cauchy-$tag" --mode split --pdf "$papers/${primary}.pdf" \
    > "$out/${tag}-split.tsv"
  echo "RAN $tag split"
done

shopt -s nullglob
for pdf in "$papers"/*.pdf; do
  paper="$(basename "$pdf" .pdf)"
  if [[ "$paper" == "$primary" ]]; then
    continue
  fi
  run_one before index "$paper" 1
  run_one after index "$paper" 1
done

export BEFORE_SHA AFTER_SHA
BEFORE_SHA="$(git rev-parse origin/main)"
AFTER_SHA="$(git rev-parse HEAD)"
python3 - <<'PY'
import os, pathlib, statistics
out = pathlib.Path("PerfAudit/out")
primary = "2609.00233"
fields = ("indexer_stage_ms", "indexer_stage_cpu_ms", "open_cpu_ms", "open_wall_ms", "index_entries", "pdf_pages")

def values(tag, field):
    found = []
    for n in (1, 2, 3):
        text = (out / f"{tag}-{primary}-run{n}.tsv").read_text()
        for line in text.splitlines():
            parts = line.split("\t")
            if len(parts) >= 3 and parts[0] == "PERF" and parts[1] == field:
                found.append(float(parts[2]))
                break
        else:
            raise SystemExit(f"missing {field} in {tag} run {n}")
    return found

def time_cpu(tag, n):
    text = (out / f"{tag}-{primary}-run{n}.time").read_text(errors="replace")
    for line in text.splitlines():
        bits = line.split()
        user = sys = None
        for i, bit in enumerate(bits):
            if bit == "user" and i:
                user = float(bits[i - 1])
            elif bit == "sys" and i:
                sys = float(bits[i - 1])
        if user is not None and sys is not None:
            return (user + sys) * 1000
    return None

lines = ["# Indexer before/after", ""]
lines.append(f"Before: `{os.environ['BEFORE_SHA']}` (origin/main indexer). After: `{os.environ['AFTER_SHA']}`.")
lines.append(f"Primary paper: arXiv {primary}. Release `-O`. Three runs, interleaved, median.")
lines.append("")
lines.append("| Metric | before runs | before median | after runs | after median |")
lines.append("| --- | --- | ---: | --- | ---: |")
for field in ("indexer_stage_ms", "indexer_stage_cpu_ms", "open_cpu_ms", "open_wall_ms"):
    before = values("before", field)
    after = values("after", field)
    lines.append(
        f"| {field} | {', '.join(f'{v:.1f}' for v in before)} | {statistics.median(before):.1f} | "
        f"{', '.join(f'{v:.1f}' for v in after)} | {statistics.median(after):.1f} |"
    )
before_cpu = [time_cpu("before", n) for n in (1, 2, 3)]
after_cpu = [time_cpu("after", n) for n in (1, 2, 3)]

def cell(samples):
    if any(v is None for v in samples):
        return "unparsed", "unparsed"
    return ", ".join(f"{v:.1f}" for v in samples), f"{statistics.median(samples):.1f}"

before_cell, before_median = cell(before_cpu)
after_cell, after_median = cell(after_cpu)
lines.append(
    f"| process user+sys ms (`/usr/bin/time -l`) | {before_cell} | {before_median} | {after_cell} | {after_median} |"
)
lines.append("")
lines.append(f"Entries before/after run 1: {values('before', 'index_entries')[0]:.0f} / {values('after', 'index_entries')[0]:.0f}")
lines.append(f"Pages: {values('before', 'pdf_pages')[0]:.0f}")
lines.append("")
lines.append("open_cpu_ms is user+sys from PDFDocument open through the page-0 preview raster, the source index, and the lexical index.")
lines.append("indexer_stage_ms is the wall time of indexSinglePageFromSource across every page.")
print("\n".join(lines))
(out / "summary.md").write_text("\n".join(lines) + "\n")
PY

{
  echo ""
  echo "## Stage split (one pass, not in the median)"
  echo ""
  echo "| Stage | before | after |"
  echo "| --- | ---: | ---: |"
  python3 - <<'PY'
from pathlib import Path
def grab(tag):
    found = {}
    for line in Path(f"PerfAudit/out/{tag}-split.tsv").read_text().splitlines():
        parts = line.split("\t")
        if len(parts) >= 3 and parts[0] == "PERF" and parts[1].startswith("split_"):
            found[parts[1]] = float(parts[2])
    return found
before, after = grab("before"), grab("after")
for key in ("split_text_ms", "split_preprocess_ms", "split_positions_ms", "split_declaration_ms", "split_fallback_ms"):
    print(f"| {key} | {before.get(key, float('nan')):.1f} | {after.get(key, float('nan')):.1f} |")
PY
} >> "$out/summary.md"

echo "COMPARE indexes"
fail=0
for dump in "$out"/before-*-run*.json; do
  base="$(basename "$dump")"
  other="$out/${base/before-/after-}"
  if ! cmp -s "$dump" "$other"; then
    echo "INDEX DIFFER $base"
    fail=1
  else
    echo "INDEX EQUAL $base"
  fi
done
# The three open runs of the primary paper must agree with each other.
for n in 2 3; do
  if ! cmp -s "$out/before-${primary}-run1.json" "$out/before-${primary}-run${n}.json"; then
    echo "BEFORE RUNS DIFFER run $n"
    fail=1
  fi
  if ! cmp -s "$out/after-${primary}-run1.json" "$out/after-${primary}-run${n}.json"; then
    echo "AFTER RUNS DIFFER run $n"
    fail=1
  fi
done
exit "$fail"
