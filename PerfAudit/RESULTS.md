# Perf audit baseline

Throwaway branch. Not a product change. Numbers are from GitHub Actions runs on `xcode-27`.

Host: VirtualMac2,1, Apple M1 (Virtual), 3 cores, 7.5 GB, macOS 27.0.1 (26A434), arm64. Harness is release `-O`. PDFs were downloaded in the same job, so the file was already in the page cache.

Primary suite: https://github.com/jerrydjin/cauchy/actions/runs/46482157989
Confirmation plus real-app launch: https://github.com/jerrydjin/cauchy/actions/runs/46493321622
Empty-app launch: https://github.com/jerrydjin/cauchy/actions/runs/46490199745

Interactive document: arXiv 2609.00233, 82 pages, 735,593 bytes.

| Metric | Value | Second run |
| --- | --- | --- |
| Fresh-process open + page-0 raster | 121 ms (open 56, raster 63). `/usr/bin/time` 0.42 s wall, 36 MB max RSS | 168 ms |
| Source-only index, all pages | 14.5 s (mean 177 ms/page). One detector pass: 147 ms | 17.1 s |
| Lexical index including embeddings | 20.4 s | 21.2 s |
| Ask structure, cold / warm | 2.40 s / 9.7 ms | 2.21 s / 7.9 ms |
| Ask retrieve + prompt, structure already built | 36 ms + 0.1 ms |  |
| Bibliography page walk | 463 ms, then 48 ms parse |  |
| Sidebar thumbnails, 82 pages | 362 ms total, max 25 ms | 363 ms, max 41 ms |
| PDFView scroll, 82 pages | 3.49 s wall, 3.37 s CPU, includes 10 ms pump per page | 3.99 s wall |
| Peak phys footprint / ru_maxrss | 564 MB / 507 MB | 561 MB / 511 MB |
| Real app, PDF passed to `open` | process visible in 2.67 s; RSS ~101 MB and ~0% CPU from 9 s to 30 s | empty launch: 1.00 s, RSS ~81 MB, 0% CPU by 4.7 s |
| On-device model | `deviceNotEligible` in 42 ms | 35 ms |

First page drawn inside Cauchy.app was not instrumented. Apple Intelligence indexing did not run.
