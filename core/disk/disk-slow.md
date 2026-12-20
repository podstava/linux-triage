# Slow disk / I/O bottleneck

> **ID:** `disk-slow` · **Step prefix:** `DS` · **Collector:** `sudo ./collect/collect.sh disk-slow`

## You see

- High load average while CPUs are mostly idle
- Processes stuck in `D` state (uninterruptible sleep) — `kill -9` doesn't kill them
- High `wa` (iowait) in `top` / `vmstat`
- Application latency spikes, slow queries, `ls` or `sync` hanging
- Everything gets slow at the same time every night (hello, backups)

## Quick check (30 seconds)

```bash
vmstat 1 5                  # watch b (blocked) and wa (iowait)
cat /proc/pressure/io       # PSI: share of time tasks waited on I/O
iostat -xz 1 3              # per device: r_await/w_await, aqu-sz, %util
```

## Decision tree

```mermaid
flowchart TD
    A["Slow, high load, D-state"] --> B{"DS-1: really I/O? PSI io, b, wa"}
    B -->|"no"| X["Not disk - methodology sweep: CPU, memory, network"]
    B -->|"yes"| C{"DS-2: swap in/out si/so?"}
    C -->|"yes"| Y["Memory problem disguised as disk - mem-swap"]
    C -->|"no"| D{"DS-3: which device, what latency?"}
    D -->|"saturated: high util AND high queue"| E["DS-4: who is doing the I/O?"]
    D -->|"high latency at LOW load"| F["DS-5: device or backend is slow"]
    E -->|"expected job: backup, cron, vacuum"| G["Schedule, throttle or isolate"]
    E -->|"unexpected process"| H["Investigate that process"]
    F --> I["Health, RAID, cloud limits, NFS"]
```

## Steps

### DS-1 · Is it really I/O? `[read-only]`

```bash
cat /proc/pressure/io
vmstat 1 5
ps -eo state,pid,wchan:32,comm | awk '$1 ~ /^D/'
```

**Read the output:**
- PSI `some avg10` above ~10–20 and climbing → tasks really are waiting on I/O → **next: DS-2**
- `b` column (blocked processes) consistently > 0, `wa` high → same → **next: DS-2**
- `D`-state processes: the `wchan` column hints at what they're waiting for
  (`io_schedule`, `blk_mq_get_tag`, `jbd2...`, `xfs_...`, `nfs_...`, `rpc_wait_bit_killable` → NFS)
- None of the above → load is probably CPU or memory. Go back to the [60-second sweep](../../docs/methodology.md#3-the-60-second-sweep).

> **Load average counts D-state tasks.** A load of 40 on a 4-core box with idle CPUs is almost always I/O (or NFS).

### DS-2 · Rule out swap `[read-only]`

```bash
vmstat 1 5        # si / so columns
```

**Read the output:**
- `si`/`so` constantly non-zero → the disk is busy because the system is swapping. The disk is the victim, not the cause → [mem-swap](../memory/mem-swap.md)
- Zero or near-zero → **next: DS-3**

### DS-3 · Which device, and how bad? `[read-only]`

```bash
iostat -xz 1 5
# no sysstat? two samples of /proc/diskstats, 5 s apart, compare by hand or use the collector
```

Key columns (sysstat ≥ 12):

| Column | Meaning | Worry when |
|---|---|---|
| `r_await` / `w_await` | Avg ms per read/write, **including queue time** | SSD > ~5–10 ms, HDD > ~20–50 ms, sustained |
| `aqu-sz` | Avg queue length | Consistently > 1 per "spindle" / well above normal |
| `%util` | Time device was busy | ~100% on HDD = saturated. On SSD/NVMe/RAID it can show 100% with headroom left — don't trust it alone |
| `r/s`, `w/s`, `rkB/s`, `wkB/s` | Throughput | Compare to what the device can do |

**Read the output:**
- High await **and** high queue **and** high throughput → the device is saturated by load → **next: DS-4**
- High await at **low** throughput/IOPS → the device itself (or what's behind it) is slow → **next: DS-5**
- `dm-*` devices are LVM/crypt/multipath — map them with `lsblk` or `dmsetup ls`

### DS-4 · Who is doing the I/O? `[read-only]`

```bash
pidstat -d 1 5                 # per-process kB read/written per second
iotop -oPa                     # if installed: accumulated I/O per process
cat /proc/<pid>/io             # cumulative read_bytes / write_bytes for one process
```

**Read the output:**
- A known batch job: backup, `logrotate` compressing huge logs, `updatedb`/`mlocate`, DB autovacuum/compaction,
  `fstrim`, package updates, AV scan → it's workload, not a fault → **Fixes** (schedule/throttle)
- `kworker`, `jbd2`, `kswapd`, `[flush-*]` at the top → kernel writing back dirty pages on behalf of someone.
  Check who's generating writes and `grep -E 'Dirty|Writeback' /proc/meminfo`
- An unexpected process → that's your investigation now (`strace -f -e trace=file,write -p <pid>` shows what it writes)

### DS-5 · The device or backend is slow `[read-only]`

```bash
journalctl -k -b | grep -iE 'error|timeout|reset|slow' | tail -30
smartctl -A /dev/sdX                    # see disk-readonly DR-3
cat /proc/mdstat                        # RAID resync/rebuild eats I/O
cat /sys/block/<dev>/queue/scheduler    # current I/O scheduler
nfsiostat 1 5                           # NFS mounts (nfs-utils)
```

**Read the output:**
- Timeouts, resets, medium errors → the disk is failing slowly → [disk-readonly](disk-readonly.md) DR-3
- RAID `resync` / `recovery` in progress → expected degradation until it finishes
- **Cloud VM:** latency jumps after a period of heavy I/O → burst credits / IOPS limit exhausted (gp2/gp3, standard disks).
  Check provider metrics: throttled IOPS, burst balance, queue length.
- NFS: high `avg RTT` / `avg exe` → the problem is the NFS server or network, not this box
- **SSD writes slow at high fill level** (>90% full) → garbage collection pressure; free space and check `fstrim` runs

## Common causes

| Cause | How you recognise it | Step |
|---|---|---|
| Swapping | `si`/`so` non-zero | DS-2 |
| Backup / batch job | One process in `pidstat -d`, time-of-day pattern | DS-4 |
| Log compression by logrotate | `gzip`/`xz` at top after midnight | DS-4 |
| Cloud burst credits exhausted | Latency high at low IOPS, provider metrics | DS-5 |
| RAID rebuild | `/proc/mdstat` shows recovery | DS-5 |
| Failing disk | Timeouts/resets in dmesg, SMART counters | DS-5 |
| NFS server slow | `D` state with `nfs_`/`rpc_` wchan | DS-1, DS-5 |
| Nearly full SSD / no TRIM | Write latency degrades over time | DS-5 |

## Fixes

| Fix | Command | Risk | Reversible |
|---|---|---|---|
| Lower I/O priority of a batch job | `ionice -c3 -p <pid>` (idle class) | Job runs slower | Yes |
| Throttle a service via cgroup | `systemctl set-property <unit> "IOWriteBandwidthMax=/dev/sdX 20M"` (cgroup v2) | Service slower | Yes |
| Reschedule cron/backup | edit crontab / timer | — | Yes |
| Fix cloud volume class/IOPS | provider console | Cost | Yes |
| Enable periodic TRIM | `systemctl enable --now fstrim.timer` | None on modern SSDs | Yes |
| Move hot data to separate disk | migration | Downtime | — |

## Red flags

| Don't | Why |
|---|---|
| `echo 3 > /proc/sys/vm/drop_caches` | Throws away cache → every read now hits the slow disk → worse |
| `kill -9` processes in `D` state | They can't be killed until the I/O completes. Find what they're waiting on |
| Change the I/O scheduler on production blindly | Can make latency worse; test first |
| `sync` in a loop "to flush" | Hangs along with everything else, adds pressure |
| Restart the DB because "it's slow" | Cold cache after restart = even more reads from the slow disk |

## See also

- [mem-swap](../memory/mem-swap.md) — when the disk is slow because memory is short
- [disk-readonly](disk-readonly.md) — slow disks are often failing disks
- Brendan Gregg: [USE method — Linux checklist](https://www.brendangregg.com/USEmethod/use-linux.html)
