# Disk full

> **ID:** `disk-full` · **Step prefix:** `DF` · **Collector:** `sudo ./collect/collect.sh disk-full`

## You see

- `No space left on device` (`ENOSPC`) when writing, creating files, or starting services
- Services failing to start, databases refusing writes, logs stop updating
- `df` at 100% — **or `df` showing free space and the error anyway** (that's the interesting case)
- `tail: inotify cannot be used, reverting to polling: No space left on device` — not a disk problem at all, see DF-7

## Quick check (30 seconds)

```bash
df -hT          # space per filesystem
df -i           # inodes per filesystem
```

## Decision tree

```mermaid
flowchart TD
    A["ENOSPC: No space left on device"] --> B{"DF-1/2: failing path's FS at 100% in df -h?"}
    B -->|yes| C{"DF-3: du finds the space?"}
    C -->|yes| D["DF-3: big dirs - logs, journal, docker, caches, DB data"]
    C -->|"no, du much less than df"| E{"DF-4: lsof +L1 shows deleted-but-open files?"}
    E -->|yes| F["Process holds deleted file - see Fixes"]
    E -->|no| G["DF-5: hidden under a mountpoint, snapshots, thin pools"]
    B -->|no| H{"DF-6: df -i at 100%?"}
    H -->|yes| I["DF-6: millions of small files - find the directory"]
    H -->|no| J["DF-7: quota, tmpfs, container limits, inotify"]
```

## Steps

### DF-1 · Which filesystem is actually failing? `[read-only]`

The error happens on a specific path. Find which filesystem that path lives on — it's not always `/`.

```bash
df -hT /path/that/fails
findmnt -T /path/that/fails
```

**Read the output:**
- Note `Type` (`ext4`, `xfs`, `btrfs`, `tmpfs`, `overlay`, `nfs`...) — it matters in DF-5 and DF-7.
- `tmpfs` (often `/tmp`, `/run`, `/dev/shm`) lives in RAM and has its own size limit → **next: DF-7**
- `overlay` → you're inside a container, the real disk is on the host (`/var/lib/docker` or similar) → check there.
- Otherwise → **next: DF-2**

### DF-2 · Blocks or inodes? `[read-only]`

```bash
df -h  <mountpoint>
df -i  <mountpoint>
```

**Read the output:**
- `Use%` 100% (or ~95% on ext4 for non-root users — see note) → **next: DF-3**
- `IUse%` 100% while space is free → **next: DF-6**
- Neither is full → **next: DF-7**

> **ext4 reserved blocks:** by default 5% of an ext4 filesystem is reserved for root.
> Non-root processes get `ENOSPC` while `df` still shows a few percent free. Check with
> `tune2fs -l /dev/<dev> | grep -i 'reserved block count'`.

### DF-3 · Where did the space go? `[read-only]`

```bash
du -xh --max-depth=1 <mountpoint> 2>/dev/null | sort -h | tail -15
# then drill into the biggest directory, repeat
ncdu -x <mountpoint>          # if installed — much nicer
```

`-x` keeps `du` on one filesystem, otherwise it wanders into `/proc` and other mounts.

Usual suspects:

| Location | Check | Typical cause |
|---|---|---|
| `/var/log` | `du -sh /var/log/* \| sort -h` | Log rotation broken, debug logging left on, app logging in a loop |
| systemd journal | `journalctl --disk-usage` | No `SystemMaxUse` limit |
| `/var/lib/docker` | `docker system df` | Old images, stopped containers, container logs (`*-json.log`), volumes |
| Package caches | `/var/cache/apt`, `/var/cache/dnf`, `/var/cache/pacman/pkg` | Never cleaned |
| Core dumps | `/var/lib/systemd/coredump`, `coredumpctl list` | A crash-looping service dumping core |
| PostgreSQL WAL | `du -sh <datadir>/pg_wal` | Stale replication slot or failing archive_command (**never** delete WAL by hand) |
| `/tmp`, `/var/tmp` | `du -sh /tmp/* \| sort -h` | Uploads, build artefacts, crashed jobs |
| Home dirs | `du -sh /home/* /root` | Someone's dump, backup or download |

**Read the output:**
- Found it → **Fixes**
- `du` total is far smaller than `df` "Used" → space is used by something `du` can't see → **next: DF-4**

### DF-4 · Deleted files still held open `[read-only]`

When a file is deleted while a process still has it open, the name disappears (so `du` doesn't see it)
but the blocks stay allocated until the process closes it. Classic cause: someone `rm`'d a huge log file
instead of truncating it, and the service is still writing to it.

```bash
lsof -nP +L1 2>/dev/null                                 # files with link count 0
# no lsof:
find /proc/[0-9]*/fd -lname '*(deleted)' -printf '%p -> %l\n' 2>/dev/null
```

**Read the output:**
- `SIZE/OFF` column shows big files with `(deleted)` → that's your space. Note PID and FD → **Fixes**
- Nothing → **next: DF-5**

### DF-5 · Space hidden from du `[read-only]` / `[changes state]`

Remaining places `du` can't see:

**a) Files hidden under a mountpoint.** Data was written into `/data` *before* a disk was mounted on `/data`.
It's still on the root filesystem, invisible under the mount. To look, bind-mount `/` somewhere else
`[changes state]` — harmless, but ask first on production:

```bash
mkdir -p /mnt/rootview && mount --bind / /mnt/rootview
du -xh --max-depth=1 /mnt/rootview/<mountpoint> | sort -h | tail
umount /mnt/rootview
```

**b) Snapshots and copy-on-write filesystems** `[read-only]`:

```bash
btrfs filesystem usage <mountpoint>     # btrfs: df lies, this doesn't
btrfs subvolume list -s <mountpoint>    # snapshots (snapper, timeshift)
zfs list -t snapshot -o name,used -s used  # ZFS
lvs -o lv_name,vg_name,lv_size,data_percent,metadata_percent   # LVM thin pools
```

**Read the output:**
- LVM thin pool `Data%` near 100% → the pool is full, not the filesystem. This can turn into I/O errors → also see [disk-readonly](disk-readonly.md)
- Lots of snapshot usage → snapshots are holding deleted data → **Fixes**
- Still nothing → `[STOP]`, report everything collected so far.

### DF-6 · Inodes exhausted `[read-only]`

Every file uses one inode. Millions of tiny files (session files, mail queue, cache shards, a runaway job
creating temp files) exhaust inodes while space is free.

```bash
du --inodes -x --max-depth=1 <mountpoint> 2>/dev/null | sort -n | tail -15
# drill down into the biggest number, repeat
```

**Read the output:**
- A directory with millions of entries → find out what writes there (`lsof +D <dir>` is slow on huge dirs; check app configs, cron) → **Fixes**

> On ext4 the inode count is fixed at mkfs time. XFS and btrfs allocate inodes dynamically, so true inode exhaustion is rare there.

### DF-7 · Disk isn't full but ENOSPC anyway `[read-only]`

```bash
df -h -t tmpfs                                 # tmpfs limits (RAM-backed)
quota -s 2>/dev/null; repquota -as 2>/dev/null # user/group quotas
xfs_quota -x -c 'report -h' <mountpoint>       # XFS project quotas
sysctl fs.inotify.max_user_watches fs.inotify.max_user_instances
ipcs -m                                         # SysV shared memory segments
```

**Read the output:**
- tmpfs at 100% → something is filling `/tmp`, `/dev/shm` or `/run` (it also eats RAM!) → **DF-3** on that mount
- Quota at limit → per-user/project limit, not the disk
- Error mentions `inotify` → not a disk problem. `inotify_add_watch` returns `ENOSPC` when the watch limit is hit
  (IDEs, file watchers, log shippers, `tail -f` on many files). Raise `fs.inotify.max_user_watches` or find the process hoarding watches.
- Inside a container → check the container runtime's storage limits and the host's disk.

## Common causes

| Cause | How you recognise it | Step |
|---|---|---|
| Log grows without rotation | `/var/log/<app>` huge, one file of many GB | DF-3 |
| Deleted log still open | `du` ≪ `df`, `lsof +L1` shows `(deleted)` | DF-4 |
| Docker leftovers | `/var/lib/docker` huge, `docker system df` reclaimable | DF-3 |
| WAL piling up | `pg_wal` huge, inactive replication slot | DF-3 |
| Data under mountpoint | `du` ≪ `df`, no deleted files, mount added recently | DF-5 |
| Snapshot bloat | btrfs/ZFS/LVM, snapshot tool installed | DF-5 |
| Inode exhaustion | `df -i` 100%, `df -h` fine | DF-6 |
| tmpfs full | Failing path is under `/tmp`, `/dev/shm`, `/run` | DF-7 |
| inotify limit | Message mentions inotify | DF-7 |

## Fixes

Ordered from safest to riskiest. Each changes state — human decides.

| Fix | Command | Risk | Reversible |
|---|---|---|---|
| Trim journal | `journalctl --vacuum-size=500M` | Loses old logs | No |
| Clean package cache | `apt-get clean` / `dnf clean all` / `paccache -r` | None | — |
| Truncate (not delete!) a log in use | `truncate -s 0 /var/log/app.log` | Loses log contents | No |
| Free a deleted-but-open file | Restart the owning service; or `: > /proc/<pid>/fd/<fd>` | Restart: downtime. Truncate via /proc: the app keeps writing at its old offset → sparse file, usually fine for logs, **never** for databases | No |
| Docker cleanup | `docker image prune`, `docker container prune`, `docker builder prune` | Removes unused images/containers | No |
| Fix log rotation | logrotate config / `SystemMaxUse=` in `journald.conf` | Low | Yes |
| Delete snapshots | `snapper delete`, `zfs destroy pool@snap`, `lvremove` | Loses restore points | No |
| Delete millions of small files | `find <dir> -type f -mtime +7 -delete` | Data loss if the path is wrong — dry-run with `-print` first | No |
| Raise inotify limit | `sysctl fs.inotify.max_user_watches=524288` (+ `/etc/sysctl.d/`) | Slightly more kernel memory | Yes |
| Grow the filesystem | `growpart` + `resize2fs` / `xfs_growfs` | Low with backups; XFS cannot shrink | Partly |

## Red flags

| Don't | Why |
|---|---|
| `rm` a log file the service is writing to | Frees nothing (DF-4), destroys evidence. Truncate instead |
| `rm -rf /var/log/*` | Services expecting their log dirs fail to start; all evidence gone |
| Delete files in `pg_wal` by hand | Corrupts the database. Fix the replication slot / archiving instead |
| `docker system prune -a --volumes` | `--volumes` deletes named volumes — that's often your data |
| `rm *` in a directory with millions of files | "Argument list too long", and if it works it's on the wrong dir. Use `find -delete` after a dry run |
| `tune2fs -m 0` on the root filesystem | Removes the root reserve; next time root itself can't log in or write |

## See also

- [disk-readonly](disk-readonly.md) — a full thin pool or a full disk under a VM can look like I/O errors
- [mem-oom](../memory/mem-oom.md) — a full tmpfs eats RAM too
- ArchWiki: [General troubleshooting](https://wiki.archlinux.org/title/General_troubleshooting)
