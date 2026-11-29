# Single node: main against #244 (a one-member cluster)

Question: what does a single node gain or lose when it runs the cluster engine (#244, df476de: RS(1,0), RocksDB
metadata, 64 MB segment files, shards stored in process) instead of main's single-node engine (f5f4537: SQLite
metadata, raw file offsets)?

Setup: wln-0 alone (n2-standard-2, local NVMe), default settings for each build, logging at WARN, fresh data
directory per run. `s3_bench` (00e9dde7) on `wlc`, text data. 30 s PUT then 30 s GET, 3 runs per cell, build
order rotated. Driver `../scripts/sn.sh`. Binaries: main 39e48e11a9ce, #244 2a09ece82729.

Mean of 3 runs, ops/s (min to max), and p50:

| Size, clients | Phase | main | #244 | Change |
|---|---|---|---|---|
| 4 KB, 64 | PUT | 1,175 (1,164-1,193), 54.5 ms | 3,545 (3,536-3,550), 17.3 ms | +202% |
| | GET | 5,739 (5,691-5,807), 10.3 ms | 6,299 (6,242-6,330), 9.4 ms | +10% |
| 64 KB, 64 | PUT | 902 (896-908), 70.1 ms | 1,747 (1,735-1,760), 34.8 ms | +94% |
| | GET | 4,711 (4,669-4,761), 12.5 ms | 4,930 (4,884-5,011), 12.0 ms | +5% |
| 1 MB, 32 | PUT | 175 (173-177), 171 ms | 180 (178-181), 169 ms | +2% |
| | GET | 1,122 (1,104-1,138), 27.3 ms | 869 (849-882), 36.3 ms | -23% |
| 8 MB, 16 | PUT | 23.3 (23-23), 598 ms | 22.5 (22-23), 612 ms | -3% |
| | GET | 133 (130-139), 117 ms | 92 (92-93), 171 ms | -31% |

1 error in 48 phases: one 8 MB PUT on main (broken pipe).

## Findings

1. **Small PUTs: 3x at 4 KB and 2x at 64 KB.** RocksDB metadata with group commit, against SQLite.
2. **Large GETs are slower: -23% at 1 MB, -31% at 8 MB.** #244's node is at 99% CPU there, main's at 84 to 95%.
   A profile of 8 MB GETs on #244 (`profile-8mb-get-244.txt`) is almost all moving and zeroing bytes: libc
   memmove 48%, kernel copies 16%, zeroing fresh pages 12%. The cluster GET path copies each object more than
   main does: the decoder concatenates the shards into a new buffer even for k = 1 (`ec.rs`), and each slice
   is copied out of the cached blob (`blob_store.rs`, `bytes[start..end].to_vec()`). Each GET also allocates
   fresh multi-MB buffers whose pages the kernel has to zero. Both copies are still on the newest branch (#252).
3. **1 MB and 8 MB PUTs are equal.** Both hit the same ~176 MB/s limit seen on the 5-node cluster, outside the
   server's handler.
4. Memory: #244's node peaks at 410 to 740 MB RSS against 30 to 530 MB on main (RocksDB's block cache and the
   256 MB blob cache).
