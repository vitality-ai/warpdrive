# One node: where the CPU goes per request, and what PUTs wait on

Question: the scaling runs (`../scale`) show one node is CPU-bound at 4 KB and that PUTs stop scaling at 8 vCPUs.
What does each request spend its CPU on, how does that relate to this CPU, and where is the room to optimise?

## Setup

- Build: `wd-snfix` (965ac8f, the same binary as `../scale`). Its server code matches main 9d85109 except 4 lines
  in `lifecycle_worker.rs`. Symbols present (not stripped).
- Server: wln-0, n2-standard-8, Intel Xeon @ 2.80 GHz (Cascade Lake: AVX-512, AES-NI, SSE4.2, PCLMUL, no SHA-NI),
  32 KiB L1d and 1 MiB L2 per core, 33 MiB L3, local NVMe with ext4. Pinned with `taskset`, whole cores first
  (vCPUs 0 and 4 are one core). Full details in `environment.txt`.
- Load: `s3_bench` on wlc and wln-1, half the clients each, text data, 60 s PUT then 60 s GET. Fresh data per
  configuration, WARN logging.
- Configurations: 1 vCPU (one hyperthread), 2 vCPUs (one physical core) at 4 KB and 1 MB, 8 vCPUs at 4 KB.
- In each phase, three separate windows (`../scripts/cpuprof_sn.sh`):
  1. +8 s: `perf record` at 199 Hz with dwarf stacks, 15 s. Flat, by thread, by library, inclusive, flame graphs.
  2. +26 s: 10 s of `perf stat` (task-clock, switches, faults, syscall counts), `pidstat` per thread, `iostat`.
  3. +40 s: bpftrace off-CPU time by thread and kernel stack, 10 s.
- Per-op numbers divide by the requests the clients' traces show inside each window (`window_ops.csv`).
- GCP exposes no hardware counters on n2 (cycles, instructions and cache misses are "not supported"). So there is
  no IPC, and hyperthread effects are read from per-op time instead.
- Profiling cost: whole-run throughput is 0 to 13% below `../scale` (4 KB PUT at 8 vCPUs 10,180/s against 11,298).
- Analysis: `../scripts/analyze_cpuprof.py` writes `per_op.csv`, `buckets.csv`, `offcpu.csv` and `analysis.txt`.
  Buckets use each sample's leaf frame, and kernel frames are named by what the kernel was doing.

## Per request

CPU per op is vCPU time. On one physical core (2 vCPUs) the core's time per op is half of it.

| config | ops/s | vCPUs busy | CPU µs/op | user % | switches/op | futex/op | syscalls/op | fdatasync/op | page faults/op |
|---|---|---|---|---|---|---|---|---|---|
| 1 vCPU, 4 KB PUT | 1,902 | 0.95 | 498 | 61 | 12.7 | 7.1 | 18.6 | 1.30 | 0.26 |
| 1 vCPU, 4 KB GET | 4,629 | 0.98 | 211 | 79 | 1.9 | 2.0 | 5.1 | 0 | 0.01 |
| 2 vCPUs, 4 KB PUT | 3,213 | 1.89 | 588 | 61 | 12.7 | 12.5 | 22.8 | 0.80 | 0.24 |
| 2 vCPUs, 4 KB GET | 5,798 | 1.96 | 338 | 81 | 2.1 | 4.8 | 9.0 | 0 | 0.10 |
| 2 vCPUs, 1 MB PUT | 211 | 1.96 | 9,288 | 79 | 24.7 | 13.6 | 39.3 | 1.65 | 25.3 |
| 2 vCPUs, 1 MB GET | 1,301 | 1.98 | 1,522 | 49 | 2.1 | 2.3 | 6.3 | 0 | 13.5 |
| 8 vCPUs, 4 KB PUT | 8,472 | 5.73 | 677 | 61 | 11.9 | 21.8 | 31.3 | 0.33 | 0.15 |
| 8 vCPUs, 4 KB GET | 22,949 | 7.71 | 336 | 78 | 2.2 | 4.9 | 9.3 | 0 | 0.00 |

NVMe during 4 KB PUTs (`iostat -x`): 6,400 to 7,300 writes/s and 2,000 to 2,250 flushes/s, write await 0.09 to
0.15 ms, flush await 0.02 to 0.03 ms, queue depth 0.6 to 1.2.

## Where a 4 KB request's CPU goes (one physical core)

µs per op = share of samples × CPU per op. Leaf-frame buckets, so they add up to the total.

| bucket | GET µs | GET % | PUT µs | PUT % |
|---|---|---|---|---|
| RocksDB | 66 | 20 | 94 | 16 |
| allocator (glibc malloc and free) | 66 | 19 | 80 | 14 |
| HTTP (actix) | 46 | 14 | 56 | 10 |
| JSON (serde_json) | 35 | 10 | 49 | 8 |
| regex (actix router) | 24 | 7 | 23 | 4 |
| kernel: network | 19 | 6 | 21 | 4 |
| SHA-256 and HMAC (SigV4) | 15 | 4 | 17 | 3 |
| time and formatting | 14 | 4 | 17 | 3 |
| kernel: scheduler and switches | 13 | 4 | 68 | 12 |
| WarpDrive code | 13 | 4 | 29 | 5 |
| tokio runtime and sync | 11 | 3 | 40 | 7 |
| kernel: fs and disk | 2 | 1 | 34 | 6 |
| MD5 (ETag) | 0 | 0 | 16 | 3 |
| CRC32C (crc crate) | 0 | 0 | 15 | 3 |
| other kernel (futex, faults, epoll, rest) | 15 | 4 | 27 | 5 |
| total | 338 | | 588 | |

The same costs, by the WarpDrive call that pays them (inclusive, GET at 2 vCPUs):

| call | µs per GET |
|---|---|
| `latest()` version lookups, two per GET (a RocksDB reverse scan plus a JSON decode each) | 122 |
| of which `check_key → object_exists → latest` | 71 |
| of which `get_object_full → get_metadata → latest` | 51 |
| serde_json, all callers (45 of it inside the version scans) | 56 |
| `verify_sigv4` (15 µs of it SHA-256) | 30 |
| actix router regex matching (`InnerDispatcher`) | 21 |

## Hashes on this CPU, measured

`hashbench/` (crate versions the server uses, plus alternatives), one hyperthread on wln-0, server stopped:

| hash | 4 KB | 1 MB | MB/s alone | MB/s, sibling busy |
|---|---|---|---|---|
| CRC32C as the server computes it (`crc` 3.4, default `Table<1>`, `Crc` built per call) | 10.1 µs | 2,505 µs | 419 | 413 |
| CRC32C, `crc32c` crate (SSE4.2 `crc32` instruction) | 0.24 µs | 53 µs | 19,715 | 9,931 |
| MD5, `md5` 0.7 (server) | 9.2 µs | 2,324 µs | 451 | 348 |
| MD5, `md-5` 0.10 with asm | 8.4 µs | 2,125 µs | 494 | 455 |
| SHA-256, `sha2` 0.10 (no SHA-NI here) | 19.7 µs | 4,972 µs | 211 | 105 |

`compute_checksum` says CRC32C "is hardware-accelerated (SSE4.2)", but the `crc` crate's default runs one table
lookup per byte. The `crc32c` crate is 47 times faster here. SHA-256 halves exactly when the sibling thread is busy:
both threads compete for the same integer ports. The byte-wise CRC barely changes: it waits on table loads, not on
ports.

## Findings

1. **GETs pay for two identical metadata lookups.** `check_key` finds the latest version, then `get_object_full`
   finds it again. Each is a reverse RocksDB scan plus a JSON decode. Together they are 122 of the GET's 338 µs
   (36%), and the first one alone is 71 µs (21%).
2. **Much of a 4 KB request is generic overhead around the data.** glibc malloc and free take 19% of a
   GET, actix's regex router 7%, JSON decoding of metadata rows 10 to 17%, and SigV4 9%.
3. **1 MB PUTs spend two thirds of their CPU on two hashes.** In the profile, CRC32C takes 2,810 µs and MD5
   3,189 µs of 9,288 µs (30% and 34%). The server does not hash the payload with SHA-256 (0.2%).
4. **1 MB requests copy the body several times.**
   - GET: actix's `TransferEncoding::encode` copies it into its write buffer (258 µs). `LocalXFSBinaryStore::read`
     copies it out of the read buffer (177 µs). The kernel copies it twice more (345 µs, page cache to user, user to
     socket). Fresh 1 MB buffers are zeroed by the kernel on first touch (163 µs, 13.5 page faults per GET).
   - PUT: RS(1,0) `encode` copies the data (271 µs), the handler clones the body `Vec` (199 µs) and collects it
     with another copy (154 µs). Page zeroing adds 199 µs.
5. **A 4 KB PUT crosses many threads.** The handler sends the call to `web::block`, which runs it through
   `bridge::run` (a 64-thread pool behind one `Mutex<Receiver>`), and that thread `block_on`s the cluster runtime,
   which uses `spawn_blocking` for disk work. At 8 vCPUs there are 8 actix, 64 bridge, 164 `wd-bridge-rt` and 257
   `tokio-rt-worker` threads. A PUT costs 12 context switches and 12 to 22 futex calls, against 2 and 5 for a GET.
   The kernel scheduler alone is 12% of a PUT (68 to 83 µs), and 39% of PUT CPU is in the kernel.
6. **The 8 vCPU PUT plateau is serialized commits, not the disk and not the bridge pool.**
   - The node uses 5.7 of 8 vCPUs. The NVMe is "71% util", but its flush await is 0.03 ms and its queue depth 1.1.
     The `../scale` note that PUTs "wait on syncs to the one disk" holds only in the sense that they wait on
     commit rounds. The device itself is lightly loaded.
   - Raising the bridge pool from 64 to 256 threads (`ab-bridge/`, alternated, 2 runs each) changed nothing:
     10,950 and 11,419 PUTs/s at 64, 11,377 and 11,450 at 256.
   - At each context switch (`ab-bridge/raw/sw.folded.gz`, sched_switch with user stacks, 8 vCPUs), PUT threads
     block in:
     - RocksDB's write group (`WriteThread::BlockingAwaitState`): 33%, split evenly between the metadata row
       (`RecordOp::apply`, cluster metadata RocksDB) and the shard index (`store_shard`, shard metadata RocksDB).
     - Our own group commit for segment data (`store_shard → append → wait_for_durable`): 11%, plus 8% contending
       for its lock (`lock_slow`).
     - Idle waits of pool threads: 22%. RocksDB's WAL `Sync`: 4%.
   - So each PUT waits, in order, on three durability paths with their own syncs: two RocksDB databases and one
     append log. fdatasync per PUT falls from 1.30 (1 vCPU) to 0.33 (8 vCPUs) as batching grows. At 8 vCPUs that is
     about 915 synced write groups per second per RocksDB database, about 9 PUTs per group.
   - Inferred, not measured: a commit round costs about 1 ms, while the device spends about 0.2 ms on its write and
     flush. The rest is the leader's work and waking the followers.
7. **The second hyperthread helps unevenly.** Going from 1 to 2 vCPUs on one core, per-op cost rises 1.84 to 1.94×
   for RocksDB, the allocator and JSON (pointer-chasing, cache-heavy code gains least), 1.6× for SHA-256, 1.4× for
   the router regex and scheduler, and 1.27× for kernel networking. The second thread adds 25% GET throughput and
   69% PUT throughput (PUTs leave more stalls to fill).
   - Inferred: the code that gains least shares L1 (32 KiB) and L2 (1 MiB) with its sibling. Without hardware
     counters this can't be confirmed on n2.

## Room to optimise, largest first

Savings are per op on one physical core unless stated. "Measured" means the cost exists as shown. The saving is
what removing or replacing it would save, and it holds only once re-measured in an A/B.

| change | where | saves | basis |
|---|---|---|---|
| CRC32C through the `crc32c` crate (SSE4.2) | 1 MB PUT | about 2.75 ms of 9.29 (30%) | measured: 2,810 µs in the profile, 47× faster in `hashbench` |
| Avoid the 1 MB body copies (encode copy at k=1, body clone, handler copy, actix encode, read copy) and reuse buffers | 1 MB PUT and GET | about 0.8 ms per PUT, about 0.6 ms of 1.52 per GET (40%) | measured per copy above |
| Drop the second `latest()` lookup on GET | 4 KB GET | 51 to 71 µs of 338 (15 to 21%) | measured |
| One durability path per PUT (shard index and metadata row in one synced batch, or the shard index not separately synced) | 4 KB PUT plateau | raises the 8 vCPU ceiling. Size unknown until tried | measured: three serialized commit paths. Mechanism inferred |
| Fewer thread hops on a single node (call the local path without `web::block → bridge → block_on → spawn_blocking`) | 4 KB PUT | part of the 68 µs scheduler, 9 µs futex and 40 µs tokio | measured costs. Saving inferred |
| Binary encoding for metadata rows instead of JSON | 4 KB GET and PUT | most of 56 to 76 µs | measured cost. Saving inferred |
| Faster allocator (jemalloc or mimalloc) | all | part of 66 to 94 µs | measured cost. Saving inferred |
| Route without regex (order routes, or one catch-all with a manual dispatch) | all | most of 21 to 25 µs | measured cost |
| Cache the SigV4 signing key per access key and date | all | about 10 of 30 µs (4 of the 5 HMACs) | measured cost. Saving inferred from the HMAC count |
| Faster MD5 (`md-5` asm) | 1 MB PUT | about 0.2 ms (9%) | measured in `hashbench`. MD5 is serial, so it stays near 2.1 ms per MB |

If the GET items were all taken, a 4 KB GET would drop from about 338 µs to about 200 µs of vCPU time. On CPU-bound
GETs that is about 1.7× the throughput per core. This is inferred and needs an A/B.

## Files

- `per_op.csv`, `buckets.csv`, `offcpu.csv`, `analysis.txt`: the tables above.
- `*.svg`: on-CPU flame graphs, demangled, kernel frames marked.
- `raw/`: per configuration and phase, `perf stat`, `pidstat`, `iostat`, off-CPU, flat, threads, libraries,
  inclusive, and the kernel-tagged folded stacks (`*.all.folded.gz`). Both clients' outputs.
- `ab-bridge/`: the bridge pool A/B and the switch stacks.
- `hashbench/`: source, `Cargo.toml` and results.
- The clients' per-request traces are in the run's tarball only (warpdrive-notes, `cpuprof-sn-2026-11-30.tgz`).
