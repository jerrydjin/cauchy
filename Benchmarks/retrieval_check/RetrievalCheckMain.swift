import Darwin
import Foundation
import PDFKit

/// Passage-retrieval check for `LexicalDocumentIndex`.
///
/// One question is embedded and retrieved the way `AskContextRetriever` does
/// when the reader has no selection and no current page: the query is the
/// question plus a trailing space, the query vector comes from
/// `SentenceEmbedder`, and the top 5 passages are reciprocal-rank fusion of
/// BM25 with the semantic ranking. The BM25 column passes `queryVector: nil`,
/// which is the app's lexical-only path.
///
/// Gold spans are checked against PDFKit page text before any score is
/// recorded. A missing span fails the run.

struct Fixture: Decodable {
    var papers: [Paper]
    var questions: [Question]
}

struct Paper: Decodable {
    var id: String
    var cohort: String
    var title: String
    var pages: Int
}

struct Question: Decodable {
    var id: String
    var paper: String
    var cohort: String
    var title: String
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

struct QuestionScore: Encodable {
    var id: String
    var paper: String
    var cohort: String
    var type: String
    var goldPages: [Int]
    var fusedPages: [Int]
    var fusedRank: Int
    var bm25Pages: [Int]
    var bm25Rank: Int
}

struct PaperTiming: Encodable {
    var paper: String
    var buildCpuMs: Int
    var buildWallMs: Int
    var firstAskWallMs: Int
}

struct Report: Encodable {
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

func rank(of pages: [Int], gold: [Int]) -> Int {
    let wanted = Set(gold)
    for (offset, page) in pages.enumerated() where wanted.contains(page) {
        return offset + 1
    }
    return 0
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
                    "\(question.id) gold span is not in the PDFKit text of \(question.paper) page \(page): \(question.goldSpan)"
                )
            }
        }
    }
}

func score(
    questions: [Question],
    papersDirectory: URL,
    queryModel: SentenceEmbedder.Model,
    queryModelLoadCpuMs: Int,
    queryModelLoadWallMs: Int
) throws -> Report {
    let grouped = Dictionary(grouping: questions, by: \.paper)
    let paperOrder = questions.reduce(into: [String]()) { order, question in
        if !order.contains(question.paper) { order.append(question.paper) }
    }
    var scores: [QuestionScore] = []
    var timings: [PaperTiming] = []

    for paper in paperOrder {
        let url = papersDirectory.appendingPathComponent("\(paper).pdf")
        let paperQuestions = grouped[paper] ?? []
        let wallStart = Clock.wall()
        let cpuStart = Clock.cpu()
        guard let index = LexicalDocumentIndex.build(documentURL: url) else {
            throw CheckError.message("index build failed for \(paper)")
        }
        let buildCpu = Clock.cpu() - cpuStart
        let buildWall = Clock.wall() - wallStart

        guard let first = paperQuestions.first else { continue }
        _ = try retrieve(first, index: index, queryModel: queryModel).fused
        let firstAsk = Clock.wall() - wallStart

        // The first question was answered inside the first-ask clock. Score
        // every question, including that one, with a fresh call. Retrieval is
        // a pure function of the index and the query.
        for question in paperQuestions {
            let result = try retrieve(question, index: index, queryModel: queryModel)
            let gold = question.goldPages
            scores.append(QuestionScore(
                id: question.id,
                paper: question.paper,
                cohort: question.cohort,
                type: question.type,
                goldPages: gold,
                fusedPages: result.fused,
                fusedRank: rank(of: result.fused, gold: gold),
                bm25Pages: result.lexical,
                bm25Rank: rank(of: result.lexical, gold: gold)
            ))
        }
        timings.append(PaperTiming(
            paper: paper,
            buildCpuMs: Int(buildCpu / 1_000_000),
            buildWallMs: Int(buildWall / 1_000_000),
            firstAskWallMs: Int(firstAsk / 1_000_000)
        ))
    }
    return Report(
        questions: scores,
        timings: TimingBlock(
            queryModelLoadCpuMs: queryModelLoadCpuMs,
            queryModelLoadWallMs: queryModelLoadWallMs,
            papers: timings
        )
    )
}

func retrieve(
    _ question: Question,
    index: LexicalDocumentIndex,
    queryModel: SentenceEmbedder.Model
) throws -> (fused: [Int], lexical: [Int]) {
    let selectedText = ""
    let query = question.question + " " + selectedText.prefix(200)
    guard let queryVector = queryModel.vector(for: String(query)) else {
        throw CheckError.message("query embedding failed for \(question.id)")
    }
    let fused = index.passageRecords(
        matching: String(query),
        queryVector: queryVector,
        limit: 5,
        excludingPage: nil
    )
    let lexical = index.passageRecords(
        matching: String(query),
        queryVector: nil,
        limit: 5,
        excludingPage: nil
    )
    return (pages(of: fused), pages(of: lexical))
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
struct RetrievalCheckMain {
    static func main() {
        do {
            guard let questionsPath = argument("questions"),
                  let papersPath = argument("papers"),
                  let outputPath = argument("output") else {
                throw CheckError.message("usage: RetrievalCheck --questions <json> --papers <dir> --output <json>")
            }
            let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: questionsPath)))
            let knownPapers = Set(fixture.papers.map(\.id))
            for question in fixture.questions where !knownPapers.contains(question.paper) {
                throw CheckError.message("\(question.id) names \(question.paper), which is not in the fixture paper list")
            }
            let papersDirectory = URL(fileURLWithPath: papersPath, isDirectory: true)
            try requireGoldSpans(questions: fixture.questions, papersDirectory: papersDirectory)
            let loadWall = Clock.wall()
            let loadCpu = Clock.cpu()
            guard let queryModel = SentenceEmbedder.makeModel() else {
                throw CheckError.message("NLContextualEmbedding failed to load; fused retrieval cannot be scored")
            }
            let report = try score(
                questions: fixture.questions,
                papersDirectory: papersDirectory,
                queryModel: queryModel,
                queryModelLoadCpuMs: Int((Clock.cpu() - loadCpu) / 1_000_000),
                queryModelLoadWallMs: Int((Clock.wall() - loadWall) / 1_000_000)
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.keyEncodingStrategy = .convertToSnakeCase
            let data = try encoder.encode(report)
            try data.write(to: URL(fileURLWithPath: outputPath))
            let fusedHits = report.questions.filter { $0.fusedRank > 0 }.count
            let lexicalHits = report.questions.filter { $0.bm25Rank > 0 }.count
            print("scored \(report.questions.count) questions, fused hit@5 \(fusedHits), bm25 hit@5 \(lexicalHits)")
        } catch {
            let message = "retrieval check failed: \(error)\n"
            FileHandle.standardError.write(Data(message.utf8))
            exit(1)
        }
    }
}
