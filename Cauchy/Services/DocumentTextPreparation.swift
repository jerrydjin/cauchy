import Foundation
import PDFKit

/// Path-keyed generation counter. Bumped synchronously on the caller so a
/// close that has not yet reached the actor still invalidates a late store.
final class DocumentPreparationGate: @unchecked Sendable {
    static let shared = DocumentPreparationGate()

    private let lock = NSLock()
    private var epochs: [String: UInt64] = [:]

    func epoch(_ url: URL) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return epochs[url.path] ?? 0
    }

    @discardableResult
    func bump(_ url: URL) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let next = (epochs[url.path] ?? 0) + 1
        epochs[url.path] = next
        return next
    }
}

/// One structure build and one bibliography walk per document URL. Each runs
/// on its own `PDFDocument` so the first ask and the first citation hover do
/// not wait on each other, and neither runs on the main thread.
actor DocumentTextPreparation {
    static let shared = DocumentTextPreparation()

    private struct Job<Value: Sendable> {
        var token: UUID
        var epoch: UInt64
        var task: Task<Value?, Never>
    }

    private var structures: [String: AskDocumentStructure] = [:]
    private var bibliographies: [String: [BibliographyEntry]] = [:]
    private var structureJobs: [String: Job<AskDocumentStructure>] = [:]
    private var bibliographyJobs: [String: Job<[BibliographyEntry]>] = [:]

    func prewarm(documentURL url: URL) async {
        guard !Task.isCancelled else { return }
        _ = DocumentPreparationGate.shared.bump(url)
        if structures[Self.key(for: url)] == nil {
            _ = startStructure(url)
        }
        if bibliographies[Self.key(for: url)] == nil {
            _ = startBibliography(url)
        }
        _ = await structure(for: url)
        _ = await bibliographyEntries(for: url)
    }

    func structure(for url: URL) async -> AskDocumentStructure? {
        let key = Self.key(for: url)
        if let cached = structures[key] { return cached }
        let job = startStructure(url)
        let value = await job.task.value
        if let cached = structures[key] { return cached }
        guard structureJobs[key]?.token == job.token else { return nil }
        guard DocumentPreparationGate.shared.epoch(url) == job.epoch else { return nil }
        structureJobs[key] = nil
        if let value {
            structures[key] = value
        }
        return value
    }

    func bibliographyEntries(for url: URL) async -> [BibliographyEntry]? {
        let key = Self.key(for: url)
        if let cached = bibliographies[key] { return cached }
        let job = startBibliography(url)
        let value = await job.task.value
        if let cached = bibliographies[key] { return cached }
        guard bibliographyJobs[key]?.token == job.token else { return nil }
        guard DocumentPreparationGate.shared.epoch(url) == job.epoch else { return nil }
        bibliographyJobs[key] = nil
        if let value {
            bibliographies[key] = value
        }
        return value
    }

    /// Drops cached text and cancels in-flight walks when `epoch` is still current.
    /// A newer `prewarm` has already bumped the gate, so a delayed close no-ops.
    func cancel(documentURL url: URL, epoch: UInt64) {
        guard DocumentPreparationGate.shared.epoch(url) == epoch else { return }
        let key = Self.key(for: url)
        structureJobs[key]?.task.cancel()
        bibliographyJobs[key]?.task.cancel()
        structureJobs[key] = nil
        bibliographyJobs[key] = nil
        structures[key] = nil
        bibliographies[key] = nil
    }

    private func startStructure(_ url: URL) -> Job<AskDocumentStructure> {
        let key = Self.key(for: url)
        let epoch = DocumentPreparationGate.shared.epoch(url)
        if let job = structureJobs[key], job.epoch == epoch {
            return job
        }
        structureJobs[key]?.task.cancel()
        let job = Job<AskDocumentStructure>(
            token: UUID(),
            epoch: epoch,
            task: Task.detached { () -> AskDocumentStructure? in
                guard let document = PDFDocument(url: url) else { return nil }
                return AskStructureLocator.structure(from: document, stopOnCancel: true)
            }
        )
        structureJobs[key] = job
        return job
    }

    private func startBibliography(_ url: URL) -> Job<[BibliographyEntry]> {
        let key = Self.key(for: url)
        let epoch = DocumentPreparationGate.shared.epoch(url)
        if let job = bibliographyJobs[key], job.epoch == epoch {
            return job
        }
        bibliographyJobs[key]?.task.cancel()
        let job = Job<[BibliographyEntry]>(
            token: UUID(),
            epoch: epoch,
            task: Task.detached { () -> [BibliographyEntry]? in
                guard let document = PDFDocument(url: url) else { return nil }
                return BibliographyIndex.entries(in: document, stopOnCancel: true)
            }
        )
        bibliographyJobs[key] = job
        return job
    }

    private static func key(for url: URL) -> String {
        url.path
    }
}
