import AppKit
import Darwin
import Foundation
import PDFKit

/// Release-build timings of the source reference index. The app target deploys
/// to macOS 27, so this tool links the production sources and runs on the
/// macOS 26 GitHub runner. It is not part of the app.
@main
struct PerfAuditMain {
    static func main() {
        Task { @MainActor in
            let code = await PerfAudit().run()
            exit(code)
        }
        dispatchMain()
    }
}

@MainActor
final class PerfAudit {
    private let pdfURL: URL
    private let dumpURL: URL?
    private let opensDocument: Bool
    private let splitsStages: Bool

    init() {
        var pdf: String?
        var dump: String?
        var mode = "index"
        let args = CommandLine.arguments
        var index = 1
        while index < args.count {
            let arg = args[index]
            func take() -> String? {
                guard args.indices.contains(index + 1) else { return nil }
                index += 1
                return args[index]
            }
            switch arg {
            case "--pdf": pdf = take()
            case "--dump": dump = take()
            case "--mode": mode = take() ?? "index"
            default: break
            }
            index += 1
        }
        self.pdfURL = URL(fileURLWithPath: pdf ?? "")
        self.dumpURL = dump.map { URL(fileURLWithPath: $0) }
        self.opensDocument = mode == "open"
        self.splitsStages = mode == "split"
    }

    func run() -> Int32 {
        guard !pdfURL.path.isEmpty, FileManager.default.fileExists(atPath: pdfURL.path) else {
            FileHandle.standardError.write(Data("missing --pdf\n".utf8))
            return 2
        }
        emit("PERF_NOTE\thost\t\(sysctlString("hw.model")) \(sysctlString("machdep.cpu.brand_string")) ncpu=\(sysctlInt32("hw.ncpu"))")
        emit("PERF_NOTE\tos\t\(ProcessInfo.processInfo.operatingSystemVersionString)")
        emit("PERF_NOTE\tmode\t\(opensDocument ? "open" : (splitsStages ? "split" : "index"))")
        if splitsStages {
            return splitStages()
        }

        let openCPUStart = cpuSeconds()
        let openWallStart = CFAbsoluteTimeGetCurrent()
        guard let document = PDFDocument(url: pdfURL) else {
            FileHandle.standardError.write(Data("unreadable pdf\n".utf8))
            return 2
        }
        if opensDocument, let page = document.page(at: 0) {
            _ = PDFRegionRenderer.renderFullPage(page, maxDimension: 600)
        }

        let indexCPUStart = cpuSeconds()
        let indexWallStart = CFAbsoluteTimeGetCurrent()
        var merged: [ReferenceKey: IndexedReference] = [:]
        for pageIndex in 0..<document.pageCount {
            let result = LLMReferenceIndexBuilder.indexSinglePageFromSource(
                from: document,
                pageIndex: pageIndex
            )
            for entry in result.entries.values {
                LLMReferenceIndexSupport.merge(entry, into: &merged)
            }
        }
        let indexerMS = (CFAbsoluteTimeGetCurrent() - indexWallStart) * 1000
        let indexerCPU = (cpuSeconds() - indexCPUStart) * 1000

        if opensDocument {
            _ = LexicalDocumentIndex.build(documentURL: pdfURL)
        }
        let openCPU = (cpuSeconds() - openCPUStart) * 1000
        let openWall = (CFAbsoluteTimeGetCurrent() - openWallStart) * 1000

        perf("indexer_stage_ms", indexerMS, "ms", "sum of indexSinglePageFromSource over \(document.pageCount) pages")
        perf("indexer_stage_cpu_ms", indexerCPU, "ms", "user+sys during that loop")
        perf("open_cpu_ms", openCPU, "ms", opensDocument
            ? "user+sys from PDFDocument open through page-0 preview, source index, and lexical index"
            : "user+sys from PDFDocument open through the source index")
        perf("open_wall_ms", openWall, "ms", "wall clock of the same span")
        perf("index_entries", Double(merged.count), "entries", pdfURL.lastPathComponent)
        perf("pdf_pages", Double(document.pageCount), "pages", "")

        if let dumpURL {
            do {
                try write(merged, to: dumpURL)
            } catch {
                FileHandle.standardError.write(Data("dump failed: \(error)\n".utf8))
                return 1
            }
        }
        return 0
    }

    /// One pass that attributes indexSinglePageFromSource. Not part of the
    /// median. The same calls exist in the before and after binaries.
    private func splitStages() -> Int32 {
        guard let document = PDFDocument(url: pdfURL) else {
            FileHandle.standardError.write(Data("unreadable pdf\n".utf8))
            return 2
        }
        var textMS = 0.0
        var preprocessMS = 0.0
        var positionMS = 0.0
        var declarationMS = 0.0
        var fallbackMS = 0.0
        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let textStart = CFAbsoluteTimeGetCurrent()
            let raw = page.selection(for: bounds)?.string ?? ""
            textMS += (CFAbsoluteTimeGetCurrent() - textStart) * 1000

            let formatStart = CFAbsoluteTimeGetCurrent()
            _ = LLMReferenceIndexSupport.preprocessPageText(raw)
            preprocessMS += (CFAbsoluteTimeGetCurrent() - formatStart) * 1000

            let positionStart = CFAbsoluteTimeGetCurrent()
            let equationLabelX = LLMReferenceIndexSupport.equationLabelPositions(in: raw, on: page)
            positionMS += (CFAbsoluteTimeGetCurrent() - positionStart) * 1000

            let declarationStart = CFAbsoluteTimeGetCurrent()
            _ = LLMReferenceIndexSupport.declarationMatches(
                in: raw,
                equationLabelX: equationLabelX
            )
            declarationMS += (CFAbsoluteTimeGetCurrent() - declarationStart) * 1000

            let following: String
            if pageIndex + 1 < document.pageCount, let next = document.page(at: pageIndex + 1) {
                let nextBounds = next.bounds(for: .mediaBox)
                following = next.selection(for: nextBounds)?.string ?? ""
            } else {
                following = ""
            }
            let fallbackStart = CFAbsoluteTimeGetCurrent()
            _ = LLMReferenceIndexSupport.sourceDeclarationFallbacks(
                sourceText: raw,
                pageIndex: pageIndex,
                equationLabelX: equationLabelX,
                followingPageText: following
            )
            fallbackMS += (CFAbsoluteTimeGetCurrent() - fallbackStart) * 1000
        }
        perf("split_text_ms", textMS, "ms", "page.selection(for: mediaBox)?.string, the call fullPageText makes")
        perf("split_preprocess_ms", preprocessMS, "ms", "preprocessPageText / LaTeXFormatter.format")
        perf("split_positions_ms", positionMS, "ms", "equationLabelPositions")
        perf("split_declaration_ms", declarationMS, "ms", "one declarationMatches per page")
        perf("split_fallback_ms", fallbackMS, "ms", "sourceDeclarationFallbacks, reusing matches on this branch")
        return 0
    }

    private func write(_ merged: [ReferenceKey: IndexedReference], to url: URL) throws {
        let rows = merged.values.map { entry -> IndexRow in
            let evidence = entry.evidence
            let region = evidence?.matchedRegion.map {
                String(format: "%.6f,%.6f,%.6f,%.6f", $0.x, $0.y, $0.width, $0.height)
            }
            return IndexRow(
                page: entry.pageIndex,
                kind: entry.reference.kind.rawValue,
                number: entry.reference.number,
                origin: entry.contentOrigin.rawValue,
                name: entry.name,
                body: entry.formattedBody,
                status: evidence?.status.rawValue,
                excerpt: evidence?.sourceExcerpt,
                matched: evidence?.matchedText,
                occurrences: evidence?.occurrenceCount,
                start: evidence?.startOffset,
                end: evidence?.endOffset,
                matchStart: evidence?.matchStartOffset,
                matchEnd: evidence?.matchEndOffset,
                source: evidence?.source?.rawValue,
                region: region
            )
        }.sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
            if lhs.number != rhs.number { return lhs.number < rhs.number }
            return lhs.page < rhs.page
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(rows)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    private func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double {
            Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000
        }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private func sysctlString(_ name: String) -> String {
        var size = 0
        sysctlbyname(name, nil, &size, nil, 0)
        guard size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname(name, &buffer, &size, nil, 0)
        return String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sysctlInt32(_ name: String) -> Int32 {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        sysctlbyname(name, &value, &size, nil, 0)
        return value
    }

    private func perf(_ name: String, _ value: Double, _ unit: String, _ detail: String) {
        emit("PERF\t\(name)\t\(String(format: "%.3f", value))\t\(unit)\t\(detail.replacingOccurrences(of: "\n", with: " "))")
    }

    private func emit(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
}

private struct IndexRow: Codable {
    var page: Int
    var kind: String
    var number: String
    var origin: String
    var name: String?
    var body: String
    var status: String?
    var excerpt: String?
    var matched: String?
    var occurrences: Int?
    var start: Int?
    var end: Int?
    var matchStart: Int?
    var matchEnd: Int?
    var source: String?
    var region: String?
}
