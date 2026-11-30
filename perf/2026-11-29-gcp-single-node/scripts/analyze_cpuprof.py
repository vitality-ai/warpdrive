#!/usr/bin/env python3
"""analyze_cpuprof.py <cpuprof dir>: per-op costs and where the CPU goes, from cpuprof_sn.sh's output.

Writes per_op.csv (CPU, switches, syscalls, faults, disk per op), buckets.csv (us per op per bucket, from the
self time of each sample's leaf frame), offcpu.csv (blocked time per op by thread and reason) and prints tables.
Folded stacks are demangled with rustfilt first (raw/*.folded -> raw/*.dm.folded).
"""
import collections, csv, glob, json, os, re, subprocess, sys

D = sys.argv[1]
RAW = f"{D}/raw"

def demangle(path):
    """Demangled copy of a folded file (plain or .gz), cached beside it as .dm.folded."""
    out = re.sub(r"\.folded(\.gz)?$", ".dm.folded", path)
    if not os.path.exists(out):
        import gzip
        with (gzip.open(path, "rb") if path.endswith(".gz") else open(path, "rb")) as i, open(out, "wb") as o:
            subprocess.run(["rustfilt"], input=i.read(), stdout=o, check=True)
    return out

# Leaf-frame buckets, first match wins. Kernel frames end in _[k] (stackcollapse-perf).
USER = [
    ("SHA-256 / HMAC", r"sha2::|sha256|Sha256|hmac|Hmac"),
    ("MD5 (ETag)", r"\bmd5::"),
    ("CRC32C (crc crate, software)", r"\bcrc::|compute_checksum|crc32"),
    ("compression", r"zstd|ZSTD|lz4|LZ4"),
    ("RocksDB", r"rocksdb"),
    ("regex (actix router)", r"regex_automata|regex::|regex_syntax"),
    ("JSON (serde)", r"serde_json|serde::"),
    ("HTTP / actix", r"actix|\bhttp::|httparse|h2::|hyper|bytes::"),
    ("tokio runtime and sync", r"tokio::|mio::|crossbeam|parking_lot|std::sync"),
    ("allocator (glibc)", r"^(malloc|free|cfree|calloc|realloc|_int_malloc|_int_free|malloc_consolidate|unlink_chunk|tcache|__libc_malloc|__libc_free|_int_realloc|alloc::alloc)|^__rust_(alloc|dealloc|realloc)"),
    ("memcpy / memset", r"memcpy|memmove|memset|memcmp|__memcpy|__memmove|rep_movs"),
    ("logging", r"log4rs|\blog::"),
    ("time / formatting", r"chrono|httpdate|core::fmt|alloc::fmt|time::"),
    ("WarpDrive code", r"warp_drive|warp_meta_store|warp_engine"),
]
KERNEL = [
    ("kernel: network", r"tcp_|inet_|sock_|__sys_sendto|__sys_recvfrom|net_rx|ip_|__dev_queue|skb|virtnet|napi|__netif|__x64_sys_sendto|__x64_sys_recvfrom"),
    ("kernel: fs and disk", r"ext4|jbd2|fdatasync|vfs_write|vfs_read|filemap|blk_|nvme|iomap|generic_perform_write|file_write_and_wait|__x64_sys_pwrite64|__x64_sys_write\b|ksys_write|ksys_pwrite|__x64_sys_pread64|copy_page_from_iter|folio"),
    ("kernel: futex", r"futex"),
    ("kernel: epoll", r"ep_poll|epoll"),
    ("kernel: scheduler and switches", r"schedule|finish_task_switch|try_to_wake_up|enqueue|dequeue|pick_next|switch_to|ttwu|select_task_rq|update_curr|psi_"),
    ("kernel: memory and faults", r"page_fault|do_anonymous|handle_mm_fault|clear_page|alloc_pages|__mmap|madvise|zap_|unmap"),
]

def bucket(stack):
    frames = stack.split(";")
    leaf = frames[-1]
    if leaf.endswith("_[k]"):
        # Kernel self time: name it by what the kernel was doing, nearest frame first.
        for f in reversed(frames):
            if not f.endswith("_[k]"):
                break
            for name, rx in KERNEL:
                if re.search(rx, f):
                    return name
        return "kernel: other"
    for name, rx in USER:
        if re.search(rx, leaf):
            return name
    # Unnamed or libc leaf: use the nearest named caller.
    for f in reversed(frames[:-1]):
        for name, rx in USER:
            if re.search(rx, f) and name not in ("WarpDrive code",):
                return name
    return "other user"

def inclusive(stacks, rx):
    r = re.compile(rx)
    return sum(c for s, c in stacks.items() if any(r.search(f) for f in s.split(";")))

def read_folded(p):
    st = collections.Counter()
    for line in open(p):
        line = line.rstrip("\n")
        if not line:
            continue
        s, _, c = line.rpartition(" ")
        st[s] += int(c)
    return st

def perfstat(p):
    out = {}
    for line in open(p):
        m = re.match(r"\s*([\d,.]+)\s+(msec task-clock|[\w:\-]+)", line)
        if m:
            v = float(m.group(1).replace(",", ""))
            out["task_clock_ms" if "task-clock" in m.group(2) else m.group(2)] = v
    return out

def pidstat(p):
    """usr and sys %, summed over threads, from the per-process line (TGID line has TID '-')."""
    usr = sysc = 0.0
    for line in open(p):
        f = line.split()
        if len(f) > 9 and f[0][:1].isdigit() and f[3] == "-":
            # Time UID TGID TID %usr %system %guest %wait %CPU CPU ... Command
            usr, sysc = float(f[4]), float(f[5])
            break
    return usr, sysc

def iostat(p):
    lines = [l.split() for l in open(p) if l.strip()]
    hdr = next(l for l in lines if l and l[0] == "Device")
    row = next(l for l in lines if l and l[0].startswith("nvme"))
    return dict(zip(hdr, row))

def timing_syncs(p):
    try:
        t = open(p).read()
        m = re.search(r"sync_count=(\d+)", t)
        return int(m.group(1)) if m else None
    except FileNotFoundError:
        return None

OFF = [
    ("fdatasync / journal wait", r"jbd2|fdatasync|file_write_and_wait|ext4_sync|wait_on_page_writeback|folio_wait_writeback|blk_mq|io_schedule"),
    ("futex (park, lock, condvar)", r"futex"),
    ("epoll wait (idle for I/O)", r"ep_poll|epoll"),
    ("network wait", r"tcp|sk_wait|sock"),
    ("preempted or yielded", r"__cond_resched|preempt|sched_yield|do_sched_yield"),
    ("sleep / timer", r"nanosleep|hrtimer|schedule_timeout"),
]

def offcpu(p):
    """{(thread, reason): us} from bpftrace's @off_us map."""
    txt = open(p).read()
    res = collections.Counter()
    for m in re.finditer(r"@off_us\[([^,\n]+), \n(.*?)\]: (\d+)", txt, re.S):
        th, stack, us = m.group(1).strip(), m.group(2), int(m.group(3))
        th = re.sub(r"[-_]?\d+$", "", th)
        reason = next((n for n, rx in OFF if re.search(rx, stack)), "other")
        res[(th, reason)] += us
    return res

wins = list(csv.DictReader(open(f"{D}/window_ops.csv")))
ops = {(w["tag"], w["phase"], w["tool"]): int(w["ops"]) for w in wins}
tags = list(dict.fromkeys(w["tag"] for w in wins))

per_op_rows, bucket_rows, off_rows = [], [], []
for tag in tags:
    for ph in ("put", "get"):
        p = f"{tag}-{ph}"
        n_stat, n_perf, n_off = ops[(tag, ph, "stat")], ops[(tag, ph, "perf")], ops[(tag, ph, "offcpu")]
        ps = perfstat(f"{RAW}/{p}-perfstat.txt")
        usr, sysp = pidstat(f"{RAW}/{p}-pidstat.txt")
        io = iostat(f"{RAW}/{p}-iostat.txt")
        s0, s1 = timing_syncs(f"{RAW}/{p}-timing0.json"), timing_syncs(f"{RAW}/{p}-timing1.json")
        cpu_us = ps["task_clock_ms"] * 1000 / n_stat
        row = {
            "config": tag, "phase": ph, "ops_per_s": round(n_stat / 10), "cpu_us_per_op": round(cpu_us, 1),
            "cores_used": round(ps["task_clock_ms"] / 10000, 2),
            "user_pct_of_cpu": round(100 * usr / (usr + sysp), 1) if usr + sysp else "",
            "ctx_switches_per_op": round(ps["context-switches"] / n_stat, 2),
            "migrations_per_op": round(ps["cpu-migrations"] / n_stat, 3),
            "page_faults_per_op": round(ps["page-faults"] / n_stat, 3),
            "syscalls_per_op": round(ps["raw_syscalls:sys_enter"] / n_stat, 2),
        }
        for s in ("fdatasync", "fsync", "write", "pwrite64", "pread64", "recvfrom", "sendto", "epoll_wait", "futex"):
            row[f"{s}_per_op"] = round(ps.get(f"syscalls:sys_enter_{s}", 0) / n_stat, 3)
        row["engine_syncs_per_op"] = round((s1 - s0) / n_stat, 3) if s0 is not None and s1 is not None else ""
        row["nvme_w_per_s"], row["nvme_f_per_s"] = io.get("w/s"), io.get("f/s")
        row["nvme_w_await_ms"], row["nvme_f_await_ms"], row["nvme_aqu"], row["nvme_util"] = io.get("w_await"), io.get("f_await"), io.get("aqu-sz"), io.get("%util")
        row["nvme_wkB_per_op"] = round(float(io.get("wkB/s", 0)) * 10 / n_stat, 2)
        per_op_rows.append(row)

        # all.folded: stackcollapse-perf --all, which tags kernel frames with _[k].
        src = next(f for f in (f"{RAW}/{p}.all.folded.gz", f"{RAW}/{p}.all.folded", f"{RAW}/{p}.folded") if os.path.exists(f))
        st = read_folded(demangle(src))
        tot = sum(st.values())
        b = collections.Counter()
        for s, c in st.items():
            b[bucket(s)] += c
        for name, c in b.most_common():
            bucket_rows.append({"config": tag, "phase": ph, "bucket": name, "share_pct": round(100 * c / tot, 2),
                                "us_per_op": round(cpu_us * c / tot, 2)})
        # A few inclusive views, for code paths whose cost is spread over many leaf frames.
        for name, rx in [("incl: SigV4 verify", r"auth::.*(verify|sigv4|signature|authenticate)"),
                         ("incl: RocksDB", r"rocksdb"),
                         ("incl: md5_etag", r"md5_etag|md5::compute"),
                         ("incl: compute_checksum (CRC32C)", r"compute_checksum"),
                         ("incl: actix router regex", r"regex_automata|regex::"),
                         ("incl: warp_meta_store (any)", r"warp_meta_store"),
                         ("incl: fdatasync syscall", r"fdatasync"),
                         ("incl: sendto/recvfrom", r"__x64_sys_sendto|__x64_sys_recvfrom"),
                         ("incl: pwrite64/write", r"__x64_sys_pwrite64|__x64_sys_write_"),
                         ("incl: futex syscall", r"__x64_sys_futex"),
                         ("incl: epoll_wait", r"__x64_sys_epoll_wait"),
                         ("incl: allocator", r"^malloc$|^cfree$|_int_malloc|_int_free|^free$")]:
            c = inclusive(st, rx)
            bucket_rows.append({"config": tag, "phase": ph, "bucket": name, "share_pct": round(100 * c / tot, 2),
                                "us_per_op": round(cpu_us * c / tot, 2)})

        off = offcpu(f"{RAW}/{p}-offcpu.txt")
        for (th, reason), us in sorted(off.items(), key=lambda x: -x[1]):
            off_rows.append({"config": tag, "phase": ph, "thread": th, "reason": reason,
                             "seconds_in_10s": round(us / 1e6, 2), "us_per_op": round(us / n_off, 1)})

def write(name, rows):
    with open(f"{D}/{name}", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        w.writeheader(); w.writerows(rows)

write("per_op.csv", per_op_rows); write("buckets.csv", bucket_rows); write("offcpu.csv", off_rows)
for r in per_op_rows:
    print({k: v for k, v in r.items()})
print()
for tag in tags:
    for ph in ("put", "get"):
        rows = [r for r in bucket_rows if r["config"] == tag and r["phase"] == ph]
        print(f"== {tag} {ph}")
        for r in rows:
            print(f"  {r['bucket']:38s} {r['share_pct']:6.2f}%  {r['us_per_op']:8.2f} us/op")
        orows = [r for r in off_rows if r["config"] == tag and r["phase"] == ph][:10]
        for r in orows:
            print(f"  OFF {r['thread']:20s} {r['reason']:30s} {r['seconds_in_10s']:7.2f} s {r['us_per_op']:8.1f} us/op")
