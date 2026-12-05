"""Download the fixed arXiv set and write a per-paper scorecard.

Usage, from the repo root:

    python3 Benchmarks/arxiv_scorecard/run.py
    python3 Benchmarks/arxiv_scorecard/run.py --sample

The default command scores Benchmarks/arxiv_scorecard/ids.json. --sample
draws a fresh stratified set (seed 20261018) and is what produced that file.
PDFs and HTML are cached under Benchmarks/arxiv_scorecard/cache/ and are not
committed. The scorecard uses the Python port of Cauchy's detector, source
fallback statement index, and section locator; it does not launch the macOS
app or call a model.
"""

from __future__ import annotations

import argparse
import gzip
import io
import json
import random
import re
import sys
import tarfile
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent
CACHE = ROOT / "cache"
IDS_PATH = ROOT / "ids.json"
JSON_OUT = ROOT / "scorecard.json"
MD_OUT = ROOT.parent / "results" / "2026-10-18-arxiv-math-scorecard.md"

CATEGORIES = [
    "math.AG", "math.AT", "math.AP", "math.CO", "math.CT",
    "math.DG", "math.DS", "math.FA", "math.GR", "math.GT",
    "math.LO", "math.CA", "math.NT", "math.NA", "math.OA",
    "math.OC", "math.PR", "math.QA", "math.RT", "math.RA",
]
SEED = 20261018
USER_AGENT = "CauchyScorecard/1.0 (math-paper reference study; mailto:jerryjin@student.unimelb.edu.au)"
ATOM = {"a": "http://www.w3.org/2005/Atom", "arxiv": "http://arxiv.org/schemas/atom"}


def _get(url: str, timeout: int = 90) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    last_error: Exception | None = None
    for attempt in range(4):
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return response.read()
        except urllib.error.HTTPError as error:
            if error.code == 404:
                raise
            if error.code == 429:
                time.sleep(15 * (attempt + 1))
            last_error = error
        except Exception as error:  # noqa: BLE001
            last_error = error
        time.sleep(2 ** attempt)
    raise RuntimeError(f"failed to fetch {url}: {last_error}")


def _arxiv_search(search_query: str, start: int, max_results: int = 25, sort_order: str = "descending") -> tuple[int, list[dict]]:
    # Brackets in a date range must stay literal. urlencode would quote them
    # and the API would treat the range as a phrase.
    encoded = urllib.parse.quote(search_query, safe="[]")
    encoded = encoded.replace("%20", "+")
    url = (
        "http://export.arxiv.org/api/query?search_query="
        + encoded
        + f"&start={start}&max_results={max_results}&sortBy=submittedDate&sortOrder={sort_order}"
    )
    payload = _get(url)
    root = ET.fromstring(payload)
    total_text = root.findtext("opensearch:totalResults", default="0", namespaces={
        "opensearch": "http://a9.com/-/spec/opensearch/1.1/",
    })
    try:
        total = int(total_text or "0")
    except ValueError:
        total = 0
    return total, _entries(root)


def _entries(root: ET.Element) -> list[dict]:
    papers = []
    for entry in root.findall("a:entry", ATOM):
        raw_id = entry.findtext("a:id", default="", namespaces=ATOM)
        arxiv_id = raw_id.rstrip("/").split("/abs/")[-1]
        arxiv_id = re.sub(r"v\d+$", "", arxiv_id)
        papers.append({
            "id": arxiv_id,
            "title": re.sub(r"\s+", " ", entry.findtext("a:title", default="", namespaces=ATOM)).strip(),
            "published": entry.findtext("a:published", default="", namespaces=ATOM)[:10],
            "comment": entry.findtext("arxiv:comment", default="", namespaces=ATOM) or "",
            "categories": [node.attrib.get("term", "") for node in entry.findall("a:category", ATOM)],
            "authors": [
                node.findtext("a:name", default="", namespaces=ATOM)
                for node in entry.findall("a:author", ATOM)
            ],
        })
    return papers


def _arxiv_query(category: str, start: int) -> list[dict]:
    _total, papers = _arxiv_search(f"cat:{category}", start)
    return papers


def _accept_html(paper: dict, category: str, used: set[str], pause: float = 1.0) -> dict | None:
    if paper["id"] in used:
        return None
    cached = CACHE / "html" / f"{paper['id']}.html"
    if cached.exists() and cached.stat().st_size > 1000:
        text = cached.read_text(errors="replace")
        if "ltx_ref" in text or "ltx_tag_theorem" in text:
            print(f"  took cached {paper['id']} {paper['title'][:70]}", flush=True)
            return {**paper, "primary_category": category, "role": "random", "html_bytes": cached.stat().st_size}
    try:
        html = _get(f"https://arxiv.org/html/{paper['id']}")
    except Exception as error:  # noqa: BLE001
        print(f"  skip {paper['id']}: {error}", flush=True)
        time.sleep(pause)
        return None
    text = html.decode("utf-8", "replace")
    if "ltx_ref" not in text and "ltx_tag_theorem" not in text:
        print(f"  skip {paper['id']}: HTML has no LaTeXML refs", flush=True)
        time.sleep(pause)
        return None
    (CACHE / "html").mkdir(parents=True, exist_ok=True)
    (CACHE / "html" / f"{paper['id']}.html").write_text(text)
    print(f"  took {paper['id']} {paper['title'][:70]}", flush=True)
    time.sleep(pause)
    return {**paper, "primary_category": category, "role": "random", "html_bytes": len(html)}


def sample_ids(existing: list[dict] | None = None, categories: list[str] | None = None) -> dict:
    rng = random.Random(SEED)
    chosen = list(existing or [])
    used = {paper["id"] for paper in chosen}
    pending = [category for category in (categories or CATEGORIES) if category not in {paper["primary_category"] for paper in chosen}]
    # Replay the offset draws for categories already kept, so a resumed run
    # does not reuse their windows for a later category.
    for category in CATEGORIES:
        start = rng.randrange(0, 50)
        if category not in pending:
            continue
        picked = None
        for window in range(4):
            offset = start + window * 20
            print(f"sampling {category} from offset {offset}", flush=True)
            time.sleep(3)
            try:
                candidates = _arxiv_query(category, offset)
            except Exception as error:  # noqa: BLE001
                print(f"  api failed: {error}", flush=True)
                continue
            rng.shuffle(candidates)
            for paper in candidates:
                picked = _accept_html(paper, category, used)
                if picked is not None:
                    break
            if picked is not None:
                break
        if picked is None:
            raise SystemExit(f"no HTML paper found for {category}")
        used.add(picked["id"])
        chosen.append(picked)
    return {
        "seed": SEED,
        "sampled_on": "2026-10-18",
        "method": (
            "One paper from each of 20 math.* categories. math.MP returns no "
            "hits from the arXiv API, so math.CA stands in for it. For each "
            "category a seed-20261018 offset in 0..49 selects a page of recently "
            "submitted papers; the seeded shuffle's first LaTeXML HTML with "
            "internal refs is kept. If that page has none, later pages are tried."
        ),
        "papers": chosen,
        "edge_cases": [],
    }


WIDE_SEED = 20261019
WIDE_PATH = ROOT / "dev_ids_wide.json"


def _pick_in_year(rng: random.Random, category: str, year: int, used: set[str]) -> dict | None:
    """First LaTeXML HTML paper in this category and calendar year."""
    search = f"cat:{category} AND submittedDate:[{year}01010000 TO {year}12312359]"
    total: int | None = None
    start = rng.randrange(0, 120)
    for window in range(8):
        offset = start + window * 20
        if total:
            offset = offset % total
        print(f"sampling {category} {year} offset {offset}", flush=True)
        time.sleep(3)
        try:
            found_total, candidates = _arxiv_search(search, offset, max_results=20, sort_order="ascending")
        except Exception as error:  # noqa: BLE001
            print(f"  api failed: {error}", flush=True)
            time.sleep(15)
            continue
        total = found_total or total
        if total == 0:
            print(f"  no API hits for {category} {year}", flush=True)
            return None
        rng.shuffle(candidates)
        for paper in candidates:
            if not str(paper.get("published", "")).startswith(str(year)):
                continue
            picked = _accept_html(paper, category, used, pause=0.4)
            if picked is not None:
                picked.pop("html_bytes", None)
                picked["cohort"] = "added"
                picked["sample_year"] = year
                return picked
    return None


def sample_wide(original_payload: dict) -> dict:
    """Forty more papers: two per category, years spread over 2021–2026.

    Eligibility matches sample_ids: a math.* category query, and LaTeXML HTML
    that contains an internal reference or a theorem tag. The original twenty
    stay in the file so one run scores all sixty.
    """
    rng = random.Random(WIDE_SEED)
    original = []
    for paper in original_payload["papers"]:
        copied = dict(paper)
        copied["cohort"] = "original"
        copied.pop("html_bytes", None)
        original.append(copied)
    used = {paper["id"] for paper in original}
    used.update(paper["id"] for paper in original_payload.get("edge_cases") or [])
    added = []
    for index, category in enumerate(CATEGORIES):
        years = (2021 + (index % 6), 2021 + ((index + 3) % 6))
        for year in years:
            picked = _pick_in_year(rng, category, year, used)
            if picked is None:
                for fallback in range(2021, 2027):
                    if fallback == year:
                        continue
                    print(f"  fallback {category} {year} -> {fallback}", flush=True)
                    picked = _pick_in_year(rng, category, fallback, used)
                    if picked is not None:
                        picked["requested_year"] = year
                        break
            if picked is None:
                raise SystemExit(f"no HTML paper for {category} {year}")
            used.add(picked["id"])
            added.append(picked)
    year_counts: dict[str, int] = {}
    for paper in added:
        year = str(paper["published"])[:4]
        year_counts[year] = year_counts.get(year, 0) + 1
    return {
        "seed": WIDE_SEED,
        "sampled_on": "2026-10-19",
        "method": (
            "The original twenty papers, plus two more from each of the same "
            "20 math.* categories. Each category is asked for one paper in "
            "2021+(i mod 6) and one in 2021+((i+3) mod 6), with seed 20261019. "
            "A paper is eligible when cat:math.* returns it and its arXiv HTML "
            "has a LaTeXML internal ref or theorem tag, the same rule as ids.json. "
            "If that year has no such HTML, a later year in 2021–2026 is used "
            "and requested_year records the miss."
        ),
        "year_counts": year_counts,
        "papers": original + added,
        "original_ids": [paper["id"] for paper in original],
        "added_ids": [paper["id"] for paper in added],
    }


def declaration_print_agreement(truth, pages: list[dict]) -> dict:
    """How many HTML declaration numbers actually occur in the PDF text.

    LaTeXML sometimes numbers statements with a global counter (Remark 1,
    equation 2) while the PDF prints the section number (Lemma 5.2, (1.2)).
    A low rate means the score is not a fair reading of Cauchy.
    """
    text = "\n".join(page["text"] for page in pages)
    named_kinds = {
        "theorem", "lemma", "definition", "proposition", "corollary", "remark", "example",
    }
    named = [item for item in truth.declarations if item.kind in named_kinds]
    equations = [item for item in truth.declarations if item.kind == "equation"]

    def named_hit(item) -> bool:
        pattern = re.compile(
            rf"(?i)\b{re.escape(item.kind)}\s+{re.escape(item.number)}(?!\.\d)(?!\d)"
        )
        return pattern.search(text) is not None

    def equation_hit(item) -> bool:
        return re.search(rf"\({re.escape(item.number)}\)", text) is not None

    return {
        "named_in_pdf": sum(named_hit(item) for item in named),
        "named_total": len(named),
        "equations_in_pdf": sum(equation_hit(item) for item in equations),
        "equations_total": len(equations),
    }


def _load_ids() -> dict:
    return json.loads(IDS_PATH.read_text())


def _cache_html(arxiv_id: str) -> str:
    path = CACHE / "html" / f"{arxiv_id}.html"
    if path.exists() and path.stat().st_size > 1000:
        return path.read_text(errors="replace")
    print(f"download html {arxiv_id}", flush=True)
    html = _get(f"https://arxiv.org/html/{arxiv_id}").decode("utf-8", "replace")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(html)
    time.sleep(1)
    return html


def _cache_pdf(arxiv_id: str) -> Path:
    path = CACHE / "pdf" / f"{arxiv_id}.pdf"
    if path.exists() and path.stat().st_size > 1000:
        return path
    print(f"download pdf {arxiv_id}", flush=True)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(_get(f"https://arxiv.org/pdf/{arxiv_id}.pdf"))
    time.sleep(1)
    return path


def _document_class(arxiv_id: str) -> str:
    path = CACHE / "src" / f"{arxiv_id}.bin"
    if not path.exists():
        try:
            print(f"download source {arxiv_id}", flush=True)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(_get(f"https://arxiv.org/e-print/{arxiv_id}", timeout=60))
            time.sleep(1)
        except Exception as error:  # noqa: BLE001
            return f"unavailable ({error.__class__.__name__})"
    blob = path.read_bytes()
    chunks: list[str] = []
    try:
        data = gzip.decompress(blob) if blob[:2] == b"\x1f\x8b" else blob
        if data.startswith(b"\\"):
            chunks.append(data.decode("utf-8", "replace")[:30000])
        else:
            with tarfile.open(fileobj=io.BytesIO(data)) as archive:
                for member in archive.getmembers():
                    if not member.isfile() or not member.name.endswith((".tex", ".ltx")):
                        continue
                    extracted = archive.extractfile(member)
                    if extracted is None:
                        continue
                    chunks.append(extracted.read(30000).decode("utf-8", "replace"))
    except Exception:  # noqa: BLE001
        chunks.append(blob.decode("utf-8", "replace")[:20000])
    joined = "\n".join(chunks)
    found = re.search(r"\\documentclass(?:\[[^\]]*\])?\{([^}]+)\}", joined)
    return found.group(1).strip() if found else "not-found"


def _score_paper(record: dict) -> dict:
    sys.path.insert(0, str(ROOT))
    from ground_truth import parse_html, shared_counter, use_printed_numbers
    from pdf_extract import extract_pdf
    from score import attach_structure, make_structure, model_input_estimate, score_profile

    html = _cache_html(record["id"])
    pdf_path = _cache_pdf(record["id"])
    started = time.perf_counter()
    extracted = extract_pdf(str(pdf_path))
    extract_seconds = time.perf_counter() - started
    truth = parse_html(html)
    use_printed_numbers(truth, "\n".join(page["text"] for page in extracted["pages"]))
    structure = make_structure(extracted)
    attach_structure(structure)
    profiles = {
        "main": score_profile(truth, extracted["pages"], "main", use_structure=True),
        "hover": score_profile(truth, extracted["pages"], "hover", use_structure=False),
        "chat": score_profile(truth, extracted["pages"], "main", use_structure=True),
        "combined": score_profile(truth, extracted["pages"], "hover", use_structure=True),
    }
    cost = model_input_estimate(extracted["pages"], "main")
    return {
        "id": record["id"],
        "title": record.get("title"),
        "primary_category": record.get("primary_category"),
        "role": record.get("role", "random"),
        "cohort": record.get("cohort", ""),
        "published": record.get("published"),
        "comment": record.get("comment"),
        "page_count": extracted["page_count"],
        "two_column_pages": extracted["two_column_pages"],
        "document_class": record.get("document_class") or _document_class(record["id"]),
        "extract_seconds": round(extract_seconds, 3),
        "declarations": len(truth.declarations),
        "mentions": len(truth.mentions),
        "citation_style": truth.citation_style,
        "citation_count": len(truth.citations),
        "why": record.get("why"),
        "shared_counters": shared_counter(truth.declarations)[:6],
        "print_agreement": declaration_print_agreement(truth, extracted["pages"]),
        "sections": [{"number": section.number, "title": section.title, "level": section.level} for section in truth.sections],
        "model_input": cost,
        "author_year": _author_year_counts(extracted["pages"]),
        "profiles": profiles,
    }


def _author_year_counts(pages: list[dict]) -> dict:
    """Raw PDF text, not the emission counter.

    Parenthetical (Smith 2019) and Smith et al. [2019] are one shape.
    [IK99] and [CF25, Lemma 3.2.2] are the shape this corpus actually prints.
    """
    text = "\n".join(page["text"] for page in pages)
    parenthetical = len(re.findall(
        r"\(([A-Z][A-Za-z'’\-]+)(?:\s+et\s+al\.?)?\s+((?:19|20)\d{2})\)",
        text,
    ))
    smith_bracket = len(re.findall(
        r"([A-Z][A-Za-z'’\-]+)(?:\s+et\s+al\.?)?\s*\[((?:19|20)\d{2})\]",
        text,
    ))
    keys = re.findall(
        r"\[([A-Z][A-Za-z]*(?:\+[A-Za-z]*)?\d{2,4}[a-z]?)(?:\s*,\s*([^\]\n]{0,80}))?\]",
        text,
    )
    qualified = sum(
        1 for _key, qualifier in keys
        if qualifier and re.search(
            r"(?i)\b(?:theorem|lemma|proposition|corollary|definition|remark|example|equation|eq\.)\b",
            qualifier,
        )
    )
    return {
        "parenthetical": parenthetical,
        "smith_bracket": smith_bracket,
        "author_keys": len(keys),
        "qualified_keys": qualified,
    }


_GATE_ORDER = (
    ("references", "fewer than 8 in-scope references"),
    ("resolution", "resolution under 90%"),
    ("wrong_link", "wrong link"),
    ("citation", "citation emitted as a local reference"),
    ("false_declaration", "indexed statement absent from the HTML and the PDF"),
    ("section", "section question missed the heading page"),
)


def _gates(card: dict) -> list[str]:
    failed = []
    if card["denominator"] < 8:
        failed.append("references")
    if card["resolution_rate"] < 0.90:
        failed.append("resolution")
    if card["wrong_links"]:
        failed.append("wrong_link")
    if card["citation_detections"]:
        failed.append("citation")
    if card["false_declaration_count"]:
        failed.append("false_declaration")
    if not card["section_questions"]["ok"]:
        failed.append("section")
    return failed


def _first_fail_lines(random_rows: list[dict]) -> list[str]:
    failing = [row for row in random_rows if not row["profiles"]["main"]["passes"]]
    first: dict[str, list[str]] = {key: [] for key, _label in _GATE_ORDER}
    blocked: dict[str, list[str]] = {key: [] for key, _label in _GATE_ORDER}
    for row in failing:
        gates = _gates(row["profiles"]["main"])
        if not gates:
            continue
        first[gates[0]].append(row["id"])
        for gate in gates:
            blocked[gate].append(row["id"])
    lines = [
        "## What the failing papers hit first",
        "",
        f"{len(failing)} of {len(random_rows)} random papers fail on main. "
        "The first check is the earliest gate in the pass rule: enough references, "
        "then 90% resolution, wrong links, citation emissions, false declarations, "
        "and section questions. A later gate can still fail the same paper; "
        "the blocking count is every paper that fails that check.",
        "",
        "| First failing check | Papers | Blocking count |",
        "|---|---:|---:|",
    ]
    for key, label in _GATE_ORDER:
        ids = first[key]
        if not ids and not blocked[key]:
            continue
        lines.append(f"| {label} | {len(ids)} | {len(blocked[key])} |")
    lines.extend(["", "Papers by the first check they fail:", ""])
    for key, label in _GATE_ORDER:
        ids = first[key]
        if not ids:
            continue
        lines.append(f"- **{label}** ({len(ids)}): {', '.join(ids)}")
    lines.append("")
    return lines


def _pdf_verified_note(card: dict) -> str:
    count = card.get("pdf_verified_count") or 0
    if not count:
        return ""
    noun = "heading" if count == 1 else "headings"
    return f" ({count} PDF-verified {noun} not counted)"


def _spread_heading_sample(items: list[tuple[str, dict]], limit: int = 5) -> list[tuple[str, dict]]:
    """Up to `limit` rows, spreading across papers and then across kinds."""
    picked: list[tuple[str, dict]] = []
    seen_papers: set[str] = set()
    seen_kinds: set[str] = set()
    for arxiv_id, item in items:
        if arxiv_id in seen_papers:
            continue
        seen_papers.add(arxiv_id)
        seen_kinds.add(item["kind"])
        picked.append((arxiv_id, item))
        if len(picked) == limit:
            return picked
    for arxiv_id, item in items:
        if item["kind"] in seen_kinds:
            continue
        seen_kinds.add(item["kind"])
        picked.append((arxiv_id, item))
        if len(picked) == limit:
            return picked
    for entry in items:
        if entry in picked:
            continue
        picked.append(entry)
        if len(picked) == limit:
            break
    return picked


def _sample_heading_lines(items: list[tuple[str, dict]]) -> list[str]:
    if not items:
        return ["- none"]
    lines = []
    for arxiv_id, item in _spread_heading_sample(items):
        where = f"p.{item['pdf_page']}" if item.get("pdf_page") else "no PDF line"
        quoted = item.get("pdf_line") or "(no kind-and-number line)"
        lines.append(f"- {arxiv_id} {item['kind']} {item['number']} ({where}): {quoted}")
    return lines


def _pdf_heading_lines(random_rows: list[dict]) -> list[str]:
    """How many HTML-missing statements the PDF heading now accepts.

    Accepted lines are the heading that cleared the statement. Rejected
    lines are the in-text kind-and-number hit, when the PDF has one, so a
    reader can check that a mention was not treated as a heading.
    """
    accepted: list[tuple[str, dict]] = []
    rejected: list[tuple[str, dict]] = []
    for row in random_rows:
        card = row["profiles"]["main"]
        for item in card.get("pdf_verified_declarations") or []:
            accepted.append((row["id"], item))
        for item in card.get("rejected_statement_declarations") or []:
            rejected.append((row["id"], item))
    if not accepted and not rejected:
        return []
    return [
        "## Indexed statements missing from the HTML",
        "",
        f"{len(accepted)} indexed statements are accepted because the PDF prints the kind and number as a heading. "
        f"{len(rejected)} stay rejected.",
        "",
        "Accepted sample:",
        "",
        *_sample_heading_lines(accepted),
        "",
        "Rejected sample:",
        "",
        *_sample_heading_lines(rejected),
        "",
    ]


def _author_year_lines(random_rows: list[dict]) -> list[str]:
    counted = [row for row in random_rows if row.get("author_year")]
    if not counted:
        return []
    parenthetical = sum(row["author_year"]["parenthetical"] for row in counted)
    smith = sum(row["author_year"]["smith_bracket"] for row in counted)
    keys = sum(row["author_year"]["author_keys"] for row in counted)
    qualified = sum(row["author_year"]["qualified_keys"] for row in counted)
    papers_with_keys = [row["id"] for row in counted if row["author_year"]["author_keys"]]
    main_emitted = sum(row["profiles"]["main"]["citation_detections"] for row in counted)
    hover_emitted = sum(row["profiles"]["hover"]["citation_detections"] for row in counted)
    return [
        "## Author–year citations in the PDF text",
        "",
        f"Across the {len(counted)} random papers, the text layer contains "
        f"{parenthetical} parenthetical citations of the form (Smith 2019) and "
        f"{smith} of the form Smith et al. [2019]. "
        f"It contains {keys} alphanumeric keys such as [IK99], "
        f"{qualified} of them qualified with a theorem, lemma, or equation, "
        f"on {len(papers_with_keys)} papers"
        f"{': ' + ', '.join(papers_with_keys) if papers_with_keys else ''}. "
        f"Main emits {main_emitted} of those spans as local references; "
        f"the hover profile, which still only suppresses numeric brackets, emits {hover_emitted}. "
        "A count of 0 on main is the suppression firing. The HTML citation-style label "
        "does not say author–year, because the HTML cite element often omits the key the PDF prints.",
        "",
    ]


def _fmt_rate(card: dict) -> str:
    return f"{card['resolution_rate']:.0%} ({card['correct']}/{card['denominator']})"


def _aligned_line(rows: list[dict]) -> str:
    """HTML equation anchors scored against the one tag printed in their sentence."""
    resolved = missed = wrong = ambiguous = unmatched = 0
    for row in rows:
        item = row["profiles"]["main"].get("printed_tag_aligned") or {}
        resolved += item.get("resolved", 0)
        missed += item.get("missed", 0)
        wrong += item.get("wrong_links", 0)
        ambiguous += item.get("ambiguous", 0)
        unmatched += item.get("unmatched", 0)
    return (
        f"Printed-tag aligned: {resolved} resolved, {missed} not opened, "
        f"{wrong} wrong links, {ambiguous} skipped as ambiguous, {unmatched} unmatched. "
        "An HTML equation anchor whose number is not printed is aligned when its PDF sentence "
        "shows exactly one equation tag. Resolved alignments are removed from extraction misses "
        "and are not answer-key matches. A link to a different indexed statement is a wrong link "
        "and fails the paper. An alignment the app does not open stays a miss."
    )


def _statement_aligned_line(rows: list[dict]) -> str:
    """HTML statement numbers scored against the one statement printed beside those words."""
    resolved = missed = wrong = ambiguous = unmatched = 0
    for row in rows:
        item = row["profiles"]["main"].get("statement_number_aligned") or {}
        resolved += item.get("resolved", 0)
        missed += item.get("missed", 0)
        wrong += item.get("wrong_links", 0)
        ambiguous += item.get("ambiguous", 0)
        unmatched += item.get("unmatched", 0)
    return (
        f"Statement-number aligned: {resolved} resolved, {missed} not opened, "
        f"{wrong} wrong links, {ambiguous} skipped as ambiguous, {unmatched} unmatched. "
        "An HTML theorem, lemma, or definition whose number is not printed is aligned when "
        "the words around the anchor contain one statement of that kind. "
        "Resolved alignments are removed from extraction misses and are not answer-key matches. "
        "A different kind in that spot is not an alignment. "
        "Opening a different indexed statement of the same kind is a wrong link and fails the paper."
    )


def _printed_tag_line(rows: list[dict]) -> str:
    """Answer-key totals stay in the columns above. This line is only tags the HTML does not declare."""
    resolved = missed = wrong = 0
    for row in rows:
        tags = row["profiles"]["main"].get("printed_equation_tags") or {}
        resolved += tags.get("resolved", 0)
        missed += tags.get("missed", 0)
        wrong += tags.get("wrong_links", 0)
    denominator = resolved + missed + wrong
    return (
        f"Printed equation tags (PDF-only): {resolved}/{denominator} resolved, "
        f"{wrong} wrong links. These cites are “(N)”, “eq. (N)”, “equation (N)”, or “Equation N” "
        "whose number is printed as an equation tag and is not an HTML equation anchor. "
        "They are not included in the answer-key resolution rate or its wrong-link count."
    )


def _search_blurb(rows: list[dict]) -> str:
    comparable = [row for row in rows if not _low_print_agreement(row)]
    exact = sum(1 for row in comparable if row["profiles"]["main"]["number_search"].get("served"))
    have_short = [row for row in comparable if row["profiles"]["main"]["number_search"].get("short_query")]
    short = sum(1 for row in have_short if row["profiles"]["main"]["number_search"].get("short_serves_full_number"))
    literal = sum(1 for row in comparable if row["profiles"]["main"]["number_search"].get("literal_lemma_4_served"))
    return (
        f"An exact printed query such as “Lemma 2.1” is served from the existing index on {exact}/{len(comparable)} "
        f"comparable papers (the key must already be indexed). A shortened query such as “Lemma 2” retrieves the full "
        f"number on {short}/{len(have_short)} of those papers. Literal “Lemma 4” hits a lemma numbered exactly 4 on {literal} papers: "
        "these papers print dotted numbers, so 4.1 is not lemma 4. "
        "A parenthetical name is stored when the PDF prints one; this corpus does not put that name in the HTML theorem tag."
    )


def _agreement_note(row: dict) -> str | None:
    agreement = row.get("print_agreement") or {}
    if not agreement:
        return None
    named = agreement["named_total"]
    equations = agreement["equations_total"]
    note = (
        f"HTML declaration strings found in the PDF: "
        f"{agreement['named_in_pdf']}/{named} named, {agreement['equations_in_pdf']}/{equations} equations."
    )
    if _low_print_agreement(row):
        note += " Named statement numbers in the HTML do not match the PDF, so this resolution rate is not a fair Cauchy score."
    elif equations >= 20 and agreement["equations_in_pdf"] / equations < 0.5:
        note += " Most HTML equation numbers are not printed in the PDF, so equation mentions inflate the miss count."
    return note


def _reference_only(card: dict) -> bool:
    return (
        card["denominator"] >= 8
        and card["resolution_rate"] >= 0.90
        and card["wrong_links"] == 0
        and card["citation_detections"] == 0
        and card["false_declaration_count"] == 0
    )


def _low_print_agreement(row: dict) -> bool:
    """Named HTML numbers that are absent from the PDF. Equation-only drift is noted separately."""
    agreement = row.get("print_agreement") or {}
    named = agreement.get("named_total") or 0
    if named < 8:
        return False
    return agreement["named_in_pdf"] / named < 0.5


def _section_split(rows: list[dict]) -> tuple[int, int, int, int]:
    undotted_ok = undotted_n = dotted_ok = dotted_n = 0
    for row in rows:
        for item in row["profiles"]["combined"]["section_questions"]["probed"]:
            if "." in str(item["number"]):
                dotted_n += 1
                dotted_ok += int(bool(item["ok"]))
            else:
                undotted_n += 1
                undotted_ok += int(bool(item["ok"]))
    return undotted_ok, undotted_n, dotted_ok, dotted_n


def _tickets(rows: list[dict]) -> list[dict]:
    random_rows = [row for row in rows if row["role"] == "random"]
    comparable = [row for row in random_rows if not _low_print_agreement(row)]
    main_citation = sum(row["profiles"]["main"]["citation_detections"] for row in comparable)
    hover_citation = sum(row["profiles"]["hover"]["citation_detections"] for row in comparable)
    worse = [
        row["id"] for row in comparable
        if row["profiles"]["hover"]["citation_detections"] > row["profiles"]["main"]["citation_detections"]
    ]
    edge_worse = [
        f"{row['id']} {row['profiles']['main']['citation_detections']}→{row['profiles']['hover']['citation_detections']}"
        for row in rows if row["role"] != "random"
        and row["profiles"]["hover"]["citation_detections"] > row["profiles"]["main"]["citation_detections"]
    ]
    main_false = sum(row["profiles"]["main"]["false_declaration_count"] for row in comparable)
    undotted_ok, undotted_n, dotted_ok, dotted_n = _section_split(random_rows)
    have_short = [row for row in comparable if row["profiles"]["main"]["number_search"].get("short_query")]
    short_served = sum(
        1 for row in have_short if row["profiles"]["main"]["number_search"].get("short_serves_full_number")
    )
    exact_served = sum(1 for row in comparable if row["profiles"]["main"]["number_search"].get("served"))
    literal = sum(1 for row in comparable if row["profiles"]["main"]["number_search"].get("literal_lemma_4_served"))
    name_served = sum(1 for row in random_rows if row["profiles"]["main"]["number_search"].get("name_query_served_from_index"))
    named = sum(1 for row in random_rows if row["profiles"]["main"]["number_search"].get("printed_name"))
    plural_examples = []
    for row in comparable:
        for item in row["profiles"]["main"]["examples"]["missed"]:
            if re.search(r"Lemmas |Definitions |Theorems |Propositions ", item):
                plural_examples.append(f"{row['id']} {item}")
                break
    tickets = [
        {
            "title": "Match “1. Introduction” when asked what section 1 is about",
            "problem": "AskStructureLocator treats a dotted number such as 9.2 as a section title, and does not treat a top-level heading “N. Title” as section N. Main has no locator, so the question fails there too.",
            "size": "small–medium. The locator already exists on the chat branch; section titles need the undotted leading-number match that chapter titles already use.",
            "evidence": (
                f"On the combined profile, dotted section questions land correctly {dotted_ok}/{dotted_n} times "
                f"and undotted ones {undotted_ok}/{undotted_n} times. "
                f"{sum(1 for row in random_rows if not row['profiles']['combined']['section_questions']['ok'])}/"
                f"{len(random_rows)} papers still miss at least one probed section."
            ),
        },
        {
            "title": "Suppress author–year qualified citations, not only numeric ones",
            "problem": "Hover drops [12, Theorem 3.2], and still emits [IK99, Lemma 1.15] and [CV23, Theorem 3.5] as local references. New abbreviation and plural matches inside those cites can add detections.",
            "size": "small. The qualifier pattern should accept an author key or a year, not only a number before the comma.",
            "evidence": (
                f"Citation-span emissions on the comparable papers go from {main_citation} on main to {hover_citation} on hover. "
                f"Hover is higher on {', '.join(worse) if worse else 'no comparable paper'}"
                f"{'; also ' + ', '.join(edge_worse) + ' outside the 20' if edge_worse else ''}."
            ),
        },
        {
            "title": "Do not index enumerated proof items (1) (2) (3) as equations",
            "problem": "A left-margin line that contains a math arrow passes declarationMatches, so the source-fallback index stores equation keys the paper never displays.",
            "size": "medium. The declaration filter needs a tighter check than “label near the left margin and the line looks like mathematics.”",
            "evidence": (
                f"{main_false} indexed keys on main are absent from the HTML and from a PDF statement heading, "
                f"after setting aside papers whose HTML numbers do not match the PDF. "
                "A numbered statement whose heading is printed is not in this count."
            ),
        },
        {
            "title": "Resolve a shortened number, and plurals on main",
            "problem": "“Lemma 2” now returns Lemma 2.1, and “Lemmas 4.6” is detected. Literal “Lemma 4” still requires a lemma numbered exactly 4.",
            "size": "small.",
            "evidence": (
                f"Exact printed queries are served on {exact_served}/{len(comparable)} comparable papers. "
                f"A shortened first component retrieves the full number on {short_served}/{len(have_short)} papers. "
                f"Literal “Lemma 4” hits a lemma numbered 4 on {literal} papers. "
                f"Plural misses include: {'; '.join(plural_examples[:4]) or 'none recorded'}."
            ),
        },
        {
            "title": "Store the printed statement name on the source-fallback index",
            "problem": "A parenthetical such as “(Zorn)” is now stored on the source-fallback entry. This corpus does not print that name inside the HTML theorem tag, so the measured route stays empty.",
            "size": "small. Parse a parenthetical title into the fallback entry; the term route already exists.",
            "evidence": (
                f"{name_served}/{named} papers expose a parenthetical name in the HTML tag and serve it from the index. "
                "This corpus mostly does not print names inside the theorem tag, so the route is empty rather than wrong."
            ),
        },
    ]
    return tickets


def _write_markdown(payload: dict) -> None:
    rows = [row for row in payload["papers"] if row.get("profiles")]
    random_rows = [row for row in rows if row["role"] == "random"]
    main_pass = sum(1 for row in random_rows if row["profiles"]["main"]["passes"])
    combined_pass = sum(1 for row in random_rows if row["profiles"]["combined"]["passes"])
    cohort_lines = []
    for cohort, label in (("original", "original-20"), ("added", "added-40")):
        subset = [row for row in random_rows if row.get("cohort") == cohort]
        if not subset:
            continue
        cohort_main = sum(1 for row in subset if row["profiles"]["main"]["passes"])
        cohort_both = sum(1 for row in subset if row["profiles"]["combined"]["passes"])
        cohort_hover = sum(1 for row in subset if _reference_only(row["profiles"]["hover"]))
        cohort_lines.append(
            f"**{label}:** main {cohort_main} of {len(subset)}, "
            f"hover+chat {cohort_both} of {len(subset)}, "
            f"hover reference-only {cohort_hover} of {len(subset)}."
        )
    lines = [
        "# arXiv maths scorecard",
        "",
        f"**{main_pass} of {len(random_rows)} random papers work with no fixes on main.**",
        f"**{combined_pass} of {len(random_rows)} pass if the open hover and chat branches are both applied.**",
        *cohort_lines,
        "",
        "A paper works with no fixes when all of these hold:",
        "",
        "- At least 8 theorem, lemma, definition, equation, or section references are recoverable.",
        "- At least 90% of them resolve. A statement resolves when the detector names the right kind and number and the source-fallback index contains that key. A section reference resolves when “what is section N about” lands on the page that prints the heading.",
        "- There is no wrong link: no citation span opens an indexed statement, and no printed reference opens a different statement.",
        "- The index contains no statement that is absent from both the HTML and the PDF. A numbered statement the HTML dropped still counts when the PDF prints its heading at the start of a line, such as “Proposition 3.2.”, “Proposition 3.2 (Name)”, “Proposition 3.2:”, or “3.2. Proposition.”. “by Proposition 3.2” and “see Remark 3.12.” are mentions, and “Proposition 3.6, we have” is not a heading. An equation tag is not this exception.",
        "- No bracket or author–year citation is emitted as a local reference.",
        "- Every probed “what is section N about” question lands on the heading page.",
        "",
        "Main locates a section written as “N. Title” or “N.N. Title.” "
        "A run-in heading such as “2.4. Small cases. Let G be a graph” is that section; the sentence after the title period is the paragraph. "
        "A longer title with no following sentence, such as “6. Discriminants of minor-free graphs and completable cycles in the plane”, is still a heading. "
        "“Subsection 2.3” and “Subsubsection 6.2.1” are references to those units. "
        "“Sections 4 and 6”, “Subsections 2.1–2.2”, and “Section 5, 5.2, and 8” name every printed number. "
        "“Section 4 and the proof” stays section 4. “Sections 4–6” is 4 and 6; the dash does not invent 5. "
        "An HTML link whose target is an enumerated item, such as #S4.I1.i2, is not a section. "
        "A float anchor is not a section either: #S2.F1 is Figure 1 and #S3.T2 is Table 2, even though both ids sit under a section. "
        "A TeX annotation nested in a heading is not part of the title, and “SL 2” matches a bookmark “SL2”. "
        "Main also drops a local reference inside [12], [IK99, Lemma 1.15], (Smith 2019), or Smith et al. [2019]; "
        "an interval such as [0, 1] is not a citation. "
        "A bare integer with text to its right, such as “(1) f ∈ W”, is an enumerated item and is not indexed as an equation. A number alone on its line is an equation when the next line is a formula, as in “(1)” followed by “xn+m xn = P(...)”, or when a formula occurs within the previous 600 characters. It is not an equation when the text layer split a subscript, as in “E[R” then “(1)” then “x”, or “(0)” under a one-digit line, or when a left-margin “(2)” continues a wrapped list item whose next line is not a formula. It is also not an equation when it continues a one-letter symbol as an index, as in “B” then “(2)” then “n+1”, or when it sits under a one-digit row and before a control-character fence. A line-start statement whose previous line ends with a preposition, as in “step 2 of” then “Lemma 7. Since…”, is a wrapped mention. A statement label that is the last line of a page keeps the statement that starts the next page, after a running header and a page number; the next page is not that statement when it opens a new section or statement. A parenthesized number is an equation label when the rest of its line is empty or is a short formula. A sentence that continues past the number, as in “(2.52) respectively …”, is a citation, and a bare integer between two integer lines, as in “1” then “(12)” then “12”, is a table cell. A dotted tag alone on its line, such as “(2.4)”, is an equation even when the math font extracts no equals sign. A dotted tag that ends the line is still that equation when the text before it is a formula fragment, such as a comma, “0.”, or a formula with no equals sign. A sentence, “cf. (1.2)”, and a table cell such as “25 (9.6)” are not. A bare tag that ends the line is that equation when the fragment is closed by a period and contains a formula symbol, as in “f(x) + g(x). (4)”. “1. (2)” is a note, and a four-digit year such as “(2025)” is not a tag. A dotted tag at the start of a line is that equation when the rest of the line has no word and a relation follows, as in “(1.2) Φ(1)” and then “a = b”. “(2.52) respectively” and “(H.2) Let f” stay citations. “Equation 3.4” without parentheses is a reference to that tag, not a declaration. A part letter on that tag, such as “(2.7a)”, is still equation 2.7. An appendix tag such as “(A.1)” or “(B.10)” is that equation. A bare “(A)” is not. A bare integer printed with two or more part letters, such as “(7a)” and “(7b)”, is equation 7; a lone “(1a)” is not an equation. A bare “(1)” at the end of a prose sentence is not an equation, even when the line wraps at the right margin. A section number on its own line joins the next line when both are emphasized: bold for a section, italic for a dotted subsection. "
        "“Lemmas 4.6” is lemma 4.6. “Theorem 6 and 7” and “Theorem 3.1, 3.4 and 3.5” name every number; “Theorem 6 and the bound” stays theorem 6. “Lemma 2” retrieves a lemma numbered 2.1. "
        "A parenthetical printed on the declaration, such as “(Zorn)”, is stored as the statement name. "
        "Dropping only the section-question condition, "
        f"{sum(_reference_only(row['profiles']['main']) for row in random_rows)} of {len(random_rows)} pass on main and "
        f"{sum(_reference_only(row['profiles']['hover']) for row in random_rows)} of {len(random_rows)} pass on the hover branch. "
        "The headline above keeps the section question.",
        "",
        "A bracket that the detector does not open is not a wrong link. "
        "The heading page for a section question is the PDF outline entry whose title matches the HTML heading, "
        "or else a title-shaped line. A numbered sentence is not that heading. "
        "An outline bookmark that reads “Introduction” rather than “1. Introduction” is still section 1 when it is the first section bookmark. "
        "A citation bracket may be split by a line break, as in “[17, Theorem 3.31(c)]”. "
        "The HTML declaration list includes a plural tag such as “Examples 6.7” and a bold run-in such as “Remark 3.13.” When every HTML equation tag is a bare integer but the PDF prints “(1.1)”, and every HTML statement uses one counter but the PDF prints “Remark 2.1”, the score uses the printed number. "
        "A theorem tag that is only a number still counts: the kind is the theorem class, or the first word of the statement, so “3.16” followed by “Example” is Example 3.16. "
        "A section whose counter does not restart at 1 is aligned on its own, so Definition 2 in section 2 is Definition 2.2 when that line is printed, and Definition 19 in section 3 is Definition 3.1 when the page restarts. "
        "“Deﬁnition 2.1” is that statement. A citation such as “[31, Proposition 6]” is not a bare local label.",
        "",
        (
            f"Shared counters, such as a theorem followed by a lemma with the next number, "
            f"appear on {sum(1 for row in random_rows if row['shared_counters'])} of {len(random_rows)} papers. "
            "The index key is the kind plus the full number, so the pair resolves when both declarations are indexed."
        ),
        "",
        "Text comes from PyMuPDF’s content stream, the stand-in for `PDFPage.string`. Equation x-positions are glyph-box fractions, the stand-in for PDFKit selection bounds. No model is called; index time is the deterministic source fallback. Token estimates are input size only and were not billed.",
        "",
        _printed_tag_line(random_rows),
        "",
        _aligned_line(random_rows),
        "",
        _statement_aligned_line(random_rows),
        "",
        _search_blurb(random_rows),
        "",
        *_first_fail_lines(random_rows),
        *_pdf_heading_lines(random_rows),
        *_author_year_lines(random_rows),
        "## Random papers",
        "",
        "| arXiv | cat | pages | class | main | hover | chat | both | index s | model toks |",
        "|---|---|---:|---|---|---|---|---|---:|---:|",
    ]
    for row in random_rows:
        profiles = row["profiles"]
        lines.append(
            "| {id} | {cat} | {pages} | {klass} | {main} | {hover} | {chat} | {both} | {seconds:.1f} | {tokens} |".format(
                id=row["id"],
                cat=row["primary_category"].replace("math.", ""),
                pages=row["page_count"],
                klass=row["document_class"],
                main="pass" if profiles["main"]["passes"] else _fmt_rate(profiles["main"]),
                hover="pass" if profiles["hover"]["passes"] else _fmt_rate(profiles["hover"]),
                chat="pass" if profiles["chat"]["passes"] else _fmt_rate(profiles["chat"]),
                both="pass" if profiles["combined"]["passes"] else _fmt_rate(profiles["combined"]),
                seconds=profiles["main"]["index_seconds"] + row["extract_seconds"],
                tokens=row["model_input"]["estimated_input_tokens"],
            )
        )
    edges = [row for row in rows if row["role"] != "random"]
    if edges:
        longest = max((row["page_count"] for row in random_rows), default=0)
        two_col = sum(row["two_column_pages"] for row in random_rows)
        lines.extend([
            "",
            "## Edge cases kept outside the 20",
            "",
            f"The random sample’s longest paper is {longest} pages and it has {two_col} two-column pages. "
            "The papers below are scored the same way and are not part of the headline.",
            "",
        ])
        for row in edges:
            main = row["profiles"]["main"]
            lines.append(
                f"- {row['id']} ({row['role']}, {row['page_count']} pages, "
                f"{row['two_column_pages']} two-column, `{row['document_class']}`): "
                f"main {_fmt_rate(main)}, pass={main['passes']}. {row.get('why') or ''}"
            )
    lines.extend(["", "## Per paper", ""])
    for row in rows:
        main = row["profiles"]["main"]
        combined = row["profiles"]["combined"]
        lines.append(f"### {row['id']} — {row['title']}")
        lines.append("")
        lines.append(
            f"{row['primary_category']}, {row['page_count']} pages, "
            f"{row['two_column_pages']} two-column pages, class `{row['document_class']}`, "
            f"citations {row['citation_style']} ({row['citation_count']}). "
            f"Role: {row['role']}."
        )
        if row.get("why"):
            lines.append(row["why"])
        if row["shared_counters"]:
            lines.append("Shared counters: " + "; ".join(row["shared_counters"]) + ".")
        agreement = _agreement_note(row)
        if agreement:
            lines.append(agreement)
        lines.append(
            f"Main resolves {_fmt_rate(main)}; misses {main['missed']}, "
            f"extraction gaps {main['extraction_misses']}, wrong links {main['wrong_links']}, "
            f"citation emissions {main['citation_detections']} "
            f"({main['citation_links']} of them indexed), "
            f"false declarations {main['false_declaration_count']}"
            f"{_pdf_verified_note(main)}. "
            f"Index built in {main['index_seconds']:.2f}s plus {row['extract_seconds']:.2f}s extraction. "
            f"Printed equation tags (PDF-only): "
            f"{main.get('printed_equation_tags', {}).get('resolved', 0)}/"
            f"{main.get('printed_equation_tags', {}).get('denominator', 0)} resolved, "
            f"{main.get('printed_equation_tags', {}).get('wrong_links', 0)} wrong links. "
            f"Printed-tag aligned: "
            f"{main.get('printed_tag_aligned', {}).get('resolved', 0)} resolved, "
            f"{main.get('printed_tag_aligned', {}).get('ambiguous', 0)} ambiguous, "
            f"{main.get('printed_tag_aligned', {}).get('missed', 0)} not opened, "
            f"{main.get('printed_tag_aligned', {}).get('wrong_links', 0)} wrong links. "
            f"A model pass would send about {row['model_input']['estimated_input_tokens']} input tokens "
            f"across {row['model_input']['pages_that_would_call_the_model']} pages."
        )
        lines.append("Main fails: " + "; ".join(main["fail_reasons"]) + ".")
        if combined["fail_reasons"]:
            lines.append("Hover+chat fails: " + "; ".join(combined["fail_reasons"]) + ".")
        search = main["number_search"]
        lines.append(
            f"Number search `{search.get('query')}` served: {search.get('served')}. "
            f"Short query `{search.get('short_query')}` serves the full number: {search.get('short_serves_full_number')}. "
            f"`Lemma 4` hits lemma 4: {search.get('literal_lemma_4_served')}. "
            f"Printed name served: {search.get('name_query_served_from_index')} ({search.get('printed_name')})."
        )
        for label, bucket in (("Missed", main["examples"]["missed"]), ("Wrong", main["examples"]["wrong"]), ("Citation", main["examples"]["citation"])):
            if bucket:
                lines.append(f"{label}:")
                for item in bucket:
                    lines.append(f"- {item}")
        questions = combined["section_questions"]["probed"]
        if questions:
            lines.append("Section questions (hover+chat):")
            for item in questions:
                mark = "ok" if item["ok"] else "miss"
                lines.append(
                    f"- {mark} `{item['question']}` → p.{None if item['predicted_page'] is None else item['predicted_page'] + 1} "
                    f"(heading on p.{None if item['truth_page'] is None else item['truth_page'] + 1}, {item['title'][:60]})"
                )
        lines.append("")
    lines.extend(["## Proposed tickets", ""])
    for index, ticket in enumerate(_tickets(rows), start=1):
        lines.append(f"{index}. **{ticket['title']}** — {ticket['problem']} Size: {ticket['size']} Evidence: {ticket['evidence']}")
    lines.append("")
    MD_OUT.parent.mkdir(parents=True, exist_ok=True)
    MD_OUT.write_text("\n".join(lines))


def _passes(rows: list[dict], profile: str) -> tuple[int, int]:
    scored = [row for row in rows if row.get("profiles")]
    return sum(row["profiles"][profile]["passes"] for row in scored), len(scored)


def _cohort_rows(payload: dict, cohort: str) -> list[dict]:
    rows = [row for row in payload["papers"] if row.get("profiles") and row.get("role") == "random"]
    if cohort == "wide":
        return rows
    return [row for row in rows if row.get("cohort") == cohort]


def _card_sum(rows: list[dict], field: str) -> int:
    return sum(row["profiles"]["main"].get(field, 0) for row in rows)


def _aligned_sum(rows: list[dict], field: str) -> int:
    return sum((row["profiles"]["main"].get("printed_tag_aligned") or {}).get(field, 0) for row in rows)


def _statement_sum(rows: list[dict], field: str) -> int:
    return sum((row["profiles"]["main"].get("statement_number_aligned") or {}).get(field, 0) for row in rows)


def _pdf_only(rows: list[dict]) -> tuple[int, int, int]:
    resolved = missed = wrong = 0
    for row in rows:
        tags = row["profiles"]["main"].get("printed_equation_tags") or {}
        resolved += tags.get("resolved", 0)
        missed += tags.get("missed", 0)
        wrong += tags.get("wrong_links", 0)
    return resolved, resolved + missed + wrong, wrong


def _score_table(base: dict, head: dict) -> str:
    """One table from two harness JSON files scored on the same cache."""
    lines = [
        "| | main | this branch |",
        "|---|---:|---:|",
    ]
    labels = (("original", "dev"), ("wide", "wide"))
    for cohort, label in labels:
        before = _cohort_rows(base, cohort)
        after = _cohort_rows(head, cohort)
        base_pass, base_n = _passes(before, "main")
        head_pass, head_n = _passes(after, "main")
        lines.append(f"| {label} papers passing | {base_pass}/{base_n} | {head_pass}/{head_n} |")
        lines.append(
            f"| {label} refs resolved | {_card_sum(before, 'correct')}/{_card_sum(before, 'denominator')} "
            f"| {_card_sum(after, 'correct')}/{_card_sum(after, 'denominator')} |"
        )
        base_equation = _card_sum(before, "equation_misses")
        head_equation = _card_sum(after, "equation_misses")
        if base_equation == 0 and not any(
            "equation_misses" in row["profiles"]["main"] for row in before
        ):
            # The baseline harness predates the counter. Alignments are the only
            # extraction refs removed, and they are equation misses.
            base_equation = head_equation + _aligned_sum(after, "resolved") + _aligned_sum(after, "wrong_links")
            base_cell = f"{base_equation} (reconstructed)"
        else:
            base_cell = str(base_equation)
        lines.append(f"| {label} equation misses | {base_cell} | {head_equation} |")
        lines.append(
            f"| {label} printed-tag aligned | "
            f"{_aligned_sum(before, 'resolved')} resolved, {_aligned_sum(before, 'ambiguous')} ambiguous, "
            f"{_aligned_sum(before, 'missed')} not opened, {_aligned_sum(before, 'wrong_links')} wrong | "
            f"{_aligned_sum(after, 'resolved')} resolved, {_aligned_sum(after, 'ambiguous')} ambiguous, "
            f"{_aligned_sum(after, 'missed')} not opened, {_aligned_sum(after, 'wrong_links')} wrong |"
        )
        lines.append(
            f"| {label} statement numbers aligned | "
            f"{_statement_sum(before, 'resolved')} resolved, {_statement_sum(before, 'wrong_links')} wrong | "
            f"{_statement_sum(after, 'resolved')} resolved, {_statement_sum(after, 'wrong_links')} wrong |"
        )
        base_hit, base_den, base_wrong = _pdf_only(before)
        head_hit, head_den, head_wrong = _pdf_only(after)
        lines.append(
            f"| {label} PDF-only tags | {base_hit}/{base_den} resolved, {base_wrong} wrong | "
            f"{head_hit}/{head_den} resolved, {head_wrong} wrong |"
        )
        lines.append(
            f"| {label} wrong links | {_card_sum(before, 'wrong_links')} | {_card_sum(after, 'wrong_links')} |"
        )
    before_ids = {row["id"]: row["profiles"]["main"]["passes"] for row in _cohort_rows(base, "wide")}
    flipped = [
        row["id"]
        for row in _cohort_rows(head, "wide")
        if before_ids.get(row["id"]) is True and row["profiles"]["main"]["passes"] is False
    ]
    lines.append(f"| pass to fail |  | {', '.join(flipped) if flipped else 'none'} |")
    return "\n".join(lines)


def main() -> None:
    global IDS_PATH, JSON_OUT, MD_OUT
    parser = argparse.ArgumentParser()
    parser.add_argument("--sample", action="store_true", help="draw a new id list and replace ids.json")
    parser.add_argument("--sample-wide", action="store_true", help="write dev_ids_wide.json (original 20 plus 40)")
    parser.add_argument("--ids", default="", help="score this id file instead of ids.json")
    parser.add_argument("--json-out", default="", help="write the scorecard JSON here")
    parser.add_argument("--markdown", default="", help="write the scorecard markdown here")
    parser.add_argument("--limit", type=int, default=0, help="score only the first N random papers")
    parser.add_argument(
        "--compare",
        nargs=2,
        metavar=("BASE", "HEAD"),
        help="print the score table for two harness JSON files and exit",
    )
    args = parser.parse_args()
    if args.compare:
        base = json.loads(Path(args.compare[0]).read_text())
        head = json.loads(Path(args.compare[1]).read_text())
        print(_score_table(base, head))
        return
    if args.sample_wide:
        payload = sample_wide(_load_ids())
        WIDE_PATH.write_text(json.dumps(payload, indent=2) + "\n")
        print(f"wrote {WIDE_PATH} papers={len(payload['papers'])} years={payload['year_counts']}", flush=True)
        return
    if args.ids:
        IDS_PATH = Path(args.ids)
    if args.json_out:
        JSON_OUT = Path(args.json_out)
    if args.markdown:
        MD_OUT = Path(args.markdown)
    if args.sample or not IDS_PATH.exists():
        payload = sample_ids()
        if IDS_PATH.exists():
            payload["edge_cases"] = _load_ids().get("edge_cases") or []
        IDS_PATH.write_text(json.dumps(payload, indent=2) + "\n")
    else:
        payload = _load_ids()
    records = list(payload["papers"])
    if args.limit:
        records = records[: args.limit]
    records.extend(payload.get("edge_cases") or [])
    rows = []
    for record in records:
        print(f"scoring {record['id']}", flush=True)
        try:
            rows.append(_score_paper(record))
        except Exception as error:  # noqa: BLE001
            print(f"FAILED {record['id']}: {error}", flush=True)
            rows.append({
                "id": record["id"],
                "title": record.get("title"),
                "primary_category": record.get("primary_category"),
                "role": record.get("role", "random"),
                "error": str(error),
                "profiles": {},
            })
        JSON_OUT.write_text(json.dumps({"papers": rows}, indent=2) + "\n")
        _write_markdown({"papers": rows})
        profile = rows[-1].get("profiles", {}).get("main")
        if profile is None:
            print(f"  no score ({rows[-1].get('error', 'unknown')})", flush=True)
        else:
            print(
                f"  main {profile['resolution_rate']:.0%} "
                f"pass={profile['passes']} "
                f"combined pass={rows[-1]['profiles']['combined']['passes']}",
                flush=True,
            )
    random_rows = [row for row in rows if row["role"] == "random" and row.get("profiles")]
    main_pass, main_n = _passes(random_rows, "main")
    combined_pass, combined_n = _passes(random_rows, "combined")
    print(f"HEADLINE main {main_pass}/{main_n} combined {combined_pass}/{combined_n}", flush=True)
    for cohort in ("original", "added"):
        subset = [row for row in random_rows if row.get("cohort") == cohort]
        if not subset:
            continue
        cohort_main, cohort_n = _passes(subset, "main")
        cohort_both, _ = _passes(subset, "combined")
        print(f"COHORT {cohort} main {cohort_main}/{cohort_n} combined {cohort_both}/{cohort_n}", flush=True)
        print(
            f"  refs {_card_sum(subset, 'correct')}/{_card_sum(subset, 'denominator')} "
            f"equation misses {_card_sum(subset, 'equation_misses')} "
            f"wrong {_card_sum(subset, 'wrong_links')}",
            flush=True,
        )
        print(f"  {_aligned_line(subset)}", flush=True)
        print(f"  {_statement_aligned_line(subset)}", flush=True)
        print(f"  {_printed_tag_line(subset)}", flush=True)
    print(
        f"WIDE refs {_card_sum(random_rows, 'correct')}/{_card_sum(random_rows, 'denominator')} "
        f"equation misses {_card_sum(random_rows, 'equation_misses')} "
        f"wrong {_card_sum(random_rows, 'wrong_links')}",
        flush=True,
    )
    print(f"WIDE {_aligned_line(random_rows)}", flush=True)
    print(f"WIDE {_statement_aligned_line(random_rows)}", flush=True)
    print(f"WIDE {_printed_tag_line(random_rows)}", flush=True)


if __name__ == "__main__":
    main()
