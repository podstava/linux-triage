# shellcheck shell=bash
# DESC: No space left on device — space, inodes, deleted-open files, hidden usage
# Guide: core/disk/disk-full.md
# Env:   LT_FULL_PCT (default 85) — filesystems at or above this % get a du breakdown
#        LT_DU_TIMEOUT (default 90) — seconds per du run

export -f lsof_deleted

collect() {
  local pct=${LT_FULL_PCT:-85} dut=${LT_DU_TIMEOUT:-90} m dev found

  section "[DF-1/DF-2] Space and inodes by filesystem"
  run "df -hT -x squashfs -x devtmpfs"
  run "df -i -x squashfs -x devtmpfs"
  run "findmnt -lo TARGET,SOURCE,FSTYPE,OPTIONS -t ext2,ext3,ext4,xfs,btrfs,zfs,f2fs,tmpfs,overlay,nfs,nfs4,cifs,vfat"

  section "[DF-2] ext4 reserved blocks"
  found=0
  while IFS= read -r dev; do
    [ -n "$dev" ] || continue
    found=1
    run "tune2fs -l $(printf %q "$dev") | grep -iE '^(Block count|Reserved block count|Block size|Free blocks)'"
  done < <(ext_devices)
  [ "$found" = 1 ] || note "(no ext filesystems mounted)"

  section "[DF-3] Biggest directories on filesystems >= ${pct}% full"
  found=0
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    found=1
    run "du -xh --max-depth=2 $(printf %q "$m") 2>/dev/null | sort -h | tail -25" "$dut"
  done < <(full_mounts blocks "$pct")
  [ "$found" = 1 ] || note "(no filesystem at or above ${pct}% — set LT_FULL_PCT lower to inspect anyway)"

  section "[DF-3] Usual suspects"
  run "journalctl --disk-usage"
  run "du -sh /var/log /var/cache /var/tmp /tmp /var/lib/docker /var/lib/containerd /var/lib/containers /var/lib/systemd/coredump /var/lib/snapd 2>/dev/null || true" "$dut"
  run "du -ah /var/log 2>/dev/null | sort -h | tail -15" "$dut"
  run "docker system df"
  run "find /var/lib/postgresql /var/lib/pgsql -maxdepth 5 -type d -name pg_wal -exec du -sh {} + 2>/dev/null || true"
  run "coredumpctl list --no-pager --since=-7d"

  section "[DF-4] Deleted but still open files"
  if have lsof; then
    run "lsof_deleted"
  else
    note "(lsof not installed — using /proc)"
    run "find /proc/[0-9]*/fd -lname '*(deleted)' -printf '%s\t%p -> %l\n' 2>/dev/null | head -40"
  fi

  section "[DF-5] Thin pools, snapshots, CoW filesystems"
  run "lvs -o lv_name,vg_name,lv_attr,lv_size,data_percent,metadata_percent"
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    run "btrfs filesystem usage -h $(printf %q "$m")"
    run "btrfs subvolume list -s $(printf %q "$m")"
  done < <(findmnt -lno TARGET -t btrfs 2>/dev/null)
  run "zfs list -t snapshot -o name,used -s used 2>/dev/null | tail -20"

  section "[DF-6] Inode-heavy directories on filesystems with inode use >= ${pct}%"
  found=0
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    found=1
    run "du --inodes -x --max-depth=2 $(printf %q "$m") 2>/dev/null | sort -n | tail -25" "$dut"
  done < <(full_mounts inodes "$pct")
  [ "$found" = 1 ] || note "(no filesystem with inode use at or above ${pct}%)"

  section "[DF-7] tmpfs, quotas, inotify"
  run "df -h -t tmpfs"
  run "repquota -as"
  run "sysctl fs.inotify.max_user_watches fs.inotify.max_user_instances"

  section "[context] Recent ENOSPC messages (24h)"
  run "journalctl --since=-24h --no-pager | grep -iE 'no space left|ENOSPC' | tail -30" 40
}
