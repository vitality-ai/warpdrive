# GET finds the latest version once: A/B against main on one node

Question: the profile (`../../2026-11-29-gcp-single-node/cpuprof`) found that a GET looks up the object's latest
version twice. `check_key` asks whether the key exists, then `get_object_full` reads its metadata. Each is a RocksDB
reverse scan plus a JSON decode. The profile put the first at 71 µs and the second at 51 µs of a 4 KB GET's 338 µs.
Prediction: 51 to 71 µs less CPU per 4 KB GET (15 to 21%), with the same answers.

## Builds

- A: main, 9d85109 (`wd-m256`, sha256 b9906185a919).
- B: `fix-get-single-latest`, 3385599 (`wd-lat`, sha256 c0f8b5e450f2). `MetadataStorage` gains
  `get_metadata_if_exists`. Its default asks `object_exists` then `get_metadata`, so other stores answer as before.
  The replicated store overrides it with one lookup. The GET handler calls it once and answers `NoSuchKey` on `None`.
  HEAD and the other handlers are unchanged.
- Built on wlc with the same toolchain and target directory. Tests: 260 passed, 0 failed (`cargo test --release`).
  A new test, run on the bitcask and SQLite engines, checks the one lookup answers as the two calls did for a missing
  key, a write, an overwrite, a versioned write, a delete marker on top, the marker removed, and a delete under
  suspended versioning.

## Setup

Same as `../crc32c`: wln-0 pinned to one physical core (vCPUs 0 and 4), two client VMs, fresh data directory per
run, WARN logging, 60 s PUT then 60 s GET, A B A B A B. 4 KB with 256 clients. CPU per op from `perf stat`
task-clock over a 20 s window divided by the ops in that window. 0 errors and 0 panics in all 6 runs.

## Results

Mean of 3 runs, with min to max.

| | A: main | B: one lookup | B against A |
|---|---|---|---|
| 4 KB GET, CPU µs/op | 339.4 (334.3 to 344.1) | 288.7 (288.0 to 289.4) | -50.7 µs, -14.9% |
| 4 KB GET, ops/s | 5,918 (5,872 to 5,941) | 6,943 (6,915 to 6,981) | +17.3% |
| 4 KB GET, p50 / p99 ms | 19.8 / 192 | 16.8 / 154 | -15% / -20% |
| 4 KB PUT, CPU µs/op | 505.5 (497.0 to 509.9) | 505.8 (497.1 to 510.6) | +0.1% |
| 4 KB PUT, ops/s | 4,003 | 3,991 | -0.3% |

## Findings

1. **The prediction held, at its low end.** A 4 KB GET costs 50.7 µs less CPU, against 51 to 71 predicted. The ranges
   of A and B don't overlap. The core is CPU-bound, so GETs per second rise 17% and latency falls 15 to 20%.
2. **Why the low end.** Inferred, not measured: the first lookup paid for loading the key's rows and index blocks
   into the caches, and the second found them warm. The lookup that remains now pays the cold cost.
3. PUTs don't use this path and don't change.
4. HEAD (`s3_head_object_handler`) and the conditional checks in the PUT handlers also call `check_key` before reading
   the metadata. They weren't changed or measured here.
