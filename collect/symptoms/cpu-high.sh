# shellcheck shell=bash
# DESC: High CPU / high load — run queue, CPU time split, top consumers, forks, softirqs, cgroup throttling, steal
# Guide: core/cpu/cpu-high.md
# Takes about 30 seconds (sampling).

# Fallback for mpstat: per-CPU time split from /proc/stat over N seconds.
# Fields after the label: user nice system idle iowait irq softirq steal (guest is already counted in user).
cpu_split() {
  local n=${1:-5} a b
  a=$(grep '^cpu' /proc/stat)
  sleep "$n"
  b=$(grep '^cpu' /proc/stat)
  printf '%s\n===\n%s\n' "$a" "$b" | awk '
    BEGIN { p=1; printf "%-6s %6s %6s %6s %6s %6s %6s %6s %6s\n", "cpu", "%usr", "%nice", "%sys", "%iowait", "%irq", "%soft", "%steal", "%idle" }
    $1=="===" { p=2; next }
    p==1 { for (i=2; i<=9; i++) v[$1,i]=$i; next }
    {
      t=0; for (i=2; i<=9; i++) { d[i]=$i-v[$1,i]; t+=d[i] }
      if (t<=0) t=1
      printf "%-6s %6.1f %6.1f %6.1f %6.1f %6.1f %6.1f %6.1f %6.1f\n", $1,
        100*d[2]/t, 100*d[3]/t, 100*d[4]/t, 100*d[6]/t, 100*d[7]/t, 100*d[8]/t, 100*d[9]/t, 100*d[5]/t
    }'
}

# Top CPU consumers over an interval: second iteration of top, not lifetime averages.
top_interval() {
  top -b -d 3 -n 2 -o %CPU -w 200 2>/dev/null \
    | awk '/^top -/ { n++ } n==2' | awk 'f; /^ *PID/ { print; f=1 }' | head -26
}

# Threads of the top 3 processes from top_interval (pcpu here is lifetime average; psr = CPU it last ran on).
top_threads() {
  local pid
  for pid in $(top -b -d 3 -n 2 -o %CPU 2>/dev/null | awk '/^top -/ { n++ } n==2 && f { print $1 } n==2 && /^ *PID/ { f=1 }' | head -3); do
    echo "--- pid $pid ($(cat "/proc/$pid/comm" 2>/dev/null))"
    ps -L -o tid,psr,pcpu,stat,wchan:24,comm -p "$pid" --sort=-pcpu 2>/dev/null | head -11
  done
}

fork_rate() {
  local n=${1:-10} a b
  a=$(awk '/^processes/ {print $2}' /proc/stat)
  sleep "$n"
  b=$(awk '/^processes/ {print $2}' /proc/stat)
  echo "processes created in ${n}s: $((b - a))  ($(( (b - a) / n ))/s)"
}

# Delta of /proc/softirqs or /proc/interrupts over N seconds: per row, total and per-CPU growth.
proc_delta() {
  local f=$1 n=${2:-5} a b
  a=$(cat "$f")
  sleep "$n"
  b=$(cat "$f")
  printf '%s\n===\n%s\n' "$a" "$b" | awk -v n="$n" '
    NR==1 { ncpu=NF }
    $1=="===" { p=2; next }
    /CPU0/ { next }
    {
      key=$1; s=0; c=0
      for (i=2; i<=ncpu+1 && i<=NF; i++) { if ($i !~ /^[0-9]+$/) break; c++; x[c]=$i }
      if (p!=2) { for (i=1; i<=c; i++) v[key,i]=x[i]; next }
      line=""; for (i=1; i<=c; i++) { d=x[i]-v[key,i]; s+=d; line=line sprintf(" %d", d/n) }
      desc=""; for (i=c+2; i<=NF; i++) desc=desc " " $i
      if (s>0) printf "%12d/s  %-10s%s | per-cpu/s:%s\n", s/n, key, desc, line
    }' | sort -n -r | head -n "${3:-25}"
}

# cgroup v2: cgroups with CPU throttling, most throttled time first.
throttled_cgroups() {
  local f out
  [ -r /sys/fs/cgroup/cgroup.controllers ] || { echo "(cgroup v2 not mounted at /sys/fs/cgroup — v1: look at cpu,cpuacct/*/cpu.stat)"; return 0; }
  out=$(find /sys/fs/cgroup -name cpu.stat 2>/dev/null | while IFS= read -r f; do
    awk -v cg="${f%/cpu.stat}" '
      $1=="nr_periods" {p=$2} $1=="nr_throttled" {t=$2} $1=="throttled_usec" {u=$2}
      END { if (t>0) printf "%d %d %d %s\n", u, t, p, cg }' "$f"
  done | sort -n -r | head -15)
  [ -n "$out" ] || { echo "(no cgroup has been CPU-throttled since it was created)"; return 0; }
  printf '%s\n' "$out" | while read -r u t p cg; do
    printf '%s  throttled %s of %s periods, %ss total\n' "${cg#/sys/fs/cgroup}" "$t" "$p" "$((u / 1000000))"
    printf '    cpu.max=%s  pressure: %s\n' "$(cat "$cg/cpu.max" 2>/dev/null)" "$(head -1 "$cg/cpu.pressure" 2>/dev/null)"
  done
}

cpufreq_summary() {
  local d=/sys/devices/system/cpu/cpu0/cpufreq
  [ -d "$d" ] || { echo "(no cpufreq in sysfs — typical for VMs)"; return 0; }
  printf 'driver=%s governor=%s\n' "$(cat $d/scaling_driver 2>/dev/null)" "$(cat $d/scaling_governor 2>/dev/null)"
  printf 'cpu0 kHz: cur=%s scaling_max=%s hw_max=%s\n' "$(cat $d/scaling_cur_freq 2>/dev/null)" \
    "$(cat $d/scaling_max_freq 2>/dev/null)" "$(cat $d/cpuinfo_max_freq 2>/dev/null)"
  echo "current clock per core (MHz, rounded to 100):"
  awk -F: '/^cpu MHz/ { printf "%d\n", int($2/100+0.5)*100 }' /proc/cpuinfo | sort -n | uniq -c
}

export -f cpu_split top_interval top_threads fork_rate proc_delta throttled_cgroups cpufreq_summary

collect() {
  section "[CP-1] Run queue and CPU pressure"
  run "nproc"
  run "uptime"
  run "cat /proc/pressure/cpu"
  run "vmstat 1 5"
  run "grep -E '^procs_(running|blocked)' /proc/stat"

  section "[CP-2] Where CPU time goes (per CPU)"
  if have mpstat; then
    run "mpstat -P ALL 1 5 | awk '/^Average/'"
  else
    note "(mpstat not installed — package sysstat. Fallback: /proc/stat over 5 s)"
    run "cpu_split 5"
  fi

  section "[CP-3] Top CPU consumers"
  if have pidstat; then
    run "pidstat -u 1 5 | awk 'NR<=3 || /^Average/' | sort -k8 -n -r | head -25"
  fi
  note "top, second iteration (3 s interval, not lifetime average):"
  run "top_interval"
  note "threads of the top 3 (pcpu = lifetime average; psr = CPU it last ran on):"
  run "top_threads"
  run "ps -eo pid,ppid,etime,time,stat,comm --sort=-time | head -15"

  section "[CP-4] Short-lived processes"
  run "fork_rate 10"
  run "systemctl list-units --state=activating,failed --no-pager --plain"
  note "units with the most log lines in the last 10 minutes:"
  run "journalctl --since -10min --no-pager -o cat --output-fields=_SYSTEMD_UNIT -q | sort | uniq -c | sort -n -r | head -10"

  section "[CP-5] Softirqs and interrupts (growth per second)"
  run "proc_delta /proc/softirqs 5 15"
  run "proc_delta /proc/interrupts 5 15"
  run "systemctl is-active irqbalance"

  section "[CP-6] cgroup CPU throttling"
  run "throttled_cgroups"
  note "CPU per cgroup over 2 s (columns: cgroup, tasks, %CPU of one core, memory bytes, in/s, out/s):"
  run "systemd-cgtop -c -b -n 2 -d 2 --raw | awk '\$3 != \"-\"' | sort -k3 -g -r | head -15"

  section "[CP-7] Steal, frequency, thermal"
  run "systemd-detect-virt || true"   # exits 1 on bare metal
  run "cpufreq_summary"
  run "journalctl -k -b --no-pager | grep -iE 'throttl|thermal|temperature|mce|hardware error' | tail -20" 40
}
