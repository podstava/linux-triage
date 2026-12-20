#!/usr/bin/env bash
# linux-triage collector.
# Usage: sudo ./collect/collect.sh <symptom>
#        ./collect/collect.sh            # list symptoms
#
# Read-only. Writes one report file to $LT_OUTDIR (default /tmp).
# Env: LT_OUTDIR, LT_TIMEOUT, LT_MAX_LINES, LT_NO_SANITIZE=1, plus per-symptom vars (see symptom files).

set -u

LT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source-path=SCRIPTDIR source=lib/common.sh
. "$LT_DIR/lib/common.sh"

list_symptoms() {
  echo "Usage: sudo $0 <symptom>"
  echo
  echo "Symptoms:"
  local f id desc
  for f in "$LT_DIR"/symptoms/*.sh; do
    id=$(basename "$f" .sh)
    desc=$(sed -n 's/^# DESC: //p' "$f" | head -1)
    printf '  %-16s %s\n' "$id" "$desc"
  done
}

if [ $# -lt 1 ] || [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
  list_symptoms
  exit 0
fi

symptom=$1
case $symptom in
  *[!a-z0-9-]*) echo "Invalid symptom name: $symptom" >&2; exit 2 ;;
esac
file="$LT_DIR/symptoms/$symptom.sh"
if [ ! -f "$file" ]; then
  echo "Unknown symptom: $symptom" >&2
  echo >&2
  list_symptoms >&2
  exit 2
fi

if ! is_root; then
  echo "Warning: not running as root — many checks will be incomplete. Re-run with sudo for a full report." >&2
fi

# shellcheck source=/dev/null
. "$file"
ldg_begin "$symptom"
collect
ldg_end
