# High CPU / high load

> **ID:** `cpu-high` · **Step prefix:** `CP` · **Collector:** `sudo ./collect/collect.sh cpu-high`

## You see

- `load average` well above the number of CPUs (`nproc`)
- `top` shows CPUs at 100% `us` / `sy`, or a high `st` (steal) or `si` (softirq)
- Everything is slow, SSH login takes seconds, commands "stutter"
- A service in a container is slow, but the host's CPUs look half idle
- Fans at full speed / cloud bill for CPU credits, with no change in traffic

## Quick check (30 seconds)

```bash
nproc; uptime                 # load vs number of CPUs
cat /proc/pressure/cpu        # PSI: share of time runnable tasks waited for a CPU
vmstat 1 5                    # r (run queue) vs nproc; us/sy/wa/st columns
```

## Decision tree

```mermaid
flowchart TD
    A["High load / slow, CPU suspected"] --> B{"CP-1: CPU really saturated? PSI cpu, r vs nproc"}
    B -->|"load high, CPUs idle, b high"| X["Not CPU - disk-slow"]
    B -->|"host fine, one service slow"| G["CP-6: cgroup / container throttling"]
    B -->|"yes"| C{"CP-2: where does CPU time go?"}
    C -->|"st high"| H["CP-7: VM steal, credits, thermal"]
    C -->|"si / hi high"| I["CP-5: interrupts and softirqs"]
    C -->|"us / sy high"| D{"CP-3: which process?"}
    D -->|"kswapd / kcompactd on top"| Y["Memory problem - mem-swap"]
    D -->|"clear top consumer"| E["CP-3: expected job or runaway - see Fixes"]
    D -->|"nobody stands out"| F["CP-4: short-lived processes"]
```

## Steps

### CP-1 · Is the CPU really saturated? `[read-only]`

```bash
nproc
uptime
cat /proc/pressure/cpu
vmstat 1 5
```

**Read the output:**
- `r` (runnable tasks) consistently **above** `nproc`, `id` near 0, PSI `some avg10` above ~20–30 → CPU is the bottleneck → **next: CP-2**
- Load average high, but `id` is high and `b` > 0, `wa` high → load is made of `D`-state tasks waiting on I/O, not CPU → [disk-slow](../disk/disk-slow.md)
- Host has idle CPU, but **one service** (container, systemd unit) is slow → it may be throttled by its own limit → **next: CP-6**
- `st` column (steal) above a few percent → **next: CP-2** (and look at CP-7)

> **Linux load average is not CPU load.** It counts runnable *and* uninterruptible (`D`) tasks.
> Always compare it with `nproc` and with the `r`/`b` split in `vmstat`.

PSI `full` for CPU is only meaningful inside cgroups. On the host level, read `some`.

### CP-2 · Where does the CPU time go? `[read-only]`

```bash
mpstat -P ALL 1 5            # sysstat
# no sysstat: top, then press 1 for per-CPU lines; or the collector (computes it from /proc/stat)
```

| Column | Means | Points to |
|---|---|---|
| `%usr` / `%nice` | Application code | CP-3 |
| `%sys` | Kernel work on behalf of processes: syscalls, page faults, locking | CP-3 (and look at who makes the syscalls) |
| `%iowait` | Idle **while** waiting for I/O. Not CPU usage | [disk-slow](../disk/disk-slow.md) |
| `%irq` / `%soft` | Hardware interrupts / softirqs (network, block, timers) | CP-5 |
| `%steal` | Hypervisor gave this vCPU's time to someone else | CP-7 |
| `%guest` | Time running VMs (this box is a hypervisor) | the guests |

**Read the output:**
- All CPUs busy in `usr`/`sys` → **next: CP-3**
- **One** CPU at 100%, the rest idle → a single-threaded bottleneck (one process, one lock, or all interrupts on one core).
  Note which CPU and **next: CP-3** (look at the `PSR` column) or **CP-5** if it's `soft`/`irq`
- `soft` or `irq` above ~10–20% → **next: CP-5**
- `steal` above ~5–10% sustained → **next: CP-7**

### CP-3 · Which process? `[read-only]`

```bash
pidstat -u 1 5                                   # sysstat: %CPU per process over the interval
top -b -d 3 -n 2 -o %CPU | tail -n +8 | head -25 # fallback: the 2nd iteration is the interval, not the average since start
pidstat -t -p <pid> 1 5                          # which thread inside that process
ps -L -o tid,psr,pcpu,stat,comm -p <pid>         # same, without sysstat (pcpu = lifetime average)
```

> `ps -o %cpu` is the average **since the process started**, not the current usage. A process that started a year ago
> and now spins at 100% will show 2%. Use `pidstat` or the second iteration of `top`.

**Read the output:**
- A known job: backup, compression (`gzip`/`xz`/`zstd`), compile, `updatedb`, AV scan, DB vacuum/compaction,
  package updates, `fwupd`, `snapd` refresh → it's workload. Check its schedule → **Fixes**
- An application process spinning at 100% of **one** core with no traffic → a busy loop, a lock spin or a retry storm.
  What is it doing: `cat /proc/<pid>/stack` (root), `perf top -p <pid>`, `strace -c -f -p <pid>` for ~10 s.
  Evidence first: see Fixes before killing anything → **[STOP]** if it's production
- Garbage-collected runtimes (Java, Go, .NET, Node) at 100% while near their heap limit → GC thrash: it's a memory problem
  in disguise → [mem-leak](../memory/mem-leak.md)
- `kswapd*`, `kcompactd*` at the top → the kernel is reclaiming memory → [mem-swap](../memory/mem-swap.md)
- `ksoftirqd/*` at the top → softirqs overflowing → **next: CP-5**
- `kworker/*` at the top → kernel work queues. `cat /proc/<pid>/stack`, or `perf top` shows which subsystem
- **Nobody** stands out, yet CPUs are busy → **next: CP-4**

### CP-4 · Short-lived processes `[read-only]`

`top` and `pidstat` miss processes that live for milliseconds. Thousands of them per second can eat a whole box.

```bash
grep processes /proc/stat; sleep 10; grep processes /proc/stat   # forks since boot: the difference / 10 = forks per second
execsnoop-bpfcc                                                  # bcc tools (package bpfcc-tools / bcc-tools): every exec, live
journalctl --since "-10 min" --no-pager | awk '{print $5}' | sort | uniq -c | sort -rn | head   # who is logging a lot
systemctl list-units --state=activating,failed --no-pager
```

**Read the output:**
- Fork rate in the hundreds or thousands per second on a box that normally does a few → there's a fork storm
- `execsnoop` shows the same command over and over → usually a crash-restart loop (`Restart=always` with no back-off),
  a health check or monitoring plugin spawning shells, a `while true` in a script, or a cron job running every minute
  that never finishes before the next one starts
- A unit in `activating` forever, or restarting every few seconds in the journal → look at that unit's logs: it's the cause
- Low fork rate too → it's not short-lived processes. Note the gap: run `perf top` (system-wide) to see what the CPUs execute,
  and report

### CP-5 · Interrupts and softirqs `[read-only]`

```bash
cat /proc/softirqs; sleep 5; cat /proc/softirqs      # compare: which kind grows, and on which CPU
cat /proc/interrupts; sleep 5; cat /proc/interrupts  # compare: which device, which CPU
systemctl is-active irqbalance
```

**Read the output:**
- `NET_RX` / `NET_TX` grow fast and only on one or two CPUs → all network traffic is processed by one core.
  Check NIC queues (`ethtool -l <iface>`), RPS/RSS, and whether `irqbalance` is running
- `NET_RX` high on all CPUs → it's simply a lot of packets: a traffic spike, a flood, or a broadcast/multicast storm.
  `ip -s link` and `ss -s` will tell you more
- `TIMER` / `SCHED` very high with many idle CPUs → lots of timers: usually an application calling `sleep`/`poll` with tiny timeouts
- `BLOCK` high → I/O completions → [disk-slow](../disk/disk-slow.md)
- One hardware IRQ line growing by hundreds of thousands per second → a device storm (sometimes a flaky device or driver bug).
  Check `journalctl -k -b` for that driver

### CP-6 · Is a cgroup / container being throttled? `[read-only]`

The host can have idle CPUs while a container is limited to, say, 2 CPUs and spends most of each period waiting.

```bash
systemd-cgtop -c -n 3 -d 2                           # CPU per cgroup
cat /sys/fs/cgroup/<path>/cpu.max                    # "200000 100000" = 2 CPUs; "max 100000" = no limit
cat /sys/fs/cgroup/<path>/cpu.stat                   # nr_periods, nr_throttled, throttled_usec
cat /sys/fs/cgroup/<path>/cpu.pressure               # PSI of that cgroup
cat /proc/<pid>/cgroup                               # which cgroup a process is in
```

cgroup v1 (older systems): the same counters are in `/sys/fs/cgroup/cpu,cpuacct/<path>/cpu.stat`, and the limit is
`cpu.cfs_quota_us` / `cpu.cfs_period_us`.

**Read the output:**
- `nr_throttled / nr_periods` above a few percent, and `throttled_usec` growing between two reads → the cgroup hits its CPU limit.
  Latency spikes in that service are the cost. It's a capacity decision → **Fixes**
- Multi-threaded runtimes (Java, Go, Node worker pools) with a low limit get throttled even at low average CPU: they burn
  the whole quota in the first few ms of every 100 ms period. Check the runtime knows its limit (`GOMAXPROCS`,
  JVM `-XX:ActiveProcessorCount`)
- No throttling, cgroup PSI low → the CPU isn't what's slowing the service down. Go back to the
  [60-second sweep](../../docs/methodology.md#3-the-60-second-sweep)

### CP-7 · Steal, CPU credits, thermal and frequency `[read-only]`

```bash
vmstat 1 5                                                   # st column
systemd-detect-virt
grep MHz /proc/cpuinfo | sort | uniq -c                      # current clock per core
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq
journalctl -k -b --no-pager | grep -iE 'throttl|thermal|temperature|mce|hardware error' | tail -20
```

**Read the output:**
- `st` sustained above ~5–10% → the hypervisor is not giving you the CPU you pay for.
  - **Burstable instances** (AWS t2/t3/t4g, Azure B-series, GCP e2-shared/micro/small): CPU credits are exhausted
    and the instance is capped at its baseline. Check the provider's credit balance metric
  - Otherwise a noisy neighbour or an overcommitted host → provider support / move the instance
- `scaling_max_freq` lower than `cpuinfo_max_freq` → someone (a power profile, a tool, firmware) capped the clock
- Clock far below the base frequency under load, or `throttled` / `temperature above threshold` in the kernel log →
  thermal throttling. Hardware: fans, dust, heatsink, ambient temperature → **[STOP]**, this is a hardware owner's call
- `mce` / `Hardware Error` → machine check: a CPU or memory fault → **[STOP]**, see
  [methodology: when to stop](../../docs/methodology.md#when-to-stop-and-escalate)
- Governor `powersave` on an `intel_pstate`/`amd-pstate` driver is normal and still boosts under load.
  `powersave` on `acpi-cpufreq` means "always minimum clock" and can explain slowness

## Common causes

| Cause | How you recognise it | Step |
|---|---|---|
| It's I/O, not CPU | High load, idle CPU, `b` and `wa` high | CP-1 |
| Batch job / compression / compile | Known process on top, time-of-day pattern | CP-3 |
| Busy loop / retry storm in an app | One process at 100% of a core with no traffic | CP-3 |
| GC thrash near heap limit | Runtime at 100% CPU, heap nearly full | CP-3 |
| Memory reclaim | `kswapd`/`kcompactd` on top | CP-3 |
| Crash-restart loop / fork storm | High fork rate, nobody on top | CP-4 |
| Network softirq on one core | `NET_RX` grows on one CPU, `ksoftirqd` on top | CP-5 |
| Container CPU limit | `nr_throttled` grows, host CPU idle | CP-6 |
| Cloud CPU credits exhausted | `st` high on a burstable instance | CP-7 |
| Thermal throttling | Low clock under load, `throttled` in kernel log | CP-7 |

## Fixes

| Fix | Command | What it changes | Risk | Reversible |
|---|---|---|---|---|
| Lower a batch job's priority | `renice -n 19 -p <pid>` | Job only gets CPU nobody else wants | Job runs slower | Yes |
| Cap a service's CPU | `systemctl set-property <unit> CPUQuota=200%` | Unit limited to 2 CPUs (persistent; add `--runtime` for until-reboot) | Service slower, may be throttled itself | Yes |
| Raise a container's CPU limit | your orchestrator: `docker update --cpus`, k8s `resources.limits.cpu` | More quota per period | Can starve neighbours | Yes |
| Tell the runtime its CPU limit | `GOMAXPROCS`, JVM `-XX:ActiveProcessorCount=` | Fewer threads → less throttling | Needs a restart | Yes |
| Reschedule cron/backup | crontab / systemd timer | Job runs off-peak | — | Yes |
| Spread network interrupts | `systemctl enable --now irqbalance`, or RPS/RSS setup | IRQs on more cores | Low; tune on a test box first | Yes |
| Bigger / non-burstable instance | provider console | More guaranteed CPU | Cost, often a reboot | Yes |
| Stop a runaway process | `kill <pid>` (SIGTERM) — **after** collecting `perf`/stack/strace evidence | Process exits | Service down; root cause still there | No |

## Red flags

| Don't | Why |
|---|---|
| `kill -9` the top process before looking at it | Evidence gone; a restart loop brings it right back |
| `renice -n -20` your application | Starves sshd, the kernel's helpers and your monitoring; you lose the box |
| Kill `ksoftirqd`, `kworker`, `kswapd` | Kernel threads. They're the messenger: find what makes them busy |
| `mitigations=off` / disable Spectre fixes "for performance" | Opens a real security hole for a single-digit gain; not a fix for anything here |
| Remove all container CPU limits | One noisy container then starves everything else on the host |
| `cpulimit` / `SIGSTOP` loops on production services | Freezes the process mid-request; locks held, timeouts everywhere |
| Raise `kernel.pid_max` / `ulimit -u` because of a fork storm | Lets the storm grow bigger. Find who forks |

## See also

- [disk-slow](../disk/disk-slow.md) — high load with idle CPU
- [mem-swap](../memory/mem-swap.md) — `kswapd` on top, `si`/`so` non-zero
- [mem-leak](../memory/mem-leak.md) — GC-heavy runtimes burning CPU near their heap limit
- Brendan Gregg: [CPU flame graphs](https://www.brendangregg.com/FlameGraphs/cpuflamegraphs.html), [USE method — Linux checklist](https://www.brendangregg.com/USEmethod/use-linux.html)
- Kernel docs: [PSI](https://docs.kernel.org/accounting/psi.html), [cgroup v2 CPU controller](https://docs.kernel.org/admin-guide/cgroup-v2.html#cpu)
