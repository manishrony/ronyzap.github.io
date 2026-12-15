#!/bin/bash
# Hourly snapshot of host evidence before kaalia log rotation overwrites it.
# Deploy: copy to /home/ronyzap/rig-archive.sh, chmod +x, run from root crontab:
#   0 * * * * /home/ronyzap/rig-archive.sh >/dev/null 2>&1
# Read-only against the rig: copies logs and reads state, does not touch containers.
# Snapshots are gzip-compressed. Retention: RETAIN_DAYS (default 30).

set -u
BASE=${RIG_ARCHIVE_BASE:-/home/ronyzap/rig-archive}
KAALIA_DIR=${KAALIA_DIR:-/var/lib/vastai_kaalia}
RETAIN_DAYS=${RETAIN_DAYS:-30}
DAY=$(date -u +%F)
HOUR=$(date -u +%H)
DIR="$BASE/$DAY"
mkdir -p "$DIR"

# Vast host agent logs (current and rotated)
cp -a "$KAALIA_DIR"/kaalia.log* "$DIR"/ 2>/dev/null

# Kernel and GPU events for the last hour
journalctl -k --since "-1h" --utc > "$DIR/kernel-$HOUR.log" 2>/dev/null

# Memory and PSI
{
  date -u +%FT%TZ
  free -h
  cat /proc/pressure/memory 2>/dev/null
} > "$DIR/memory-$HOUR.txt"

# GPU state and PCIe link status
{
  date -u +%FT%TZ
  nvidia-smi --query-gpu=index,pci.bus_id,name,temperature.gpu,power.draw,power.limit,pcie.link.gen.current,pcie.link.width.current,utilization.gpu,memory.used --format=csv
} > "$DIR/gpu-$HOUR.csv" 2>/dev/null

# BMC power rails (ignore errors on hosts without ipmitool)
ipmitool sensor 2>/dev/null | grep -E 'VDD_|PSU|Power' > "$DIR/bmc-$HOUR.txt" 2>/dev/null

# Compress this hour's files (skip anything already compressed)
for f in "$DIR"/kaalia.log* "$DIR"/kernel-"$HOUR".log "$DIR"/memory-"$HOUR".txt "$DIR"/gpu-"$HOUR".csv "$DIR"/bmc-"$HOUR".txt; do
  case "$f" in *.gz) continue ;; esac   # already compressed by an earlier run
  [ -f "$f" ] && gzip -f "$f" 2>/dev/null
done

# Keep RETAIN_DAYS days
find "$BASE" -mindepth 1 -maxdepth 1 -type d -mtime +"$RETAIN_DAYS" -exec rm -rf {} + 2>/dev/null

exit 0
