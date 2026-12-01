# Lexical embedding build, measured

Host: GitHub Actions `xcode-27`, VirtualMac2,1, Apple M1 (Virtual), 3 cores, 7.5 GB, macOS 27.0.1, arm64. Swift 6.4, Xcode 27.1, SDK macosx 27.0. Release (`-O`).

Document: arXiv 2609.00233, 82 pages, 735,593 bytes, sha256 `7004eacb399e7f4e28b8214a7ad24e0cb4c72c222c7776a127ebbb5628608815`, 326 chunks.

Workflow: `.github/workflows/perf-audit.yml` on `perf-audit/embeddings-profile`, commit `e0a9cdd`.

- Measurement: [run 46633068813](https://github.com/jerrydjin/cauchy/actions/runs/46633068813), conclusion success. The median of 3 is inside this one run. Artifact `embed-profile-logs`.
- An earlier push, [run 46632053430](https://github.com/jerrydjin/cauchy/actions/runs/46632053430), failed at compile and has no timings.

CPU is `getrusage` user+system around `LexicalDocumentIndex.build`. Wall is `CLOCK_UPTIME_RAW`. Thread is `CLOCK_THREAD_CPUTIME_ID`. `/usr/bin/time -l` includes a later prepare pass and is listed separately. The stock binary is the production `build()` with `EMBED_PROFILE` off. The profile binary adds the phase clocks.

## Why the build costs about 20 s

Stock `LexicalDocumentIndex.build`, utility QoS, median of runs 1–3:

- CPU **20,268 ms**
- wall **19,605 ms**
- 326 chunks, 82 pages, one model, one `embeddingResult` per chunk

The buckets below are the profile run whose CPU is the median of the three profile runs (run 1, 21,261 ms). Exclusive phases sum to 21,228 ms, **99.84%** of that build. The profile binary is about 5% more CPU than stock because of the clocks. The split is the same shape.

Two halves of `embed_loop` (20,451 ms, 96.19% of the profiled build):

1. **Inference, 10,801 ms, 50.80%.** One `NLContextualEmbedding.embeddingResult(for:language:)` per chunk, serial, not batched. `sample` shows that call as Espresso `E5RT::Ops::BnnsCpuInferenceOperation::ExecuteSync` into `BNNSGraphContextExecute_v2` in `libBNNS.dylib`. Our code does not call Core ML `MLModel`. The sample has no Neural Engine frame; on this virtual M1 the forward pass is CPU BNNS.

2. **Mean-pool, 9,619 ms, 45.24%.** `enumerateTokenVectors` walks every token. `_tokenVectorAtIndex` boxes each component with `+[NSNumber numberWithFloat:]` and `CFNumberCreate`. Dimension is 512 and the 326 chunks contain 76,475 tokens, about 39 million boxed floats. Accumulating in `Float` instead of `Double` was measured at 1.02× and does not move this.

Exclusive phases of profile run 1. Everything outside `embed_loop` sums to 777 ms:

| Phase | CPU ms | Share |
| --- | ---: | ---: |
| page_string | 504.960 | 2.38% |
| source_location | 100.769 | 0.47% |
| model_make | 94.764 | 0.45% |
| tokenize_tf | 26.879 | 0.13% |
| chunk_texts | 26.625 | 0.13% |
| pdf_open | 21.152 | 0.10% |
| doc_freq | 1.426 | 0.01% |
| index_init | 0.009 | 0.00% |
| embed_loop | 20451.377 | 96.19% |
| **sum** | **21227.961** | **99.84%** |

`model_make` (94.764 ms) splits into init 1.902, asset lookup 12.004, `load()` 80.667. The production build creates the model once and reuses it. It does not L2-normalise and it does not write a cache. Stand-ins for those, same shape (326 × 512 floats, 667,648 bytes), were 0.14–0.16 ms and about 1 ms.

Inside the embed loop, profile run 1:

| Bucket | CPU ms | Share of build | Thread ms | Wall ms |
| --- | ---: | ---: | ---: | ---: |
| infer (`embeddingResult`) | 10801.159 | 50.80% | 8993.606 | 9522.640 |
| pool (`enumerateTokenVectors`) | 9619.173 | 45.24% | 9619.015 | 9777.923 |
| prep (clip, trim) | 4.578 | 0.02% | 4.573 | 4.597 |
| alloc (accumulator) | 5.192 | 0.02% | 5.259 | 5.737 |
| pack (`[Float]`) | 2.679 | 0.01% | 2.798 | 3.529 |
| loop gap | 18.596 | 0.09% | | |

## Which model, and how it is called

`NLContextualEmbedding(language: .english)`.

- identifier `5C45D94E-BAB4-4927-94B6-8B5745C46289`
- revision 1, dimension 512, `maximumSequenceLength` 256
- languages: cs, da, de, en, es, fi, fr, hr, hu, id, it, nb, nl, pl, pt, ro, sk, sv, tr, vi
- a Latin-script init returns the same identifier
- the catalog on this OS image has no second contextual model
- there is no public batch API; one string per `embeddingResult`

`NLEmbedding.sentenceEmbedding(for: .english)` is a different model (also dimension 512, revision 1). It was measured separately and is slower. See fix 4.

## Per-chunk cost, profile run 1, n = 326

Total of prep + infer + alloc + pool + pack (sums to 20,433 ms):

- min 25.8 ms, median 63.1 ms, p95 83.1 ms, max 103.0 ms
- Pearson with character length 0.54, with token count 0.57

Inference alone:

- min 17.992 ms, median 32.984 ms, p95 44.557 ms, max 67.256 ms
- Pearson with characters 0.1907, fit `infer_ms = 27.52 + 0.00822 × chars`
- Pearson with tokens 0.1877

Character length of the chunks: min 87, median 751, p95 797, max 800. Tokens: min 29, median 255, p95 256, max 256. 253 of 326 chunks have at least 250 tokens, and 141 sit on the 256-token cap. Character quartiles all have inference medians of 31–34 ms (Q1 31.0, Q2 33.1, Q3 32.9, Q4 34.2). The chunker already fills the context window, so a longer chunk does not buy a longer forward pass. The model truncates at 256 tokens.

The first chunk is ordinary: 61.8 ms total CPU, against the 63.1 ms median. Its inference wall was 53 ms against 29 ms for the next chunk. Model load is a separate 95 ms of CPU. The first `makeModel` in the catalog had a wall of 1,760 ms with 107 ms of CPU, so the first load can stall outside the process; the next two loads were 107 ms and 88 ms of wall. There is no multi-second per-chunk compile.

Skipping short chunks, from the same per-chunk clocks (not a separate process):

| Drop if | Chunks dropped | Inference CPU removed | Inference kept |
| --- | ---: | ---: | ---: |
| chars < 200 | 13 | 377 ms | 96.5% |
| chars < 400 | 31 | 913 ms | 91.5% |
| tokens < 80 | 10 | 290 ms | 97.3% |

## Threading and QoS

Serial. One model, one call at a time. The pool is entirely the calling thread (thread CPU equals process CPU, 9,619 ms). Inference uses a little helper CPU (thread 8,994 ms, process 10,801 ms, wall 9,523 ms).

This harness set utility QoS with `pthread_set_qos_class_self_np` and then `DispatchQueue.sync`. The sync inlined onto the caller. `sample` shows the Main Thread: 2,290 samples, 1,701 of them inside `buildProfiled`. A stock run at user-initiated QoS was 21,154 ms of CPU against the utility median of 20,268 ms. QoS is not the multiplier. Production builds on `Task.detached(priority: .utility)`, off the main thread. The CPU here is the serial cost at utility QoS.

## Ranked fixes

The dev and wide arXiv scorecards stay identical for every candidate. That scorecard is the Python port of the reference detector. It does not call `SentenceEmbedder` or `LexicalDocumentIndex`. No scorecard run and no holdout were executed.

The retrieval digest is the SHA-256 of the top-5 fused passages from `LexicalDocumentIndex.passages` for three fixed questions, after the timed build. It was identical across profile runs 1–3. Hashes are in the raw table.

### 1. Fewer full-sequence calls. Measured 3.6× CPU. Digest changes.

Paired embed-only passes, median of 3, one reused model, after one warmup string. The control is the same 326 chunks at the production 1,000-character clip. Ratios are against that control, not against the 20.3 s stock build (the stock number includes PDF open and a cold model load; these passes do not).

| Pass | Chunks | Tokens embedded | Token max | CPU median | Wall median | CPU vs control |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| chunks1000 | 326 | 76,475 | 256 | 16,266 ms | 15,047 ms | 1× |
| merge1600 | 163 | 41,508 | 256 | 8,879 ms | 8,138 ms | 1.83× |
| merge3200 | 79 | 20,162 | 256 | 4,470 ms | 4,020 ms | 3.64× |
| one call per page | 82 | 20,928 | 256 | 4,546 ms | 4,187 ms | 3.58× |

Wall ratios: merge1600 1.85×, merge3200 3.74×, page 3.59×. Token counts were identical on all three runs. Character count of the joined text stays about 222,000. Every merged call still reports `token_max = 256`. The model truncates each call at 256 tokens, so the extra characters never enter the forward pass. The speedup is fewer full-window executions, and the embedded token count falls from 76,475 to about 20,000.

Retrieval: the chunk strings change, so BM25 passages and the vectors both change, and the retrieval digest changes. The scorecard stays identical.

### 2. Stop boxing every token component. Estimate about 1.8×. Mechanism measured.

The pool bucket is 9,619 ms of the 21,261 ms profiled build, and the sample attributes that time to `NSNumber` / `CFNumberCreate` inside `_tokenVectorAtIndex`. The public API returns token vectors only through that enumeration. A mean-pool that read a raw pointer would keep the vectors, and the retrieval digest, identical. That API is not exposed, so that version was not prototyped.

Stopping after the first token would shrink the walk by about 255/256. The profiled build would fall from 21.3 s to about 11.7 s, roughly 1.8×. That figure is arithmetic on the measured pool bucket, not a separate process. The vector would be the first subword, so the retrieval digest would change. The scorecard would stay identical.

The part of the pool we do control, the accumulator type, was measured. Float versus Double is 1.02× CPU (median 15,946 ms versus 16,266 ms). Max absolute difference 6e-8. Top 10 for the synthetic query "definition of continuity" matched. The bit hash changed (`151ef4a8592db15c` versus `ec9a3f949f99214d`). The three-question digest was not re-run for the float pool.

### 3. Three model instances in parallel. Measured 2.0× wall, 0.86× CPU. Digest stays identical.

Median of 3, embed-only. Each worker calls `makeModel` on its own thread. Loads finished before the embed timer started. Hashes of the float bits matched on all three runs.

| | CPU median | Wall median |
| --- | ---: | ---: |
| serial embed | 15,269 ms | 13,677 ms |
| 3 workers | 17,689 ms | 6,708 ms |
| 2 workers (ncpu − 1) | 18,787 ms | 9,117 ms |

Embed-only wall speedup 2.04×. Embed-only CPU speedup 0.86×: the concurrent run uses more CPU. Three cores did not produce a 3× wall reduction. SHA-256 of the float bits `151ef4a8592db15c` on both sides, max absolute difference 0, top 10 identical. Same chunks and identical vectors, so the retrieval digest stays identical. The scorecard stays identical. This shortens the wait for the first question and spends more CPU.

### 4. Measured, and not a way to make it cheaper

`NLEmbedding.sentenceEmbedding(for: .english)`, all 326 chunks, median of 3: CPU 67,985 ms, wall 44,166 ms. That is 0.30× the stock build's CPU (about 3.4× more CPU) and 0.44× its wall. Raw CPU was 62,099 / 71,614 / 67,985 ms. On a synthetic pair (a continuity sentence against a group-definition sentence, query "definition of continuity") both models ranked the relevant sentence first: contextual 0.8499 versus 0.8372, sentence 0.4857 versus 0.3879. The digest would still change, because the spaces differ. The scorecard would stay identical. This model is slower on this runner.

Skipping chunks under 400 characters removes 913 ms of inference CPU. See the per-chunk table. If those chunks stay in BM25 and only lose a vector, the fused digest can change. If they are removed, both rankings change. The scorecard stays identical.

Reloading the model per chunk is not what production does. Three measured loads were 87–113 ms of CPU. Doing that 326 times would add on the order of 30 s. That is an estimate from the measured loads, and it is a cost the current code already avoids.

A cache write of the 667,648-byte matrix was 0.96 / 1.02 / 4.85 ms (median about 1 ms) and is not part of the production build. L2-normalising the same matrix was 0.14–0.16 ms. The production build does not normalise.

## Raw timing table

Stock, utility QoS, production `build()`:

| Run | CPU ms | Wall ms | Thread ms | User ms | Sys ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 | 20092.523 | 19502.234 | 18282.405 | 19101.962 | 990.561 |
| 2 | 20658.100 | 20533.595 | 19046.414 | 19780.370 | 877.730 |
| 3 | 20267.696 | 19604.575 | 18520.129 | 19432.173 | 835.523 |

`/usr/bin/time` stock: run 1 `20.18 real, 19.73 user, 1.02 sys`; run 2 `21.38, 20.58, 0.90`; run 3 `20.29, 20.07, 0.86`. Max RSS on run 2 was 238,338,048 bytes. Stock user-initiated: CPU 21154.363 ms, wall 20525.566 ms; time `21.29 real, 20.87 user, 0.96 sys`.

Profile, instrumented:

| Run | CPU ms | Wall ms | Thread ms | User ms | Sys ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 (CPU median) | 21261.112 | 20258.033 | 19450.493 | 20349.919 | 911.193 |
| 2 | 18826.102 | 17628.163 | 16928.892 | 17991.188 | 834.914 |
| 3 | 22879.928 | 27939.130 | 21362.428 | 21745.588 | 1134.340 |

Run 3's wall (27.9 s) ran ahead of its CPU (22.9 s). The median is taken on CPU. Sampled profile run: CPU 20974.632 ms, wall 26087.397 ms. xctrace profile run: CPU 17669.225 ms, wall 16934.463 ms.

Prototype raw CPU, runs 1 / 2 / 3. Median is the middle value.

| Part | CPU ms | Wall median ms |
| --- | --- | ---: |
| serial embed | 20503.349, 14776.218, **15268.584** | 13676.642 |
| concurrent embed, 3 workers | **17688.652**, 18789.025, 17455.347 | 6707.619 |
| concurrent embed, 2 workers | 19827.278, **18787.277**, 18748.694 | 9116.984 |
| chunks1000 | 17624.138, **16266.467**, 15028.083 | 15047.286 |
| float pool | 20729.940, **15945.540**, 15244.826 | 14689.302 |
| merge1600 | **8879.414**, 8774.279, 9031.086 | 8138.116 |
| merge3200 | 4783.229, 4269.895, **4470.085** | 4019.538 |
| one call per page | 4617.742, 4485.026, **4545.551** | 4186.558 |
| sentence embed, 326 chunks | 62098.944, 71613.870, **67984.587** | 44166.262 |

`makeModel` CPU / wall, catalog, three sequential calls: 107.3 / 1759.5 ms, 103.0 / 106.8 ms, 86.5 / 88.4 ms.

Retrieval digest, identical on profile runs 1, 2, and 3:

| Query | SHA-256 | Pages |
| --- | --- | --- |
| What is the main theorem? | `6edd569ed1dbbbdcc2ee000678bb1553fb879facfc70a8b7c14fb4f055ab196c` | 68, 6, 42, 67, 22 |
| State the definition used in the proof. | `cc17e6d62c492cd78c4f01ad48f7e586dba5a697aa79adda7d97b503489ad85c` | 10, 34, 42, 21, 20 |
| Which assumptions does the argument require? | `b1a2a8633b62d6c95d948a395c214cf2ec104298bb1771eff15053c2ed386455` | 22, 34, 2, 11, 10 |

## Profile evidence

`sample` of the profile binary, every 1 ms, pid 20482, 2,290 samples, all on the Main Thread. 1,701 of those are inside `LexicalDocumentIndex.buildProfiled` at `LexicalDocumentIndex.swift:172`. The two children of the per-chunk call:

Pool, 965 samples:

```
SentenceEmbedder.Model.vectorProfiled          SentenceEmbedder.swift:172
  NLContextualEmbeddingResult.enumerateTokenVectors
    -[NLContextualEmbeddingResult enumerateTokenVectorsInRange:usingBlock:]
      -[NLContextualEmbeddingResult _tokenVectorAtIndex:]
        +[NSNumber numberWithFloat:]
          CFNumberCreate
```

Inference, 652 samples:

```
-[NLContextualEmbedding embeddingResultForString:language:error:]
  -[NLE5Embedding _embeddingDataForTokenizedBatch:withOutputProperties:]
    E5RT::ExecutionStreamImpl::ExecuteStreamSync        (Espresso)
      E5RT::Ops::BnnsCpuInferenceOperation::ExecuteSync
        BNNSGraphContextExecute_v2                       (libBNNS.dylib)
```

Signpost log, subsystem `dev.cauchy.embed-profile`, category `PointsOfInterest`, median run (pid 3335, 2026-12-01 11:08:09Z):

```
phase embed_loop exclusive cpu_ms=20451.377 wall_ms=19333.356 thread_ms=18643.840
phase page_string exclusive cpu_ms=504.960 wall_ms=529.810 thread_ms=504.948
phase model_make exclusive cpu_ms=94.764 wall_ms=154.077 thread_ms=92.793
phase model_load detail cpu_ms=80.667 wall_ms=132.566 thread_ms=80.427
phase source_location exclusive cpu_ms=100.769
phase tokenize_tf exclusive cpu_ms=26.879
phase chunk_texts exclusive cpu_ms=26.625
phase pdf_open exclusive cpu_ms=21.152
```

The Time Profiler template was started for one run. That step succeeded, and that run's build CPU was 17,669 ms. The exported trace table of contents was not in the uploaded artifact, so the stack evidence above is from `sample`.

## Scope

Harness, workflow, and this report are on `perf-audit/embeddings-profile` only. No product change. The synthetic ranking fixture is two sentences, not pages from the paper. The paper PDF is the timing document only.
