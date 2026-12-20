# shellcheck shell=bash
# Shared helpers for collectors. Sourced by collect.sh — not executable on its own.
#
# Contract for collectors:
#   - read-only: the only file written is the report itself
#   - never fail on a missing tool: `run` skips it and says so
#   - every section title references the step ID it supports: section "[DF-3] ..."

LT_VERSION="0.1.0"
LT_TIMEOUT=${LT_TIMEOUT:-20}          # seconds per command
LT_MAX_LINES=${LT_MAX_LINES:-200}     # max output lines per command
LT_OUTDIR=${LT_OUTDIR:-/tmp}
LT_NO_SANITIZE=${LT_NO_SANITIZE:-0}

export LC_ALL=C

have() { command -v "$1" >/dev/null 2>&1; }

is_root() { [ "$(id -u)" -eq 0 ]; }

section() { printf '\n== %s ==\n' "$*" >>"$LT_RAW"; }

note() { printf '%s\n' "$*" >>"$LT_RAW"; }

# run "<shell command>" [timeout_seconds]
# Executes via bash -c with a timeout, captures stdout+stderr, truncates long output.
# The first word must be an installed command (or a shell keyword), otherwise the step is skipped.
run() {
  local cmd=$1 tmo=${2:-$LT_TIMEOUT} first out rc lines
  first=${cmd%% *}
  printf '$ %s\n' "$cmd" >>"$LT_RAW"
  if ! have "$first"; then
    printf '[skipped: %s not installed]\n' "$first" >>"$LT_RAW"
    return 0
  fi
  if have timeout; then
    out=$(timeout "$tmo" bash -c "$cmd" 2>&1); rc=$?
  else
    out=$(bash -c "$cmd" 2>&1); rc=$?
  fi
  if [ -z "$out" ]; then
    out="(no output)"
  fi
  lines=$(printf '%s\n' "$out" | wc -l)
  if [ "$lines" -gt "$LT_MAX_LINES" ]; then
    printf '%s\n' "$out" | head -n "$LT_MAX_LINES" >>"$LT_RAW"
    printf '[... truncated %s more lines]\n' "$((lines - LT_MAX_LINES))" >>"$LT_RAW"
  else
    printf '%s\n' "$out" >>"$LT_RAW"
  fi
  if [ "$rc" -eq 124 ]; then
    printf '[skipped: timed out after %ss — output above may be partial]\n' "$tmo" >>"$LT_RAW"
  elif [ "$rc" -ne 0 ]; then
    printf '[exit %s]\n' "$rc" >>"$LT_RAW"
  fi
  return 0
}

# Mountpoints of real filesystems whose block (mode=blocks) or inode (mode=inodes) usage >= threshold %.
# Paths containing spaces are not supported.
full_mounts() {
  local mode=$1 threshold=$2 flag="-P"
  [ "$mode" = inodes ] && flag="-Pi"
  df "$flag" -x squashfs -x devtmpfs -x overlay -x iso9660 2>/dev/null \
    | awk -v t="$threshold" 'NR>1 { p=$5; sub("%","",p); if (p != "-" && p+0 >= t) print $6 }'
}

# lsof +L1 filtered to deleted files, biggest first, header kept on top.
lsof_deleted() {
  lsof -nP +L1 2>/dev/null | {
    IFS= read -r header && printf '%s\n' "$header"
    grep deleted | sort -k7 -n -r | head -40
  }
}

# Block devices of type "disk" (skips loop, zram, rom).
disks() {
  lsblk -dno NAME,TYPE 2>/dev/null | awk '$2=="disk" && $1 !~ /^(zram|loop)/ {print "/dev/"$1}'
}

# Source devices of mounted ext2/3/4 filesystems.
ext_devices() {
  findmnt -lno SOURCE -t ext2,ext3,ext4 2>/dev/null | sort -u
}

is_cgroup2() { [ -r /sys/fs/cgroup/cgroup.controllers ]; }

# cgroup v2: print "<value> <cgroup path>" for every cgroup whose memory.events <field> > 0.
cgroups_with_event() {
  local field=$1 f v
  [ -d /sys/fs/cgroup ] || return 0
  while IFS= read -r f; do
    v=$(awk -v k="$field" '$1==k {print $2}' "$f" 2>/dev/null)
    if [ "${v:-0}" -gt 0 ] 2>/dev/null; then
      printf '%s %s\n' "$v" "${f%/memory.events}"
    fi
  done < <(find /sys/fs/cgroup -name memory.events 2>/dev/null)
}

sanitize() {
  local f=$1 h hs hf args=()
  h=$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname)
  hs=${h%%.*}
  hf=$(hostname -f 2>/dev/null || true)
  for name in "$hf" "$h" "$hs"; do
    # skip empty, too short or generic names — replacing them would mangle normal words
    if [ "${#name}" -ge 4 ] && [ "$name" != localhost ]; then
      args+=(-e "s/\\b${name//./\\.}\\b/<host>/g")
    fi
  done
  sed -E -i \
    -e 's/\b([0-9]{1,3})\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\b/\1.x.x.x/g' \
    -e 's/(inet6[[:space:]]+)[0-9a-fA-F:]+/\1<ipv6>/g' \
    -e 's/\b([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}\b/<mac>/g' \
    -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/<email>/g' \
    -e 's#/home/[^/[:space:],;:"'"'"')]+#/home/<user>#g' \
    -e 's/((pass(word|wd)?|secret|token|api[_-]?key|access[_-]?key|credentials)[[:space:]]*[:=][[:space:]]*)[^[:space:],;]+/\1<redacted>/gI' \
    -e 's/(Bearer[[:space:]]+)[A-Za-z0-9._~+\/=-]+/\1<redacted>/g' \
    -e 's/AKIA[0-9A-Z]{16}/<redacted-aws-key>/g' \
    "${args[@]}" \
    "$f"
}

ldg_begin() {
  LT_SYMPTOM=$1
  local ts
  ts=$(date -u +%Y%m%d-%H%M%S)
  LT_REPORT="$LT_OUTDIR/lt-$LT_SYMPTOM-$ts.txt"
  LT_RAW=$(mktemp "$LT_OUTDIR/.lt-raw.XXXXXX") || { echo "cannot write to $LT_OUTDIR" >&2; exit 1; }
  chmod 600 "$LT_RAW"

  {
    echo "# linux-triage collector report"
    echo "# symptom:   $LT_SYMPTOM  (guide: see README map)"
    echo "# generated: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    echo "# collector: v$LT_VERSION"
    echo "# kernel:    $(uname -r) $(uname -m)"
    echo "# distro:    $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}")"
    echo "# virt:      $(systemd-detect-virt 2>/dev/null || echo unknown)"
    echo "# cgroup fs: $(stat -fc %T /sys/fs/cgroup 2>/dev/null || echo unknown)"
    echo "# root:      $(is_root && echo yes || echo 'NO — many sections will be incomplete, re-run with sudo')"
    echo "# sanitized: $([ "$LT_NO_SANITIZE" = 1 ] && echo NO || echo 'yes (IPv4 -> first octet, hostnames, /home/<user>, emails, MACs, obvious secrets)')"
    echo "# [skipped: ...] = no data (tool missing or timed out), NOT 'no problem'"
  } >>"$LT_RAW"

  section "[context] System overview"
  run "uptime"
  run "free -m"
  run "df -hT -x squashfs -x devtmpfs -x overlay"
  run "vmstat 1 3"
  run "grep -H . /proc/pressure/cpu /proc/pressure/memory /proc/pressure/io"
}

ldg_end() {
  if [ "$LT_NO_SANITIZE" != 1 ]; then
    sanitize "$LT_RAW"
  fi
  mv "$LT_RAW" "$LT_REPORT"
  echo "Report written to: $LT_REPORT" >&2
  echo "Review it before sharing. Sanitization is best-effort, not a guarantee." >&2
}
