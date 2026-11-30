import Foundation

/// One document's hybrid index.
///
/// Chunk embeddings are the multi-second CPU cost inside
/// `LexicalDocumentIndex.build`, and nothing reads them until an ask retrieves
/// passages. Building them on open spends that energy on every paper the reader
/// never asks about. This gate does not start the build at open. The first ask
/// builds once, at user-initiated priority because the reader is waiting, and
/// stores the result in the per-document cache. Later asks in the session reuse
/// the in-memory index. A second ask that arrives while the build is running
/// waits on that same task rather than starting another. Closing the document
/// cancels the task and bumps the generation, so a build that finishes late
/// cannot install itself on the next document.
final class LexicalIndexGate: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<LexicalDocumentIndex?, Never>?
    private var installed: LexicalDocumentIndex?
    private var generation: UInt64 = 0
    private let builder: @Sendable (URL) async -> LexicalDocumentIndex?

    init(builder: @escaping @Sendable (URL) async -> LexicalDocumentIndex?) {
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

    func index(for documentURL: URL) async -> LexicalDocumentIndex? {
        let start: Start = {
            lock.lock()
            defer { lock.unlock() }
            if let installed { return .ready(installed) }
            if let task { return .wait(task, generation) }
            let generation = self.generation
            let builder = self.builder
            let task = Task.detached(priority: .userInitiated) {
                await builder(documentURL)
            }
            self.task = task
            return .wait(task, generation)
        }()

        switch start {
        case .ready(let index):
            return index
        case .wait(let task, let generation):
            let built = await task.value
            return adopt(built, generation: generation)
        }
    }

    /// Drops any in-memory index and cancels the build. Safe to call from the
    /// main actor while an ask is awaiting `index(for:)`.
    func cancelAndReset() {
        lock.lock()
        generation &+= 1
        installed = nil
        let inflight = task
        task = nil
        lock.unlock()
        inflight?.cancel()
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
