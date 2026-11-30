import AppKit
import CoreImage
import CoreText
import CryptoKit
import Darwin
import Foundation
import FoundationModels
import PDFKit

/// Process-start mark. Initialized before `main`, after dyld has loaded the binary.
private let processMark = CFAbsoluteTimeGetCurrent()

/// Throwaway measurements of Cauchy's production code. Nothing here is linked
/// into the app. Every printed `PERF` line is a value this process just timed.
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
    private let outputURL: URL
    private let papersDir: URL
    private let mode: String
    private let schedule: String
    private let passagesURL: URL?
    private let singlePDF: URL?
    private var log: FileHandle?
    private var peakPhys: UInt64 = 0

    init() {
        var output: String?
        var papers: String?
        var mode = "full"
        var pdf: String?
        var schedule = "deferred"
        var passages: String?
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
            case "--output": output = take()
            case "--papers": papers = take()
            case "--mode": mode = take() ?? "full"
            case "--pdf": pdf = take()
            case "--schedule": schedule = take() ?? "deferred"
            case "--passages": passages = take()
            default: break
            }
            index += 1
        }
        self.mode = mode
        self.schedule = schedule
        self.passagesURL = passages.map { URL(fileURLWithPath: $0) }
        self.singlePDF = pdf.map { URL(fileURLWithPath: $0) }
        let out = URL(fileURLWithPath: output ?? "/tmp/cauchy-perf-audit.tsv")
        self.outputURL = out
        self.papersDir = URL(fileURLWithPath: papers ?? "/tmp/cauchy-perf-papers")
        try? FileManager.default.createDirectory(
            at: out.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: out.path, contents: nil)
        self.log = try? FileHandle(forWritingTo: out)
    }

    func run() async -> Int32 {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        emitRaw("PERF_AUDIT_BEGIN")
        noteHost()
        perf("startup_to_run_ms", (CFAbsoluteTimeGetCurrent() - processMark) * 1000, "ms", "dyld and Swift init until run()")
        sampleMemory("process_start")

        if mode == "first-page" {
            guard let singlePDF else {
                emitRaw("PERF_ERROR\tfirst-page\tmissing --pdf")
                return 2
            }
            measureFirstPage(singlePDF)
            finish()
            return 0
        }
        if mode == "on-device-page" {
            await measureOnDevicePage(singlePDF)
            finish()
            return 0
        }
        if mode == "embed-warmup" {
            let model = SentenceEmbedder.makeModel()
            emitRaw(model == nil ? "PERF_ERROR\tembeddings\tmodel unavailable" : "PERF_NOTE\tembeddings\tmodel loaded")
            finish()
            return model == nil ? 3 : 0
        }
        if mode == "retrieval-check" {
            let failures = await LexicalRetrievalFixtures.failures()
            for failure in failures {
                emitRaw("PERF_ERROR\tretrieval\t\(sanitize(failure))")
            }
            perf("retrieval_fixture_failures", Double(failures.count), "count", failures.isEmpty ? "synthetic passages match" : "see PERF_ERROR")
            finish()
            return failures.isEmpty ? 0 : 1
        }
        if mode == "open-ask" {
            guard let singlePDF else {
                emitRaw("PERF_ERROR\topen-ask\tmissing --pdf")
                finish()
                return 2
            }
            let code = await measureOpenAsk(singlePDF)
            finish()
            return code
        }

        let synthetic = writeSynthetic()
        var documents: [URL] = []
        if let synthetic { documents.append(synthetic) }
        documents.append(contentsOf: paperURLs())

        var surveyed: [(url: URL, pages: Int, bytes: Int)] = []
        for url in documents {
            if let info = survey(url) { surveyed.append(info) }
        }
        guard !surveyed.isEmpty else {
            emitRaw("PERF_ERROR\tnone\tno readable PDF")
            finish()
            return 2
        }

        let syntheticURL = synthetic
        let reals = surveyed.filter { $0.url != syntheticURL }
        let interactive = reals.max { $0.pages < $1.pages }?.url ?? syntheticURL
        emitRaw("PERF_NOTE\tinteractive\t\(interactive?.lastPathComponent ?? "none")")

        if let interactive {
            await measure(interactive, role: .interactive)
        }
        if let syntheticURL, syntheticURL != interactive {
            await measure(syntheticURL, role: .controlled)
        }
        for item in surveyed where item.url != interactive && item.url != syntheticURL {
            await measure(item.url, role: .brief)
        }

        measureLatexFixtures()
        sampleMemory("after_all")
        perf("ru_maxrss_raw", Double(maxRSS()), "ru_maxrss", "getrusage ru_maxrss, unmodified")
        runLeaks()
        finish()
        return 0
    }

    // MARK: - Host

    private func noteHost() {
        emitRaw("PERF_NOTE\thost\t\(sysctlString("hw.model")) \(sysctlString("machdep.cpu.brand_string")) ncpu=\(sysctlInt32("hw.ncpu")) mem_bytes=\(sysctlInt("hw.memsize"))")
        emitRaw("PERF_NOTE\tos\t\(ProcessInfo.processInfo.operatingSystemVersionString) arch=\(sysctlString("hw.machine"))")
        emitRaw("PERF_NOTE\tbuild\trelease -O, MACOSX_DEPLOYMENT_TARGET 26, production sources compiled into this tool")
    }

    // MARK: - Documents

    private enum Role {
        case interactive
        case controlled
        case brief
    }

    private func survey(_ url: URL) -> (url: URL, pages: Int, bytes: Int)? {
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.intValue ?? 0
        let (doc, openMS) = timed { PDFDocument(url: url) }
        guard let doc else {
            emitRaw("PERF_ERROR\topen\t\(url.lastPathComponent) PDFDocument returned nil (\(bytes) bytes)")
            return nil
        }
        let label = label(url)
        perf("pdf_open_ms.\(label)", openMS, "ms", "PDFDocument(url:) file already in OS page cache, \(doc.pageCount) pages, \(bytes) bytes")
        perfCount("pdf_pages.\(label)", doc.pageCount, "pages")
        perfCount("pdf_bytes.\(label)", bytes, "bytes")
        return (url, doc.pageCount, bytes)
    }

    private func measureFirstPage(_ url: URL) {
        let label = label(url)
        let (doc, openMS) = timed { PDFDocument(url: url) }
        perf("first_process_open_ms.\(label)", openMS, "ms", "fresh process, PDFDocument(url:)")
        guard let doc, let page = doc.page(at: 0) else {
            emitRaw("PERF_ERROR\tfirst-page\tunreadable \(url.path)")
            return
        }
        let rasterMS = timed { _ = PDFRegionRenderer.renderFullPage(page, maxDimension: 1200) }.1
        perf("first_process_raster_ms.\(label)", rasterMS, "ms", "PDFRegionRenderer.renderFullPage page 0 maxDimension 1200")
        perf("first_process_total_ms.\(label)", (CFAbsoluteTimeGetCurrent() - processMark) * 1000, "ms", "process mark to first raster returned")
        sampleMemory("first_page.\(label)")
    }

    private func measure(_ url: URL, role: Role) async {
        let label = label(url)
        emitRaw("PERF_PHASE\t\(label)\t\(role)")
        guard let document = PDFDocument(url: url) else { return }
        let pages = document.pageCount
        guard pages > 0, let first = document.page(at: 0) else { return }

        let rasterMS = timed { _ = PDFRegionRenderer.renderFullPage(first, maxDimension: 1200) }.1
        perf("first_page_raster_ms.\(label)", rasterMS, "ms", "page 0 renderFullPage maxDimension 1200, in-process")
        let previewMS = timed { _ = PDFRegionRenderer.renderFullPage(first, maxDimension: 600) }.1
        perf("dashboard_preview_raster_ms.\(label)", previewMS, "ms", "same call as generateDashboardPreviewIfNeeded, maxDimension 600")

        if role != .brief {
            measureTextExtraction(url, label: label)
        } else {
            measurePageStrings(document, label: label, tag: "inplace")
        }

        let index = measureSourceIndex(url, label: label)
        if role == .interactive || role == .controlled {
            measureMentionGraph(url, entries: index.entries, label: label)
        }
        if role == .interactive {
            measureFind(url, label: label)
            measureBibliographyParse(url, label: label)
            measureHover(url, label: label, entries: index.entries)
            await measureLexicalAndAsk(url, label: label, entries: index.entries, pageCount: index.pageCount)
            measureThumbnails(url, label: label)
            measureSampleRasters(url, label: label)
            measurePDFView(url, label: label)
        } else if role == .controlled {
            measureFind(url, label: label)
            measureThumbnails(url, label: label)
            measureSampleRasters(url, label: label)
            await measureOCRImagePage(url, label: label)
        } else {
            measureFind(url, label: label)
        }
        if role == .interactive {
            await measureOCRTextPage(url, label: label)
            if label.contains("synthetic") {
                await measureOCRImagePage(url, label: label)
            }
            measureLatexFromBodies(index.bodies, label: label)
        }
        sampleMemory("after.\(label)")
    }

    // MARK: - Text

    private func measureTextExtraction(_ url: URL, label: String) {
        guard let document = PDFDocument(url: url) else { return }
        var selectionSeries = Series()
        var plainAfterSelection = Series()
        var matches = 0
        var compared = 0
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let (selection, selectionMS) = timed { page.selection(for: bounds)?.string ?? "" }
            selectionSeries.add(selectionMS)
            let (plain, plainMS) = timed { page.string ?? "" }
            plainAfterSelection.add(plainMS)
            compared += 1
            if selection == plain { matches += 1 }
            if index == 0 {
                perfCount("page0_selection_chars.\(label)", selection.count, "chars")
                perfCount("page0_string_chars.\(label)", plain.count, "chars")
            }
        }
        report(selectionSeries, "selection_textbox_ms.\(label)", "ms", "page.selection(for: mediaBox)?.string, the call fullPageText makes. cold document")
        report(plainAfterSelection, "page_string_after_selection_ms.\(label)", "ms", "page.string immediately after the selection-string walk")
        if compared > 0 {
            perf("page_string_equals_selection.\(label)", Double(matches) / Double(compared), "fraction", "\(matches)/\(compared) pages. equationLabelPositions returns [:] when these differ")
        }

        var warm = Series()
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            warm.add(timed { _ = page.string }.1)
        }
        report(warm, "page_string_warm_ms.\(label)", "ms", "second page.string walk on the same PDFDocument")

        guard let fresh = PDFDocument(url: url) else { return }
        measurePageStrings(fresh, label: label, tag: "fresh_document")
    }

    private func measurePageStrings(_ document: PDFDocument, label: String, tag: String) {
        var series = Series()
        var chars = 0
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let (text, ms) = timed { page.string ?? "" }
            series.add(ms)
            chars += text.count
        }
        report(series, "page_string_\(tag)_ms.\(label)", "ms", "PDFPage.string, \(chars) chars total")
    }

    // MARK: - Index

    private struct IndexProduct {
        var entries: [ReferenceKey: IndexedReference]
        var bodies: [String]
        var pageCount: Int
    }

    private func measureSourceIndex(_ url: URL, label: String) -> IndexProduct {
        guard let document = PDFDocument(url: url) else {
            return IndexProduct(entries: [:], bodies: [], pageCount: 0)
        }
        let fingerprintMS = timed { _ = try? ReferenceIndexCacheStore.fingerprint(for: url) }.1
        perf("fingerprint_ms.\(label)", fingerprintMS, "ms", "ReferenceIndexCacheStore.fingerprint SHA-256 of the file, called by LLMReferenceIndexBuilder.build")

        var detector = Series()
        var positions = Series()
        var index = Series()
        var merged: [ReferenceKey: IndexedReference] = [:]
        var bodies: [String] = []
        var dispositions: [String: Int] = [:]
        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else { continue }
            let text = page.string ?? ""
            detector.add(timed { _ = ReferenceDetector.allReferences(in: text) }.1)
            positions.add(timed { _ = LLMReferenceIndexSupport.equationLabelPositions(in: text, on: page) }.1)
            let (result, ms) = timed {
                LLMReferenceIndexBuilder.indexSinglePageFromSource(from: document, pageIndex: pageIndex)
            }
            index.add(ms)
            dispositions[result.disposition.rawValue, default: 0] += 1
            for entry in result.entries.values {
                LLMReferenceIndexSupport.merge(entry, into: &merged)
                if !entry.formattedBody.isEmpty { bodies.append(entry.formattedBody) }
            }
        }
        report(detector, "detector_one_pass_ms.\(label)", "ms", "ReferenceDetector.allReferences once per page on page.string")
        report(positions, "equation_label_positions_ms.\(label)", "ms", "LLMReferenceIndexSupport.equationLabelPositions, includes another allReferences plus selection(for:) per equation")
        report(index, "source_index_page_ms.\(label)", "ms", "LLMReferenceIndexBuilder.indexSinglePageFromSource, no model call")
        perfCount("source_index_entries.\(label)", merged.count, "entries")
        let dispositionDetail = dispositions.keys.sorted().map { "\($0)=\(dispositions[$0]!)" }.joined(separator: ",")
        emitRaw("PERF_NOTE\tdisposition.\(label)\t\(dispositionDetail)")
        return IndexProduct(entries: merged, bodies: bodies, pageCount: document.pageCount)
    }

    private func measureMentionGraph(_ url: URL, entries: [ReferenceKey: IndexedReference], label: String) {
        let definitions = entries.values.map {
            ReferenceGraphDefinition(
                reference: $0.reference,
                pageIndex: $0.pageIndex,
                definingEndOffset: $0.evidence?.textLayerMatchEndOffset
            )
        }
        guard !definitions.isEmpty else {
            emitRaw("PERF_NOTE\tmention_graph.\(label)\tno definitions")
            return
        }
        let (graph, ms) = timed {
            try? ReferenceMentionFinder.buildGraph(documentURL: url, definitions: definitions)
        }
        perf("mention_graph_ms.\(label)", ms, "ms", "ReferenceMentionFinder.buildGraph opens its own PDFDocument. definitions=\(definitions.count) records=\(graph?.records.count ?? -1)")
    }

    private func measureFind(_ url: URL, label: String) {
        guard let document = PDFDocument(url: url) else { return }
        let (hits, syncMS) = timed {
            document.findString("theorem", withOptions: [.caseInsensitive])
        }
        perf("find_string_sync_ms.\(label)", syncMS, "ms", "PDFDocument.findString theorem caseInsensitive, \(hits.count) hits")

        let probe = FindProbe()
        document.delegate = probe
        let start = CFAbsoluteTimeGetCurrent()
        document.beginFindString("theorem", withOptions: [.caseInsensitive])
        let finished = pump(timeout: 120) { probe.ended }
        let asyncMS = (CFAbsoluteTimeGetCurrent() - start) * 1000
        document.delegate = nil
        perf("find_begin_async_ms.\(label)", asyncMS, "ms", "PDFDocument.beginFindString, the call PDFFindModel.runSearch makes. ended=\(finished) matches=\(probe.matches)")

        let pages = (0..<document.pageCount).compactMap { document.page(at: $0)?.string }
        let sectionsMS = timed { _ = DocumentFind.sections(in: pages) }.1
        perf("find_sections_ms.\(label)", sectionsMS, "ms", "DocumentFind.sections over \(pages.count) already-extracted page strings")
    }

    private func measureBibliographyParse(_ url: URL, label: String) {
        guard let document = PDFDocument(url: url) else { return }
        var pages: [String] = []
        let walkMS = timed {
            for index in 0..<document.pageCount {
                if let text = document.page(at: index)?.string, !text.isEmpty {
                    pages.append(text)
                }
            }
        }.1
        let (entries, parseMS) = timed {
            BibliographyIndex.entries(in: pages.joined(separator: "\n"))
        }
        perf("bibliography_page_walk_ms.\(label)", walkMS, "ms", "same loop as PDFCanvasView.bibliography(), main-thread on first external-citation hover")
        perf("bibliography_parse_ms.\(label)", parseMS, "ms", "BibliographyIndex.entries, \(entries.count) entries, \(pages.count) non-empty pages")
    }

    private func measureHover(_ url: URL, label: String, entries: [ReferenceKey: IndexedReference]) {
        guard let document = PDFDocument(url: url), let page = document.page(at: min(2, document.pageCount - 1)) else { return }
        let bounds = page.bounds(for: .mediaBox)
        var series = Series()
        var hits = 0
        let samples = 24
        for step in 0..<samples {
            let y = bounds.minY + bounds.height * (0.08 + 0.84 * CGFloat(step) / CGFloat(samples))
            let point = CGPoint(x: bounds.midX, y: y)
            let (probe, ms) = timed {
                PDFTextExtractor.extractHoverProbe(atPagePoint: point, on: page, in: document)
            }
            series.add(ms)
            if let probe, ReferenceDetector.bestReference(in: probe.snippet, cursorOffset: probe.cursorOffset) != nil {
                hits += 1
            }
        }
        report(series, "hover_probe_ms.\(label)", "ms", "PDFTextExtractor.extractHoverProbe at \(samples) points on one page. bestReference hits \(hits). production waits 150ms then calls this on the main thread")

        var band = Series()
        var render = Series()
        var lines = Series()
        var counted = 0
        for entry in entries.values {
            guard counted < 5, let evidence = entry.evidence, let target = document.page(at: entry.pageIndex) else { continue }
            lines.add(timed { _ = ReferenceEvidenceRegionResolver.textLineBoxes(on: target) }.1)
            let (region, bandMS) = timed { ReferenceEvidenceRegionResolver.statementBand(for: evidence, on: target) }
            band.add(bandMS)
            if let region {
                render.add(timed { _ = PDFRegionRenderer.render(page: target, bounds: region) }.1)
            }
            counted += 1
        }
        if counted > 0 {
            report(lines, "preview_text_line_boxes_ms.\(label)", "ms", "ReferenceEvidenceRegionResolver.textLineBoxes, \(counted) indexed pages")
            report(band, "preview_statement_band_ms.\(label)", "ms", "statementBand, includes textLineBoxes")
            report(render, "preview_region_raster_ms.\(label)", "ms", "PDFRegionRenderer.render of the statement crop at scale 2")
        } else {
            emitRaw("PERF_NOTE\tpreview.\(label)\tno indexed evidence to crop")
        }
    }

    private func measureLexicalAndAsk(
        _ url: URL,
        label: String,
        entries: [ReferenceKey: IndexedReference],
        pageCount: Int
    ) async {
        guard let structureDocument = PDFDocument(url: url) else { return }
        let (structure, structureMS) = timed {
            AskStructureLocator.structure(from: structureDocument)
        }
        perf("ask_structure_cold_ms.\(label)", structureMS, "ms", "AskStructureLocator.structure on a fresh PDFDocument. attributedString for every page. called on the main actor for every ask")
        let warmMS = timed { _ = AskStructureLocator.structure(from: structureDocument) }.1
        perf("ask_structure_warm_ms.\(label)", warmMS, "ms", "second structure() on the same PDFDocument")
        perfCount("ask_structure_pages.\(label)", structure.pages.count, "pages")

        let modelMS = timed { _ = SentenceEmbedder.makeModel() }.1
        perf("embed_model_make_ms.\(label)", modelMS, "ms", "SentenceEmbedder.makeModel. nil means assets unavailable and lexical index stays BM25-only")

        let (lexical, lexicalMS) = timed { LexicalDocumentIndex.build(documentURL: url) }
        perf("lexical_index_ms.\(label)", lexicalMS, "ms", "LexicalDocumentIndex.build opens its own PDFDocument. nil=\(lexical == nil)")

        let embedLoad = timed { SentenceEmbedder.queryVector(for: "continuous function") }
        perf("query_vector_cold_ms.\(label)", embedLoad.1, "ms", "first SentenceEmbedder.queryVector, main-actor cached model load. vector_nil=\(embedLoad.0 == nil)")
        let embedWarm = timed { _ = SentenceEmbedder.queryVector(for: "continuous function") }.1
        perf("query_vector_warm_ms.\(label)", embedWarm, "ms", "second queryVector, same string")

        let snapshot = DocumentReferenceIndexSnapshot(
            entries: entries,
            pageCount: pageCount,
            mentionGraph: nil,
            bodyEmbeddings: nil
        )
        let index = DocumentReferenceIndex()
        let replaceMS = timed { index.replace(with: snapshot) }.1
        perf("reference_index_replace_ms.\(label)", replaceMS, "ms", "DocumentReferenceIndex.replace, \(entries.count) entries, no body embeddings")

        let selected = structure.pages.dropFirst().first?.text ?? structure.pages.first?.text ?? ""
        let selectedClip = String(selected.prefix(500))
        let question = "What does Theorem 1.1 say about continuity?"
        let (retrieval, retrieveMS) = timed {
            AskContextRetriever.retrieve(
                question: question,
                selectedText: selectedClip,
                surroundingText: String(selected.prefix(1200)),
                pageIndex: 1,
                referenceIndex: index,
                documentIndex: lexical,
                passageLimit: 3,
                structure: structure
            )
        }
        perf("ask_retrieve_ms.\(label)", retrieveMS, "ms", "AskContextRetriever.retrieve with structure already built. statements=\(retrieval.statements.count) passages=\(retrieval.passages.count)")

        let structuralQuestion = "What is covered in Section 1?"
        let structuralMS = timed {
            _ = AskContextRetriever.retrieve(
                question: structuralQuestion,
                selectedText: "",
                surroundingText: "",
                pageIndex: nil,
                referenceIndex: index,
                documentIndex: lexical,
                passageLimit: 5,
                structure: structure
            )
        }.1
        perf("ask_retrieve_structural_ms.\(label)", structuralMS, "ms", "retrieve for a section question. structure scan not included")

        let context = ReadingContext(
            documentTitle: url.deletingPathExtension().lastPathComponent,
            selectedText: selectedClip,
            surroundingText: String(selected.prefix(1200)),
            retrievedPassages: retrieval.passages
        )
        let (prompt, promptMS) = timed {
            ReadingPromptBuilder.instructions(for: context, provider: .onDevice)
        }
        perf("ask_prompt_ms.\(label)", promptMS, "ms", "ReadingPromptBuilder.instructions, \(prompt.count) chars. no model call")
        perf(
            "ask_overhead_excluding_model_ms.\(label)",
            structureMS + retrieveMS + promptMS,
            "ms",
            "cold structure + retrieve + prompt. query-vector load is extra on the first ask (\(fmt(embedLoad.1)) ms) and is not added here"
        )

        var pageTexts: [String] = []
        let walkMS = timed {
            pageTexts = (0..<structureDocument.pageCount).compactMap { structureDocument.page(at: $0)?.string }
        }.1
        let (jumpCount, jumpMS) = timed { () -> Int in
            let entries = index.searchEntries()
            let sections = DocumentFind.sections(in: pageTexts)
            return DocumentFind.jumpHits(query: "", entries: entries, sections: sections).count
        }
        perf("cmdk_page_string_ms.\(label)", walkMS, "ms", "jumpPageTexts walk. document was just used for structure(), so PDFKit may already have cached strings")
        perf("cmdk_catalogue_ms.\(label)", jumpMS, "ms", "searchEntries + DocumentFind.sections + jumpHits empty query. \(jumpCount) hits. this is the first Cmd-K build on the main actor")

        measureAnswerParse(label: label)
    }

    private func measureAnswerParse(label: String) {
        let answer = """
        The point is that $f$ is continuous on a compact set, so it attains its bounds. \
        By Theorem 1.2, $\\int_0^1 x^{2}\\,dx = \\frac{1}{3}$. \
        The same comparison gives
        $$\\sum_{n=1}^{\\infty} \\frac{1}{n^{2}} = \\frac{\\pi^{2}}{6}.$$
        A longer identity is $$\\int_{0}^{1}\\left(\\sum_{k=0}^{n}\\binom{n}{k}x^{k}(1-x)^{n-k}\\right)dx = \\frac{1}{n+1}.$$
        That is the statement to keep.
        """
        let cold = timed { MessageRenderCache.parsed(for: answer) }
        perf("answer_parse_cold_ms.\(label)", cold.1, "ms", "MessageRenderCache.parsed, normalize and parse, \(answer.count) chars")
        let warm = timed { _ = MessageRenderCache.parsed(for: answer) }.1
        perf("answer_parse_cached_ms.\(label)", warm, "ms", "same string, cache hit")

        var partials = Series()
        let steps = 30
        for step in 1...steps {
            let count = max(1, answer.count * step / steps)
            let prefix = String(answer.prefix(count))
            partials.add(timed { _ = MessageRenderCache.parsed(for: prefix) }.1)
        }
        report(partials, "answer_stream_partial_ms.\(label)", "ms", "\(steps) growing prefixes. each is a cache miss. StreamingTextCoalescer flushes at most every 80ms")

        var typeset = Series()
        var drawn = 0
        for block in cold.0.blocks {
            switch block {
            case .displayMath(let latex, _):
                typeset.add(timed {
                    _ = MathMetrics.measure(latex: latex, mode: .display, fontSize: 16)
                    _ = MathMetrics.snapshotImage(latex: latex, mode: .display, fontSize: 16, textColor: .textColor, scale: 2)
                }.1)
                drawn += 1
            case .inlineLine(let segments):
                for case .inlineMath(let latex) in segments {
                    typeset.add(timed {
                        _ = MathMetrics.measure(latex: latex, mode: .inline, fontSize: 16)
                    }.1)
                    drawn += 1
                }
            case .text(_):
                break
            }
        }
        if drawn > 0 {
            report(typeset, "answer_math_typeset_ms.\(label)", "ms", "MathMetrics.measure plus snapshotImage for display math in that parsed answer, \(drawn) formulas, cold caches")
        }
    }

    // MARK: - Raster, scroll, OCR, LaTeX

    private func measureThumbnails(_ url: URL, label: String) {
        guard let document = PDFDocument(url: url) else { return }
        var series = Series()
        var rendered = 0
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let (image, ms) = timed { PDFRegionRenderer.renderPageThumbnail(page: page, maxWidth: 320) }
            series.add(ms)
            if image != nil { rendered += 1 }
        }
        report(series, "sidebar_thumbnail_ms.\(label)", "ms", "PDFRegionRenderer.renderPageThumbnail maxWidth 320, the sidebar .task on the main actor. rendered \(rendered)")
        sampleMemory("after_thumbnails.\(label)")
    }

    private func measureSampleRasters(_ url: URL, label: String) {
        guard let document = PDFDocument(url: url), document.pageCount > 0 else { return }
        var indexes = [0, document.pageCount / 2, document.pageCount - 1]
        if document.pageCount > 10 {
            indexes.append(document.pageCount / 4)
            indexes.append(3 * document.pageCount / 4)
        }
        var series = Series()
        for index in Set(indexes).sorted() {
            guard let page = document.page(at: index) else { continue }
            let (image, ms) = timed { PDFRegionRenderer.renderFullPage(page) }
            series.add(ms)
            let pixels = image.map { $0.width * $0.height } ?? 0
            perf("full_raster_page_ms.\(label).p\(index)", ms, "ms", "renderFullPage default scale 2 cap 2048, pixels \(pixels)")
        }
        report(series, "full_raster_sample_ms.\(label)", "ms", "sample of pages, not every page")
    }

    private func measurePDFView(_ url: URL, label: String) {
        guard let document = PDFDocument(url: url) else { return }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 1200),
            styleMask: [.titled, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        let pdfView = PDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 1200))
        pdfView.autoresizingMask = [.width, .height]
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.displaysPageBreaks = true
        pdfView.autoScales = false
        pdfView.scaleFactor = 1
        window.contentView?.addSubview(pdfView)
        window.makeKeyAndOrderFront(nil)
        emitRaw("PERF_NOTE\tpdfview_window.\(label)\tvisible=\(window.isVisible) screen=\(window.screen != nil)")

        let assignMS = timed {
            pdfView.document = document
            pdfView.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            pdfView.displayIfNeeded()
        }.1
        pump(timeout: 0.3) { false }
        perf("pdfview_assign_document_ms.\(label)", assignMS, "ms", "PDFView.document set plus layout and displayIfNeeded. scale 1, continuous vertical. a further 300ms runloop pump is not included")

        let cpu0 = cpuTime()
        let switches0 = contextSwitches()
        let wall0 = CFAbsoluteTimeGetCurrent()
        for index in 0..<document.pageCount {
            if let page = document.page(at: index) {
                pdfView.go(to: page)
            }
            pdfView.displayIfNeeded()
            window.displayIfNeeded()
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        let wallMS = (CFAbsoluteTimeGetCurrent() - wall0) * 1000
        let cpuMS = (cpuTime() - cpu0) * 1000
        perf("pdfview_scroll_wall_ms.\(label)", wallMS, "ms", "go(to:) every page plus displayIfNeeded plus a 10ms runloop pump. \(document.pageCount) pages")
        perf("pdfview_scroll_cpu_ms.\(label)", cpuMS, "ms", "user+sys during that scroll. context_switches=\(contextSwitches() - switches0)")

        idleSample(seconds: 3, name: "pdfview_open.\(label)")

        pdfView.contentFilters = invertFilters()
        let invertCPU0 = cpuTime()
        let invertWall0 = CFAbsoluteTimeGetCurrent()
        let invertPages = min(document.pageCount, 12)
        for index in 0..<invertPages {
            if let page = document.page(at: index) { pdfView.go(to: page) }
            pdfView.displayIfNeeded()
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        perf("pdfview_invert_scroll_cpu_ms.\(label)", (cpuTime() - invertCPU0) * 1000, "ms", "same scroll with CIColorInvert + CIHueAdjust, \(invertPages) pages, wall \(((CFAbsoluteTimeGetCurrent() - invertWall0) * 1000)) ms")
        pdfView.contentFilters = []
        idleSample(seconds: 2, name: "pdfview_idle_after_invert.\(label)")

        pdfView.document = nil
        window.orderOut(nil)
        idleSample(seconds: 2, name: "no_window")
    }

    private func invertFilters() -> [CIFilter] {
        var filters: [CIFilter] = []
        if let invert = CIFilter(name: "CIColorInvert") { filters.append(invert) }
        if let hue = CIFilter(name: "CIHueAdjust") {
            hue.setValue(Double.pi, forKey: kCIInputAngleKey)
            filters.append(hue)
        }
        return filters
    }

    private func measureOCRTextPage(_ url: URL, label: String) async {
        guard let document = PDFDocument(url: url), let page = document.page(at: min(1, document.pageCount - 1)) else { return }
        let (image, renderMS) = timed { PDFRegionRenderer.renderFullPage(page) }
        perf("ocr_page_render_ms.\(label)", renderMS, "ms", "renderFullPage before OCR")
        guard let image else { return }
        perfCount("ocr_page_pixels.\(label)", image.width * image.height, "pixels")
        do {
            let (fast, fastMS) = try await timedAsync {
                try await OCRService.shared.recognizeText(in: image, useFastRecognition: true)
            }
            perf("ocr_fast_ms.\(label)", fastMS, "ms", "OCRService accurate=false, \(fast.observations.count) observations, \(fast.rawText.count) chars")
            let candidates = OCRReferenceCandidateDetector.candidates(in: fast)
            perfCount("ocr_fast_candidates.\(label)", candidates.count, "candidates")
        } catch {
            emitRaw("PERF_ERROR\tocr_fast.\(label)\t\(error)")
        }
        do {
            let (accurate, accurateMS) = try await timedAsync {
                try await OCRService.shared.recognizeText(in: image, useFastRecognition: false)
            }
            perf("ocr_accurate_ms.\(label)", accurateMS, "ms", "OCRService accurate, \(accurate.observations.count) observations")
        } catch {
            emitRaw("PERF_ERROR\tocr_accurate.\(label)\t\(error)")
        }
    }

    private func measureOCRImagePage(_ url: URL, label: String) async {
        guard let document = PDFDocument(url: url), document.pageCount > 0 else { return }
        let index = document.pageCount - 1
        guard let page = document.page(at: index) else { return }
        let text = page.string ?? ""
        let useOCR = LLMReferenceIndexSupport.shouldUseOCRFallback(sourceText: text)
        perfCount("image_page_chars.\(label)", text.count, "chars")
        emitRaw("PERF_NOTE\timage_page_ocr_fallback.\(label)\tshouldUseOCRFallback=\(useOCR)")
        guard let image = PDFRegionRenderer.renderFullPage(page) else { return }
        do {
            let (result, ms) = try await timedAsync {
                try await OCRService.shared.recognizeText(in: image, useFastRecognition: true)
            }
            let candidates = OCRReferenceCandidateDetector.candidates(in: result)
            perf("ocr_fallback_fast_ms.\(label)", ms, "ms", "image-only last page, fast recognition, candidates=\(candidates.count) chars=\(result.rawText.count)")
        } catch {
            emitRaw("PERF_ERROR\tocr_fallback.\(label)\t\(error)")
        }
    }

    private func measureLatexFromBodies(_ bodies: [String], label: String) {
        let samples = bodies.prefix(12)
        guard !samples.isEmpty else { return }
        var series = Series()
        var rendered = 0
        for body in samples {
            let ms = timed {
                let parsed = MessageRenderCache.parsed(for: body)
                for block in parsed.blocks {
                    switch block {
                    case .displayMath(let latex, _):
                        if MathMetrics.measure(latex: latex, mode: .display, fontSize: 16) != nil { rendered += 1 }
                    case .inlineLine(let segments):
                        for case .inlineMath(let latex) in segments {
                            if MathMetrics.measure(latex: latex, mode: .inline, fontSize: 16) != nil { rendered += 1 }
                        }
                    case .text(_):
                        break
                    }
                }
            }.1
            series.add(ms)
        }
        report(series, "indexed_body_typeset_ms.\(label)", "ms", "parse + MathMetrics.measure for \(samples.count) source-index bodies. formulas_measured \(rendered)")
    }

    private func measureLatexFixtures() {
        let fixtures: [(String, String, MathSegmentView.Mode)] = [
            ("inline_frac", "\\frac{1}{2}", .inline),
            ("inline_norm", "\\left\\| x \\right\\|_{L^{p}}", .inline),
            ("display_sum", "\\sum_{n=1}^{\\infty} \\frac{1}{n^{2}} = \\frac{\\pi^{2}}{6}", .display),
            ("display_contour", "\\frac{1}{2\\pi i} \\oint_{C} \\frac{f(z)}{z-a}\\, dz", .display),
            ("display_long", "\\int_{0}^{1} \\left( \\sum_{k=0}^{n} \\binom{n}{k} x^{k} (1-x)^{n-k} \\right) dx = \\frac{1}{n+1}", .display),
            ("invalid_align", "\\begin{align} a &= b \\\\ c &= d \\end{align}", .display),
            ("invalid_xy", "\\xymatrix{ A \\ar[r] & B }", .display),
        ]
        for fixture in fixtures {
            let (value, ms) = timed {
                MathMetrics.measure(latex: fixture.1, mode: fixture.2, fontSize: 16)
            }
            let cached = timed { MathMetrics.measure(latex: fixture.1, mode: fixture.2, fontSize: 16) }.1
            perf("latex_measure_cold_ms.\(fixture.0)", ms, "ms", "nil=\(value == nil) mode=\(fixture.2)")
            perf("latex_measure_cached_ms.\(fixture.0)", cached, "ms", "MathMetrics cache hit")
            let (renderable, renderMS) = timed { LaTeXValidator.cachedRenderableLatex(from: fixture.1) }
            perf("latex_renderable_cold_ms.\(fixture.0)", renderMS, "ms", "LaTeXValidator.cachedRenderableLatex nil=\(renderable == nil)")
            if value != nil {
                let imageMS = timed {
                    _ = MathMetrics.snapshotImage(latex: fixture.1, mode: fixture.2, fontSize: 16, textColor: .textColor, scale: 2)
                }.1
                perf("latex_snapshot_ms.\(fixture.0)", imageMS, "ms", "snapshotImage scale 2")
            }
        }
        let fitMS = timed {
            _ = MathMetrics.fittedFontSize(
                latex: "\\int_{0}^{1} \\left( \\sum_{k=0}^{n} \\binom{n}{k} x^{k} (1-x)^{n-k} \\right) dx = \\frac{1}{n+1}",
                mode: .display,
                fontSize: 18,
                maxWidth: 280
            )
        }.1
        perf("latex_fitted_font_ms", fitMS, "ms", "fittedFontSize maxWidth 280. may call measure several times; cache may already hold this formula")

        var unique = Series()
        for index in 0..<40 {
            unique.add(timed {
                _ = MathMetrics.measure(latex: "x^{\(index)}+y^{\(index + 1)}", mode: .inline, fontSize: 16)
            }.1)
        }
        report(unique, "latex_unique_inline_ms", "ms", "40 distinct inline formulas, cold")
        var repeatHits = Series()
        for index in 0..<40 {
            repeatHits.add(timed {
                _ = MathMetrics.measure(latex: "x^{\(index)}+y^{\(index + 1)}", mode: .inline, fontSize: 16)
            }.1)
        }
        report(repeatHits, "latex_unique_inline_cached_ms", "ms", "the same 40 formulas, cache hits")
    }

    private func measureOnDevicePage(_ url: URL?) async {
        let (availability, ms) = timed { FoundationModelsReadingAssistantService.localAvailability }
        perf("on_device_availability_ms", ms, "ms", "\(availability)")
        guard case .available = availability, let url, let document = PDFDocument(url: url), document.pageCount > 0 else {
            emitRaw("PERF_NOTE\ton_device_page\tskipped")
            return
        }
        let page = min(2, document.pageCount - 1)
        let started = CFAbsoluteTimeGetCurrent()
        do {
            let result = try await LLMReferenceIndexBuilder.indexSinglePage(
                from: document,
                pageIndex: page,
                model: SystemLanguageModel.default
            )
            perf(
                "on_device_one_page_ms",
                (CFAbsoluteTimeGetCurrent() - started) * 1000,
                "ms",
                "indexSinglePage page \(page) disposition=\(result.disposition.rawValue) entries=\(result.entries.count) parsed=\(result.parsedCount)"
            )
        } catch {
            perf("on_device_one_page_ms", (CFAbsoluteTimeGetCurrent() - started) * 1000, "ms", "error \(error)")
        }
    }

    // MARK: - Synthetic PDF

    private func writeSynthetic() -> URL? {
        let url = outputURL.deletingLastPathComponent().appendingPathComponent("synthetic-dense.pdf")
        var media = CGRect(x: 0, y: 0, width: 612, height: 792)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &media, nil) else { return nil }
        let font = CTFontCreateWithName("Times-Roman" as CFString, 11, nil)
        let textPages = 48
        for index in 0..<textPages {
            ctx.beginPDFPage(nil)
            let text = syntheticPage(index)
            let line = NSAttributedString(string: text, attributes: [.font: font])
            let framesetter = CTFramesetterCreateWithAttributedString(line)
            let path = CGPath(rect: media.insetBy(dx: 54, dy: 54), transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: line.length), path, nil)
            CTFrameDraw(frame, ctx)
            ctx.endPDFPage()
        }
        ctx.beginPDFPage(nil)
        if let image = rasterizedTheorem() {
            ctx.draw(image, in: media)
        }
        ctx.endPDFPage()
        ctx.closePDF()
        do {
            try (data as Data).write(to: url)
            emitRaw("PERF_NOTE\tsynthetic\t\(url.path) text_pages=\(textPages) plus 1 image-only page")
            return url
        } catch {
            emitRaw("PERF_ERROR\tsynthetic\t\(error)")
            return nil
        }
    }

    private func syntheticPage(_ index: Int) -> String {
        let n = index + 1
        var lines = [
            "Section \(n). Compact spaces and continuous maps",
            "",
            "Theorem \(n).1. Let f be a continuous real function on a compact set. Then f attains its maximum and its minimum.",
            "Proof. Cover the set by preimages of small intervals and take a finite subcover.",
            "Definition \(n).2 (Compactness). A set is compact when every open cover has a finite subcover.",
            "Lemma \(n).3. A closed subset of a compact set is compact.",
            "Equation (\(n).4) f(x) = x^2 + \(n).",
            "",
        ]
        for line in 0..<28 {
            lines.append("By Theorem \(n).1 the image of the compact interval is closed and bounded. Lemma \(n).3 applies to the closed subset in row \(line), and Definition \(n).2 is the cover used above.")
        }
        return lines.joined(separator: "\n")
    }

    private func rasterizedTheorem() -> CGImage? {
        let width = 1224
        let height = 1584
        guard let bitmap = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Times-Roman" as CFString, 28, nil)
        let text = "Theorem 9.1. A continuous function on a compact set attains its maximum.\nThe text layer of this page is empty; only the bitmap is drawn."
        let line = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.black])
        let framesetter = CTFramesetterCreateWithAttributedString(line)
        let path = CGPath(rect: CGRect(x: 80, y: 200, width: width - 160, height: height - 400), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: line.length), path, nil)
        CTFrameDraw(frame, bitmap)
        return bitmap.makeImage()
    }

    private func paperURLs() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: papersDir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension.lowercased() == "pdf" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: - Open then ask

    /// CPU in the first 60s after the document is open, then the time until
    /// ask retrieval returns. `eager` is main's schedule: start
    /// `LexicalDocumentIndex.build` at utility priority on open and do not
    /// wait for it. `deferred` is the product schedule: build on the first
    /// ask, through `LexicalIndexGate`, and cache per document.
    private func measureOpenAsk(_ url: URL) async -> Int32 {
        guard schedule == "eager" || schedule == "deferred" else {
            emitRaw("PERF_ERROR\tschedule\t\(schedule)")
            return 2
        }
        guard let document = PDFDocument(url: url), document.pageCount > 0 else {
            emitRaw("PERF_ERROR\topen-ask\tunreadable \(url.path)")
            return 2
        }
        let pageIndex = document.pageCount > 1 ? 1 : 0
        let selectedClip = String((document.page(at: pageIndex)?.string ?? "").prefix(500))
        perfCount("pdf_pages.\(label(url))", document.pageCount, "pages")
        emitRaw("PERF_NOTE\tschedule\t\(schedule)")

        let finished = FinishedIndex()
        let eagerTask: Task<LexicalDocumentIndex?, Never>?
        let cpu0 = cpuTime()
        let wall0 = CFAbsoluteTimeGetCurrent()
        if schedule == "eager" {
            eagerTask = Task.detached(priority: .utility) {
                let index = LexicalDocumentIndex.build(documentURL: url)
                finished.finish(index)
                return index
            }
        } else {
            eagerTask = nil
        }
        while CFAbsoluteTimeGetCurrent() - wall0 < 60 {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let idleCPU = cpuTime() - cpu0
        let idleWall = CFAbsoluteTimeGetCurrent() - wall0
        perf("idle_cpu_s", idleCPU, "cpu_s", "wall \(String(format: "%.3f", idleWall)) s after open, no ask, schedule \(schedule)")

        let ready = finished.snapshot()
        perf("index_ready_after_idle", ready.done ? 1 : 0, "bool", schedule == "eager" ? "utility build finished inside the 60s window" : "deferred build has not started")

        let firstQuestion = "How is continuity defined for the main construction?"
        let secondQuestion = "Where does the compactness argument appear?"
        let gate = schedule == "deferred" ? LexicalIndexGate.production() : nil

        let first = await timedAsk(
            question: firstQuestion,
            url: url,
            document: document,
            selectedClip: selectedClip,
            pageIndex: pageIndex,
            eager: ready,
            gate: gate
        )
        perf(
            "first_ask_ms",
            first.milliseconds,
            "ms",
            "retrieval returned, passages=\(first.retrieval.passages.count) index=\(first.index == nil ? "nil" : "ready") index_wait_ms=\(String(format: "%.3f", first.indexWaitMilliseconds)). no model call"
        )
        perf("first_ask_index_wait_ms", first.indexWaitMilliseconds, "ms", "time inside the ask spent waiting for the hybrid index")

        let secondReady = finished.snapshot()
        let second = await timedAsk(
            question: secondQuestion,
            url: url,
            document: document,
            selectedClip: selectedClip,
            pageIndex: pageIndex,
            eager: secondReady.done ? secondReady : ready,
            gate: gate
        )
        perf(
            "second_ask_ms",
            second.milliseconds,
            "ms",
            "same session, passages=\(second.retrieval.passages.count) index=\(second.index == nil ? "nil" : "ready") index_wait_ms=\(String(format: "%.3f", second.indexWaitMilliseconds))"
        )
        perf("second_ask_index_wait_ms", second.indexWaitMilliseconds, "ms", "second ask index wait")

        let built: LexicalDocumentIndex?
        if schedule == "eager" {
            built = ready.done ? ready.index : await eagerTask?.value
        } else {
            built = first.index as? LexicalDocumentIndex ?? second.index as? LexicalDocumentIndex
        }
        guard let built, built.storesEmbeddings else {
            emitRaw("PERF_ERROR\tembeddings\tindex has no chunk embeddings; this runner cannot measure the open-time burn")
            eagerTask?.cancel()
            return 3
        }
        perfCount("indexed_chunks", built.indexedChunkCount, "chunks")
        perfCount("cache_bytes", built.serialized().count, "bytes")

        let digest = passageDigest(built, selectedClip: selectedClip, pageIndex: pageIndex)
        perf("passage_digest", 0, "sha256", digest)
        if let code = comparePassageDigest(digest) {
            eagerTask?.cancel()
            return code
        }

        if schedule == "deferred" {
            let reloaded = LexicalIndexCache.load(documentURL: url)
            let reloadedDigest = reloaded.map {
                passageDigest($0, selectedClip: selectedClip, pageIndex: pageIndex)
            }
            if reloadedDigest != digest {
                emitRaw("PERF_ERROR\tcache\treloaded passages differ from the build")
                return 4
            }
            let warmGate = LexicalIndexGate.production()
            let warm = await timedAsk(
                question: firstQuestion,
                url: url,
                document: document,
                selectedClip: selectedClip,
                pageIndex: pageIndex,
                eager: (done: false, index: nil),
                gate: warmGate
            )
            perf("warm_cache_ask_ms", warm.milliseconds, "ms", "new gate, same process, cache already written, index_wait_ms=\(String(format: "%.3f", warm.indexWaitMilliseconds))")
            perf("warm_cache_index_wait_ms", warm.indexWaitMilliseconds, "ms", "cache load inside the warm ask")
            let counters = LexicalIndexCache.counters()
            perfCount("cache_hits", counters.hits, "loads")
            perfCount("cache_misses", counters.misses, "builds")
            // A cold process builds once and then loads the cache. A later
            // process finds the cache and does not build. More than one build
            // means two asks did not share the task.
            if counters.misses > 1 || counters.hits < 1 {
                emitRaw("PERF_ERROR\tcache\thits=\(counters.hits) misses=\(counters.misses)")
                return 4
            }
        }
        eagerTask?.cancel()
        return 0
    }

    /// Nil when the digest matches the shared file, or this eager run created it.
    private func comparePassageDigest(_ digest: String) -> Int32? {
        guard let passagesURL else { return nil }
        let existing = try? String(contentsOf: passagesURL, encoding: .utf8)
        if let existing {
            if existing.trimmingCharacters(in: .whitespacesAndNewlines) != digest {
                emitRaw("PERF_ERROR\tpassages\tdigest mismatch schedule=\(schedule)")
                return 4
            }
            emitRaw("PERF_NOTE\tpassages\tdigest matches")
            return nil
        }
        guard schedule == "eager" else {
            emitRaw("PERF_ERROR\tpassages\tmissing eager digest to compare")
            return 4
        }
        do {
            try digest.write(to: passagesURL, atomically: true, encoding: .utf8)
            emitRaw("PERF_NOTE\tpassages\twrote \(passagesURL.path)")
            return nil
        } catch {
            emitRaw("PERF_ERROR\tpassages\t\(error)")
            return 4
        }
    }

    private func timedAsk(
        question: String,
        url: URL,
        document: PDFDocument,
        selectedClip: String,
        pageIndex: Int,
        eager: (done: Bool, index: LexicalDocumentIndex?),
        gate: LexicalIndexGate?
    ) async -> (milliseconds: Double, indexWaitMilliseconds: Double, retrieval: AskRetrieval, index: (any DocumentIndexProtocol)?) {
        let start = CFAbsoluteTimeGetCurrent()
        let index: (any DocumentIndexProtocol)?
        if let gate {
            index = await gate.index(for: url)
        } else {
            index = eager.done ? eager.index : nil
        }
        let indexWaitMilliseconds = (CFAbsoluteTimeGetCurrent() - start) * 1000
        let retrieval = AskContextRetriever.retrieve(
            question: question,
            selectedText: selectedClip,
            surroundingText: String(selectedClip.prefix(1200)),
            pageIndex: pageIndex,
            referenceIndex: nil,
            documentIndex: index,
            passageLimit: 3,
            structure: AskStructureLocator.structure(from: document)
        )
        return ((CFAbsoluteTimeGetCurrent() - start) * 1000, indexWaitMilliseconds, retrieval, index)
    }

    private func passageDigest(
        _ index: LexicalDocumentIndex,
        selectedClip: String,
        pageIndex: Int
    ) -> String {
        let questions = [
            "How is continuity defined for the main construction?",
            "Where does the compactness argument appear?",
            "What is the statement of the primary lemma?",
        ]
        var lines: [String] = []
        for question in questions {
            let query = question + " " + selectedClip.prefix(200)
            let records = index.passageRecords(
                matching: query,
                queryVector: SentenceEmbedder.queryVector(for: String(query)),
                limit: 3,
                excludingPage: pageIndex
            )
            for record in records {
                let page = record.location.map { String($0.pageIndex) } ?? "-"
                lines.append("\(question)\t\(page)\t\(record.text)")
            }
        }
        let digest = SHA256.hash(data: Data(lines.joined(separator: "\n").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Idle, memory, leaks

    private func idleSample(seconds: Double, name: String) {
        let cpu0 = cpuTime()
        let switches0 = contextSwitches()
        let wall0 = CFAbsoluteTimeGetCurrent()
        while CFAbsoluteTimeGetCurrent() - wall0 < seconds {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        let wall = CFAbsoluteTimeGetCurrent() - wall0
        perf("idle_cpu_s.\(name)", cpuTime() - cpu0, "cpu_s", "wall \(String(format: "%.3f", wall)) s")
        perfCount("idle_csw.\(name)", contextSwitches() - switches0, "context_switches")
    }

    private func sampleMemory(_ name: String) {
        let phys = physFootprint()
        peakPhys = max(peakPhys, phys)
        perfCount("phys_footprint_bytes.\(name)", Int(phys), "bytes")
        perfCount("phys_footprint_peak_bytes", Int(peakPhys), "bytes")
    }

    private func runLeaks() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let leakURL = outputURL.deletingLastPathComponent().appendingPathComponent("leaks.txt")
        FileManager.default.createFile(atPath: leakURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: leakURL) else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/leaks")
        task.arguments = ["--nocontext", "\(pid)"]
        task.standardOutput = handle
        task.standardError = handle
        do {
            try task.run()
        } catch {
            emitRaw("PERF_ERROR\tleaks\t\(error)")
            return
        }
        let started = CFAbsoluteTimeGetCurrent()
        while task.isRunning && CFAbsoluteTimeGetCurrent() - started < 90 {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.2))
        }
        if task.isRunning {
            task.terminate()
            emitRaw("PERF_ERROR\tleaks\ttimed out")
            try? handle.close()
            return
        }
        try? handle.close()
        let text = (try? String(contentsOf: leakURL, encoding: .utf8)) ?? ""
        let summary = text.split(separator: "\n").last.map(String.init) ?? "empty"
        let leakLine = text.split(separator: "\n").first {
            $0.localizedCaseInsensitiveContains("leak")
        }.map(String.init) ?? summary
        perf("leaks_exit", Double(task.terminationStatus), "exit_code", sanitize(leakLine))
        emitRaw("PERF_NOTE\tleaks_tail\t\(sanitize(summary))")
    }

    // MARK: - Timing primitives

    private struct Series {
        private(set) var values: [Double] = []
        mutating func add(_ value: Double) { values.append(value) }
        var count: Int { values.count }
        var sum: Double { values.reduce(0, +) }
        var mean: Double { count == 0 ? 0 : sum / Double(count) }
        var max: Double { values.max() ?? 0 }
        func quantile(_ p: Double) -> Double {
            guard !values.isEmpty else { return 0 }
            let sorted = values.sorted()
            let index = Swift.min(sorted.count - 1, Swift.max(0, Int((Double(sorted.count - 1) * p).rounded(.toNearestOrAwayFromZero))))
            return sorted[index]
        }
    }

    private func report(_ series: Series, _ name: String, _ unit: String, _ detail: String) {
        perf(name + ".sum", series.sum, unit, "n=\(series.count) mean=\(fmt(series.mean)) p50=\(fmt(series.quantile(0.50))) p95=\(fmt(series.quantile(0.95))) max=\(fmt(series.max)). \(detail)")
        perf(name + ".mean", series.mean, unit, detail)
        perf(name + ".p95", series.quantile(0.95), unit, detail)
    }

    @discardableResult
    private func timed<T>(_ body: @MainActor () -> T) -> (T, Double) {
        let start = CFAbsoluteTimeGetCurrent()
        let value = body()
        return (value, (CFAbsoluteTimeGetCurrent() - start) * 1000)
    }

    private func timedAsync<T>(_ body: @MainActor () async throws -> T) async rethrows -> (T, Double) {
        let start = CFAbsoluteTimeGetCurrent()
        let value = try await body()
        return (value, (CFAbsoluteTimeGetCurrent() - start) * 1000)
    }

    @discardableResult
    private func pump(timeout: TimeInterval, until done: @MainActor () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return done()
    }

    private func cpuTime() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double {
            Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000
        }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private func maxRSS() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return usage.ru_maxrss
    }

    private func contextSwitches() -> Int {
        var info = task_events_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_events_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_EVENTS_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.csw)
    }

    private func physFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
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

    private func sysctlInt(_ name: String) -> Int64 {
        var value: Int64 = 0
        var size = MemoryLayout<Int64>.size
        sysctlbyname(name, &value, &size, nil, 0)
        return value
    }

    private func label(_ url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        let cleaned = name.map { character -> Character in
            if character.isLetter || character.isNumber { return character }
            return "_"
        }
        return String(cleaned)
    }

    private func perf(_ name: String, _ value: Double, _ unit: String, _ detail: String) {
        emitRaw("PERF\t\(name)\t\(fmt(value))\t\(unit)\t\(sanitize(detail))")
    }

    private func perfCount(_ name: String, _ value: Int, _ unit: String) {
        emitRaw("PERF\t\(name)\t\(value)\t\(unit)\t")
    }

    private func fmt(_ value: Double) -> String {
        String(format: "%.3f", value)
    }

    private func sanitize(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
    }

    private func emitRaw(_ line: String) {
        let data = Data((line + "\n").utf8)
        FileHandle.standardOutput.write(data)
        log?.write(data)
    }

    private func finish() {
        emitRaw("PERF_AUDIT_END")
        try? log?.synchronize()
        try? log?.close()
    }
}

private final class FinishedIndex: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var index: LexicalDocumentIndex?

    func finish(_ index: LexicalDocumentIndex?) {
        lock.lock()
        self.done = true
        self.index = index
        lock.unlock()
    }

    func snapshot() -> (done: Bool, index: LexicalDocumentIndex?) {
        lock.lock()
        defer { lock.unlock() }
        return (done, index)
    }
}

private final class FindProbe: NSObject, PDFDocumentDelegate {
    var matches = 0
    var ended = false

    func didMatchString(_ instance: PDFSelection) {
        matches += 1
    }

    func documentDidEndDocumentFind(_ notification: Notification) {
        ended = true
    }
}
