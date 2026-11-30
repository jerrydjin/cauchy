import Foundation
import FoundationModels
import PDFKit

enum ReferenceIndexBuildError: LocalizedError {
    case documentUnavailable
    case noExtractableText
    case unparseableResponse

    var errorDescription: String? {
        switch self {
        case .documentUnavailable:
            "Could not read the PDF for reference indexing."
        case .noExtractableText:
            "This PDF has no searchable text, and local OCR found no reliable numbered reference labels. Inspect the original pages instead."
        case .unparseableResponse:
            "The model's response could not be parsed."
        }
    }
}

struct LLMPageReferenceResponse: Codable, Equatable {
    struct Item: Codable, Equatable {
        let kind: String
        let number: String
        let formattedBody: String
        let name: String?

        init(kind: String, number: String, formattedBody: String, name: String? = nil) {
            self.kind = kind
            self.number = number
            self.formattedBody = formattedBody
            self.name = name
        }

        enum CodingKeys: String, CodingKey {
            case kind
            case number
            case formattedBody = "formatted_body"
            case name
        }
    }

    let references: [Item]
}

enum LLMReferenceIndexResponseParser {
    static func parse(_ raw: String) throws -> LLMPageReferenceResponse {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = candidateJSONStrings(from: trimmed)

        var lastError: Error?
        for candidate in candidates {
            // Models write `\notin` with one backslash. JSONDecoder would
            // treat that `\n` as a newline and store the damage. Double the
            // backslash of a known command first, so the decoded body contains
            // the command. A `\n` that is not a command stays a newline.
            let protected = escapingLaTeXCommands(in: candidate)
            guard let data = protected.data(using: .utf8) else { continue }
            do {
                return try JSONDecoder().decode(LLMPageReferenceResponse.self, from: data)
            } catch {
                lastError = error
            }
        }

        throw lastError ?? ParserError.noJSONObjectFound
    }

    enum ParserError: Error {
        case noJSONObjectFound
    }

    private static func candidateJSONStrings(from text: String) -> [String] {
        var candidates: [String] = []
        if text.hasPrefix("{") {
            candidates.append(text)
        }

        // Find balanced JSON objects rather than greedily taking everything
        // between the first and last brace. This tolerates prose, fenced JSON,
        // braces inside strings, and a model emitting a corrected second object.
        var objectStart: String.Index?
        var depth = 0
        var isInString = false
        var isEscaped = false
        for index in text.indices {
            let character = text[index]
            if isInString {
                if isEscaped {
                    isEscaped = false
                } else if character == "\\" {
                    isEscaped = true
                } else if character == "\"" {
                    isInString = false
                }
                continue
            }

            if character == "\"" {
                isInString = true
            } else if character == "{" {
                if depth == 0 { objectStart = index }
                depth += 1
            } else if character == "}", depth > 0 {
                depth -= 1
                if depth == 0, let start = objectStart {
                    let end = text.index(after: index)
                    candidates.append(String(text[start..<end]))
                    objectStart = nil
                }
            }
        }

        let normalized = AssistantResponseNormalizer.normalize(text)
        if normalized != text, normalized.hasPrefix("{") {
            candidates.append(normalized)
        }

        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    /// Inside JSON strings, a backslash that begins a known LaTeX command is
    /// written as `\\command` so `JSONDecoder` keeps the command. `\\` that
    /// is already escaped is left alone. `\nMoreover` is not a command, so
    /// that `\n` stays the newline escape.
    static func escapingLaTeXCommands(in json: String) -> String {
        var output = ""
        output.reserveCapacity(json.count + 16)
        var index = json.startIndex
        var inString = false
        while index < json.endIndex {
            let character = json[index]
            if !inString {
                output.append(character)
                if character == "\"" { inString = true }
                index = json.index(after: index)
                continue
            }
            if character == "\"" {
                output.append(character)
                inString = false
                index = json.index(after: index)
                continue
            }
            if character != "\\" {
                output.append(character)
                index = json.index(after: index)
                continue
            }
            let next = json.index(after: index)
            guard next < json.endIndex else {
                output.append(character)
                break
            }
            let escaped = json[next]
            if escaped == "\\" || escaped == "\"" || escaped == "/" {
                output.append("\\")
                output.append(escaped)
                index = json.index(after: next)
                continue
            }
            if escaped == "u", let unicodeEnd = unicodeEscapeEnd(in: json, from: next) {
                output.append(contentsOf: json[index..<unicodeEnd])
                index = unicodeEnd
                continue
            }
            if escaped.isLetter {
                var end = next
                while end < json.endIndex, json[end].isLetter {
                    end = json.index(after: end)
                }
                let name = String(json[next..<end])
                if ReferencePreviewPresentation.knownMathCommands.contains(name) {
                    output.append("\\\\")
                    output.append(name)
                    index = end
                    continue
                }
                if "bfnrt".contains(escaped) {
                    output.append("\\")
                    output.append(escaped)
                    index = json.index(after: next)
                    continue
                }
            }
            // `\{` and the other LaTeX characters JSON does not recognise.
            output.append("\\\\")
            output.append(escaped)
            index = json.index(after: next)
        }
        return output
    }

    private static func unicodeEscapeEnd(in text: String, from u: String.Index) -> String.Index? {
        var index = text.index(after: u)
        for _ in 0..<4 {
            guard index < text.endIndex, text[index].isHexDigit else { return nil }
            index = text.index(after: index)
        }
        return index
    }
}

struct PageIndexPayload: Sendable {
    /// Verbatim PDF text used for auditable evidence excerpts.
    let sourceText: String
    /// Normalized text sent to the model and used for defensive grounding.
    let pageText: String
    let pageImagePNG: Data?
    /// Original-page horizontal positions of syntactic equation labels, keyed
    /// by UTF-16 offset in `sourceText`. PDF geometry distinguishes a printed
    /// right-margin equation number from an inline cite or proof-step number.
    let equationLabelX: [Int: Double]
    /// Verbatim text of the following PDF page. A statement label that is the
    /// last line of this page keeps the statement that starts there.
    let followingPageText: String
}

enum LLMReferenceIndexSupport {
    static func equationLabelPositions(in sourceText: String, on page: PDFPage) -> [Int: Double] {
        guard page.string == sourceText else { return [:] }
        let pageBounds = page.bounds(for: .mediaBox)
        guard pageBounds.width > 0 else { return [:] }
        var positions: [Int: Double] = [:]
        for match in ReferenceDetector.allReferences(in: sourceText)
            where match.reference.kind == .equation {
            let start = match.range.lowerBound.utf16Offset(in: sourceText)
            let end = match.range.upperBound.utf16Offset(in: sourceText)
            guard let selection = page.selection(for: NSRange(location: start, length: end - start)) else {
                continue
            }
            let rect = selection.bounds(for: page)
            guard !rect.isEmpty, pageBounds.contains(rect) else { continue }
            positions[start] = Double((rect.minX - pageBounds.minX) / pageBounds.width)
        }
        return positions
    }

    static func preprocessPageText(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return LaTeXFormatter.format(trimmed)
    }

    static func shouldUseVision(cloudVisionAvailable: Bool, pageImagePNG: Data?) -> Bool {
        cloudVisionAvailable && pageImagePNG != nil
    }

    /// Scanners sometimes leave only a page number or short watermark in the
    /// PDF text layer. Treat that as image-only unless the text already
    /// contains a declaration Cauchy can ground exactly.
    static func shouldUseOCRFallback(
        sourceText: String,
        equationLabelX: [Int: Double] = [:]
    ) -> Bool {
        let trimmed = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        guard trimmed.utf16.count < 80 else { return false }
        return declarationMatches(in: sourceText, equationLabelX: equationLabelX).isEmpty
    }

    /// Table-of-contents pages list every "Definition 6.1"-style heading with a
    /// page number and no body; models (the on-device one especially) extract
    /// them as real references. Detect such pages structurally and skip the
    /// model call entirely.
    static func isLikelyTableOfContents(_ pageText: String) -> Bool {
        let lines = pageText
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count >= 5 else { return false }

        let headerWords: Set<String> = ["contents", "table of contents", "index"]
        if lines.prefix(3).contains(where: { headerWords.contains($0.lowercased()) }) {
            return true
        }

        // "6.1. Compact spaces . . . . 34" — dot leaders or a numbered heading
        // that ends in a bare page number.
        let tocLike = lines.filter { line in
            line.range(of: #"(\.\s*){3,}\d+$"#, options: .regularExpression) != nil ||
                line.range(of: #"^\d+(\.\d+)*\.?\s+\D.*\s\d{1,3}$"#, options: .regularExpression) != nil
        }.count
        return tocLike >= 8 || Double(tocLike) / Double(lines.count) >= 0.4
    }

    /// A contents list is not indexed. The article under a short list is.
    /// Heading search still treats the page as contents, so a line in the list
    /// does not answer a section question. The statement under the list does.
    static func shouldIndexStatements(in pageText: String) -> Bool {
        let trimmed = pageText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        if !isLikelyTableOfContents(trimmed) { return true }
        let lines = trimmed
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let headerWords: Set<String> = ["contents", "table of contents", "index"]
        guard lines.prefix(3).contains(where: { headerWords.contains($0.lowercased()) }) else {
            return false
        }
        let prose = lines.filter { $0.split(whereSeparator: \.isWhitespace).count >= 12 }.count
        return prose >= 2
    }

    /// Returns display-ready body, optionally using one repaired candidate.
    static func finalizeReferenceBody(normalized: String, repaired: String?) -> String? {
        if !ReferenceFormattingHeuristics.hasDanglingMathEnding(normalized),
           ReferenceFormattingHeuristics.isMostlyValidLaTeX(normalized) {
            return normalized
        }

        guard let repaired else { return nil }
        let fixed = AssistantResponseNormalizer.normalize(repaired)
        guard !fixed.isEmpty,
              !ReferenceFormattingHeuristics.hasDanglingMathEnding(fixed),
              ReferenceFormattingHeuristics.isMostlyValidLaTeX(fixed) else {
            return nil
        }
        return fixed
    }

    static func merge(
        _ indexed: IndexedReference,
        into results: inout [ReferenceKey: IndexedReference]
    ) {
        let key = indexed.reference.key
        if let existing = results[key] {
            // A later citation or proof discussion must not displace the
            // original statement merely because its transcription is longer.
            if indexed.pageIndex < existing.pageIndex ||
                (indexed.pageIndex == existing.pageIndex && indexed.formattedBody.count > existing.formattedBody.count) {
                results[key] = indexed
            }
        } else {
            results[key] = indexed
        }
    }

    /// Model output is allowed into the index only when its type and number
    /// occur in the source page. This is deliberately stricter than the prompt:
    /// prompts reduce hallucinations, while this check prevents storing them.
    static func isGrounded(kind: ReferenceKind, number: String, in pageText: String) -> Bool {
        ReferenceDetector.allReferences(in: pageText).contains {
            $0.reference.kind == kind && $0.reference.number == number
        }
    }

    /// The parenthetical printed on the declaration, as in "Lemma 2.4 (Zorn)".
    static func printedStatementName(
        after match: DetectedReferenceMatch,
        in sourceText: String
    ) -> String? {
        let after = sourceText[match.range.upperBound...]
        guard let open = after.firstIndex(where: { !$0.isWhitespace }), after[open] == "(" else { return nil }
        let bodyStart = after.index(after: open)
        guard let close = after[bodyStart...].firstIndex(of: ")") else { return nil }
        let name = after[bodyStart..<close].trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...80).contains(name.count),
              name.contains(where: \.isLetter),
              name.first?.isNumber != true else { return nil }
        return name
    }

    static func groundedName(_ name: String?, in pageText: String) -> String? {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return pageText.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == nil
            ? nil
            : trimmed
    }

    /// Deterministic declaration candidates used as a guardrail around the
    /// model. A model may format a statement, but it may not promote an ordinary
    /// citation into the index. A named declaration starts a line: punctuation,
    /// a capitalised statement, or the statement on the next line. A number-first
    /// heading such as "6.1 Definition." is the same shape. Equations require
    /// equation-like content on the numbered line, a dotted tag on its own line,
    /// or a short display on one of the next four lines. A bare tag at the end
    /// of a prose sentence is not an equation. Neither is a number whose line
    /// continues as a sentence, or a bare integer between two integer lines.
    static func declarationMatches(
        in sourceText: String,
        equationLabelX: [Int: Double] = [:],
        detectedReferences: [DetectedReferenceMatch]? = nil
    ) -> [DetectedReferenceMatch] {
        let detected = (detectedReferences ?? ReferenceDetector.allReferences(in: sourceText)).filter { match in
            let afterEnd = sourceText.index(
                match.range.upperBound,
                offsetBy: 180,
                limitedBy: sourceText.endIndex
            ) ?? sourceText.endIndex
            let beforeStart = sourceText.index(
                match.range.lowerBound,
                offsetBy: -180,
                limitedBy: sourceText.startIndex
            ) ?? sourceText.startIndex
            let after = sourceText[match.range.upperBound..<afterEnd]
            let before = sourceText[beforeStart..<match.range.lowerBound]
            let lineStart = before.lastIndex(of: "\n").map { before.index(after: $0) }
                ?? before.startIndex
            let prefix = before[lineStart...].trimmingCharacters(in: .whitespacesAndNewlines)

            if match.reference.kind == .figure {
                // A caption is a line-start label followed by a separator and
                // title. "Fig. 2a." or "Figure 3a shows..." is a panel cite.
                guard prefix.isEmpty,
                      sourceText[match.range].last?.isNumber == true else { return false }
                let lineEnd = after.firstIndex(of: "\n") ?? after.endIndex
                let remainder = after[..<lineEnd]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard let separator = remainder.first,
                      "|:.–—".contains(separator) else { return false }
                let title = remainder.dropFirst()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return title.count >= 8 && title.contains(where: \.isLetter)
            }

            if match.reference.kind != .equation {
                guard prefix.isEmpty else { return false }
                return isLineStartStatement(after)
            }

            // "Equation 4" is a reference to a tag, not the tag. The parenthesis
            // is what a reader sees printed at the margin.
            if !sourceText[match.range].contains("(") { return false }
            let lineEnd = after.firstIndex(of: "\n") ?? after.endIndex
            let suffix = after[..<lineEnd].trimmingCharacters(in: .whitespacesAndNewlines)
            let matchOffset = match.range.lowerBound.utf16Offset(in: sourceText)
            let labelX = equationLabelX[matchOffset]
            let citationWords = ["by", "see", "using", "from", "equation", "eq."]
            let lowerPrefix = prefix.lowercased()
            if citationWords.contains(where: { lowerPrefix.hasSuffix($0) }) { return false }

            // A printed equation label is separated from the expression. Do
            // not reinterpret function arguments or evaluations such as γ₁(0)
            // merely because the surrounding line also contains an equals sign.
            if let precedingCharacter = sourceText[..<match.range.lowerBound].last,
               !precedingCharacter.isWhitespace {
                return false
            }

            // Numbered proof steps such as "(1) f ∈ W" can look like an
            // equation in the text layer. A bare integer with the item to its
            // right is one of those steps, including when the number sits at
            // the left of the text block. A dotted label such as (1.10) and a
            // right-margin equation number stay eligible, as does a number
            // that occupies the line by itself.
            if Int(match.reference.number) != nil, !suffix.isEmpty,
               (labelX ?? 0) < 0.78 {
                return false
            }

            // A label is the formula's number. The rest of its line is empty
            // (a period still counts as empty) or is that formula. A sentence
            // that continues past the number, and a bare integer between two
            // integer lines, is not a label.
            if equationNumberIsNotALabel(
                number: match.reference.number,
                prefix: String(prefix),
                suffix: String(suffix),
                sourceText: sourceText,
                matchStart: match.range.lowerBound,
                matchEnd: match.range.upperBound
            ) {
                // "(5.2) Φ(1)" is the tag; the relation is on the next line.
                // "(2.52) respectively …" and "(H.2) Let f" are prose.
                if match.reference.number.contains("."), prefix.isEmpty, !suffix.isEmpty,
                   suffix.range(of: #"[A-Za-z]{3,}"#, options: .regularExpression) == nil,
                   followingLineIsDisplay(sourceText, after: match.range.upperBound) {
                    return true
                }
                return false
            }

            // ", (2.18)", "0. (5.9)", and a formula with no "=" still end in
            // the tag. A sentence and a table cell do not. The scorecard
            // port uses the same test.
            if match.reference.number.contains("."), suffix.isEmpty,
               prefixIsFormulaFragment(String(prefix)) {
                return true
            }

            // A bare tag uses that fragment test when a period closes the
            // formula ("f(x) + g(x). (4)"). The period alone is not enough:
            // "1. (2)" is a note, and "(2025)" after a title is a year.
            // The scorecard port uses the same test.
            if Int(match.reference.number) != nil, !isCalendarYear(match.reference.number),
               suffix.isEmpty, prefix.hasSuffix("."),
               prefixIsFormulaFragment(String(prefix)),
               prefix.contains(where: isFormulaSymbol) {
                return true
            }

            // Operators such as a bare hyphen are too common in prose and
            // bibliographies. These stronger signals distinguish a display
            // equation from citation years such as “(2019)”. A strict
            // inequality is the same relation as “≤” and “≥” when the text
            // layer prints “<” or “>”.
            let mathSignals = ["=", "<", ">", "≤", "≥", "≠", "≈", "∈", "∉", "⊂", "⊆", "→", "⇒", "∑", "∂", "√", "∞", "∫"]
            // PDF text can place a genuine label after its formula on the
            // same line, or on a line of its own. Do not borrow math symbols
            // from neighbouring lines to legitimize an inline citation near
            // the right margin (e.g. "the IVP (1.1)" before a formula).
            let nearbyDisplay: String
            if prefix.isEmpty, suffix.isEmpty {
                nearbyDisplay = String(before.suffix(180)) + String(after.prefix(180))
            } else {
                nearbyDisplay = prefix + suffix
            }
            let displayOperators = ["=", "<", ">", "≤", "≥", "≠", "≈", "⇒", "∑", "∫"]
            let bare = Int(match.reference.number) != nil
            // A bare "(1)" at the right margin of a prose sentence is a cross
            // reference that happened to wrap there. A tag after a short
            // formula ("A = B + C (4)") still is.
            if let labelX, labelX >= 0.78,
               displayOperators.contains(where: nearbyDisplay.contains) {
                // An own-line tag has an empty prefix; its formula sits on a
                // neighbour line. A nonempty prefix has to be that formula,
                // not the sentence that cites the number.
                if !bare || prefix.isEmpty || prefixIsDisplayTag(String(prefix)) {
                    return true
                }
            }
            if prefix.isEmpty, !suffix.isEmpty,
               mathSignals.contains(where: suffix.contains) {
                return true
            }
            if suffix.isEmpty {
                let recentPrefix = String(prefix.suffix(80))
                let labelMath = ["=", "<", ">", "≤", "≥", "≠", "≈", "⇒", "∑", "∫"]
                if prefix.split(whereSeparator: \.isWhitespace).count <= 10,
                   labelMath.contains(where: recentPrefix.contains) {
                    // "λ = 1 ⇒ (1) and (2)" is a list of references.
                    // "x = y + z (7)" is a tag.
                    if !bare || prefixIsDisplayTag(String(prefix)) {
                        return true
                    }
                }
            }

            let matchedText = sourceText[match.range]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let fullLineStart = sourceText[..<match.range.lowerBound].lastIndex(of: "\n")
                .map { sourceText.index(after: $0) } ?? sourceText.startIndex
            let fullLineEnd = sourceText[match.range.upperBound...].firstIndex(of: "\n")
                ?? sourceText.endIndex
            let fullLine = sourceText[fullLineStart..<fullLineEnd]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard fullLine == matchedText else { return false }

            // A dotted tag alone on a line is the equation number. Enumerated
            // items are bare integers, and a math font often extracts no "=".
            // #24 kept the tag only when the previous line was a short formula,
            // which dropped a tag under a diagram. The scorecard port accepts
            // every dotted own-line tag.
            if match.reference.number.contains(".") {
                return true
            }
            // "(7a)" alone on a line is equation 7 when another part letter is
            // printed. The detector only emits that tag in that case, so a
            // lone "(1a)" never reaches here.
            if fullLine.range(of: #"^\(\s*\d+[a-z]\s*\)$"#, options: .regularExpression) != nil {
                return true
            }

            // A bare number alone on a line is still not an equation when the
            // text layer split a subscript ("E[R" / "(1)" / "x") or wrapped a
            // list item ("I." / "(2)" / "R√"). A formula on the next line stays.
            if bareOwnLineIsFragment(
                number: match.reference.number,
                labelX: labelX,
                sourceText: sourceText,
                matchStart: match.range.lowerBound,
                matchEnd: match.range.upperBound
            ) {
                return false
            }

            let displayStart = sourceText.index(
                match.range.lowerBound,
                offsetBy: -600,
                limitedBy: sourceText.startIndex
            ) ?? sourceText.startIndex
            let precedingDisplay = sourceText[displayStart..<match.range.lowerBound]
            if mathSignals.contains(where: precedingDisplay.contains) {
                return true
            }
            // The text layer can put the formula on the next line:
            // "(1)\nxn+m xn = P(...)". A sentence that merely contains an
            // equals sign is not that formula.
            return followingLineIsDisplay(sourceText, after: match.range.upperBound)
        }
        return (detected + numberFirstDeclarations(in: sourceText))
            .sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// Declarations the source fallback stores. A candidate that only continues
    /// the previous line is not one of them: the text layer wrapped a sentence
    /// or split a symbol. `declarationMatches` still reports the candidate; the
    /// index does not open it.
    static func indexableDeclarationMatches(
        in sourceText: String,
        equationLabelX: [Int: Double] = [:]
    ) -> [DetectedReferenceMatch] {
        declarationMatches(in: sourceText, equationLabelX: equationLabelX).filter {
            !continuesPreviousLine($0, in: sourceText)
        }
    }

    /// "6.1 Definition." and "6.13 Theorem (Name)." Number-first headings use
    /// the same line-start test as "Definition 6.1."
    private static let numberFirstPattern = try! NSRegularExpression(
        pattern: ReferenceParsing.foldingLigatures(
            #"(?im)^[ \t]*(\d+(?:\.\d+)+)\.?\s+(theorem|lemma|proposition|corollary|definition|exercise|example|remark|proof)\b"#
        )
    )

    private static func numberFirstDeclarations(in sourceText: String) -> [DetectedReferenceMatch] {
        let nsRange = NSRange(sourceText.startIndex..<sourceText.endIndex, in: sourceText)
        return numberFirstPattern.matches(in: sourceText, range: nsRange).compactMap { match in
            guard let numberRange = Range(match.range(at: 1), in: sourceText),
                  let kindRange = Range(match.range(at: 2), in: sourceText),
                  let whole = Range(match.range, in: sourceText),
                  let kind = ReferenceKind.fromKeyword(String(sourceText[kindRange])) else {
                return nil
            }
            let after = sourceText[whole.upperBound...]
            guard isLineStartStatement(after) else { return nil }
            return DetectedReferenceMatch(
                reference: DetectedReference(kind: kind, number: String(sourceText[numberRange])),
                range: whole
            )
        }
    }

    /// A declaration starts the line. "Theorem 1.1 shows" and "Lemma 2.2, so"
    /// are mentions. Dot leaders ("Theorem 1.1 .... 12") are a contents entry.
    private static func isLineStartStatement(_ after: Substring) -> Bool {
        let lineEnd = after.firstIndex(of: "\n") ?? after.endIndex
        let rest = after[..<lineEnd].trimmingCharacters(in: .whitespaces)
        if rest.isEmpty {
            let remainder = after[lineEnd...]
            let following = remainder.split(whereSeparator: \.isNewline).first {
                !$0.trimmingCharacters(in: .whitespaces).isEmpty
            }.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            guard let first = following.first else { return false }
            return !first.isLowercase
        }
        let first = rest[rest.startIndex]
        if first == "," || first == ";" { return false }
        if first == "." {
            let next = rest.index(after: rest.startIndex)
            if next < rest.endIndex, rest[next] == "." { return false }
            return true
        }
        if first == ":" || first == "(" { return true }
        return first.isUppercase
    }

    /// Text before a dotted tag that ends the line is a formula, not prose.
    ///
    /// ", (2.18)" keeps the comma the text layer left in front of the tag.
    /// "0. (5.9)" and "f(x) - g(y). (3.8)" are the same shape when the formula
    /// has no equals sign. "25 (9.6)" is a table cell, "27 (10.3) 26 (11.2)"
    /// is a table row, and "cf. (1.2)" or "we conclude from (4.9)" is a citation.
    private static func prefixIsFormulaFragment(_ prefix: String) -> Bool {
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed.allSatisfy(\.isNumber) {
            return false
        }
        if trimmed.range(of: #"\b[a-z]{3,}\b"#, options: .regularExpression) != nil {
            return false
        }
        if trimmed.range(of: #"\(\s*\d"#, options: .regularExpression) != nil {
            return false
        }
        let hasAsciiLetter = trimmed.unicodeScalars.contains {
            (65...90).contains($0.value) || (97...122).contains($0.value)
        }
        if hasAsciiLetter && !trimmed.contains(where: isFormulaSymbol) {
            return false
        }
        return true
    }

    /// "(2025)" is a publication year. Equation numbers in this corpus are shorter.
    private static func isCalendarYear(_ number: String) -> Bool {
        guard number.count == 4, let year = Int(number) else { return false }
        return (1900...2099).contains(year)
    }

    /// A character other than an ASCII letter, digit, space, or `,.;:`.
    /// Greek letters and a leading comma's neighbours count; "cf." does not.
    private static func isFormulaSymbol(_ character: Character) -> Bool {
        for scalar in character.unicodeScalars {
            let value = scalar.value
            if value > 127 { return true }
            if (65...90).contains(value) || (97...122).contains(value) { continue }
            if (48...57).contains(value) { continue }
            if value == 32 || value == 9 { continue }
            if value == 46 || value == 44 || value == 59 || value == 58 { continue }
            return true
        }
        return false
    }

    /// Text before a bare tag is a short formula, not "… and" or a sentence.
    private static func prefixIsDisplayTag(_ prefix: String) -> Bool {
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix(",") || trimmed.hasSuffix(";") { return false }
        if let last = trimmed.split(whereSeparator: \.isWhitespace).last,
           last.lowercased() == "and" || last.lowercased() == "or" {
            return false
        }
        let operators = ["=", "<", ">", "≤", "≥", "≠", "≈", "⇒", "∑", "∫"]
        guard operators.contains(where: { prefix.contains($0) }) else { return false }
        let words = prefix.split(whereSeparator: { !$0.isLetter }).filter { $0.count >= 3 }
        return words.count <= 2
    }

    /// The previous line ends by naming whatever the next line is. "is" and
    /// "as" introduce a heading. A preposition attaches the next line to the
    /// sentence ("proof of", "required by").
    private static let lineEndPrepositions: Set<String> = [
        "of", "in", "by", "to", "for", "from", "with", "via", "into", "under",
        "over", "per", "on", "at", "through", "about", "between", "among",
        "after", "before", "during", "without", "within", "upon", "onto",
        "than", "versus", "vs", "vs.",
    ]

    /// A declaration candidate that is the rest of the previous line.
    ///
    /// "step 2 of" / "Lemma 7. Since..." is a wrapped mention. "B" / "(2)" /
    /// "n+1" is a superscript, even when the continuation contains "=".
    /// "(1)" under a one-digit row and before a control-character fence is a
    /// matrix cell. A heading after a blank line, and a tag whose next line
    /// is a formula ("x = y + z", "xn+mxn = P"), stay.
    private static func continuesPreviousLine(
        _ match: DetectedReferenceMatch,
        in text: String
    ) -> Bool {
        if match.reference.kind != .equation && match.reference.kind != .figure {
            guard linePrefix(before: match.range.lowerBound, in: text).isEmpty else { return false }
            let previous = adjacentLine(before: match.range.lowerBound, in: text)
            return !previous.isEmpty && endsWithPreposition(previous)
        }
        guard match.reference.kind == .equation,
              Int(match.reference.number) != nil,
              occupiesOwnLine(match, in: text) else { return false }
        let previous = adjacentLine(before: match.range.lowerBound, in: text)
        let following = adjacentLine(after: match.range.upperBound, in: text)
        guard !previous.isEmpty, !following.isEmpty else { return false }
        if let last = previous.last, last.isLetter,
           lastAsciiLetterRunLength(previous) == 1, isIndexContinuation(following) {
            return true
        }
        if isSingleDigit(previous), startsWithControlCharacter(following) {
            return true
        }
        return false
    }

    private static func endsWithPreposition(_ line: String) -> Bool {
        guard let last = line.split(whereSeparator: \.isWhitespace).last else { return false }
        return lineEndPrepositions.contains(last.lowercased())
    }

    /// "n+1" continues a superscript. "x = y" is the formula after a real tag.
    private static func isIndexContinuation(_ following: String) -> Bool {
        guard let first = following.first else { return false }
        let indexLetter = (first >= "a" && first <= "z") || first == "ℓ"
        guard indexLetter, let second = following.dropFirst().first else { return false }
        if second >= "0" && second <= "9" { return true }
        return second == "+" || second == "-" || second == "−" || second == "_"
    }

    private static func isSingleDigit(_ line: String) -> Bool {
        line.count == 1 && line.first.map { $0 >= "0" && $0 <= "9" } == true
    }

    private static func startsWithControlCharacter(_ line: String) -> Bool {
        guard let scalar = line.unicodeScalars.first else { return false }
        return scalar.value < 32
    }

    private static func linePrefix(before index: String.Index, in text: String) -> String {
        let head = text[..<index]
        let start = head.lastIndex(of: "\n").map { head.index(after: $0) } ?? head.startIndex
        return head[start...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The line that touches this offset. A blank line stays blank, so a
    /// heading that starts a paragraph is not treated as a wrap.
    private static func adjacentLine(before index: String.Index, in text: String) -> String {
        let head = text[..<index]
        guard let newline = head.lastIndex(of: "\n") else { return "" }
        let before = head[..<newline]
        let start = before.lastIndex(of: "\n").map { before.index(after: $0) } ?? before.startIndex
        return before[start...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func adjacentLine(after index: String.Index, in text: String) -> String {
        let rest = text[index...]
        guard let newline = rest.firstIndex(of: "\n") else { return "" }
        let after = rest[rest.index(after: newline)...]
        let end = after.firstIndex(of: "\n") ?? after.endIndex
        return after[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func occupiesOwnLine(_ match: DetectedReferenceMatch, in text: String) -> Bool {
        let fullLineStart = text[..<match.range.lowerBound].lastIndex(of: "\n")
            .map { text.index(after: $0) } ?? text.startIndex
        let fullLineEnd = text[match.range.upperBound...].firstIndex(of: "\n") ?? text.endIndex
        let fullLine = text[fullLineStart..<fullLineEnd]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = text[match.range].trimmingCharacters(in: .whitespacesAndNewlines)
        return fullLine == matched
    }

    /// A bare number alone on a line is a split subscript or a wrapped list item.
    ///
    /// The formula on the next line is what makes "(1)" an equation. A subscript
    /// broken as "E[R" / "(1)" / "x (Zd)", "(0)" under a one-digit line, or a
    /// left-margin "(2)" whose next line is a symbol fragment, is not a tag.
    /// A tag such as "(14)" can sit under a one-digit integral limit, so only
    /// zero is rejected for that shape. The scorecard port uses the same tests.
    private static func bareOwnLineIsFragment(
        number: String,
        labelX: Double?,
        sourceText: String,
        matchStart: String.Index,
        matchEnd: String.Index
    ) -> Bool {
        if followingLineIsDisplay(sourceText, after: matchEnd) {
            return false
        }
        let previous = nonemptyLineBefore(sourceText, index: matchStart)
        let following = nonemptyLineAfter(sourceText, index: matchEnd)
        if let last = previous.last, last.isLetter, !following.isEmpty,
           lastAsciiLetterRunLength(previous) == 1, isIndexToken(following) {
            return true
        }
        // "(0)" under a one-digit line is the other half of a subscript.
        if number == "0", previous.count == 1, let digit = previous.first,
           digit >= "0", digit <= "9" {
            return true
        }
        let operators = ["=", "<", ">", "≤", "≥", "≠", "≈", "⇒", "∑", "∫"]
        if let labelX, labelX < 0.4,
           previous.last == "." || previous.last == "?" || previous.last == "!",
           !following.isEmpty,
           let first = following.first, first != "(", first != "[", first != "{",
           !startsWithCapitalWord(following),
           !operators.contains(where: { following.contains($0) }) {
            return true
        }
        return false
    }

    /// Length of the last `[A-Za-z]+` run, matching the scorecard port.
    private static func lastAsciiLetterRunLength(_ line: String) -> Int {
        var current = 0
        var last = 0
        for character in line {
            let asciiLetter = (character >= "a" && character <= "z") || (character >= "A" && character <= "Z")
            if asciiLetter {
                current += 1
                last = current
            } else {
                current = 0
            }
        }
        return last
    }

    /// "x (Zd)", "n+1", or "i ,": one index letter, not a word.
    private static func isIndexToken(_ following: String) -> Bool {
        guard let first = following.first else { return false }
        let indexLetter = (first >= "a" && first <= "z") || first == "ℓ"
        guard indexLetter else { return false }
        guard let second = following.dropFirst().first else { return true }
        let asciiLetter = (second >= "a" && second <= "z") || (second >= "A" && second <= "Z")
        return !asciiLetter
    }

    /// `[A-Z][A-Za-z]`, so "This" is a sentence and "Q + 1" is a symbol fragment.
    private static func startsWithCapitalWord(_ following: String) -> Bool {
        guard let first = following.first, first >= "A", first <= "Z" else { return false }
        guard let second = following.dropFirst().first else { return false }
        return (second >= "a" && second <= "z") || (second >= "A" && second <= "Z")
    }

    private static func nonemptyLineBefore(_ text: String, index: String.Index) -> String {
        let prefix = text[..<index]
        for line in prefix.split(separator: "\n", omittingEmptySubsequences: false).reversed() {
            let stripped = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty { return stripped }
        }
        return ""
    }

    private static func nonemptyLineAfter(_ text: String, index: String.Index) -> String {
        let rest = text[index...]
        let lines = rest.split(separator: "\n", omittingEmptySubsequences: false)
        for line in lines.dropFirst().prefix(4) {
            let stripped = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty { return stripped }
        }
        return ""
    }

    /// The lines after an own-line equation number are the formula.
    ///
    /// The relation may be the next line. A split integral puts glyphs and a
    /// norm first ("Z", "R", "H(t)") and the relation a line or two later. A
    /// sentence, a comma, or another parenthesized number stops the scan:
    /// those are prose or a superscript. Only the next four lines belong to
    /// this tag. The scorecard port uses the same test.
    private static func followingLineIsDisplay(_ sourceText: String, after index: String.Index) -> Bool {
        let rest = sourceText[index...]
        var lines = rest.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if !lines.isEmpty {
            lines.removeFirst()
        }
        if lines.count > 4 {
            lines = Array(lines.prefix(4))
        }
        for raw in lines {
            let stripped = raw.trimmingCharacters(in: .whitespaces)
            if stripped.isEmpty { continue }
            if isDisplayFormula(stripped) { return true }
            if isProseOrIndexLine(stripped) { return false }
        }
        return false
    }

    /// A line that ends the search for the formula under an own-line tag.
    ///
    /// A word, a comma, or another parenthesized number is prose or a
    /// superscript ("i , B" / "(2)"). A glyph or a short norm is not.
    private static func isProseOrIndexLine(_ line: String) -> Bool {
        if line.count > 40 { return true }
        if line.contains(",") { return true }
        if line.range(of: #"\(\s*\d"#, options: .regularExpression) != nil { return true }
        if line.range(of: #"[A-Za-z]{3,}"#, options: .regularExpression) != nil { return true }
        return false
    }

    /// The parenthesized number is not an equation label.
    ///
    /// A label has a display formula on its line, or the line is only the
    /// number. A period after the tag is still only the number. "(2.52)
    /// respectively …" has no formula, so it is a citation. "A = B + C (4)
    /// for the constant term" keeps the formula in front of the number. A
    /// bare integer between two integer lines, as in "1" / "(12)" / "12", is
    /// a column cell. A tag under a one-digit limit whose next line is a
    /// sentence stays.
    private static func equationNumberIsNotALabel(
        number: String,
        prefix: String,
        suffix: String,
        sourceText: String,
        matchStart: String.Index,
        matchEnd: String.Index
    ) -> Bool {
        let remainder = substantiveRemainder(suffix)
        // "(2.52) respectively …" has no formula on the line. "A = B + C (4)
        // for the constant term" keeps the formula in front of the number.
        if !remainder.isEmpty, !isDisplayFormula(remainder), !isDisplayFormula(prefix) {
            return true
        }
        guard Int(number) != nil, prefix.isEmpty, remainder.isEmpty else { return false }
        let previous = nonemptyLineBefore(sourceText, index: matchStart)
        let following = nonemptyLineAfter(sourceText, index: matchEnd)
        return isBareIntegerLine(previous) && isBareIntegerLine(following)
    }

    /// Leading punctuation is the tag's period, not more text on the line.
    private static func substantiveRemainder(_ suffix: String) -> String {
        var rest = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = rest.first, first == "." || first == "," || first == ";" || first == ":" {
            rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return rest
    }

    /// A short formula: a relation and at most two words. The same test as
    /// the line after an own-line equation number. "<" and ">" are relations,
    /// the same as "≤" and "≥".
    private static func isDisplayFormula(_ line: String) -> Bool {
        let operators = ["=", "<", ">", "≤", "≥", "≠", "≈", "⇒", "∑", "∫"]
        guard operators.contains(where: { line.contains($0) }) else { return false }
        let words = line.split(whereSeparator: { !$0.isLetter }).filter { $0.count >= 3 }
        return words.count <= 2
    }

    private static func isBareIntegerLine(_ line: String) -> Bool {
        !line.isEmpty && line.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    static func isLikelyDeclaration(
        _ reference: DetectedReference,
        in sourceText: String,
        equationLabelX: [Int: Double] = [:]
    ) -> Bool {
        indexableDeclarationMatches(in: sourceText, equationLabelX: equationLabelX).contains {
            $0.reference == reference
        }
    }

    /// A lossless fallback body for a syntactically strong named declaration
    /// the model omitted or formatted invalidly. It ends before the next strong
    /// heading or proof and is intentionally plain PDF text rather than guessed
    /// LaTeX. A faithful Unicode statement is preferable to a missing one.
    /// A label that is the last line of the page keeps the statement that
    /// starts the next page.
    static func fallbackBody(
        for match: DetectedReferenceMatch,
        in sourceText: String,
        followingPageText: String = "",
        maximumCharacters: Int = 1_600,
        indexableDeclarations: [DetectedReferenceMatch]? = nil
    ) -> String? {
        let hardEnd = sourceText.index(
            match.range.upperBound,
            offsetBy: maximumCharacters,
            limitedBy: sourceText.endIndex
        ) ?? sourceText.endIndex
        var end = hardEnd

        // Callers that already matched this page pass that list. Finding the
        // next heading by scanning again repeats the page once per declaration.
        let declarations = indexableDeclarations ?? indexableDeclarationMatches(in: sourceText)
        if let next = declarations.first(where: {
            $0.reference.kind != .equation &&
                $0.range.lowerBound > match.range.lowerBound && $0.range.lowerBound < end
        }) {
            end = next.range.lowerBound
        }
        if let section = nextSectionHeading(in: sourceText, range: match.range.upperBound..<end) {
            end = section
        }
        for marker in ["Proof.", "\nRemark."] {
            if let boundary = sourceText.range(
                of: marker,
                options: [.caseInsensitive],
                range: match.range.upperBound..<end
            ) {
                end = boundary.lowerBound
            }
        }

        var body = String(sourceText[match.range.upperBound..<end])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix(".") || body.hasPrefix(":") {
            body.removeFirst()
        }
        body = ReferenceFormattingHeuristics.lightClean(body)
        if !body.isEmpty {
            return body
        }
        guard !followingPageText.isEmpty else { return nil }
        return continuationBody(
            on: followingPageText,
            after: match,
            in: sourceText,
            maximumCharacters: maximumCharacters
        )
    }

    /// The statement that starts the next page, after a running header and a
    /// page number. A wrapped mention is not a heading, and a next page that
    /// opens a new section or statement is not this statement's body.
    private static func continuationBody(
        on followingPageText: String,
        after match: DetectedReferenceMatch,
        in sourceText: String,
        maximumCharacters: Int
    ) -> String? {
        guard match.reference.kind != .equation, match.reference.kind != .figure,
              isLastNonemptyLine(match, in: sourceText),
              previousLineEndsSentence(before: match, in: sourceText) else {
            return nil
        }
        let lines = followingPageText.components(separatedBy: "\n")
        var start = 0
        var skipped = 0
        while start < lines.count && skipped < 4 {
            let stripped = lines[start].trimmingCharacters(in: .whitespaces)
            if stripped.isEmpty {
                start += 1
                continue
            }
            if isPageNumber(stripped) || isRunningHeader(stripped) {
                start += 1
                skipped += 1
                continue
            }
            break
        }
        guard start < lines.count, !opensNewUnit(lines[start]) else { return nil }
        let chunk = lines[start...].joined(separator: "\n")
        return clippedContinuation(chunk, maximumCharacters: maximumCharacters)
    }

    private static func clippedContinuation(_ chunk: String, maximumCharacters: Int) -> String? {
        let hardEnd = chunk.index(
            chunk.startIndex,
            offsetBy: maximumCharacters,
            limitedBy: chunk.endIndex
        ) ?? chunk.endIndex
        var end = hardEnd
        if let next = indexableDeclarationMatches(in: chunk).first(where: {
            $0.reference.kind != .equation && $0.reference.kind != .figure &&
                $0.range.lowerBound > chunk.startIndex && $0.range.lowerBound < end
        }) {
            end = next.range.lowerBound
        }
        if let section = nextSectionHeading(in: chunk, range: chunk.startIndex..<end) {
            end = section
        }
        for marker in ["Proof.", "\nRemark."] {
            if let boundary = chunk.range(
                of: marker,
                options: [.caseInsensitive],
                range: chunk.startIndex..<end
            ) {
                end = boundary.lowerBound
            }
        }
        let body = ReferenceFormattingHeuristics.lightClean(
            String(chunk[chunk.startIndex..<end])
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : body
    }

    private static func isLastNonemptyLine(
        _ match: DetectedReferenceMatch,
        in sourceText: String
    ) -> Bool {
        let after = sourceText[match.range.upperBound...]
        guard let newline = after.firstIndex(of: "\n") else { return true }
        return sourceText[sourceText.index(after: newline)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
    }

    private static func previousLineEndsSentence(
        before match: DetectedReferenceMatch,
        in sourceText: String
    ) -> Bool {
        let before = sourceText[..<match.range.lowerBound]
        guard let newline = before.lastIndex(of: "\n") else { return true }
        let prior = before[..<newline]
        let lineStart = prior.lastIndex(of: "\n").map { before.index(after: $0) } ?? before.startIndex
        let line = before[lineStart..<newline].trimmingCharacters(in: .whitespaces)
        guard let last = line.last else { return true }
        return last == "." || last == "?" || last == "!"
    }

    private static func isPageNumber(_ line: String) -> Bool {
        (1...4).contains(line.count) && line.allSatisfy(\.isNumber)
    }

    private static func isRunningHeader(_ line: String) -> Bool {
        let letters = line.filter(\.isLetter)
        return letters.count >= 8 && line.count <= 90 && letters.allSatisfy(\.isUppercase)
    }

    private static func opensNewUnit(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.range(
            of: #"(?i)^(theorem|lemma|proposition|corollary|definition|remark|example|exercise|proof)\s+\d"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        guard trimmed.range(
            of: #"^(\d+(?:\.\d+){0,2})\.?\s+[A-Z]"#,
            options: .regularExpression
        ) != nil else {
            return false
        }
        let prefix = trimmed.prefix { $0.isNumber || $0 == "." }
        let parts = prefix.split(separator: ".").filter { !$0.isEmpty }
        return !parts.isEmpty && parts.allSatisfy { part in
            Int(part).map { (1...40).contains($0) } ?? false
        }
    }

    /// A PDF text layer has no heading styles, but a standalone dotted section
    /// number followed by a title is a useful stopping boundary for a source
    /// fallback. Without it, the final declaration in a section can absorb
    /// unrelated text from the next section.
    private static func nextSectionHeading(
        in text: String,
        range: Range<String.Index>
    ) -> String.Index? {
        text.range(
            of: #"(?m)^[ \t]*\d+(?:\.\d+)+\.?[ \t]+[A-Z][^\n]*$"#,
            options: .regularExpression,
            range: range
        )?.lowerBound
    }

    static func addNamedDeclarationFallbacks(
        sourceText: String,
        pageIndex: Int,
        equationLabelX: [Int: Double] = [:],
        followingPageText: String = "",
        indexableDeclarations: [DetectedReferenceMatch]? = nil,
        declarations: [DetectedReferenceMatch]? = nil,
        detectedReferences: [DetectedReferenceMatch]? = nil,
        to results: inout [ReferenceKey: IndexedReference]
    ) {
        let pageDeclarations = indexableDeclarations ?? indexableDeclarationMatches(
            in: sourceText,
            equationLabelX: equationLabelX
        )
        for match in pageDeclarations
            where match.reference.kind != .equation && match.reference.kind != .figure &&
                results[match.reference.key] == nil {
            guard let evidence = evidence(
                for: match.reference,
                in: sourceText,
                equationLabelX: equationLabelX,
                declarations: declarations,
                detectedReferences: detectedReferences
            ),
                  let body = fallbackBody(
                    for: match,
                    in: sourceText,
                    followingPageText: followingPageText,
                    indexableDeclarations: pageDeclarations
                  ) else {
                continue
            }
            let indexed = IndexedReference(
                reference: match.reference,
                formattedBody: body,
                pageIndex: pageIndex,
                name: groundedName(printedStatementName(after: match, in: sourceText), in: sourceText),
                evidence: evidence,
                contentOrigin: .sourceFallback
            )
            merge(indexed, into: &results)
        }
    }

    /// A figure's full visual content cannot be recovered faithfully from the
    /// PDF text stream. Store only its printed caption heading as searchable
    /// text and an exact label anchor; the original page remains the image.
    static func addFigureCaptionFallbacks(
        sourceText: String,
        pageIndex: Int,
        declarations: [DetectedReferenceMatch]? = nil,
        detectedReferences: [DetectedReferenceMatch]? = nil,
        to results: inout [ReferenceKey: IndexedReference]
    ) {
        let captions = (declarations ?? declarationMatches(in: sourceText)).filter { $0.reference.kind == .figure }
        let occurrences = detectedReferences ?? ReferenceDetector.allReferences(in: sourceText)
        for match in captions where results[match.reference.key] == nil {
            var captionEnd = sourceText[match.range.upperBound...].firstIndex(of: "\n")
                ?? sourceText.endIndex
            // A short title can wrap in single-column notes. Continue only
            // through immediately following lowercase lines, and stop once
            // the printed first sentence ends. Two-column captions can have
            // interleaved prose; never try to reconstruct their full body.
            for _ in 0..<2 {
                guard !sourceText[match.range.upperBound..<captionEnd].contains("."),
                      captionEnd < sourceText.endIndex else { break }
                let nextStart = sourceText.index(after: captionEnd)
                let nextEnd = sourceText[nextStart...].firstIndex(of: "\n")
                    ?? sourceText.endIndex
                let nextLine = sourceText[nextStart..<nextEnd]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard let first = nextLine.first, first.isLowercase,
                      nextLine.count <= 180 else { break }
                captionEnd = nextEnd
            }
            let heading = String(sourceText[match.range.lowerBound..<captionEnd])
            let titleText = sourceText[match.range.upperBound..<captionEnd]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .dropFirst()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = String(titleText.prefix(while: { $0 != "." }))
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            guard !title.isEmpty else { continue }
            let matchingCaptions = captions.filter { $0.reference.key == match.reference.key }
            let evidence = ReferenceEvidence(
                status: matchingCaptions.count == 1 ? .supported : .uncertain,
                sourceExcerpt: heading,
                matchedText: String(sourceText[match.range]),
                occurrenceCount: occurrences
                    .filter { $0.reference.key == match.reference.key }.count,
                startOffset: match.range.lowerBound.utf16Offset(in: sourceText),
                endOffset: captionEnd.utf16Offset(in: sourceText),
                matchStartOffset: match.range.lowerBound.utf16Offset(in: sourceText),
                matchEndOffset: match.range.upperBound.utf16Offset(in: sourceText)
            )
            merge(IndexedReference(
                reference: match.reference,
                formattedBody: title,
                pageIndex: pageIndex,
                name: title,
                evidence: evidence,
                contentOrigin: .sourceFallback
            ), into: &results)
        }
    }

    /// A conservative fallback for a numbered display equation that the model
    /// omitted or failed to format. The body is derived only from the verbatim
    /// evidence window, so the index remains useful without inventing notation.
    static func addEquationDeclarationFallbacks(
        sourceText: String,
        pageIndex: Int,
        equationLabelX: [Int: Double] = [:],
        indexableDeclarations: [DetectedReferenceMatch]? = nil,
        declarations: [DetectedReferenceMatch]? = nil,
        detectedReferences: [DetectedReferenceMatch]? = nil,
        to results: inout [ReferenceKey: IndexedReference]
    ) {
        let pageDeclarations = indexableDeclarations ?? indexableDeclarationMatches(
            in: sourceText,
            equationLabelX: equationLabelX
        )
        for match in pageDeclarations
            where match.reference.kind == .equation && results[match.reference.key] == nil {
            guard let evidence = evidence(
                for: match.reference,
                in: sourceText,
                equationLabelX: equationLabelX,
                declarations: declarations,
                detectedReferences: detectedReferences
            ) else {
                continue
            }
            let body = ReferenceFormattingHeuristics.lightClean(evidence.sourceExcerpt)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            let indexed = IndexedReference(
                reference: match.reference,
                formattedBody: body,
                pageIndex: pageIndex,
                evidence: evidence,
                contentOrigin: .sourceFallback
            )
            merge(indexed, into: &results)
        }
    }

    /// One detector pass and one declaration classification for a page.
    /// Every fallback on that page reuses these arrays.
    struct PageReferenceMatches {
        let detected: [DetectedReferenceMatch]
        let declarations: [DetectedReferenceMatch]
        let indexable: [DetectedReferenceMatch]
    }

    static func pageReferenceMatches(
        in sourceText: String,
        equationLabelX: [Int: Double] = [:]
    ) -> PageReferenceMatches {
        let detected = ReferenceDetector.allReferences(in: sourceText)
        let declarations = declarationMatches(
            in: sourceText,
            equationLabelX: equationLabelX,
            detectedReferences: detected
        )
        return PageReferenceMatches(
            detected: detected,
            declarations: declarations,
            indexable: declarations.filter { !continuesPreviousLine($0, in: sourceText) }
        )
    }

    static func sourceDeclarationFallbacks(
        sourceText: String,
        pageIndex: Int,
        equationLabelX: [Int: Double] = [:],
        followingPageText: String = "",
        matches: PageReferenceMatches? = nil
    ) -> [ReferenceKey: IndexedReference] {
        let matches = matches ?? pageReferenceMatches(in: sourceText, equationLabelX: equationLabelX)
        var results: [ReferenceKey: IndexedReference] = [:]
        addNamedDeclarationFallbacks(
            sourceText: sourceText,
            pageIndex: pageIndex,
            equationLabelX: equationLabelX,
            followingPageText: followingPageText,
            indexableDeclarations: matches.indexable,
            declarations: matches.declarations,
            detectedReferences: matches.detected,
            to: &results
        )
        addEquationDeclarationFallbacks(
            sourceText: sourceText,
            pageIndex: pageIndex,
            equationLabelX: equationLabelX,
            indexableDeclarations: matches.indexable,
            declarations: matches.declarations,
            detectedReferences: matches.detected,
            to: &results
        )
        addFigureCaptionFallbacks(
            sourceText: sourceText,
            pageIndex: pageIndex,
            declarations: matches.declarations,
            detectedReferences: matches.detected,
            to: &results
        )
        return results
    }

    /// Keeps on-device prompts centred on source-backed declarations instead
    /// of sending an entire dense page full of citations and figure labels.
    /// The asymmetric windows preserve the statement after a named heading and
    /// the formula before a right-aligned equation number.
    static func declarationContextChunks(
        pageText: String,
        sourceText: String,
        equationLabelX: [Int: Double] = [:],
        maximumCharacters: Int = 2_800
    ) -> [String] {
        let declaredKeys = Set(declarationMatches(
            in: sourceText,
            equationLabelX: equationLabelX
        ).filter { $0.reference.kind != .figure }.map(\.reference.key))
        guard !declaredKeys.isEmpty else { return [] }

        let normalizedDeclarations = declarationMatches(in: pageText).filter {
            declaredKeys.contains($0.reference.key)
        }
        let candidates: [DetectedReferenceMatch]
        if normalizedDeclarations.isEmpty {
            candidates = ReferenceDetector.allReferences(in: pageText).filter {
                declaredKeys.contains($0.reference.key)
            }
        } else {
            candidates = normalizedDeclarations
        }
        guard !candidates.isEmpty else {
            return ReferenceIndexPromptBuilder.pageTextChunks(
                pageText,
                maxCharacters: maximumCharacters,
                overlapCharacters: 240
            )
        }

        var ranges: [Range<String.Index>] = candidates.map { match in
            let before = match.reference.kind == .equation ? 1_200 : 180
            let after = match.reference.kind == .equation ? 500 : 1_800
            let start = pageText.index(
                match.range.lowerBound,
                offsetBy: -before,
                limitedBy: pageText.startIndex
            ) ?? pageText.startIndex
            let end = pageText.index(
                match.range.upperBound,
                offsetBy: after,
                limitedBy: pageText.endIndex
            ) ?? pageText.endIndex
            return start..<end
        }.sorted { $0.lowerBound < $1.lowerBound }

        var merged: [Range<String.Index>] = []
        for range in ranges {
            if let previous = merged.last, range.lowerBound <= previous.upperBound {
                merged[merged.count - 1] = previous.lowerBound..<max(previous.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        ranges.removeAll(keepingCapacity: false)

        return merged.flatMap { range in
            ReferenceIndexPromptBuilder.pageTextChunks(
                String(pageText[range]),
                maxCharacters: maximumCharacters,
                overlapCharacters: 240
            )
        }
    }

    /// Finds the strongest source occurrence for a model-produced reference and
    /// retains a verbatim excerpt around it. Unsupported results return nil and
    /// are rejected before they can enter the index.
    static func evidence(
        for reference: DetectedReference,
        in sourceText: String,
        equationLabelX: [Int: Double] = [:],
        maximumExcerptCharacters: Int = 1_200,
        declarations: [DetectedReferenceMatch]? = nil,
        detectedReferences: [DetectedReferenceMatch]? = nil
    ) -> ReferenceEvidence? {
        let matches = (detectedReferences ?? ReferenceDetector.allReferences(in: sourceText)).filter {
            $0.reference == reference
        }
        guard !matches.isEmpty else { return nil }

        let ranked = matches.enumerated().map { index, match in
            let offset = match.range.lowerBound.utf16Offset(in: sourceText)
            let x = equationLabelX[offset]
            let geometryBonus = reference.kind == .equation &&
                (x.map { $0 >= 0.78 || $0 <= 0.18 } ?? false) ? 8 : 0
            return (index: index, match: match,
                    score: evidenceScore(for: match, in: sourceText) + geometryBonus)
        }
        let chosen = ranked.max {
            if $0.score == $1.score { return $0.index > $1.index }
            return $0.score < $1.score
        }!.match

        var excerptRange = evidenceExcerptRange(
            around: chosen.range,
            in: sourceText,
            maximumCharacters: maximumExcerptCharacters,
            declarations: declarations
        )
        if reference.kind == .equation {
            let lineStart = sourceText[..<chosen.range.lowerBound].lastIndex(of: "\n")
                .map { sourceText.index(after: $0) } ?? sourceText.startIndex
            let lineEnd = sourceText[chosen.range.upperBound...].firstIndex(of: "\n")
                ?? sourceText.endIndex
            let fullLine = sourceText[lineStart..<lineEnd]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let beforeLabel = sourceText[excerptRange.lowerBound..<chosen.range.lowerBound]
            let afterLabel = sourceText[chosen.range.upperBound..<excerptRange.upperBound]
            let strongMath = ["=", "<", ">", "≤", "≥", "≠", "≈", "⇒", "∑", "∫"]
            if fullLine == String(sourceText[chosen.range]),
               !strongMath.contains(where: beforeLabel.contains),
               !strongMath.contains(where: afterLabel.contains) {
                // PDFKit sometimes emits a right-margin label *after* the
                // formula and then only a footer. Keep the preceding display
                // rather than exposing a preview containing just "(1.17)".
                let scanStart = sourceText.index(
                    chosen.range.lowerBound,
                    offsetBy: -max(160, maximumExcerptCharacters / 5),
                    limitedBy: sourceText.startIndex
                ) ?? sourceText.startIndex
                let preceding = sourceText[scanStart..<chosen.range.lowerBound]
                if strongMath.contains(where: preceding.contains) {
                    let expandedStart = preceding.firstIndex(of: "\n")
                        .map { sourceText.index(after: $0) } ?? scanStart
                    excerptRange = expandedStart..<excerptRange.upperBound
                }
            }
        }
        return ReferenceEvidence(
            status: matches.count == 1 ? .supported : .uncertain,
            sourceExcerpt: String(sourceText[excerptRange]),
            matchedText: String(sourceText[chosen.range]),
            occurrenceCount: matches.count,
            startOffset: excerptRange.lowerBound.utf16Offset(in: sourceText),
            endOffset: excerptRange.upperBound.utf16Offset(in: sourceText),
            matchStartOffset: chosen.range.lowerBound.utf16Offset(in: sourceText),
            matchEndOffset: chosen.range.upperBound.utf16Offset(in: sourceText)
        )
    }

    /// Declaration-like occurrences win over citations such as “by Theorem 2”.
    /// This does not silently claim certainty: multiple matches are still
    /// surfaced as `.uncertain` even when one is the best preview candidate.
    private static func evidenceScore(
        for match: DetectedReferenceMatch,
        in text: String
    ) -> Int {
        let lineStart = text[..<match.range.lowerBound].lastIndex(of: "\n")
            .map { text.index(after: $0) } ?? text.startIndex
        let prefix = text[lineStart..<match.range.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        var score = prefix.isEmpty ? 4 : 0
        if match.reference.kind != .equation { score += 2 }
        let citationMarkers = ["by ", "see ", "using ", "from ", "proof of ", "apply ", "in "]
        if citationMarkers.contains(where: { prefix.hasSuffix($0.trimmingCharacters(in: .whitespaces)) }) {
            score -= 4
        }

        let tailEnd = text.index(
            match.range.upperBound,
            offsetBy: 80,
            limitedBy: text.endIndex
        ) ?? text.endIndex
        let tail = text[match.range.upperBound..<tailEnd]
        if tail.contains(".") || tail.contains(":") { score += 1 }
        return score
    }

    private static func evidenceExcerptRange(
        around matchRange: Range<String.Index>,
        in text: String,
        maximumCharacters: Int,
        declarations: [DetectedReferenceMatch]? = nil
    ) -> Range<String.Index> {
        let budget = max(160, maximumCharacters)
        let before = budget / 5
        let after = budget - before
        var start = text.index(
            matchRange.lowerBound,
            offsetBy: -before,
            limitedBy: text.startIndex
        ) ?? text.startIndex
        var end = text.index(
            matchRange.upperBound,
            offsetBy: after,
            limitedBy: text.endIndex
        ) ?? text.endIndex

        // Prefer paragraph boundaries without truncating a hard-wrapped PDF
        // statement at its first line. The result remains byte-for-byte PDF
        // text: no model cleanup or synthetic ellipsis is introduced.
        if start != text.startIndex {
            let search = start..<matchRange.lowerBound
            start = text.range(of: "\n\n", options: .backwards, range: search)?.upperBound
                ?? text.range(of: "\n", options: .backwards, range: search)?.upperBound
                ?? start
        }
        if end != text.endIndex {
            let search = matchRange.upperBound..<end
            end = text.range(of: "\n\n", range: search)?.lowerBound
                ?? end
        }
        let boundaries = declarations ?? declarationMatches(in: text)
        if let next = boundaries.first(where: {
            $0.reference.kind != .equation &&
                $0.range.lowerBound > matchRange.lowerBound && $0.range.lowerBound < end
        }) {
            end = next.range.lowerBound
        }
        if let section = nextSectionHeading(in: text, range: matchRange.upperBound..<end) {
            end = section
        }
        return start..<end
    }
}

enum LLMReferenceIndexBuilder {
    static let maxConcurrentPages = 4
    /// The system serializes on-device inference anyway; extra in-flight
    /// requests only queue up and risk timeouts.
    static let maxConcurrentPagesOnDevice = 1

    private struct ModelHandle: Sendable {
        let model: any LanguageModel
        let cloudVision: CloudReferenceIndexClient?
    }

    struct BuildOutcome: Sendable {
        let snapshot: DocumentReferenceIndexSnapshot
        /// Pages that still failed after retries; persisted so the next open
        /// re-indexes only these.
        let failedPageIndices: [Int]
        /// Which model family the entries came from, and when — surfaced in the
        /// Reference panel so a weak index is attributable to its builder.
        let builtWith: String
        let builtAt: Date
    }

    nonisolated static func build(
        documentURL: URL,
        model: any LanguageModel,
        modelDescription: String? = nil,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> BuildOutcome {
        let fingerprint = try ReferenceIndexCacheStore.fingerprint(for: documentURL)

        guard let document = PDFDocument(url: documentURL) else {
            throw ReferenceIndexBuildError.documentUnavailable
        }
        let pageCount = document.pageCount

        let cached = try? ReferenceIndexCacheStore.load(fingerprint: fingerprint)
        if let cached, cached.failedPageIndices.isEmpty {
            let entries = cached.asSnapshot(pageCount: pageCount).entries
            let mentionGraph = mentionGraph(
                documentURL: documentURL,
                fingerprint: fingerprint,
                entries: entries
            )
            let snapshot = DocumentReferenceIndexSnapshot(
                entries: entries,
                pageCount: pageCount,
                mentionGraph: mentionGraph,
                bodyEmbeddings: DocumentReferenceIndexSnapshot.computeBodyEmbeddings(for: entries)
            )
            return BuildOutcome(
                snapshot: snapshot,
                failedPageIndices: [],
                builtWith: cached.builtWith,
                builtAt: cached.builtAt
            )
        }

        // Vision (and its per-page PNG rendering) only when the chosen model is
        // actually a cloud one — a saved API key alone must not spend API calls
        // when indexing runs on-device.
        let cloudModel = model as? CloudLanguageModel
        let cloudVision = cloudModel.map(CloudReferenceIndexClient.init(model:))

        let modelHandle = ModelHandle(model: model, cloudVision: cloudVision)

        // A cache with failed pages seeds the result and narrows the work to
        // just those pages; provenance stays with the original bulk build.
        var merged: [ReferenceKey: IndexedReference] = [:]
        var pagesToProcess = Array(0..<pageCount)
        var builtWith = modelDescription ?? cloudModel?.provider.rawValue ?? "on-device"
        if let cached {
            merged = cached.asSnapshot(pageCount: pageCount).entries
            pagesToProcess = cached.failedPageIndices.filter { $0 < pageCount }
            builtWith = cached.builtWith
        }

        let concurrency = (model is SystemLanguageModel || model is CLIIndexLanguageModel)
            ? maxConcurrentPagesOnDevice
            : maxConcurrentPages

        var failed: [Int] = []
        var completedCount = 0
        var hasExtractableText = false
        var hasOCRCandidates = false

        for batchStart in stride(from: 0, to: pagesToProcess.count, by: concurrency) {
            let batchEnd = min(batchStart + concurrency, pagesToProcess.count)
            try await withThrowingTaskGroup(of: (Int, [ReferenceKey: IndexedReference]?).self) { group in
                for pageIndex in pagesToProcess[batchStart..<batchEnd] {
                    let payload = pagePayload(from: document, pageIndex: pageIndex, cloudVision: cloudVision)
                    if LLMReferenceIndexSupport.shouldUseOCRFallback(
                        sourceText: payload.sourceText,
                        equationLabelX: payload.equationLabelX
                    ) {
                        do {
                            let entries = try await ocrCandidateEntries(
                                from: document,
                                pageIndex: pageIndex
                            )
                            if !entries.isEmpty { hasOCRCandidates = true }
                            for entry in entries.values {
                                LLMReferenceIndexSupport.merge(entry, into: &merged)
                            }
                            completedCount += 1
                            progress?(completedCount, pagesToProcess.count)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            failed.append(pageIndex)
                            completedCount += 1
                            progress?(completedCount, pagesToProcess.count)
                        }
                        continue
                    } else {
                        hasExtractableText = true
                    }
                    group.addTask {
                        do {
                            let entries = try await processPageWithRetry(
                                payload: payload,
                                pageIndex: pageIndex,
                                modelHandle: modelHandle
                            )
                            return (pageIndex, entries)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            return (pageIndex, nil)
                        }
                    }
                }

                for try await (pageIndex, entries) in group {
                    completedCount += 1
                    progress?(completedCount, pagesToProcess.count)
                    guard let entries else {
                        failed.append(pageIndex)
                        continue
                    }
                    for entry in entries.values {
                        LLMReferenceIndexSupport.merge(entry, into: &merged)
                    }
                }
            }
        }

        // A blank scan must not be cached as a successful empty index. OCR
        // candidates are enough to support visibly uncertain navigation, but
        // they remain excluded from answer grounding and portable evidence.
        if cached == nil, pageCount > 0, !hasExtractableText, !hasOCRCandidates {
            throw ReferenceIndexBuildError.noExtractableText
        }
        if hasOCRCandidates, !builtWith.contains("Vision OCR") {
            builtWith = hasExtractableText
                ? "\(builtWith) + Vision OCR candidates"
                : "Vision OCR candidates"
        }

        let mentionGraph = failed.isEmpty ? mentionGraph(
            documentURL: documentURL,
            fingerprint: fingerprint,
            entries: merged
        ) : nil
        let snapshot = DocumentReferenceIndexSnapshot(
            entries: merged,
            pageCount: pageCount,
            mentionGraph: mentionGraph,
            bodyEmbeddings: DocumentReferenceIndexSnapshot.computeBodyEmbeddings(for: merged)
        )
        failed.sort()

        // A mostly-failed fresh run points at a systemic outage — don't bake
        // it into the cache; the next open retries the whole document.
        let failureRate = pagesToProcess.isEmpty ? 0 : Double(failed.count) / Double(pagesToProcess.count)
        let builtAt = Date()
        if cached != nil || failureRate <= 0.5 {
            let persisted = PersistedReferenceIndex(
                documentFingerprint: fingerprint,
                builtAt: builtAt,
                entries: merged,
                builtWith: builtWith,
                failedPageIndices: failed
            )
            try? ReferenceIndexCacheStore.save(persisted)
        }
        return BuildOutcome(
            snapshot: snapshot,
            failedPageIndices: failed,
            builtWith: builtWith,
            builtAt: builtAt
        )
    }

    /// Local OCR is a navigation fallback only. It emits conservative heading
    /// labels with page regions and never calls a language model or fabricates
    /// a clean statement from corrupted OCR prose.
    nonisolated private static func ocrCandidateEntries(
        from document: PDFDocument,
        pageIndex: Int
    ) async throws -> [ReferenceKey: IndexedReference] {
        try Task.checkCancellation()
        guard let page = document.page(at: pageIndex),
              let image = PDFRegionRenderer.renderFullPage(page) else { return [:] }
        let result = try await OCRService.shared.recognizeText(
            in: image,
            useFastRecognition: true
        )
        var entries: [ReferenceKey: IndexedReference] = [:]
        for candidate in OCRReferenceCandidateDetector.candidates(in: result) {
            guard let indexed = candidate.indexedReference(pageIndex: pageIndex) else { continue }
            LLMReferenceIndexSupport.merge(indexed, into: &entries)
        }
        return entries
    }

    /// Graph generation is deterministic and local. A graph is reused only
    /// when its nodes still match the current reference cache exactly.
    nonisolated private static func mentionGraph(
        documentURL: URL,
        fingerprint: String,
        entries: [ReferenceKey: IndexedReference]
    ) -> ReferenceMentionGraph? {
        let expected = Set(entries.map { key, entry in
            "\(key.kind.rawValue):\(key.number):\(entry.pageIndex)"
        })
        if let cached = try? ReferenceIndexCacheStore.loadGraph(fingerprint: fingerprint),
           Set(cached.records.map {
               "\($0.definition.reference.kind.rawValue):\($0.definition.reference.number):\($0.definition.pageIndex)"
           }) == expected {
            return cached
        }
        let definitions = entries.values.map {
            ReferenceGraphDefinition(
                reference: $0.reference,
                pageIndex: $0.pageIndex,
                definingEndOffset: $0.evidence?.textLayerMatchEndOffset
            )
        }
        guard let graph = try? ReferenceMentionFinder.buildGraph(
            documentURL: documentURL,
            definitions: definitions
        ) else { return nil }
        try? ReferenceIndexCacheStore.saveGraph(graph)
        return graph
    }

    /// Retries transient per-page failures with backoff; rate limits wait
    /// longer. Context overflow is never retried — splitting already handled
    /// it, and a repeat attempt cannot do better.
    nonisolated private static func processPageWithRetry(
        payload: PageIndexPayload,
        pageIndex: Int,
        modelHandle: ModelHandle
    ) async throws -> [ReferenceKey: IndexedReference] {
        var attempt = 1
        while true {
            do {
                return try await processPage(payload: payload, pageIndex: pageIndex, modelHandle: modelHandle)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard attempt < 3, !isContextOverflow(error) else { throw error }
                let rateLimited = if let cloud = error as? CloudAPIError,
                                     case .rateLimited = cloud { true } else { false }
                let base: Double = rateLimited ? (attempt == 1 ? 5 : 15) : (attempt == 1 ? 1 : 4)
                try await Task.sleep(for: .seconds(base + Double.random(in: 0...0.5)))
                attempt += 1
            }
        }
    }

    nonisolated private static func pagePayload(
        from document: PDFDocument,
        pageIndex: Int,
        cloudVision: CloudReferenceIndexClient?
    ) -> PageIndexPayload {
        guard let page = document.page(at: pageIndex) else {
            return PageIndexPayload(
                sourceText: "", pageText: "", pageImagePNG: nil,
                equationLabelX: [:], followingPageText: ""
            )
        }

        let rawText = fullPageText(from: page)
        let pageText = LLMReferenceIndexSupport.preprocessPageText(rawText)
        let equationLabelX = LLMReferenceIndexSupport.equationLabelPositions(in: rawText, on: page)

        var pageImagePNG: Data?
        if cloudVision != nil,
           let image = PDFRegionRenderer.renderFullPage(page),
           let png = PDFRegionRenderer.pngData(from: image) {
            pageImagePNG = png
        }

        let followingPageText: String
        if pageIndex + 1 < document.pageCount, let following = document.page(at: pageIndex + 1) {
            followingPageText = fullPageText(from: following)
        } else {
            followingPageText = ""
        }

        return PageIndexPayload(
            sourceText: rawText, pageText: pageText, pageImagePNG: pageImagePNG,
            equationLabelX: equationLabelX, followingPageText: followingPageText
        )
    }

    nonisolated private static func processPage(
        payload: PageIndexPayload,
        pageIndex: Int,
        modelHandle: ModelHandle
    ) async throws -> [ReferenceKey: IndexedReference] {
        let trimmedPageText = payload.pageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPageText.isEmpty,
              LLMReferenceIndexSupport.shouldIndexStatements(in: trimmedPageText),
              !ReferenceDetector.allReferences(in: trimmedPageText).isEmpty else {
            return [:]
        }
        let matches = LLMReferenceIndexSupport.pageReferenceMatches(
            in: payload.sourceText,
            equationLabelX: payload.equationLabelX
        )
        guard !matches.declarations.isEmpty else {
            return [:]
        }

        if matches.declarations.allSatisfy({ $0.reference.kind == .figure }) {
            return LLMReferenceIndexSupport.sourceDeclarationFallbacks(
                sourceText: payload.sourceText,
                pageIndex: pageIndex,
                equationLabelX: payload.equationLabelX,
                followingPageText: payload.followingPageText,
                matches: matches
            )
        }

        let parsed: LLMPageReferenceResponse
        do {
            parsed = try await extractPageReferences(
                payload: payload,
                pageIndex: pageIndex,
                modelHandle: modelHandle
            )
        } catch where isContextOverflow(error) {
            return LLMReferenceIndexSupport.sourceDeclarationFallbacks(
                sourceText: payload.sourceText,
                pageIndex: pageIndex,
                equationLabelX: payload.equationLabelX,
                followingPageText: payload.followingPageText,
                matches: matches
            )
        }
        return await finalizeItems(
            parsed,
            pageText: trimmedPageText,
            sourceText: payload.sourceText,
            pageIndex: pageIndex,
            equationLabelX: payload.equationLabelX,
            followingPageText: payload.followingPageText,
            modelHandle: modelHandle,
            matches: matches
        )
    }

    /// Normalizes, repairs, and validates the extracted items into indexable
    /// entries, dropping any whose LaTeX cannot be made display-ready.
    nonisolated private static func finalizeItems(
        _ parsed: LLMPageReferenceResponse,
        pageText: String,
        sourceText: String,
        pageIndex: Int,
        equationLabelX: [Int: Double],
        followingPageText: String,
        modelHandle: ModelHandle,
        matches: LLMReferenceIndexSupport.PageReferenceMatches
    ) async -> [ReferenceKey: IndexedReference] {
        var results: [ReferenceKey: IndexedReference] = [:]
        for item in parsed.references {
            let trimmedBody = item.formattedBody.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedBody.isEmpty else { continue }
            let kindName = item.kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let kind = ReferenceKind(rawValue: kindName) else { continue }
            if kind == .figure { continue } // Captions come only from exact source text.
            let number = item.number.trimmingCharacters(in: .whitespacesAndNewlines)
            guard LLMReferenceIndexSupport.isGrounded(kind: kind, number: number, in: pageText) else {
                continue
            }
            let reference = DetectedReference(kind: kind, number: number)
            guard matches.indexable.contains(where: { $0.reference == reference }) else {
                continue
            }
            guard let evidence = LLMReferenceIndexSupport.evidence(
                for: reference,
                in: sourceText,
                equationLabelX: equationLabelX,
                declarations: matches.declarations,
                detectedReferences: matches.detected
            ) else {
                continue
            }

            let normalized = AssistantResponseNormalizer.normalize(trimmedBody)
            guard !normalized.isEmpty else { continue }

            let repaired = await repairLaTeXOnceIfNeeded(normalized, modelHandle: modelHandle)
            guard let formattedBody = LLMReferenceIndexSupport.finalizeReferenceBody(
                normalized: normalized,
                repaired: repaired
            ) else {
                continue
            }

            let indexed = IndexedReference(
                reference: reference,
                formattedBody: formattedBody,
                pageIndex: pageIndex,
                name: LLMReferenceIndexSupport.groundedName(item.name, in: pageText),
                evidence: evidence
            )
            LLMReferenceIndexSupport.merge(indexed, into: &results)
        }

        LLMReferenceIndexSupport.addNamedDeclarationFallbacks(
            sourceText: sourceText,
            pageIndex: pageIndex,
            equationLabelX: equationLabelX,
            followingPageText: followingPageText,
            indexableDeclarations: matches.indexable,
            declarations: matches.declarations,
            detectedReferences: matches.detected,
            to: &results
        )
        LLMReferenceIndexSupport.addEquationDeclarationFallbacks(
            sourceText: sourceText,
            pageIndex: pageIndex,
            equationLabelX: equationLabelX,
            indexableDeclarations: matches.indexable,
            declarations: matches.declarations,
            detectedReferences: matches.detected,
            to: &results
        )
        LLMReferenceIndexSupport.addFigureCaptionFallbacks(
            sourceText: sourceText,
            pageIndex: pageIndex,
            declarations: matches.declarations,
            detectedReferences: matches.detected,
            to: &results
        )

        return results
    }

    // MARK: - Benchmark support

    struct SinglePageResult: Sendable {
        enum Disposition: String, Sendable {
            case processed
            case sourceOnly = "source_only"
            case figureCaptionsFromSource = "figure_captions_from_source"
            case emptyText = "empty_text"
            case ocrCandidates = "ocr_candidates"
            case likelyTableOfContents = "likely_table_of_contents"
            case noReferenceMentions = "no_reference_mentions"
            case noLikelyDeclarations = "no_likely_declarations"
            case contextOverflowSourceFallback = "context_overflow_source_fallback"
        }

        /// References the model returned before validation/repair.
        let parsedCount: Int
        /// Model transcriptions that survived all deterministic checks.
        let modelAcceptedCount: Int
        /// Strong declarations retained as cleaned PDF text because the model
        /// omitted them, returned unusable formatting, or exceeded its context.
        let sourceFallbackCount: Int
        let entries: [ReferenceKey: IndexedReference]
        let pageTextCharacters: Int
        let disposition: Disposition
    }

    /// Runs the same source-backed declaration fallback without model inference.
    /// Kept separate from the production mode so the labelled corpus can measure
    /// whether the model adds reliable recall before changing reader behaviour.
    nonisolated static func indexSinglePageFromSource(
        from document: PDFDocument,
        pageIndex: Int
    ) -> SinglePageResult {
        let payload = pagePayload(from: document, pageIndex: pageIndex, cloudVision: nil)
        let trimmed = payload.pageText.trimmingCharacters(in: .whitespacesAndNewlines)
        let disposition: SinglePageResult.Disposition
        let entries: [ReferenceKey: IndexedReference]
        if trimmed.isEmpty {
            disposition = .emptyText
            entries = [:]
        } else if !LLMReferenceIndexSupport.shouldIndexStatements(in: trimmed) {
            disposition = .likelyTableOfContents
            entries = [:]
        } else if ReferenceDetector.allReferences(in: trimmed).isEmpty {
            disposition = .noReferenceMentions
            entries = [:]
        } else {
            let matches = LLMReferenceIndexSupport.pageReferenceMatches(
                in: payload.sourceText,
                equationLabelX: payload.equationLabelX
            )
            if matches.declarations.isEmpty {
                disposition = .noLikelyDeclarations
                entries = [:]
            } else {
                disposition = .sourceOnly
                entries = LLMReferenceIndexSupport.sourceDeclarationFallbacks(
                    sourceText: payload.sourceText,
                    pageIndex: pageIndex,
                    equationLabelX: payload.equationLabelX,
                    followingPageText: payload.followingPageText,
                    matches: matches
                )
            }
        }
        return SinglePageResult(
            parsedCount: 0,
            modelAcceptedCount: 0,
            sourceFallbackCount: entries.count,
            entries: entries,
            pageTextCharacters: trimmed.count,
            disposition: disposition
        )
    }

    /// Runs the exact production extraction path for one page — used by the
    /// headless indexing benchmark. Errors propagate with full detail instead
    /// of being swallowed like in the bulk build.
    nonisolated static func indexSinglePage(
        from document: PDFDocument,
        pageIndex: Int,
        model: any LanguageModel
    ) async throws -> SinglePageResult {
        let handle = ModelHandle(model: model, cloudVision: nil)
        let payload = pagePayload(from: document, pageIndex: pageIndex, cloudVision: nil)
        let trimmed = payload.pageText.trimmingCharacters(in: .whitespacesAndNewlines)
        if LLMReferenceIndexSupport.shouldUseOCRFallback(
            sourceText: payload.sourceText,
            equationLabelX: payload.equationLabelX
        ) {
            let entries = try await ocrCandidateEntries(from: document, pageIndex: pageIndex)
            return SinglePageResult(
                parsedCount: 0,
                modelAcceptedCount: 0,
                sourceFallbackCount: 0,
                entries: entries,
                pageTextCharacters: 0,
                disposition: entries.isEmpty ? .emptyText : .ocrCandidates
            )
        }
        if !LLMReferenceIndexSupport.shouldIndexStatements(in: trimmed) {
            return SinglePageResult(
                parsedCount: 0,
                modelAcceptedCount: 0,
                sourceFallbackCount: 0,
                entries: [:],
                pageTextCharacters: trimmed.count,
                disposition: .likelyTableOfContents
            )
        }
        if ReferenceDetector.allReferences(in: trimmed).isEmpty {
            return SinglePageResult(
                parsedCount: 0,
                modelAcceptedCount: 0,
                sourceFallbackCount: 0,
                entries: [:],
                pageTextCharacters: trimmed.count,
                disposition: .noReferenceMentions
            )
        }
        let matches = LLMReferenceIndexSupport.pageReferenceMatches(
            in: payload.sourceText,
            equationLabelX: payload.equationLabelX
        )
        if matches.declarations.isEmpty {
            return SinglePageResult(
                parsedCount: 0,
                modelAcceptedCount: 0,
                sourceFallbackCount: 0,
                entries: [:],
                pageTextCharacters: trimmed.count,
                disposition: .noLikelyDeclarations
            )
        }

        if matches.declarations.allSatisfy({ $0.reference.kind == .figure }) {
            let entries = LLMReferenceIndexSupport.sourceDeclarationFallbacks(
                sourceText: payload.sourceText,
                pageIndex: pageIndex,
                equationLabelX: payload.equationLabelX,
                followingPageText: payload.followingPageText,
                matches: matches
            )
            return SinglePageResult(
                parsedCount: 0,
                modelAcceptedCount: 0,
                sourceFallbackCount: entries.count,
                entries: entries,
                pageTextCharacters: trimmed.count,
                disposition: .figureCaptionsFromSource
            )
        }

        let parsed: LLMPageReferenceResponse
        do {
            parsed = try await extractPageReferences(
                payload: payload,
                pageIndex: pageIndex,
                modelHandle: handle
            )
        } catch where isContextOverflow(error) {
            let entries = LLMReferenceIndexSupport.sourceDeclarationFallbacks(
                sourceText: payload.sourceText,
                pageIndex: pageIndex,
                equationLabelX: payload.equationLabelX,
                followingPageText: payload.followingPageText,
                matches: matches
            )
            return SinglePageResult(
                parsedCount: 0,
                modelAcceptedCount: 0,
                sourceFallbackCount: entries.count,
                entries: entries,
                pageTextCharacters: trimmed.count,
                disposition: .contextOverflowSourceFallback
            )
        }
        let entries = await finalizeItems(
            parsed,
            pageText: trimmed,
            sourceText: payload.sourceText,
            pageIndex: pageIndex,
            equationLabelX: payload.equationLabelX,
            followingPageText: payload.followingPageText,
            modelHandle: handle,
            matches: matches
        )
        return SinglePageResult(
            parsedCount: parsed.references.count,
            modelAcceptedCount: entries.values.filter { $0.contentOrigin == .modelTranscription }.count,
            sourceFallbackCount: entries.values.filter { $0.contentOrigin == .sourceFallback }.count,
            entries: entries,
            pageTextCharacters: trimmed.count,
            disposition: .processed
        )
    }

    /// Routes one page to the right extraction path: guided generation for the
    /// on-device model (schema-constrained, no JSON parsing), otherwise the
    /// raw-JSON text/vision path with parse repair.
    nonisolated private static func extractPageReferences(
        payload: PageIndexPayload,
        pageIndex: Int,
        modelHandle: ModelHandle
    ) async throws -> LLMPageReferenceResponse {
        if modelHandle.cloudVision == nil,
           let systemModel = modelHandle.model as? SystemLanguageModel {
            let chunks = LLMReferenceIndexSupport.declarationContextChunks(
                pageText: payload.pageText,
                sourceText: payload.sourceText,
                equationLabelX: payload.equationLabelX
            )
            var references: [LLMPageReferenceResponse.Item] = []
            for chunk in chunks {
                let response = try await requestGuidedPageExtraction(
                    pageText: chunk,
                    pageIndex: pageIndex,
                    model: systemModel
                )
                references.append(contentsOf: response.references)
            }
            return LLMPageReferenceResponse(references: references)
        }

        let rawResponse = try await requestPageExtraction(
            payload: payload,
            pageIndex: pageIndex,
            modelHandle: modelHandle
        )
        guard let parsed = await parsePageResponse(rawResponse, modelHandle: modelHandle) else {
            throw ReferenceIndexBuildError.unparseableResponse
        }
        return parsed
    }

    @MainActor
    private static func requestGuidedPageExtraction(
        pageText: String,
        pageIndex: Int,
        model: SystemLanguageModel,
        depth: Int = 0
    ) async throws -> LLMPageReferenceResponse {
        do {
            let session = LanguageModelSession(
                model: model,
                instructions: ReferenceIndexPromptBuilder.onDeviceInstructions
            )
            let prompt = ReferenceIndexPromptBuilder.onDeviceUserPrompt(
                pageText: pageText,
                pageIndex: pageIndex
            )
            let response = try await session.respond(to: prompt, generating: GeneratedPageReferences.self)
            return response.content.asResponse
        } catch {
            // Even a budgeted page can overflow the window once the schema and
            // generated output are counted; split at a paragraph boundary and
            // index each half separately.
            guard isContextOverflow(error), depth < 2, pageText.count >= 1_000 else {
                throw error
            }
            let (head, tail) = splitNearMidpoint(pageText)
            let first = try await requestGuidedPageExtraction(
                pageText: head, pageIndex: pageIndex, model: model, depth: depth + 1
            )
            let second = try await requestGuidedPageExtraction(
                pageText: tail, pageIndex: pageIndex, model: model, depth: depth + 1
            )
            return LLMPageReferenceResponse(references: first.references + second.references)
        }
    }

    /// The session throws the legacy GenerationError on macOS 27 (observed);
    /// the replacement LanguageModelError case is checked too for when the
    /// framework migrates.
    nonisolated private static func isContextOverflow(_ error: Error) -> Bool {
        if let error = error as? LanguageModelError, case .contextSizeExceeded = error {
            return true
        }
        if let error = error as? LanguageModelSession.GenerationError,
           case .exceededContextWindowSize = error {
            return true
        }
        return false
    }

    /// Splits at the paragraph (or line) break closest to the midpoint so a
    /// reference statement isn't cut mid-sentence more than necessary.
    nonisolated static func splitNearMidpoint(_ text: String) -> (String, String) {
        let target = text.count / 2

        for separator in ["\n\n", "\n"] {
            var best: (index: String.Index, distance: Int)?
            var searchStart = text.startIndex
            while let range = text.range(of: separator, range: searchStart..<text.endIndex) {
                let offset = text.distance(from: text.startIndex, to: range.lowerBound)
                let distance = abs(offset - target)
                if best == nil || distance < best!.distance {
                    best = (range.upperBound, distance)
                }
                searchStart = range.upperBound
            }
            // Only take a break point that lands in the middle half of the
            // text, so neither side ends up trivially small.
            if let best, best.distance <= text.count / 4 {
                return (String(text[..<best.index]), String(text[best.index...]))
            }
        }

        let midpoint = text.index(text.startIndex, offsetBy: target)
        return (String(text[..<midpoint]), String(text[midpoint...]))
    }

    nonisolated private static func parsePageResponse(
        _ rawResponse: String,
        modelHandle: ModelHandle
    ) async -> LLMPageReferenceResponse? {
        if let parsed = try? LLMReferenceIndexResponseParser.parse(rawResponse) {
            return parsed
        }

        do {
            let repaired = try await requestJSONRepair(
                previousOutput: rawResponse,
                modelHandle: modelHandle
            )
            return try? LLMReferenceIndexResponseParser.parse(repaired)
        } catch {
            return nil
        }
    }

    nonisolated private static func repairLaTeXOnceIfNeeded(
        _ normalized: String,
        modelHandle: ModelHandle
    ) async -> String? {
        guard !ReferenceFormattingHeuristics.isMostlyValidLaTeX(normalized) else {
            return nil
        }

        do {
            return try await requestLaTeXRepair(
                previousOutput: normalized,
                modelHandle: modelHandle
            )
        } catch {
            return nil
        }
    }

    nonisolated private static func requestPageExtraction(
        payload: PageIndexPayload,
        pageIndex: Int,
        modelHandle: ModelHandle
    ) async throws -> String {
        if LLMReferenceIndexSupport.shouldUseVision(
            cloudVisionAvailable: modelHandle.cloudVision != nil,
            pageImagePNG: payload.pageImagePNG
        ),
           let cloudVision = modelHandle.cloudVision,
           let imagePNG = payload.pageImagePNG {
            return try await cloudVision.indexPage(
                imagePNG: imagePNG,
                pageText: payload.pageText,
                pageIndex: pageIndex
            )
        }

        let chunks = ReferenceIndexPromptBuilder.pageTextChunks(
            payload.pageText,
            maxCharacters: ReferenceIndexPromptBuilder.maxPageCharacters
        )
        var references: [LLMPageReferenceResponse.Item] = []
        for chunk in chunks {
            let raw = try await requestTextPageExtraction(
                pageText: chunk,
                pageIndex: pageIndex,
                modelHandle: modelHandle
            )
            guard let parsed = await parsePageResponse(raw, modelHandle: modelHandle) else {
                throw ReferenceIndexBuildError.unparseableResponse
            }
            references.append(contentsOf: parsed.references)
        }
        let encoded = try JSONEncoder().encode(LLMPageReferenceResponse(references: references))
        return String(decoding: encoded, as: UTF8.self)
    }

    @MainActor
    private static func requestTextPageExtraction(
        pageText: String,
        pageIndex: Int,
        modelHandle: ModelHandle
    ) async throws -> String {
        let session = LanguageModelSession(
            model: modelHandle.model,
            instructions: ReferenceIndexPromptBuilder.instructions
        )
        let prompt = ReferenceIndexPromptBuilder.userPrompt(pageText: pageText, pageIndex: pageIndex)
        return try await streamResponse(session: session, prompt: prompt)
    }

    nonisolated private static func requestJSONRepair(
        previousOutput: String,
        modelHandle: ModelHandle
    ) async throws -> String {
        if let cloudVision = modelHandle.cloudVision {
            return try await cloudVision.repairJSON(previousOutput: previousOutput)
        }

        return try await requestTextJSONRepair(
            previousOutput: previousOutput,
            modelHandle: modelHandle
        )
    }

    @MainActor
    private static func requestTextJSONRepair(
        previousOutput: String,
        modelHandle: ModelHandle
    ) async throws -> String {
        let session = LanguageModelSession(
            model: modelHandle.model,
            instructions: ReferenceIndexPromptBuilder.instructions
        )
        let prompt = ReferenceIndexPromptBuilder.jsonRepairPrompt(previousOutput: previousOutput)
        return try await streamResponse(session: session, prompt: prompt)
    }

    nonisolated private static func requestLaTeXRepair(
        previousOutput: String,
        modelHandle: ModelHandle
    ) async throws -> String {
        if let cloudVision = modelHandle.cloudVision {
            return try await cloudVision.repairLaTeX(previousOutput: previousOutput)
        }

        return try await requestTextLaTeXRepair(
            previousOutput: previousOutput,
            modelHandle: modelHandle
        )
    }

    @MainActor
    private static func requestTextLaTeXRepair(
        previousOutput: String,
        modelHandle: ModelHandle
    ) async throws -> String {
        let session = LanguageModelSession(
            model: modelHandle.model,
            instructions: ReadingPromptBuilder.latexRepairInstructions()
        )
        let prompt = ReadingPromptBuilder.latexRepairPrompt(previousOutput: previousOutput)
        return try await streamResponse(session: session, prompt: prompt)
    }

    @MainActor
    private static func streamResponse(session: LanguageModelSession, prompt: String) async throws -> String {
        let stream = session.streamResponse(to: prompt)
        var accumulated = ""
        for try await snapshot in stream {
            accumulated = snapshot.content
        }
        return accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func fullPageText(from page: PDFPage) -> String {
        let bounds = page.bounds(for: .mediaBox)
        return page.selection(for: bounds)?.string ?? ""
    }
}
