#!/usr/bin/env bash
# procmon.sh <process name> <out csv>: every 2 s: unix_s, CPU cores the process used, machine busy %, NVMe busy %,
# process RSS KB. Cores are (utime + stime) over wall time, so a process pinned to N vCPUs tops out at N.
hz=$(getconf CLK_TCK)
read_cpu() { awk '/^cpu /{idle=$5+$6; t=0; for(i=2;i<=NF;i++) t+=$i; print t, idle}' /proc/stat; }
read_disk() { awk '$3=="nvme0n1"{print $13; exit}' /proc/diskstats; }
read_proc() { local p=$(pgrep -x "$1" | head -1); [ -n "$p" ] && awk '{print $14+$15}' /proc/$p/stat 2>/dev/null || echo 0; }
prev=($(read_cpu)); pd=$(read_disk); pp=$(read_proc "$1"); pt=$(date +%s%N)
while sleep 2; do
  cur=($(read_cpu)); cd=$(read_disk); cp=$(read_proc "$1"); ct=$(date +%s%N); ms=$(( (ct-pt)/1000000 ))
  dt=$((cur[0]-prev[0])); di=$((cur[1]-prev[1])); busy=0; [ "$dt" -gt 0 ] && busy=$((100*(dt-di)/dt))
  du=0; [ -n "$cd" ] && [ "$ms" -gt 0 ] && du=$((100*(cd-pd)/ms))
  cores=$(awk -v a=$pp -v b=$cp -v hz=$hz -v ms=$ms 'BEGIN{d=b-a; if(d<0)d=0; printf "%.2f", d/hz/(ms/1000)}')
  p=$(pgrep -x "$1" | head -1); rss=0; [ -n "$p" ] && rss=$(awk '/VmRSS/{print $2}' /proc/$p/status 2>/dev/null)
  echo "$(date +%s),$cores,$busy,$du,${rss:-0}" >> "$2"
  prev=(${cur[@]}); pd=$cd; pp=$cp; pt=$ct
done
