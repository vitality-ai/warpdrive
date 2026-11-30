#!/usr/bin/env bash
# abfix.sh, on wlc, detached: A/B of one fix against main on one node, alternating A B A B A B.
# Server: wln-0 (n2-standard-8, local NVMe) pinned with taskset to one physical core (vCPUs 0 and 4). Load: s3_bench
# on wlc and wln-1, half the clients each, text data. Fresh data directory per run, WARN logging.
# Each run: DUR s PUT then DUR s GET. In each phase, perf stat (task-clock, switches, faults) over a 20 s window
# starting 15 s in, and the ops in that window from both clients' per-request traces: CPU per op = task-clock / ops.
#   ABGROUPS="name:size:clients:binA:binB ..."
#   BENCH=<client binary in ~/bins> (default s3b-z3), BENV="VAR=value ..." extra client environment,
#   e.g. BENCH=s3b-hb BENV=S3B_GET_METHOD=HEAD sends HEAD in the read phase.
R=${R:-~/abfix}; rm -rf $R; mkdir -p $R/raw; exec > $R/driver.log 2>&1
log() { echo "$(date -u +%T) $*" | tee -a $R/progress.log; }
BENCH=${BENCH:-s3b-z3}; BENV=${BENV:-}; DUR=${DUR:-60}; REPS=${REPS:-3}; WIN=20; IP=10.128.0.50; C2=10.128.0.48; CPUS=${CPUS:-0,4}
ABGROUPS=${ABGROUPS:-"crc1m:1048576:64:wd-m256:wd-crc crc4k:4096:256:wd-m256:wd-crc lat4k:4096:256:wd-m256:wd-lat"}
NSSH="ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -n"
SCP="scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
AK=AKIAIOSFODNN7EXAMPLE; SK=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY
BINS=$(for g in $ABGROUPS; do IFS=: read _ _ _ a b <<< "$g"; echo $a $b; done | tr ' ' '\n' | sort -u)
for b in $BINS; do $SCP ~/bins/$b $IP:bins/ || { log "ABORT scp $b"; exit 1; }; done
$SCP ~/bins/$BENCH $C2:bins/ || { log "ABORT scp $BENCH"; exit 1; }
KILL=$(for b in $BINS; do echo -n "pkill -x $b; "; done); PGREP=$(echo $BINS | tr ' ' '|')
log "start: $(for b in $BINS; do echo -n "$b $(sha256sum ~/bins/$b | cut -c1-12) "; done) $BENCH $(sha256sum ~/bins/$BENCH | cut -c1-12) $BENV, cpus $CPUS, groups $ABGROUPS"
$NSSH $IP "lscpu; free -g; uname -a; lsblk -o NAME,SIZE,MODEL; mount | grep nvme; sha256sum ~/bins/wd-*; perf --version" > $R/environment.txt
at() { local w=$(( $1 - $(date +%s) )); [ $w -gt 0 ] && sleep $w; }
fresh() {  # fresh <bin>
  $NSSH $IP "$KILL for k in \$(seq 1 60); do pgrep -x '$PGREP' >/dev/null || break; sleep 1; done; for p in 9710 10710 11710; do for k in \$(seq 1 30); do ss -ltn | grep -q \":\$p \" || break; sleep 1; done; done; rm -rf /mnt/nvme/wd; mkdir -p /mnt/nvme/wd; cp ~/bins/comp_log.yaml /mnt/nvme/wd/server_log.yaml"
  $NSSH $IP "cd /mnt/nvme/wd; ulimit -n 1048576; env WARPDRIVE_PORT=9710 WARPDRIVE_ADMIN_ACCESS_KEY=$AK WARPDRIVE_ADMIN_SECRET_KEY=$SK setsid nohup taskset -c $CPUS ~/bins/$1 > node.out 2>&1 < /dev/null &"
  for k in $(seq 1 120); do curl -s -m 2 -o /dev/null -w '%{http_code}' http://$IP:9710/ | grep -q '^[234]' && { sleep 3; return 0; }; sleep 1; done; return 1; }
pstat() {  # pstat <tag> <phase> <phase start> <bin>
  at $(( $3 + 15 )); echo "$1 $2 $(date +%s) $(( $(date +%s) + WIN ))" >> $R/windows.txt
  $NSSH $IP "sudo perf stat -x, -e task-clock,context-switches,page-faults -p \$(pgrep -x $4) -- sleep $WIN 2>&1 >/dev/null" > $R/raw/$1-$2-perfstat.csv
}
echo "group,size,clients,rep,arm,bin,phase,ops_per_s,errors,p50_us,p99_us,win_ops,task_clock_ms,cores,cpu_us_per_op,switches_per_op,faults_per_op" > $R/summary.csv
run() {  # run <group> <size> <clients> <rep> <arm> <bin>
  local g=$1 size=$2 n=$3 rep=$4 arm=$5 bin=$6; local half=$(( (n + 1) / 2 )); local tag=$g-r$rep-$arm
  fresh $bin || { log "ABORT $tag: node not ready"; exit 1; }
  local T0=$(date +%s)
  $NSSH $C2 "rm -f ~/trace.csv; S3_BENCH_TRACE=~/trace.csv S3B_DATA=text env $BENV ~/bins/$BENCH http://$IP:9710 '' bench $half $DUR $size" > $R/raw/$tag-b.csv 2> $R/raw/$tag-b.err & local cpid=$!
  rm -f ~/trace.csv; S3_BENCH_TRACE=~/trace.csv S3B_DATA=text env $BENV ~/bins/$BENCH http://$IP:9710 "" bench $half $DUR $size > $R/raw/$tag-a.csv 2> $R/raw/$tag-a.err & local apid=$!
  pstat $tag put $T0 $bin
  # GET starts once both clients have printed their PUT summary and written their PUT trace.
  at $(( T0 + DUR )); for k in $(seq 1 120); do grep -q '^put,' $R/raw/$tag-a.csv && grep -q '^put,' $R/raw/$tag-b.csv && break; sleep 0.5; done
  sleep 5; pstat $tag get $(date +%s) $bin
  wait $apid $cpid
  $NSSH $C2 "gzip -f ~/trace.csv"; $SCP $C2:trace.csv.gz $R/raw/$tag-trace-b.csv.gz; gzip -c ~/trace.csv > $R/raw/$tag-trace-a.csv.gz
  $NSSH $IP "grep -c -i panicked /mnt/nvme/wd/node.out" > $R/raw/$tag-panics.txt
  python3 - $R $tag $g $size $n $rep $arm $bin <<'PY' >> $R/summary.csv
import sys, gzip
R, tag, g, size, n, rep, arm, binname = sys.argv[1:]
wins = {l.split()[1]: (int(l.split()[2]), int(l.split()[3])) for l in open(f"{R}/windows.txt") if l.split()[0] == tag}
def summ(side):
    return {l.split(",")[0]: l.strip().split(",") for l in open(f"{R}/raw/{tag}-{side}.csv") if l.startswith(("put,", "get,"))}
a, b = summ("a"), summ("b")
cnt = {"put": 0, "get": 0}
for side in "ab":
    for line in gzip.open(f"{R}/raw/{tag}-trace-{side}.csv.gz", "rt"):
        f = line.split(",")
        if len(f) < 4 or f[0] not in wins: continue
        t = int(f[1]) / 1e6; lo, hi = wins[f[0]]
        if lo <= t < hi: cnt[f[0]] += 1
for ph in ("put", "get"):
    st = {}
    for l in open(f"{R}/raw/{tag}-{ph}-perfstat.csv"):
        p = l.strip().split(",")
        if len(p) > 2 and p[0].replace(".", "").isdigit(): st[p[2]] = float(p[0])
    ops = float(a[ph][5]) + float(b[ph][5]); err = int(a[ph][4]) + int(b[ph][4]); w = int(a[ph][3]) + int(b[ph][3]) or 1
    p50 = round((int(a[ph][7]) * int(a[ph][3]) + int(b[ph][7]) * int(b[ph][3])) / w); p99 = max(int(a[ph][9]), int(b[ph][9]))
    tc = st.get("task-clock", 0); wo = cnt[ph] or 1; lo, hi = wins[ph]
    print(",".join(map(str, [g, size, n, rep, arm, binname, ph, round(ops, 1), err, p50, p99, cnt[ph], round(tc, 1), round(tc / 1000 / (hi - lo), 3),
          round(tc * 1000 / wo, 1), round(st.get("context-switches", 0) / wo, 2), round(st.get("page-faults", 0) / wo, 2)])))
PY
  log "$tag $bin: $(grep "^$g,$size,$n,$rep,$arm," $R/summary.csv | cut -d, -f7,8,12,14,15 | tr '\n' ' ')"
}
for gs in $ABGROUPS; do
  IFS=: read g size n binA binB <<< "$gs"
  for rep in $(seq 1 $REPS); do run $g $size $n $rep A $binA; run $g $size $n $rep B $binB; done
done
$NSSH $IP "$KILL true"
log "AB DONE"
