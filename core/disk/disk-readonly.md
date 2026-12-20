# Read-only filesystem / I/O errors

> **ID:** `disk-readonly` · **Step prefix:** `DR` · **Collector:** `sudo ./collect/collect.sh disk-readonly`

## You see

- `Read-only file system` (`EROFS`) when writing
- `Input/output error` (`EIO`) when reading or writing
- Kernel log: `EXT4-fs error`, `Remounting filesystem read-only`, `XFS ... Shutting down filesystem`,
  `BTRFS ... forced readonly`, `blk_update_request: I/O error`, `critical medium error`, `nvme ... timeout`
- Services crashing all at once, databases panicking, SSH works but nothing else does

> **Data is at risk.** The kernel made the filesystem read-only to stop further damage.
> Every step below is read-only. The first fix is almost always "copy important data off", not "repair".

## Quick check (30 seconds)

```bash
findmnt -t ext4,xfs,btrfs -O ro                       # real filesystems mounted read-only
journalctl -k -b | grep -iE 'i/o error|fs error|read-only|readonly|shutting down|medium error|nvme.*(timeout|reset)'
```

## Decision tree

```mermaid
flowchart TD
    A["EROFS or EIO"] --> B{"DR-1: FS mounted ro?"}
    B -->|"ro by design - fstab/ro option"| C["Not a failure - wrong path or config"]
    B -->|"remounted ro by kernel"| D{"DR-2: kernel log shows device errors?"}
    B -->|"still rw but EIO"| D
    D -->|"yes - I/O errors, timeouts, medium errors"| E{"DR-3: disk health"}
    E -->|"SMART/NVMe failing"| F["DR-5 STOP: hardware failing - back up first"]
    E -->|"health OK"| G{"DR-4: RAID / LVM thin / cloud volume?"}
    G -->|"thin pool full / RAID degraded / volume detached"| H["Fix the layer below"]
    G -->|"nothing found"| F
    D -->|"no - FS errors only"| I["DR-5 STOP: FS corruption without device errors - check RAM, plan offline fsck"]
```

## Steps

### DR-1 · Is it really mounted read-only, and why? `[read-only]`

```bash
findmnt -o TARGET,SOURCE,FSTYPE,OPTIONS -T /path/that/fails
grep -v '^#' /etc/fstab
```

**Read the output:**
- `ro` in `OPTIONS` **and** in `/etc/fstab` → it's read-only by design. Wrong path, or someone wants it that way. Done.
- `ro` in `OPTIONS` but `rw`/`defaults` in fstab → the kernel remounted it read-only after an error → **next: DR-2**
- `rw` but you get `EIO` → the device or the layer below is failing → **next: DR-2**
- `squashfs` / snap / ISO mounts are always `ro` — ignore them.

ext4's behaviour on error is set by `errors=` (`remount-ro`, `continue`, `panic`) — check `tune2fs -l /dev/<dev> | grep -i behavior`.

### DR-2 · What does the kernel say? `[read-only]`

```bash
journalctl -k -b --no-pager | grep -iE 'error|fail|read-only|readonly|remount|shutting down|timeout|reset|medium|sense' | tail -50
journalctl -k -b -1 --no-pager | grep -iE 'error|fail|read-only' | tail -50   # previous boot, if it rebooted
```

**Read the output:**

| Message pattern | Meaning | Next |
|---|---|---|
| `blk_update_request: I/O error`, `critical medium error`, `Unrecovered read error`, `ata*: failed command`, `sense key: Medium Error` | Disk can't read/write sectors | DR-3 |
| `nvme ... I/O ... timeout`, `nvme ... resetting controller`, `nvme ... controller is down` | NVMe drive or controller misbehaving | DR-3 |
| `EXT4-fs error`, `XFS ... Corruption detected`, `BTRFS ... csum failed` **with** device errors above | Corruption caused by the device | DR-3 |
| Same FS errors **without** any device errors | Corruption from something else: bad RAM, kernel bug, unclean shutdown, another host writing to the same disk | DR-5 |
| `device-mapper: thin: ... out of data space` / `switching pool to out-of-data-space` | LVM thin pool full | DR-4 |
| `md/raid...: Disk failure`, `degraded` | RAID member failed | DR-4 |
| Errors on `xvd*`, `nvme*` on a cloud VM, `Buffer I/O error` after a volume detach | Cloud volume detached or backend issue | DR-4 |

### DR-3 · Disk health `[read-only]`

```bash
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL,SERIAL,STATE
smartctl -H -A /dev/sdX            # SATA/SAS (smartmontools)
smartctl -H -A /dev/nvme0          # NVMe via smartctl
nvme smart-log /dev/nvme0          # NVMe via nvme-cli
```

**Read the output:**
- `SMART overall-health: FAILED` or NVMe `critical_warning` non-zero → **DR-5**
- SATA: rising `Reallocated_Sector_Ct`, `Current_Pending_Sector`, `Offline_Uncorrectable` → disk is dying → **DR-5**
- SATA: `UDMA_CRC_Error_Count` rising → cable/backplane, not the disk itself
- NVMe: `percentage_used` ≥ 100, `media_errors` > 0, `available_spare` below threshold → **DR-5**
- Health OK → **next: DR-4**
- Virtual disks (`virtio`, cloud volumes) have no real SMART → **next: DR-4**

### DR-4 · The layer below: RAID, LVM, cloud `[read-only]`

```bash
cat /proc/mdstat                                              # software RAID
mdadm --detail /dev/mdX
lvs -a -o lv_name,vg_name,lv_attr,lv_size,data_percent,metadata_percent
dmsetup status
multipath -ll                                                 # SAN multipath
```

**Read the output:**
- `[U_]` in `/proc/mdstat` → degraded RAID; one more failure and data is gone → **DR-5**
- Thin pool `Data%` or `Meta%` at 100 → pool exhausted; writes fail → extend the pool (see Fixes), then re-check the FS
- Multipath with all paths `failed` → storage network / SAN issue
- Cloud: check the provider console — volume state, events, burst/IOPS limits. A detached volume gives instant EIO.
- Nothing found → **DR-5**

### DR-5 · Decide `[STOP]`

Stop and hand over to a human with what you found. Decision options:

1. **Device is failing** → copy important data off **now** (`rsync`, DB dump, snapshot), before any reboot or repair.
   Reading a dying disk may fail at any moment; a reboot may not come back.
2. **FS corruption, device healthy** → plan an **offline** check: unmount (or boot from rescue), back up, then `fsck` / `xfs_repair`.
   Run a RAM test (`memtest86+`) if corruption came from nowhere.
3. **Layer below** (thin pool, RAID, cloud volume) → fix that first; the filesystem may be fine once writes succeed again.

## Common causes

| Cause | How you recognise it | Step |
|---|---|---|
| Dying SATA/SAS disk | Medium errors, reallocated/pending sectors | DR-2, DR-3 |
| Dying/overheated NVMe | Timeouts, controller resets, `critical_warning` | DR-2, DR-3 |
| Bad cable/backplane | `UDMA_CRC_Error_Count` rising, disk itself OK | DR-3 |
| LVM thin pool full | `out of data space` in dmesg, `Data%` 100 | DR-4 |
| Degraded RAID | `[U_]` in mdstat | DR-4 |
| Cloud volume detached / backend issue | EIO on virtual disk, provider events | DR-4 |
| Bad RAM / kernel bug | FS errors without device errors | DR-2, DR-5 |
| Same block device mounted on two hosts | Corruption after a failover/misconfiguration | DR-5 |

## Fixes

| Fix | Command | Risk | Reversible |
|---|---|---|---|
| Copy data off | `rsync -aHAX --info=progress2 /src /backup` / DB dump | Extra reads stress a dying disk — copy most important first | — |
| Extend thin pool | `lvextend -L +XG vg/pool` (needs free space in VG) | Low | No |
| Replace RAID member | `mdadm --manage /dev/mdX --add /dev/sdY` after physical swap | Rebuild stresses remaining disks | — |
| Offline FS check (ext4) | unmount, then `e2fsck -f /dev/X` | Can lose files to `lost+found` | No |
| Offline FS repair (XFS) | unmount, mount once to replay log, unmount, `xfs_repair /dev/X` | Low if log replayed first | No |
| Remount rw after root cause fixed | `mount -o remount,rw /mnt` | If the cause isn't fixed, more corruption | — |

## Red flags

| Don't | Why |
|---|---|
| `fsck` / `e2fsck` / `xfs_repair` on a **mounted** filesystem | Guaranteed further corruption |
| `xfs_repair -L` | Zeroes the journal — throws away the last metadata changes. Last resort only |
| `fsck -y` on a failing disk without a backup | Repairs on top of bad sectors can make things far worse |
| `mount -o remount,rw` "to get things working" | The kernel went read-only to protect your data; you're removing the protection |
| Reboot a box with a dying disk before copying data | It may not come back up |
| `dd` the disk to itself / "refresh" sectors with `badblocks -w` | `-w` is destructive — it erases the disk |

## See also

- [disk-full](disk-full.md) — a full thin pool starts as "disk full" and ends here
- [disk-slow](disk-slow.md) — failing disks are often slow long before they fail
- ArchWiki: [S.M.A.R.T.](https://wiki.archlinux.org/title/S.M.A.R.T.)
