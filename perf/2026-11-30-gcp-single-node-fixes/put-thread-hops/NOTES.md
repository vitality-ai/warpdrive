# PUT awaits its metadata write in place: A/B against main on one node

Question: the profile (`../../2026-11-29-gcp-single-node/cpuprof`) found a 4 KB PUT costing 12 to 13 context
switches and 12 to 22 futex calls. On a single node, the hand-offs are:

1. The HTTP worker (actix) awaits the blob write. `LocalFirst::put_shard` sends the local shard to the blocking pool
   (`spawn_blocking`): segment append, group commit sync, then the shard-index RocksDB write with its WAL sync.
2. The HTTP worker sends the metadata write to the bridge runtime (`bridge::spawn`) and awaits it. A bridge worker
   takes the key's lock, reads the current versions (RocksDB scan, JSON decode), and writes each row.
3. Each row write goes to that runtime's blocking pool (`apply_locally`, `spawn_blocking`): RocksDB write, WAL sync.

Hops 1 and 3 wait on syncs and must stay off the event loop. Hop 2 only moves an async future between runtimes.
Prediction: awaiting the future on the HTTP worker removes one hand-off and wake-up per PUT, part of the profile's
68 µs scheduler, 9 µs futex and 40 µs tokio per PUT.

## Builds

- A: main, 9d85109 (`wd-m256`, sha256 b9906185a919).
- B: `fix-put-thread-hops`, b46af9e (`wd-hop`, sha256 dcf92297f035). `MetadataService::put_object_full_async` awaits
  the store's future directly instead of `bridge::spawn(fut).await`. The row writes still go to a blocking pool.
- Built on wlc with the same toolchain and target directory. Tests: 260 passed, 0 failed. A new test, on the bitcask
  and SQLite engines, awaits the PUT metadata write and an overwrite on a single-threaded runtime.

## Setup

- 2 vCPUs: same as `../crc32c`. wln-0 pinned to one physical core (vCPUs 0 and 4), two client VMs, 4 KB with 256
  clients, 60 s PUT then 60 s GET, A B A B A B. Results in this directory.
- 8 vCPUs: the same, unpinned (`CPUS=0-7`). Results in `vcpu8/`.
- Profiles: `../../2026-11-29-gcp-single-node/scripts/cpuprof_sn.sh` with `BIN=wd-m256` and `BIN=wd-hop`, 2 vCPUs,
  4 KB, 256 clients, one run each. Thread shares, `perf stat` and folded stacks in `profiles/`.
- 0 errors and 0 panics in all 12 A/B runs.

## Results

Mean of 3 runs, with min to max.

| | A: main | B: no bridge hop | B against A |
|---|---|---|---|
| 2 vCPUs, 4 KB PUT ops/s | 4,001 (3,996 to 4,010) | 3,723 (3,693 to 3,745) | -7.0% |
| 2 vCPUs, 4 KB PUT CPU µs/op | 512.9 (504.9 to 523.7) | 544.4 (536.1 to 549.6) | +31.5 µs, +6.1% |
| 2 vCPUs, 4 KB PUT p50 / p99 ms | 61.5 / 124 | 58.7 / 204 | -4.5% / +64% |
| 2 vCPUs, switches per PUT | 13.3 | 14.6 | +9.5% |
| 2 vCPUs, 4 KB GET ops/s | 5,909 | 6,037 | +2.2% |
| 8 vCPUs, 4 KB PUT ops/s | 10,504 (10,423 to 10,546) | 10,897 (10,868 to 10,932) | +3.7% |
| 8 vCPUs, 4 KB PUT CPU µs/op | 591.4 (589.7 to 594.4) | 579.7 (579.0 to 580.0) | -11.7 µs, -2.0% |
| 8 vCPUs, 4 KB PUT p50 / p99 ms | 23.8 / 52.8 | 22.9 / 51.3 | -3.7% / -2.8% |
| 8 vCPUs, switches per PUT | 12.1 | 11.4 | -5.6% |

Profiles, 2 vCPUs, 4 KB PUT, per PUT in the same 10 s window:

| | main | B |
|---|---|---|
| context switches | 12.7 | 13.6 |
| futex calls | 12.5 | 13.5 |
| fdatasync | 0.83 | 0.90 |
| CPU share: HTTP workers (actix) | 47.8% | 69.0% |
| CPU share: bridge runtime | 35.2% | 0% |
| CPU share: blocking pool | 15.7% | 30.2% |
| HTTP workers' time in the RocksDB version scan | 1.4% | 8.3% |
| HTTP workers' time in JSON | 9.0% | 14.0% |

## Findings

1. **The prediction didn't hold on one core.** PUTs drop 7%, cost 6% more CPU, and p99 rises 64%. With 8 vCPUs, they
   gain 3.7% and cost 2% less. No PR: the change helps only where there are spare HTTP workers.
2. **Why, from the profiles.** The future didn't only hold awaits. It also does synchronous work between them:
   - the key's lock
   - the version read, a RocksDB reverse scan plus a JSON decode
   - building the rows
   On main, that ran on the bridge runtime's threads. In B it runs on the HTTP workers' event loops. With 2 vCPUs
   there are 2 of them, and each runs it inline, ahead of every other connection's request. That is the p99 jump.
3. **Syncs batch less.** fdatasync per PUT rises from 0.83 to 0.90. Row writes now reach RocksDB from 2 event loops
   one after another, instead of from many bridge tasks at once, so each WAL sync group holds fewer of them.
4. **The hand-off itself is cheap next to that.** At 8 vCPUs, B saves 0.7 switches per PUT and 11.7 µs of CPU. The
   saving is real but small, and on one core the inline work outweighs it.

## Proposed design (not implemented)

The aim stays: fewer hand-offs per PUT, with no synchronous work on the event loop and no change to durability order.

- **One blocking job per PUT on a node writing its own copy.** When every shard and row of a PUT lands on this node
  (a one-member cluster, or the local part of a larger one), run the shard store and the metadata update in one
  `spawn_blocking` closure, in today's order:
  1. segment append and group-commit sync
  2. shard-index write
  3. lock, version read, row writes
  That makes one hand-off per PUT, against three or more today, and keeps the reads off the event loop.
- **What it touches.** The PUT path in the object layer (`blob_store` plus `ReplicatedMetadataStore::put_object_v2`)
  and `LocalFirst`. The order data → shard index → rows stays the same. Remote peers keep the async path.
- **Risk.** It splits the PUT path into local and remote branches, and both must keep the same ordering and quorum
  rules. Jepsen and the 5-node S3 suite would need to cover both. It also narrows "single node = one-member cluster"
  unless the local branch is written as the general "this node's share of the write".
- **Related.** The bigger item from the profile, one durability path per PUT, would merge the three syncs (segment,
  shard index, metadata rows). That change and this one should be designed together.
