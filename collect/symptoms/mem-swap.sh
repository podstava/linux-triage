# shellcheck shell=bash
# DESC: Swap thrashing — si/so, memory PSI, throttled cgroups, who is swapped and faulting
# Guide: core/memory/mem-swap.md
# Takes about 15 seconds (sampling).

swap_by_process() {
  local f out
  out=$(for f in /proc/[0-9]*/status; do
    awk '/^Name:/{n=$2} /^Pid:/{p=$2} /^VmSwap:/{if ($2>0) print $2, "KiB", p, n}' "$f" 2>/dev/null
  done | sort -n -r | head -15)
  printf '%s\n' "${out:-(no process has pages in swap)}"
}

high_cgroups() {
  local v cg out
  is_cgroup2 || { echo "(cgroup v2 not mounted at /sys/fs/cgroup — cannot scan memory.events)"; return 0; }
  out=$(cgroups_with_event high)
  [ -n "$out" ] || { echo "(no cgroup has hit memory.high)"; return 0; }
  printf '%s\n' "$out"  | sort -n -r | head -15 | while read -r v cg; do
    printf '%s high-events  %s\n' "$v" "${cg#/sys/fs/cgroup}"
    printf '    high=%s max=%s current=%s\n' "$(cat "$cg/memory.high" 2>/dev/null)" \
      "$(cat "$cg/memory.max" 2>/dev/null)" "$(cat "$cg/memory.current" 2>/dev/null)"
    [ -r "$cg/memory.pressure" ] && printf '    pressure: %s\n' "$(tr '\n' ' ' <"$cg/memory.pressure")"
  done
}

export -f is_cgroup2 cgroups_with_event swap_by_process high_cgroups

collect() {
  section "[MS-1] Paging activity"
  run "vmstat 1 10"
  run "swapon --show=NAME,TYPE,SIZE,USED,PRIO"

  section "[MS-2] Memory pressure"
  run "cat /proc/pressure/memory"
  run "grep -E '^(MemTotal|MemAvailable|SwapTotal|SwapFree|SwapCached|Active\\(anon\\)|Inactive\\(anon\\)|Active\\(file\\)|Inactive\\(file\\)):' /proc/meminfo"

  section "[MS-3] cgroups throttled at memory.high"
  run "high_cgroups"

  section "[MS-4] Who is in swap, who is faulting"
  run "swap_by_process"
  run "ps -eo pid,maj_flt,rss,comm --sort=-maj_flt | head -12"
  run "pidstat -r 1 5 | awk 'NR<=3 || /^Average/'"

  section "[MS-5] Swap configuration"
  run "sysctl vm.swappiness vm.vfs_cache_pressure vm.min_free_kbytes vm.watermark_scale_factor"
  run "cat /sys/module/zswap/parameters/enabled"
  run "zramctl"
}
