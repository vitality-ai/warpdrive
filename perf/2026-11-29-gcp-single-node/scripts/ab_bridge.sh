#!/usr/bin/env bash
# ab_bridge.sh, on wlc, detached: does the bridge pool size (WARPDRIVE_BRIDGE_THREADS, default 64) cap PUTs on one
# node at 8 vCPUs? Same build, server, clients and load as cpuprof_sn.sh's c8-4096-n256 (256 clients, 4 KB, text).
# One factor: the pool size, 64 or 256, alternated, 2 runs each, DUR s PUT then DUR s GET.
# In the first 64 run, +12 s: perf record of sched_switch with user stacks (every 20th switch, 4 s), to see which
# user code paths block.
R=${R:-~/abbridge}; rm -rf $R; mkdir -p $R/raw; exec > $R/driver.log 2>&1
log() { echo "$(date -u +%T) $*" | tee -a $R/progress.log; }
DUR=${DUR:-30}; BIN=wd-snfix; IP=10.128.0.50; C2=10.128.0.48; N=256; HALF=128
NSSH="ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -n"
SCP="scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
AK=AKIAIOSFODNN7EXAMPLE; SK=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY
fresh() {  # fresh <bridge threads>
  $NSSH $IP "pkill -x $BIN; for k in \$(seq 1 60); do pgrep -x $BIN >/dev/null || break; sleep 1; done; for p in 9710 10710 11710; do for k in \$(seq 1 30); do ss -ltn | grep -q \":\$p \" || break; sleep 1; done; done; rm -rf /mnt/nvme/wd; mkdir -p /mnt/nvme/wd; cp ~/bins/comp_log.yaml /mnt/nvme/wd/server_log.yaml"
  $NSSH $IP "cd /mnt/nvme/wd; ulimit -n 1048576; env WARPDRIVE_BRIDGE_THREADS=$1 WARPDRIVE_PORT=9710 WARPDRIVE_ADMIN_ACCESS_KEY=$AK WARPDRIVE_ADMIN_SECRET_KEY=$SK setsid nohup taskset -c 0-7 ~/bins/$BIN > node.out 2>&1 < /dev/null &"
  for k in $(seq 1 120); do curl -s -m 2 -o /dev/null -w '%{http_code}' http://$IP:9710/ | grep -q '^[234]' && { sleep 3; return 0; }; sleep 1; done; return 1; }
log "start: $BIN $(sha256sum ~/bins/$BIN | cut -c1-12)"
first=1
for rep in 1 2; do for bt in 64 256; do
  tag=bt$bt-r$rep
  fresh $bt || { log "ABORT $tag"; exit 1; }
  $NSSH $IP "rm -f /mnt/nvme/pm.csv; setsid nohup bash ~/bins/procmon.sh $BIN /mnt/nvme/pm.csv > /dev/null 2>&1 < /dev/null & echo \$! > /mnt/nvme/pm.pid"
  T0=$(date +%s)
  $NSSH $C2 "S3B_DATA=text ~/bins/s3b-z3 http://$IP:9710 '' bench $HALF $DUR 4096" > $R/raw/$tag-b.csv 2> $R/raw/$tag-b.err & cpid=$!
  S3B_DATA=text ~/bins/s3b-z3 http://$IP:9710 "" bench $HALF $DUR 4096 > $R/raw/$tag-a.csv 2> $R/raw/$tag-a.err & apid=$!
  if [ $bt = 64 ] && [ $first = 1 ]; then
    first=0; sleep 12
    $NSSH $IP "cd /dev/shm; sudo perf record -e sched:sched_switch -c 20 --call-graph dwarf,8192 -o sw.data -p \$(pgrep -x $BIN) -- sleep 4 > /dev/null 2>&1"
  fi
  wait $apid $cpid
  $NSSH $IP "kill \$(cat /mnt/nvme/pm.pid)"; $SCP $IP:/mnt/nvme/pm.csv $R/raw/$tag-server.csv
  $NSSH $IP "grep -c -i panicked /mnt/nvme/wd/node.out" > $R/raw/$tag-server.log
  echo "$tag $T0" >> $R/t0.txt
  log "$tag: $(grep -hE '^(put|get),' $R/raw/$tag-a.csv $R/raw/$tag-b.csv | cut -d, -f1,4,5,6,8 | tr '\n' ' ')"
done; done
$NSSH $IP "pkill -x $BIN; sleep 2; cd /dev/shm; sudo perf script -f -i sw.data 2>/dev/null | perl ~/bins/stackcollapse-perf.pl --all > sw.folded; ls -la sw.folded"
$SCP $IP:/dev/shm/sw.folded $R/raw/
log "DONE"
