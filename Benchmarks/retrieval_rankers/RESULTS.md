# Retrieval rankers, measured

Run [46771441525](https://github.com/jerrydjin/cauchy/actions/runs/46771441525) on `xcode-27`, branch `perf-audit/retrieval-rankers`. Three runs returned identical pages, ranks, and lexical-term lists. The questions are the 72 from PR #76 (12 papers, dev and wide). A hit is a gold page inside the top 5. The query is the question plus a trailing space.

The five rankers were fixed before this run. `bm25` and `rrf` are production `passageRecords` (no query vector, and today's equal-weight fusion). `rrf_bm25_x2` and `rrf_bm25_x3` count the BM25 vote two and three times against one semantic vote, same lists, k = 60, semantic cap 30. `bm25_top20_rerank` reorders BM25's top 20 by cosine and cannot add a page BM25 did not already retrieve. Equal-weight fusion from those lists matched production `passageRecords` on every question. BM25 pages were the same when the embedding model was skipped.

## Overall

| Ranker | hit@1 | hit@5 | MRR |
| --- | ---: | ---: | ---: |
| BM25 only | 27/72 (0.375) | 57/72 (0.792) | 0.5514 |
| RRF, equal weight (today) | 14/72 (0.194) | 36/72 (0.500) | 0.2986 |
| RRF, BM25 ×2 | 14/72 (0.194) | 36/72 (0.500) | 0.3076 |
| RRF, BM25 ×3 | 15/72 (0.208) | 38/72 (0.528) | 0.3231 |
| BM25 top 20, cosine rerank | 9/72 (0.125) | 34/72 (0.472) | 0.2352 |

## By question type

The second `named` question on each paper, in fixture order, is `second_named`.

| Type | n | BM25 | RRF | BM25 ×2 | BM25 ×3 | Rerank 20 |
| --- | ---: | --- | --- | --- | --- | --- |
| named | 12 | 5/12, 11/12, 0.6528 | 1/12, 5/12, 0.2250 | 2/12, 5/12, 0.2708 | 2/12, 6/12, 0.2986 | 0/12, 6/12, 0.1375 |
| second named | 12 | 10/12, 11/12, 0.8750 | 2/12, 5/12, 0.2389 | 1/12, 5/12, 0.2153 | 1/12, 5/12, 0.2222 | 1/12, 2/12, 0.1250 |
| paraphrase | 12 | 4/12, 5/12, 0.3750 | 3/12, 5/12, 0.2986 | 2/12, 5/12, 0.2528 | 2/12, 5/12, 0.2528 | 1/12, 6/12, 0.2111 |
| assumption | 12 | 2/12, 11/12, 0.4514 | 2/12, 8/12, 0.3431 | 3/12, 8/12, 0.3917 | 3/12, 9/12, 0.4153 | 3/12, 9/12, 0.3958 |
| notation | 12 | 2/12, 10/12, 0.4403 | 3/12, 8/12, 0.3917 | 3/12, 8/12, 0.3958 | 4/12, 8/12, 0.4375 | 3/12, 7/12, 0.3542 |
| late | 12 | 4/12, 9/12, 0.5139 | 3/12, 5/12, 0.2944 | 3/12, 5/12, 0.3194 | 3/12, 5/12, 0.3125 | 1/12, 4/12, 0.1875 |

Each cell is hit@1, hit@5, MRR.

## Paraphrases

This is the column where a vector should help. It does not, on this set. Equal-weight RRF and both weighted fusions stay at 5/12 hit@5, with a lower MRR than BM25 (0.375). The rerank reaches 6/12 hit@5 and MRR 0.211. None of the 12 paraphrases shares a content term with document frequency 3 or less. Ten share a frequent word (`positive` 44, `sphere` 19, `finite` 23, `dimension` 5, `quantum` 21, `laurent` 24, `closed` 15, `probability` 9, `tree` 44, `neighborhood` 13, `point` 20, `category` 39, `objects` 23, `topological` 18). q008 and q038 share none.

| ID | Paper | BM25 | RRF | ×2 | ×3 | Rerank |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| q002 | 2610.20976 | 0 | 0 | 0 | 0 | 0 |
| q008 | 2610.21341 | 0 | 0 | 0 | 0 | 0 |
| q014 | 2610.19333 | 1 | 3 | 3 | 3 | 3 |
| q020 | 2610.13792 | 1 | 1 | 1 | 1 | 3 |
| q026 | 2610.14991 | 0 | 4 | 5 | 5 | 3 |
| q032 | 2610.21627 | 0 | 0 | 0 | 0 | 3 |
| q038 | 2301.02591 | 0 | 0 | 0 | 0 | 0 |
| q044 | 2301.13423 | 1 | 1 | 1 | 1 | 5 |
| q050 | 2201.01899 | 0 | 0 | 0 | 0 | 0 |
| q056 | 2102.00901 | 1 | 1 | 2 | 2 | 1 |
| q062 | 2501.06662 | 0 | 0 | 0 | 0 | 0 |
| q068 | 2301.02670 | 2 | 0 | 0 | 0 | 0 |

## Per paper

Cells are hit@1, hit@5, MRR. Six questions each.

| Paper | BM25 | RRF | BM25 ×2 | BM25 ×3 | Rerank 20 |
| --- | --- | --- | --- | --- | --- |
| 2610.20976 | 0/6, 4/6, 0.2778 | 0/6, 0/6, 0.0000 | 0/6, 1/6, 0.0333 | 0/6, 1/6, 0.0333 | 0/6, 0/6, 0.0000 |
| 2610.21341 | 3/6, 5/6, 0.6667 | 2/6, 3/6, 0.3889 | 2/6, 3/6, 0.4167 | 2/6, 3/6, 0.4167 | 2/6, 2/6, 0.3333 |
| 2610.19333 | 2/6, 5/6, 0.5417 | 0/6, 4/6, 0.2278 | 0/6, 3/6, 0.1944 | 0/6, 4/6, 0.2556 | 0/6, 4/6, 0.1806 |
| 2610.13792 | 2/6, 6/6, 0.5611 | 2/6, 4/6, 0.4222 | 2/6, 4/6, 0.4167 | 2/6, 4/6, 0.4444 | 0/6, 4/6, 0.2139 |
| 2610.14991 | 1/6, 4/6, 0.3611 | 2/6, 4/6, 0.4583 | 1/6, 4/6, 0.3667 | 1/6, 4/6, 0.3389 | 2/6, 4/6, 0.4306 |
| 2610.21627 | 3/6, 5/6, 0.6667 | 1/6, 4/6, 0.3167 | 2/6, 4/6, 0.4167 | 2/6, 5/6, 0.4722 | 0/6, 4/6, 0.2556 |
| 2301.02591 | 1/6, 5/6, 0.4444 | 1/6, 3/6, 0.2556 | 1/6, 3/6, 0.2639 | 1/6, 3/6, 0.2917 | 0/6, 2/6, 0.0972 |
| 2301.13423 | 4/6, 5/6, 0.7500 | 1/6, 3/6, 0.2917 | 2/6, 3/6, 0.4167 | 2/6, 3/6, 0.4167 | 0/6, 3/6, 0.1167 |
| 2201.01899 | 1/6, 2/6, 0.2500 | 0/6, 1/6, 0.0556 | 0/6, 1/6, 0.0417 | 0/6, 1/6, 0.0417 | 0/6, 2/6, 0.0972 |
| 2102.00901 | 3/6, 5/6, 0.6250 | 3/6, 5/6, 0.6667 | 2/6, 5/6, 0.5417 | 1/6, 5/6, 0.4167 | 3/6, 5/6, 0.6667 |
| 2501.06662 | 2/6, 5/6, 0.5556 | 1/6, 2/6, 0.2222 | 1/6, 2/6, 0.2500 | 1/6, 2/6, 0.2500 | 1/6, 2/6, 0.2222 |
| 2301.02670 | 5/6, 6/6, 0.9167 | 1/6, 3/6, 0.2778 | 1/6, 3/6, 0.3333 | 3/6, 3/6, 0.5000 | 1/6, 2/6, 0.2083 |

2102.00901 is the only paper where equal-weight RRF's MRR is above BM25 (0.6667 vs 0.6250), on the same 5/6 hit@5. 2610.14991 is the only paper where RRF's hit@1 is above BM25 (2/6 vs 1/6), on the same 4/6 hit@5.

## Hit@5 flips against BM25

A flip is a gold page entering or leaving the top 5. Rank changes that stay inside or outside the top 5 are counted after each list.

RRF loses 25 and gains 4. Lost: q001 named, q003 assumption, q005 second named, q006 late (2610.20976); q007 named, q009 assumption (2610.21341); q016 notation (2610.19333); q022 notation, q024 late (2610.13792); q027 assumption, q030 late (2610.14991); q031 named (2610.21627); q037 named (2301.02591); q041 second named (2301.02591); q046 notation, q047 second named (2301.13423); q049 named, q054 late (2201.01899); q059 second named (2102.00901); q061 named, q065 second named, q066 late (2501.06662); q067 named, q068 paraphrase, q071 second named (2301.02670). Gained: q025 named and q026 paraphrase (2610.14991), q052 notation (2201.01899), q060 late (2102.00901). 17 further questions change rank without changing hit@5.

BM25 ×2 loses 25 and gains the same 4. The lost set drops q003 and adds q015. 20 further rank changes.

BM25 ×3 loses 23 and gains the same 4. Compared with equal-weight RRF it keeps q003, q015, q031, q042, and q070 inside the top 5. 20 further rank changes.

The rerank loses 30 and gains 7. Extra gains beyond the RRF set: q018 late (2610.19333), q032 paraphrase (2610.21627), q051 assumption (2201.01899). Extra losses include q011, q017, q034, q035, q042, q072. 21 further rank changes.

## Build CPU

Sum across the 12 papers, then the median of the three runs. The no-embedding build is timed first. Today's build is production `build(documentURL:)`, which still calls `makeModel()` inside each paper. The query model used for the questions was loaded before either build and is not in these numbers.

| | Run 1 | Run 2 | Run 3 | Median |
| --- | ---: | ---: | ---: | ---: |
| BM25 only, no embedding | 4,931 ms | 3,826 ms | 3,675 ms | 3,826 ms |
| Today's embedding build | 93,058 ms | 84,899 ms | 67,901 ms | 84,899 ms |

Median of per-paper CPU, no-embedding then today's build: 2610.20976 550 / 9,226 ms; 2610.21341 325 / 8,926; 2610.19333 393 / 9,270; 2610.13792 351 / 8,449; 2610.14991 228 / 5,707; 2610.21627 147 / 3,542; 2301.02591 786 / 6,866; 2301.13423 245 / 6,828; 2201.01899 303 / 5,954; 2102.00901 180 / 5,570; 2501.06662 184 / 6,637; 2301.02670 293 / 6,317.

## Does the question set lean lexical?

Tokens are `LexicalDocumentIndex.tokenize`: lowercase alphanumeric runs of length at least 2. A content term is one of those outside a fixed stop list. Document frequency is the number of chunks in that paper.

64 of 72 questions share at least one content term with the gold span. The shared terms are mostly common: of 181 shared term occurrences, 139 have document frequency 11 or higher, and `theorem` alone is shared by 17 questions. 2 of 72 share a term that appears in exactly one chunk (q010 `added`; q035 `lexicographic`, `tuples`). 9 of 72 share a term with document frequency 1 to 3. The precommitted flag, half the questions sharing a document-frequency ≤ 3 term, is not met.

51 of 72 questions share a one-character token with the gold span, almost always a theorem or section digit. The tokenizer drops those, so BM25 never sees the "1" in "Theorem 1.1".

Eight questions share no content term: q003 assumption, q004 notation, q008 paraphrase, q034 notation, q038 paraphrase, q040 notation, q043 named, q064 notation.

The set is answerable from ordinary words that occur in the gold span, especially on the named questions, where BM25 hit@5 is 11/12 and 11/12. It is not a rare-term probe. The paraphrase column is the cleaner read on vectors, and on that column the fusions do not beat BM25's hit@5.
