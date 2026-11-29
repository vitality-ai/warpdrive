#!/usr/bin/env bash
# sn.sh, on wlc, detached: a single node, main (f5f4537, the single-node engine: SQLite metadata, no EC) against
# #244 (df476de, a one-member cluster: RS(1,0), RocksDB metadata, shards in process). Both with defaults, as a user
# runs them, logging at WARN. Node: wln-0 (n2-standard-2, local NVMe). Client: s3_bench on wlc. Per run: fresh data
# dir, 60 s PUT then 60 s GET, CPU and network on the node. REPS runs, build order rotated each run.
source ~/.cargo/env; R=${R:-~/sn}; rm -rf $R; mkdir -p $R/raw; exec > $R/driver.log 2>&1; log() { echo "$(date -u +%T) $*" | tee -a $R/progress.log; }
REPS=${REPS:-3}; DUR=${DUR:-60}; SPECS=${SPECS:-"4096:64 65536:64 1048576:32 8388608:16"}; BUILDS=${BUILDS:-"wd-snmain wd-sn244"}; SRCS=${SRCS:-"main 244"}
log "build"
for b in $SRCS; do
  rm -rf ~/src-sn$b; mkdir -p ~/src-sn$b; tar xzf ~/src-$b.tgz -C ~/src-sn$b 2>/dev/null
  (cd ~/src-sn$b/server && CARGO_TARGET_DIR=~/tgt-1r cargo build --release -q --bin warp_drive) && cp ~/tgt-1r/release/warp_drive ~/bins/wd-sn$b || { log "BUILD FAILED $b"; exit 1; }
done
log "$(for b in $SRCS; do echo -n "wd-sn$b $(sha256sum ~/bins/wd-sn$b | cut -c1-12) src $(cat ~/src-sn$b/COMMIT) "; done)s3b-z3 $(sha256sum ~/bins/s3b-z3 | cut -c1-12)"
IPS=($(cat ~/ips.txt)); IP=${IPS[0]}; NSSH="ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -n"
SCP="scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
AK=AKIAIOSFODNN7EXAMPLE; SK=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY
KILL="for b in wd-244 wd-pr wd-prb wd-fe wd-z wd-redis ba wd-base wd-nat wd-v3 wd-1r wd-snmain wd-sn244 wd-snfix; do pkill -x \$b; done"
for ip in "${IPS[@]}"; do $NSSH $ip "$KILL"; done
$SCP $(for b in $SRCS; do echo -n "$HOME/bins/wd-sn$b "; done) $IP:bins/ || { log "ABORT scp"; exit 1; }
fresh() {  # fresh <binary>
  $NSSH $IP "$KILL; for k in \$(seq 1 60); do pgrep -x wd-snmain >/dev/null || pgrep -x wd-sn244 >/dev/null || pgrep -x wd-snfix >/dev/null || break; sleep 1; done; for p in 9710 10710 11710; do for k in \$(seq 1 30); do ss -ltn | grep -q \":\$p \" || break; sleep 1; done; done; rm -rf /mnt/nvme/wd; mkdir -p /mnt/nvme/wd; cp ~/bins/comp_log.yaml /mnt/nvme/wd/server_log.yaml"
  $NSSH $IP "cd /mnt/nvme/wd; ulimit -n 1048576; env WARPDRIVE_PORT=9710 WARPDRIVE_ADMIN_ACCESS_KEY=$AK WARPDRIVE_ADMIN_SECRET_KEY=$SK setsid nohup ~/bins/$1 > node.out 2>&1 < /dev/null &"
  for k in $(seq 1 120); do curl -s -m 2 -o /dev/null -w '%{http_code}' http://$IP:9710/ | grep -q '^[234]' && { sleep 3; return 0; }; sleep 1; done; return 1; }
echo "build,size,clients,rep,phase,ops,errors,ops_per_s,mean_us,p50_us,p90_us,p99_us" > $R/summary.csv
run() {  # run <build> <size> <clients> <rep>
  local b=$1 size=$2 clients=$3 rep=$4; local tag=$b-$size-c$clients-r$rep
  fresh $b || { log "ABORT $tag: node not ready"; exit 1; }
  $NSSH $IP "rm -f /mnt/nvme/net.txt /mnt/nvme/s.csv; setsid nohup bash ~/bins/netmon.sh /mnt/nvme/net.txt > /dev/null 2>&1 < /dev/null & echo \$! > /mnt/nvme/netmon.pid; setsid nohup bash ~/bins/soak_sampler.sh $b /mnt/nvme/s.csv > /dev/null 2>&1 < /dev/null & echo \$! > /mnt/nvme/sampler.pid"
  sleep 2; local t0=$(date +%s)
  S3B_DATA=text ~/bins/s3b-z3 http://$IP:9710 "" bench $clients $DUR $size > $R/raw/$tag.csv 2> $R/raw/$tag.err
  local t1=$(date +%s); sleep 2
  $NSSH $IP "kill \$(cat /mnt/nvme/netmon.pid) \$(cat /mnt/nvme/sampler.pid) 2>/dev/null"; $SCP $IP:/mnt/nvme/net.txt $R/raw/$tag-net0.txt; $SCP $IP:/mnt/nvme/s.csv $R/raw/$tag-node0.csv
  $NSSH $IP "du -sb /mnt/nvme/wd | cut -f1; grep -c -i panicked /mnt/nvme/wd/node.out; grep -ciE ' (WARN|ERROR) ' /mnt/nvme/wd/logs/application.log 2>/dev/null" > $R/raw/$tag-node0.log
  echo "$t0 $t1" > $R/raw/$tag-times.txt
  while IFS=, read phase bytes cl ops errs rate mean p50 p90 p99; do
    [ "$phase" = put ] || [ "$phase" = get ] || continue
    echo "$b,$size,$clients,$rep,$phase,$ops,$errs,$rate,$mean,$p50,$p90,$p99" >> $R/summary.csv
  done < $R/raw/$tag.csv
  log "$tag: $(grep -E '^(put|get),' $R/raw/$tag.csv | cut -d, -f1,4,5,6,8,9 | tr '\n' ' ')"
}
rotate() { local n=$1; shift; local a=("$@") c=$#; for j in $(seq 0 $((c-1))); do echo -n "${a[$(( (n+j) % c ))]} "; done; }
for rep in $(seq 1 $REPS); do for spec in $SPECS; do IFS=: read size clients <<< "$spec"
  for b in $(rotate $((rep-1)) $BUILDS); do run $b $size $clients $rep; done; done; done
$NSSH $IP "$KILL"
log "SN DONE"
