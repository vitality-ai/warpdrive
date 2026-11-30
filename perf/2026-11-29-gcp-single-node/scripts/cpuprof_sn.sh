#!/usr/bin/env bash
# cpuprof_sn.sh, on wlc, detached: where does one node's CPU go per request, and what does it wait on?
# Same build (wd-snfix), server VM (wln-0, n2-standard-8, pinned with taskset) and load (s3_bench on wlc and wln-1,
# half the clients each, text data) as ../scale. Fresh data directory per configuration, WARN logging.
# Each configuration runs DUR s of PUT then DUR s of GET. In each phase, separate windows so the tools don't overlap:
#   +8 s   perf record (cpu-clock, dwarf stacks) 15 s  -> flat, by thread, by library, inclusive, folded stacks
#   +26 s  10 s of: perf stat (task-clock, switches, faults, syscall counts), pidstat per thread, iostat, timing
#   +40 s  bpftrace off-CPU 10 s                         -> blocked time by thread name and kernel stack
# The n2 VM exposes no hardware counters (cycles, instructions), so there is no IPC.
R=${R:-~/cpuprof-sn}; rm -rf $R; mkdir -p $R/raw; exec > $R/driver.log 2>&1
log() { echo "$(date -u +%T) $*" | tee -a $R/progress.log; }
DUR=${DUR:-60}; BIN=${BIN:-wd-snfix}; IP=10.128.0.50; C2=10.128.0.48
CONFIGS=${CONFIGS:-"1:4096:256 2:4096:256 2:1048576:64 8:4096:256"}
NSSH="ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -n"
SCP="scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
AK=AKIAIOSFODNN7EXAMPLE; SK=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY
ORDER=$($NSSH $IP "lscpu -p=CPU,CORE | grep -v '^#' | sort -t, -k2,2n -k1,1n | cut -d, -f1 | tr '\n' ' '")
cpus() { echo $ORDER | tr ' ' '\n' | head -$1 | paste -sd, -; }
$NSSH $IP "sudo rm -rf /mnt/nvme/prof /dev/shm/prof"
$NSSH $IP "lscpu; free -g; uname -a; lsblk -o NAME,SIZE,MODEL; mount | grep nvme; sha256sum ~/bins/$BIN; perf --version; bpftrace --version" > $R/environment.txt
log "start: $BIN $(sha256sum ~/bins/$BIN | cut -c1-12), s3b-z3 $(sha256sum ~/bins/s3b-z3 | cut -c1-12), vCPU order $ORDER, configs $CONFIGS"
SYSC=$(for s in fsync fdatasync sync_file_range write pwrite64 writev pwritev read pread64 readv recvfrom sendto sendmsg recvmsg epoll_wait epoll_pwait futex io_uring_enter openat close mmap munmap madvise; do printf 'syscalls:sys_enter_%s,' $s; done)raw_syscalls:sys_enter
fresh() {  # fresh <C>
  $NSSH $IP "pkill -x $BIN; for k in \$(seq 1 60); do pgrep -x $BIN >/dev/null || break; sleep 1; done; for p in 9710 10710 11710; do for k in \$(seq 1 30); do ss -ltn | grep -q \":\$p \" || break; sleep 1; done; done; rm -rf /mnt/nvme/wd; mkdir -p /mnt/nvme/wd; cp ~/bins/comp_log.yaml /mnt/nvme/wd/server_log.yaml; sudo rm -rf /dev/shm/prof; mkdir -p /dev/shm/prof"
  $NSSH $IP "cd /mnt/nvme/wd; ulimit -n 1048576; env WARPDRIVE_PORT=9710 WARPDRIVE_ADMIN_ACCESS_KEY=$AK WARPDRIVE_ADMIN_SECRET_KEY=$SK setsid nohup taskset -c $(cpus $1) ~/bins/$BIN > node.out 2>&1 < /dev/null &"
  for k in $(seq 1 120); do curl -s -m 2 -o /dev/null -w '%{http_code}' http://$IP:9710/ | grep -q '^[234]' && { sleep 3; return 0; }; sleep 1; done; return 1; }
at() { local w=$(( $1 - $(date +%s) )); [ $w -gt 0 ] && sleep $w; }
capture() {  # capture <tag> <phase> <phase start epoch>
  local tag=$1 ph=$2 s=$3 p=$tag-$2
  at $(( s + 8 ))
  $NSSH $IP "cd /dev/shm/prof; setsid nohup sudo perf record -F 199 --call-graph dwarf,16384 -o $p.data -p \$(pgrep -x $BIN) -- sleep 15 > /dev/null 2>&1 < /dev/null &"
  echo "$tag $ph perf $(date +%s) $(( $(date +%s) + 15 ))" >> $R/windows.txt
  at $(( s + 26 ))
  echo "$tag $ph stat $(date +%s) $(( $(date +%s) + 10 ))" >> $R/windows.txt
  $NSSH $IP "cd /dev/shm/prof; pid=\$(pgrep -x $BIN); curl -s -m 3 http://localhost:9710/cluster/_internal/timing > $p-timing0.json;
    grep ctxt /proc/\$pid/status > $p-ctx0.txt;
    sudo perf stat -e task-clock,context-switches,cpu-migrations,page-faults,$SYSC -p \$pid -- sleep 10 2> $p-perfstat.txt &
    pidstat -u -w -t -h -p \$pid 10 1 > $p-pidstat.txt & iostat -x -y -d nvme0n1 10 1 > $p-iostat.txt & wait;
    grep ctxt /proc/\$pid/status > $p-ctx1.txt; curl -s -m 3 http://localhost:9710/cluster/_internal/timing > $p-timing1.json"
  at $(( s + 40 ))
  echo "$tag $ph offcpu $(date +%s) $(( $(date +%s) + 10 ))" >> $R/windows.txt
  $NSSH $IP "cd /dev/shm/prof; sudo bpftrace ~/bins/offcpu.bt \$(pgrep -x $BIN) 10 > $p-offcpu.txt 2>&1"
  log "$tag $ph captured"
}
for cfg in $CONFIGS; do
  IFS=: read c size n <<< "$cfg"; tag=c$c-$size-n$n; half=$(( (n + 1) / 2 ))
  fresh $c || { log "ABORT $tag: node not ready"; exit 1; }
  log "$tag server cpus $($NSSH $IP "taskset -pc \$(pgrep -x $BIN) | sed 's/.*: //'")"
  T0=$(date +%s); echo "$tag $T0" >> $R/t0.txt
  $NSSH $C2 "rm -f ~/trace.csv; S3_BENCH_TRACE=~/trace.csv S3B_DATA=text ~/bins/s3b-z3 http://$IP:9710 '' bench $half $DUR $size" > $R/raw/$tag-b.csv 2> $R/raw/$tag-b.err & cpid=$!
  rm -f ~/trace.csv; S3_BENCH_TRACE=~/trace.csv S3B_DATA=text ~/bins/s3b-z3 http://$IP:9710 "" bench $half $DUR $size > $R/raw/$tag-a.csv 2> $R/raw/$tag-a.err & apid=$!
  capture $tag put $T0
  # The GET phase starts once a client has printed its PUT summary and written its PUT trace (one write per
  # line, a few seconds). Wait for both summaries, then a margin. Window ops come from the traces anyway.
  at $(( T0 + DUR )); for k in $(seq 1 120); do grep -q '^put,' $R/raw/$tag-a.csv && grep -q '^put,' $R/raw/$tag-b.csv && break; sleep 0.5; done
  sleep 5
  capture $tag get $(date +%s)
  wait $apid $cpid
  $NSSH $C2 "gzip -f ~/trace.csv"; $SCP $C2:trace.csv.gz $R/raw/$tag-trace-b.csv.gz; gzip -c ~/trace.csv > $R/raw/$tag-trace-a.csv.gz
  $NSSH $IP "grep -c -i panicked /mnt/nvme/wd/node.out; ls /dev/shm/prof" > $R/raw/$tag-server.log
  # Stop the server before post-processing, so perf report doesn't run beside the next load.
  $NSSH $IP "pkill -x $BIN; while pgrep -x perf > /dev/null; do sleep 2; done; mkdir -p /mnt/nvme/prof; sudo mv /dev/shm/prof/* /mnt/nvme/prof/; sudo chown -R \$USER /mnt/nvme/prof"
  log "$tag done: $(grep -hE '^(put|get),' $R/raw/$tag-a.csv $R/raw/$tag-b.csv | cut -d, -f1,4,5,6 | tr '\n' ' ')"
done
log "loads done, post-processing"
$NSSH $IP "cd /mnt/nvme/prof; for d in *.data; do b=\${d%.data}
    sudo perf report -f -i \$d --no-children --sort symbol --stdio -g none --percent-limit 0.2 2>/dev/null | grep -v '^#' | grep -v '^\$' | sed 's/  *-  *-  *$//' > \$b-flat.txt
    sudo perf report -f -i \$d --no-children --sort comm --stdio -g none 2>/dev/null | grep -v '^#' | grep -v '^\$' | sed 's/  *-  *-  *$//' > \$b-threads.txt
    sudo perf report -f -i \$d --no-children --sort dso --stdio -g none 2>/dev/null | grep -v '^#' | grep -v '^\$' | sed 's/  *-  *-  *$//' > \$b-dso.txt
    sudo perf report -f -i \$d --children --sort symbol --stdio -g none --percent-limit 1 2>/dev/null | grep -v '^#' | grep -v '^\$' | sed 's/  *-  *-  *$//' > \$b-inclusive.txt
    sudo perf script -f -i \$d 2>/dev/null | perl ~/bins/stackcollapse-perf.pl > \$b.folded
  done; ls | wc -l"
$SCP "$IP:/mnt/nvme/prof/*.txt" "$IP:/mnt/nvme/prof/*.json" "$IP:/mnt/nvme/prof/*.folded" $R/raw/
for f in $R/raw/*.folded; do b=$(basename $f .folded); perl ~/FlameGraph/flamegraph.pl --title "$b (wd-snfix, one node)" --width 1600 $f > $R/$b.svg; done
# Ops in each capture window, from both clients' per-request traces (start_unix_us).
python3 - $R <<'PY' > $R/window_ops.csv
import sys, gzip, collections
R = sys.argv[1]
wins = [l.split() for l in open(f"{R}/windows.txt")]
print("tag,phase,tool,start,end,ops")
by_tag = collections.defaultdict(list)
for w in wins: by_tag[w[0]].append(w)
for tag, ws in by_tag.items():
    counts = collections.Counter()
    for side in "ab":
        for line in gzip.open(f"{R}/raw/{tag}-trace-{side}.csv.gz", "rt"):
            f = line.split(",")
            if len(f) < 4 or not f[1].isdigit(): continue
            t = int(f[1]) / 1e6
            for i, (_, ph, tool, a, b) in enumerate(ws):
                if f[0] == ph and int(a) <= t < int(b): counts[i] += 1
    for i, (_, ph, tool, a, b) in enumerate(ws):
        print(f"{tag},{ph},{tool},{a},{b},{counts[i]}")
PY
log "DONE"
