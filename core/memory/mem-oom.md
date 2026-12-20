# OOM kill

> **ID:** `mem-oom` · **Step prefix:** `MO` · **Collector:** `sudo ./collect/collect.sh mem-oom`

## You see

- A process disappeared with no error in its own logs
- Exit code **137** (128 + 9 = `SIGKILL`), shell prints `Killed`
- `systemctl status` shows `Result: oom-kill` or `code=killed, signal=KILL`
- Kernel log: `Out of memory: Killed process`, `oom-kill:constraint=...`, `Memory cgroup out of memory`
- Docker: `OOMKilled: true`; Kubernetes: `OOMKilled`

## Quick check (30 seconds)

```bash
journalctl _TRANSPORT=kernel --since "-24h" | grep -iE 'out of memory|oom-kill|oom_reaper|killed process'
journalctl -u systemd-oomd --since "-24h" 2>/dev/null | tail
```

## Decision tree

```mermaid
flowchart TD
    A["Process died - 137 / Killed"] --> B{"MO-1: kernel OOM in log?"}
    B -->|"no"| C{"MO-2: systemd-oomd / earlyoom?"}
    C -->|"yes"| D["Userspace killer acted on pressure - MO-2"]
    C -->|"no"| E["Not OOM - someone sent SIGKILL: orchestrator, timeout, watchdog, human"]
    B -->|"yes"| F{"MO-3: global or cgroup OOM?"}
    F -->|"CONSTRAINT_MEMCG"| G["MO-4: container/unit hit its memory limit"]
    F -->|"CONSTRAINT_NONE"| H["MO-5: whole host ran out - who was big?"]
    G --> I{"Usage grows over time?"}
    H --> I
    I -->|"yes"| J["mem-leak"]
    I -->|"no, spikes or steady too big"| K["Limit too low / workload too big / MO-6 hidden consumers"]
```

## Steps

### MO-1 · Was it the kernel OOM killer? `[read-only]`

```bash
journalctl _TRANSPORT=kernel --since "-48h" --no-pager | grep -iE -B2 -A2 'out of memory|oom-kill|killed process'
dmesg -T | grep -iE 'out of memory|oom-kill|killed process'      # if journal isn't persistent
journalctl -k -b -1 | grep -iE 'out of memory|oom-kill'           # if the box rebooted
```

A typical kernel report:

```
oom-kill:constraint=CONSTRAINT_MEMCG,nodemask=(null),cpuset=...,oom_memcg=/system.slice/app.service,task_memcg=...,task=java,pid=4321,uid=1000
Memory cgroup out of memory: Killed process 4321 (java) total-vm:8123456kB, anon-rss:2034567kB, file-rss:1234kB, shmem-rss:0kB
```

**Read the output:**
- Found → note `constraint=`, `oom_memcg=`, `task=`, `anon-rss` → **next: MO-3**
- Not found → **next: MO-2**

> The kernel also dumps a full process table right before the kill (`[  pid  ]   uid  tgid total_vm      rss ...`).
> **The victim is not necessarily the culprit.** The killer picks by `oom_score`; the process that ate the memory may survive.

### MO-2 · Userspace killers and other SIGKILLs `[read-only]`

```bash
journalctl -u systemd-oomd --since "-48h" --no-pager      # Fedora, Ubuntu 22.04+ desktop
journalctl -u earlyoom --since "-48h" --no-pager
systemctl show -p Result,ExecMainCode,ExecMainStatus <unit>
```

**Read the output:**
- `systemd-oomd: Killed ... due to memory pressure` → it acted on PSI pressure, **before** the kernel would have. Configured in `oomd.conf` and per-slice `ManagedOOMMemoryPressure=` → see MO-5 for what caused the pressure
- `Result=timeout` / `watchdog` → systemd killed it for not starting/responding in time — not memory
- Container orchestrator logs (`docker events`, `kubectl describe pod`) — liveness probe kill, eviction
- Nothing anywhere → something sent `SIGKILL`. Check `auditd` (`ausearch -k kill` if configured), cron, deploy scripts, humans. `[STOP]`

### MO-3 · Global or cgroup OOM? `[read-only]`

From the `oom-kill:` line:

| `constraint=` | Meaning | Next |
|---|---|---|
| `CONSTRAINT_MEMCG` | A cgroup (container, systemd unit, slice) hit **its own** limit. The host may have had plenty of free RAM | MO-4 |
| `CONSTRAINT_NONE` | The **whole host** ran out of memory + swap | MO-5 |
| `CONSTRAINT_CPUSET` / `MEMORY_POLICY` | NUMA/cpuset restrictions — rare, check `numactl` / cpuset config | MO-5 |

### MO-4 · cgroup limit hit `[read-only]`

```bash
# cgroup v2 — path from oom_memcg= in the log, e.g. /system.slice/app.service
CG=/sys/fs/cgroup/system.slice/app.service
cat $CG/memory.max $CG/memory.high $CG/memory.current $CG/memory.peak 2>/dev/null
cat $CG/memory.events       # low, high, max, oom, oom_kill counters
cat $CG/memory.stat | head -20   # anon vs file breakdown

systemctl show -p MemoryMax,MemoryHigh,MemoryCurrent <unit>
docker inspect -f '{{.HostConfig.Memory}} {{.State.OOMKilled}}' <container>
```

**Read the output:**
- `memory.max` is the hard limit; `oom_kill` in `memory.events` counts kills in this cgroup
- `memory.peak` (kernel 5.19+) close to `memory.max` → it really used that much
- `memory.stat`: big `anon` → the app's own heap; big `file` → page cache counted against the limit (reclaimable, usually not the killer); big `shmem` → tmpfs / shared memory inside the container
- Runtime heap limits vs container limit: JVM `-Xmx` + metaspace + threads + native > container limit = OOM even with a "correct" `-Xmx`. Same idea for Node (`--max-old-space-size`), Go (`GOMEMLIMIT`)
- Does usage grow over time? → [mem-leak](mem-leak.md). Steady but too big → **Fixes**

### MO-5 · Host-wide OOM: who ate the memory? `[read-only]`

```bash
free -m
ps -eo pid,user,rss,vsz,comm --sort=-rss | head -15
grep -E 'MemTotal|MemAvailable|SwapTotal|SwapFree|Shmem|Slab|SUnreclaim|HugePages_Total|Hugepagesize' /proc/meminfo
cat /proc/pressure/memory
```

**Read the output:**
- Compare the process table in the OOM dump (MO-1) with what's running now: the culprit is the one with huge `rss` at kill time
- `SwapTotal: 0` → no swap means no buffer at all — any spike = OOM. Not wrong by itself, but explains the suddenness
- Sum of process RSS ≪ used memory → something outside processes holds it → **next: MO-6**
- One process dominating → is it growing? [mem-leak](mem-leak.md). Too many processes (fork bomb, worker count × per-worker memory) → **Fixes**

### MO-6 · Hidden memory consumers `[read-only]`

Memory that doesn't show up in any process's RSS:

```bash
df -h -t tmpfs                                     # tmpfs lives in RAM (+ swap)
grep -E 'Shmem:|Slab|SReclaimable|SUnreclaim' /proc/meminfo
slabtop -o -s c | head -15                         # kernel slab caches by size (root)
grep -E 'HugePages_(Total|Free|Rsvd)|Hugepagesize' /proc/meminfo
ipcs -m                                            # SysV shared memory
```

**Read the output:**
- Large tmpfs usage → files in `/dev/shm`, `/run`, `/tmp` (if tmpfs) are using RAM → clean or limit
- `SUnreclaim` large (GBs) and growing → kernel memory leak (driver, module, conntrack, network buffers) → check `slabtop` top entries; often a kernel bug or a specific module
- `HugePages_Total` × `Hugepagesize` reserved but `HugePages_Free` ≈ Total → reserved huge pages nobody uses = RAM stolen from everyone else
- Big `dentry`/`inode_cache` in slab → usually reclaimable, normally not an OOM cause

## Common causes

| Cause | How you recognise it | Step |
|---|---|---|
| Container/unit limit too low | `CONSTRAINT_MEMCG`, `memory.peak` ≈ `memory.max` | MO-3, MO-4 |
| Runtime heap + overhead > limit | JVM/Node in container, `-Xmx` near limit | MO-4 |
| Memory leak | Usage grows between restarts | MO-4/5 → mem-leak |
| Too many workers | Many processes of same app, each moderate | MO-5 |
| tmpfs filled up | `Shmem` high, `df -t tmpfs` full | MO-6 |
| Unused huge pages | `HugePages_Free` ≈ `HugePages_Total` | MO-6 |
| Kernel slab leak | `SUnreclaim` large and growing | MO-6 |
| systemd-oomd being aggressive | Kills in `systemd-oomd` log, not kernel log | MO-2 |
| Not OOM at all | No kernel/oomd logs, exit 137 anyway | MO-2 |

## Fixes

| Fix | Command | Risk | Reversible |
|---|---|---|---|
| Raise unit limit | `systemctl set-property <unit> MemoryMax=4G` | Host OOM instead of unit OOM if host is short | Yes |
| Add a soft limit before the hard one | `MemoryHigh=` slightly below `MemoryMax=` — throttles + reclaims before killing | Slower under pressure | Yes |
| Tune runtime heap | `-Xmx` ≈ 70–75% of container limit; `GOMEMLIMIT`; `--max-old-space-size` | App-specific | Yes |
| Reduce worker count | app config (`pm.max_children`, gunicorn workers...) | Less throughput | Yes |
| Protect critical daemons | `OOMScoreAdjust=-500` on sshd/agent units | Something else gets killed instead | Yes |
| Add modest swap | swapfile, sized as a buffer, not as extra RAM | Can turn OOM into thrashing → see mem-swap | Yes |
| Release unused huge pages | `sysctl vm.nr_hugepages=<needed>` | App that needs them fails | Yes |

## Red flags

| Don't | Why |
|---|---|
| `oom_score_adj=-1000` on the process that's leaking | The kernel will kill everything else first — sshd, your monitoring, the DB |
| `vm.overcommit_memory=2` without calculating `overcommit_ratio` | Many apps (JVM, Redis fork, browsers) fail to allocate at all |
| `vm.panic_on_oom=1` on a normal server | Turns "one process died" into "whole host rebooted" |
| `echo 3 > /proc/sys/vm/drop_caches` | Page cache isn't what killed your process; this just causes I/O |
| Add 32 GB of swap to "fix" a leak | Postpones the OOM and replaces it with hours of thrashing |
| Restart the service before collecting | Restart loses the evidence; collect first |

## See also

- [mem-leak](mem-leak.md) — when the OOM is just the end of a slow growth
- [mem-swap](mem-swap.md) — the step before OOM on hosts with swap
- Kernel docs: [cgroup v2 memory controller](https://docs.kernel.org/admin-guide/cgroup-v2.html#memory)
