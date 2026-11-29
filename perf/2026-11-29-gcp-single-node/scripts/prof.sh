#!/usr/bin/env bash
# prof.sh on wlc: profile #244's single node under an 8 MB GET load.
IP=$(cut -d' ' -f1 ~/ips.txt); NSSH="ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -n"
AK=AKIAIOSFODNN7EXAMPLE; SK=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY; R=~/snprof; rm -rf $R; mkdir -p $R
$NSSH $IP "which perf >/dev/null || echo NO PERF; pkill -x wd-sn244; pkill -x wd-snmain; sleep 3; rm -rf /mnt/nvme/wd; mkdir -p /mnt/nvme/wd; cp ~/bins/comp_log.yaml /mnt/nvme/wd/server_log.yaml"
$NSSH $IP "cd /mnt/nvme/wd; ulimit -n 1048576; env WARPDRIVE_PORT=9710 WARPDRIVE_ADMIN_ACCESS_KEY=$AK WARPDRIVE_ADMIN_SECRET_KEY=$SK setsid nohup ~/bins/wd-sn244 > node.out 2>&1 < /dev/null &"
sleep 8
S3B_DATA=text ~/bins/s3b-z3 http://$IP:9710 "" bench 16 40 8388608 > $R/bench.csv 2>&1 &
sleep 52   # PUT phase is 40 s; profile 12 s into the GET phase
$NSSH $IP "sudo perf record -F 99 --call-graph dwarf,16384 -p \$(pgrep -x wd-sn244) -o /tmp/perf.data -- sleep 12 >/dev/null 2>&1; sudo perf report -i /tmp/perf.data --no-children --sort symbol --stdio 2>/dev/null | grep -E '^ +[0-9]' | head -25" > $R/flat.txt
wait; $NSSH $IP "pkill -x wd-sn244"; cat $R/flat.txt; grep -E '^(put|get),' $R/bench.csv | cut -d, -f1,4,6
