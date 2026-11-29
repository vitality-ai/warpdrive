#!/usr/bin/env bash
# scale.sh, on wlc, detached: strong and weak scaling of one node (#244 with the GET copy fix, wd-snfix) by vCPUs.
# Server: wln-0 (n2-standard-8, local NVMe), pinned with taskset to C vCPUs, whole physical cores first (both
# hyperthreads), as GCP sells vCPUs. Load: s3_bench on wlc and wln-1 (n2-standard-2 each), half the clients each,
# started together. Per run: fresh data dir, DUR s PUT then DUR s GET, CPU of the server and both clients.
#   strong  the same load at every C: STRONG_4K clients at 4 KB, STRONG_1M at 1 MB
#   weak    load grows with C: WEAK_4K clients per vCPU at 4 KB, WEAK_1M at 1 MB
R=${R:-~/scale}; rm -rf $R; mkdir -p $R/raw; exec > $R/driver.log 2>&1; log() { echo "$(date -u +%T) $*" | tee -a $R/progress.log; }
REPS=${REPS:-2}; DUR=${DUR:-30}; CORES=${CORES:-"1 2 4 8"}; SIZES=${SIZES:-"4096 1048576"}; MODES=${MODES:-"strong weak"}
STRONG_4K=${STRONG_4K:-256}; STRONG_1M=${STRONG_1M:-64}; WEAK_4K=${WEAK_4K:-16}; WEAK_1M=${WEAK_1M:-8}
BIN=wd-snfix; IPS=($(cat ~/ips.txt)); IP=${IPS[0]}; C2=${IPS[1]}
NSSH="ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -n"
SCP="scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
AK=AKIAIOSFODNN7EXAMPLE; SK=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY
$SCP ~/bins/$BIN ~/procmon.sh $IP:bins/ && $SCP ~/bins/s3b-z3 ~/procmon.sh $C2:bins/ || { log "ABORT scp"; exit 1; }
cp ~/procmon.sh ~/bins/
# vCPU lists, whole cores first: core 0's threads, then core 1's, ...
ORDER=$($NSSH $IP "lscpu -p=CPU,CORE | grep -v '^#' | sort -t, -k2,2n -k1,1n | cut -d, -f1 | tr '\n' ' '")
log "server $($NSSH $IP 'nproc; free -g | awk "/Mem/{print \$2}"' | tr '\n' ' ') vCPU order: $ORDER | $BIN $(sha256sum ~/bins/$BIN | cut -c1-12) s3b-z3 $(sha256sum ~/bins/s3b-z3 | cut -c1-12)"
cpus() { echo $ORDER | tr ' ' '\n' | head -$1 | paste -sd, -; }
fresh() {  # fresh <C>
  $NSSH $IP "pkill -x $BIN; for k in \$(seq 1 60); do pgrep -x $BIN >/dev/null || break; sleep 1; done; for p in 9710 10710 11710; do for k in \$(seq 1 30); do ss -ltn | grep -q \":\$p \" || break; sleep 1; done; done; rm -rf /mnt/nvme/wd; mkdir -p /mnt/nvme/wd; cp ~/bins/comp_log.yaml /mnt/nvme/wd/server_log.yaml"
  $NSSH $IP "cd /mnt/nvme/wd; ulimit -n 1048576; env WARPDRIVE_PORT=9710 WARPDRIVE_ADMIN_ACCESS_KEY=$AK WARPDRIVE_ADMIN_SECRET_KEY=$SK setsid nohup taskset -c $(cpus $1) ~/bins/$BIN > node.out 2>&1 < /dev/null &"
  for k in $(seq 1 120); do curl -s -m 2 -o /dev/null -w '%{http_code}' http://$IP:9710/ | grep -q '^[234]' && { sleep 3; return 0; }; sleep 1; done; return 1; }
echo "mode,cores,size,clients,rep,phase,ops_per_s,errors,p50_us,p99_us,server_cores,server_nvme,client1_cores,client2_cores" > $R/summary.csv
run() {  # run <mode> <C> <size> <rep>
  local mode=$1 c=$2 size=$3 rep=$4 n
  if [ $mode = strong ]; then n=$([ $size = 4096 ] && echo $STRONG_4K || echo $STRONG_1M); else n=$(( c * $([ $size = 4096 ] && echo $WEAK_4K || echo $WEAK_1M) )); fi
  local half=$(( (n + 1) / 2 )); local tag=$mode-c$c-$size-n$n-r$rep
  fresh $c || { log "ABORT $tag: node not ready"; exit 1; }
  local actual=$($NSSH $IP "taskset -pc \$(pgrep -x $BIN) | sed 's/.*: //'")
  $NSSH $IP "rm -f /mnt/nvme/pm.csv; setsid nohup bash ~/bins/procmon.sh $BIN /mnt/nvme/pm.csv > /dev/null 2>&1 < /dev/null & echo \$! > /mnt/nvme/pm.pid"
  $NSSH $C2 "rm -f ~/pm.csv; setsid nohup bash ~/bins/procmon.sh s3b-z3 ~/pm.csv > /dev/null 2>&1 < /dev/null & echo \$! > ~/pm.pid"
  rm -f ~/pm.csv; setsid nohup bash ~/bins/procmon.sh s3b-z3 ~/pm.csv > /dev/null 2>&1 < /dev/null & local lpm=$!
  sleep 2; local t0=$(date +%s)
  $NSSH $C2 "S3B_DATA=text ~/bins/s3b-z3 http://$IP:9710 '' bench $half $DUR $size" > $R/raw/$tag-b.csv 2> $R/raw/$tag-b.err & local cpid=$!
  S3B_DATA=text ~/bins/s3b-z3 http://$IP:9710 "" bench $half $DUR $size > $R/raw/$tag-a.csv 2> $R/raw/$tag-a.err
  wait $cpid; local t1=$(date +%s); sleep 2
  kill $lpm; cp ~/pm.csv $R/raw/$tag-client1.csv
  $NSSH $C2 "kill \$(cat ~/pm.pid)"; $SCP $C2:pm.csv $R/raw/$tag-client2.csv
  $NSSH $IP "kill \$(cat /mnt/nvme/pm.pid)"; $SCP $IP:/mnt/nvme/pm.csv $R/raw/$tag-server.csv
  $NSSH $IP "grep -c -i panicked /mnt/nvme/wd/node.out; grep -ciE ' (WARN|ERROR) ' /mnt/nvme/wd/logs/application.log 2>/dev/null" > $R/raw/$tag-server.log
  echo "$t0 $t1 $actual" > $R/raw/$tag-times.txt
  python3 - $R $tag $mode $c $size $n $rep $t0 $t1 $DUR <<'PY' >> $R/summary.csv
import sys
R, tag, mode, c, size, n, rep, t0, t1, dur = sys.argv[1:]; t0, t1, dur = int(t0), int(t1), int(dur)
def phases(f):
    return {l.split(",")[0]: l.strip().split(",") for l in open(f) if l.startswith(("put,", "get,"))}
a, b = phases(f"{R}/raw/{tag}-a.csv"), phases(f"{R}/raw/{tag}-b.csv")
def mean(f, col, lo, hi):
    v = [float(l.split(",")[col]) for l in open(f) if l[0].isdigit() and lo <= int(l.split(",")[0]) <= hi]
    return round(sum(v) / len(v), 2) if v else ""
win = {"put": (t0 + 5, t0 + dur - 1), "get": (t0 + dur + 5, t1 - 1)}
for ph in ("put", "get"):
    if ph not in a or ph not in b: continue
    ops = float(a[ph][5]) + float(b[ph][5]); err = int(a[ph][4]) + int(b[ph][4])
    w = (int(a[ph][3]) + int(b[ph][3])) or 1
    p50 = round((int(a[ph][7]) * int(a[ph][3]) + int(b[ph][7]) * int(b[ph][3])) / w); p99 = max(int(a[ph][9]), int(b[ph][9]))
    lo, hi = win[ph]
    print(",".join(map(str, [mode, c, size, n, rep, ph, round(ops, 1), err, p50, p99, mean(f"{R}/raw/{tag}-server.csv", 1, lo, hi),
          mean(f"{R}/raw/{tag}-server.csv", 3, lo, hi), mean(f"{R}/raw/{tag}-client1.csv", 1, lo, hi), mean(f"{R}/raw/{tag}-client2.csv", 1, lo, hi)])))
PY
  log "$tag cpus=$actual: $(grep "^$mode,$c,$size,$n,$rep," $R/summary.csv | cut -d, -f6-8,11,13,14 | tr '\n' ' ')"
}
for rep in $(seq 1 $REPS); do for size in $SIZES; do for mode in $MODES; do for c in $CORES; do run $mode $c $size $rep; done; done; done; done
$NSSH $IP "pkill -x $BIN"
log "SCALE DONE"
