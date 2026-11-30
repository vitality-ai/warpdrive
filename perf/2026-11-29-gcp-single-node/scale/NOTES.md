# One node: strong and weak scaling by vCPUs

Question: how does one node (#244 with the GET copy fix, 965ac8f: a one-member cluster, RS(1,0), RocksDB metadata)
scale with CPU, and what stops it?

- **Strong scaling:** the same load at every size of node. Speedup S(n) = X(n) / X(1), efficiency S(n) / n.
- **Weak scaling:** load grows with the node (clients per vCPU fixed). Ideal is flat throughput per vCPU and flat
  latency.

## Setup

- Server: wln-0 resized to n2-standard-8 (8 vCPUs, 31 GB, one 375 GB local NVMe, ext4 noatime). One VM for every
  point: the server is pinned with `taskset` to n vCPUs, whole physical cores first. vCPUs 0 and 4 share core 0, so
  the order is 0,4,1,5,2,6,3,7. 1 vCPU is one hyperthread, 2 vCPUs one physical core, 8 vCPUs four cores.
- Load: `s3_bench` (00e9dde7) on two n2-standard-2 VMs (`wlc`, wln-1), half the clients each, started together.
  Text data. 30 s PUT then 30 s GET. Fresh data directory per run, defaults, WARN logging. 2 runs per point.
- Strong: 256 clients at 4 KB, 64 at 1 MB. Weak: 16 clients per vCPU at 4 KB, 8 per vCPU at 1 MB.
- Sampled every 2 s (`../scripts/procmon.sh`): server CPU in cores used, NVMe busy %, CPU of each client process.
- Driver `../scripts/scale.sh`, means `means.csv`, plot `scaling.png` (`../scripts/plot_scale.py`).
- 0 errors and 0 panics in all 64 runs. The run-to-run spread is within 7% everywhere (`means.csv`).

![scaling](scaling.png)

## 4 KB: CPU-bound, as intended

Mean of 2 runs, ops/s, and server cores used:

| vCPUs | strong PUT | strong GET | weak PUT (p50) | weak GET (p50) | cores used PUT / GET | NVMe busy (PUT) |
|---|---|---|---|---|---|---|
| 1 | 2,993 | 5,335 | 2,490 (6.0 ms) | 5,507 (2.8 ms) | 1.0 / 1.0 | 54-67% |
| 2 | 4,485 | 6,738 | 4,035 (7.6 ms) | 7,193 (4.2 ms) | 2.0 / 2.0 | 55-70% |
| 4 | 8,198 | 12,655 | 7,715 (7.9 ms) | 13,089 (4.7 ms) | 3.9 / 4.0 | 62-76% |
| 8 | 11,298 | 24,833 | 11,218 (11.0 ms) | 25,274 (4.8 ms) | 6.0 / 7.8 | 71-75% |

1. **GETs scale almost linearly per physical core.** From one core (2 vCPUs) to four (8 vCPUs), strong GET goes
   6,738 to 24,833: 92% efficiency. Weak GET latency holds at 4.2 to 4.8 ms while load grows 4x. The second
   hyperthread on a core adds only 26% (1 to 2 vCPUs), which is what a hyperthread gives on CPU-bound work.
2. **PUTs fall off at 8 vCPUs.** Four cores give 2.5x one core (63% efficiency), and the server uses only 6.0 of
   its 8 vCPUs: it isn't CPU-bound there. The NVMe is 71 to 76% busy and weak PUT p50 rises from 7.9 to 11.0 ms,
   so PUTs wait on syncs to the one disk. Up to 4 vCPUs they scale at 91 to 96% per core.
   Profiled later (`../cpuprof`): the device is lightly loaded (flush await 0.03 ms, queue depth 1.1). PUTs wait on
   three serialized commit paths per PUT, not on the disk itself.
3. Clients were never the limit at 4 KB: at most 1.3 of each client's 2 vCPUs.

## 1 MB: the node outgrows the test setup at 4 vCPUs

| vCPUs | strong PUT | strong GET | weak PUT | weak GET | server cores PUT / GET | clients' cores (each, PUT) |
|---|---|---|---|---|---|---|
| 1 | 134 | 1,042 | 124 | 1,176 | 1.0 / 1.0 | 0.5-0.7 |
| 2 | 213 | 1,306 | 199 | 1,348 | 2.0 / 2.0 | 0.9-1.1 |
| 4 | 352 | 1,876 | 350 | 1,869 | 3.2-3.4 / 2.8 | 1.9-2.0 |
| 8 | 354 | 1,883 | 358 | 1,884 | 3.1 / 2.6 | 2.0 |

4. **Up to 4 vCPUs, 1 MB scales like 4 KB.** PUT and GET use every vCPU at 1 and 2, and PUT gains 1.6x from the
   second hyperthread (not profiled, so the reason isn't known).
5. **From 4 vCPUs on, the limits are outside the server.** The server has idle CPU (2.6 to 3.4 cores used of 4 or 8).
   - GET flattens at 1,883 ops/s, 1.97 GB/s, 15.8 Gb/s: the n2-standard-8's 16 Gb/s network egress cap.
   - PUT flattens at about 355 ops/s because both client VMs are at 1.96 to 1.98 of their 2 vCPUs (signing and
     sending 1 MB bodies). The NVMe is 58 to 80% busy there, so the disk is near its limit too.
   So 1 MB numbers at 4 and 8 vCPUs are lower bounds on the node, not its capacity.
6. **The ~176 1 MB PUTs/s cap seen in every earlier run was the single 2-vCPU client.** With two clients, one
   physical core already does 213.

## What this means

- For small objects a node scales with cores: about 6,200 GETs/s and 4,100 PUTs/s per physical core at 4 KB
  (both hyperthreads), until PUTs reach the disk's sync rate (about 11,000 PUTs/s on one local NVMe here).
- PUTs are the first to stop scaling on one disk. More disks per node, or fewer syncs per PUT, would move it.
- To find a node's capacity for large objects, the load needs more client CPU and a bigger network than one 8-vCPU
  VM has. That needs more quota, or a smaller server with more client VMs.
- Same machine at 2 vCPUs, for context: these runs give 4,485 PUTs/s at 4 KB against 3,481 on a whole
  n2-standard-2 with one client (`../fix-ab`). Different VM shapes and client counts, so not a like-for-like
  comparison.
