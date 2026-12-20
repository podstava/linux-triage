# Memory keeps growing

> **ID:** `mem-leak` · **Step prefix:** `ML` · **Collector:** `sudo ./collect/collect.sh mem-leak` (samples over time, see below)

## You see

- "Used" memory climbs over hours or days and never comes back down
- Periodic OOM kills or restarts that "fix it for a while"
- Someone set up a nightly restart cron and called it a day
- Monitoring shows a sawtooth: slow climb → drop at restart → slow climb

## Quick check (30 seconds)

```bash
free -m                                                  # look at "available", not "free"
ps -eo pid,rss,etime,comm --sort=-rss | head -10         # biggest processes and their uptime
```

**First, make sure it's a real problem.** Linux uses free RAM as page cache. Low `free` with healthy `available` is normal.
The question is whether **`available` keeps shrinking**.

## Decision tree

```mermaid
flowchart TD
    A["Memory grows over time"] --> B{"ML-1: MemAvailable really shrinking?"}
    B -->|"no - only free drops"| C["Page cache - normal, not a leak"]
    B -->|"yes"| D{"ML-2: where does it grow?"}
    D -->|"one process RSS"| E{"ML-3: what kind of memory?"}
    D -->|"Shmem / tmpfs"| F["Files piling up in tmpfs or /dev/shm"]
    D -->|"SUnreclaim / slab"| G["ML-5: kernel memory"]
    D -->|"cgroup grows, processes don't"| H["Page cache charged to cgroup - usually fine, check MO-4"]
    E -->|"anon / heap"| I["ML-4 STOP: collect app-level evidence before restart"]
    E -->|"threads or FDs grow too"| J["Thread or connection leak"]
    E -->|"file-backed mappings"| K["mmap of growing files - usually not a leak"]
```

## Steps

### ML-1 · Is available memory actually shrinking? `[read-only]`

A single snapshot can't show a leak. You need samples over time.

```bash
# every 60 s, 10 times:
for i in $(seq 10); do date +%T; grep -E 'MemAvailable|Shmem:|SUnreclaim|AnonPages' /proc/meminfo; sleep 60; done
```

Or use your monitoring (node_exporter `node_memory_MemAvailable_bytes` over days is ideal).
The collector takes several samples automatically: `LT_SAMPLES=10 LT_INTERVAL=60 sudo ./collect/collect.sh mem-leak`.

**Read the output:**
- `MemAvailable` stable, only `MemFree` drops → page cache, normal → done
- `MemAvailable` trending down → note which other field grows with it → **next: ML-2**

### ML-2 · Where does it grow? `[read-only]`

Compare two samples taken some time apart:

```bash
ps -eo pid,rss,vsz,nlwp,etime,comm --sort=-rss | head -15   # RSS in KiB, nlwp = threads
grep -E 'AnonPages|Shmem:|Slab|SReclaimable|SUnreclaim|KernelStack|PageTables' /proc/meminfo
df -h -t tmpfs
```

**Read the output:**

| What grows | Meaning | Next |
|---|---|---|
| One process's RSS | The process allocates and doesn't free | ML-3 |
| Many instances of the same process | Process leak: workers/children not exiting | Check parent, `pstree -p` |
| `AnonPages` but no single process stands out | Many processes each growing a bit, or short-lived ones | ML-3 for the top few |
| `Shmem` / tmpfs usage | Files accumulating in `/dev/shm`, `/run`, `/tmp` (tmpfs) | Find and clean; fix the writer |
| `SUnreclaim` | Kernel memory | ML-5 |
| `KernelStack` | Thread count exploding somewhere | `ps -eo nlwp,pid,comm --sort=-nlwp \| head` |
| `PageTables` | Huge number of mappings / processes | Many processes or huge address spaces |

### ML-3 · What kind of memory does the process hold? `[read-only]`

```bash
P=<pid>
cat /proc/$P/smaps_rollup          # Rss, Pss, Anonymous, Swap totals
grep -E 'VmRSS|VmSwap|Threads' /proc/$P/status
ls /proc/$P/fd | wc -l             # open file descriptors
pmap -x $P | sort -k3 -n | tail -10   # biggest mappings by RSS
```

Take these twice, some time apart.

**Read the output:**
- `Anonymous` grows → heap/anonymous memory leak in the application → **next: ML-4**
- `Threads` grows → thread leak (each thread = stack + allocator arenas). Find what spawns them (thread pool config, unbounded executors)
- FD count grows → connection/file leak; often comes with memory growth. `ls -l /proc/$P/fd` shows what they point to
- Growth is in file-backed mappings (`pmap` shows file names) → the app mmaps growing files (DBs, caches); usually expected
- `VmSwap` grows while RSS is flat → the leak is being pushed to swap → it's still a leak

> **glibc malloc fragmentation:** multi-threaded apps on glibc can hold lots of freed memory in per-thread arenas.
> Looks like a leak, isn't one in the app code. Try `MALLOC_ARENA_MAX=2` (or jemalloc) as an experiment.

### ML-4 · Collect app-level evidence before restarting `[STOP]`

A restart fixes the symptom and destroys the evidence. Before restarting, get what the runtime offers:

| Runtime | Evidence | Command |
|---|---|---|
| JVM | Heap histogram / dump, native memory | `jcmd <pid> GC.class_histogram`, `jcmd <pid> GC.heap_dump /tmp/h.hprof`, `jcmd <pid> VM.native_memory summary` (needs `-XX:NativeMemoryTracking`) |
| Go | Heap profile | `curl localhost:<port>/debug/pprof/heap > heap.pprof` (if pprof enabled) |
| Python | Allocation growth | `tracemalloc` snapshots (in code), `memray attach <pid>` |
| Node.js | Heap snapshot | start with `--heapsnapshot-signal=SIGUSR2`, then `kill -USR2 <pid>`; or `--inspect` + DevTools |
| Native (C/C++) | Allocation tracing | `heaptrack -p <pid>`, `gcore <pid>` for a core dump |

Heap dumps are big and can pause the process — that's a production decision. Hand over to a human.

### ML-5 · Kernel memory growing `[read-only]`

```bash
grep -E 'Slab|SReclaimable|SUnreclaim' /proc/meminfo
slabtop -o -s c | head -20
cat /proc/sys/net/netfilter/nf_conntrack_count /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null
```

**Read the output:**
- `SReclaimable` (dentry, inode caches) big → reclaimable under pressure, normally harmless
- `SUnreclaim` big and growing, top slab entries are e.g. `kmalloc-*` → kernel or driver leak. Note kernel version and loaded modules (`lsmod`), search the slab name + kernel version, consider a kernel update
- `nf_conntrack` slab big, conntrack count near max → connection tracking table — traffic pattern or missing timeouts
- `[STOP]` — kernel leaks are rarely fixed in place; it's an upgrade/reboot decision

## Common causes

| Cause | How you recognise it | Step |
|---|---|---|
| App heap leak | Process `Anonymous` grows steadily | ML-3 |
| Unbounded in-app cache | Same as leak; growth slows as cache "fills" | ML-3 |
| Thread leak | `Threads`/`nlwp` grows, `KernelStack` grows | ML-2, ML-3 |
| Connection/FD leak | FD count grows | ML-3 |
| malloc fragmentation | Multi-threaded glibc app, RSS high but app-level heap small | ML-3 |
| Files piling in tmpfs | `Shmem` grows | ML-2 |
| Kernel/driver slab leak | `SUnreclaim` grows | ML-5 |
| Not a leak: page cache | `MemAvailable` stable | ML-1 |

## Fixes

| Fix | Command | Risk | Reversible |
|---|---|---|---|
| Fix the leak in code | — | — | — |
| Cap memory so it fails predictably | `MemoryHigh=`/`MemoryMax=` on the unit | Earlier OOM of that app, host survives | Yes |
| Scheduled restart **as a mitigation** | systemd timer / `RuntimeMaxSec=` | Hides the problem; label it as temporary | Yes |
| Reduce malloc arenas | `Environment=MALLOC_ARENA_MAX=2` | Slight perf cost in heavily threaded apps | Yes |
| Bound caches / pools | app config | — | Yes |
| Kernel update | package manager + reboot | Reboot | Partly |

## Red flags

| Don't | Why |
|---|---|
| `echo 3 > /proc/sys/vm/drop_caches` "to free memory" | Page cache isn't a leak; you only cause I/O |
| Restart before collecting evidence | Next time it leaks you'll know exactly as much as now |
| Nightly restart cron as "the fix" | It's a mitigation. Write it down as one, with a ticket |
| Heap dump of a huge JVM on production without thinking | Can pause the app for minutes and fill the disk |
| Judging by `free` instead of `available` | You'll chase page cache forever |

## See also

- [mem-oom](mem-oom.md) — where most leaks end
- [mem-swap](mem-swap.md) — where leaks go before they end
