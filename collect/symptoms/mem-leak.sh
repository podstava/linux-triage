# shellcheck shell=bash
# DESC: Memory keeps growing — samples meminfo and top processes over time
# Guide: core/memory/mem-leak.md
# Env:   LT_SAMPLES (default 3), LT_INTERVAL seconds (default 30), LT_TOP (default 3) processes to inspect in depth
# shellcheck disable=SC2012  # /proc/<pid>/fd entries are always numeric
# Takes LT_SAMPLES x LT_INTERVAL seconds. For real leaks use longer: LT_SAMPLES=10 LT_INTERVAL=300

mem_sample() {
  date -u '+--- sample at %H:%M:%S UTC'
  grep -E '^(MemAvailable|MemFree|Cached|AnonPages|Shmem|Slab|SUnreclaim|KernelStack|PageTables|SwapFree):' /proc/meminfo | tr -s ' ' | tr '\n' ' '
  echo
  printf '%8s %10s %6s %6s %12s %s\n' PID RSS_KiB THR FDS ELAPSED COMM
  ps -eo pid,rss,nlwp,etime,comm --sort=-rss --no-headers | head -12 | while read -r pid rss thr et comm; do
    printf '%8s %10s %6s %6s %12s %s\n' "$pid" "$rss" "$thr" "$(ls /proc/"$pid"/fd 2>/dev/null | wc -l)" "$et" "$comm"
  done
}

proc_detail() {
  local p=$1
  echo "### pid $p ($(cat /proc/"$p"/comm 2>/dev/null))"
  grep -E '^(Rss|Pss|Pss_Anon|Pss_File|Pss_Shmem|Anonymous|Swap):' /proc/"$p"/smaps_rollup 2>/dev/null
  grep -E '^(VmRSS|VmSwap|Threads):' /proc/"$p"/status 2>/dev/null
  echo "open fds: $(ls /proc/"$p"/fd 2>/dev/null | wc -l)"
  if command -v pmap >/dev/null 2>&1; then
    echo "biggest mappings (KiB RSS):"
    pmap -x "$p" 2>/dev/null | awk 'NF>=6 && $3 ~ /^[0-9]+$/' | sort -k3 -n -r | head -8
  fi
  echo
}

export -f mem_sample proc_detail

collect() {
  local n=${LT_SAMPLES:-3} iv=${LT_INTERVAL:-30} top=${LT_TOP:-3} i p

  section "[ML-1/ML-2] Samples over time ($n samples, ${iv}s apart)"
  note "Compare MemAvailable, AnonPages, Shmem, SUnreclaim and per-process RSS/THR/FDS across samples."
  for ((i = 1; i <= n; i++)); do
    run "mem_sample"
    [ "$i" -lt "$n" ] && sleep "$iv"
  done

  section "[ML-3] Top $top processes by RSS in detail"
  for p in $(ps -eo pid,rss --sort=-rss --no-headers | head -"$top" | awk '{print $1}'); do
    run "proc_detail $p"
  done

  section "[ML-2] tmpfs usage"
  run "df -h -t tmpfs"

  section "[ML-5] Kernel memory"
  run "slabtop -o -s c | head -20"
  run "cat /proc/sys/net/netfilter/nf_conntrack_count /proc/sys/net/netfilter/nf_conntrack_max"
  run "uname -r"
}
