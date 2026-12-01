import Darwin
import Foundation
import NaturalLanguage
import os

/// On-device text embeddings for ask-time retrieval, backed by Apple's
/// contextual (transformer) embedding. The static `NLEmbedding` sentence
/// vectors were measured to rank a "definition of continuity" query closer to
/// an unrelated definition than to the actual continuity lemma — contextual
/// embeddings order these correctly, at ~14 ms per chunk (fine for the
/// background index builds that call this).
///
/// The model type is not Sendable, so background builds create their own
/// instance (`makeModel()`), while ask-time query embedding goes through the
/// main-actor-cached `queryVector(for:)`.
enum SentenceEmbedder {
    /// The embedding degrades on very long text; clip before embedding.
    static let maxInputCharacters = 1_000

    final class Model {
        private let embedding: NLContextualEmbedding
        /// Token count from the last prototype call (`vector(for:characterLimit:)`
        /// or `vectorFloatPool`). The production `vector(for:)` path does not write it.
        private(set) var lastTokenCount = 0

        fileprivate init?() {
            #if EMBED_PROFILE
            let probe = EmbedBuildProbe.session
            let initStart = probe == nil ? nil : EmbedTick.now()
            #endif
            guard let embedding = NLContextualEmbedding(language: .english) else { return nil }
            #if EMBED_PROFILE
            if let probe, let initStart {
                let now = EmbedTick.now()
                probe.addDetail("model_init", initStart, now)
            }
            let assetsStart = probe == nil ? nil : EmbedTick.now()
            #endif
            guard embedding.hasAvailableAssets else {
                // Kick off the system asset download so a future launch has
                // them; this launch just runs without semantic retrieval.
                embedding.requestAssets { _, _ in }
                return nil
            }
            #if EMBED_PROFILE
            if let probe, let assetsStart {
                let now = EmbedTick.now()
                probe.addDetail("model_assets", assetsStart, now)
            }
            let loadStart = probe == nil ? nil : EmbedTick.now()
            #endif
            guard (try? embedding.load()) != nil else { return nil }
            #if EMBED_PROFILE
            if let probe, let loadStart {
                let now = EmbedTick.now()
                probe.addDetail("model_load", loadStart, now)
            }
            probe?.noteModel(embedding)
            #endif
            self.embedding = embedding
        }

        var modelIdentifier: String { embedding.modelIdentifier }
        var dimension: Int { embedding.dimension }
        var revision: Int { embedding.revision }
        var maximumSequenceLength: Int { embedding.maximumSequenceLength }
        var languageList: String { embedding.languages.map(\.rawValue).joined(separator: ",") }

        /// Mean-pooled token embedding of the (clipped) text.
        func vector(for text: String) -> [Float]? {
            #if EMBED_PROFILE
            if EmbedBuildProbe.session != nil {
                return vectorProfiled(for: text, characterLimit: SentenceEmbedder.maxInputCharacters)
            }
            #endif
            let clipped = String(text.prefix(SentenceEmbedder.maxInputCharacters))
            let trimmed = clipped.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let result = try? embedding.embeddingResult(for: trimmed, language: .english)
            else { return nil }

            var sum = [Double](repeating: 0, count: embedding.dimension)
            var count = 0
            result.enumerateTokenVectors(in: trimmed.startIndex..<trimmed.endIndex) { vector, _ in
                for i in vector.indices {
                    sum[i] += vector[i]
                }
                count += 1
                return true
            }
            guard count > 0 else { return nil }
            return sum.map { Float($0 / Double(count)) }
        }

        /// Same mean pool as `vector(for:)`, with an explicit clip. Prototypes
        /// use this to embed a merged chunk that is longer than the production cap.
        func vector(for text: String, characterLimit: Int) -> [Float]? {
            let clipped = String(text.prefix(characterLimit))
            let trimmed = clipped.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let result = try? embedding.embeddingResult(for: trimmed, language: .english)
            else {
                lastTokenCount = 0
                return nil
            }

            var sum = [Double](repeating: 0, count: embedding.dimension)
            var count = 0
            result.enumerateTokenVectors(in: trimmed.startIndex..<trimmed.endIndex) { vector, _ in
                for i in vector.indices {
                    sum[i] += vector[i]
                }
                count += 1
                return true
            }
            lastTokenCount = count
            guard count > 0 else { return nil }
            return sum.map { Float($0 / Double(count)) }
        }

        /// Prototype: accumulate the mean in Float instead of Double.
        func vectorFloatPool(for text: String) -> [Float]? {
            let clipped = String(text.prefix(SentenceEmbedder.maxInputCharacters))
            let trimmed = clipped.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let result = try? embedding.embeddingResult(for: trimmed, language: .english)
            else {
                lastTokenCount = 0
                return nil
            }

            var sum = [Float](repeating: 0, count: embedding.dimension)
            var count = 0
            result.enumerateTokenVectors(in: trimmed.startIndex..<trimmed.endIndex) { vector, _ in
                for i in vector.indices {
                    sum[i] += Float(vector[i])
                }
                count += 1
                return true
            }
            lastTokenCount = count
            guard count > 0 else { return nil }
            let scale = Float(count)
            return sum.map { $0 / scale }
        }

        #if EMBED_PROFILE
        private func vectorProfiled(for text: String, characterLimit: Int) -> [Float]? {
            let prepStart = EmbedTick.now()
            let clipped = String(text.prefix(characterLimit))
            let trimmed = clipped.trimmingCharacters(in: .whitespacesAndNewlines)
            let inferStart = EmbedTick.now()
            let result = trimmed.isEmpty ? nil : (try? embedding.embeddingResult(for: trimmed, language: .english))
            let poolStart = EmbedTick.now()
            guard let result else {
                EmbedBuildProbe.session?.addChunk(EmbedChunkSample(
                    characters: trimmed.count,
                    tokens: 0,
                    prep: inferStart.since(prepStart),
                    infer: poolStart.since(inferStart),
                    alloc: EmbedTick.zero,
                    pool: EmbedTick.zero,
                    pack: EmbedTick.zero,
                    failed: true
                ))
                return nil
            }

            var sum = [Double](repeating: 0, count: embedding.dimension)
            let enumStart = EmbedTick.now()
            var count = 0
            result.enumerateTokenVectors(in: trimmed.startIndex..<trimmed.endIndex) { vector, _ in
                for i in vector.indices {
                    sum[i] += vector[i]
                }
                count += 1
                return true
            }
            let packStart = EmbedTick.now()
            guard count > 0 else {
                EmbedBuildProbe.session?.addChunk(EmbedChunkSample(
                    characters: trimmed.count,
                    tokens: 0,
                    prep: inferStart.since(prepStart),
                    infer: poolStart.since(inferStart),
                    alloc: enumStart.since(poolStart),
                    pool: packStart.since(enumStart),
                    pack: EmbedTick.zero,
                    failed: true
                ))
                return nil
            }
            let output = sum.map { Float($0 / Double(count)) }
            let packEnd = EmbedTick.now()
            EmbedBuildProbe.session?.addChunk(EmbedChunkSample(
                characters: trimmed.count,
                tokens: count,
                prep: inferStart.since(prepStart),
                infer: poolStart.since(inferStart),
                alloc: enumStart.since(poolStart),
                pool: packStart.since(enumStart),
                pack: packEnd.since(packStart),
                failed: false
            ))
            return output
        }
        #endif
    }

    nonisolated static func makeModel() -> Model? {
        Model()
    }

    nonisolated static func vector(for text: String, using model: Model) -> [Float]? {
        model.vector(for: text)
    }

    @MainActor private static var cachedQueryModel: Model?
    @MainActor private static var queryModelLoadAttempted = false

    /// Embeds an ask-time query with a lazily loaded, cached model (loading the
    /// model is the expensive part; a vector is ~15 ms).
    @MainActor
    static func queryVector(for text: String) -> [Float]? {
        if !queryModelLoadAttempted {
            queryModelLoadAttempted = true
            cachedQueryModel = makeModel()
        }
        guard let model = cachedQueryModel else { return nil }
        return model.vector(for: text)
    }

    nonisolated static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Double = 0
        var normA: Double = 0
        var normB: Double = 0
        for i in a.indices {
            let x = Double(a[i])
            let y = Double(b[i])
            dot += x * y
            normA += x * x
            normB += y * y
        }
        guard normA > 0, normB > 0 else { return 0 }
        return dot / ((normA * normB).squareRoot())
    }

    /// Strips LaTeX delimiters and commands so embeddings see the prose and
    /// symbol names rather than markup.
    nonisolated static func plainText(fromLaTeX text: String) -> String {
        var result = text
        for token in ["$$", "$", "\\left", "\\right", "{", "}"] {
            result = result.replacingOccurrences(of: token, with: " ")
        }
        result = result.replacingOccurrences(
            of: #"\\[a-zA-Z]+"#,
            with: " ",
            options: .regularExpression
        )
        return result.replacingOccurrences(
            of: #"\s+"#,
            with: " ",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespaces)
    }
}

/// Process and thread clocks used by the perf-audit harness. Production
/// `LexicalDocumentIndex.build` does not call this unless the profile binary
/// installed a probe.
struct EmbedTick {
    var wallNS: UInt64
    var threadNS: UInt64
    var cpuNS: UInt64
    var userNS: UInt64
    var sysNS: UInt64

    static let zero = EmbedTick(wallNS: 0, threadNS: 0, cpuNS: 0, userNS: 0, sysNS: 0)

    static func now() -> EmbedTick {
        var wall = timespec()
        clock_gettime(CLOCK_UPTIME_RAW, &wall)
        var thread = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &thread)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = nanoseconds(usage.ru_utime)
        let sys = nanoseconds(usage.ru_stime)
        return EmbedTick(
            wallNS: nanoseconds(wall),
            threadNS: nanoseconds(thread),
            cpuNS: user &+ sys,
            userNS: user,
            sysNS: sys
        )
    }

    func since(_ start: EmbedTick) -> EmbedTick {
        EmbedTick(
            wallNS: wallNS &- start.wallNS,
            threadNS: threadNS &- start.threadNS,
            cpuNS: cpuNS &- start.cpuNS,
            userNS: userNS &- start.userNS,
            sysNS: sysNS &- start.sysNS
        )
    }

    static func qosName(_ qos: qos_class_t) -> String {
        switch qos {
        case QOS_CLASS_USER_INTERACTIVE: return "user_interactive"
        case QOS_CLASS_USER_INITIATED: return "user_initiated"
        case QOS_CLASS_DEFAULT: return "default"
        case QOS_CLASS_UTILITY: return "utility"
        case QOS_CLASS_BACKGROUND: return "background"
        default: return "unspecified"
        }
    }

    private static func nanoseconds(_ value: timespec) -> UInt64 {
        UInt64(value.tv_sec) * 1_000_000_000 + UInt64(value.tv_nsec)
    }

    private static func nanoseconds(_ value: timeval) -> UInt64 {
        UInt64(value.tv_sec) * 1_000_000_000 + UInt64(value.tv_usec) * 1_000
    }
}

struct EmbedDuration {
    var wallNS: UInt64 = 0
    var threadNS: UInt64 = 0
    var cpuNS: UInt64 = 0
    var userNS: UInt64 = 0
    var sysNS: UInt64 = 0
    var count: Int = 0

    mutating func add(_ tick: EmbedTick) {
        wallNS &+= tick.wallNS
        threadNS &+= tick.threadNS
        cpuNS &+= tick.cpuNS
        userNS &+= tick.userNS
        sysNS &+= tick.sysNS
        count += 1
    }
}

struct EmbedChunkSample {
    var characters: Int
    var tokens: Int
    var prep: EmbedTick
    var infer: EmbedTick
    /// Allocation of the Double accumulator. Separate from the token walk.
    var alloc: EmbedTick
    var pool: EmbedTick
    var pack: EmbedTick
    var failed: Bool
}

#if EMBED_PROFILE
/// Set only by the profile harness, and only around one `build` call.
final class EmbedBuildProbe {
    static var session: EmbedBuildProbe?

    let signposter = OSSignposter(subsystem: "dev.cauchy.embed-profile", category: "PointsOfInterest")
    private(set) var exclusive: [String: EmbedDuration] = [:]
    private(set) var detail: [String: EmbedDuration] = [:]
    private(set) var chunks: [EmbedChunkSample] = []
    private(set) var pageCount = 0
    var chunkCount = 0
    private(set) var modelFailed = false
    private(set) var modelIdentifier = ""
    private(set) var dimension = 0
    private(set) var revision = 0
    private(set) var maximumSequenceLength = 0
    private(set) var languages = ""
    private(set) var qos = ""
    private(set) var isMainThread = false

    func noteThread() {
        qos = EmbedTick.qosName(qos_class_self())
        isMainThread = Thread.isMainThread
    }

    func noteModel(_ embedding: NLContextualEmbedding) {
        modelIdentifier = embedding.modelIdentifier
        dimension = embedding.dimension
        revision = embedding.revision
        maximumSequenceLength = embedding.maximumSequenceLength
        languages = embedding.languages.map(\.rawValue).joined(separator: ",")
    }

    func addExclusive(_ name: String, _ start: EmbedTick, _ end: EmbedTick) {
        var duration = exclusive[name] ?? EmbedDuration()
        duration.add(end.since(start))
        exclusive[name] = duration
    }

    func addDetail(_ name: String, _ start: EmbedTick, _ end: EmbedTick) {
        var duration = detail[name] ?? EmbedDuration()
        duration.add(end.since(start))
        detail[name] = duration
    }

    func addChunk(_ sample: EmbedChunkSample) {
        chunks.append(sample)
    }

    func beginLexicalBuild() -> OSSignpostIntervalState {
        signposter.beginInterval("lexical_build")
    }

    func endLexicalBuild(_ state: OSSignpostIntervalState) {
        signposter.endInterval("lexical_build", state)
    }

    func beginModelMake() -> OSSignpostIntervalState {
        signposter.beginInterval("model_make")
    }

    func endModelMake(_ state: OSSignpostIntervalState) {
        signposter.endInterval("model_make", state)
    }

    func beginEmbedLoop() -> OSSignpostIntervalState {
        signposter.beginInterval("embed_loop")
    }

    func endEmbedLoop(_ state: OSSignpostIntervalState) {
        signposter.endInterval("embed_loop", state)
    }
}
#endif
