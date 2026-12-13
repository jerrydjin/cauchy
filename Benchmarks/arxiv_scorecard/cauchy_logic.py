"""Deterministic Cauchy pipeline used by the arXiv scorecard.

This is a line-by-line port of the non-UI rules on the combined reader
branch. Line-start statements and number-first headings follow main.
A dotted equation tag on its own line is a declaration, and the display
after a bare number is only read from the next four lines. A dotted tag
that ends the line is still that equation when the text before it is a
formula fragment: a comma, "0.", or a formula with no equals sign. A
sentence, "cf. (1.2)", and a table cell such as "25 (9.6)" are not. A bare tag at
the end of a prose sentence is not a declaration. A part letter on a dotted
tag, as in "(2.7a)", is that equation. A bare integer printed with two or
more part letters, as in "(7a)" and "(7b)", is that equation; a lone "(1a)"
is not. An appendix tag "(A.1)" or "(B.10)" is that equation. The letter
stays uppercase, so "(a.1)" is not one, and a bare "(A)" is not one either.
A parenthesized number printed after a statement word, as in
"Theorem (3.2)", is that statement. A PDF font prints the letters "fi"
inside "Definition" and "Figure" as one character, ﬁ. The keyword
patterns accept that spelling, and the captured word is folded back
to ASCII before it is looked up.

- main: Cauchy/Services/ReferenceParsing.swift, ReferenceDetector.swift,
  LLMReferenceIndexBuilder.declarationMatches, source-fallback indexing.
  Main drops a local hit that sits inside a bracket or author–year citation
  ([12], [IK99, Lemma 1.15], (Smith 2019), Smith et al. [2019]).
  A page whose first line is "Contents" is still a contents page for
  section questions. When that page also prints two full sentences, the
  statement index keeps the theorem or equation under the list.
  Main also reads the period-marked abbreviations Thm. Lem. Prop. Cor. and
  Def., including a list such as "Lem. 2, 3, and 4" and "Lem. (4)". The
  period is required: "Thm 3.2" and "lem (11)" stay unresolved, so a
  parenthesized equation is not read as a statement.   A lowercase full
  word is the noun: "the definition (3.2)" is equation 3.2, while
  "Definition (2.5)" keeps the capital and stays a definition. Hover still
  allows the period to be omitted.
  A printed statement whose own kind is not indexed opens the single
  indexed statement with that number. Equation and figure numbers are
  not that fallback, so "Definition (1.2)" does not open equation 1.2.
  A candidate that continues the previous line is not indexed. "step 2 of"
  then "Lemma 7. Since..." is a wrapped mention. "B" then "(2)" then "n+1"
  is a superscript, and "(1)" between a one-digit row and a control-character
  fence is a matrix cell. A heading after a blank line, and a tag whose next
  line is a formula, stay. A statement label that is the last line of a
  page keeps the statement that starts the next page, after a running
  header and a page number. The next page is not that statement when it
  opens a new section or statement, and a wrapped mention whose previous
  line does not end a sentence stays unindexed.
  A parenthesized number is an equation label when the rest of its line is
  empty or is a display formula. A sentence that continues past the number,
  as in "(2.52) respectively …", is a citation. A bare integer between two
  integer lines, as in "1" then "(12)" then "12", is a column cell. A tag
  that ends a formula line, and "(14)" under a one-digit limit followed by
  a sentence, stay.
- cursor/reference-hover-detection-0cb7: abbreviated, plural, and
  numeric bibliography-qualified references
- cursor/jerry-60-ask-highlight-da7d: AskStructureLocator

PDFKit is not available on Linux. Callers supply page text (PyMuPDF's
content stream is the stand-in for PDFPage.string) and optional equation
label x-fractions (stand-in for PDFKit selection bounds).
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field


REFERENCE_NUMBER = r"(?:\d+(?:\.\d+)*|[A-Z](?:\.\d+)+)"


def fold_ligatures(pattern: str) -> str:
    """Let a keyword match the Latin ligatures a PDF font uses for those letters.

    ﬁ is one character, so a pattern written as "definition" does not match
    "Deﬁnition". The replacement is non-capturing, so existing group numbers
    stay put. Longer ligatures are tried first.
    """
    pairs = (
        ("ffi", "(?:ffi|\ufb03)"),
        ("ffl", "(?:ffl|\ufb04)"),
        ("ff", "(?:ff|\ufb00)"),
        ("fi", "(?:fi|\ufb01)"),
        ("fl", "(?:fl|\ufb02)"),
    )
    pieces: list[str] = []
    index = 0
    while index < len(pattern):
        for letters, replacement in pairs:
            if pattern.startswith(letters, index):
                pieces.append(replacement)
                index += len(letters)
                break
        else:
            pieces.append(pattern[index])
            index += 1
    return "".join(pieces)


def ascii_ligatures(text: str) -> str:
    """The inverse of fold_ligatures, for a word the pattern already captured."""
    return (
        text.replace("\ufb03", "ffi")
        .replace("\ufb04", "ffl")
        .replace("\ufb00", "ff")
        .replace("\ufb01", "fi")
        .replace("\ufb02", "fl")
    )


SINGULAR_MAIN = fold_ligatures(
    r"theorem|lemma|proposition|corollary|definition|exercise|example|remark|proof|"
    r"thm\.|lem\.|prop\.|cor\.|def\."
)
SINGULAR_HOVER = fold_ligatures(
    "theorem|thm\\.?|lemma|lem\\.?|proposition|prop\\.?|corollary|cor\\.?|"
    "definition|def\\.?|exercise|example|remark|proof"
)
PLURAL_MAIN = fold_ligatures(
    r"theorems|lemmas|propositions|corollaries|definitions|exercises|examples|remarks|proofs|"
    r"thm\.|lem\.|prop\.|cor\.|def\."
)
PLURAL_HOVER = fold_ligatures(
    "theorems|lemmas|propositions|corollaries|definitions|exercises|examples|remarks|proofs"
)
# A singular word names every number only when a second one follows.
# "Theorem 6 and 7" is both theorems. "Theorem 6 and the bound" stays 6.
# Abbreviations stay on the plural pattern, which already accepts one number.
SINGULAR_LIST = fold_ligatures(
    r"theorem|lemma|proposition|corollary|definition|exercise|example|remark|proof"
)
# Group 2 is a subequation part letter, as in "(2.7a)" or "(7a)". A dotted
# number keeps the letter. A bare integer keeps it only when another part
# letter of that integer is printed, so "(7a)" and "(7b)" are equation 7
# and a lone "(1a)" is not. "(A.1)" and "(B.10)" are appendix equations.
# The letter is uppercase only, so "(a.1)" and a bare "(A)" are not.
EQUATION = (
    r"(?i:(?:\bby\b|\bsee\b|\bfrom\b|\beq(?:uation)?\.?\s*))?"
    r"\(\s*([A-Z](?:\.\d+)+|\d+(?:\.\d+)*)(?i:([a-z]))?\s*\)"
)
# "Equation 3.4" and "the equation 5.1" name the tag without parentheses.
# "Equations 3" does not. A number glued to a bracket, as in the Painlevé
# name "equation 2[...]", is not a reference. The letter in "(A.1)" stays
# uppercase. The declaration filter ignores a match with no parenthesis.
EQUATION_WORD = r"(?i:\bequation\s+)([A-Z](?:\.\d+)+|\d+(?:\.\d+)*)\b(?!\[)"


def equation_word_surface(number: str) -> str:
    """Printed "equation N" for this number. Same rule as EQUATION_WORD."""
    return rf"(?i:\bequation\s+){re.escape(number)}(?!\.\d)(?!\d)\b(?!\[)"
# The closing parenthesis must not continue a factor, as in "(2a)1/q".
_BARE_PART = re.compile(r"\(\s*(\d+)([a-z])\s*\)(?!\w)")
FIGURE = fold_ligatures(r"(?i)\bfig(?:ure)?\.?\s*(\d+(?:\.\d+)*)(?:[a-z](?:,[a-z])?)?\b")
PAIRED_FIGURES = fold_ligatures(
    r"(?i)\b(?:figures|figs\.)\s*((\d+(?:\.\d+)*)(?:[a-z](?:,[a-z])?)?)\s*(?:and|&|,)\s*"
    r"((\d+(?:\.\d+)*)(?:[a-z](?:,[a-z])?)?)\b"
)
BIBLIOGRAPHY_QUALIFIER = re.compile(
    r"\s*(?:see\s+)?\d+(?:\s*[-–—]\s*\d+)?(?:\s*,\s*\d+(?:\s*[-–—]\s*\d+)?)*\s*,\s*"
)
BIBLIOGRAPHY_KEY = r"(?:\d+|[A-Z][A-Za-z]*(?:\+[A-Za-z]*)?\d{2,4}[a-z]?)"
# A citation bracket may be split by the text layer: "[17,\nTheorem 3.31(c)]".
BRACKET_CITATION_BODY = re.compile(r"\[([^\[\]]{1,180})\]")
AUTHOR_YEAR_PARENTHETICAL = re.compile(
    r"\(([A-Z][A-Za-z'’\-]+)(?:\s+et\s+al\.?)?\s+((?:19|20)\d{2})\)"
)
AUTHOR_YEAR_BRACKET = re.compile(
    r"([A-Z][A-Za-z'’\-]+)(?:\s+et\s+al\.?)?\s*\[((?:19|20)\d{2})\]"
)
BRACKET_KEY = re.compile(
    rf"^(?:see\s+)?({BIBLIOGRAPHY_KEY})(?:\s*[-–—]\s*\d+)?(?:\s*,\s*(.+))?$"
)
# "Theorem (3.2)" prints the statement number in parentheses. The equation
# pattern would otherwise read the parentheses as equation 3.2.
_STATEMENT_BEFORE_PAREN = re.compile(
    rf"(?i)\b({SINGULAR_MAIN})\s*$"
)

KIND_FROM_KEYWORD = {
    "theorem": "theorem",
    "theorems": "theorem",
    "thm": "theorem",
    "lemma": "lemma",
    "lemmas": "lemma",
    "lem": "lemma",
    "proposition": "proposition",
    "propositions": "proposition",
    "prop": "proposition",
    "corollary": "corollary",
    "corollaries": "corollary",
    "cor": "corollary",
    "definition": "definition",
    "definitions": "definition",
    "def": "definition",
    "exercise": "exercise",
    "exercises": "exercise",
    "example": "example",
    "examples": "example",
    "remark": "remark",
    "remarks": "remark",
    "proof": "proof",
    "proofs": "proof",
}


_MAIN_PLURAL = {
    "theorems": "theorem",
    "lemmas": "lemma",
    "propositions": "proposition",
    "corollaries": "corollary",
    "definitions": "definition",
    "exercises": "exercise",
    "examples": "example",
    "remarks": "remark",
    "proofs": "proof",
}


def part_letter_bases(text: str) -> set[str]:
    """Bare integers that are printed with at least two part letters.

    "(7a)" and "(7b)" are parts of equation 7. A lone "(1a)" is a label, not
    an equation, and "(2.7a)" is handled by the dotted-number rule instead.
    """
    found: dict[str, set[str]] = {}
    for number, letter in _BARE_PART.findall(text):
        found.setdefault(number, set()).add(letter)
    return {number for number, letters in found.items() if len(letters) >= 2}


def kind_for_keyword(keyword: str, profile: str) -> str | None:
    normalized = ascii_ligatures(keyword.lower()).strip(".")
    if profile == "main":
        if normalized in {
            "theorem", "lemma", "proposition", "corollary", "definition",
            "exercise", "example", "remark", "proof",
        }:
            return normalized
        abbreviated = {
            "thm": "theorem",
            "lem": "lemma",
            "prop": "proposition",
            "cor": "corollary",
            "def": "definition",
        }.get(normalized)
        if abbreviated:
            return abbreviated
        return _MAIN_PLURAL.get(normalized)
    return KIND_FROM_KEYWORD.get(normalized)


@dataclass(frozen=True)
class Match:
    kind: str
    number: str
    start: int
    end: int
    text: str

    @property
    def key(self) -> tuple[str, str]:
        return (self.kind, self.number)


@dataclass
class Detection:
    local: list[Match] = field(default_factory=list)
    bibliography_spans: list[tuple[int, int]] = field(default_factory=list)


def _compile(profile: str) -> dict[str, re.Pattern[str]]:
    singular = SINGULAR_MAIN if profile == "main" else SINGULAR_HOVER
    patterns = {
        "named": re.compile(rf"(?i)\b({singular})\s*({REFERENCE_NUMBER})"),
        "equation": re.compile(EQUATION),
        "figure": re.compile(FIGURE),
        "paired": re.compile(PAIRED_FIGURES),
    }
    plural = PLURAL_MAIN if profile == "main" else PLURAL_HOVER
    # Main accepts one number ("Lemmas 4.6") or a list, including a
    # period-marked abbreviation ("Lem. 2, 3, and 4"). Hover's list still
    # requires two or more, and hover also accepts the period to be omitted.
    repeat = "*" if profile == "main" else "+"
    patterns["list"] = re.compile(
        rf"(?i)\b({plural})\s*({REFERENCE_NUMBER}(?:\s*(?:,|and|&|–|—|-)\s*(?:and\s+)?{REFERENCE_NUMBER}){repeat})"
    )
    if profile == "main":
        patterns["singular_list"] = re.compile(
            rf"(?i)\b({SINGULAR_LIST})\s*({REFERENCE_NUMBER}(?:\s*(?:,|and|&|–|—|-)\s*(?:and\s+)?{REFERENCE_NUMBER})+)"
        )
    patterns["number"] = re.compile(REFERENCE_NUMBER)
    return patterns


_PATTERNS = {
    "main": _compile("main"),
    "hover": _compile("hover"),
}


def _singular_continuation_ok(text: str, previous_end: int | None, start: int, number: str) -> bool:
    """A later number in "Theorem 6 and 7" is part of the list.

    A comma may break before a dotted number ("Theorem 3.1,\\n3.4").
    "and" may break before a bare integer ("Theorem 3 and\\n9").
    A comma, a line break, and a bare integer are a wrapped numerator
    ("Proposition 10,\\n1" above "1 + i"), not the next statement.
    """
    if previous_end is None:
        return True
    gap = text[previous_end:start]
    if "\n" not in gap or "." in number:
        return True
    return re.search(r"(?i)\b(?:and|&)\s*$", gap) is not None


def _overlaps(start: int, end: int, spans: list[tuple[int, int]]) -> bool:
    return any(not (end <= span_start or span_end <= start) for span_start, span_end in spans)


def _external_citation_spans(text: str) -> list[tuple[int, int]]:
    """Spans ReferenceDetector treats as another paper's citation.

    An interval such as "[0, 1]" is not one: the text after the key has to
    contain a letter before the bracket is a qualified citation.
    """
    spans: list[tuple[int, int]] = []
    for found in AUTHOR_YEAR_PARENTHETICAL.finditer(text):
        spans.append((found.start(), found.end()))
    for found in AUTHOR_YEAR_BRACKET.finditer(text):
        if _overlaps(found.start(), found.end(), spans):
            continue
        spans.append((found.start(), found.end()))
    for found in BRACKET_CITATION_BODY.finditer(text):
        if _overlaps(found.start(), found.end(), spans):
            continue
        body = re.sub(r"\s+", " ", found.group(1)).strip()
        match = BRACKET_KEY.fullmatch(body)
        if match is None:
            continue
        qualifier = match.group(2)
        if qualifier is not None:
            # "[0, 1]" is an interval. "[3, (1.3)]" and "[12, Theorem 3.2]" are citations.
            if not any(character.isalpha() for character in qualifier) and "(" not in qualifier:
                continue
        else:
            key = match.group(1)
            # "[2019]" is a year citation. It still owns the bracket, so a
            # local statement is not read out of it.
            if len(key) == 4 and (key.startswith("19") or key.startswith("20")):
                pass
        spans.append((found.start(), found.end()))
    return spans


def _bibliography_span(text: str, start: int, end: int) -> tuple[int, int] | None:
    open_idx = text.rfind("[", 0, start)
    if open_idx < 0:
        return None
    qualifier = text[open_idx + 1 : start]
    if "]" in qualifier:
        return None
    if BIBLIOGRAPHY_QUALIFIER.match(qualifier) is None:
        return None
    close_idx = text.find("]", end)
    if close_idx < 0 or "[" in text[end:close_idx]:
        return None
    return (open_idx, close_idx + 1)


def detection(text: str, profile: str = "main") -> Detection:
    patterns = _PATTERNS[profile]
    raw: list[Match] = []

    for found in patterns["named"].finditer(text):
        kind = kind_for_keyword(found.group(1), profile)
        if kind is None:
            continue
        raw.append(Match(kind, found.group(2), found.start(), found.end(), found.group(0)))

    for list_key in ("list", "singular_list"):
        pattern = patterns.get(list_key)
        if pattern is None:
            continue
        for found in pattern.finditer(text):
            kind = kind_for_keyword(found.group(1), profile)
            if kind is None:
                continue
            list_text = found.group(2)
            list_start = found.start(2)
            previous_end = None
            for number in patterns["number"].finditer(list_text):
                abs_start = list_start + number.start()
                abs_end = list_start + number.end()
                # "Proposition 10,\n1" then a formula is a wrapped numerator.
                # "Theorem 3.1,\n3.4" and "Theorem 3 and\n9" are still lists.
                if list_key == "singular_list" and not _singular_continuation_ok(
                    text, previous_end, abs_start, number.group(0)
                ):
                    break
                previous_end = abs_end
                span_start = found.start() if number.start() == 0 else abs_start
                raw.append(Match(kind, number.group(0), span_start, abs_end, text[span_start:abs_end]))

    bare_parts = part_letter_bases(text)
    for found in patterns["equation"].finditer(text):
        number = found.group(1)
        # "(2.7a)" is equation 2.7. "(7a)" is equation 7 when "(7b)" is
        # printed too. A lone "(1a)" is not an equation number.
        if found.group(2) and "." not in number and number not in bare_parts:
            continue
        if found.group(0).lstrip().startswith("("):
            named = _STATEMENT_BEFORE_PAREN.search(text[: found.start()])
            # "the definition (3.2)" is the equation. "Definition (2.5)" and
            # "Lem. (4)" are the statement. A lowercase full word is the noun.
            if named is not None and ("." in named.group(1) or named.group(1)[:1].isupper()):
                kind = kind_for_keyword(named.group(1), profile)
                if kind is not None:
                    start = named.start()
                    raw.append(Match(kind, number, start, found.end(), text[start : found.end()]))
                    continue
        raw.append(Match("equation", number, found.start(), found.end(), found.group(0)))

    # "Equation 3.4" and "the equation 5.1" name the tag without parentheses.
    # "Equations 3" does not, and neither does "equation 2[...]". The
    # declaration filter ignores a match with no parenthesis, so this stays
    # a reference.
    for found in re.finditer(EQUATION_WORD, text):
        raw.append(Match("equation", found.group(1), found.start(), found.end(), found.group(0)))

    for found in patterns["figure"].finditer(text):
        raw.append(Match("figure", found.group(1), found.start(), found.end(), found.group(0)))

    for found in patterns["paired"].finditer(text):
        raw.append(Match("figure", found.group(2), found.start(), found.end(1), text[found.start() : found.end(1)]))
        raw.append(Match("figure", found.group(4), found.start(3), found.end(3), text[found.start(3) : found.end(3)]))

    if profile == "main":
        spans = _external_citation_spans(text)
        local = [
            match for match in raw
            if not any(start <= match.start and match.end <= end for start, end in spans)
        ]
        local.sort(key=lambda item: (item.start, item.end))
        return Detection(local=local, bibliography_spans=spans)

    local: list[Match] = []
    spans: list[tuple[int, int]] = []
    for match in raw:
        span = _bibliography_span(text, match.start, match.end)
        if span is None:
            local.append(match)
        else:
            spans.append(span)
    local.sort(key=lambda item: (item.start, item.end))
    return Detection(local=local, bibliography_spans=spans)


def all_references(text: str, profile: str = "main") -> list[Match]:
    return detection(text, profile).local


def first_reference(text: str, profile: str = "main") -> Match | None:
    found = all_references(text, profile)
    return found[0] if found else None


def _distance(cursor: int, match: Match) -> int:
    if cursor < match.start:
        return match.start - cursor
    if cursor >= match.end:
        return cursor - match.end
    return 0


def best_reference(text: str, cursor_offset: int, profile: str = "main") -> Match | None:
    found = detection(text, profile)
    if not found.local and not found.bibliography_spans:
        return None
    cursor = max(0, min(cursor_offset, len(text)))
    if any(start <= cursor < end for start, end in found.bibliography_spans):
        return None
    containing = [match for match in found.local if match.start <= cursor < match.end]
    if containing:
        return containing[0]
    if not found.local:
        return None
    return min(found.local, key=lambda match: _distance(cursor, match))


def _page_lines(page_text: str) -> list[str]:
    return [line.strip() for line in page_text.split("\n") if line.strip()]


def is_likely_table_of_contents(page_text: str) -> bool:
    lines = _page_lines(page_text)
    if len(lines) < 5:
        return False
    header_words = {"contents", "table of contents", "index"}
    if any(line.lower() in header_words for line in lines[:3]):
        return True
    dot_leaders = re.compile(r"(\.\s*){3,}\d+$")
    numbered = re.compile(r"^\d+(\.\d+)*\.?\s+\D.*\s\d{1,3}$")
    toc_like = sum(1 for line in lines if dot_leaders.search(line) or numbered.search(line))
    return toc_like >= 8 or toc_like / len(lines) >= 0.4


def should_index_statements(page_text: str) -> bool:
    """A contents list is not indexed. The article under a short list is.

    Section finding still treats the page as contents, so a heading in the
    list does not answer "what is section N about". The statement index does
    not: the theorem printed under the list is the paper's theorem.
    """
    if not is_likely_table_of_contents(page_text):
        return True
    lines = _page_lines(page_text)
    header_words = {"contents", "table of contents", "index"}
    if not any(line.lower() in header_words for line in lines[:3]):
        return False
    prose = sum(1 for line in lines if len(line.split()) >= 12)
    return prose >= 2


# "<" and ">" are the same relations as "≤" and "≥". A text layer that
# prints the strict form still marks a display equation.
_MATH_SIGNALS = ["=", "<", ">", "≤", "≥", "≠", "≈", "∈", "∉", "⊂", "⊆", "→", "⇒", "∑", "∂", "√", "∞", "∫"]
_DISPLAY_OPERATORS = ["=", "<", ">", "≤", "≥", "≠", "≈", "⇒", "∑", "∫"]
_LABEL_MATH = ["=", "<", ">", "≤", "≥", "≠", "≈", "⇒", "∑", "∫"]
_CITATION_WORDS = ["by", "see", "using", "from", "equation", "eq."]


def _number_extends(number: str, query: str) -> bool:
    """`2` matches `2` and `2.1`, and does not match `20` or `12`."""
    return number == query or number.startswith(query + ".")


def _number_sort_key(number: str) -> list[int | str]:
    return [int(part) if part.isdigit() else part for part in re.split(r"(\d+)", number)]


def _printed_statement_name(text: str, match: Match) -> str | None:
    """Parenthetical printed on the declaration, as in "Lemma 2.4 (Zorn)"."""
    found = re.match(r"\s*\(([^)\n]{2,80})\)", text[match.end : match.end + 120])
    if found is None:
        return None
    name = found.group(1).strip()
    if not name or name[0].isdigit() or not any(character.isalpha() for character in name):
        return None
    if name.lower() not in text.lower():
        return None
    return name


def _offset(text: str, index: int, delta: int) -> int:
    return max(0, min(len(text), index + delta))


def declaration_matches(
    source_text: str,
    equation_label_x: dict[int, float] | None = None,
    profile: str = "main",
) -> list[Match]:
    positions = equation_label_x or {}
    accepted: list[Match] = []
    for match in all_references(source_text, profile):
        after_end = _offset(source_text, match.end, 180)
        before_start = _offset(source_text, match.start, -180)
        after = source_text[match.end : after_end]
        before = source_text[before_start : match.start]
        newline = before.rfind("\n")
        line_start = newline + 1 if newline >= 0 else 0
        prefix = before[line_start:].strip()

        if match.kind == "figure":
            if prefix or not match.text or not match.text[-1].isnumeric():
                continue
            line_end = after.find("\n")
            remainder = after if line_end < 0 else after[:line_end]
            remainder = remainder.strip()
            if not remainder or remainder[0] not in "|:.–—":
                continue
            title = remainder[1:].strip()
            if len(title) >= 8 and any(char.isalpha() for char in title):
                accepted.append(match)
            continue

        if match.kind != "equation":
            if prefix:
                continue
            # Line-start statements, including a capitalised statement on this
            # line or the next one. Dot leaders ("Theorem 1.1 .... 12") are a
            # contents entry. This is isLineStartStatement on main.
            if _is_line_start_statement(after):
                accepted.append(match)
            continue

        # "Equation 4" is a reference to a tag, not the tag. The parenthesis
        # is what a reader sees printed at the margin.
        if "(" not in match.text:
            continue
        line_end = after.find("\n")
        suffix = (after if line_end < 0 else after[:line_end]).strip()
        label_x = positions.get(match.start)
        lower_prefix = prefix.lower()
        if any(lower_prefix.endswith(word) for word in _CITATION_WORDS):
            continue
        if match.start > 0 and not source_text[match.start - 1].isspace():
            continue
        # A bare integer with text to its right is an enumerated proof item,
        # including at the left of the text block. A dotted label such as
        # (1.10), a right-margin label, and a number on its own line stay.
        if match.number.isdigit() and suffix and (label_x is None or label_x < 0.78):
            continue
        # A label is the formula's number. The rest of its line is empty or
        # is that formula. A sentence that continues past the number, and a
        # bare integer between two integer lines, is not a label.
        if _equation_number_is_not_a_label(source_text, match, prefix, suffix):
            # "(5.2) Φ(1)" is the tag; the relation is on the next line.
            # "(2.52) respectively …" and "(H.2) Let f" are prose.
            if (
                "." in match.number
                and not prefix
                and suffix
                and re.search(r"[A-Za-z]{3,}", suffix) is None
                and _following_line_is_display(source_text[match.end :])
            ):
                accepted.append(match)
                continue
            continue
        # ", (2.18)", "0. (5.9)", and a formula with no "=" still end in the
        # tag. A sentence and a table cell do not.
        if "." in match.number and not suffix and _prefix_is_formula_fragment(prefix):
            accepted.append(match)
            continue
        # A bare tag uses that fragment test when a period closes the formula
        # ("f(x) + g(x). (4)"). The period alone is not enough: "1. (2)" is a
        # note, and "(2025)" after a title is a year. The scorecard port uses
        # the same test.
        if (
            match.number.isdigit()
            and not re.fullmatch(r"(?:19|20)\d{2}", match.number)
            and not suffix
            and prefix.endswith(".")
            and _prefix_is_formula_fragment(prefix)
            and re.search(r"[^A-Za-z0-9\s.,;:]", prefix)
        ):
            accepted.append(match)
            continue

        if not prefix and not suffix:
            nearby = before[-180:] + after[:180]
        else:
            nearby = prefix + suffix
        # A bare "(1)" at the right margin of a prose sentence is a cross
        # reference that happened to wrap there. A tag after a short formula
        # ("A = B + C (4)") still is.
        bare = match.number.isdigit()
        if label_x is not None and label_x >= 0.78 and any(op in nearby for op in _DISPLAY_OPERATORS):
            # An own-line tag has an empty prefix; its formula sits on a
            # neighbour line. A nonempty prefix has to be that formula, not
            # the sentence that cites the number.
            if not bare or not prefix or _prefix_is_display_tag(prefix):
                accepted.append(match)
                continue
        if not prefix and suffix and any(op in suffix for op in _MATH_SIGNALS):
            accepted.append(match)
            continue
        if not suffix:
            recent = prefix[-80:]
            if len(prefix.split()) <= 10 and any(op in recent for op in _LABEL_MATH):
                # "λ = 1 ⇒ (1) and (2)" is a list of references. "x = y + z (7)" is a tag.
                if not bare or _prefix_is_display_tag(prefix):
                    accepted.append(match)
                    continue

        matched_text = match.text.strip()
        full_line_start = source_text.rfind("\n", 0, match.start)
        full_line_start = 0 if full_line_start < 0 else full_line_start + 1
        full_line_end = source_text.find("\n", match.end)
        if full_line_end < 0:
            full_line_end = len(source_text)
        full_line = source_text[full_line_start:full_line_end].strip()
        if full_line != matched_text:
            continue
        # A dotted tag alone on a line is the equation number. Enumerated
        # items are bare integers, and a math font often extracts no "=".
        if "." in match.number:
            accepted.append(match)
            continue
        # "(7a)" alone on a line is equation 7 when another part letter is
        # printed. The detector only emits that tag in that case, so a lone
        # "(1a)" never reaches here. A math font may extract no "=".
        if re.fullmatch(r"\(\s*\d+[a-z]\s*\)", matched_text):
            accepted.append(match)
            continue
        # A bare number alone on a line is still not an equation when the
        # text layer split a subscript ("E[R" / "(1)" / "x") or wrapped a
        # list item ("I." / "(2)" / "R√"). A formula on the next line stays.
        if _bare_own_line_is_fragment(source_text, match, label_x):
            continue
        display_start = _offset(source_text, match.start, -600)
        preceding = source_text[display_start : match.start]
        if any(op in preceding for op in _MATH_SIGNALS):
            accepted.append(match)
            continue
        # The formula can sit on the line after the number. A sentence that
        # merely contains "=" is not a display.
        if _following_line_is_display(source_text[match.end :]):
            accepted.append(match)
    accepted.extend(_number_first_declarations(source_text))
    accepted.sort(key=lambda item: (item.start, item.end))
    return accepted


def _is_line_start_statement(after: str) -> bool:
    """Port of LLMReferenceIndexSupport.isLineStartStatement."""
    line_end = after.find("\n")
    rest = (after if line_end < 0 else after[:line_end]).strip()
    if not rest:
        remainder = "" if line_end < 0 else after[line_end + 1 :]
        following = next((line.strip() for line in remainder.split("\n") if line.strip()), "")
        return bool(following) and not following[0].islower()
    first = rest[0]
    if first in ",;":
        return False
    if first == ".":
        return not (len(rest) > 1 and rest[1] == ".")
    if first in ":(":
        return True
    return first.isupper()


def _number_first_declarations(source_text: str) -> list[Match]:
    """"6.1 Definition." uses the same line-start test as "Definition 6.1."."""
    pattern = re.compile(fold_ligatures(
        r"(?im)^[ \t]*(\d+(?:\.\d+)+)\.?\s+"
        r"(theorem|lemma|proposition|corollary|definition|exercise|example|remark|proof)\b"
    ))
    found: list[Match] = []
    for match in pattern.finditer(source_text):
        kind = kind_for_keyword(match.group(2), "main")
        if kind is None or not _is_line_start_statement(source_text[match.end() :]):
            continue
        found.append(Match(kind, match.group(1), match.start(), match.end(), match.group(0)))
    return found


def _prefix_is_formula_fragment(prefix: str) -> bool:
    """Text before a dotted tag that ends the line is a formula, not prose.

    ", (2.18)" keeps the comma the text layer left in front of the tag.
    "0. (5.9)" and "f(x) - g(y). (3.8)" are the same shape when the formula
    has no equals sign. "25 (9.6)" is a table cell, "27 (10.3) 26 (11.2)"
    is a table row, and "cf. (1.2)" or "we conclude from (4.9)" is a citation.
    """
    trimmed = prefix.strip()
    if re.fullmatch(r"\d+", trimmed):
        return False
    if re.search(r"\b[a-z]{3,}\b", trimmed):
        return False
    if re.search(r"\(\s*\d", trimmed):
        return False
    if re.search(r"[A-Za-z]", trimmed) and not re.search(r"[^A-Za-z0-9\s.,;:]", trimmed):
        return False
    return True


def _prefix_is_display_tag(prefix: str) -> bool:
    """The text before a bare tag is a short formula, not a sentence."""
    trimmed = prefix.rstrip()
    if trimmed.endswith((",", ";")):
        return False
    if re.search(r"(?i)(?:^|\s)(?:and|or)$", trimmed):
        return False
    if not any(op in prefix for op in _DISPLAY_OPERATORS):
        return False
    return len(re.findall(r"[A-Za-z]{3,}", prefix)) <= 2


def _nonempty_line_before(text: str, start: int) -> str:
    for line in reversed(text[:start].split("\n")):
        stripped = line.strip()
        if stripped:
            return stripped
    return ""


def _nonempty_line_after(text: str, end: int) -> str:
    for line in text[end:].split("\n")[1:5]:
        stripped = line.strip()
        if stripped:
            return stripped
    return ""


def _bare_own_line_is_fragment(text: str, match: Match, label_x: float | None) -> bool:
    """Bare own-line number that is a split subscript or a wrapped list item.

    The formula on the next line is what makes "(1)" an equation. A subscript
    broken as "E[R" / "(1)" / "x (Zd)", "(0)" under a one-digit line, or a
    left-margin "(2)" whose next line is a symbol fragment, is not a tag.
    """
    if _following_line_is_display(text[match.end :]):
        return False
    previous = _nonempty_line_before(text, match.start)
    following = _nonempty_line_after(text, match.end)
    if previous and previous[-1].isalpha() and following:
        runs = re.findall(r"[A-Za-z]+", previous)
        # The next token is an index letter, not a word ("x (Zd)", "n+1", "i ,").
        if runs and len(runs[-1]) == 1 and re.match(r"[a-zℓ](?![A-Za-z])", following):
            return True
    # "(0)" under a one-digit line is the other half of a subscript, as in
    # "λ" / "0" / "(0)". A tag such as "(14)" can sit under the same shape
    # when an integral limit extracts as its own line, so only zero is rejected.
    if match.number == "0" and re.fullmatch(r"\d", previous):
        return True
    if (
        label_x is not None
        and label_x < 0.4
        and previous.endswith((".", "?", "!"))
        and following
        and following[0] not in "([{"
        and not re.match(r"[A-Z][A-Za-z]", following)
        and not any(op in following for op in _DISPLAY_OPERATORS)
    ):
        return True
    return False


def _is_display_formula(line: str) -> bool:
    """A short formula: a relation and at most two words."""
    if not line or not any(op in line for op in _DISPLAY_OPERATORS):
        return False
    return len(re.findall(r"[A-Za-z]{3,}", line)) <= 2


def _substantive_remainder(suffix: str) -> str:
    """Leading punctuation is the tag's period, not more text on the line."""
    rest = suffix.strip()
    while rest and rest[0] in ".,;:":
        rest = rest[1:].strip()
    return rest


def _equation_number_is_not_a_label(text: str, match: Match, prefix: str, suffix: str) -> bool:
    """The parenthesized number is not an equation label.

    A label has a display formula on its line, or the line is only the
    number. "(2.52) respectively …" has no formula, so it is a citation.
    "A = B + C (4) for the constant term" keeps the formula in front of the
    number. A bare integer between two integer lines, as in "1" / "(12)" /
    "12", is a column cell. A tag under a one-digit limit whose next line is
    a sentence stays.
    """
    remainder = _substantive_remainder(suffix)
    # "(2.52) respectively …" has no formula on the line. "A = B + C (4)
    # for the constant term" keeps the formula in front of the number.
    if remainder and not _is_display_formula(remainder) and not _is_display_formula(prefix):
        return True
    if not match.number.isdigit() or prefix or remainder:
        return False
    previous = _nonempty_line_before(text, match.start)
    following = _nonempty_line_after(text, match.end)
    return bool(re.fullmatch(r"\d+", previous) and re.fullmatch(r"\d+", following))


def _following_line_is_display(rest: str) -> bool:
    """The lines after an own-line tag are the formula.

    The relation may be the next line. A split integral puts glyphs and a
    norm first ("Z", "R", "H(t)") and the relation a line or two later. A
    sentence, a comma, or another parenthesized number stops the scan:
    those are prose or a superscript. Only the next four lines belong to
    this tag.
    """
    lines = rest.split("\n")[1:5]
    for line in lines:
        stripped = line.strip()
        if not stripped:
            continue
        if _is_display_formula(stripped):
            return True
        if (
            re.search(r"[A-Za-z]{3,}", stripped)
            or len(stripped) > 40
            or "," in stripped
            or re.search(r"\(\s*\d", stripped)
        ):
            return False
    return False


def _fallback_body(source_text: str, match: Match, declarations: list[Match]) -> str | None:
    hard_end = _offset(source_text, match.end, 1600)
    end = hard_end
    for later in declarations:
        if later.kind == "equation":
            continue
        if match.end <= later.start < end:
            end = later.start
            break
    section = re.search(r"(?m)^[ \t]*\d+(?:\.\d+)+\.?[ \t]+[A-Z][^\n]*$", source_text[match.end : end])
    if section:
        end = match.end + section.start()
    window = source_text[match.end : end]
    for marker in ("Proof.", "\nRemark."):
        found = window.lower().find(marker.lower())
        if found >= 0:
            end = match.end + found
            window = source_text[match.end : end]
    body = window.strip()
    if body.startswith(".") or body.startswith(":"):
        body = body[1:].strip()
    return body or None


_NEW_UNIT_LABEL = re.compile(
    r"(?i)^(?:theorem|lemma|proposition|corollary|definition|remark|example|exercise|proof)\s+\d"
)
_NEW_UNIT_SECTION = re.compile(r"^(\d+(?:\.\d+){0,2})\.?\s+[A-Z]")


def _opens_new_unit(line: str) -> bool:
    """A section heading or a new statement label, not this statement's text."""
    stripped = line.strip()
    if _NEW_UNIT_LABEL.match(stripped):
        return True
    section = _NEW_UNIT_SECTION.match(stripped)
    if not section:
        return False
    parts = [part for part in section.group(1).split(".") if part]
    return bool(parts) and all(part.isdigit() and 1 <= int(part) <= 40 for part in parts)


def _running_header(line: str) -> bool:
    letters = [character for character in line if character.isalpha()]
    return len(letters) >= 8 and len(line) <= 90 and all(character.isupper() for character in letters)


def _is_last_nonempty_line(text: str, match: Match) -> bool:
    line_end = text.find("\n", match.end)
    if line_end < 0:
        return True
    return text[line_end + 1 :].strip() == ""


def _previous_line_ends_sentence(text: str, match: Match) -> bool:
    previous = _adjacent_line(text, match.start, after=False)
    if not previous:
        return True
    return previous.endswith((".", "?", "!"))


def _clipped_continuation(chunk: str) -> str | None:
    """The same end boundary as `_fallback_body`, on the next page's text."""
    end = min(len(chunk), 1600)
    window = chunk[:end]
    cuts = [
        later.start
        for later in declaration_matches(window)
        if later.kind not in {"equation", "figure"} and later.start > 0
    ]
    if cuts:
        end = min(cuts)
        window = chunk[:end]
    section = re.search(r"(?m)^[ \t]*\d+(?:\.\d+)+\.?[ \t]+[A-Z][^\n]*$", window)
    if section:
        end = section.start()
        window = chunk[:end]
    for marker in ("Proof.", "\nRemark."):
        found = window.lower().find(marker.lower())
        if found >= 0:
            end = found
            window = chunk[:end]
    body = window.strip()
    return body or None


def _body_on_next_page(text: str, match: Match, following: str) -> str | None:
    """A label that ends the page keeps the statement that starts the next one.

    A running header and a page number are skipped. A wrapped mention, such
    as "which proves" then "Theorem 4.", is not a heading, and a next page
    that opens a new section or statement is not this statement's body.
    """
    if not following or match.kind in {"equation", "figure"}:
        return None
    if not _is_last_nonempty_line(text, match) or not _previous_line_ends_sentence(text, match):
        return None
    lines = following.split("\n")
    start = 0
    skipped = 0
    while start < len(lines) and skipped < 4:
        stripped = lines[start].strip()
        if not stripped:
            start += 1
            continue
        if re.fullmatch(r"\d{1,4}", stripped) or _running_header(stripped):
            start += 1
            skipped += 1
            continue
        break
    if start >= len(lines) or _opens_new_unit(lines[start]):
        return None
    return _clipped_continuation("\n".join(lines[start:]))


# Kinds that share one printed number. Equation and figure are excluded:
# "Definition (1.2)" must not open equation 1.2. Same set as
# DocumentReferenceIndex.lookup.
STATEMENT_KINDS = frozenset({
    "theorem", "lemma", "proposition", "corollary", "definition",
    "exercise", "example", "remark", "proof",
})


@dataclass
class IndexedStatement:
    kind: str
    number: str
    page_index: int
    body: str
    name: str | None = None


class StatementIndex:
    """Source-fallback index. The model path is not called.

    Hover only opens a preview when lookup succeeds and the body is non-empty,
    which is the same gate as PDFCanvasView.detectReference.
    """

    def __init__(self) -> None:
        self.entries: dict[tuple[str, str], IndexedStatement] = {}

    def __len__(self) -> int:
        return len(self.entries)

    def lookup(self, kind: str, number: str) -> IndexedStatement | None:
        exact = self.entries.get((kind, number))
        if exact is not None:
            return exact
        # "Theorem 3.7" opens Lemma 3.7 when that lemma is the only statement
        # with number 3.7. Two statements, or an equation, stay closed.
        if kind not in STATEMENT_KINDS:
            return None
        siblings = [
            entry for entry in self.entries.values()
            if entry.number == number and entry.kind in STATEMENT_KINDS
        ]
        if len(siblings) == 1:
            return siblings[0]
        return None

    def add(self, statement: IndexedStatement) -> None:
        key = (statement.kind, statement.number)
        existing = self.entries.get(key)
        if existing is None:
            self.entries[key] = statement
            return
        if statement.page_index < existing.page_index or (
            statement.page_index == existing.page_index and len(statement.body) > len(existing.body)
        ):
            self.entries[key] = statement

    def statements_cited_in(self, text: str, profile: str) -> list[IndexedStatement]:
        seen: set[tuple[str, str]] = set()
        results: list[IndexedStatement] = []
        for match in all_references(text, profile):
            matched = [
                entry for entry in self.entries.values()
                if entry.kind == match.kind
                and _number_extends(entry.number, match.number)
                and entry.body
            ]
            matched.sort(key=lambda entry: _number_sort_key(entry.number))
            for entry in matched:
                key = (entry.kind, entry.number)
                if key in seen:
                    continue
                seen.add(key)
                results.append(entry)
        return results


# The previous line ends by naming the thing on the next line. "is" and
# "as" introduce a heading ("the result is" / "defined as"); a preposition
# attaches the next line to the sentence ("proof of" / "required by").
_LINE_END_PREPOSITION = re.compile(
    r"(?i)(?:^|\s)(?:of|in|by|to|for|from|with|via|into|under|over|per|on|at|"
    r"through|about|between|among|after|before|during|without|within|upon|"
    r"onto|than|versus|vs\.?)\s*$"
)
# "n+1" continues a superscript. "x = y" is the formula after a real tag.
_INDEX_CONTINUATION = re.compile(r"^[a-zℓ](?:\d|[+\-−_])")


def _adjacent_line(text: str, offset: int, *, after: bool) -> str:
    """The line that touches this offset. A blank line stays blank."""
    if after:
        rest = text[offset:]
        newline = rest.find("\n")
        if newline < 0:
            return ""
        nxt = rest[newline + 1 :]
        end = nxt.find("\n")
        line = nxt if end < 0 else nxt[:end]
        return line.strip()
    head = text[:offset]
    newline = head.rfind("\n")
    if newline < 0:
        return ""
    prev = head[:newline]
    previous_break = prev.rfind("\n")
    line = prev if previous_break < 0 else prev[previous_break + 1 :]
    return line.strip()


def _occupies_own_line(text: str, match: Match) -> bool:
    full_start = text.rfind("\n", 0, match.start)
    full_start = 0 if full_start < 0 else full_start + 1
    full_end = text.find("\n", match.end)
    if full_end < 0:
        full_end = len(text)
    return text[full_start:full_end].strip() == match.text.strip()


def continues_previous_line(text: str, match: Match) -> bool:
    """A declaration candidate that is really the rest of the previous line.

    The text layer wraps a sentence and splits a symbol. Indexing that
    fragment stores a statement the paper does not declare. A heading that
    starts a paragraph, and an equation tag followed by its formula, stay.
    """
    if match.kind not in {"equation", "figure"}:
        newline = text.rfind("\n", 0, match.start)
        prefix = text[: match.start] if newline < 0 else text[newline + 1 : match.start]
        if prefix.strip():
            return False
        previous = _adjacent_line(text, match.start, after=False)
        return bool(previous) and _LINE_END_PREPOSITION.search(previous) is not None

    if match.kind != "equation" or not match.number.isdigit() or not _occupies_own_line(text, match):
        return False
    previous = _adjacent_line(text, match.start, after=False)
    following = _adjacent_line(text, match.end, after=True)
    if not previous or not following:
        return False
    # "B" / "(2)" / "n+1 = ...". The continuation contains "=", so the
    # display test would otherwise treat the parenthesis as a tag.
    if previous[-1].isalpha():
        runs = re.findall(r"[A-Za-z]+", previous)
        if runs and len(runs[-1]) == 1 and _INDEX_CONTINUATION.match(following):
            return True
    # "(1)" under a one-digit matrix row and before a control-character fence.
    # A tag under an integral limit is followed by a formula or a sentence.
    if re.fullmatch(r"\d", previous) and ord(following[0]) < 32:
        return True
    return False


def build_statement_index(pages: list[dict], profile: str = "main") -> StatementIndex:
    index = StatementIndex()
    for page_number, page in enumerate(pages):
        text = page.get("text") or ""
        if not text.strip() or not should_index_statements(text):
            continue
        positions = page.get("equation_label_x") or {}
        declarations = [
            match for match in declaration_matches(text, positions, profile)
            if not continues_previous_line(text, match)
        ]
        following = (
            pages[page_number + 1].get("text") or ""
            if page_number + 1 < len(pages)
            else ""
        )
        for match in declarations:
            if match.kind in {"equation", "figure"}:
                body = match.text.strip() or text[max(0, match.start - 80) : match.end + 80].strip()
            else:
                body = _fallback_body(text, match, declarations) or ""
                if not body:
                    body = _body_on_next_page(text, match, following) or ""
            if not body:
                continue
            if match.kind == "figure":
                name = match.text
            else:
                name = _printed_statement_name(text, match)
            index.add(IndexedStatement(match.kind, match.number, page["page_index"], body, name))
    return index


# --- AskStructureLocator (chat branch) ---------------------------------------

@dataclass
class OutlineNode:
    title: str
    page_index: int
    children: list["OutlineNode"] = field(default_factory=list)


@dataclass
class PageSnapshot:
    page_index: int
    text: str
    # Parallel to text.split("\\n"). A heading number is bold or, for a
    # subsection, italic. The title may end in a math symbol that is not.
    line_bold: list[bool] = field(default_factory=list)
    line_italic: list[bool] = field(default_factory=list)


@dataclass
class Structure:
    outline: list[OutlineNode]
    pages: list[PageSnapshot]
    page_count: int


@dataclass
class StructuralQuery:
    kind: str
    number: str
    canonical: str

    @property
    def display_name(self) -> str:
        label = {"chapter": "Chapter", "section": "Section", "part": "Part"}[self.kind]
        return f"{label} {self.number}"


@dataclass
class Heading:
    title: str
    page_index: int
    label: str


@dataclass
class DocumentSpan:
    label: str
    start_page: int
    end_page: int
    headings: list[Heading]


_CHAPTER_QUERY = re.compile(r"(?i)\b(?:chapter|chap\.?|ch\.?)\s+([0-9]+|[IVXLCDM]+)(?!\.\d)\b")
_PART_QUERY = re.compile(r"(?i)\bpart\s+([0-9]+|[IVXLCDM]+)\b")
_SECTION_QUERY = re.compile(r"(?i)(?:§\s*|(?:section|sec\.?)\s+)(\d+(?:\.\d+)*)(?!\.\d)")
_SECTION_QUERY_BARE = re.compile(r"(?i)\bsection\s+(\d+)(?!\.\d)\b")
_CHAPTER_TITLE = re.compile(r"(?i)^\s*(?:chapter|chap\.?|ch\.?)\s+([0-9]+|[IVXLCDM]+)(?!\.\d)\b")
_PART_TITLE = re.compile(r"(?i)^\s*part\s+([0-9]+|[IVXLCDM]+)\b")
_SECTION_TITLE = re.compile(r"(?i)^\s*(?:§\s*|(?:section|sec\.?)\s+)(\d+(?:\.\d+)*)(?!\.\d)")
_CONTENTS_ENTRY = re.compile(r"^(.{3,90}?)(?:\s*\.{2,}|\s{2,})\s*(\d{1,4})\s*$")
_ROMAN = {"I": 1, "V": 5, "X": 10, "L": 50, "C": 100, "D": 500, "M": 1000}


def canonical_number(raw: str) -> str | None:
    token = raw.strip().strip(".")
    if re.fullmatch(r"\d+(?:\.\d+)*", token):
        return token
    value = _roman_value(token)
    if value is None:
        return None
    return str(value)


def _roman_value(token: str) -> int | None:
    letters = token.upper()
    if not letters or any(char not in _ROMAN for char in letters):
        return None
    total = 0
    previous = 0
    for char in reversed(letters):
        value = _ROMAN[char]
        if value < previous:
            total -= value
        else:
            total += value
            previous = value
    return total if 1 <= total <= 40 else None


# Longest first. A shorter stem must not be the only form of a longer word.
_SECTION_WORDS = (
    "subsubsections",
    "subsubsection",
    "subsections",
    "subsection",
    "sections",
    "section",
)


def section_word_pattern() -> str:
    """Printed section words, including two forms the unbroken word misses.

    "Sect." and "Sects." count, in either case, the way "Sec." and "sec." do.
    The period is part of the abbreviation. A hyphen joins only when the line
    ends with a stem of one of these words and the next line starts with the
    remainder: "Sec-" then "tion 6", or "subsec-" then "tion 8.1".
    "intersec-" then "tion" does not join, because the letters before the
    hyphen are not that stem at a word boundary. "Sec-tion" on one line is
    not this word, and "Sect" without a number is not a mention.
    DocumentFind.sectionWordPattern is the same list.
    """
    parts: list[str] = []
    for word in _SECTION_WORDS:
        parts.append(word)
        for cut in range(1, len(word)):
            parts.append(f"{word[:cut]}-\\n{word[cut:]}")
    parts.append(r"sects?\.")
    parts.append(r"sec\.?")
    return "(?:" + "|".join(parts) + ")"


def section_mention_patterns(number: str) -> list[re.Pattern[str]]:
    """Printed section mentions, including every number in a list or range.

    "Subsection 2.3" and "Subsubsection 6.2.1" name that unit. A list or
    range names every printed number: "Sections 4 and 6", "Subsections
    2.1–2.2", and "Section 5, 5.2, and 8". "Section 4 and the proof" stays
    section 4. "Sections 4–6" is 4 and 6; the dash does not invent 5.
    The separators are the ones a statement list already uses. "Sect. 4"
    and a line that ends with "Sec-" before "tion 4" are this word.
    DocumentFind.sectionListNumbers uses the same words and separators when
    the whole query is a list.
    """
    token = re.escape(number) + r"(?!\.\d)(?!\d)"
    word = section_word_pattern()
    later = (
        rf"(?i)\b(?:{word})\s*{REFERENCE_NUMBER}"
        rf"(?:\s*(?:,|and|&|–|—|-)\s*(?:and\s+)?{REFERENCE_NUMBER})*"
        rf"\s*(?:,|and|&|–|—|-)\s*(?:and\s+)?({token})"
    )
    return [
        re.compile(rf"(?i)\b(?:{word})\s*{token}"),
        re.compile(rf"(?i)§\s*{token}"),
        re.compile(rf"(?i)\bappendices\s+{token}|\bappendix\s*{token}\b"),
        re.compile(later),
    ]


def structural_query(text: str) -> StructuralQuery | None:
    patterns = [
        ("section", _SECTION_QUERY),
        ("chapter", _CHAPTER_QUERY),
        ("part", _PART_QUERY),
        ("section", _SECTION_QUERY_BARE),
    ]
    best: tuple[int, StructuralQuery] | None = None
    for kind, pattern in patterns:
        found = pattern.search(text)
        if not found:
            continue
        canonical = canonical_number(found.group(1))
        if canonical is None:
            continue
        if best is None or found.start() < best[0]:
            best = (found.start(), StructuralQuery(kind, found.group(1), canonical))
    return None if best is None else best[1]


def _number_in(title: str, pattern: re.Pattern[str]) -> str | None:
    found = pattern.search(title)
    if not found:
        return None
    return canonical_number(found.group(1))


def _leading_number(title: str, dotted: bool) -> str | None:
    pattern = (
        re.compile(r"^\s*§?\s*(\d+(?:\.\d+)+)(?!\.\d)\b")
        if dotted
        else re.compile(r"^\s*(\d+)(?!\.\d)(?:\s|\.(?!\d)|$)")
    )
    return _number_in(title, pattern)


def _leading_roman(title: str) -> str | None:
    return _number_in(title, re.compile(r"^\s*([IVXLCDM]+)(?=\s|\.|$)"))


def _matches_title(title: str, query: StructuralQuery) -> bool:
    if query.kind == "chapter":
        if _number_in(title, _CHAPTER_TITLE) == query.canonical:
            return True
        if title.lower().startswith("part"):
            return False
        return _leading_number(title, dotted=False) == query.canonical or _leading_roman(title) == query.canonical
    if query.kind == "part":
        if _number_in(title, _PART_TITLE) == query.canonical:
            return True
        return _leading_roman(title) == query.canonical
    if _number_in(title, _SECTION_TITLE) == query.canonical:
        return True
    # "9.2 Groups" is section 9.2. "1. Introduction" is section 1.
    # leading_number(dotted=False) rejects a following digit, so "2.1 Title"
    # does not answer section 2.
    return (
        _leading_number(title, dotted=True) == query.canonical
        or _leading_number(title, dotted=False) == query.canonical
    )


# A run-in heading is "2.4. Small cases. Let G be ...". The words after the
# title period are the paragraph, not part of the heading. A sentence that
# happens to be numbered ("2.4. Let us check the axiom. For any x ...") is not.
_SENTENCE_OPENER = re.compile(
    r"(?i)^(let|if|we|suppose|assume|since|then|clearly|hence|thus|therefore|"
    r"now|next|indeed|moreover|however|where|when|because|it|this|note|recall|"
    r"consequently|furthermore|also)\b"
)
# A line past eight words picks up footnotes and numbered sentences that a
# short title does not. "In the terminology" and "For a sample source" are
# those; they are not headings.
_LONG_TITLE_OPENER = re.compile(
    r"(?i)^(let|if|we|suppose|assume|since|then|clearly|hence|thus|therefore|"
    r"now|next|indeed|moreover|however|where|when|because|it|this|note|recall|"
    r"consequently|furthermore|also|in|as|our|for|to|by|from)\b"
)
_LONG_TITLE_VERB = re.compile(r"(?i)\b(is|are|was|were|be|been)\b")
_RUN_IN_HEADING = re.compile(
    r"^\s*(\d+(?:\.\d+)+)\.\s+([A-Z][^.=]{1,80}?)\.\s+\S"
)
_NAME_THEN_COMMA = re.compile(r"^[A-Z]\w+\s+[A-Z]\w+,")


def _is_title_line(line: str) -> bool:
    words = line.split()
    # Nine to twelve words still names a section when the line is a title.
    # "2 Analyzing the local shape of the Lp(s, chi)" is one. A numbered
    # sentence and a bibliography line are not, so that band is filtered.
    if not 1 <= len(words) <= 12:
        return False
    stripped = line.strip()
    if stripped.endswith(("?", "!")):
        return False
    # amsart prints "3.1. From somewhere." The period closes the heading.
    # "2 Integrals appear here." has no period after the opening number.
    if stripped.endswith("."):
        if re.match(r"^\s*\d+(?:\.\d+)*\.\s+\S", line) is None:
            return False
    if len(words) <= 8:
        return True
    body = stripped[:-1] if stripped.endswith(".") else stripped
    rest = re.sub(r"^\s*(?:§\s*)?\d+(?:\.\d+)*\.?\s+", "", body.strip(), count=1)
    if _LONG_TITLE_OPENER.match(rest) or _NAME_THEN_COMMA.match(rest):
        return False
    if "," in re.sub(r"\([^)]*\)", "", rest):
        return False
    if _LONG_TITLE_VERB.search(rest):
        return False
    first = rest.split(None, 1)[0] if rest.split() else ""
    letters = "".join(character for character in first if character.isalpha())
    if len(letters) < 3:
        return False
    head = re.match(r"^\s*(\d+)", stripped)
    if head is None or not 1 <= int(head.group(1)) <= 40:
        return False
    return True


def _run_in_title(line: str) -> str | None:
    """Title prefix of a heading whose paragraph starts on the same line."""
    found = _RUN_IN_HEADING.match(line.strip())
    if found is None:
        return None
    title = found.group(2).strip()
    words = title.split()
    if not 1 <= len(words) <= 12 or _SENTENCE_OPENER.match(title):
        return None
    return f"{found.group(1)}. {title}"


def _long_bare_title(line: str) -> str | None:
    """A heading that is only a title, longer than a short line, with no body.

    "6. Discriminants of minor-free graphs and completable cycles in the plane"
    is one. "2. Ada Lovelace, Notes on the engine" is a bibliography entry.
    """
    stripped = line.strip()
    words = stripped.split()
    if not 9 <= len(words) <= 16:
        return None
    if not re.match(r"^\s*\d+(?:\.\d+)*\.\s+[A-Z]", stripped):
        return None
    if re.search(r"[;:?!=()\[\]]", stripped):
        return None
    rest = re.sub(r"^\s*\d+(?:\.\d+)*\.\s+", "", stripped)
    if _SENTENCE_OPENER.match(rest) or _NAME_THEN_COMMA.match(rest):
        return None
    if stripped.endswith("."):
        return None
    return stripped


_SECTION_NUMBER_LINE = re.compile(r"^(?:§\s*)?(\d+(?:\.\d+){0,2})\.?$")


def _split_heading_title(text: str) -> bool:
    """The line after a bold section number is the title, not a proof step.

    "Introduction" and "Estimating the medium" are titles. "Fix an
    isomorphism" is a sentence, and another number is the next tag.
    """
    stripped = text.strip()
    if not stripped or len(stripped) > 160:
        return False
    if _SECTION_NUMBER_LINE.match(stripped):
        return False
    if not re.match(r"[A-Z]", stripped):
        return False
    words = stripped.split()
    if not 1 <= len(words) <= 16:
        return False
    if not re.search(r"[A-Za-z]{4,}", stripped):
        return False
    if _SENTENCE_OPENER.match(stripped):
        return False
    letters = [char for char in stripped if char.isalpha()]
    if letters and sum(char.isupper() for char in letters) / len(letters) > 0.8 and len(words) <= 6:
        return False
    return True


def _section_components_ok(number: str) -> bool:
    """Every component of a dotted section number is a small index.

    "6.2" is one. "1.518665" is a table entry.
    """
    parts = number.split(".")
    if not 1 <= len(parts) <= 3:
        return False
    for part in parts:
        if not part.isdigit() or not 1 <= int(part) <= 40:
            return False
    return True


def _compact_heading_title(text: str) -> bool:
    """The line after a dotted section number is a title, not a sentence.

    "Γ(X) = 0" and "Introduction" are titles. "The estimate follows from
    the bound" is a sentence, and "D-rings and D-rings" is a contents
    entry. A long lowercase word is what those two have and a formula does not.
    """
    stripped = text.strip()
    if not stripped or len(stripped) > 80:
        return False
    if _SECTION_NUMBER_LINE.match(stripped):
        return False
    if re.search(r"(\.\s*){3,}", stripped):
        return False
    if _SENTENCE_OPENER.match(stripped):
        return False
    words = stripped.split()
    if not 1 <= len(words) <= 8:
        return False
    first = stripped[0]
    if first.isascii() and first.isalpha():
        if not first.isupper():
            return False
    elif not first.isalpha():
        return False
    for word in words:
        for part in re.split(r"[-‐‑–—/]", word):
            letters = "".join(ch for ch in part if ch.isascii() and ch.isalpha())
            if len(letters) >= 4 and letters.islower():
                return False
    return True


def logical_lines(
    text: str,
    line_bold: list[bool] | None = None,
    line_italic: list[bool] | None = None,
) -> list[str]:
    """Join a section number to the title on the next line.

    Many article classes put "1." and "Introduction" on separate visual
    lines, with the number bold and a subsection number italic. A dotted
    number such as "3.2." also keeps a formula on the next line when neither
    line is bold: the title is the formula, not a proof step. A bare "3."
    still needs emphasis, so a page number and an enumerated step stay prose.
    Emphasis is the first glyph, so a math symbol at the end of the title
    does not cancel it.
    """
    raw = text.split("\n")
    bold = list(line_bold or []) + [False] * max(0, len(raw) - len(line_bold or []))
    italic = list(line_italic or []) + [False] * max(0, len(raw) - len(line_italic or []))
    joined: list[str] = []
    index = 0
    while index < len(raw):
        line = raw[index].strip()
        number = _SECTION_NUMBER_LINE.match(line)
        captured = number.group(1) if number is not None else None
        dotted = captured is not None and "." in captured
        emphasized = bold[index] or (italic[index] and dotted)
        head_ok = captured is not None and captured.split(".")[0].isdigit() and 1 <= int(captured.split(".")[0]) <= 40
        if head_ok and captured is not None:
            nxt = index + 1
            while nxt < len(raw) and not raw[nxt].strip():
                nxt += 1
            if nxt < len(raw):
                title = raw[nxt]
                next_emphasized = bold[nxt] or italic[nxt]
                keep_emphasized = emphasized and next_emphasized and _split_heading_title(title)
                keep_formula = (
                    dotted
                    and line.endswith(".")
                    and _section_components_ok(captured)
                    and _compact_heading_title(title)
                )
                if keep_emphasized or keep_formula:
                    tag = line if line.endswith(".") else f"{captured}."
                    joined.append(f"{tag} {title.strip()}")
                    index = nxt + 1
                    continue
        joined.append(raw[index])
        index += 1
    return joined


def heading_line(line: str) -> str | None:
    """Heading text on this line, or None when the line is prose."""
    stripped = line.strip()
    if not stripped:
        return None
    peeled = _run_in_title(stripped)
    if peeled is not None and _matches_heading_line(peeled):
        return peeled
    long_title = _long_bare_title(stripped)
    if long_title is not None and _opens_with_section_title(long_title):
        return long_title
    if _matches_heading_line(stripped):
        return stripped
    return None


def _title_text_follows(line: str, number: str) -> bool:
    """A heading continues with a title, not an operator or a lowercase word.

    "1. Introduction", "4. Block-sum", and "3.2. Γ(X) = 0" do. "1 + z",
    "4 =", and "4 be the" do not. A formula may open with a lowercase
    Greek letter. An ASCII word still has to be capitalised.
    """
    rest = re.sub(rf"^\s*(?:§\s*)?{re.escape(number)}\.?\s*", "", line.strip(), count=1)
    if not rest:
        return False
    first = rest[0]
    if first.isascii() and first.isalpha():
        return first.isupper()
    # "3.2. Γ(X) = 0" is a subsection title. "8 ζ(1) − ζ(2)" is a formula
    # on its own, and a bare integer does not make it a section.
    return "." in number and first.isalpha()


def _opens_with_section_title(line: str) -> bool:
    if line.lower().startswith("part"):
        return False
    if _number_in(line, _CHAPTER_TITLE) or _number_in(line, _PART_TITLE) or _number_in(line, _SECTION_TITLE):
        return True
    dotted = _leading_number(line, dotted=True)
    if dotted is not None:
        return _title_text_follows(line, dotted)
    arabic = _leading_number(line, dotted=False)
    if arabic is not None and arabic.isdigit() and 1 <= int(arabic) <= 40:
        return _title_text_follows(line, arabic)
    return _leading_roman(line) is not None


def _matches_heading_line(line: str) -> bool:
    # "Section 4 constructs the metric." is a sentence. The keyword alone
    # does not make it a heading; the line still has to be title-shaped.
    if not _is_title_line(line):
        return False
    return _opens_with_section_title(line)


def _heading_rank(title: str) -> int:
    if re.search(r"(?i)\bpart\b", title):
        return 0
    if re.search(r"(?i)\b(?:chapter|chap\.?|ch\.?)\b", title):
        return 1
    number = _leading_number(title, dotted=True) or _leading_number(title, dotted=False)
    if number:
        return len(number.split(".")) + 1
    return 6


def _display_label(title: str, kind: str | None = None) -> str | None:
    cleaned = re.sub(r"\s*\.{2,}\s*\d*$", "", title).strip()
    if not cleaned:
        return None
    if cleaned.startswith("§"):
        return cleaned
    treat_as_section = kind == "section" or _leading_number(cleaned, dotted=True) is not None
    if treat_as_section and cleaned[:1].isdigit():
        return "§" + cleaned
    return cleaned


_NON_SECTION_TITLE = re.compile(
    r"(?i)^\s*(?:abstract|references|bibliography|acknowledgements?|acknowledgments?|"
    r"contents|table of contents|index|notation)\s*\.?\s*$"
)
_STRUCTURAL_LABEL = re.compile(r"(?i)^\s*(?:chapter|chap\.?|ch\.?|part)\b")


def _explicit_section_number(title: str) -> str | None:
    return (
        _number_in(title, _SECTION_TITLE)
        or _leading_number(title, dotted=True)
        or _leading_number(title, dotted=False)
    )


def _flatten(nodes: list[OutlineNode], depth: int = 0) -> list[tuple[str, int, int]]:
    result: list[tuple[str, int, int]] = []
    for node in nodes:
        if node.page_index >= 0 and node.title.strip():
            result.append((node.title, node.page_index, depth))
        result.extend(_flatten(node.children, depth + 1))
    return result


def _numbered_outline(
    nodes: list[OutlineNode],
    prefix: str | None = None,
    depth: int = 0,
) -> list[tuple[str, str, int, int]]:
    """Outline entries with a section number.

    Bookmarks often read "Introduction" rather than "1. Introduction".
    Those titles are numbered in sibling order, skipping the bibliography
    and chapter labels. A title that already prints its number keeps it.
    """
    entries: list[tuple[str, str, int, int]] = []
    prepared = []
    for node in nodes:
        title = node.title.strip()
        explicit = _explicit_section_number(title) if title else None
        prepared.append((node, title, explicit))
    # "Introduction" beside "1. Preliminaries" is front matter. Invent a
    # number only when none of the siblings already print one.
    any_explicit = any(explicit for _node, _title, explicit in prepared)
    counter = 0
    for node, title, explicit in prepared:
        if node.page_index < 0 or not title:
            entries.extend(_numbered_outline(node.children, prefix, depth + 1))
            continue
        if explicit is None and (
            any_explicit or _NON_SECTION_TITLE.match(title) or _STRUCTURAL_LABEL.match(title)
        ):
            entries.extend(_numbered_outline(node.children, prefix, depth + 1))
            continue
        if explicit is None:
            counter += 1
            number = str(counter) if prefix is None else f"{prefix}.{counter}"
        else:
            number = explicit
            tail = explicit.split(".")[-1]
            if tail.isdigit():
                counter = max(counter, int(tail))
        entries.append((title, number, node.page_index, depth))
        entries.extend(_numbered_outline(node.children, number, depth + 1))
    return entries


def _make_span(
    title: str,
    kind: str,
    start: int,
    end: int,
    page_count: int,
    headings: list[Heading],
) -> DocumentSpan | None:
    if page_count <= 0 or start < 0 or start >= page_count:
        return None
    return DocumentSpan(
        label=_display_label(title, kind) or title,
        start_page=start,
        end_page=min(max(end, start + 1), page_count),
        headings=headings,
    )


def _detected_headings(structure: Structure) -> list[Heading]:
    found: list[Heading] = []
    for page in structure.pages:
        if is_likely_table_of_contents(page.text):
            continue
        for raw in logical_lines(page.text, page.line_bold, page.line_italic):
            # A run-in heading keeps its title and drops the paragraph that
            # follows the title period, so the line can be longer than a title.
            heading = heading_line(raw.strip())
            if heading is None or not 3 <= len(heading) <= 160:
                continue
            found.append(Heading(heading, page.page_index, _display_label(heading) or heading))
    return found


def _span_from_outline(structure: Structure, query: StructuralQuery) -> DocumentSpan | None:
    flat_for_end = _flatten(structure.outline)
    if query.kind == "section":
        numbered = _numbered_outline(structure.outline)
        matches = [
            (title, page, depth)
            for title, number, page, depth in numbered
            if number == query.canonical or _matches_title(title, query)
        ]
    else:
        matches = [item for item in flat_for_end if _matches_title(item[0], query)]
    if not matches:
        return None

    def sort_key(item: tuple[str, int, int]) -> tuple[int, int, int]:
        title, page, depth = item
        kind_hit = 0 if query.kind in title.lower() else 1
        return (kind_hit, depth, page)

    title, page, depth = min(matches, key=sort_key)
    end = structure.page_count
    for other_title, other_page, other_depth in flat_for_end:
        if other_depth <= depth and other_page > page:
            end = other_page
            break
    headings = [
        Heading(other_title, other_page, _display_label(other_title) or other_title)
        for other_title, other_page, other_depth in flat_for_end
        if other_depth > depth and page <= other_page < max(end, page + 1)
    ]
    return _make_span(title, query.kind, page, end, structure.page_count, headings)


def _span_from_headings(structure: Structure, query: StructuralQuery) -> DocumentSpan | None:
    headings = _detected_headings(structure)
    match_index = next((i for i, heading in enumerate(headings) if _matches_title(heading.title, query)), None)
    if match_index is None:
        return None
    match = headings[match_index]
    rank = _heading_rank(match.title)
    later = headings[match_index + 1 :]
    end_heading = next((heading for heading in later if _heading_rank(heading.title) <= rank), None)
    end = structure.page_count if end_heading is None else end_heading.page_index
    nested = [
        heading
        for heading in later
        if heading.page_index < max(end, match.page_index + 1) and _heading_rank(heading.title) > rank
    ]
    return _make_span(match.title, query.kind, match.page_index, end, structure.page_count, nested)


def _contents_entries(structure: Structure) -> list[tuple[str, int]]:
    entries: list[tuple[str, int]] = []
    for page in structure.pages:
        if not is_likely_table_of_contents(page.text):
            continue
        for raw in page.text.split("\n"):
            found = _CONTENTS_ENTRY.match(raw.strip())
            if not found:
                continue
            title = found.group(1).strip()
            if title:
                entries.append((title, int(found.group(2))))
    return entries


def _span_from_contents(structure: Structure, query: StructuralQuery) -> DocumentSpan | None:
    entries = _contents_entries(structure)
    match_index = next((i for i, entry in enumerate(entries) if _matches_title(entry[0], query)), None)
    if match_index is None:
        return None
    title, printed = entries[match_index]
    start = min(max(printed - 1, 0), max(structure.page_count - 1, 0))
    rank = _heading_rank(title)
    later = next((entry for entry in entries[match_index + 1 :] if _heading_rank(entry[0]) <= rank), None)
    if later is None:
        end = min(structure.page_count, start + 8)
    else:
        end = max(start + 1, later[1] - 1)
    return _make_span(title, query.kind, start, end, structure.page_count, [])


def locate(query: StructuralQuery, structure: Structure) -> DocumentSpan | None:
    return (
        _span_from_outline(structure, query)
        or _span_from_headings(structure, query)
        or _span_from_contents(structure, query)
    )


def not_found_message(query: StructuralQuery) -> str:
    return (
        f"{query.display_name} was not found in the outline, headings, or contents. "
        "Highlight a passage or rephrase the question."
    )
