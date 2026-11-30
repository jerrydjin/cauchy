import Foundation

/// Per-document cache of a finished hybrid index, keyed by the same content
/// hash as the reference index. Embeddings dominate the build, and they are
/// only read when an ask retrieves passages, so a document pays that cost once
/// per file content rather than once per open.
enum LexicalIndexCache {
    private static let directoryName = "lexical-index"
    static let schemaVersion = 1

    /// Measurement hook. A fresh directory per run keeps the open-ask benchmark
    /// cold; production leaves the variable unset and uses Application Support.
    static let directoryOverrideEnvironment = "CAUCHY_LEXICAL_CACHE_DIR"

    private static let statsLock = NSLock()
    private static var hitCount = 0
    private static var missCount = 0

    static func counters() -> (hits: Int, misses: Int) {
        statsLock.lock()
        defer { statsLock.unlock() }
        return (hitCount, missCount)
    }

    static func recordMiss() {
        statsLock.lock()
        missCount += 1
        statsLock.unlock()
    }

    static func load(documentURL: URL, directory: URL? = nil) -> LexicalDocumentIndex? {
        guard let fingerprint = try? ReferenceIndexCacheStore.fingerprint(for: documentURL) else { return nil }
        let file = fileURL(fingerprint: fingerprint, directory: directory ?? cacheDirectory())
        guard let data = try? Data(contentsOf: file),
              let index = LexicalDocumentIndex.fromSerialized(data),
              index.storesEmbeddings else { return nil }
        touch(file)
        statsLock.lock()
        hitCount += 1
        statsLock.unlock()
        return index
    }

    static func save(_ index: LexicalDocumentIndex, documentURL: URL, directory: URL? = nil) {
        guard index.storesEmbeddings,
              let fingerprint = try? ReferenceIndexCacheStore.fingerprint(for: documentURL) else { return }
        let directory = directory ?? cacheDirectory()
        let temporary = directory.appendingPathComponent("\(fingerprint)-partial-\(UUID().uuidString).bin")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try index.serialized().write(to: temporary, options: .atomic)
            let destination = fileURL(fingerprint: fingerprint, directory: directory)
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
        }
    }

    /// Same retention as the reference index: keep the 50 newest files, and
    /// delete anything older than 180 days beyond that. Content hashes are
    /// never reused, so this is what removes an edited PDF's old vectors.
    static func pruneStaleCaches(
        keepingNewest keepCount: Int = 50,
        olderThan maxAge: TimeInterval = 180 * 24 * 3600
    ) {
        let directory = cacheDirectory()
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        let dated = entries
            .filter { $0.pathExtension == "bin" }
            .map { url -> (url: URL, modified: Date) in
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return (url, modified)
            }
            .sorted { $0.modified > $1.modified }

        let cutoff = Date().addingTimeInterval(-maxAge)
        for (url, modified) in dated.dropFirst(keepCount) where modified < cutoff {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func touch(_ url: URL) {
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: url.path
        )
    }

    private static func fileURL(fingerprint: String, directory: URL) -> URL {
        directory.appendingPathComponent("\(fingerprint)-v\(schemaVersion).bin")
    }

    private static func cacheDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment[directoryOverrideEnvironment],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Cauchy/\(directoryName)", isDirectory: true)
    }
}
