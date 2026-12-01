import CryptoKit
import Darwin
import Foundation
import NaturalLanguage
import os
import PDFKit

/// Throwaway measurements of LexicalDocumentIndex embedding cost.
/// Nothing here is linked into the app. Every PERF line is a value this process just timed.
@main
struct EmbedProfileMain {
    static func main() {
        exit(EmbedProfile().run())
    }
}

struct ExtractedChunk {
    var pageIndex: Int
    var text: String
    var tokenCount: Int
}

final class EmbedProfile {
    let mode: String
    let pdfURL: URL
    let runID: String
    let order: String
    let qosName: String
    private let logger = Logger(subsystem: "dev.cauchy.embed-profile", category: "PointsOfInterest")
    private var lines: [String] = []

    init() {
        var mode = "stock"
        var pdf = ""
        var run = "1"
        var order = "serial-first"
        var qos = "utility"
        var output = "/tmp/embed-profile.tsv"
        let args = CommandLine.arguments
        var index = 1
        func take() -> String? {
            guard args.indices.contains(index + 1) else { return nil }
            index += 1
            return args[index]
        }
        while index < args.count {
            switch args[index] {
            case "--mode": mode = take() ?? mode
            case "--pdf": pdf = take() ?? pdf
            case "--run": run = take() ?? run
            case "--order": order = take() ?? order
            case "--qos": qos = take() ?? qos
            case "--output": output = take() ?? output
            default: break
            }
            index += 1
        }
        self.mode = mode
        self.pdfURL = URL(fileURLWithPath: pdf)
        self.runID = run
        self.order = order
        self.qosName = qos
        self.outputURL = URL(fileURLWithPath: output)
    }

    private let outputURL: URL

    func run() -> Int32 {
        emitHost()
        emit("PERF_NOTE\tcall=NLContextualEmbedding.embeddingResult(for:language:)\tbatch=0\tper_chunk=1\tproduction_clip=1000")
        guard FileManager.default.fileExists(atPath: pdfURL.path) else {
            emit("PERF_ERROR\tmissing_pdf\t\(pdfURL.path)")
            return finish(2)
        }
        switch mode {
        case "stock":
            return finish(runStock())
        case "profile":
            #if EMBED_PROFILE
            return finish(runProfile())
            #else
            emit("PERF_ERROR\tprofile_binary_required")
            return finish(2)
            #endif
        case "concurrent":
            return finish(runConcurrent())
        case "sentence":
            return finish(runSentence())
        case "grouped":
            return finish(runGrouped())
        case "catalog":
            return finish(runCatalog())
        default:
            emit("PERF_ERROR\tunknown_mode\t\(mode)")
            return finish(2)
        }
    }

    // MARK: - Modes

    private func runStock() -> Int32 {
        let timing = onQoS {
            let start = EmbedTick.now()
            let index = LexicalDocumentIndex.build(documentURL: self.pdfURL)
            let elapsed = EmbedTick.now().since(start)
            return (index != nil, elapsed)
        }
        let prepared = timeWork { self.prepareDocument() }
        emitBuild(
            mode: "stock",
            timing: timing.value.1,
            chunks: prepared.value.chunks.count,
            pages: prepared.value.pages,
            model: "",
            dimension: 0,
            revision: 0,
            maxSeq: 0,
            languages: "",
            qos: timing.qos,
            main: timing.main
        )
        emit("PERF_PREPARE\tmode=stock\trun=\(runID)\tcpu_ms=\(ms(prepared.timing.cpuNS))\twall_ms=\(ms(prepared.timing.wallNS))\tthread_ms=\(ms(prepared.timing.threadNS))\tchunks=\(prepared.value.chunks.count)\tpages=\(prepared.value.pages)")
        emit("PERF_RSS\tbytes=\(maxRSS())")
        if !timing.value.0 || timing.value.1.cpuNS < 5_000_000_000 {
            emit("PERF_ERROR\tstock_embed_missing\tcpu_ms=\(ms(timing.value.1.cpuNS))\tindex=\(timing.value.0)")
            return 3
        }
        return 0
    }

    #if EMBED_PROFILE
    private func runProfile() -> Int32 {
        let probe = EmbedBuildProbe()
        let timed = onQoS { () -> (LexicalDocumentIndex?, EmbedTick) in
            EmbedBuildProbe.session = probe
            defer { EmbedBuildProbe.session = nil }
            let start = EmbedTick.now()
            let index = LexicalDocumentIndex.build(documentURL: self.pdfURL)
            return (index, EmbedTick.now().since(start))
        }
        guard let index = timed.value.0, !probe.modelFailed, !probe.chunks.isEmpty else {
            emit("PERF_ERROR\tprofile_embed_missing\tchunks=\(probe.chunks.count)\tmodel_failed=\(probe.modelFailed)")
            return 3
        }
        emitBuild(
            mode: "profile",
            timing: timed.value.1,
            chunks: probe.chunkCount,
            pages: probe.pageCount,
            model: probe.modelIdentifier,
            dimension: probe.dimension,
            revision: probe.revision,
            maxSeq: probe.maximumSequenceLength,
            languages: probe.languages,
            qos: timed.qos,
            main: timed.main
        )
        for name in probe.exclusive.keys.sorted() {
            emitPhase(name: name, kind: "exclusive", duration: probe.exclusive[name] ?? EmbedDuration())
        }
        for name in probe.detail.keys.sorted() {
            emitPhase(name: name, kind: "detail", duration: probe.detail[name] ?? EmbedDuration())
        }
        var prep = EmbedTick.zero
        var infer = EmbedTick.zero
        var alloc = EmbedTick.zero
        var pool = EmbedTick.zero
        var pack = EmbedTick.zero
        var inferCPUs: [Double] = []
        for (index, sample) in probe.chunks.enumerated() {
            prep = addTicks(prep, sample.prep)
            infer = addTicks(infer, sample.infer)
            alloc = addTicks(alloc, sample.alloc)
            pool = addTicks(pool, sample.pool)
            pack = addTicks(pack, sample.pack)
            inferCPUs.append(Double(sample.infer.cpuNS) / 1_000_000)
            emit("PERF_CHUNK\tmode=profile\trun=\(runID)\tindex=\(index)\tchars=\(sample.characters)\ttokens=\(sample.tokens)\tfailed=\(sample.failed ? 1 : 0)\tprep_cpu_ms=\(ms(sample.prep.cpuNS))\tinfer_cpu_ms=\(ms(sample.infer.cpuNS))\talloc_cpu_ms=\(ms(sample.alloc.cpuNS))\tpool_cpu_ms=\(ms(sample.pool.cpuNS))\tpack_cpu_ms=\(ms(sample.pack.cpuNS))\tprep_thread_ms=\(ms(sample.prep.threadNS))\tinfer_thread_ms=\(ms(sample.infer.threadNS))\talloc_thread_ms=\(ms(sample.alloc.threadNS))\tpool_thread_ms=\(ms(sample.pool.threadNS))\tpack_thread_ms=\(ms(sample.pack.threadNS))\tinfer_wall_ms=\(ms(sample.infer.wallNS))\tinfer_user_ms=\(ms(sample.infer.userNS))\tinfer_sys_ms=\(ms(sample.infer.sysNS))")
        }
        emitTickSum("prep", prep)
        emitTickSum("infer", infer)
        emitTickSum("alloc", alloc)
        emitTickSum("pool", pool)
        emitTickSum("pack", pack)
        let childCPU = prep.cpuNS &+ infer.cpuNS &+ alloc.cpuNS &+ pool.cpuNS &+ pack.cpuNS
        let embedCPU = probe.exclusive["embed_loop"]?.cpuNS ?? 0
        let embedGap = Int64(bitPattern: embedCPU) - Int64(bitPattern: childCPU)
        emit("PERF_GAP\trun=\(runID)\tname=embed_loop_minus_chunks\tcpu_ms=\(String(format: "%.3f", Double(embedGap) / 1_000_000))")
        let modelCPU = probe.exclusive["model_make"]?.cpuNS ?? 0
        let detailCPU = (probe.detail["model_init"]?.cpuNS ?? 0)
            &+ (probe.detail["model_assets"]?.cpuNS ?? 0)
            &+ (probe.detail["model_load"]?.cpuNS ?? 0)
        let modelGap = Int64(bitPattern: modelCPU) - Int64(bitPattern: detailCPU)
        emit("PERF_GAP\trun=\(runID)\tname=model_make_minus_detail\tcpu_ms=\(String(format: "%.3f", Double(modelGap) / 1_000_000))")
        let exclusiveCPU = probe.exclusive.values.reduce(UInt64(0)) { $0 &+ $1.cpuNS }
        let buildCPU = timed.value.1.cpuNS
        let unaccounted = Int64(bitPattern: buildCPU) - Int64(bitPattern: exclusiveCPU)
        emit("PERF_ACCOUNT\trun=\(runID)\texclusive_cpu_ms=\(ms(exclusiveCPU))\tbuild_cpu_ms=\(ms(buildCPU))\tunaccounted_cpu_ms=\(String(format: "%.3f", Double(unaccounted) / 1_000_000))\taccounted_pct=\(String(format: "%.2f", 100 * Double(exclusiveCPU) / Double(max(buildCPU, 1))))")
        if let first = probe.chunks.first {
            emit("PERF_WARMUP\trun=\(runID)\tindex=0\tchars=\(first.characters)\ttokens=\(first.tokens)\tinfer_cpu_ms=\(ms(first.infer.cpuNS))\tinfer_wall_ms=\(ms(first.infer.wallNS))\tchunk_cpu_ms=\(ms(first.prep.cpuNS &+ first.infer.cpuNS &+ first.alloc.cpuNS &+ first.pool.cpuNS &+ first.pack.cpuNS))")
        }
        if probe.chunks.count > 1 {
            let steady = probe.chunks.dropFirst().reduce(UInt64(0)) { $0 &+ $1.infer.cpuNS }
            emit("PERF_STEADY\trun=\(runID)\tchunks=\(probe.chunks.count - 1)\tinfer_cpu_ms=\(ms(steady))")
        }
        emit("PERF_DIST\trun=\(runID)\tmetric=infer_cpu\tmin_ms=\(fmt(percentile(inferCPUs, 0)))\tp50_ms=\(fmt(percentile(inferCPUs, 0.50)))\tp95_ms=\(fmt(percentile(inferCPUs, 0.95)))\tmax_ms=\(fmt(percentile(inferCPUs, 1)))")
        let capped = probe.chunks.filter { probe.maximumSequenceLength > 0 && $0.tokens >= probe.maximumSequenceLength }.count
        emit("PERF_NOTE\trun=\(runID)\ttokens_at_cap=\(capped)\tmax_seq=\(probe.maximumSequenceLength)\tchunk_samples=\(probe.chunks.count)\tchunk_count=\(probe.chunkCount)")
        emitDigest(index)
        emitMicrobench(chunkCount: probe.chunkCount, dimension: probe.dimension)
        emit("PERF_RSS\tbytes=\(maxRSS())")
        let preparedCount = prepareDocument().chunks.count
        if preparedCount != probe.chunkCount {
            emit("PERF_NOTE\tchunk_count_mismatch\tprepare=\(preparedCount)\tprofile=\(probe.chunkCount)")
        }
        return 0
    }
    #endif

    private func runConcurrent() -> Int32 {
        let prepared = prepareDocument()
        guard !prepared.chunks.isEmpty else {
            emit("PERF_ERROR\tno_chunks")
            return 3
        }
        let texts = prepared.chunks.map(\.text)
        let result = onQoS { () -> Int32 in
            if self.order == "concurrent-first" {
                let concurrent = self.embedConcurrent(texts: texts, workers: ProcessInfo.processInfo.activeProcessorCount)
                let serial = self.embedSerial(texts: texts)
                self.emitPair(serial: serial, concurrent: concurrent, texts: texts)
            } else {
                let serial = self.embedSerial(texts: texts)
                let concurrent = self.embedConcurrent(texts: texts, workers: ProcessInfo.processInfo.activeProcessorCount)
                self.emitPair(serial: serial, concurrent: concurrent, texts: texts)
            }
            let warm = self.embedConcurrent(texts: texts, workers: max(1, ProcessInfo.processInfo.activeProcessorCount - 1))
            self.emitProto(
                mode: "concurrent",
                part: "concurrent_warm_fewer_workers",
                timing: warm.embed,
                chunks: texts.count,
                extra: "workers=\(max(1, ProcessInfo.processInfo.activeProcessorCount - 1))\tnils=\(warm.nils)"
            )
            return warm.nils == texts.count ? 3 : 0
        }
        emit("PERF_NOTE\tqos=\(result.qos)\tmain=\(result.main ? 1 : 0)\torder=\(order)\tchunks=\(texts.count)")
        emit("PERF_RSS\tbytes=\(maxRSS())")
        return result.value
    }

    private func runSentence() -> Int32 {
        let prepared = prepareDocument()
        let texts = prepared.chunks.map(\.text)
        guard !texts.isEmpty else {
            emit("PERF_ERROR\tno_chunks")
            return 3
        }
        let timed = onQoS { () -> (EmbedTick, Int, Int, Int32) in
            let start = EmbedTick.now()
            guard let sentence = NLEmbedding.sentenceEmbedding(for: .english) else {
                return (EmbedTick.now().since(start), 0, 0, 4)
            }
            var embedded = 0
            for text in texts {
                if sentence.vector(for: String(text.prefix(SentenceEmbedder.maxInputCharacters))) != nil {
                    embedded += 1
                }
            }
            return (EmbedTick.now().since(start), sentence.dimension, embedded, 0)
        }
        if timed.value.3 != 0 {
            emit("PERF_ERROR\tsentence_embedding_unavailable")
            return 4
        }
        emitProto(
            mode: "sentence",
            part: "sentence_load_and_embed",
            timing: timed.value.0,
            chunks: prepared.chunks.count,
            extra: "embedded=\(timed.value.2)\tdim=\(timed.value.1)\tpages=\(prepared.pages)"
        )
        emitSynthetic()
        emit("PERF_RSS\tbytes=\(maxRSS())")
        return 0
    }

    private func runGrouped() -> Int32 {
        let prepared = prepareDocument()
        let chunks = prepared.chunks
        guard !chunks.isEmpty else {
            emit("PERF_ERROR\tno_chunks")
            return 3
        }
        let plans: [(String, [String], Int, Bool)] = [
            ("chunks1000", chunks.map(\.text), SentenceEmbedder.maxInputCharacters, false),
            ("floatpool", chunks.map(\.text), SentenceEmbedder.maxInputCharacters, true),
            ("merge1600", merge(chunks, target: 1_600, perPage: false), 1_600, false),
            ("merge3200", merge(chunks, target: 3_200, perPage: false), 3_200, false),
            ("page", merge(chunks, target: 20_000, perPage: true), 20_000, false)
        ]
        let rotation = ((Int(runID) ?? 1) - 1) % plans.count
        let ordered = Array(plans[rotation...]) + Array(plans[..<rotation])
        let result = onQoS { () -> Int32 in
            guard let model = SentenceEmbedder.makeModel() else {
                self.emit("PERF_ERROR\tmodel_unavailable")
                return 3
            }
            let warm = EmbedTick.now()
            _ = model.vector(for: "warmup sentence for the grouped passes")
            let warmElapsed = EmbedTick.now().since(warm)
            self.emit("PERF_PROTO\tmode=grouped\trun=\(self.runID)\tpart=warmup\tcpu_ms=\(self.ms(warmElapsed.cpuNS))\twall_ms=\(self.ms(warmElapsed.wallNS))\tthread_ms=\(self.ms(warmElapsed.threadNS))")
            var baseline: [[Float]?] = []
            var floated: [[Float]?] = []
            for plan in ordered {
                let started = EmbedTick.now()
                var tokenSum = 0
                var tokenMax = 0
                var charSum = 0
                var nils = 0
                var vectors: [[Float]?] = []
                vectors.reserveCapacity(plan.1.count)
                for text in plan.1 {
                    charSum += min(text.count, plan.2)
                    let vector: [Float]?
                    if plan.3 {
                        vector = model.vectorFloatPool(for: text)
                    } else {
                        vector = model.vector(for: text, characterLimit: plan.2)
                    }
                    tokenSum += model.lastTokenCount
                    tokenMax = max(tokenMax, model.lastTokenCount)
                    if vector == nil { nils += 1 }
                    vectors.append(vector)
                }
                let elapsed = EmbedTick.now().since(started)
                self.emitProto(
                    mode: "grouped",
                    part: plan.0,
                    timing: elapsed,
                    chunks: plan.1.count,
                    extra: "limit=\(plan.2)\ttoken_sum=\(tokenSum)\ttoken_max=\(tokenMax)\tchar_sum=\(charSum)\tnils=\(nils)\tfloat=\(plan.3 ? 1 : 0)"
                )
                if plan.0 == "chunks1000" { baseline = vectors }
                if plan.0 == "floatpool" { floated = vectors }
            }
            if !baseline.isEmpty, baseline.count == floated.count, let queryModel = SentenceEmbedder.makeModel(),
               let query = queryModel.vector(for: "definition of continuity") {
                let diff = self.maxAbs(baseline, floated)
                let same = self.topIDs(baseline, query: query, k: 10) == self.topIDs(floated, query: query, k: 10)
                self.emit("PERF_COMPARE\tmode=grouped\trun=\(self.runID)\tpart=floatpool\tmax_abs=\(String(format: "%.8f", diff))\ttop10_same=\(same ? 1 : 0)\thash_double=\(self.vectorHash(baseline))\thash_float=\(self.vectorHash(floated))")
            }
            return 0
        }
        emit("PERF_NOTE\tqos=\(result.qos)\tmain=\(result.main ? 1 : 0)\trotation=\(rotation % plans.count)")
        emit("PERF_RSS\tbytes=\(maxRSS())")
        return result.value
    }

    private func runCatalog() -> Int32 {
        emit("PERF_NOTE\tapi=NLContextualEmbedding\tentry=embeddingResult(for:language:)\tbatch_api=none")
        if let english = NLContextualEmbedding(language: .english) {
            emitModel("language_english", english)
        } else {
            emit("PERF_ERROR\tno_english_contextual_embedding")
            return 3
        }
        if let latin = NLContextualEmbedding(script: .latin) {
            emitModel("script_latin", latin)
        }
        var seen = Set<String>()
        let queries: [(String, [NLContextualEmbeddingKey: Any])] = [
            ("languages_raw", [NLContextualEmbeddingKey.languages: [NLLanguage.english.rawValue]]),
            ("languages", [NLContextualEmbeddingKey.languages: [NLLanguage.english]]),
            ("scripts_raw", [NLContextualEmbeddingKey.scripts: [NLScript.latin.rawValue]]),
            ("scripts", [NLContextualEmbeddingKey.scripts: [NLScript.latin]])
        ]
        for query in queries {
            let models = NLContextualEmbedding.contextualEmbeddings(forValues: query.1)
            emit("PERF_NOTE\tcatalog=\(query.0)\tcount=\(models.count)")
            for model in models where seen.insert(model.modelIdentifier).inserted {
                emitModel("listed_\(query.0)", model)
            }
        }
        if let sentence = NLEmbedding.sentenceEmbedding(for: .english) {
            emit("PERF_MODEL\ttag=sentence\tid=NLEmbedding.sentenceEmbedding\tdim=\(sentence.dimension)\trevision=\(sentence.revision)\tmax_seq=\tlanguages=\(sentence.language?.rawValue ?? "")\tassets=1")
        } else {
            emit("PERF_MODEL\ttag=sentence\tid=NLEmbedding.sentenceEmbedding\tdim=\trevision=\tmax_seq=\tlanguages=\tassets=0")
        }
        let loads = onQoS { () -> [EmbedTick] in
            (0..<3).map { _ in
                let start = EmbedTick.now()
                _ = SentenceEmbedder.makeModel()
                return EmbedTick.now().since(start)
            }
        }
        for (index, timing) in loads.value.enumerated() {
            emit("PERF_MICRO\tpart=make_model\tindex=\(index + 1)\tcpu_ms=\(ms(timing.cpuNS))\twall_ms=\(ms(timing.wallNS))\tthread_ms=\(ms(timing.threadNS))")
        }
        if loads.value.allSatisfy({ $0.cpuNS == 0 }) && loads.value[0].wallNS < 1_000_000 {
            // A free model still has to exist. Wall under 1 ms three times means makeModel returned immediately nil.
        }
        guard SentenceEmbedder.makeModel() != nil else {
            emit("PERF_ERROR\tmake_model_nil")
            return 3
        }
        timeAlternateModels()
        emit("PERF_RSS\tbytes=\(maxRSS())")
        return 0
    }

    // MARK: - Embedding prototypes

    private struct EmbedPass {
        var load: EmbedTick
        var embed: EmbedTick
        var total: EmbedTick
        var vectors: [[Float]?]
        var nils: Int
        var workers: Int
    }

    private func embedSerial(texts: [String]) -> EmbedPass {
        let start = EmbedTick.now()
        let model = SentenceEmbedder.makeModel()
        let loaded = EmbedTick.now()
        var vectors: [[Float]?] = []
        var nils = 0
        vectors.reserveCapacity(texts.count)
        if let model {
            for text in texts {
                let vector = model.vector(for: text)
                if vector == nil { nils += 1 }
                vectors.append(vector)
            }
        } else {
            nils = texts.count
            vectors = Array(repeating: nil, count: texts.count)
        }
        let end = EmbedTick.now()
        return EmbedPass(
            load: loaded.since(start),
            embed: end.since(loaded),
            total: end.since(start),
            vectors: vectors,
            nils: nils,
            workers: 1
        )
    }

    private func embedConcurrent(texts: [String], workers: Int) -> EmbedPass {
        let workerCount = max(1, workers)
        let slots = VectorSlots(count: texts.count)
        let work = WorkQueue(texts)
        let loaded = DispatchGroup()
        let done = DispatchGroup()
        let condition = NSCondition()
        var go = false
        let start = EmbedTick.now()
        for _ in 0..<workerCount {
            loaded.enter()
            done.enter()
            DispatchQueue.global(qos: .utility).async {
                _ = pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0)
                let model = SentenceEmbedder.makeModel()
                loaded.leave()
                condition.lock()
                while !go {
                    condition.wait()
                }
                condition.unlock()
                if let model {
                    while let item = work.take() {
                        slots.set(item.index, model.vector(for: item.text))
                    }
                }
                done.leave()
            }
        }
        loaded.wait()
        let mid = EmbedTick.now()
        condition.lock()
        go = true
        condition.broadcast()
        condition.unlock()
        done.wait()
        let end = EmbedTick.now()
        let vectors = slots.snapshot()
        return EmbedPass(
            load: mid.since(start),
            embed: end.since(mid),
            total: end.since(start),
            vectors: vectors,
            nils: vectors.filter { $0 == nil }.count,
            workers: workerCount
        )
    }

    private func emitPair(serial: EmbedPass, concurrent: EmbedPass, texts: [String]) {
        emitProto(mode: "concurrent", part: "serial_total", timing: serial.total, chunks: texts.count, extra: "workers=1\tnils=\(serial.nils)\thash=\(vectorHash(serial.vectors))")
        emitProto(mode: "concurrent", part: "serial_load", timing: serial.load, chunks: texts.count, extra: "workers=1")
        emitProto(mode: "concurrent", part: "serial_embed", timing: serial.embed, chunks: texts.count, extra: "workers=1\tnils=\(serial.nils)")
        emitProto(mode: "concurrent", part: "concurrent_total", timing: concurrent.total, chunks: texts.count, extra: "workers=\(concurrent.workers)\tnils=\(concurrent.nils)\thash=\(vectorHash(concurrent.vectors))")
        emitProto(mode: "concurrent", part: "concurrent_load", timing: concurrent.load, chunks: texts.count, extra: "workers=\(concurrent.workers)")
        emitProto(mode: "concurrent", part: "concurrent_embed", timing: concurrent.embed, chunks: texts.count, extra: "workers=\(concurrent.workers)\tnils=\(concurrent.nils)")
        let diff = maxAbs(serial.vectors, concurrent.vectors)
        let query = SentenceEmbedder.makeModel()?.vector(for: "definition of continuity")
        let same: Bool
        if let query {
            same = topIDs(serial.vectors, query: query, k: 10) == topIDs(concurrent.vectors, query: query, k: 10)
        } else {
            same = false
        }
        emit("PERF_COMPARE\tmode=concurrent\trun=\(runID)\tpart=serial_vs_concurrent\tmax_abs=\(String(format: "%.8f", diff))\ttop10_same=\(same ? 1 : 0)\thash_serial=\(vectorHash(serial.vectors))\thash_concurrent=\(vectorHash(concurrent.vectors))\torder=\(order)")
        if serial.nils == texts.count || concurrent.nils == texts.count {
            emit("PERF_ERROR\tconcurrent_embed_missing\tserial_nils=\(serial.nils)\tconcurrent_nils=\(concurrent.nils)")
        }
    }

    private func timeAlternateModels() {
        guard let english = SentenceEmbedder.makeModel() else { return }
        let englishID = english.modelIdentifier
        let prepared = prepareDocument()
        let texts = prepared.chunks.map(\.text)
        guard !texts.isEmpty else { return }
        var seen: Set<String> = [englishID]
        let candidates = NLContextualEmbedding.contextualEmbeddings(forValues: [
            NLContextualEmbeddingKey.languages: [NLLanguage.english.rawValue]
        ]) + NLContextualEmbedding.contextualEmbeddings(forValues: [
            NLContextualEmbeddingKey.scripts: [NLScript.latin.rawValue]
        ])
        for candidate in candidates where seen.insert(candidate.modelIdentifier).inserted {
            guard candidate.hasAvailableAssets, (try? candidate.load()) != nil else {
                emit("PERF_NOTE\talt_skip\tid=\(candidate.modelIdentifier)\tassets=\(candidate.hasAvailableAssets ? 1 : 0)")
                continue
            }
            let start = EmbedTick.now()
            var embedded = 0
            for text in texts {
                let clipped = String(text.prefix(SentenceEmbedder.maxInputCharacters))
                if (try? candidate.embeddingResult(for: clipped, language: .english)) != nil {
                    embedded += 1
                }
            }
            let elapsed = EmbedTick.now().since(start)
            emitProto(
                mode: "catalog",
                part: "alt_model",
                timing: elapsed,
                chunks: texts.count,
                extra: "id=\(candidate.modelIdentifier)\tdim=\(candidate.dimension)\trevision=\(candidate.revision)\tmax_seq=\(candidate.maximumSequenceLength)\tembedded=\(embedded)\twork=embeddingResult_only"
            )
        }
    }

    private func emitSynthetic() {
        let query = "definition of continuity"
        let relevant = "A function is continuous at a point when the limit of its values equals the function value at that point. This is the definition of continuity."
        let distractor = "A group is a set with an associative operation, an identity, and inverses. This definition concerns algebra and does not describe continuity."
        if let model = SentenceEmbedder.makeModel(),
           let q = model.vector(for: query),
           let good = model.vector(for: relevant),
           let bad = model.vector(for: distractor) {
            let goodScore = SentenceEmbedder.cosineSimilarity(q, good)
            let badScore = SentenceEmbedder.cosineSimilarity(q, bad)
            emit("PERF_SYNTHETIC\tmodel=contextual\trelevant=\(fmt(goodScore))\tdistractor=\(fmt(badScore))\twinner=\(goodScore >= badScore ? "relevant" : "distractor")")
        } else {
            emit("PERF_SYNTHETIC\tmodel=contextual\twinner=unavailable")
        }
        if let sentence = NLEmbedding.sentenceEmbedding(for: .english),
           let q = sentence.vector(for: query),
           let good = sentence.vector(for: relevant),
           let bad = sentence.vector(for: distractor) {
            let goodScore = cosine(q, good)
            let badScore = cosine(q, bad)
            emit("PERF_SYNTHETIC\tmodel=sentence\trelevant=\(fmt(goodScore))\tdistractor=\(fmt(badScore))\twinner=\(goodScore >= badScore ? "relevant" : "distractor")")
        } else {
            emit("PERF_SYNTHETIC\tmodel=sentence\twinner=unavailable")
        }
    }

    #if EMBED_PROFILE
    private func emitDigest(_ index: LexicalDocumentIndex) {
        let queries = [
            "What is the main theorem?",
            "State the definition used in the proof.",
            "Which assumptions does the argument require?"
        ]
        guard let model = SentenceEmbedder.makeModel() else {
            emit("PERF_DIGEST\trun=\(runID)\tquery=\tsha256=\tpassages=0")
            return
        }
        for query in queries {
            let vector = model.vector(for: query)
            let passages = index.passages(matching: query, queryVector: vector, limit: 5, excludingPage: nil)
            let digest = sha256(passages.joined(separator: "\n"))
            let preview = passages.map { clip($0, 80) }.joined(separator: " || ")
            emit("PERF_DIGEST\trun=\(runID)\tquery=\(clip(query, 80))\tsha256=\(digest)\tpassages=\(passages.count)\tpreview=\(preview)")
        }
    }

    private func emitMicrobench(chunkCount: Int, dimension: Int) {
        guard chunkCount > 0, dimension > 0 else { return }
        var values = [Float](repeating: 0.25, count: chunkCount * dimension)
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cauchy-embed-profile-\(runID).bin")
        let write = timeWork {
            values.withUnsafeBytes { raw in
                try? Data(raw).write(to: url, options: .atomic)
            }
        }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        try? FileManager.default.removeItem(at: url)
        emit("PERF_MICRO\tpart=cache_write_standin\trun=\(runID)\tcpu_ms=\(ms(write.timing.cpuNS))\twall_ms=\(ms(write.timing.wallNS))\tbytes=\(bytes)\tnote=not_in_production_build")
        var acc = 0.0
        let norm = timeWork {
            for row in 0..<chunkCount {
                var norm = 0.0
                let base = row * dimension
                for offset in 0..<dimension {
                    let value = Double(values[base + offset])
                    norm += value * value
                }
                acc += norm.squareRoot()
            }
        }
        emit("PERF_MICRO\tpart=l2_normalize_standin\trun=\(runID)\tcpu_ms=\(ms(norm.timing.cpuNS))\twall_ms=\(ms(norm.timing.wallNS))\tacc=\(fmt(acc))\tnote=production_build_does_not_normalize")
    }
    #endif

    // MARK: - Document prep

    private func prepareDocument() -> (pages: Int, chunks: [ExtractedChunk]) {
        guard let document = PDFDocument(url: pdfURL) else { return (0, []) }
        var chunks: [ExtractedChunk] = []
        for pageIndex in 0..<document.pageCount {
            guard let text = document.page(at: pageIndex)?.string else { continue }
            var sourceCursor = 0
            for chunkText in LexicalDocumentIndex.chunkTexts(from: text) {
                let location = LexicalDocumentIndex.sourceLocation(
                    for: chunkText,
                    in: text,
                    pageIndex: pageIndex,
                    after: sourceCursor
                )
                if let location { sourceCursor = location.endOffset }
                let tokens = LexicalDocumentIndex.tokenize(chunkText)
                guard tokens.count >= 8 else { continue }
                var frequencies: [String: Int] = [:]
                for token in tokens {
                    frequencies[token, default: 0] += 1
                }
                if frequencies.isEmpty { continue }
                chunks.append(ExtractedChunk(pageIndex: pageIndex, text: chunkText, tokenCount: tokens.count))
            }
        }
        return (document.pageCount, chunks)
    }

    private func merge(_ chunks: [ExtractedChunk], target: Int, perPage: Bool) -> [String] {
        var result: [String] = []
        var current = ""
        var page = -1
        func flush() {
            if !current.isEmpty {
                result.append(current)
                current = ""
            }
        }
        for chunk in chunks {
            let pageBreak = perPage && page >= 0 && chunk.pageIndex != page
            let tooLong = !current.isEmpty && current.count + 1 + chunk.text.count > target
            if pageBreak || tooLong { flush() }
            page = chunk.pageIndex
            current = current.isEmpty ? chunk.text : current + "\n" + chunk.text
        }
        flush()
        return result
    }

    // MARK: - Host and timing

    private func emitHost() {
        let info = ProcessInfo.processInfo
        let version = info.operatingSystemVersion
        emit("PERF_HOST\tmodel=\(sysctlString("hw.model"))\tcpu=\(sysctlString("machdep.cpu.brand_string"))\tncpu=\(sysctlInt("hw.ncpu"))\tactive=\(info.activeProcessorCount)\tmem_bytes=\(info.physicalMemory)\tos=\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)\tarch=\(sysctlString("hw.machine"))\tmode=\(mode)\trun=\(runID)\tqos_requested=\(qosName)")
        let bytes = (try? FileManager.default.attributesOfItem(atPath: pdfURL.path)[.size] as? NSNumber)?.intValue ?? 0
        emit("PERF_PDF\tpath=\(pdfURL.lastPathComponent)\tbytes=\(bytes)\tsha256=\(fileSHA256(pdfURL))")
    }

    private struct QoSResult<T> {
        var value: T
        var qos: String
        var main: Bool
    }

    private func onQoS<T>(_ body: () -> T) -> QoSResult<T> {
        let queue = DispatchQueue(label: "dev.cauchy.embed-profile", qos: qosName == "user-initiated" ? .userInitiated : .utility)
        let box = QoSBox<T>()
        queue.sync {
            let qos: qos_class_t = self.qosName == "user-initiated" ? QOS_CLASS_USER_INITIATED : QOS_CLASS_UTILITY
            _ = pthread_set_qos_class_self_np(qos, 0)
            box.qos = EmbedTick.qosName(qos_class_self())
            box.main = Thread.isMainThread
            box.value = body()
        }
        return QoSResult(value: box.value!, qos: box.qos, main: box.main)
    }

    private func timeWork<T>(_ body: () -> T) -> (value: T, timing: EmbedTick) {
        let start = EmbedTick.now()
        let value = body()
        return (value, EmbedTick.now().since(start))
    }

    // MARK: - Lines

    private func emitBuild(
        mode: String,
        timing: EmbedTick,
        chunks: Int,
        pages: Int,
        model: String,
        dimension: Int,
        revision: Int,
        maxSeq: Int,
        languages: String,
        qos: String,
        main: Bool
    ) {
        emit("PERF_BUILD\tmode=\(mode)\trun=\(runID)\tcpu_ms=\(ms(timing.cpuNS))\twall_ms=\(ms(timing.wallNS))\tthread_ms=\(ms(timing.threadNS))\tuser_ms=\(ms(timing.userNS))\tsys_ms=\(ms(timing.sysNS))\tchunks=\(chunks)\tpages=\(pages)\tmodel=\(model)\tdim=\(dimension)\trevision=\(revision)\tmax_seq=\(maxSeq)\tlanguages=\(languages)\tqos=\(qos)\tmain=\(main ? 1 : 0)")
    }

    private func emitPhase(name: String, kind: String, duration: EmbedDuration) {
        emit("PERF_PHASE\tmode=profile\trun=\(runID)\tname=\(name)\tkind=\(kind)\tcount=\(duration.count)\tcpu_ms=\(ms(duration.cpuNS))\twall_ms=\(ms(duration.wallNS))\tthread_ms=\(ms(duration.threadNS))\tuser_ms=\(ms(duration.userNS))\tsys_ms=\(ms(duration.sysNS))")
        let line = "phase \(name) \(kind) cpu_ms=\(ms(duration.cpuNS)) wall_ms=\(ms(duration.wallNS)) thread_ms=\(ms(duration.threadNS))"
        logger.notice("\(line, privacy: .public)")
    }

    private func emitTickSum(_ name: String, _ tick: EmbedTick) {
        emit("PERF_CHUNKSUM\trun=\(runID)\tname=\(name)\tcpu_ms=\(ms(tick.cpuNS))\twall_ms=\(ms(tick.wallNS))\tthread_ms=\(ms(tick.threadNS))\tuser_ms=\(ms(tick.userNS))\tsys_ms=\(ms(tick.sysNS))")
    }

    private func emitProto(mode: String, part: String, timing: EmbedTick, chunks: Int, extra: String) {
        emit("PERF_PROTO\tmode=\(mode)\trun=\(runID)\tpart=\(part)\tcpu_ms=\(ms(timing.cpuNS))\twall_ms=\(ms(timing.wallNS))\tthread_ms=\(ms(timing.threadNS))\tuser_ms=\(ms(timing.userNS))\tsys_ms=\(ms(timing.sysNS))\tchunks=\(chunks)\t\(extra)")
    }

    private func emitModel(_ tag: String, _ model: NLContextualEmbedding) {
        let languages = model.languages.map(\.rawValue).joined(separator: ",")
        emit("PERF_MODEL\ttag=\(tag)\tid=\(model.modelIdentifier)\tdim=\(model.dimension)\trevision=\(model.revision)\tmax_seq=\(model.maximumSequenceLength)\tlanguages=\(languages)\tassets=\(model.hasAvailableAssets ? 1 : 0)")
    }

    private func emit(_ line: String) {
        print(line)
        fflush(stdout)
        lines.append(line)
    }

    private func finish(_ code: Int32) -> Int32 {
        let text = lines.joined(separator: "\n") + "\n"
        try? FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: outputURL, atomically: true, encoding: .utf8)
        return code
    }

    private func ms(_ value: UInt64) -> String {
        String(format: "%.3f", Double(value) / 1_000_000)
    }

    private func fmt(_ value: Double) -> String {
        String(format: "%.4f", value)
    }

    private func addTicks(_ lhs: EmbedTick, _ rhs: EmbedTick) -> EmbedTick {
        EmbedTick(
            wallNS: lhs.wallNS &+ rhs.wallNS,
            threadNS: lhs.threadNS &+ rhs.threadNS,
            cpuNS: lhs.cpuNS &+ rhs.cpuNS,
            userNS: lhs.userNS &+ rhs.userNS,
            sysNS: lhs.sysNS &+ rhs.sysNS
        )
    }

    private func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        if p <= 0 { return sorted[0] }
        if p >= 1 { return sorted[sorted.count - 1] }
        let rank = Int((Double(sorted.count) * p).rounded(.up)) - 1
        return sorted[max(0, min(sorted.count - 1, rank))]
    }

    private func maxAbs(_ lhs: [[Float]?], _ rhs: [[Float]?]) -> Float {
        var peak: Float = 0
        guard lhs.count == rhs.count else { return .greatestFiniteMagnitude }
        for (left, right) in zip(lhs, rhs) {
            guard let left, let right, left.count == right.count else {
                return .greatestFiniteMagnitude
            }
            for (a, b) in zip(left, right) {
                peak = max(peak, abs(a - b))
            }
        }
        return peak
    }

    private func topIDs(_ vectors: [[Float]?], query: [Float], k: Int) -> [Int] {
        vectors.enumerated().map { item in
            let score = item.element.map { SentenceEmbedder.cosineSimilarity(query, $0) } ?? -1
            return (item.offset, score)
        }
        .sorted { $0.1 > $1.1 }
        .prefix(k)
        .map(\.0)
    }

    private func vectorHash(_ vectors: [[Float]?]) -> String {
        var hasher = SHA256()
        var count = UInt32(vectors.count).littleEndian
        withUnsafeBytes(of: &count) { hasher.update(bufferPointer: $0) }
        for vector in vectors {
            let values = vector ?? []
            var n = UInt32(values.count).littleEndian
            withUnsafeBytes(of: &n) { hasher.update(bufferPointer: $0) }
            values.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        }
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func fileSHA256(_ url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
        if flat.count <= limit { return flat }
        return String(flat.prefix(limit))
    }

    private func cosine(_ lhs: [Double], _ rhs: [Double]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
        var dot = 0.0
        var left = 0.0
        var right = 0.0
        for index in lhs.indices {
            dot += lhs[index] * rhs[index]
            left += lhs[index] * lhs[index]
            right += rhs[index] * rhs[index]
        }
        guard left > 0, right > 0 else { return 0 }
        return dot / ((left * right).squareRoot())
    }

    private func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "" }
        return String(cString: buffer)
    }

    private func sysctlInt(_ name: String) -> Int32 {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        sysctlbyname(name, &value, &size, nil, 0)
        return value
    }

    private func maxRSS() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return usage.ru_maxrss
    }
}

private final class QoSBox<T> {
    var value: T?
    var qos = ""
    var main = false
}

private final class WorkQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var next = 0
    private let texts: [String]

    init(_ texts: [String]) {
        self.texts = texts
    }

    func take() -> (index: Int, text: String)? {
        lock.lock()
        defer { lock.unlock() }
        guard next < texts.count else { return nil }
        let index = next
        next += 1
        return (index, texts[index])
    }
}

private final class VectorSlots: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [[Float]?]

    init(count: Int) {
        values = Array(repeating: nil, count: count)
    }

    func set(_ index: Int, _ vector: [Float]?) {
        lock.lock()
        values[index] = vector
        lock.unlock()
    }

    func snapshot() -> [[Float]?] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
