import Darwin
import Foundation
import PDFKit

/// Measurement of retrieval rankers on the PR #76 question fixture.
///
/// Variants were chosen before this run, from the shape of the production
/// fusion, and every one of them is reported.
///
/// Production `passageRecords` gives BM25 and the semantic top
/// `measuredSemanticCap` one reciprocal-rank vote each, with k =
/// `measuredRrfK` (60). An equal vote lets a semantic neighbor trade places
/// with a lexical hit. The keyword-weighted alternatives, fixed in advance:
///
/// - `rrf_bm25_x2`: the same two lists, BM25's vote counted twice.
/// - `rrf_bm25_x3`: the same two lists, BM25's vote counted three times.
/// - `bm25_top20_rerank`: cosine reorders BM25's top 20 only. A page BM25
///   did not already retrieve cannot enter. Ties keep BM25 order.
///
/// `bm25` and `rrf` are the production calls (`queryVector` nil, and today's
/// fusion). The harness recomputes equal-weight RRF from the measured lists
/// and fails if those pages differ from `passageRecords`.
///
/// Lexical lean, also fixed before the run. Tokens are
/// `LexicalDocumentIndex.tokenize` (lowercase, alphanumeric runs, length at
/// least 2). A content term is a token outside the stop list below. A
/// question shares a rare term with its gold span when at least one shared
/// content term has document frequency 1 in that paper's chunks, and a
/// moderately rare term when the frequency is from 1 to 3. The set is flagged
/// as lexically tilted if at least half the questions share a content term
/// with document frequency at most 3. Single-character tokens, including
/// theorem numbers such as the "1" in "1.1", are dropped by the tokenizer;
/// those shared dropped tokens are counted separately.

let rerankPool = 20
let answerLimit = 5

let stopwords: Set<String> = [
    "a", "an", "the", "of", "and", "or", "to", "in", "on", "for", "with", "by",
    "as", "at", "from", "into", "over", "under", "that", "this", "these", "those",
    "is", "are", "was", "were", "be", "been", "being", "it", "its", "which",
    "where", "when", "what", "who", "whom", "whose", "how", "does", "do", "did",
    "not", "no", "nor", "but", "if", "then", "than", "so", "such", "only", "also",
    "can", "may", "let", "we", "our", "their", "his", "her", "they", "them",
    "there", "here", "both", "each", "all", "any", "some", "other", "between",
    "about", "after", "before", "above", "below", "through", "during", "without",
    "within", "via", "per", "vs"
]

struct Fixture: Decodable {
    var papers: [Paper]
    var questions: [Question]
}

struct Paper: Decodable {
    var id: String
    var cohort: String
    var title: String
}

struct Question: Decodable {
    var id: String
    var paper: String
    var cohort: String
    var type: String
    var question: String
    var goldPages: [Int]
    var goldSpan: String

    enum CodingKeys: String, CodingKey {
        case id, paper, cohort, title, type, question
        case goldPages = "gold_pages"
        case goldSpan = "gold_span"
    }
}

struct SharedTerm: Encodable {
    var term: String
    var documentFrequency: Int
}

struct LexicalLean: Encodable {
    var sharedContentTerms: [SharedTerm]
    var sharedShortTokens: [String]
}

struct QuestionScore: Encodable {
    var id: String
    var paper: String
    var cohort: String
    var type: String
    var goldPages: [Int]
    var ranks: [String: Int]
    var pages: [String: [Int]]
    var lexical: LexicalLean
}

struct PaperTiming: Encodable {
    var paper: String
    var bm25BuildCpuMs: Int
    var bm25BuildWallMs: Int
    var embedBuildCpuMs: Int
    var embedBuildWallMs: Int
}

struct Report: Encodable {
    var rankers: [String]
    var questions: [QuestionScore]
    var timings: TimingBlock
}

struct TimingBlock: Encodable {
    var queryModelLoadCpuMs: Int
    var queryModelLoadWallMs: Int
    var papers: [PaperTiming]
}

enum CheckError: Error, CustomStringConvertible {
    case message(String)
    var description: String { switch self { case .message(let text): return text } }
}

struct Clock {
    static func wall() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    static func cpu() -> UInt64 {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return nanos(usage.ru_utime) + nanos(usage.ru_stime)
    }

    private static func nanos(_ time: timeval) -> UInt64 {
        UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_usec) * 1_000
    }
}

func fold(_ text: String) -> String {
    var normalized = text.precomposedStringWithCompatibilityMapping
    let ligatures = ["\u{00AD}": "", "ﬁ": "fi", "ﬂ": "fl", "ﬀ": "ff", "ﬃ": "ffi", "ﬄ": "ffl"]
    for (from, into) in ligatures {
        normalized = normalized.replacingOccurrences(of: from, with: into)
    }
    var folded = ""
    folded.reserveCapacity(normalized.count)
    for scalar in normalized.unicodeScalars where CharacterSet.alphanumerics.contains(scalar) {
        folded.append(contentsOf: String(scalar).lowercased())
    }
    return folded
}

func pages(of passages: [DocumentPassage]) -> [Int] {
    passages.map { passage in
        guard let marker = passage.text.range(of: "[p. ") else { return -1 }
        let digits = passage.text[marker.upperBound...].prefix { $0.isNumber }
        return Int(digits) ?? -1
    }
}

func pages(of chunkIndices: [Int], rankings: MeasuredRankings) -> [Int] {
    chunkIndices.map { rankings.pageByChunk[$0] }
}

func rank(of pages: [Int], gold: [Int]) -> Int {
    let wanted = Set(gold)
    for (offset, page) in pages.enumerated() where wanted.contains(page) {
        return offset + 1
    }
    return 0
}

func queryText(for question: Question) -> String {
    let selectedText = ""
    return question.question + " " + selectedText.prefix(200)
}

func fuse(
    lexical: [Int],
    semantic: [Int],
    lexicalWeight: Double,
    semanticWeight: Double,
    k: Double,
    limit: Int
) -> [Int] {
    var fused: [Int: Double] = [:]
    for (offset, chunk) in lexical.enumerated() {
        fused[chunk, default: 0] += lexicalWeight / (k + Double(offset + 1))
    }
    for (offset, chunk) in semantic.enumerated() {
        fused[chunk, default: 0] += semanticWeight / (k + Double(offset + 1))
    }
    return fused
        .sorted { $0.value > $1.value }
        .prefix(limit)
        .map(\.key)
}

func rerank(lexical: [Int], cosine: [Double?], pool: Int, limit: Int) -> [Int] {
    let candidates = Array(lexical.prefix(pool))
    let ordered = candidates.sorted { lhs, rhs in
        (cosine[lhs] ?? -Double.infinity) > (cosine[rhs] ?? -Double.infinity)
    }
    return Array(ordered.prefix(limit))
}

func shortTokens(_ text: String) -> [String] {
    text.lowercased()
        .components(separatedBy: CharacterSet.alphanumerics.inverted)
        .filter { $0.count == 1 }
}

func displayTypes(for questions: [Question]) throws -> [String: String] {
    var namedSeen: [String: Int] = [:]
    var types: [String: String] = [:]
    for question in questions {
        if question.type == "named" {
            namedSeen[question.paper, default: 0] += 1
            let seen = namedSeen[question.paper] ?? 0
            types[question.id] = seen == 1 ? "named" : "second_named"
        } else {
            types[question.id] = question.type
        }
    }
    for (paper, count) in namedSeen where count != 2 {
        throw CheckError.message("\(paper) has \(count) named questions, expected 2")
    }
    return types
}

func requireGoldSpans(questions: [Question], papersDirectory: URL) throws {
    for question in questions {
        let url = papersDirectory.appendingPathComponent("\(question.paper).pdf")
        guard let document = PDFDocument(url: url) else {
            throw CheckError.message("could not open \(url.path)")
        }
        let span = fold(question.goldSpan)
        guard span.count >= 24 else {
            throw CheckError.message("\(question.id) gold span folds to \(span.count) characters")
        }
        for page in question.goldPages {
            let index = page - 1
            guard index >= 0, index < document.pageCount, let text = document.page(at: index)?.string else {
                throw CheckError.message("\(question.id) has no PDFKit text on page \(page)")
            }
            if !fold(text).contains(span) {
                throw CheckError.message(
                    "\(question.id) gold span is not in the PDFKit text of \(question.paper) page \(page)"
                )
            }
        }
    }
}

func lexicalLean(of question: Question, index: LexicalDocumentIndex) -> LexicalLean {
    let questionTerms = Set(LexicalDocumentIndex.tokenize(question.question)).subtracting(stopwords)
    let spanTerms = Set(LexicalDocumentIndex.tokenize(question.goldSpan))
    let shared = questionTerms.intersection(spanTerms).sorted()
    let terms = shared.map { term in
        SharedTerm(term: term, documentFrequency: index.measuredDocumentFrequency(of: term))
    }
    let short = Set(shortTokens(question.question))
        .intersection(shortTokens(question.goldSpan))
        .sorted()
    return LexicalLean(sharedContentTerms: terms, sharedShortTokens: short)
}

func score(
    questions: [Question],
    types: [String: String],
    papersDirectory: URL,
    queryModel: SentenceEmbedder.Model,
    queryModelLoadCpuMs: Int,
    queryModelLoadWallMs: Int
) throws -> Report {
    let rankers = ["bm25", "rrf", "rrf_bm25_x2", "rrf_bm25_x3", "bm25_top20_rerank"]
    let grouped = Dictionary(grouping: questions, by: \.paper)
    let paperOrder = questions.reduce(into: [String]()) { order, question in
        if !order.contains(question.paper) { order.append(question.paper) }
    }
    var scores: [QuestionScore] = []
    var timings: [PaperTiming] = []
    let k = LexicalDocumentIndex.measuredRrfK

    for paper in paperOrder {
        let url = papersDirectory.appendingPathComponent("\(paper).pdf")
        let paperQuestions = grouped[paper] ?? []

        let bm25WallStart = Clock.wall()
        let bm25CpuStart = Clock.cpu()
        guard let lexicalIndex = LexicalDocumentIndex.build(documentURL: url, embed: false) else {
            throw CheckError.message("BM25 build failed for \(paper)")
        }
        let bm25Cpu = Clock.cpu() - bm25CpuStart
        let bm25Wall = Clock.wall() - bm25WallStart

        let embedWallStart = Clock.wall()
        let embedCpuStart = Clock.cpu()
        guard let index = LexicalDocumentIndex.build(documentURL: url, embed: true) else {
            throw CheckError.message("embedding build failed for \(paper)")
        }
        let embedCpu = Clock.cpu() - embedCpuStart
        let embedWall = Clock.wall() - embedWallStart

        if lexicalIndex.measuredChunkCount != index.measuredChunkCount {
            throw CheckError.message(
                "\(paper) chunk count changed when embeddings were skipped: \(lexicalIndex.measuredChunkCount) vs \(index.measuredChunkCount)"
            )
        }

        for question in paperQuestions {
            let query = queryText(for: question)
            guard let queryVector = queryModel.vector(for: query) else {
                throw CheckError.message("query embedding failed for \(question.id)")
            }
            let productionBM25 = pages(of: index.passageRecords(
                matching: query, queryVector: nil, limit: answerLimit, excludingPage: nil
            ))
            let lexicalOnlyBM25 = pages(of: lexicalIndex.passageRecords(
                matching: query, queryVector: nil, limit: answerLimit, excludingPage: nil
            ))
            if productionBM25 != lexicalOnlyBM25 {
                throw CheckError.message(
                    "\(question.id) BM25 pages changed when embeddings were skipped: \(productionBM25) vs \(lexicalOnlyBM25)"
                )
            }
            let productionRRF = pages(of: index.passageRecords(
                matching: query, queryVector: queryVector, limit: answerLimit, excludingPage: nil
            ))
            let measured = index.measuredRankings(
                matching: query, queryVector: queryVector, excludingPage: nil
            )
            if measured.semanticChunkIndices.count > LexicalDocumentIndex.measuredSemanticCap {
                throw CheckError.message("\(question.id) semantic list is longer than the production cap")
            }
            let equalWeight = pages(of: fuse(
                lexical: measured.lexicalChunkIndices,
                semantic: measured.semanticChunkIndices,
                lexicalWeight: 1,
                semanticWeight: 1,
                k: k,
                limit: answerLimit
            ), rankings: measured)
            if equalWeight != productionRRF {
                throw CheckError.message(
                    "\(question.id) equal-weight fusion \(equalWeight) does not match passageRecords \(productionRRF)"
                )
            }
            let weighted2 = pages(of: fuse(
                lexical: measured.lexicalChunkIndices,
                semantic: measured.semanticChunkIndices,
                lexicalWeight: 2,
                semanticWeight: 1,
                k: k,
                limit: answerLimit
            ), rankings: measured)
            let weighted3 = pages(of: fuse(
                lexical: measured.lexicalChunkIndices,
                semantic: measured.semanticChunkIndices,
                lexicalWeight: 3,
                semanticWeight: 1,
                k: k,
                limit: answerLimit
            ), rankings: measured)
            let reranked = pages(of: rerank(
                lexical: measured.lexicalChunkIndices,
                cosine: measured.cosineByChunk,
                pool: rerankPool,
                limit: answerLimit
            ), rankings: measured)
            let byRanker = [
                "bm25": productionBM25,
                "rrf": productionRRF,
                "rrf_bm25_x2": weighted2,
                "rrf_bm25_x3": weighted3,
                "bm25_top20_rerank": reranked
            ]
            var ranks: [String: Int] = [:]
            for (name, retrieved) in byRanker {
                ranks[name] = rank(of: retrieved, gold: question.goldPages)
            }
            guard let type = types[question.id] else {
                throw CheckError.message("\(question.id) has no display type")
            }
            scores.append(QuestionScore(
                id: question.id,
                paper: question.paper,
                cohort: question.cohort,
                type: type,
                goldPages: question.goldPages,
                ranks: ranks,
                pages: byRanker,
                lexical: lexicalLean(of: question, index: index)
            ))
        }
        timings.append(PaperTiming(
            paper: paper,
            bm25BuildCpuMs: Int(bm25Cpu / 1_000_000),
            bm25BuildWallMs: Int(bm25Wall / 1_000_000),
            embedBuildCpuMs: Int(embedCpu / 1_000_000),
            embedBuildWallMs: Int(embedWall / 1_000_000)
        ))
    }
    return Report(
        rankers: rankers,
        questions: scores,
        timings: TimingBlock(
            queryModelLoadCpuMs: queryModelLoadCpuMs,
            queryModelLoadWallMs: queryModelLoadWallMs,
            papers: timings
        )
    )
}

func argument(_ name: String) -> String? {
    let prefix = "--\(name)="
    if let inline = CommandLine.arguments.first(where: { $0.hasPrefix(prefix) }) {
        return String(inline.dropFirst(prefix.count))
    }
    guard let index = CommandLine.arguments.firstIndex(of: "--\(name)"),
          index + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[index + 1]
}

@main
struct RetrievalRankersMain {
    static func main() {
        do {
            guard let questionsPath = argument("questions"),
                  let papersPath = argument("papers"),
                  let outputPath = argument("output") else {
                throw CheckError.message(
                    "usage: RetrievalRankers --questions <json> --papers <dir> --output <json>"
                )
            }
            let fixture = try JSONDecoder().decode(
                Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: questionsPath))
            )
            let knownPapers = Set(fixture.papers.map(\.id))
            for question in fixture.questions where !knownPapers.contains(question.paper) {
                throw CheckError.message("\(question.id) names \(question.paper), which is not in the fixture paper list")
            }
            let types = try displayTypes(for: fixture.questions)
            let papersDirectory = URL(fileURLWithPath: papersPath, isDirectory: true)
            try requireGoldSpans(questions: fixture.questions, papersDirectory: papersDirectory)
            let loadWall = Clock.wall()
            let loadCpu = Clock.cpu()
            guard let queryModel = SentenceEmbedder.makeModel() else {
                throw CheckError.message("NLContextualEmbedding failed to load")
            }
            let report = try score(
                questions: fixture.questions,
                types: types,
                papersDirectory: papersDirectory,
                queryModel: queryModel,
                queryModelLoadCpuMs: Int((Clock.cpu() - loadCpu) / 1_000_000),
                queryModelLoadWallMs: Int((Clock.wall() - loadWall) / 1_000_000)
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.keyEncodingStrategy = .convertToSnakeCase
            try encoder.encode(report).write(to: URL(fileURLWithPath: outputPath))
            let hits = report.questions.filter { ($0.ranks["rrf"] ?? 0) > 0 }.count
            print("scored \(report.questions.count) questions, production RRF hit@5 \(hits)")
        } catch {
            let message = "retrieval rankers failed: \(error)\n"
            FileHandle.standardError.write(Data(message.utf8))
            exit(1)
        }
    }
}
