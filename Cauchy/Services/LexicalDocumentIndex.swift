import Foundation
import PDFKit

/// One already-chunked piece of the document, used by tests and the on-disk
/// cache to rebuild an index without parsing a PDF.
struct LexicalChunkSeed: Sendable {
    var pageIndex: Int
    var text: String
    var location: PDFTextLocation?
}

/// Immutable hybrid index over paragraph-sized chunks of the document: BM25
/// always, fused with on-device sentence embeddings when the embedding model
/// is available. The first ask builds it (or loads the per-document cache).
/// Opening a document does not. Powers ask-time retrieval so the assistant can
/// see relevant passages from pages other than the selection.
struct LexicalDocumentIndex: DocumentIndexProtocol, Sendable {
    private struct Chunk: Sendable {
        let pageIndex: Int
        let text: String
        let location: PDFTextLocation?
        let termFrequencies: [String: Int]
        let tokenCount: Int
    }

    private let chunks: [Chunk]
    /// Parallel to `chunks`; nil when the embedding model was unavailable at
    /// build time (retrieval is then lexical-only). Individual entries are nil
    /// when a single chunk failed to embed.
    private let chunkEmbeddings: [[Float]?]?
    private let documentFrequencies: [String: Int]
    private let averageTokenCount: Double

    /// True when this build attempted chunk embeddings. False means the model
    /// was unavailable and retrieval is lexical-only; that result is not cached,
    /// so a later ask can still pick up the model.
    var storesEmbeddings: Bool { chunkEmbeddings != nil }
    var indexedChunkCount: Int { chunks.count }

    private static let k1 = 1.5
    private static let b = 0.75
    /// Reciprocal Rank Fusion constant (standard choice).
    private static let rrfK = 60.0

    /// Opens its own PDFDocument instance so background building never races
    /// the live PDFView (same pattern as LLMReferenceIndexBuilder). Returns nil
    /// when the file cannot be read, nothing is indexable, or the task is
    /// cancelled — a cancel never yields a partial embedding set.
    nonisolated static func build(documentURL: URL) -> LexicalDocumentIndex? {
        guard let document = PDFDocument(url: documentURL) else { return nil }
        guard let pieces = pieces(from: document) else { return nil }
        if Task.isCancelled { return nil }

        // Embeddings are best-effort: no model, no semantic ranking — never
        // fail the build over it. Each chunk is its own cancellation point so
        // closing the document stops the CPU burn without publishing a partial
        // index (a partial set would change which passages an ask retrieves).
        var chunkEmbeddings: [[Float]?]?
        if let model = SentenceEmbedder.makeModel() {
            var vectors: [[Float]?] = []
            vectors.reserveCapacity(pieces.count)
            for piece in pieces {
                if Task.isCancelled { return nil }
                vectors.append(SentenceEmbedder.vector(for: piece.text, using: model))
            }
            chunkEmbeddings = vectors
        }

        return LexicalDocumentIndex(pieces: pieces, embeddings: chunkEmbeddings)
    }

    /// Assembles an index from chunks that were already split the way `build`
    /// splits a page. Embeddings, when present, are parallel to `chunks` before
    /// the short-chunk filter; a dropped chunk drops its vector too.
    nonisolated static func indexed(
        chunks: [LexicalChunkSeed],
        embeddings: [[Float]?]?
    ) -> LexicalDocumentIndex? {
        var pieces: [Piece] = []
        var keptEmbeddings: [[Float]?] = []
        for (offset, chunk) in chunks.enumerated() {
            guard tokenize(chunk.text).count >= 8 else { continue }
            pieces.append(Piece(pageIndex: chunk.pageIndex, text: chunk.text, location: chunk.location))
            if let embeddings {
                keptEmbeddings.append(offset < embeddings.count ? embeddings[offset] : nil)
            }
        }
        guard !pieces.isEmpty else { return nil }
        return LexicalDocumentIndex(
            pieces: pieces,
            embeddings: embeddings == nil ? nil : keptEmbeddings
        )
    }

    func serialized() -> Data {
        LexicalIndexCodec.encode(
            chunks: chunks.map { chunk in
                LexicalCodecChunk(pageIndex: chunk.pageIndex, text: chunk.text, location: chunk.location)
            },
            embeddings: chunkEmbeddings
        )
    }

    nonisolated static func fromSerialized(_ data: Data) -> LexicalDocumentIndex? {
        guard let decoded = LexicalIndexCodec.decode(data) else { return nil }
        let pieces = decoded.chunks.map {
            Piece(pageIndex: $0.pageIndex, text: $0.text, location: $0.location)
        }
        return LexicalDocumentIndex(pieces: pieces, embeddings: decoded.embeddings)
    }

    private struct Piece {
        var pageIndex: Int
        var text: String
        var location: PDFTextLocation?
    }

    private init(pieces: [Piece], embeddings: [[Float]?]?) {
        let chunks = pieces.map { piece -> Chunk in
            let tokens = Self.tokenize(piece.text)
            var frequencies: [String: Int] = [:]
            for token in tokens {
                frequencies[token, default: 0] += 1
            }
            return Chunk(
                pageIndex: piece.pageIndex,
                text: piece.text,
                location: piece.location,
                termFrequencies: frequencies,
                tokenCount: tokens.count
            )
        }
        self.chunks = chunks
        // A mismatched vector list would either crash the ranker or silently
        // change fusion. Drop it instead; callers that care already aligned it.
        if let embeddings, embeddings.count == chunks.count {
            self.chunkEmbeddings = embeddings
        } else {
            self.chunkEmbeddings = nil
        }
        var documentFrequencies: [String: Int] = [:]
        for chunk in chunks {
            for term in chunk.termFrequencies.keys {
                documentFrequencies[term, default: 0] += 1
            }
        }
        self.documentFrequencies = documentFrequencies
        self.averageTokenCount = chunks.isEmpty
            ? 0
            : Double(chunks.reduce(0) { $0 + $1.tokenCount }) / Double(chunks.count)
    }

    /// Nil means cancelled or empty. Cancellation is not reported separately:
    /// both cases leave the ask with no index rather than a partial one.
    private nonisolated static func pieces(from document: PDFDocument) -> [Piece]? {
        if Task.isCancelled { return nil }
        var pieces: [Piece] = []
        for pageIndex in 0..<document.pageCount {
            if Task.isCancelled { return nil }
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
                guard tokenize(chunkText).count >= 8 else { continue }
                pieces.append(Piece(pageIndex: pageIndex, text: chunkText, location: location))
            }
        }
        return pieces.isEmpty ? nil : pieces
    }

    func passages(matching query: String, limit: Int, excludingPage: Int?) -> [String] {
        passages(matching: query, queryVector: nil, limit: limit, excludingPage: excludingPage)
    }

    func passages(
        matching query: String,
        queryVector: [Float]?,
        limit: Int,
        excludingPage: Int?
    ) -> [String] {
        passageRecords(
            matching: query,
            queryVector: queryVector,
            limit: limit,
            excludingPage: excludingPage
        ).map(\.text)
    }

    func passageRecords(
        matching query: String,
        queryVector: [Float]?,
        limit: Int,
        excludingPage: Int?
    ) -> [DocumentPassage] {
        guard limit > 0 else { return [] }
        let lexicalRanking = lexicalRanking(query: query, excludingPage: excludingPage)

        guard let queryVector, chunkEmbeddings != nil else {
            return records(Array(lexicalRanking.prefix(limit)))
        }
        let semanticRanking = semanticRanking(queryVector: queryVector, excludingPage: excludingPage)
        guard !semanticRanking.isEmpty else {
            return records(Array(lexicalRanking.prefix(limit)))
        }

        // Reciprocal Rank Fusion: robust to the incomparable score scales of
        // BM25 and cosine similarity.
        var fused: [Int: Double] = [:]
        for (rank, chunkIndex) in lexicalRanking.enumerated() {
            fused[chunkIndex, default: 0] += 1 / (Self.rrfK + Double(rank + 1))
        }
        for (rank, chunkIndex) in semanticRanking.enumerated() {
            fused[chunkIndex, default: 0] += 1 / (Self.rrfK + Double(rank + 1))
        }

        let top = fused
            .sorted { $0.value > $1.value }
            .prefix(limit)
            .map(\.key)
        return records(top)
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

    /// Chunk indices ranked by cosine similarity, best first, capped so weak
    /// tail matches can't pile up RRF contributions. (Contextual-embedding
    /// similarities sit in a narrow band, so absolute floors are meaningless —
    /// only the ranking is trustworthy.)
    private func semanticRanking(queryVector: [Float], excludingPage: Int?) -> [Int] {
        guard let chunkEmbeddings else { return [] }
        var scored: [(index: Int, similarity: Double)] = []
        for (index, embedding) in chunkEmbeddings.enumerated() {
            guard index < chunks.count, let embedding else { continue }
            if let excludingPage, chunks[index].pageIndex == excludingPage { continue }
            scored.append((index, SentenceEmbedder.cosineSimilarity(queryVector, embedding)))
        }
        return scored
            .sorted { $0.similarity > $1.similarity }
            .prefix(30)
            .map(\.index)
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

    nonisolated static func tokenize(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
    }
}

private struct LexicalCodecChunk {
    var pageIndex: Int
    var text: String
    var location: PDFTextLocation?
}

/// Raw little-endian encoding of chunks and embedding bits. Floats are stored
/// as their IEEE bits so a cache load ranks exactly like the build that wrote
/// it. A truncated or unfamiliar file decodes as nil and is rebuilt.
private enum LexicalIndexCodec {
    private static let magic = Data("CLEX".utf8)
    private static let version: UInt32 = 1
    private static let maxChunks = 200_000
    private static let maxStringBytes = 1_000_000
    private static let maxDimension = 8_192

    static func encode(chunks: [LexicalCodecChunk], embeddings: [[Float]?]?) -> Data {
        var writer = Writer()
        writer.bytes(magic)
        writer.u32(version)
        writer.u32(UInt32(chunks.count))
        for chunk in chunks {
            writer.i64(chunk.pageIndex)
            writer.string(chunk.text)
            if let location = chunk.location {
                writer.u8(1)
                writer.i64(location.pageIndex)
                writer.string(location.matchedText)
                writer.i64(location.startOffset)
                writer.i64(location.endOffset)
            } else {
                writer.u8(0)
            }
        }
        if let embeddings, embeddings.count == chunks.count {
            writer.u8(1)
            for embedding in embeddings {
                if let embedding {
                    writer.u8(1)
                    writer.u32(UInt32(embedding.count))
                    for value in embedding {
                        writer.u32(value.bitPattern)
                    }
                } else {
                    writer.u8(0)
                }
            }
        } else {
            writer.u8(0)
        }
        return writer.data
    }

    static func decode(_ data: Data) -> (chunks: [LexicalCodecChunk], embeddings: [[Float]?]?)? {
        var reader = Reader(data: data)
        guard reader.bytes(4) == magic, reader.u32() == version else { return nil }
        guard let count = reader.u32(), count > 0, count <= UInt32(maxChunks) else { return nil }
        var pieces: [LexicalCodecChunk] = []
        pieces.reserveCapacity(Int(count))
        for _ in 0..<count {
            guard let pageIndex = reader.i64(), let text = reader.string() else { return nil }
            guard let flag = reader.u8() else { return nil }
            let location: PDFTextLocation?
            if flag == 1 {
                guard let locationPage = reader.i64(),
                      let matched = reader.string(),
                      let start = reader.i64(),
                      let end = reader.i64() else { return nil }
                location = PDFTextLocation(
                    pageIndex: locationPage,
                    matchedText: matched,
                    startOffset: start,
                    endOffset: end
                )
            } else if flag == 0 {
                location = nil
            } else {
                return nil
            }
            pieces.append(LexicalCodecChunk(pageIndex: pageIndex, text: text, location: location))
        }
        guard let embeddingFlag = reader.u8() else { return nil }
        let embeddings: [[Float]?]?
        if embeddingFlag == 0 {
            embeddings = nil
        } else if embeddingFlag == 1 {
            var vectors: [[Float]?] = []
            vectors.reserveCapacity(pieces.count)
            for _ in pieces {
                guard let present = reader.u8() else { return nil }
                if present == 0 {
                    vectors.append(nil)
                    continue
                }
                guard present == 1, let dimension = reader.u32(), dimension > 0, dimension <= UInt32(maxDimension) else {
                    return nil
                }
                var vector: [Float] = []
                vector.reserveCapacity(Int(dimension))
                for _ in 0..<dimension {
                    guard let bits = reader.u32() else { return nil }
                    vector.append(Float(bitPattern: bits))
                }
                vectors.append(vector)
            }
            embeddings = vectors
        } else {
            return nil
        }
        guard reader.finished else { return nil }
        return (pieces, embeddings)
    }

    private struct Writer {
        var data = Data()

        mutating func bytes(_ data: Data) { self.data.append(data) }
        mutating func u8(_ value: UInt8) { data.append(value) }
        mutating func u32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        mutating func i64(_ value: Int) {
            var little = Int64(value).littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        mutating func string(_ value: String) {
            let utf8 = Data(value.utf8)
            u32(UInt32(utf8.count))
            data.append(utf8)
        }
    }

    private struct Reader {
        let data: Data
        var offset = 0

        var finished: Bool { offset == data.count }

        mutating func bytes(_ count: Int) -> Data? {
            guard count >= 0, offset + count <= data.count else { return nil }
            let slice = data.subdata(in: offset..<(offset + count))
            offset += count
            return slice
        }

        mutating func u8() -> UInt8? {
            guard let data = bytes(1) else { return nil }
            return data.first
        }

        mutating func u32() -> UInt32? {
            guard let data = bytes(4) else { return nil }
            var raw: UInt32 = 0
            withUnsafeMutableBytes(of: &raw) { destination in
                _ = data.copyBytes(to: destination)
            }
            return UInt32(littleEndian: raw)
        }

        mutating func i64() -> Int? {
            guard let data = bytes(8) else { return nil }
            var raw: Int64 = 0
            withUnsafeMutableBytes(of: &raw) { destination in
                _ = data.copyBytes(to: destination)
            }
            return Int(Int64(littleEndian: raw))
        }

        mutating func string() -> String? {
            guard let count = u32(), count <= UInt32(maxStringBytes), let utf8 = bytes(Int(count)) else { return nil }
            return String(bytes: utf8, encoding: .utf8)
        }
    }
}
