# shellcheck shell=bash
# DESC: OOM kill — kernel/oomd kills, cgroup limits, who used memory, hidden consumers
# Guide: core/memory/mem-oom.md
# Env:   LT_SINCE (default -7d) — how far back to search logs (journalctl --since syntax)

oom_cgroups() {
  local line cg out
  is_cgroup2 || { echo "(cgroup v2 not mounted at /sys/fs/cgroup — cannot scan memory.events)"; return 0; }
  out=$(cgroups_with_event oom_kill)
  [ -n "$out" ] || { echo "(no cgroup has oom_kill > 0 since it was created)"; return 0; }
  printf '%s\n' "$out" | sort -n -r | head -20 | while read -r line cg; do
    printf '%s oom_kills  %s\n' "$line" "${cg#/sys/fs/cgroup}"
    printf '    max=%s high=%s current=%s peak=%s\n' \
      "$(cat "$cg/memory.max" 2>/dev/null)" "$(cat "$cg/memory.high" 2>/dev/null)" \
      "$(cat "$cg/memory.current" 2>/dev/null)" "$(cat "$cg/memory.peak" 2>/dev/null || echo n/a)"
    printf '    events: %s\n' "$(tr '\n' ' ' <"$cg/memory.events")"
  done
}

docker_oomkilled() {
  docker info >/dev/null 2>&1 || { echo "(docker CLI present but daemon unreachable — cannot check)"; return 0; }
  docker ps -aq 2>/dev/null | xargs -r docker inspect \
    -f '{{.Name}} OOMKilled={{.State.OOMKilled}} ExitCode={{.State.ExitCode}} FinishedAt={{.State.FinishedAt}} MemLimit={{.HostConfig.Memory}}' \
    | grep 'OOMKilled=true' || echo "(no containers with OOMKilled=true)"
}

failed_units_result() {
  local u units
  [ -d /run/systemd/system ] || { echo "(systemd is not PID 1 here — cannot check units)"; return 0; }
  units=$(systemctl list-units --state=failed --no-legend --plain 2>/dev/null | awk '{print $1}')
  [ -n "$units" ] || { echo "(no failed units)"; return 0; }
  printf '%s\n' "$units" | while read -r u; do
    systemctl show -p Id,Result,ExecMainCode,ExecMainStatus,MemoryMax,MemoryHigh "$u" | tr '\n' ' '
    echo
  done
}

export -f is_cgroup2 cgroups_with_event oom_cgroups docker_oomkilled failed_units_result

collect() {
  local since=${LT_SINCE:--7d}

  section "[MO-1] Kernel OOM events (since $since, all boots)"
  run "journalctl _TRANSPORT=kernel --since=$(printf %q "$since") --no-pager | grep -iE 'invoked oom-killer|oom-kill:|out of memory|killed process|oom_reaper' | tail -60" 40
  run "dmesg -T | grep -iE 'invoked oom-killer|oom-kill:|out of memory|killed process' | tail -20"

  section "[MO-1] Last OOM report in full (process table at kill time)"
  run "journalctl _TRANSPORT=kernel --since=$(printf %q "$since") --no-pager -o short-iso | awk '/invoked oom-killer/{buf=\"\"; on=1} on{buf=buf \$0 \"\\n\"} /Killed process|oom_reaper/{if(on){last=buf; on=0}} END{printf \"%s\", last}'" 40

  section "[MO-2] Userspace OOM killers and failed units"
  run "journalctl -u systemd-oomd --since=$(printf %q "$since") --no-pager | tail -30"
  run "journalctl -u earlyoom --since=$(printf %q "$since") --no-pager | tail -30"
  run "failed_units_result"
  if have docker; then
    run "docker_oomkilled"
  fi

  section "[MO-3/MO-4] cgroups with oom_kill > 0 (cgroup v2)"
  run "oom_cgroups"

  section "[MO-5] Memory now"
  run "grep -E '^(MemTotal|MemFree|MemAvailable|Buffers|Cached|SwapTotal|SwapFree|AnonPages|Shmem|Slab|SReclaimable|SUnreclaim|KernelStack|PageTables|Committed_AS|CommitLimit|HugePages_Total|HugePages_Free|Hugepagesize):' /proc/meminfo"
  run "ps -eo pid,user,rss,vsz,nlwp,etime,comm --sort=-rss | head -20"
  run "cat /proc/pressure/memory"
  run "swapon --show"
  run "sysctl vm.overcommit_memory vm.overcommit_ratio vm.panic_on_oom vm.swappiness vm.min_free_kbytes"

  section "[MO-6] Hidden consumers: tmpfs, slab, huge pages, SysV shm"
  run "df -h -t tmpfs"
  run "slabtop -o -s c | head -15"
  run "ipcs -m"
}
