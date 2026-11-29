# Single node: main, #244, and #244 with the GET copy fix

Question: does #244's GET copy fix (965ac8f) remove the large-GET regression against main found in `../ab`?

Builds: main (f5f4537), #244 (df476de), #244 with the fix (965ac8f). Same setup as `../ab`: wln-0 alone
(n2-standard-2, local NVMe), defaults, WARN logging, fresh data directory per run, `s3_bench` on `wlc`, text data,
30 s PUT then 30 s GET, 3 runs per cell, build order rotated. Driver `../scripts/sn.sh`
(`SRCS="main 244 fix"`).

Mean of 3 runs, ops/s (min to max):

| Size, clients | Phase | main | #244 | #244 + fix |
|---|---|---|---|---|
| 4 KB, 64 | PUT | 1,150 (1,132-1,163) | 3,494 (3,465-3,509) | 3,481 (3,454-3,495) |
| | GET | 5,740 (5,737-5,744) | 6,341 (6,301-6,377) | 6,280 (6,269-6,299) |
| 1 MB, 32 | PUT | 175 (173-178) | 178 (176-180) | 179 (177-182) |
| | GET | 1,109 (1,099-1,115) | 888 (881-893) | 1,118 (1,116-1,119) |
| 8 MB, 16 | PUT | 23.2 (23.0-23.5) | 22.0 (21.6-22.4) | 22.6 (22.4-22.7) |
| | GET | 136 (134-137) | 95 (94-96) | 137 (135-140) |

Errors: 2 on main (8 MB PUTs, the server closed the connection mid-upload: "connection closed before message
completed"), 0 on #244 and on the fix. Main also had 1 such error in `../ab`. Not investigated, since only main's
single-node engine, which #244 replaces, hit it.

## Findings

1. **The fix removes the regression.** Large GETs go from -20% (1 MB) and -30% (8 MB) against main to even with
   main: 1,118 vs 1,109 at 1 MB, 137 vs 136 at 8 MB.
2. **Nothing else moves.** 4 KB PUT and GET and all PUTs are within run noise of #244 without the fix.
3. **Against main, #244 with the fix:** PUT 3.0x at 4 KB, GET +9% at 4 KB, and even at 1 MB and 8 MB.
