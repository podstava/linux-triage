# Methodology

Every symptom tree in this repo is a specialisation of the same five steps.
If your problem isn't in the map, these steps still work.

## 1. State the problem

Before touching anything, answer in writing (a ticket, a chat message, a text file):

- **What exactly** is wrong? "Site is slow" → "p95 of `/api/orders` went from 200 ms to 4 s".
- **Since when?** A timestamp, not "recently".
- **Constant or intermittent?** Intermittent problems need sampling over time, not one snapshot.
- **What changed?** Deploys, package updates, config changes, traffic, cron jobs, the cloud provider.
- **Scope:** one host or many? One endpoint or all? One user or everyone?

Where to look for "what changed":

| Family | Package history | Config / deploys |
|---|---|---|
| Debian/Ubuntu | `/var/log/apt/history.log`, `/var/log/dpkg.log` | `last -x`, `journalctl --since`, your CI/CD log |
| RHEL/Fedora | `dnf history`, `/var/log/dnf.rpm.log` | same |
| Arch | `/var/log/pacman.log` | same |

> Half of all incidents are answered by "what changed?". The other half by "what's full?".

## 2. Read before you act

Logs first, hypotheses second.

```bash
journalctl -p warning -b                  # warnings and worse, current boot
journalctl -u <unit> --since "1 hour ago" # one service
journalctl -k -b                          # kernel log, current boot (same as dmesg, with timestamps)
journalctl -k -b -1                       # kernel log, PREVIOUS boot — after a crash/reboot
dmesg -T | tail -50                       # if journald isn't persistent
```

If `journalctl -b -1` says "no persistent journal", the evidence from before the reboot is gone.
Fix that later: `mkdir -p /var/log/journal` (or `Storage=persistent` in `journald.conf`).

## 3. The 60-second sweep

Based on Brendan Gregg's [USE method](https://www.brendangregg.com/usemethod.html) and
Netflix's [Linux performance analysis in 60 seconds](https://netflixtechblog.com/linux-performance-analysis-in-60-000-milliseconds-accc10403c55).
For every resource check **U**tilization, **S**aturation, **E**rrors.

```bash
uptime                       # load averages: trend over 1/5/15 min
dmesg -T | tail              # OOM kills, I/O errors, TCP drops
vmstat 1 5                   # r (run queue), b (blocked), si/so (swap), wa (iowait)
mpstat -P ALL 1 3            # one hot CPU = single-threaded bottleneck
pidstat 1 3                  # who is using the CPU
iostat -xz 1 3               # per-disk await, queue size, %util
free -m                      # look at "available", not "free"
cat /proc/pressure/{cpu,memory,io}   # PSI: is anything actually waiting on a resource?
df -h; df -i                 # space AND inodes
ss -s                        # socket summary
```

`mpstat`, `pidstat`, `iostat` come from **sysstat** — install it on every server before you need it.

**Pressure Stall Information (PSI)** is the most underused file in `/proc`.
`some avg10=25.00` on `memory` means that over the last 10 s, some task was stalled waiting for memory 25% of the time.
That's a direct answer to "is memory the bottleneck?", without interpreting five other metrics.

Map the result to a symptom:

| Sweep shows | Go to |
|---|---|
| `df` at 100% or `df -i` at 100% | [disk-full](../core/disk/disk-full.md) |
| I/O errors / remount in `dmesg` | [disk-readonly](../core/disk/disk-readonly.md) |
| High `wa`, high `b`, high io PSI | [disk-slow](../core/disk/disk-slow.md) |
| `Out of memory` / `oom-kill` in `dmesg` | [mem-oom](../core/memory/mem-oom.md) |
| `si`/`so` constantly non-zero, high memory PSI | [mem-swap](../core/memory/mem-swap.md) |
| Memory "available" shrinking over days | [mem-leak](../core/memory/mem-leak.md) |
| `r` above `nproc`, `id` near 0, high cpu PSI, or high `st` | [cpu-high](../core/cpu/cpu-high.md) |

## 4. Narrow down to a process

Once you know **which resource**, find **who**:

```bash
ps -eo pid,user,%cpu,%mem,rss,stat,etime,comm --sort=-%cpu | head
ls -l /proc/<pid>/fd | wc -l          # open files
cat /proc/<pid>/status                # memory, threads, state
cat /proc/<pid>/limits                # effective ulimits (not the ones you *think* it has)
strace -f -tt -p <pid> -o /tmp/s.txt  # what syscalls it's stuck in (adds overhead!)
lsof -p <pid>                         # files and sockets
```

## 5. Change one thing at a time — and write it down

- One change, then measure. Two changes at once = you'll never know which one helped (or hurt).
- Write down what you changed and when. Future you, at 3 AM, will thank you.
- **Collect evidence before fixing.** A restart is a fix *and* an evidence shredder.
  Run the collector first: `sudo ./collect/collect.sh <symptom>`.

## When to stop and escalate

- Hardware errors (SMART failures, NVMe critical warnings, ECC errors) → back up first, then call whoever owns the hardware.
- Data integrity is in doubt (filesystem corruption, database errors) → stop writing, snapshot, escalate.
- You're about to run anything from [red flags](red-flags.md) on production.
