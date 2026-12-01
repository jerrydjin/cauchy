import AppKit
import Foundation
import PDFKit

/// One outline entry. `pageIndex` is a PDF page index, or -1 when the bookmark
/// has no destination.
struct AskOutlineNode: Equatable, Sendable {
    var title: String
    var pageIndex: Int
    var children: [AskOutlineNode]
}

struct AskPageSnapshot: Equatable, Sendable {
    var pageIndex: Int
    var text: String
    /// Parallel to `text` split on newlines. A heading number is bold, or
    /// italic when it is a subsection. Emphasis is the first glyph.
    var lineBold: [Bool] = []
    var lineItalic: [Bool] = []
}

struct AskDocumentStructure: Equatable, Sendable {
    var outline: [AskOutlineNode]
    var pages: [AskPageSnapshot]
    var pageCount: Int
}

struct AskHeading: Equatable, Sendable {
    var title: String
    var pageIndex: Int
    /// What the sources list shows, for example "§2.1 Groups".
    var label: String
}

struct AskDocumentSpan: Equatable, Sendable {
    var label: String
    var startPage: Int
    var endPage: Int
    var headings: [AskHeading]

    var pageRange: Range<Int> { startPage..<endPage }

    var promptNote: String {
        let first = startPage + 1
        let last = max(first, endPage)
        let pages = first == last ? "PDF page \(first)" : "PDF pages \(first)–\(last)"
        return """
        DOCUMENT UNIT: \(label), \(pages). The excerpts are this unit's opening pages, its headings, and statements from the notes that fall inside it. The reader asked about this unit, so describe what it contains. That is not a request to summarize the entire document. Do not ask the reader for a page or a contents page.
        """
    }
}

/// A chapter, section, or part named in a question.
struct StructuralQuery: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case chapter
        case section
        case part
    }

    var kind: Kind
    /// The number as the reader wrote it, such as "II" or "3.4".
    var number: String
    /// Arabic form used for matching: "II" and "2" both become "2".
    var canonical: String

    var displayName: String {
        switch kind {
        case .chapter: "Chapter \(number)"
        case .section: "Section \(number)"
        case .part: "Part \(number)"
        }
    }
}

enum AskStructureLookup: Equatable, Sendable {
    case found(AskDocumentSpan)
    case missing(String)
}

/// Finds a chapter, section, or part in the outline, then in detected headings,
/// then on a contents page. Matching is pure text so tests do not need a PDF.
enum AskStructureLocator {
    static func query(in text: String) -> StructuralQuery? {
        let patterns: [(StructuralQuery.Kind, String)] = [
            (.section, #"(?i)(?:§\s*|(?:section|sec\.?)\s+)(\d+(?:\.\d+)*)(?!\.\d)"#),
            (.chapter, #"(?i)\b(?:chapter|chap\.?|ch\.?)\s+([0-9]+|[IVXLCDM]+)(?!\.\d)\b"#),
            (.part, #"(?i)\bpart\s+([0-9]+|[IVXLCDM]+)\b"#),
            (.section, #"(?i)\bsection\s+(\d+)(?!\.\d)\b"#),
        ]
        var best: (location: Int, query: StructuralQuery)?
        let ns = text as NSString
        for (kind, pattern) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(location: 0, length: ns.length)
            guard let match = regex.firstMatch(in: text, range: range),
                  let numberRange = Range(match.range(at: 1), in: text) else { continue }
            let raw = String(text[numberRange])
            guard let canonical = canonicalNumber(raw),
                  best == nil || match.range.location < best!.location else { continue }
            best = (match.range.location, StructuralQuery(kind: kind, number: raw, canonical: canonical))
        }
        return best?.query
    }

    static func notFoundMessage(for query: StructuralQuery) -> String {
        "\(query.displayName) was not found in the outline, headings, or contents. Highlight a passage or rephrase the question."
    }

    static func locate(_ query: StructuralQuery, in structure: AskDocumentStructure) -> AskStructureLookup {
        if let span = span(in: structure.outline, query: query, pageCount: structure.pageCount) {
            return .found(span)
        }
        let detected = headings(in: structure.pages)
        if let span = span(from: detected, query: query, pageCount: structure.pageCount) {
            return .found(span)
        }
        if let span = spanFromContents(structure.pages, query: query, pageCount: structure.pageCount) {
            return .found(span)
        }
        return .missing(notFoundMessage(for: query))
    }

    /// Opening pages of the unit, then a short heading list, clipped to the
    /// provider's passage budget.
    static func passages(
        for span: AskDocumentSpan,
        in structure: AskDocumentStructure,
        characterBudget: Int,
        limit: Int
    ) -> [DocumentPassage] {
        guard characterBudget > 0, limit > 0 else { return [] }
        let bodyPages = structure.pages
            .filter { span.pageRange.contains($0.pageIndex) }
            .filter { !LLMReferenceIndexSupport.isLikelyTableOfContents($0.text) }
            .sorted { $0.pageIndex < $1.pageIndex }

        let headingSlots = span.headings.isEmpty || limit < 2 ? 0 : 1
        let openingSlots = max(1, limit - headingSlots)
        let headingBudget = headingSlots == 0 ? 0 : min(320, characterBudget / 3)
        var remaining = characterBudget - headingBudget
        var records: [DocumentPassage] = []

        for page in bodyPages.prefix(openingSlots) {
            guard remaining >= 40 else { break }
            let body = clipped(prose(page.text), to: remaining - 24)
            guard body.count >= 20 else { continue }
            let label = page.pageIndex == span.startPage
                ? span.label
                : (span.headings.first { $0.pageIndex == page.pageIndex }?.label ?? span.label)
            let text = "[p. \(page.pageIndex + 1)] \(label)\n\(body)"
            records.append(DocumentPassage(
                text: text,
                location: LexicalDocumentIndex.sourceLocation(
                    for: String(body.prefix(180)),
                    in: page.text,
                    pageIndex: page.pageIndex,
                    after: 0
                )
            ))
            remaining -= text.count
        }

        if headingSlots == 1, !span.headings.isEmpty {
            var lines = ["[p. \(span.startPage + 1)] Headings in \(span.label):"]
            for heading in span.headings.prefix(8) {
                lines.append("\(heading.label) (p. \(heading.pageIndex + 1))")
            }
            let text = lines.joined(separator: "\n")
            let clippedText = text.count > headingBudget && headingBudget >= 40
                ? String(text.prefix(headingBudget))
                : text
            let anchor = span.headings[0]
            let pageText = structure.pages.first { $0.pageIndex == anchor.pageIndex }?.text ?? ""
            records.append(DocumentPassage(
                text: clippedText,
                location: LexicalDocumentIndex.sourceLocation(
                    for: anchor.title,
                    in: pageText,
                    pageIndex: anchor.pageIndex,
                    after: 0
                )
            ))
        }
        return records
    }

    static func headings(in outline: [AskOutlineNode]) -> [AskHeading] {
        var result: [AskHeading] = []
        func walk(_ nodes: [AskOutlineNode]) {
            for node in nodes {
                if node.pageIndex >= 0, let label = displayLabel(node.title) {
                    result.append(AskHeading(title: node.title, pageIndex: node.pageIndex, label: label))
                }
                walk(node.children)
            }
        }
        walk(outline)
        return result.sorted { $0.pageIndex < $1.pageIndex }
    }

    static func nearestHeading(onOrBefore pageIndex: Int, in headings: [AskHeading]) -> String? {
        headings.filter { $0.pageIndex <= pageIndex }.max { $0.pageIndex < $1.pageIndex }?.label
    }

    static func statementLabel(_ entry: IndexedReference) -> String {
        let name = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty { return entry.reference.displayName }
        return "\(entry.reference.displayName) \(name)"
    }

    // MARK: - Outline and page text

    static func structure(from document: PDFDocument) -> AskDocumentStructure {
        structure(from: document, stopOnCancel: false)
            ?? AskDocumentStructure(outline: [], pages: [], pageCount: document.pageCount)
    }

    /// Nil when `stopOnCancel` is set and this task is cancelled between pages.
    /// A cancelled walk is never a partial outline.
    static func structure(from document: PDFDocument, stopOnCancel: Bool) -> AskDocumentStructure? {
        if stopOnCancel, Task.isCancelled { return nil }
        let outline = outlineNodes(document.outlineRoot, document: document)
        if stopOnCancel, Task.isCancelled { return nil }
        var pages: [AskPageSnapshot] = []
        pages.reserveCapacity(document.pageCount)
        for index in 0..<document.pageCount {
            if stopOnCancel, Task.isCancelled { return nil }
            guard let page = document.page(at: index) else { continue }
            if let snapshot = pageSnapshot(for: page, pageIndex: index) {
                pages.append(snapshot)
            }
        }
        if stopOnCancel, Task.isCancelled { return nil }
        return AskDocumentStructure(
            outline: outline,
            pages: pages,
            pageCount: document.pageCount
        )
    }

    static func outlineHeadings(in document: PDFDocument) -> [AskHeading] {
        headings(in: outlineNodes(document.outlineRoot, document: document))
    }

    // MARK: - Matching

    private static func span(
        in outline: [AskOutlineNode],
        query: StructuralQuery,
        pageCount: Int
    ) -> AskDocumentSpan? {
        let flat = flatten(outline)
        let match: FlatOutline?
        if query.kind == .section {
            let numbered = numberedOutline(outline)
            match = numbered
                .filter { $0.number == query.canonical || matches($0.title, query: query) }
                .min { lhs, rhs in
                    let leftKind = lhs.title.lowercased().contains(query.kind.rawValue)
                    let rightKind = rhs.title.lowercased().contains(query.kind.rawValue)
                    if leftKind != rightKind { return leftKind }
                    if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
                    return lhs.pageIndex < rhs.pageIndex
                }
                .map { FlatOutline(title: $0.title, pageIndex: $0.pageIndex, depth: $0.depth) }
        } else {
            match = best(in: flat, query: query)
        }
        guard let match else { return nil }
        let end = flat.first {
            $0.depth <= match.depth && $0.pageIndex > match.pageIndex
        }?.pageIndex ?? pageCount
        let headings = flat.filter {
            $0.depth > match.depth && $0.pageIndex >= match.pageIndex && $0.pageIndex < max(end, match.pageIndex + 1)
        }.map { AskHeading(title: $0.title, pageIndex: $0.pageIndex, label: displayLabel($0.title) ?? $0.title) }
        return makeSpan(
            title: match.title,
            kind: query.kind,
            start: match.pageIndex,
            end: end,
            pageCount: pageCount,
            headings: headings
        )
    }

    private static func headings(in pages: [AskPageSnapshot]) -> [AskHeading] {
        var found: [AskHeading] = []
        for page in pages where !LLMReferenceIndexSupport.isLikelyTableOfContents(page.text) {
            for raw in logicalLines(page.text, bold: page.lineBold, italic: page.lineItalic) {
                // A run-in heading keeps its title and drops the paragraph
                // that follows the title period.
                guard let heading = headingLine(raw), (3...160).contains(heading.count) else { continue }
                found.append(AskHeading(
                    title: heading,
                    pageIndex: page.pageIndex,
                    label: displayLabel(heading) ?? heading
                ))
            }
        }
        return found
    }

    private static func span(
        from headings: [AskHeading],
        query: StructuralQuery,
        pageCount: Int
    ) -> AskDocumentSpan? {
        guard let match = headings.enumerated().first(where: { matches($0.element.title, query: query) }) else {
            return nil
        }
        let rank = headingRank(match.element.title)
        let later = headings[(match.offset + 1)...]
        let end = later.first { headingRank($0.title) <= rank }?.pageIndex ?? pageCount
        let nested = later.filter { $0.pageIndex < max(end, match.element.pageIndex + 1) && headingRank($0.title) > rank }
        return makeSpan(
            title: match.element.title,
            kind: query.kind,
            start: match.element.pageIndex,
            end: end,
            pageCount: pageCount,
            headings: nested
        )
    }

    private static func spanFromContents(
        _ pages: [AskPageSnapshot],
        query: StructuralQuery,
        pageCount: Int
    ) -> AskDocumentSpan? {
        var entries: [(title: String, printedPage: Int)] = []
        for page in pages where LLMReferenceIndexSupport.isLikelyTableOfContents(page.text) {
            for raw in page.text.split(separator: "\n") {
                guard let entry = contentsEntry(String(raw)) else { continue }
                entries.append(entry)
            }
        }
        guard let index = entries.firstIndex(where: { matches($0.title, query: query) }) else { return nil }
        let entry = entries[index]
        let start = min(max(entry.printedPage - 1, 0), max(pageCount - 1, 0))
        let rank = headingRank(entry.title)
        let end: Int
        if let next = entries.dropFirst(index + 1).first(where: { headingRank($0.title) <= rank }) {
            // The next contents line is often a section of this same unit.
            end = max(start + 1, next.printedPage - 1)
        } else {
            end = min(pageCount, start + 8)
        }
        return makeSpan(
            title: entry.title,
            kind: query.kind,
            start: start,
            end: end,
            pageCount: pageCount,
            headings: []
        )
    }

    private struct FlatOutline {
        var title: String
        var pageIndex: Int
        var depth: Int
    }

    private struct NumberedOutline {
        var title: String
        var number: String
        var pageIndex: Int
        var depth: Int
    }

    private static let nonSectionTitle = #"(?i)^\s*(?:abstract|references|bibliography|acknowledgements?|acknowledgments?|contents|table of contents|index|notation)\s*\.?\s*$"#
    private static let structuralLabel = #"(?i)^\s*(?:chapter|chap\.?|ch\.?|part)\b"#

    private static func explicitSectionNumber(_ title: String) -> String? {
        if let section = number(in: title, pattern: sectionKeyword) { return section }
        if let dotted = leadingNumber(in: title, dotted: true) { return dotted }
        return leadingNumber(in: title, dotted: false)
    }

    private static func matchesWhole(_ title: String, pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let ns = title as NSString
        let range = NSRange(location: 0, length: ns.length)
        return regex.firstMatch(in: title, range: range)?.range.length == ns.length
    }

    /// Bookmarks often read "Introduction" rather than "1. Introduction".
    /// Number those in sibling order. A sibling that already prints "1. Preliminaries"
    /// keeps that number, and the bare "Introduction" beside it is front matter.
    private static func numberedOutline(
        _ nodes: [AskOutlineNode],
        prefix: String? = nil,
        depth: Int = 0
    ) -> [NumberedOutline] {
        let prepared = nodes.map { node -> (AskOutlineNode, String, String?) in
            let title = node.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return (node, title, title.isEmpty ? nil : explicitSectionNumber(title))
        }
        let anyExplicit = prepared.contains { $0.2 != nil }
        var entries: [NumberedOutline] = []
        var counter = 0
        for (node, title, explicit) in prepared {
            if node.pageIndex < 0 || title.isEmpty {
                entries.append(contentsOf: numberedOutline(node.children, prefix: prefix, depth: depth + 1))
                continue
            }
            let skipped = explicit == nil && (
                anyExplicit
                    || matchesWhole(title, pattern: nonSectionTitle)
                    || (try? NSRegularExpression(pattern: structuralLabel))?.firstMatch(
                        in: title,
                        range: NSRange(location: 0, length: (title as NSString).length)
                    ) != nil
            )
            if skipped {
                entries.append(contentsOf: numberedOutline(node.children, prefix: prefix, depth: depth + 1))
                continue
            }
            let number: String
            if let explicit {
                number = explicit
                if let tail = explicit.split(separator: ".").last, let value = Int(tail) {
                    counter = max(counter, value)
                }
            } else {
                counter += 1
                number = prefix.map { "\($0).\(counter)" } ?? String(counter)
            }
            entries.append(NumberedOutline(title: title, number: number, pageIndex: node.pageIndex, depth: depth))
            entries.append(contentsOf: numberedOutline(node.children, prefix: number, depth: depth + 1))
        }
        return entries
    }

    private static func flatten(_ nodes: [AskOutlineNode], depth: Int = 0) -> [FlatOutline] {
        var result: [FlatOutline] = []
        for node in nodes {
            if node.pageIndex >= 0, !node.title.trimmingCharacters(in: .whitespaces).isEmpty {
                result.append(FlatOutline(title: node.title, pageIndex: node.pageIndex, depth: depth))
            }
            result.append(contentsOf: flatten(node.children, depth: depth + 1))
        }
        return result
    }

    private static func best(in nodes: [FlatOutline], query: StructuralQuery) -> FlatOutline? {
        nodes
            .filter { matches($0.title, query: query) }
            .min { lhs, rhs in
                let leftKind = lhs.title.lowercased().contains(query.kind.rawValue)
                let rightKind = rhs.title.lowercased().contains(query.kind.rawValue)
                if leftKind != rightKind { return leftKind }
                if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
                return lhs.pageIndex < rhs.pageIndex
            }
    }

    private static func makeSpan(
        title: String,
        kind: StructuralQuery.Kind,
        start: Int,
        end: Int,
        pageCount: Int,
        headings: [AskHeading]
    ) -> AskDocumentSpan? {
        guard pageCount > 0, start >= 0, start < pageCount else { return nil }
        let boundedEnd = min(max(end, start + 1), pageCount)
        return AskDocumentSpan(
            label: displayLabel(title, kind: kind) ?? title,
            startPage: start,
            endPage: boundedEnd,
            headings: headings
        )
    }

    private static let chapterKeyword = #"(?i)^\s*(?:chapter|chap\.?|ch\.?)\s+([0-9]+|[IVXLCDM]+)(?!\.\d)\b"#
    private static let partKeyword = #"(?i)^\s*part\s+([0-9]+|[IVXLCDM]+)\b"#
    private static let sectionKeyword = #"(?i)^\s*(?:§\s*|(?:section|sec\.?)\s+)(\d+(?:\.\d+)*)(?!\.\d)"#

    private static func matches(_ title: String, query: StructuralQuery) -> Bool {
        switch query.kind {
        case .chapter:
            if number(in: title, pattern: chapterKeyword) == query.canonical {
                return true
            }
            if title.lowercased().hasPrefix("part") { return false }
            return leadingNumber(in: title, dotted: false) == query.canonical
                || leadingRoman(in: title) == query.canonical
        case .part:
            if number(in: title, pattern: partKeyword) == query.canonical {
                return true
            }
            return leadingRoman(in: title) == query.canonical
        case .section:
            if number(in: title, pattern: sectionKeyword) == query.canonical {
                return true
            }
            // "9.2 Groups" is section 9.2. "1. Introduction" is section 1.
            // A dotted heading must not satisfy an undotted query: "2.1 Title"
            // is not section 2. `leadingNumber(dotted: false)` already rejects
            // a following digit, so both forms can be tried.
            return leadingNumber(in: title, dotted: true) == query.canonical
                || leadingNumber(in: title, dotted: false) == query.canonical
        }
    }

    /// A body line is a heading only when it opens with a unit label or a short
    /// title. A numbered sentence ("2 Integrals appear here.") is not one, nor
    /// is a math fragment ("4 be the", "1 + z") or a prose sentence
    /// ("Section 4 constructs the metric.").
    private static func matchesHeadingLine(_ line: String) -> Bool {
        guard isTitleLine(line) else { return false }
        return opensWithSectionTitle(line)
    }

    private static func opensWithSectionTitle(_ line: String) -> Bool {
        guard !line.lowercased().hasPrefix("part") else { return false }
        if number(in: line, pattern: chapterKeyword) != nil { return true }
        if number(in: line, pattern: partKeyword) != nil { return true }
        if number(in: line, pattern: sectionKeyword) != nil { return true }
        if let dotted = leadingNumber(in: line, dotted: true) {
            return titleTextFollows(line, number: dotted)
        }
        if let arabic = leadingNumber(in: line, dotted: false),
           let value = Int(arabic),
           (1...40).contains(value) {
            return titleTextFollows(line, number: arabic)
        }
        return leadingRoman(in: line) != nil
    }

    private static let sentenceOpener = #"(?i)^(let|if|we|suppose|assume|since|then|clearly|hence|thus|therefore|now|next|indeed|moreover|however|where|when|because|it|this|note|recall|consequently|furthermore|also)\b"#
    // A line past eight words picks up footnotes and numbered sentences that a
    // short title does not. "In the terminology" and "For a sample source" are
    // those; they are not headings.
    private static let longTitleOpener = #"(?i)^(let|if|we|suppose|assume|since|then|clearly|hence|thus|therefore|now|next|indeed|moreover|however|where|when|because|it|this|note|recall|consequently|furthermore|also|in|as|our|for|to|by|from)\b"#
    private static let longTitleVerb = #"(?i)\b(is|are|was|were|be|been)\b"#
    private static let nameThenComma = #"^[A-Z]\w+\s+[A-Z]\w+,"#

    /// "2.4. Small cases. Let G be a graph" is the heading "2.4. Small cases".
    /// "2.4. Let us check the axiom. For any x" is a numbered sentence.
    private static func runInTitle(_ line: String) -> String? {
        let pattern = #"^\s*(\d+(?:\.\d+)+)\.\s+([A-Z][^.=]{1,80}?)\.\s+\S"#
        guard let match = firstMatch(line, pattern: pattern), match.count == 3 else { return nil }
        let title = match[2]
        let words = title.split(whereSeparator: \.isWhitespace)
        guard (1...12).contains(words.count), lineMatches(title, pattern: sentenceOpener) == false else { return nil }
        return "\(match[1]). \(title)"
    }

    /// A heading that is only a title and runs past eight words.
    /// A bibliography line opening "Ada Lovelace," is not one.
    private static func longBareTitle(_ line: String) -> String? {
        let stripped = line.trimmingCharacters(in: .whitespaces)
        let words = stripped.split(whereSeparator: \.isWhitespace)
        guard (9...16).contains(words.count) else { return nil }
        guard lineMatches(stripped, pattern: #"^\s*\d+(?:\.\d+)*\.\s+[A-Z]"#) else { return nil }
        guard lineMatches(stripped, pattern: #"[;:?!=()\[\]]"#) == false else { return nil }
        guard let restRange = stripped.range(of: #"^\s*\d+(?:\.\d+)*\.\s+"#, options: .regularExpression) else { return nil }
        let rest = String(stripped[restRange.upperBound...])
        guard lineMatches(rest, pattern: sentenceOpener) == false else { return nil }
        guard lineMatches(rest, pattern: nameThenComma) == false else { return nil }
        guard stripped.hasSuffix(".") == false else { return nil }
        return stripped
    }

    private static let sectionNumberLine = #"^(?:§\s*)?(\d+(?:\.\d+){0,2})\.?$"#

    /// The line after an emphasized section number is the title, not a proof step.
    private static func splitHeadingTitle(_ text: String) -> Bool {
        let stripped = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty, stripped.count <= 160 else { return false }
        guard lineMatches(stripped, pattern: sectionNumberLine) == false else { return false }
        guard stripped.first?.isUppercase == true else { return false }
        let words = stripped.split(whereSeparator: \.isWhitespace)
        guard (1...16).contains(words.count) else { return false }
        guard lineMatches(stripped, pattern: #"[A-Za-z]{4,}"#) else { return false }
        guard lineMatches(stripped, pattern: sentenceOpener) == false else { return false }
        let letters = stripped.filter(\.isLetter)
        if !letters.isEmpty, letters.filter(\.isUppercase).count * 5 > letters.count * 4, words.count <= 6 {
            return false
        }
        return true
    }

    /// Every component of a dotted section number is a small index.
    /// "6.2" is one. "1.518665" is a table entry.
    private static func sectionComponentsOk(_ number: String) -> Bool {
        let parts = number.split(separator: ".")
        guard (1...3).contains(parts.count) else { return false }
        for part in parts {
            guard let value = Int(part), (1...40).contains(value) else { return false }
        }
        return true
    }

    /// The line after a dotted section number is a title, not a sentence.
    /// "Γ(X) = 0" and "Introduction" are titles. "The estimate follows from
    /// the bound" is a sentence, and "D-rings and D-rings" is a contents
    /// entry. A long lowercase word is what those two have and a formula does not.
    private static func compactHeadingTitle(_ text: String) -> Bool {
        let stripped = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty, stripped.count <= 80 else { return false }
        guard lineMatches(stripped, pattern: sectionNumberLine) == false else { return false }
        guard lineMatches(stripped, pattern: #"(\.\s*){3,}"#) == false else { return false }
        guard lineMatches(stripped, pattern: sentenceOpener) == false else { return false }
        let words = stripped.split(whereSeparator: \.isWhitespace)
        guard (1...8).contains(words.count), let first = stripped.first else { return false }
        let ascii = first.unicodeScalars.allSatisfy(\.isASCII)
        if ascii {
            guard first.isLetter && first.isUppercase else { return false }
        } else if first.isLetter == false {
            return false
        }
        let separators = Set<Character>(["-", "‐", "‑", "–", "—", "/"])
        for word in words {
            for part in word.split(whereSeparator: { separators.contains($0) }) {
                let letters = part.filter { $0.isASCII && $0.isLetter }
                if letters.count >= 4, letters.allSatisfy(\.isLowercase) {
                    return false
                }
            }
        }
        return true
    }

    /// Join "1." and "Introduction" when both lines are emphasized.
    /// A dotted number such as "3.2." also keeps a formula on the next line
    /// when neither line is bold: the title is the formula, not a proof step.
    /// A bare "3." still needs emphasis, so a page number and an enumerated
    /// step stay prose.
    private static func logicalLines(_ text: String, bold: [Bool], italic: [Bool]) -> [String] {
        let raw = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        func flag(_ flags: [Bool], _ index: Int) -> Bool {
            index < flags.count ? flags[index] : false
        }
        var joined: [String] = []
        var index = 0
        while index < raw.count {
            let line = raw[index].trimmingCharacters(in: .whitespaces)
            let number = firstMatch(line, pattern: sectionNumberLine)
            let captured = (number?.count ?? 0) > 1 ? number?[1] : nil
            let dotted = captured?.contains(".") ?? false
            let emphasized = flag(bold, index) || (flag(italic, index) && dotted)
            let head = Int(captured?.split(separator: ".").first.map(String.init) ?? "")
            if let captured, let head, (1...40).contains(head) {
                var next = index + 1
                while next < raw.count, raw[next].trimmingCharacters(in: .whitespaces).isEmpty {
                    next += 1
                }
                if next < raw.count {
                    let title = raw[next]
                    let nextEmphasized = flag(bold, next) || flag(italic, next)
                    let keepEmphasized = emphasized && nextEmphasized && splitHeadingTitle(title)
                    let keepFormula = dotted && line.hasSuffix(".") && sectionComponentsOk(captured) && compactHeadingTitle(title)
                    if keepEmphasized || keepFormula {
                        let tag = line.hasSuffix(".") ? line : "\(captured)."
                        joined.append("\(tag) \(title.trimmingCharacters(in: .whitespaces))")
                        index = next + 1
                        continue
                    }
                }
            }
            joined.append(raw[index])
            index += 1
        }
        return joined
    }

    private static func pageSnapshot(for page: PDFPage, pageIndex: Int) -> AskPageSnapshot? {
        if let attributed = page.attributedString, attributed.length > 0 {
            let lines = emphasisLines(in: attributed)
            guard !lines.text.isEmpty else { return nil }
            return AskPageSnapshot(
                pageIndex: pageIndex,
                text: lines.text,
                lineBold: lines.bold,
                lineItalic: lines.italic
            )
        }
        guard let text = page.string, !text.isEmpty else { return nil }
        return AskPageSnapshot(pageIndex: pageIndex, text: text)
    }

    /// Emphasis of the first glyph on each visual line.
    private static func emphasisLines(in attributed: NSAttributedString) -> (text: String, bold: [Bool], italic: [Bool]) {
        let raw = attributed.string as NSString
        var texts: [String] = []
        var bold: [Bool] = []
        var italic: [Bool] = []
        var location = 0
        while location <= raw.length {
            let rest = NSRange(location: location, length: raw.length - location)
            let newline = raw.range(of: "\n", options: [], range: rest)
            let end = newline.location == NSNotFound ? raw.length : newline.location
            let lineRange = NSRange(location: location, length: max(0, end - location))
            let traits = firstGlyphTraits(in: attributed, range: lineRange)
            texts.append(raw.substring(with: lineRange))
            bold.append(traits.bold)
            italic.append(traits.italic)
            if newline.location == NSNotFound { break }
            location = newline.location + newline.length
        }
        return (texts.joined(separator: "\n"), bold, italic)
    }

    private static func firstGlyphTraits(in attributed: NSAttributedString, range: NSRange) -> (bold: Bool, italic: Bool) {
        guard range.length > 0 else { return (false, false) }
        let raw = attributed.string as NSString
        var offset = 0
        while offset < range.length {
            let character = raw.character(at: range.location + offset)
            if character != 32, character != 9 { break }
            offset += 1
        }
        guard offset < range.length else { return (false, false) }
        let font = attributed.attribute(.font, at: range.location + offset, effectiveRange: nil) as? NSFont
        let traits = font?.fontDescriptor.symbolicTraits ?? []
        return (traits.contains(.bold), traits.contains(.italic))
    }

    private static func headingLine(_ line: String) -> String? {
        let stripped = line.trimmingCharacters(in: .whitespaces)
        guard !stripped.isEmpty else { return nil }
        if let peeled = runInTitle(stripped), matchesHeadingLine(peeled) {
            return peeled
        }
        if let longTitle = longBareTitle(stripped), opensWithSectionTitle(longTitle) {
            return longTitle
        }
        if matchesHeadingLine(stripped) {
            return stripped
        }
        return nil
    }

    private static func lineMatches(_ text: String, pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    /// Captures from the first match, including the whole match at index 0.
    private static func firstMatch(_ text: String, pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var groups: [String] = []
        for index in 0..<match.numberOfRanges {
            let range = match.range(at: index)
            guard range.location != NSNotFound, let swift = Range(range, in: text) else { return nil }
            groups.append(String(text[swift]))
        }
        return groups
    }

    /// The text after the number opens the title. "4. Block-sum" and
    /// "3.2. Γ(X) = 0" do. "4 be the" and "1 + z" do not. A formula may
    /// start with a lowercase Greek letter; an ASCII word has to be capitalised.
    private static func titleTextFollows(_ line: String, number: String) -> Bool {
        var rest = line.trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("§") {
            rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        guard rest.hasPrefix(number) else { return false }
        rest = String(rest.dropFirst(number.count))
        if rest.hasPrefix(".") {
            rest = String(rest.dropFirst())
        }
        rest = rest.trimmingCharacters(in: .whitespaces)
        guard let first = rest.first else { return false }
        let ascii = first.unicodeScalars.allSatisfy(\.isASCII)
        if ascii {
            return first.isLetter && first.isUppercase
        }
        // "3.2. Γ(X) = 0" is a subsection title. "8 ζ(1) − ζ(2)" is a formula
        // on its own, and a bare integer does not make it a section.
        return number.contains(".") && first.isLetter
    }

    private static func isTitleLine(_ line: String) -> Bool {
        let words = line.split(whereSeparator: \.isWhitespace)
        // Nine to twelve words still names a section when the line is a title.
        // "2 Analyzing the local shape of the Lp(s, chi)" is one. A numbered
        // sentence and a bibliography line are not, so that band is filtered.
        guard (1...12).contains(words.count) else { return false }
        let stripped = line.trimmingCharacters(in: .whitespaces)
        if stripped.hasSuffix("?") || stripped.hasSuffix("!") { return false }
        // amsart prints "3.1. From somewhere." The period closes the heading.
        // "2 Integrals appear here." has no period after the opening number.
        if stripped.hasSuffix(".") {
            let closes = line.range(
                of: #"^\s*\d+(?:\.\d+)*\.\s+\S"#,
                options: .regularExpression
            ) != nil
            if !closes { return false }
        }
        guard words.count > 8 else { return true }
        let body = stripped.hasSuffix(".") ? String(stripped.dropLast()) : stripped
        let rest = titleRest(body)
        if lineMatches(rest, pattern: longTitleOpener) || lineMatches(rest, pattern: nameThenComma) {
            return false
        }
        if commaOutsideParentheses(rest) || lineMatches(rest, pattern: longTitleVerb) {
            return false
        }
        let first = rest.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        if first.filter(\.isLetter).count < 3 { return false }
        guard let head = firstMatch(stripped, pattern: #"^\s*(\d+)"#),
              head.count > 1,
              let value = Int(head[1]),
              (1...40).contains(value) else {
            return false
        }
        return true
    }

    /// The words after the section number. "6.1 Distribution of values" gives
    /// "Distribution of values".
    private static func titleRest(_ line: String) -> String {
        let pattern = #"^\s*(?:§\s*)?\d+(?:\.\d+)*\.?\s+"#
        guard let range = line.range(of: pattern, options: .regularExpression) else {
            return line.trimmingCharacters(in: .whitespaces)
        }
        return String(line[range.upperBound...])
    }

    /// A comma inside "(s, chi)" is mathematics. A comma outside it is a list.
    private static func commaOutsideParentheses(_ text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: #"\([^)]*\)"#) else {
            return text.contains(",")
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        let stripped = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        return stripped.contains(",")
    }

    private static func headingRank(_ title: String) -> Int {
        let lower = title.lowercased()
        if lower.range(of: #"(?i)\bpart\b"#, options: .regularExpression) != nil { return 0 }
        if lower.range(of: #"(?i)\b(?:chapter|chap\.?|ch\.?)\b"#, options: .regularExpression) != nil { return 1 }
        if let number = leadingNumber(in: title, dotted: true) ?? leadingNumber(in: title, dotted: false) {
            return number.split(separator: ".").count + 1
        }
        return 6
    }

    private static func displayLabel(_ title: String, kind: StructuralQuery.Kind? = nil) -> String? {
        var cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = cleaned.replacingOccurrences(of: #"\s*\.{2,}\s*\d*$"#, with: "", options: .regularExpression)
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.hasPrefix("§") { return cleaned }
        let treatAsSection = kind == .section || leadingNumber(in: cleaned, dotted: true) != nil
        if treatAsSection, cleaned.first?.isNumber == true {
            return "§\(cleaned)"
        }
        return cleaned
    }

    private static func contentsEntry(_ line: String) -> (title: String, printedPage: Int)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let regex = try? NSRegularExpression(pattern: #"^(.{3,90}?)(?:\s*\.{2,}|\s{2,})\s*(\d{1,4})\s*$"#) else {
            return nil
        }
        let ns = trimmed as NSString
        guard let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
              let titleRange = Range(match.range(at: 1), in: trimmed),
              let pageRange = Range(match.range(at: 2), in: trimmed),
              let page = Int(trimmed[pageRange]) else { return nil }
        let title = trimmed[titleRange].trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        return (title, page)
    }

    private static func number(in title: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = title as NSString
        guard let match = regex.firstMatch(in: title, range: NSRange(location: 0, length: ns.length)),
              let range = Range(match.range(at: 1), in: title) else { return nil }
        return canonicalNumber(String(title[range]))
    }

    private static func leadingNumber(in title: String, dotted: Bool) -> String? {
        let pattern = dotted
            ? #"^\s*§?\s*(\d+(?:\.\d+)+)(?!\.\d)\b"#
            : #"^\s*(\d+)(?!\.\d)(?:\s|\.(?!\d)|$)"#
        return number(in: title, pattern: pattern)
    }

    private static func leadingRoman(in title: String) -> String? {
        number(in: title, pattern: #"^\s*([IVXLCDM]+)(?=\s|\.|$)"#)
    }

    private static func canonicalNumber(_ raw: String) -> String? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if token.range(of: #"^\d+(?:\.\d+)*$"#, options: .regularExpression) != nil {
            return token
        }
        if let value = romanValue(token) {
            return String(value)
        }
        return nil
    }

    private static func romanValue(_ token: String) -> Int? {
        let map: [Character: Int] = ["I": 1, "V": 5, "X": 10, "L": 50, "C": 100, "D": 500, "M": 1000]
        let letters = token.uppercased()
        guard !letters.isEmpty, letters.allSatisfy({ map[$0] != nil }) else { return nil }
        var total = 0
        var previous = 0
        for character in letters.reversed() {
            let value = map[character] ?? 0
            if value < previous {
                total -= value
            } else {
                total += value
                previous = value
            }
        }
        return (1...40).contains(total) ? total : nil
    }

    private static func prose(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func clipped(_ text: String, to budget: Int) -> String {
        guard text.count > budget else { return text }
        return String(text.prefix(max(0, budget)))
    }

    private static func outlineNodes(_ outline: PDFOutline?, document: PDFDocument) -> [AskOutlineNode] {
        guard let outline else { return [] }
        return (0..<outline.numberOfChildren).compactMap { index in
            guard let child = outline.child(at: index) else { return nil }
            return AskOutlineNode(
                title: child.label ?? "",
                pageIndex: pageIndex(of: child, in: document),
                children: outlineNodes(child, document: document)
            )
        }
    }

    private static func pageIndex(of outline: PDFOutline, in document: PDFDocument) -> Int {
        let destination = outline.destination ?? (outline.action as? PDFActionGoTo)?.destination
        guard let page = destination?.page else { return -1 }
        let index = document.index(for: page)
        return index == NSNotFound ? -1 : index
    }
}
