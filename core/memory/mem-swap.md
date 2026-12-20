# Swap thrashing

> **ID:** `mem-swap` · **Step prefix:** `MS` · **Collector:** `sudo ./collect/collect.sh mem-swap`

## You see

- The box is barely responsive: SSH takes a minute to log in, commands hang
- Load average very high, CPU mostly in `wa` or idle
- Disk activity light constantly on, `kswapd0` near the top of `top`
- Swap usage high — **but high swap usage alone is not thrashing** (see MS-1)

## Quick check (30 seconds)

```bash
vmstat 1 5              # si / so columns: pages swapped in/out per second
cat /proc/pressure/memory
```

## Decision tree

```mermaid
flowchart TD
    A["Slow box, swap in use"] --> B{"MS-1: si/so constantly non-zero?"}
    B -->|"no - swap used, si/so near 0"| C["Cold pages parked in swap - not a problem"]
    B -->|"yes"| D{"MS-2: memory PSI full high?"}
    D -->|"low"| E["Mild paging - watch, check trend"]
    D -->|"high"| F{"MS-3: host-wide or one cgroup?"}
    F -->|"cgroup memory.high events growing"| G["Unit/container throttled at memory.high - raise or fix app"]
    F -->|"host-wide"| H{"MS-4: who is faulting / swapped?"}
    H -->|"one process growing"| I["mem-leak"]
    H -->|"working set simply bigger than RAM"| J["Too much workload - Fixes"]
```

## Steps

### MS-1 · Is it actually thrashing? `[read-only]`

```bash
vmstat 1 10
swapon --show
```

**Read the output:**
- `swpd` (swap used) high, but `si`/`so` ≈ 0 → pages were swapped out once and nobody needs them. Fine. Done.
- `si` **and** `so` constantly in the hundreds or thousands → the system keeps moving the same pages in and out → **next: MS-2**
- Only `so`, no `si` → memory is being pushed out under pressure, not yet read back. Early stage — **next: MS-2**

### MS-2 · How much does it hurt? `[read-only]`

```bash
cat /proc/pressure/memory
grep -E 'MemTotal|MemAvailable|SwapTotal|SwapFree|Active\(anon\)|Inactive\(anon\)' /proc/meminfo
```

PSI lines:
- `some` — share of time **at least one** task stalled on memory
- `full` — share of time **all** non-idle tasks stalled at once (the box did nothing useful)

**Read the output:**
- `full avg10` above a few percent → real productivity loss → **next: MS-3**
- `some` low, `full` ≈ 0 → paging exists but isn't hurting much. Watch the trend.
- No `/proc/pressure` → kernel < 4.20 or PSI disabled (`psi=0`). Use `vmstat` `si`/`so` and `wa` instead.

### MS-3 · Host-wide or one cgroup? `[read-only]`

cgroup v2 `memory.high` makes a cgroup reclaim and **throttle** above the limit — it looks exactly like thrashing,
but only inside that container/unit, while the host is fine.

```bash
# any cgroup with memory.high throttling events:
for f in $(find /sys/fs/cgroup -name memory.events 2>/dev/null); do
  h=$(awk '$1=="high"{print $2}' "$f"); [ "${h:-0}" -gt 0 ] && echo "$h $f"
done | sort -n | tail
cat /sys/fs/cgroup/<path>/memory.pressure        # per-cgroup PSI
```

**Read the output:**
- A cgroup with a growing `high` counter and high per-cgroup PSI → that unit is squeezed by its own `MemoryHigh=` → **Fixes** (raise it, or find why the app needs more → [mem-leak](mem-leak.md))
- Nothing like that → host-wide → **next: MS-4**

### MS-4 · Who is swapped out, who is faulting? `[read-only]`

```bash
# who has the most in swap:
for f in /proc/[0-9]*/status; do awk '/^Name/{n=$2} /^VmSwap/{print $2, n}' "$f" 2>/dev/null; done | sort -n | tail -10
# who is reading pages back in right now (major faults):
pidstat -r 1 5          # majflt/s column
ps -eo pid,maj_flt,rss,comm --sort=-maj_flt | head -10   # cumulative major faults
```

**Read the output:**
- One process has most of the swap **and** keeps growing → [mem-leak](mem-leak.md)
- Processes with high `majflt/s` are the ones suffering right now (they need pages that are in swap)
- Sum of RSS of the active processes > RAM → the working set simply doesn't fit. No bug — the box is undersized or overloaded → **Fixes**

### MS-5 · Swap configuration `[read-only]`

```bash
sysctl vm.swappiness vm.vfs_cache_pressure vm.min_free_kbytes
cat /sys/module/zswap/parameters/enabled 2>/dev/null
zramctl 2>/dev/null
swapon --show=NAME,TYPE,SIZE,USED,PRIO
```

**Read the output:**
- Swap on a slow HDD or network disk → every page-in is very expensive; thrashing is worse there
- `zram` / `zswap` enabled → compressed RAM swap; much faster than disk, but uses CPU and RAM
- `vm.swappiness` changes **how eagerly** anonymous memory is swapped vs page cache dropped. It's a tuning knob, not a fix for a too-small box

## Common causes

| Cause | How you recognise it | Step |
|---|---|---|
| Working set > RAM | Sum of active RSS > RAM, no single grower | MS-4 |
| Memory leak | One process grows, most of swap is its | MS-4 → mem-leak |
| Throttled cgroup | `memory.events` `high` growing for one unit | MS-3 |
| Too many workers | Many copies of one app | MS-4 |
| Swap on slow device | HDD/network swap, huge `await` on swap device | MS-5 |
| Not thrashing | Swap used, `si`/`so` ≈ 0 | MS-1 |

## Fixes

| Fix | Command | Risk | Reversible |
|---|---|---|---|
| Stop/reduce the biggest non-critical consumer | stop a batch job, reduce workers | That job stops | Yes |
| Raise cgroup soft limit | `systemctl set-property <unit> MemoryHigh=...` | Pressure moves to host | Yes |
| Cap a greedy unit | `MemoryMax=` on it | That unit OOMs instead of the host thrashing | Yes |
| Use zram/zswap instead of disk swap | distro-specific (`zram-generator`, `zswap.enabled=1`) | CPU cost | Yes |
| Tune swappiness | `sysctl vm.swappiness=10` (+ `/etc/sysctl.d/`) | Page cache gets dropped earlier instead | Yes |
| Let a userspace OOM killer act earlier | `systemd-oomd` / `earlyoom` | Kills something sooner instead of hours of thrashing | Yes |
| Add RAM / resize VM | — | Cost | — |

## Red flags

| Don't | Why |
|---|---|
| `swapoff -a` on a thrashing box | Forces everything from swap into RAM that isn't there: hang for a long time or OOM storm |
| `vm.swappiness=0` thinking it disables swap | It doesn't. It changes reclaim preference; you can still swap and still thrash |
| `echo 3 > /proc/sys/vm/drop_caches` | Drops page cache → apps re-read from disk that's already busy with swap |
| Add a huge swapfile as the fix | Turns a quick OOM into hours of an unusable box |
| Reboot without noting who was using memory | You'll be back here tomorrow with no data |

## See also

- [mem-oom](mem-oom.md) — what happens when swap runs out
- [mem-leak](mem-leak.md) — when one process slowly pushes everything else into swap
- [disk-slow](../disk/disk-slow.md) — the disk-side view of the same problem
- Kernel docs: [PSI — Pressure Stall Information](https://docs.kernel.org/accounting/psi.html)
