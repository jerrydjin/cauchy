"""Score one paper against main, the hover branch, and the chat branch.

"Works with no fixes" means all of the following, on that code path:

- At least 8 in-scope references are recoverable (theorem, lemma, definition,
  equation, section). Fewer than that is not a pass.
- At least 90% of those references resolve. A statement reference resolves
  when the detector covers the printed span with the right kind and number
  and the source-fallback statement index contains that key. A section
  reference resolves when "what is section N about" locates the body page
  that prints the section heading. Main locates a heading written as
  “N. Title” or “N.N. Title.” A section list or range names every printed
  number, so “Sections 4 and 6” and “Subsections 2.1–2.2” each locate both.
- No wrong link. A wrong link is a hover that would open a citation span
  whose detector hit is in the index, or a printed reference resolved to a
  different indexed statement. An HTML equation anchor whose number is not
  printed is aligned to the single equation tag in its PDF sentence; opening
  any other indexed statement there is a wrong link. An HTML theorem, lemma,
  or definition whose number is not printed is aligned the same way when the
  words around it contain one statement of that kind. A printed statement of
  another kind with that same number opens the one indexed statement of the
  number; the HTML mention is resolved on its own line. Two indexed
  statements with the number, or an equation, stay unresolved and are not
  wrong links. A resolved alignment is reported on its own line and is not
  an answer-key match.
- No indexed statement that the HTML does not declare, unless the PDF text
  prints that statement as a heading. A heading starts a line: "Proposition
  3.2.", "Proposition 3.2 (Name)", "Proposition 3.2:", or "3.2. Proposition."
  "by Proposition 3.2" and "see Remark 3.12." are mentions. An equation tag
  or a section title is not this exception.
- No bracket or author-year citation is emitted as a local reference, even
  when that reference is not in the index.
- Every probed "what is section N about" question lands on the heading's page.
"""

from __future__ import annotations

import re
import time
from collections import defaultdict

from cauchy_logic import (
    EQUATION,
    EQUATION_WORD,
    Match,
    OutlineNode,
    PageSnapshot,
    STATEMENT_KINDS,
    StatementIndex,
    Structure,
    _external_citation_spans,
    _number_sort_key,
    all_references,
    ascii_ligatures,
    best_reference,
    build_statement_index,
    declaration_matches,
    equation_word_surface,
    _explicit_section_number,
    _is_line_start_statement,
    fold_ligatures,
    heading_line,
    logical_lines,
    is_likely_table_of_contents,
    locate,
    part_letter_bases,
    section_mention_patterns,
    structural_query,
)
from ground_truth import IN_SCOPE, SNIPPET_MARK, PaperTruth
from pdf_extract import equation_label_x

PASS_MIN_RESOLUTION = 0.90
PASS_MIN_REFERENCES = 8
# Same number token the detector uses inside a plural list.
_REFERENCE_NUMBER = r"(?:\d+(?:\.\d+)*|[A-Z](?:\.\d+)+)"

_KIND_PATTERN = {
    "theorem": r"theorems?|thm\.?",
    "lemma": r"lemmas?|lem\.?",
    # "Deﬁnition" uses the ﬁ ligature. Same fold as the app keyword pattern.
    "definition": fold_ligatures(r"definitions?|def\.?"),
    "proposition": r"propositions?|prop\.?",
    "corollary": r"corollar(?:y|ies)|cor\.?",
    "remark": r"remarks?",
    "example": r"examples?",
    "exercise": r"exercises?",
    "proof": r"proofs?",
}

# Numbered statements whose printed heading is "Proposition 3.2". Equation
# tags and section titles stay on the HTML declaration list: "(3.2)" and
# "1. Introduction" are not this heading.
_PDF_HEADING_KINDS = {
    "theorem", "lemma", "proposition", "corollary", "definition", "remark", "example",
}



def _boundary_number(number: str) -> str:
    # A heading is often "Theorem 2.1." The period is punctuation, not part of
    # a longer number. Reject only a following digit or a dotted continuation.
    return re.escape(number) + r"(?!\.\d)(?!\d)"


def _at_line_start(text: str, index: int) -> bool:
    line_start = text.rfind("\n", 0, index) + 1
    return text[line_start:index].strip() == ""


def _line_around(text: str, start: int, end: int) -> str:
    line_start = text.rfind("\n", 0, start) + 1
    line_end = text.find("\n", end)
    if line_end < 0:
        line_end = len(text)
    line = " ".join(text[line_start:line_end].split())
    if len(line) > 300:
        return line[:300].rstrip() + "…"
    return line


def _pdf_statement_hits(pages: list[dict], kind: str, number: str) -> tuple[dict | None, dict | None]:
    """The first heading line, and the first in-text line, for this statement.

    A heading starts a line and reads as a statement, not a mention. The kind
    word comes first ("Proposition 3.2.", "Proposition 3.2 (Name)",
    "Lemma 9:") or the number does ("3.2. Proposition."). The same test the
    reader uses for a line-start statement rejects a comma ("Proposition 3.6,
    we have") and a dot leader ("Proposition 3.2 .... 12"). "by Proposition
    3.2" and "see Remark 3.12." do not start the line. "Proposition 3.20" is
    a different number. The ﬁ ligature in "Deﬁnition" is the PDF's "fi".

    The in-text line is kept so a rejection can be spot-checked.
    """
    if kind not in _PDF_HEADING_KINDS or not number:
        return None, None
    word = fold_ligatures(kind)
    token = _boundary_number(number)
    kind_first = re.compile(rf"(?i)\b(?:{word})[ \t]+{token}")
    number_first = re.compile(rf"(?im)^[ \t]*{token}\.?[ \t]+(?:{word})\b")
    heading: dict | None = None
    mention: dict | None = None
    for page in pages:
        text = page.get("text") or ""
        if not text:
            continue
        hits: list[tuple[int, int, str, bool]] = []
        for match in kind_first.finditer(text):
            is_heading = _at_line_start(text, match.start()) and _is_line_start_statement(text[match.end():])
            hits.append((match.start(), match.end(), "line-start", is_heading))
        for match in number_first.finditer(text):
            is_heading = _is_line_start_statement(text[match.end():])
            hits.append((match.start(), match.end(), "number-first", is_heading))
        for start, end, form, is_heading in sorted(hits):
            found = {
                "page_index": page["page_index"],
                "line": _line_around(text, start, end),
                "form": form if is_heading else "mention",
            }
            if is_heading:
                if heading is None:
                    heading = found
            elif mention is None:
                mention = found
        if heading is not None and mention is not None:
            return heading, mention
    return heading, mention


def pdf_statement_heading(pages: list[dict], kind: str, number: str) -> dict | None:
    """The PDF line that prints this statement as a heading, if there is one."""
    heading, _mention = _pdf_statement_hits(pages, kind, number)
    return heading


def pdf_statement_mention(pages: list[dict], kind: str, number: str) -> dict | None:
    """A non-heading line that still contains the kind word and exact number."""
    _heading, mention = _pdf_statement_hits(pages, kind, number)
    return mention


def _patterns(kind: str, number: str) -> list[re.Pattern[str]]:
    token = _boundary_number(number)
    if kind == "section":
        # The word, the section sign, an appendix, and every later number in
        # "Sections 4 and 6" or "Subsections 2.1–2.2". Same patterns as
        # cauchy_logic.section_mention_patterns.
        return section_mention_patterns(number)
    if kind == "equation":
        # "(2.7a)" prints equation 2.7. A bare "(7a)" prints equation 7 only
        # when the page also prints another part letter; _hits_for adds that
        # pattern. A lone "(1a)" does not.
        letter = r"[a-z]" if "." in number else ""
        optional = f"{letter}?" if letter else ""
        # The word form is the same pattern as ReferenceParsing.equationWordPattern.
        # "(5.1)" and "the equation 5.1" are both that equation. "equation 5.10"
        # is not 5.1, and "equation 2[...]" is not equation 2.
        return [
            re.compile(rf"(?i)(?:\beq(?:uation)?\.?\s*)?\(\s*{re.escape(number)}{optional}\s*\)"),
            re.compile(equation_word_surface(number)),
        ]
    word = _KIND_PATTERN.get(kind)
    if word is None:
        return []
    # "Lemmas 3.1, 3.2 and 3.4" names 3.2 and 3.4. The kind word sits on the
    # first number only. The captured group is that later number, so a hit
    # does not cover the earlier numbers in the same list.
    later = (
        rf"(?i)\b(?:{word})\s*{_REFERENCE_NUMBER}"
        rf"(?:\s*(?:,|and|&|–|—|-)\s*(?:and\s+)?{_REFERENCE_NUMBER})*"
        rf"\s*(?:,|and|&|–|—|-)\s*(?:and\s+)?({token})"
    )
    return [
        re.compile(rf"(?i)\b(?:{word})\s*{token}"),
        re.compile(rf"(?i)\b(?:{word})\s*\(\s*{re.escape(number)}\s*\)"),
        re.compile(later),
    ]


def _citation_spans(text: str) -> list[tuple[int, int]]:
    # The same brackets the detector refuses to open, including one that the
    # text layer splits across a line: "[Zho23,\nTheorem 1.1]".
    return _external_citation_spans(text)


def _inside(spans: list[tuple[int, int]], start: int, end: int) -> bool:
    return any(span_start <= start and end <= span_end for span_start, span_end in spans)


def _norm_title(title: str) -> str:
    cleaned = re.sub(r"[^a-z0-9]+", " ", title.lower()).strip()
    # "3.3. Steinberg splitting" and "Steinberg splitting" name the same heading.
    cleaned = re.sub(r"^(?:(?:section|sec)\s+)?(?:\d+\s+)+", "", cleaned)
    # Rendered math puts a space inside a symbol: "SL 2" and "SL2".
    cleaned = re.sub(r"(?<=[a-z])\s+(?=\d)", "", cleaned)
    cleaned = re.sub(r"(?<=\d)\s+(?=[a-z])", "", cleaned)
    return cleaned.strip()


def _titles_agree(wanted: str, got: str) -> bool:
    if not wanted or not got:
        return False
    if wanted == got:
        return True
    # A shortened bookmark still names the same heading. Short titles such
    # as "Introduction" only match exactly, so a later "Introduction to X"
    # does not steal them.
    if len(wanted) < 18 or len(got) < 18:
        return False
    return got.startswith(wanted + " ") or wanted.startswith(got + " ")


def _outline_title_page(outline: list[OutlineNode], title: str, number: str | None = None) -> int | None:
    wanted = _norm_title(title)
    found: list[tuple[int, int, int]] = []

    def walk(nodes: list[OutlineNode], depth: int = 0) -> None:
        for node in nodes:
            got = _norm_title(node.title)
            # "2. Shared title" is not the heading for section 2.2, even when
            # the subsection repeats the parent's title.
            bookmark_number = _explicit_section_number(node.title)
            number_ok = not number or not bookmark_number or bookmark_number == number
            if node.page_index >= 0 and number_ok and _titles_agree(wanted, got):
                found.append((abs(len(got) - len(wanted)), depth, node.page_index))
            walk(node.children, depth + 1)

    walk(outline)
    if not found:
        return None
    found.sort()
    return found[0][2]


def _true_section_page(
    pages: list[dict],
    number: str,
    title: str,
    outline: list[OutlineNode] | None = None,
) -> int | None:
    # The bookmark title is the author's own heading. A numbered sentence
    # on an earlier page ("3. Numerical experiments ... GPU-Preprocessor")
    # is not that heading.
    if outline:
        bookmarked = _outline_title_page(outline, title, number)
        if bookmarked is not None:
            return bookmarked
    words = re.findall(r"[A-Za-z]{4,}", title)[:3]
    # "2.4. Small cases" is section 2.4, not section 2.
    number_pattern = re.compile(
        rf"(?i)^\s*(?:§\s*|section\s+|appendix\s+)?{re.escape(number)}(?!\.\d)(?!\d)"
    )
    for page in pages:
        if is_likely_table_of_contents(page["text"]):
            continue
        for raw in logical_lines(page["text"], page.get("line_bold"), page.get("line_italic")):
            line = raw.strip()
            heading = heading_line(line)
            if heading is None:
                continue
            if not number_pattern.search(heading):
                continue
            lowered = heading.lower()
            if words and not all(word.lower() in lowered for word in words[:2]):
                continue
            if len(heading) > 160:
                continue
            return page["page_index"]
    # The HTML title can split math ("S 1 2 ( r )") so it matches neither the
    # bookmark nor a heading line. The locator still answers from the section
    # number printed on the bookmark. A title match and a heading line above
    # keep priority over that number.
    if outline:
        numbered = _outline_section_page(outline, number)
        if numbered is not None:
            return numbered
    return None


def _outline_section_page(outline: list[OutlineNode], number: str) -> int | None:
    """Page of the bookmark whose printed section number is `number`.

    The shallowest bookmark wins, so a section is preferred to a later
    repeat of the same number.
    """
    found: list[tuple[int, int]] = []

    def walk(nodes: list[OutlineNode], depth: int = 0) -> None:
        for node in nodes:
            bookmark_number = _explicit_section_number(node.title)
            if node.page_index >= 0 and bookmark_number == number:
                found.append((depth, node.page_index))
            walk(node.children, depth + 1)

    walk(outline)
    if not found:
        return None
    found.sort()
    return found[0][1]


def _section_questions(truth: PaperTruth, pages: list[dict], structure: Structure | None) -> dict:
    candidates = [section for section in truth.sections if re.fullmatch(r"\d+(?:\.\d+)?", section.number)]
    level1 = [section for section in candidates if section.level == 1] or candidates
    if not level1:
        return {"probed": [], "ok": False, "reason": "no numbered section heading in the HTML"}
    picks = [level1[0], level1[len(level1) // 2], level1[-1]]
    subsections = [section for section in candidates if section.level == 2]
    if subsections:
        picks.append(subsections[len(subsections) // 2])
    seen: set[str] = set()
    probed = []
    for section in picks:
        if section.number in seen:
            continue
        seen.add(section.number)
        outline = None if structure is None else structure.outline
        truth_page = _true_section_page(pages, section.number, section.title, outline)
        question = f"what is section {section.number} about"
        query = structural_query(question)
        found = None if structure is None or query is None else locate(query, structure)
        predicted = None if found is None else found.start_page
        probed.append({
            "question": question,
            "number": section.number,
            "title": section.title,
            "truth_page": truth_page,
            "predicted_page": predicted,
            "label": None if found is None else found.label,
            "ok": truth_page is not None and predicted == truth_page,
        })
    return {
        "probed": probed,
        "ok": bool(probed) and all(item["ok"] for item in probed),
        "reason": None if probed and all(item["ok"] for item in probed) else "a section question missed its heading page",
    }


def _hits_for(pages: list[dict], kind: str, number: str) -> list[tuple[int, int, int, str]]:
    found = []
    patterns = _patterns(kind, number)
    # "(7a)" and "(7b)" are equation 7. Only a page that prints two part
    # letters contributes those spans, matching the detector.
    bare_part = None
    if kind == "equation" and number.isdigit():
        bare_part = re.compile(rf"\(\s*{re.escape(number)}[a-z]\s*\)")
    for page in pages:
        page_patterns = patterns
        if bare_part is not None and number in part_letter_bases(page["text"]):
            page_patterns = [*patterns, bare_part]
        occupied: list[tuple[int, int]] = []
        for pattern in page_patterns:
            for match in pattern.finditer(page["text"]):
                # A list tail captures the number itself. The whole match
                # would also cover the earlier numbers and look like a link
                # to those statements.
                if match.lastindex:
                    start_at, end_at = match.start(match.lastindex), match.end(match.lastindex)
                else:
                    start_at, end_at = match.start(), match.end()
                if any(not (end_at <= start or start_at >= end) for start, end in occupied):
                    continue
                occupied.append((start_at, end_at))
                found.append((page["page_index"], start_at, end_at, page["text"][start_at:end_at]))
    return found


def _page_maps(pages: list[dict], profile: str) -> tuple[dict[int, list], dict[int, list[tuple[int, int]]]]:
    matches = {}
    cites = {}
    prepared = []
    for page in pages:
        text = page["text"]
        prepared.append({
            **page,
            "equation_label_x": equation_label_x(page, profile),
        })
        matches[page["page_index"]] = all_references(text, profile)
        cites[page["page_index"]] = _citation_spans(text)
    return matches, cites, prepared


def _printed_equation_tags(truth: PaperTruth, pages: list[dict], index: StatementIndex, profile: str) -> dict:
    """References to equation tags the PDF prints and the HTML does not declare.

    Kept out of the answer-key counts. A reference is "(N)", "eq. (N)",
    "equation (N)", or "equation N". It counts when that number is an indexed
    equation and the index entry is the printed tag. The tag line itself is
    not a reference. Opening a different indexed statement is a wrong link.
    """
    html_numbers = {item.number for item in truth.declarations if item.kind == "equation"}
    printed = {
        entry.number: entry.page_index
        for entry in index.entries.values()
        if entry.kind == "equation" and entry.number not in html_numbers
    }
    resolved = 0
    missed = 0
    wrong = 0
    examples: list[str] = []
    for page in pages:
        text = page["text"]
        positions = page.get("equation_label_x") or {}
        declarations = {
            (match.start, match.end)
            for match in declaration_matches(text, positions, profile)
            if match.kind == "equation"
        }
        cites = _citation_spans(text)
        references = all_references(text, profile)
        for match in references:
            if match.kind != "equation" or match.number not in printed:
                continue
            if (match.start, match.end) in declarations:
                continue
            if _inside(cites, match.start, match.end):
                continue
            covering = [
                other
                for other in references
                if other.start < match.end and other.end > match.start and index.lookup(other.kind, other.number) is not None
            ]
            entry = index.lookup("equation", match.number)
            same = any(other.kind == "equation" and other.number == match.number for other in covering)
            other = next(
                (item for item in covering if (item.kind, item.number) != ("equation", match.number)),
                None,
            )
            if same and entry is not None and entry.page_index == printed[match.number]:
                resolved += 1
            elif other is not None:
                wrong += 1
                _add(examples, f"p.{page['page_index'] + 1} {match.text!r} opened {other.kind} {other.number}")
            else:
                missed += 1
                _add(examples, f"p.{page['page_index'] + 1} {match.text!r} did not open equation {match.number}")
    return {
        "resolved": resolved,
        "missed": missed,
        "wrong_links": wrong,
        "denominator": resolved + missed + wrong,
        "examples": examples,
    }


# Same equation patterns as ReferenceDetector / cauchy_logic.detection.
# The parenthesis pattern is applied before the statement-word rewrite so a
# printed "(4)" still counts as a tag; best_reference then says what the app
# opens there. "equation 4" is the word form from detection(), either case.
_ALIGN_EQUATION = re.compile(EQUATION)
_ALIGN_EQUATION_WORD = re.compile(EQUATION_WORD)
_ALIGN_WORD = re.compile(r"[A-Za-z\ufb00\ufb01\ufb02\ufb03\ufb04]{3,}")
_ALIGN_BREAK = re.compile(r"[.?!](?=\s+[A-Z])")


def _raw_equation_tags(text: str) -> list[Match]:
    """Equation tags the way the detector matches them, before a statement word rewrites the parenthesis."""
    bare = part_letter_bases(text)
    found: list[Match] = []
    for match in _ALIGN_EQUATION.finditer(text):
        number = match.group(1)
        if match.group(2) and "." not in number and number not in bare:
            continue
        found.append(Match("equation", number, match.start(), match.end(), match.group(0)))
    for match in _ALIGN_EQUATION_WORD.finditer(text):
        start, end = match.start(), match.end()
        if any(other.start <= start and end <= other.end for other in found):
            continue
        found.append(Match("equation", match.group(1), start, end, match.group(0)))
    found.sort(key=lambda item: (item.start, item.end))
    return found


def _align_words(text: str) -> list[str]:
    return [ascii_ligatures(word).lower() for word in _ALIGN_WORD.findall(text)]


def _align_phrase(snippet: str) -> tuple[list[str], list[str]] | None:
    """Up to five words on each side of this mention, not crossing another tag."""
    if SNIPPET_MARK not in snippet:
        return None
    before, _own, after = snippet.split(SNIPPET_MARK, 2)
    after = re.split(r"\(\s*[A-Za-z0-9]", after, maxsplit=1)[0]
    before = re.split(r"[A-Za-z0-9]\s*\)", before)[-1]
    before_words = _align_words(before)[-5:]
    # The tag pattern swallows a leading "Equation", so it is not a neighbor.
    if before_words and before_words[-1] in {"equation", "eq"}:
        before_words = before_words[:-1]
    after_words = _align_words(after)[:5]
    if len(before_words) + len(after_words) < 4:
        return None
    return before_words, after_words


def _align_tokens(text: str) -> list[tuple]:
    """Breaks, equation tags, and words in reading order. Words inside a tag are dropped."""
    cites = _citation_spans(text)
    events: list[tuple] = []
    for match in _ALIGN_BREAK.finditer(text):
        events.append((match.start(), 0, "break", "", match.start(), match.end()))
    for tag in _raw_equation_tags(text):
        if _inside(cites, tag.start, tag.end):
            continue
        events.append((tag.start, 1, "tag", tag.number, tag.start, tag.end))
    for match in _ALIGN_WORD.finditer(text):
        events.append((
            match.start(), 2, "word", ascii_ligatures(match.group(0)).lower(), match.start(), match.end(),
        ))
    events.sort(key=lambda item: (item[0], item[1]))
    tags = [item for item in events if item[2] == "tag"]
    cleaned = []
    for item in events:
        if item[2] == "word" and any(tag[4] <= item[0] < tag[5] for tag in tags):
            continue
        cleaned.append(item)
    return cleaned


def _align_sentences(tokens: list[tuple]) -> list[list[tuple]]:
    groups: list[list[tuple]] = []
    current: list[tuple] = []
    for token in tokens:
        if token[2] == "break":
            if current:
                groups.append(current)
                current = []
            continue
        current.append(token)
    if current:
        groups.append(current)
    return groups


def _phrase_hits(tokens: list[tuple], before: list[str], after: list[str]) -> list[int]:
    """Tag indexes whose neighboring words equal the phrase.

    A period may sit between the words and the tag. Another equation tag ends
    the neighborhood, so the phrase cannot jump across a second tag. Linear in
    the page: each tag looks at a fixed number of neighbor words.
    """
    found = []
    if len(before) + len(after) < 4:
        return found
    for index, token in enumerate(tokens):
        if token[2] != "tag":
            continue
        left: list[str] = []
        for item in reversed(tokens[:index]):
            if item[2] == "tag":
                break
            if item[2] == "word":
                left.append(item[3])
            if len(left) >= len(before):
                break
        left.reverse()
        right: list[str] = []
        for item in tokens[index + 1 :]:
            if item[2] == "tag":
                break
            if item[2] == "word":
                right.append(item[3])
            if len(right) >= len(after):
                break
        if len(left) < len(before) or len(right) < len(after):
            continue
        if before and left[-len(before) :] != before:
            continue
        if after and right[: len(after)] != after:
            continue
        found.append(index)
    return found


def _empty_alignment() -> dict:
    return {
        "resolved": 0,
        "missed": 0,
        "wrong_links": 0,
        "ambiguous": 0,
        "unmatched": 0,
        "examples": [],
        "drop_resolved": {},
        "drop_wrong": {},
        "wrong_examples": {},
    }


def _printed_tag_alignments(truth: PaperTruth, pages: list[dict], index: StatementIndex, profile: str) -> dict:
    """Align an HTML equation anchor to the one printed tag in its sentence.

    Only an in-scope equation mention whose anchor is an equation id and whose
    number is not printed anywhere in the PDF. The sentence must show exactly
    one equation tag, and the phrase around the anchor must hit that tag once.
    best_reference at the tag is the link the app opens. The right equation is
    resolved on this line, not as an answer-key match. A different indexed
    statement is a wrong link. Anything else stays an extraction miss.
    """
    report = _empty_alignment()
    folded = ascii_ligatures("\n".join(page["text"] for page in pages))
    page_tokens = []
    page_sentences = []
    for page in pages:
        tokens = _align_tokens(page["text"])
        page_tokens.append(tokens)
        page_sentences.append(_align_sentences(tokens))
    classified: list[tuple] = []
    for mention in truth.mentions:
        if mention.kind != "equation" or mention.in_citation or ".E" not in (mention.anchor or ""):
            continue
        number = mention.number
        if re.search(rf"\(\s*{re.escape(number)}[a-z]?\s*\)", folded):
            continue
        if re.search(equation_word_surface(number), folded):
            continue
        phrase = _align_phrase(mention.snippet)
        if phrase is None:
            report["unmatched"] += 1
            continue
        before, after = phrase
        hits = []
        for page_index, tokens in enumerate(page_tokens):
            stream: list[tuple] = []
            owned: list[list[tuple] | None] = []
            for group in page_sentences[page_index]:
                for token in group:
                    stream.append(token)
                    owned.append(group)
                stream.append((0, 0, "break", "", 0, 0))
                owned.append(None)
            for token_index in _phrase_hits(stream, before, after):
                hits.append((page_index, owned[token_index], stream[token_index]))
        if len(hits) != 1:
            report["ambiguous" if hits else "unmatched"] += 1
            continue
        page_index, group, token = hits[0]
        tags = [item for item in group if item[2] == "tag"]
        if len(tags) != 1 or tags[0][3] != token[3] or token[3] == number:
            report["ambiguous"] += 1
            continue
        classified.append((mention, page_index, token))
    spans: dict[tuple, list] = defaultdict(list)
    for mention, page_index, token in classified:
        spans[(page_index, token[4], token[5])].append((mention, page_index, token))
    drop_resolved: dict[tuple[str, str], int] = defaultdict(int)
    drop_wrong: dict[tuple[str, str], int] = defaultdict(int)
    wrong_examples: dict[tuple[str, str], list] = defaultdict(list)
    for group in spans.values():
        if len(group) != 1:
            report["ambiguous"] += len(group)
            continue
        mention, page_index, token = group[0]
        printed = token[3]
        opened = best_reference(pages[page_index]["text"], token[4], profile)
        key = ("equation", mention.number)
        contains = opened is not None and opened.start <= token[4] < opened.end
        indexed = contains and index.lookup(opened.kind, opened.number) is not None
        if contains and opened.kind == "equation" and opened.number == printed and indexed:
            report["resolved"] += 1
            drop_resolved[key] += 1
            _add(report["examples"], f"HTML equation {mention.number} aligned to printed ({printed})")
            continue
        if indexed:
            report["wrong_links"] += 1
            drop_wrong[key] += 1
            example = (
                f"p.{page_index + 1} HTML equation {mention.number} aligned to printed ({printed}) "
                f"opened {opened.kind} {opened.number}"
            )
            wrong_examples[key].append(example)
            _add(report["examples"], example)
            continue
        report["missed"] += 1
        _add(report["examples"], f"HTML equation {mention.number} saw printed ({printed}), which did not open")
    report["drop_resolved"] = dict(drop_resolved)
    report["drop_wrong"] = dict(drop_wrong)
    report["wrong_examples"] = {key: value for key, value in wrong_examples.items()}
    return report


# Theorem, lemma, and definition are the in-scope statement kinds. A section
# heading is not this alignment: "Subsection 2.3" is not "2.3. Example".
_STATEMENT_ALIGN_KINDS = {"theorem", "lemma", "definition"}
_STATEMENT_KIND_WORD = {
    "theorem": frozenset({"theorem", "theorems"}),
    "lemma": frozenset({"lemma", "lemmas"}),
    "definition": frozenset({"definition", "definitions"}),
}


def _statement_phrase(snippet: str, kind: str) -> tuple[list[str], list[str]] | None:
    """Up to five words on each side of the anchor, not counting the kind word.

    The same four-word floor as an equation phrase. "See Lemma 9 now" is too
    short to identify a sentence. The kind word sits on the tag, so it is not
    a neighbor: "implies Lemma 9 via" contributes "implies" and "via".
    """
    if SNIPPET_MARK not in snippet:
        return None
    before, _own, after = snippet.split(SNIPPET_MARK, 2)
    before_words = [ascii_ligatures(word).lower() for word in _ALIGN_WORD.findall(before)][-5:]
    after_words = [ascii_ligatures(word).lower() for word in _ALIGN_WORD.findall(after)][:5]
    if before_words and before_words[-1] in _STATEMENT_KIND_WORD[kind]:
        before_words = before_words[:-1]
    if len(before_words) + len(after_words) < 4:
        return None
    return before_words, after_words


def _statement_tokens(text: str) -> list[tuple]:
    """Breaks, statement tags, and words. Words inside a tag are dropped.

    A tag is only a theorem, lemma, or definition the detector already names.
    Neighbor words stop at the next tag, so "Lemma 2.1, and then Lemma 2.2"
    gives each number its own phrase. A sentence break stays in the stream
    and does not end the phrase: the HTML snippet often includes the previous
    sentence.
    """
    events: list[tuple] = []
    for match in _ALIGN_BREAK.finditer(text):
        events.append((match.start(), 0, "break", "", "", match.start(), match.end()))
    for match in all_references(text, "main"):
        if match.kind not in _STATEMENT_ALIGN_KINDS:
            continue
        events.append((match.start, 1, "tag", match.kind, match.number, match.start, match.end))
    for match in _ALIGN_WORD.finditer(text):
        events.append((
            match.start(), 2, "word", "", ascii_ligatures(match.group(0)).lower(), match.start(), match.end(),
        ))
    events.sort(key=lambda item: (item[0], item[1]))
    tags = [item for item in events if item[2] == "tag"]
    cleaned = []
    for item in events:
        if item[2] == "word" and any(tag[5] <= item[0] < tag[6] for tag in tags):
            continue
        cleaned.append(item)
    return cleaned


def _statement_phrase_hits(tokens: list[tuple], before: list[str], after: list[str]) -> list[int]:
    found = []
    for index, token in enumerate(tokens):
        if token[2] != "tag":
            continue
        left: list[str] = []
        for item in reversed(tokens[:index]):
            if item[2] == "tag":
                break
            if item[2] == "word":
                left.append(item[4])
            if len(left) >= len(before):
                break
        left.reverse()
        right: list[str] = []
        for item in tokens[index + 1 :]:
            if item[2] == "tag":
                break
            if item[2] == "word":
                right.append(item[4])
            if len(right) >= len(after):
                break
        if len(left) < len(before) or len(right) < len(after):
            continue
        if before and left[-len(before) :] != before:
            continue
        if after and right[: len(after)] != after:
            continue
        found.append(index)
    return found


def _printed_statement_alignments(
    truth: PaperTruth,
    pages: list[dict],
    index: StatementIndex,
    profile: str,
) -> dict:
    """Align an HTML statement number to the one printed in its sentence.

    LaTeXML sometimes numbers a theorem with a counter the PDF does not print:
    the sentence says "Lemma 2.1" and the anchor says "Lemma 9". Only a
    theorem, lemma, or definition whose number is absent from the PDF is
    eligible, the same guard as an equation tag. The words around the anchor
    must hit one statement of that kind. A sentence break does not end the
    phrase; the next statement tag does. best_reference must open that tag.
    Two HTML anchors on one printed statement are ambiguous. A different kind
    in that spot is not an alignment and is not a wrong link. Opening a
    different indexed statement of the same kind is a wrong link.
    """
    report = _empty_alignment()
    folded = ascii_ligatures("\n".join(page["text"] for page in pages))
    page_tokens = [_statement_tokens(page["text"]) for page in pages]
    classified: list[tuple] = []
    for mention in truth.mentions:
        if mention.in_citation or mention.kind not in _STATEMENT_ALIGN_KINDS:
            continue
        if re.search(
            rf"(?i)\b{mention.kind}s?\s+{re.escape(mention.number)}(?!\.\d)(?!\d)",
            folded,
        ):
            continue
        phrase = _statement_phrase(mention.snippet, mention.kind)
        if phrase is None:
            report["unmatched"] += 1
            continue
        before, after = phrase
        hits = []
        for page_index, tokens in enumerate(page_tokens):
            for token_index in _statement_phrase_hits(tokens, before, after):
                token = tokens[token_index]
                if token[3] != mention.kind:
                    continue
                hits.append((page_index, token))
        if len(hits) != 1:
            report["ambiguous" if hits else "unmatched"] += 1
            continue
        page_index, token = hits[0]
        if token[4] == mention.number:
            report["unmatched"] += 1
            continue
        classified.append((mention, page_index, token))
    spans: dict[tuple, list] = defaultdict(list)
    for mention, page_index, token in classified:
        spans[(page_index, token[5], token[6])].append((mention, page_index, token))
    drop_resolved: dict[tuple[str, str], int] = defaultdict(int)
    drop_wrong: dict[tuple[str, str], int] = defaultdict(int)
    wrong_examples: dict[tuple[str, str], list] = defaultdict(list)
    for group in spans.values():
        if len(group) != 1:
            report["ambiguous"] += len(group)
            continue
        mention, page_index, token = group[0]
        printed = token[4]
        opened = best_reference(pages[page_index]["text"], token[5], profile)
        key = (mention.kind, mention.number)
        contains = opened is not None and opened.start <= token[5] < opened.end
        indexed = contains and index.lookup(opened.kind, opened.number) is not None
        if (
            contains
            and opened.kind == mention.kind
            and opened.number == printed
            and indexed
        ):
            report["resolved"] += 1
            drop_resolved[key] += 1
            _add(report["examples"], f"HTML {mention.kind} {mention.number} aligned to printed {printed}")
            continue
        if indexed and opened.kind == mention.kind:
            report["wrong_links"] += 1
            drop_wrong[key] += 1
            example = (
                f"p.{page_index + 1} HTML {mention.kind} {mention.number} aligned to printed {printed} "
                f"opened {opened.kind} {opened.number}"
            )
            wrong_examples[key].append(example)
            _add(report["examples"], example)
            continue
        report["missed"] += 1
        _add(
            report["examples"],
            f"HTML {mention.kind} {mention.number} saw printed {printed}, which did not open",
        )
    report["drop_resolved"] = dict(drop_resolved)
    report["drop_wrong"] = dict(drop_wrong)
    report["wrong_examples"] = {key: value for key, value in wrong_examples.items()}
    return report


def _kind_variant_tokens(text: str, profile: str) -> list[tuple]:
    """Statement tags of every indexed kind, plus neighbor words.

    Theorem, lemma, proposition, corollary, definition, remark, example,
    exercise, and proof are tags. An equation tag is not: "Definition (1.2)"
    must not be read as equation 1.2. Words inside a tag are dropped, so the
    kind word is not a neighbor.
    """
    events: list[tuple] = []
    for match in all_references(text, profile):
        if match.kind not in STATEMENT_KINDS:
            continue
        events.append((match.start, 1, "tag", match.kind, match.number, match.start, match.end))
    for match in _ALIGN_WORD.finditer(text):
        events.append((
            match.start(), 2, "word", "", ascii_ligatures(match.group(0)).lower(), match.start(), match.end(),
        ))
    events.sort(key=lambda item: (item[0], item[1]))
    tags = [item for item in events if item[2] == "tag"]
    cleaned = []
    for item in events:
        if item[2] == "word" and any(tag[5] <= item[0] < tag[6] for tag in tags):
            continue
        cleaned.append(item)
    return cleaned


def _printed_kind_alignments(
    truth: PaperTruth,
    pages: list[dict],
    index: StatementIndex,
    profile: str,
) -> dict:
    """Align an HTML statement to the other kind printed with its number.

    The PDF says "Theorem 3.7" and the index has only Lemma 3.7. Hover opens
    that lemma. The words around the HTML anchor must hit that printed tag
    once, and lookup must return the HTML kind. A different number, two
    statements with the number, or an equation stay an extraction miss and
    are not wrong links. The credit leaves the extraction tally; it is not
    an answer-key match.
    """
    report = _empty_alignment()
    resolved_items: dict[tuple[str, str], list] = defaultdict(list)
    page_tokens = [_kind_variant_tokens(page["text"], profile) for page in pages]
    classified: list[tuple] = []
    for mention in truth.mentions:
        if mention.in_citation or mention.kind not in _STATEMENT_ALIGN_KINDS:
            continue
        phrase = _statement_phrase(mention.snippet, mention.kind)
        if phrase is None:
            continue
        before, after = phrase
        hits = []
        for page_index, tokens in enumerate(page_tokens):
            for token_index in _statement_phrase_hits(tokens, before, after):
                token = tokens[token_index]
                if token[3] == mention.kind or token[4] != mention.number:
                    continue
                hits.append((page_index, token))
        if len(hits) != 1:
            continue
        classified.append((mention, *hits[0]))
    spans: dict[tuple, list] = defaultdict(list)
    for mention, page_index, token in classified:
        spans[(page_index, token[5], token[6])].append((mention, page_index, token))
    drop_resolved: dict[tuple[str, str], int] = defaultdict(int)
    for group in spans.values():
        if len(group) != 1:
            report["ambiguous"] += len(group)
            continue
        mention, page_index, token = group[0]
        opened = best_reference(pages[page_index]["text"], token[5], profile)
        contains = opened is not None and opened.start <= token[5] < opened.end
        if not contains or opened.kind != token[3] or opened.number != token[4]:
            report["missed"] += 1
            continue
        entry = index.lookup(opened.kind, opened.number)
        if (
            entry is None
            or not entry.body
            or entry.kind != mention.kind
            or entry.number != mention.number
            or opened.kind == mention.kind
        ):
            report["missed"] += 1
            continue
        key = (mention.kind, mention.number)
        raw = pages[page_index]["text"]
        window = " ".join(raw[max(0, opened.start - 50) : opened.end + 50].split())
        report["resolved"] += 1
        drop_resolved[key] += 1
        resolved_items[key].append({
            "kind": mention.kind,
            "number": mention.number,
            "printed_kind": opened.kind,
            "printed_number": opened.number,
            "page": page_index + 1,
            "text": window,
            "printed": opened.text,
        })
        _add(
            report["examples"],
            f"HTML {mention.kind} {mention.number} aligned to printed {opened.kind} {opened.number}",
        )
    report["drop_resolved"] = dict(drop_resolved)
    report["resolved_items"] = dict(resolved_items)
    return report


def score_profile(
    truth: PaperTruth,
    pages: list[dict],
    profile: str,
    use_structure: bool,
) -> dict:
    started = time.perf_counter()
    matches, cites, prepared = _page_maps(pages, profile)
    index = build_statement_index(prepared, profile)
    index_seconds = time.perf_counter() - started

    structure = score_profile.structure if use_structure else None

    grouped: dict[tuple[str, str], int] = defaultdict(int)
    for mention in truth.mentions:
        if mention.in_citation or mention.kind not in IN_SCOPE:
            continue
        grouped[(mention.kind, mention.number)] += 1

    correct = 0
    missed = 0
    wrong = 0
    extraction_misses = 0
    equation_misses = 0
    applied_resolved = 0
    applied_wrong = 0
    statement_applied_resolved = 0
    statement_applied_wrong = 0
    kind_applied_resolved = 0
    kind_resolved_refs: list[dict] = []
    examples: dict[str, list] = {"missed": [], "wrong": [], "citation": []}
    aligned = _printed_tag_alignments(truth, pages, index, profile)
    statement_aligned = _printed_statement_alignments(truth, pages, index, profile)
    kind_aligned = _printed_kind_alignments(truth, pages, index, profile)
    questions = _section_questions(truth, pages, structure)
    section_cache = {item["number"]: item["ok"] for item in questions["probed"]}
    for number in {item[1] for item in grouped if item[0] == "section"}:
        if number in section_cache:
            continue
        title = next((section.title for section in truth.sections if section.number == number), "")
        outline = None if structure is None else structure.outline
        truth_page = _true_section_page(pages, number, title, outline)
        query = None if structure is None else structural_query(f"what is section {number} about")
        found = None if query is None else locate(query, structure)
        section_cache[number] = truth_page is not None and found is not None and found.start_page == truth_page

    for (kind, number), html_count in sorted(grouped.items()):
        hits = _hits_for(pages, kind, number)
        shortfall = max(0, html_count - len(hits))
        key = (kind, number)
        take_resolved = min(aligned["drop_resolved"].get(key, 0), shortfall)
        take_wrong = min(aligned["drop_wrong"].get(key, 0), shortfall - take_resolved)
        left = shortfall - take_resolved - take_wrong
        statement_resolved = min(statement_aligned["drop_resolved"].get(key, 0), left)
        statement_wrong = min(statement_aligned["drop_wrong"].get(key, 0), left - statement_resolved)
        after_statement = left - statement_resolved - statement_wrong
        kind_resolved = min(kind_aligned["drop_resolved"].get(key, 0), after_statement)
        extraction_misses += after_statement - kind_resolved
        applied_resolved += take_resolved
        applied_wrong += take_wrong
        statement_applied_resolved += statement_resolved
        statement_applied_wrong += statement_wrong
        kind_applied_resolved += kind_resolved
        kind_resolved_refs.extend(kind_aligned["resolved_items"].get(key, [])[:kind_resolved])
        wrong += take_wrong + statement_wrong
        for example in aligned["wrong_examples"].get(key, [])[:take_wrong]:
            _add(examples["wrong"], example)
        for example in statement_aligned["wrong_examples"].get(key, [])[:statement_wrong]:
            _add(examples["wrong"], example)
        hit_misses = 0
        for page_index, start, end, surface in hits:
            if _inside(cites.get(page_index, []), start, end):
                # The printed span is a citation. It is a wrong link only when
                # the detector would open an indexed statement there. A
                # suppressed citation is not a local reference, so it is not
                # counted as resolved or missed either.
                covering = [
                    match for match in matches.get(page_index, [])
                    if match.start < end and match.end > start
                ]
                opened = next(
                    (match for match in covering if index.lookup(match.kind, match.number) is not None),
                    None,
                )
                if opened is not None:
                    wrong += 1
                    _add(
                        examples["wrong"],
                        f"p.{page_index + 1} {surface!r} opened {opened.kind} {opened.number} from a citation",
                    )
                continue
            if kind == "section":
                if section_cache.get(number) is True:
                    correct += 1
                else:
                    missed += 1
                    _add(examples["missed"], f"p.{page_index + 1} {surface!r} did not locate section {number}")
                continue
            covering = [
                match for match in matches.get(page_index, [])
                if match.start < end and match.end > start
            ]
            good = [match for match in covering if match.kind == kind and match.number == number]
            if good and index.lookup(kind, number) is not None:
                correct += 1
                continue
            bad = next((match for match in covering if index.lookup(match.kind, match.number)), None)
            if bad is not None and (bad.kind, bad.number) != (kind, number):
                wrong += 1
                _add(examples["wrong"], f"p.{page_index + 1} {surface!r} opened {bad.kind} {bad.number}")
                continue
            missed += 1
            hit_misses += 1
            if not covering:
                reason = "detector missed it"
            elif index.lookup(kind, number) is None:
                reason = "not in the statement index"
            else:
                reason = "detector labelled it differently and the label is not indexed"
            _add(examples["missed"], f"p.{page_index + 1} {surface!r}: {reason}")
        if kind == "equation":
            equation_misses += shortfall - take_resolved - take_wrong + hit_misses

    citation_detections = 0
    citation_links = 0
    for page in pages:
        for match in matches.get(page["page_index"], []):
            if not _inside(cites.get(page["page_index"], []), match.start, match.end):
                continue
            citation_detections += 1
            snippet = page["text"][max(0, match.start - 24) : match.end + 24].replace("\n", " ")
            _add(examples["citation"], f"p.{page['page_index'] + 1} {match.kind} {match.number} in {snippet!r}")
            if index.lookup(match.kind, match.number) is not None:
                citation_links += 1

    false_keys = []
    pdf_verified = []
    rejected_statements = []
    for key, entry in index.entries.items():
        if key in truth.declaration_keys:
            continue
        if entry.kind not in IN_SCOPE and entry.kind not in {"proposition", "corollary", "remark", "example"}:
            continue
        # LaTeXML sometimes drops a numbered statement (a broken counter, or
        # an environment such as {proposition} that it did not expand). The
        # statement is still correct when the PDF prints its heading. An
        # equation or a section has no such heading, and a statement that is
        # in neither place stays a failure.
        if entry.kind in _PDF_HEADING_KINDS:
            heading, mention = _pdf_statement_hits(pages, entry.kind, entry.number)
            if heading is not None:
                pdf_verified.append({
                    "page": entry.page_index + 1,
                    "kind": entry.kind,
                    "number": entry.number,
                    "pdf_page": heading["page_index"] + 1,
                    "pdf_line": heading["line"],
                    "form": heading["form"],
                })
                continue
            rejected_statements.append({
                "page": entry.page_index + 1,
                "kind": entry.kind,
                "number": entry.number,
                "pdf_page": None if mention is None else mention["page_index"] + 1,
                "pdf_line": "" if mention is None else mention["line"],
            })
        false_keys.append(f"p.{entry.page_index + 1} {entry.kind} {entry.number}")
    false_keys.sort()
    pdf_verified.sort(key=lambda item: (item["kind"], _number_sort_key(item["number"]), item["page"]))
    rejected_statements.sort(key=lambda item: (item["kind"], _number_sort_key(item["number"]), item["page"]))
    printed_tags = _printed_equation_tags(truth, prepared, index, profile)
    # The gain is the alignments that left the extraction tally. A classified
    # alignment that did not fit a shortfall stays out of this line.
    printed_tag_aligned = {
        "resolved": applied_resolved,
        "missed": aligned["missed"],
        "wrong_links": applied_wrong,
        "ambiguous": aligned["ambiguous"],
        "unmatched": aligned["unmatched"],
        "examples": aligned["examples"],
    }
    # Same rule as a printed tag: only the alignments that left the extraction
    # tally are the gain. A classified alignment past the shortfall stays out.
    statement_number_aligned = {
        "resolved": statement_applied_resolved,
        "missed": statement_aligned["missed"],
        "wrong_links": statement_applied_wrong,
        "ambiguous": statement_aligned["ambiguous"],
        "unmatched": statement_aligned["unmatched"],
        "examples": statement_aligned["examples"],
    }

    denominator = correct + missed + wrong + extraction_misses
    rate = 1.0 if denominator == 0 else correct / denominator
    questions_ok = questions["ok"] if use_structure else False
    passes = (
        denominator >= PASS_MIN_REFERENCES
        and rate >= PASS_MIN_RESOLUTION
        and wrong == 0
        and citation_detections == 0
        and not false_keys
        and questions_ok
    )
    return {
        "profile": profile,
        "structure": use_structure,
        "passes": passes,
        "resolution_rate": round(rate, 4),
        "correct": correct,
        "missed": missed,
        "wrong_links": wrong,
        "extraction_misses": extraction_misses,
        "denominator": denominator,
        "citation_detections": citation_detections,
        "citation_links": citation_links,
        "false_declarations": false_keys[:12],
        "false_declaration_count": len(false_keys),
        "printed_equation_tags": printed_tags,
        "printed_tag_aligned": printed_tag_aligned,
        "statement_number_aligned": statement_number_aligned,
        "kind_variant_aligned": {
            "resolved": kind_applied_resolved,
            "wrong_links": 0,
            "resolved_refs": kind_resolved_refs,
        },
        "equation_misses": equation_misses,
        "pdf_verified_declarations": pdf_verified,
        "pdf_verified_count": len(pdf_verified),
        "rejected_statement_declarations": rejected_statements,
        "index_size": len(index),
        "index_seconds": round(index_seconds, 3),
        "section_questions": questions,
        "examples": examples,
        "number_search": number_search(index, truth, profile),
        "fail_reasons": _fail_reasons(denominator, rate, wrong, citation_detections, false_keys, questions_ok, use_structure),
    }


def _fail_reasons(denominator, rate, wrong, citations, false_keys, questions_ok, use_structure) -> list[str]:
    reasons = []
    if denominator < PASS_MIN_REFERENCES:
        reasons.append(f"only {denominator} in-scope refs (need {PASS_MIN_REFERENCES})")
    if rate < PASS_MIN_RESOLUTION:
        reasons.append(f"resolution {rate:.1%} is under 90%")
    if wrong:
        reasons.append(f"{wrong} wrong link" if wrong == 1 else f"{wrong} wrong links")
    if citations:
        if citations == 1:
            reasons.append("1 citation span emitted as a local ref")
        else:
            reasons.append(f"{citations} citation spans emitted as local refs")
    if false_keys:
        count = len(false_keys)
        noun = "statement" if count == 1 else "statements"
        verb = "is" if count == 1 else "are"
        heading = "a PDF statement heading" if count == 1 else "PDF statement headings"
        reasons.append(f"{count} indexed {noun} {verb} not in the HTML and {verb} not {heading}")
    if not questions_ok:
        reasons.append(
            "section questions are not implemented"
            if not use_structure
            else "a section question missed its heading page"
        )
    return reasons


def _add(bucket: list, item: str, limit: int = 6) -> None:
    if len(bucket) < limit and item not in bucket:
        bucket.append(item)


def number_search(index: StatementIndex, truth: PaperTruth, profile: str) -> dict:
    lemmas = [item for item in truth.declarations if item.kind == "lemma"]
    theorems = [item for item in truth.declarations if item.kind == "theorem"]
    named = next((item for item in truth.declarations if item.name), None)
    chosen = lemmas[0] if lemmas else (theorems[0] if theorems else None)
    if chosen is None:
        literal = index.statements_cited_in("Lemma 4", profile)
        return {
            "query": "Lemma 4",
            "served": False,
            "reason": "this paper has no lemma or theorem to look up",
            "literal_lemma_4": [f"{item.kind} {item.number}" for item in literal],
        }
    exact = index.statements_cited_in(f"{chosen.kind.title()} {chosen.number}", profile)
    head = chosen.number.split(".")[0]
    shortened = index.statements_cited_in(f"{chosen.kind.title()} {head}", profile)
    literal = index.statements_cited_in("Lemma 4", profile)
    name_query = None
    name_served = False
    if named and named.name:
        name_query = f"the {named.kind} of {named.name}"
        # Source-fallback entries do not store printed names, so the term route
        # has nothing to match. Record that explicitly.
        name_served = any(entry.name and named.name.lower() in entry.name.lower() for entry in index.entries.values())
    return {
        "query": f"{chosen.kind.title()} {chosen.number}",
        "served": any(item.kind == chosen.kind and item.number == chosen.number for item in exact),
        "short_query": None if head == chosen.number else f"{chosen.kind.title()} {head}",
        "short_serves_full_number": any(item.number == chosen.number for item in shortened),
        "literal_lemma_4_served": any(item.kind == "lemma" and item.number == "4" for item in literal),
        "printed_name": None if named is None else {"kind": named.kind, "number": named.number, "name": named.name},
        "name_query_served_from_index": name_served,
        "name_query": name_query,
    }


def model_input_estimate(pages: list[dict], profile: str) -> dict:
    """Characters the model indexer would send. No model is called.

    processPage skips a page unless declarationMatches is non-empty, then
    sends the instructions plus at most 12_000 characters of page text.
    """
    instruction_chars = 3_400
    pages_sent = 0
    characters = 0
    for page in pages:
        text = page["text"]
        if not text.strip() or is_likely_table_of_contents(text):
            continue
        if not all_references(text, profile):
            continue
        from cauchy_logic import declaration_matches

        if not declaration_matches(text, equation_label_x(page, profile), profile):
            continue
        pages_sent += 1
        characters += instruction_chars + min(len(text), 12_000)
    return {
        "pages_that_would_call_the_model": pages_sent,
        "estimated_input_characters": characters,
        "estimated_input_tokens": characters // 4,
        "billed": False,
    }


def attach_structure(structure: Structure | None) -> None:
    score_profile.structure = structure


attach_structure(None)


def make_structure(extracted: dict) -> Structure:
    return Structure(
        outline=extracted["outline"],
        pages=[
            PageSnapshot(
                page["page_index"],
                page["text"],
                page.get("line_bold") or [],
                page.get("line_italic") or [],
            )
            for page in extracted["pages"]
            if page["text"].strip()
        ],
        page_count=extracted["page_count"],
    )
