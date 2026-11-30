# PUT hands its body to the write: A/B against main on one node

Question: the profile (`../../2026-11-29-gcp-single-node/cpuprof`) found a 1 MB PUT copying its body several times:
RS(1,0) `encode` copies it into a zeroed shard (271 µs), the handler clones the body for the write (199 µs), and
collecting the network chunks grows the buffer by doubling (154 µs). Page zeroing adds 199 µs. Prediction: about
0.8 ms less CPU per 1 MB PUT, no change for GET or at 4 KB.

The GET copies in the profile aren't in this change:
- actix-http copies every response body into its write buffer. Avoiding that means changing the HTTP layer.
- The other GET cost is the kernel zeroing fresh pages. Only reusing memory avoids it, which is the allocator item.

## Builds

- A: main, 9d85109 (`wd-m256`, sha256 b9906185a919).
- B: `fix-body-copies`, 4197727 (`wd-cp`, sha256 7db0c049c22e). One change, three parts:
  - `Storage::write_async` takes the buffer and hands it back when the store has no async path, so neither the
    handler nor `write_any` clones it.
  - `ErasureCoder::encode_owned` takes the data by value. With one data shard, the data becomes the shard as is.
  - The PUT handler computes the ETag and checksums before the write and then moves the body into it. The body
    buffer is sized from the declared length, capped at 64 MiB.
- Built on wlc with the same toolchain and target directory. Tests: 261 passed, 0 failed (`cargo test --release`).
  New tests:
  - `encode_owned` matches `encode` for RS(1,0), (1,1), (1,2), (2,1) and (3,2), at 0, 1, 4,096 and 100,003 bytes.
  - With k = 1, the data shard is the caller's buffer.
  - A store without an async write hands back the same allocation.

## Setup

Same as `../crc32c`: wln-0 pinned to one physical core (vCPUs 0 and 4), two client VMs, `s3b-z3`, text data, fresh
data directory per run, WARN logging, 60 s PUT then 60 s GET, A B A B A B. 1 MB with 64 clients, then 4 KB with 256
clients. 0 errors and 0 panics in all 12 runs.

## Results

Mean of 3 runs, with min to max.

| | A: main | B: no copies | B against A |
|---|---|---|---|
| 1 MB PUT, CPU µs/op | 9,207 (9,118 to 9,355) | 8,108 (8,078 to 8,149) | -1,099 µs, -11.9% |
| 1 MB PUT, ops/s | 214.6 (213.6 to 215.4) | 245.2 (244.3 to 246.1) | +14.2% |
| 1 MB PUT, p50 / p99 ms | 296 / 497 | 272 / 413 | -8% / -17% |
| 1 MB GET, CPU µs/op | 1,528 (1,524 to 1,533) | 1,545 (1,532 to 1,556) | +1.1% |
| 1 MB GET, ops/s | 1,302 | 1,289 | -1.0% |
| 4 KB PUT, CPU µs/op | 508.3 (500.7 to 523.1) | 501.7 (492.6 to 518.7) | -1.3% |
| 4 KB PUT, ops/s | 4,028 (3,974 to 4,061) | 4,021 (3,849 to 4,115) | -0.2% |
| 4 KB GET, CPU µs/op | 339.0 (338.1 to 340.4) | 335.5 (334.0 to 336.8) | -1.0% |

## Findings

1. **The saving beat the prediction.** A 1 MB PUT costs 1.10 ms less CPU, against about 0.8 ms predicted. The ranges
   don't overlap. PUTs per second rise 14% and p99 falls 17%. The prediction left out the page faults the removed
   copies caused: the encode and clone buffers were fresh 1 MB allocations, and the kernel zeroes every new page.
2. **GET and 4 KB are unchanged**, as predicted. 1 MB GET is 1.1% higher in B, and the ranges overlap.
3. **Switches per 1 MB PUT rose from 29.3 to 35.5.** Not explained yet. PUTs finish sooner, so more of them meet in
   each sync group.
4. **4 KB p99 is noisy in B.** B run 2 had a 204 ms PUT p99, against 120 to 126 ms in every other run. B's GET p99s
   are 190 to 212 ms, against 172 to 177 ms in A. The medians and CPU per op don't move. Not explained. It may be
   run-to-run noise, and a longer run would settle it.
5. **Side effect:** a body that fails its Content-MD5 or checksum check is now rejected before it's stored. Before,
   it was written first and then rejected, leaving bytes nothing points to. Clients see the same responses.
