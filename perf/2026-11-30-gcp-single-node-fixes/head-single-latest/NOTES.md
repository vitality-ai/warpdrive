# HEAD finds the latest version once: A/B against main on one node

Question: `../get-single-latest` removed the double lookup of an object's latest version from GET. HEAD, the
conditional checks on PUT, DELETE, CompleteMultipartUpload and DeleteObjects, the copy sources, and the multipart
attribute and part reads did the same: `check_key`, then `get_object_full`. Prediction for HEAD: about the same
saving as GET, 51 µs per 4 KB HEAD (about 15%), with the same answers.

## Builds

- A: main, 9d85109 (`wd-m256`, sha256 b9906185a919).
- B: `fix-get-single-latest`, f22374c (`wd-lat2`, sha256 bba83a02fd5c). The GET change (3385599) plus b28f6e0:
  every handler that checked a key existed and then read its metadata calls `get_object_if_exists` once. HEAD still
  adds the delete marker headers on its 404.
- Built on wlc with the same toolchain and target directory. Tests: 261 passed, 0 failed (`cargo test --release`).
  A new test checks that `MetadataService::get_object_if_exists`, through the trait's default, answers as `check_key`
  then `get_object_full` did, for a missing key, a written key and a deleted key.

## Setup

Same as `../crc32c`, except the read phase sends HEAD: wln-0 pinned to one physical core (vCPUs 0 and 4), two client
VMs, fresh data directory per run, WARN logging, 60 s PUT then 60 s HEAD, A B A B A B. 4 KB with 256 clients.

- The client is `s3b-hb` (sha256 c59be4164a55): the same `s3_bench` source as `s3b-z3`, with one bench-only change.
  `S3B_GET_METHOD=HEAD` sends HEAD instead of GET in the read phase and counts a 2xx as success.
- Driver `../scripts/abfix.sh` with `BENCH=s3b-hb BENV=S3B_GET_METHOD=HEAD`. CPU per op from `perf stat`
  task-clock over a 20 s window divided by the ops in that window.
- 0 errors and 0 panics in all 6 runs.

## Results

Mean of 3 runs, with min to max.

| | A: main | B: one lookup | B against A |
|---|---|---|---|
| 4 KB HEAD, CPU µs/op | 320.3 (318.9 to 322.1) | 272.4 (271.1 to 273.3) | -47.9 µs, -15.0% |
| 4 KB HEAD, ops/s | 6,244 (6,202 to 6,273) | 7,356 (7,341 to 7,378) | +17.8% |
| 4 KB HEAD, p50 / p99 ms | 41.0 / 43.1 | 34.7 / 36.8 | -15% / -15% |
| 4 KB PUT, CPU µs/op | 503.7 (501.1 to 507.4) | 499.6 (497.1 to 502.5) | -0.8% |
| 4 KB PUT, ops/s | 4,021 | 4,057 | +0.9% |

## Findings

1. **The prediction held.** A 4 KB HEAD costs 47.9 µs less CPU, close to GET's 50.7. The ranges don't overlap. The
   core is CPU-bound, so HEADs per second rise 18% and latency falls 15%.
2. A HEAD on main costs 320 µs, only 19 µs less than a GET of the same object. The metadata lookup, not the body,
   dominates a 4 KB read.
3. PUTs without conditions don't use this path and don't change. The conditional paths weren't load-tested. They
   save the same one lookup per request.
