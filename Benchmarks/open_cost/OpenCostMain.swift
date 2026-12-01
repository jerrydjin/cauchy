import Darwin
import Foundation
import PDFKit

/// Times a document open: the production lexical-index build, then one ask,
/// then a sleep whose CPU is the idle cost after the index exists.
/// Compiled twice. The `MAIN_ASK` binary uses `origin/main`'s index, which
/// embeds every chunk and embeds the query. The other binary is this branch,
/// which builds BM25 only.
@main
struct OpenCostMain {
    static func main() {
        exit(OpenCost().run())
    }
}

struct PaperTiming: Encodable {
    var id: String
    var pages: Int
    var buildCPUNs: UInt64
    var buildWallNs: UInt64
    var askWallNs: UInt64
    var firstAskWallNs: UInt64
    var idleCPUNs: UInt64
    var passages: Int
}

struct OpenCostReport: Encodable {
    var label: String
    var query: String
    var idleMs: Int
    var papers: [PaperTiming]
}

enum Clock {
    static func wall() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    static func cpu() -> UInt64 {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return nanos(usage.ru_utime) + nanos(usage.ru_stime)
    }

    static func nanos(_ tv: timeval) -> UInt64 {
        UInt64(tv.tv_sec) * 1_000_000_000 + UInt64(tv.tv_usec) * 1_000
    }
}

struct OpenCost {
    var label = "bm25"
    var pdfs: [String] = []
    var output = "Benchmarks/open_cost/out/run.json"
    var idleMs = 0
    let query = "What is the main theorem of this paper? "

    func run() -> Int32 {
        var cost = self
        cost.parse()
        guard !cost.pdfs.isEmpty else {
            fputs("missing --pdf\n", stderr)
            return 2
        }
        var papers: [PaperTiming] = []
        for path in cost.pdfs {
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: url.path) else {
                fputs("missing pdf \(url.path)\n", stderr)
                return 2
            }
            let pages = PDFDocument(url: url)?.pageCount ?? 0
            let built = onUtility { () -> (LexicalDocumentIndex?, UInt64, UInt64) in
                let cpuStart = Clock.cpu()
                let wallStart = Clock.wall()
                let index = LexicalDocumentIndex.build(documentURL: url)
                return (index, Clock.cpu() - cpuStart, Clock.wall() - wallStart)
            }
            guard let index = built.0 else {
                fputs("index build failed \(url.path)\n", stderr)
                return 3
            }
            let idleStart = Clock.cpu()
            if cost.idleMs > 0 {
                usleep(UInt32(cost.idleMs * 1000))
            }
            let idleCPU = Clock.cpu() - idleStart
            let askStart = Clock.wall()
            let passages = ask(index, query: cost.query)
            let askWall = Clock.wall() - askStart
            papers.append(PaperTiming(
                id: url.deletingPathExtension().lastPathComponent,
                pages: pages,
                buildCPUNs: built.1,
                buildWallNs: built.2,
                askWallNs: askWall,
                firstAskWallNs: built.2 + askWall,
                idleCPUNs: idleCPU,
                passages: passages
            ))
        }
        let report = OpenCostReport(label: cost.label, query: cost.query, idleMs: cost.idleMs, papers: papers)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(report)
            let url = URL(fileURLWithPath: cost.output)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url)
        } catch {
            fputs("write failed \(error)\n", stderr)
            return 2
        }
        return 0
    }

    private mutating func parse() {
        let args = CommandLine.arguments
        var index = 1
        func take() -> String? {
            guard args.indices.contains(index + 1) else { return nil }
            index += 1
            return args[index]
        }
        while index < args.count {
            switch args[index] {
            case "--label": label = take() ?? label
            case "--pdf":
                if let path = take() { pdfs.append(path) }
            case "--output": output = take() ?? output
            case "--idle-ms": idleMs = Int(take() ?? "") ?? idleMs
            default:
                break
            }
            index += 1
        }
    }
}

private func onUtility<T>(_ body: () -> T) -> T {
    var result: T?
    DispatchQueue.global(qos: .utility).sync {
        result = body()
    }
    return result!
}

private func ask(_ index: LexicalDocumentIndex, query: String) -> Int {
    #if MAIN_ASK
    let vector = SentenceEmbedder.makeModel()?.vector(for: query)
    return index.passageRecords(
        matching: query,
        queryVector: vector,
        limit: 5,
        excludingPage: nil
    ).count
    #else
    return index.passages(matching: query, limit: 5, excludingPage: nil).count
    #endif
}
