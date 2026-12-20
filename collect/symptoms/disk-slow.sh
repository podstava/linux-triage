# shellcheck shell=bash
# DESC: Slow disk / high iowait — PSI, D-state, per-device latency, who does I/O
# Guide: core/disk/disk-slow.md
# Takes about 15-20 seconds (sampling).

# Fallback for iostat: rates and average latency from /proc/diskstats over N seconds.
# Fields: $3 name, $4 reads, $7 ms reading, $8 writes, $11 ms writing, $13 ms doing I/O.
diskstats_rate() {
  local n=${1:-5} a b
  a=$(awk '{print $3,$4,$7,$8,$11,$13}' /proc/diskstats)
  sleep "$n"
  b=$(awk '{print $3,$4,$7,$8,$11,$13}' /proc/diskstats)
  printf '%s\n===\n%s\n' "$a" "$b" | awk -v n="$n" '
    BEGIN { p=1; printf "%-12s %8s %8s %10s %7s\n", "device", "r/s", "w/s", "await_ms", "util%" }
    $1=="===" { p=2; next }
    p==1 { r[$1]=$2; rt[$1]=$3; w[$1]=$4; wt[$1]=$5; t[$1]=$6; next }
    $1 ~ /^(loop|ram|zram)/ { next }
    {
      dr=$2-r[$1]; dw=$4-w[$1]; io=dr+dw
      aw=(io>0) ? (($3-rt[$1])+($5-wt[$1]))/io : 0
      u=($6-t[$1])/(n*10)
      if (io>0 || u>0) printf "%-12s %8.1f %8.1f %10.2f %7.1f\n", $1, dr/n, dw/n, aw, u
    }'
}

# Fallback for pidstat -d: cumulative bytes per process since it started (needs root).
proc_io_top() {
  local p c
  for p in /proc/[0-9]*; do
    [ -r "$p/io" ] || continue
    c=$(cat "$p/comm" 2>/dev/null)
    awk -v pid="${p#/proc/}" -v c="$c" '
      /^read_bytes/ {r=$2} /^write_bytes/ {w=$2}
      END { printf "%d %8d MiB_read %8d MiB_written  pid=%s %s\n", r+w, r/1048576, w/1048576, pid, c }' "$p/io" 2>/dev/null
  done | sort -n -r | head -15 | cut -d' ' -f2-
}

d_state_samples() {
  local _
  for _ in 1 2 3; do
    ps -eo state,pid,wchan:32,etime,comm | awk 'NR==1 || $1 ~ /^D/'
    echo "---"
    sleep 1
  done
}

export -f diskstats_rate proc_io_top d_state_samples

collect() {
  section "[DS-1] I/O pressure and blocked tasks"
  run "cat /proc/pressure/io"
  run "vmstat 1 5"
  note "D-state processes, 3 samples 1s apart (wchan = where in the kernel they wait):"
  run "d_state_samples"

  section "[DS-3] Per-device latency and utilisation"
  if have iostat; then
    run "iostat -xz 1 5"
  else
    note "(iostat not installed — package sysstat. Fallback: /proc/diskstats over 5 s)"
    run "diskstats_rate 5"
  fi
  run "lsblk -o NAME,TYPE,ROTA,SCHED,SIZE,MOUNTPOINT"
  run "dmsetup ls"

  section "[DS-4] Who is doing the I/O"
  if have pidstat; then
    run "pidstat -dl 1 5 | awk 'NR<=3 || /^Average/'"
  else
    note "(pidstat not installed — cumulative bytes from /proc/<pid>/io since process start, needs root)"
    run "proc_io_top"
  fi
  run "grep -E '^(Dirty|Writeback):' /proc/meminfo"

  section "[DS-5] Device / backend problems"
  run "journalctl -k -b --no-pager | grep -iE 'error|timeout|reset|slow|hung_task|blocked for more than' | tail -40" 40
  run "cat /proc/mdstat"
  run "findmnt -lo TARGET,SOURCE,FSTYPE,OPTIONS -t ext4,xfs,btrfs,f2fs,zfs,nfs,nfs4,cifs"
  if findmnt -t nfs,nfs4 >/dev/null 2>&1; then
    run "nfsiostat 1 3"
  fi
}
