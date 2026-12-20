# shellcheck shell=bash
# DESC: Read-only filesystem / I/O errors — mounts, kernel errors, disk health, RAID/LVM
# Guide: core/disk/disk-readonly.md

collect() {
  local dev d found

  section "[DR-1] Real filesystems and their mount options"
  run "findmnt -lo TARGET,SOURCE,FSTYPE,OPTIONS -t ext2,ext3,ext4,xfs,btrfs,f2fs,zfs,vfat,nfs,nfs4,cifs"
  run "findmnt -lo TARGET,SOURCE,FSTYPE,OPTIONS -O ro -t ext2,ext3,ext4,xfs,btrfs,f2fs,zfs,vfat"
  run "grep -vE '^[[:space:]]*(#|$)' /etc/fstab"

  section "[DR-1] ext filesystem state and error counters"
  found=0
  while IFS= read -r dev; do
    [ -n "$dev" ] || continue
    found=1
    run "tune2fs -l $(printf %q "$dev") | grep -iE '^(Filesystem state|Errors behavior|FS Error count|First error|Last error|Last mount time|Last checked|Mount count)'"
  done < <(ext_devices)
  [ "$found" = 1 ] || note "(no ext filesystems mounted)"

  section "[DR-2] Kernel errors — current boot"
  run "journalctl -k -b --no-pager | grep -iE 'error|fail|read-only|readonly|remount|shutting down|timeout|reset|medium|sense|corrupt|csum' | tail -60" 40
  section "[DR-2] Kernel errors — previous boot"
  run "journalctl -k -b -1 --no-pager | grep -iE 'error|fail|read-only|readonly|remount|shutting down|timeout|reset|medium|corrupt' | tail -40" 40

  section "[DR-3] Block devices"
  run "lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL,ROTA,STATE"

  section "[DR-3] Disk health (SMART / NVMe)"
  if have smartctl; then
    while IFS= read -r d; do
      [ -n "$d" ] || continue
      run "smartctl -H -A $(printf %q "$d")" 30
    done < <(disks)
  else
    note "[skipped: smartctl not installed — package smartmontools]"
  fi
  if have nvme; then
    for d in /dev/nvme[0-9]; do
      [ -e "$d" ] || continue
      run "nvme smart-log $(printf %q "$d")"
    done
  fi

  section "[DR-4] RAID, LVM, device-mapper, multipath"
  run "cat /proc/mdstat"
  run "lvs -a -o lv_name,vg_name,lv_attr,lv_size,data_percent,metadata_percent"
  run "dmsetup status"
  run "multipath -ll"
}
