import Foundation

/// One document's hybrid index.
///
/// Chunk embeddings are the multi-second CPU cost inside
/// `LexicalDocumentIndex.build`, and nothing reads them until an ask retrieves
/// passages. This gate does not start that work when a document opens. It
/// starts when the reader shows they may ask: a text or equation selection
/// that can be asked about, or the ask composer opening. A click that is gone
/// before `intentDebounce` does not start it. The build runs at
/// user-initiated priority. The gap between that intent and the question is
/// a few seconds, and a utility-priority build does not finish enough of the
/// embedding pass in that window to change the ask. The first ask awaits the
/// same task. A cache hit loads instead of embedding. Later asks in the
/// session reuse the in-memory index. Closing the document cancels the task
/// and bumps the generation, so a build that finishes late cannot install
/// itself on the next document.
final class LexicalIndexGate: @unchecked Sendable {
    /// How long an ask intent has to last before the build starts.
    static let productionIntentDebounce: Duration = .milliseconds(400)

    private let lock = NSLock()
    private var task: Task<LexicalDocumentIndex?, Never>?
    private var intentTask: Task<Void, Never>?
    private var installed: LexicalDocumentIndex?
    private var generation: UInt64 = 0
    private let intentDebounce: Duration
    private let builder: @Sendable (URL) async -> LexicalDocumentIndex?

    init(
        intentDebounce: Duration = productionIntentDebounce,
        builder: @escaping @Sendable (URL) async -> LexicalDocumentIndex?
    ) {
        self.intentDebounce = intentDebounce
        self.builder = builder
    }

    static func production() -> LexicalIndexGate {
        LexicalIndexGate { url in
            if Task.isCancelled { return nil }
            if let cached = LexicalIndexCache.load(documentURL: url) {
                return cached
            }
            if Task.isCancelled { return nil }
            LexicalIndexCache.recordMiss()
            guard let index = LexicalDocumentIndex.build(documentURL: url) else { return nil }
            if index.storesEmbeddings {
                LexicalIndexCache.save(index, documentURL: url)
            }
            if Task.isCancelled { return nil }
            return index
        }
    }

    /// A selection the reader can ask about, or the ask composer opening.
    /// Repeated calls share one build. The build itself waits out
    /// `intentDebounce`, so a stray click never embeds. If the cache already
    /// holds this document, that build loads it.
    func noteAskIntent(for documentURL: URL) {
        lock.lock()
        if installed != nil || task != nil {
            lock.unlock()
            return
        }
        intentTask?.cancel()
        let generation = self.generation
        let debounce = intentDebounce
        intentTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await Task.sleep(for: debounce)
            } catch {
                return
            }
            guard let self else { return }
            await self.beginIfCurrent(documentURL, generation: generation)
        }
        lock.unlock()
    }

    /// Drops an intent whose debounce has not elapsed. An in-flight build
    /// keeps running; closing the document is `cancelAndReset`.
    func cancelPendingIntent() {
        lock.lock()
        let pending = intentTask
        intentTask = nil
        lock.unlock()
        pending?.cancel()
    }

    func index(for documentURL: URL) async -> LexicalDocumentIndex? {
        switch begin(documentURL) {
        case .ready(let index):
            return index
        case .wait(let task, let generation):
            let built = await task.value
            return adopt(built, generation: generation)
        }
    }

    /// Drops any in-memory index and cancels the build and a pending intent.
    /// Safe to call from the main actor while an ask is awaiting `index(for:)`.
    func cancelAndReset() {
        lock.lock()
        generation &+= 1
        installed = nil
        let inflight = task
        task = nil
        let pending = intentTask
        intentTask = nil
        lock.unlock()
        pending?.cancel()
        inflight?.cancel()
    }

    private func beginIfCurrent(_ documentURL: URL, generation: UInt64) async {
        let start: Start? = {
            lock.lock()
            defer { lock.unlock() }
            guard self.generation == generation else { return nil }
            intentTask = nil
            if installed != nil || task != nil { return nil }
            return startLocked(documentURL)
        }()
        guard let start else { return }
        guard case .wait(let task, let started) = start else { return }
        _ = adopt(await task.value, generation: started)
    }

    private func begin(_ documentURL: URL) -> Start {
        lock.lock()
        defer { lock.unlock() }
        if let installed { return .ready(installed) }
        if let task { return .wait(task, generation) }
        intentTask?.cancel()
        intentTask = nil
        return startLocked(documentURL)
    }

    /// Caller holds `lock`. No index is installed and no build is running.
    private func startLocked(_ documentURL: URL) -> Start {
        let generation = self.generation
        let builder = self.builder
        let task = Task.detached(priority: .userInitiated) {
            await builder(documentURL)
        }
        self.task = task
        return .wait(task, generation)
    }

    private func adopt(_ built: LexicalDocumentIndex?, generation: UInt64) -> LexicalDocumentIndex? {
        lock.lock()
        defer { lock.unlock() }
        guard self.generation == generation else { return nil }
        self.task = nil
        if let built {
            self.installed = built
        }
        return self.installed
    }

    private enum Start {
        case ready(LexicalDocumentIndex)
        case wait(Task<LexicalDocumentIndex?, Never>, UInt64)
    }
}
