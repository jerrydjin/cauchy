import Foundation
import PDFKit

/// Immutable BM25 index over paragraph-sized chunks of the document, built
/// once per document off the main thread. Powers ask-time retrieval so the
/// assistant can see relevant passages from pages other than the selection.
struct LexicalDocumentIndex: DocumentIndexProtocol, Sendable {
    private struct Chunk: Sendable {
        let pageIndex: Int
        let text: String
        let location: PDFTextLocation?
        let termFrequencies: [String: Int]
        let tokenCount: Int
    }

    private let chunks: [Chunk]
    private let documentFrequencies: [String: Int]
    private let averageTokenCount: Double

    private static let k1 = 1.5
    private static let b = 0.75

    /// Opens its own PDFDocument instance so background building never races
    /// the live PDFView (same pattern as LLMReferenceIndexBuilder).
    nonisolated static func build(documentURL: URL) -> LexicalDocumentIndex? {
        guard let document = PDFDocument(url: documentURL) else { return nil }

        var chunks: [Chunk] = []
        for pageIndex in 0..<document.pageCount {
            guard let text = document.page(at: pageIndex)?.string else { continue }
            var sourceCursor = 0
            for chunkText in chunkTexts(from: text) {
                let location = sourceLocation(
                    for: chunkText,
                    in: text,
                    pageIndex: pageIndex,
                    after: sourceCursor
                )
                if let location { sourceCursor = location.endOffset }
                let tokens = tokenize(chunkText)
                guard tokens.count >= 8 else { continue }
                var frequencies: [String: Int] = [:]
                for token in tokens {
                    frequencies[token, default: 0] += 1
                }
                chunks.append(Chunk(
                    pageIndex: pageIndex,
                    text: chunkText,
                    location: location,
                    termFrequencies: frequencies,
                    tokenCount: tokens.count
                ))
            }
        }
        guard !chunks.isEmpty else { return nil }

        var documentFrequencies: [String: Int] = [:]
        for chunk in chunks {
            for term in chunk.termFrequencies.keys {
                documentFrequencies[term, default: 0] += 1
            }
        }
        let averageTokenCount = Double(chunks.reduce(0) { $0 + $1.tokenCount }) / Double(chunks.count)

        return LexicalDocumentIndex(
            chunks: chunks,
            documentFrequencies: documentFrequencies,
            averageTokenCount: averageTokenCount
        )
    }

    func passages(matching query: String, limit: Int, excludingPage: Int?) -> [String] {
        passageRecords(matching: query, limit: limit, excludingPage: excludingPage).map(\.text)
    }

    func passageRecords(
        matching query: String,
        limit: Int,
        excludingPage: Int?
    ) -> [DocumentPassage] {
        guard limit > 0 else { return [] }
        return records(Array(lexicalRanking(query: query, excludingPage: excludingPage).prefix(limit)))
    }

    /// Chunk indices ranked by BM25 score, best first (positive scores only).
    private func lexicalRanking(query: String, excludingPage: Int?) -> [Int] {
        let queryTerms = Set(Self.tokenize(query))
        guard !queryTerms.isEmpty else { return [] }

        let totalChunks = Double(chunks.count)
        var scored: [(index: Int, score: Double)] = []
        for (index, chunk) in chunks.enumerated() {
            if let excludingPage, chunk.pageIndex == excludingPage { continue }
            var score = 0.0
            for term in queryTerms {
                guard let frequency = chunk.termFrequencies[term],
                      let documentFrequency = documentFrequencies[term] else { continue }
                let idf = log((totalChunks - Double(documentFrequency) + 0.5) / (Double(documentFrequency) + 0.5) + 1)
                let tf = Double(frequency)
                let lengthNorm = 1 - Self.b + Self.b * Double(chunk.tokenCount) / averageTokenCount
                score += idf * tf * (Self.k1 + 1) / (tf + Self.k1 * lengthNorm)
            }
            if score > 0 {
                scored.append((index, score))
            }
        }
        return scored.sorted { $0.score > $1.score }.map(\.index)
    }

    private func records(_ chunkIndices: [Int]) -> [DocumentPassage] {
        chunkIndices.map { index in
            let chunk = chunks[index]
            return DocumentPassage(
                text: "[p. \(chunk.pageIndex + 1)] \(chunk.text)",
                location: chunk.location
            )
        }
    }

    /// Chunking joins paragraph breaks and trims edges for useful retrieval.
    /// Recover a unique contiguous source span while tolerating only whitespace
    /// differences. An ambiguous/missing match stays unanchored; never guess.
    nonisolated static func sourceLocation(
        for chunk: String,
        in pageText: String,
        pageIndex: Int,
        after cursor: Int
    ) -> PDFTextLocation? {
        let words = chunk.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return nil }
        let pattern = words
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: #"\s+"#)
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let source = pageText as NSString
        guard cursor >= 0, cursor < source.length else { return nil }
        let remaining = NSRange(location: cursor, length: source.length - cursor)
        guard let first = regex.firstMatch(in: pageText, range: remaining) else { return nil }
        let nextStart = NSMaxRange(first.range)
        if nextStart < source.length,
           regex.firstMatch(
               in: pageText,
               range: NSRange(location: nextStart, length: source.length - nextStart)
           ) != nil {
            return nil
        }
        return PDFTextLocation(
            pageIndex: pageIndex,
            matchedText: source.substring(with: first.range),
            startOffset: first.range.location,
            endOffset: NSMaxRange(first.range)
        )
    }

    // MARK: - Chunking & tokenization

    /// Folds paragraphs (or bare lines, since PDF text layers often lack blank
    /// lines) into ~800-character chunks; oversized paragraphs are split.
    nonisolated static func chunkTexts(from pageText: String) -> [String] {
        let paragraphs = pageText
            .components(separatedBy: "\n\n")
            .flatMap { paragraph -> [String] in
                paragraph.count <= 1_200 ? [paragraph] : splitLongParagraph(paragraph)
            }

        var result: [String] = []
        var current = ""
        for paragraph in paragraphs {
            let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if current.isEmpty {
                current = trimmed
            } else if current.count + trimmed.count + 1 <= 800 {
                current += "\n" + trimmed
            } else {
                result.append(current)
                current = trimmed
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result.filter { $0.count >= 80 }
    }

    private nonisolated static func splitLongParagraph(_ paragraph: String) -> [String] {
        var pieces: [String] = []
        var current = ""
        for line in paragraph.split(separator: "\n") {
            if current.count + line.count + 1 > 800, !current.isEmpty {
                pieces.append(current)
                current = String(line)
            } else {
                current = current.isEmpty ? String(line) : current + "\n" + line
            }
        }
        if !current.isEmpty {
            pieces.append(current)
        }
        return pieces
    }

    /// Lowercase alphanumeric runs of length at least 2. A standalone dotted
    /// number such as "1.1" or "3.21" is one token: the period belongs to the
    /// theorem, section, or equation number. A digit that touches a letter
    /// ("2.7a", "v1.2") still splits on the period.
    nonisolated static func tokenize(_ text: String) -> [String] {
        let folded = text.lowercased()
        var tokens: [String] = []
        var cursor = folded.startIndex
        var index = folded.startIndex
        while index < folded.endIndex {
            if let end = standaloneDottedNumberEnd(in: folded, at: index) {
                if cursor < index {
                    tokens.append(contentsOf: alphanumericRuns(in: String(folded[cursor..<index])))
                }
                let number = String(folded[index..<end])
                if number.count >= 2 {
                    tokens.append(number)
                }
                index = end
                cursor = end
                continue
            }
            index = folded.index(after: index)
        }
        if cursor < folded.endIndex {
            tokens.append(contentsOf: alphanumericRuns(in: String(folded[cursor...])))
        }
        return tokens
    }

    private nonisolated static func alphanumericRuns(in text: String) -> [String] {
        text.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
    }

    /// End of a dotted number that starts at `start`, or nil when `start` is
    /// not the first digit of one. The character before and after the number
    /// must not be alphanumeric.
    private nonisolated static func standaloneDottedNumberEnd(
        in text: String,
        at start: String.Index
    ) -> String.Index? {
        guard isASCIIDigit(text[start]) else { return nil }
        if start > text.startIndex, isAlphanumeric(text[text.index(before: start)]) {
            return nil
        }
        var index = consumeASCIIDigits(text, from: start)
        var sawDot = false
        while index < text.endIndex, text[index] == "." {
            let afterDot = text.index(after: index)
            guard afterDot < text.endIndex, isASCIIDigit(text[afterDot]) else { break }
            index = consumeASCIIDigits(text, from: afterDot)
            sawDot = true
        }
        guard sawDot else { return nil }
        if index < text.endIndex, isAlphanumeric(text[index]) { return nil }
        return index
    }

    private nonisolated static func consumeASCIIDigits(
        _ text: String,
        from start: String.Index
    ) -> String.Index {
        var index = start
        while index < text.endIndex, isASCIIDigit(text[index]) {
            index = text.index(after: index)
        }
        return index
    }

    private nonisolated static func isASCIIDigit(_ character: Character) -> Bool {
        guard let value = character.asciiValue else { return false }
        return value >= 48 && value <= 57
    }

    private nonisolated static func isAlphanumeric(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
    }
}
