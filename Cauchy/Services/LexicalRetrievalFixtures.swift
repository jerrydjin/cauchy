import Foundation

/// Synthetic retrieval cases. The passages and cited pages are the ranking
/// `LexicalDocumentIndex` produced for these chunks before embeddings were
/// deferred; a change in fusion, tokenization, or cache restore fails the check.
/// No PDF and no embedding model: the query vector is part of the fixture.
enum LexicalRetrievalFixtures {
    private static let filler = "alpha beta gamma delta epsilon zeta eta theta"
    private static let chunks: [LexicalChunkSeed] = [
        LexicalChunkSeed(
            pageIndex: 0,
            text: "continuity continuity continuity \(filler)",
            location: PDFTextLocation(
                pageIndex: 0,
                matchedText: "continuity continuity continuity",
                startOffset: 0,
                endOffset: 41
            )
        ),
        LexicalChunkSeed(
            pageIndex: 4,
            text: "continuity definition \(filler)",
            location: PDFTextLocation(
                pageIndex: 4,
                matchedText: "continuity definition",
                startOffset: 3,
                endOffset: 25
            )
        ),
        LexicalChunkSeed(
            pageIndex: 7,
            text: "definition \(filler) iota kappa",
            location: PDFTextLocation(
                pageIndex: 7,
                matchedText: "definition",
                startOffset: 1,
                endOffset: 11
            )
        ),
    ]

    /// Query "continuity". BM25 ranks page 1 then page 5 (term frequency 3 vs 1).
    /// Cosine against [1, 0] ranks page 5, page 8, page 1. Reciprocal rank fusion
    /// with k = 60 puts page 5 first: 1/62 + 1/61, ahead of page 1's 1/61 + 1/63.
    /// Dropping embeddings would restore the lexical order and fail this check.
    private static let embeddings: [[Float]?] = [[0, 1], [1, 0], [1, 1]]
    private static let queryVector: [Float] = [1, 0]
    private static let hybridOrder = [1, 0, 2]
    private static let lexicalOrder = [0, 1]
    private static let excludedOrder = [1, 2]

    static func failures() async -> [String] {
        guard let index = LexicalDocumentIndex.indexed(chunks: chunks, embeddings: embeddings) else {
            return ["fixture index was nil"]
        }
        var failures: [String] = []
        expect(
            index.passageRecords(matching: "continuity", queryVector: queryVector, limit: 3, excludingPage: nil),
            order: hybridOrder,
            label: "hybrid continuity",
            failures: &failures
        )
        expect(
            index.passageRecords(matching: "continuity", queryVector: nil, limit: 3, excludingPage: nil),
            order: lexicalOrder,
            label: "lexical continuity",
            failures: &failures
        )
        expect(
            index.passageRecords(matching: "continuity", queryVector: queryVector, limit: 3, excludingPage: 0),
            order: excludedOrder,
            label: "hybrid continuity excluding page 1",
            failures: &failures
        )
        failures.append(contentsOf: cacheFailures(index))
        failures.append(contentsOf: await gateFailures(index))
        failures.append(contentsOf: await intentFailures(index))
        return failures
    }

    private static func expect(
        _ records: [DocumentPassage],
        order: [Int],
        label: String,
        failures: inout [String]
    ) {
        let expected = order.map { seed -> DocumentPassage in
            let chunk = chunks[seed]
            return DocumentPassage(
                text: "[p. \(chunk.pageIndex + 1)] \(chunk.text)",
                location: chunk.location
            )
        }
        guard records == expected else {
            failures.append(
                "\(label): got \(records.map { "p.\(pageNumber($0)) \($0.text)" })"
            )
            return
        }
        let cited = records.compactMap { pageNumber($0) }
        let expectedPages = order.map { chunks[$0].pageIndex + 1 }
        if cited != expectedPages {
            failures.append("\(label) cited pages: got \(cited)")
        }
    }

    private static func pageNumber(_ record: DocumentPassage) -> Int? {
        record.location.map { $0.pageIndex + 1 }
    }

    private static func cacheFailures(_ index: LexicalDocumentIndex) -> [String] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cauchy-lexical-\(UUID().uuidString)", isDirectory: true)
        let document = directory.appendingPathComponent("fixture.pdf")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("synthetic-lexical-fixture".utf8).write(to: document)
        } catch {
            return ["cache setup failed: \(error)"]
        }
        LexicalIndexCache.save(index, documentURL: document, directory: directory)
        guard let loaded = LexicalIndexCache.load(documentURL: document, directory: directory) else {
            return ["cache load returned nil"]
        }
        var failures: [String] = []
        let original = index.passageRecords(
            matching: "continuity",
            queryVector: queryVector,
            limit: 3,
            excludingPage: nil
        )
        let restored = loaded.passageRecords(
            matching: "continuity",
            queryVector: queryVector,
            limit: 3,
            excludingPage: nil
        )
        if restored != original {
            failures.append("cache round trip changed hybrid passages")
        }
        guard let file = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .first(where: { $0.pathExtension == "bin" }),
              var data = try? Data(contentsOf: file),
              !data.isEmpty else {
            failures.append("cache file missing")
            return failures
        }
        data.removeLast()
        try? data.write(to: file)
        if LexicalIndexCache.load(documentURL: document, directory: directory) != nil {
            failures.append("truncated cache decoded as an index")
        }
        return failures
    }

    private static func gateFailures(_ index: LexicalDocumentIndex) async -> [String] {
        var failures: [String] = []
        let url = URL(fileURLWithPath: "/tmp/cauchy-lexical-gate.pdf")
        let release = Flag()
        let sharedCalls = Tally()
        let shared = LexicalIndexGate { _ in
            sharedCalls.increment()
            while !release.isSet {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            return index
        }
        let first = Task { await shared.index(for: url) }
        let sharedStarted = await waitUntil { sharedCalls.current == 1 }
        if !sharedStarted {
            failures.append("shared build did not start")
            release.set()
            _ = await first.value
            return failures
        }
        let second = Task { await shared.index(for: url) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        release.set()
        let firstIndex = await first.value
        let secondIndex = await second.value
        if sharedCalls.current != 1 {
            failures.append("two asks during a build started \(sharedCalls.current) builds")
        }
        if firstIndex == nil || secondIndex == nil {
            failures.append("an ask waiting on an in-flight build got no index")
        } else if passageText(firstIndex) != passageText(index) || passageText(secondIndex) != passageText(index) {
            failures.append("asks sharing a build did not retrieve the same passages")
        }

        let cancelCalls = Tally()
        let cancelling = LexicalIndexGate { _ in
            let call = cancelCalls.increment()
            if call == 1 {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
                return index
            }
            return index
        }
        let cancelledAsk = Task { await cancelling.index(for: url) }
        let cancelStarted = await waitUntil { cancelCalls.current == 1 }
        if !cancelStarted {
            failures.append("cancellable build did not start")
            cancelling.cancelAndReset()
            _ = await cancelledAsk.value
            return failures
        }
        cancelling.cancelAndReset()
        let discarded = await cancelledAsk.value
        if discarded != nil {
            failures.append("closing mid-build installed the index")
        }
        let rebuilt = await cancelling.index(for: url)
        if cancelCalls.current != 2 {
            failures.append("ask after cancel reused a stale build (\(cancelCalls.current) calls)")
        }
        if passageText(rebuilt) != passageText(index) {
            failures.append("ask after cancel did not retrieve the fixture passages")
        }
        return failures
    }

    /// An ask intent starts one build after the debounce. A second intent
    /// shares it. Closing before the debounce, or while the build is running,
    /// does not install that build.
    private static func intentFailures(_ index: LexicalDocumentIndex) async -> [String] {
        var failures: [String] = []
        let url = URL(fileURLWithPath: "/tmp/cauchy-lexical-intent.pdf")
        let release = Flag()
        let calls = Tally()
        let gate = LexicalIndexGate(intentDebounce: .milliseconds(30)) { _ in
            calls.increment()
            while !release.isSet {
                if Task.isCancelled { return nil }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            return index
        }
        gate.noteAskIntent(for: url)
        gate.noteAskIntent(for: url)
        let started = await waitUntil { calls.current == 1 }
        if !started {
            failures.append("ask intent did not start a build")
            release.set()
            return failures
        }
        gate.noteAskIntent(for: url)
        let waited = Task { await gate.index(for: url) }
        try? await Task.sleep(nanoseconds: 40_000_000)
        if calls.current != 1 {
            failures.append("repeated ask intent started \(calls.current) builds")
        }
        release.set()
        let built = await waited.value
        if passageText(built) != passageText(index) {
            failures.append("ask after intent did not retrieve the fixture passages")
        }

        let strayCalls = Tally()
        let stray = LexicalIndexGate(intentDebounce: .milliseconds(80)) { _ in
            strayCalls.increment()
            return index
        }
        stray.noteAskIntent(for: url)
        stray.cancelAndReset()
        try? await Task.sleep(nanoseconds: 120_000_000)
        if strayCalls.current != 0 {
            failures.append("close during the intent debounce started a build")
        }

        let cancelCalls = Tally()
        let cancelling = LexicalIndexGate(intentDebounce: .milliseconds(20)) { _ in
            let call = cancelCalls.increment()
            if call == 1 {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
                return index
            }
            return index
        }
        cancelling.noteAskIntent(for: url)
        let began = await waitUntil { cancelCalls.current == 1 }
        if !began {
            failures.append("intent build did not start before close")
            cancelling.cancelAndReset()
            return failures
        }
        cancelling.cancelAndReset()
        let ask = await cancelling.index(for: url)
        if cancelCalls.current != 2 {
            failures.append("ask after closing an intent build reused it (\(cancelCalls.current) calls)")
        }
        if passageText(ask) != passageText(index) {
            failures.append("ask after closing an intent build missed the fixture passages")
        }
        return failures
    }

    private static func waitUntil(_ predicate: @escaping () -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return false
    }

    private static func passageText(_ index: LexicalDocumentIndex?) -> [String] {
        index?.passageRecords(matching: "continuity", queryVector: queryVector, limit: 3, excludingPage: nil)
            .map(\.text) ?? []
    }
}

private final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
