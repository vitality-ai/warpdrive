# CRC32C through the `crc32c` crate: A/B against main on one node

Question: the profile (`../../2026-11-29-gcp-single-node/cpuprof`) found that the default CRC32C on every PUT takes
2,810 µs of a 1 MB PUT's 9,288 µs. The `crc` crate's default reads one table entry per byte. The `crc32c` crate uses
the SSE4.2 `crc32` instruction and ran 47 times faster in `hashbench`. Prediction: about 2.75 ms less CPU per 1 MB
PUT (about 30%), the same checksum values, and no loss at 4 KB.

## Builds

- A: main, 9d85109 (`wd-m256`, sha256 b9906185a919).
- B: `fix-crc32c-hw`, d38189c (`wd-crc`, sha256 4d9b11772870). One change: `compute_checksum` for CRC32C calls
  `crc32c::crc32c`. CRC64-NVMe still uses the `crc` crate.
- Built on wlc with the same toolchain and target directory. Tests: 260 passed, 0 failed (`cargo test --release`).
  New tests check the CRC-32C check value, the empty body, and equality with the old implementation at every length
  from 0 to 4,096 bytes, 63 unaligned starts, and 1 MB.

## Setup

- Server: wln-0 (n2-standard-8, Cascade Lake 2.8 GHz) pinned with `taskset` to vCPUs 0 and 4, one physical core.
  Local NVMe, ext4. Fresh data directory per run. WARN logging.
- Load: `s3_bench` (00e9dde7) on wlc and wln-1, half the clients each, text data. 60 s PUT then 60 s GET.
- 1 MB with 64 clients, then 4 KB with 256 clients. A and B alternate, 3 runs each: A B A B A B.
- CPU per op: `perf stat` task-clock over a 20 s window starting 15 s into each phase, divided by the ops whose start
  falls in that window (both clients' per-request traces). Driver `../scripts/abfix.sh`, table `../scripts/analyze_ab.py`.
- 0 errors and 0 panics in all 12 runs. The server used 1.87 to 1.99 of its 2 vCPUs in every phase.

## Results

Mean of 3 runs, with min to max.

| | A: main | B: crc32c | B against A |
|---|---|---|---|
| 1 MB PUT, CPU µs/op | 9,166 (9,155 to 9,187) | 6,444 (6,229 to 6,554) | -2,722 µs, -29.7% |
| 1 MB PUT, ops/s | 214.5 (213.5 to 215.4) | 296.9 (295.8 to 298.5) | +38.4% |
| 1 MB PUT, p50 / p99 ms | 295 / 504 | 204 / 360 | -31% / -29% |
| 1 MB GET, CPU µs/op | 1,525 (1,516 to 1,536) | 1,529 (1,508 to 1,548) | +0.2% |
| 1 MB GET, ops/s | 1,307 | 1,299 | -0.6% |
| 4 KB PUT, CPU µs/op | 500.7 (492.6 to 506.7) | 489.6 (488.8 to 491.0) | -11.1 µs, -2.2% |
| 4 KB PUT, ops/s | 4,035 | 4,113 | +1.9% |
| 4 KB GET, CPU µs/op | 336.6 (334.1 to 340.8) | 336.9 (335.2 to 339.3) | +0.1% |
| 4 KB GET, ops/s | 5,961 | 5,948 | -0.2% |

## Findings

1. **The prediction held.** A 1 MB PUT costs 2,722 µs less CPU, against 2,750 predicted. The ranges of A and B don't
   overlap. The server is CPU-bound on one core, so throughput rises 38% and latency falls about 30%.
2. **At 4 KB the saving is what the hash speed says.** 4,096 bytes at 419 MB/s is 9.8 µs, and the PUT costs 11.1 µs
   less. The ranges don't overlap here either. GETs don't compute the checksum and don't change.
3. **What is left of a 1 MB PUT.** 6,444 µs per PUT. The profile puts MD5 for the ETag at about 3,200 µs of that,
   and copies of the body at about 800 µs. MD5 can't be made much faster (`md-5` with asm was 9% faster in
   `hashbench`).
4. Page faults per 1 MB PUT rose from 19.5 to 24.9. Not explained yet. It didn't cost throughput.
