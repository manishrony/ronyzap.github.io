#!/bin/bash
# Hourly snapshot of host evidence before kaalia log rotation overwrites it.
# Deploy: copy to /home/ronyzap/rig-archive.sh, chmod +x, run from root crontab:
#   0 * * * * /home/ronyzap/rig-archive.sh >/dev/null 2>&1
# Read-only against the rig: copies logs and reads state, does not touch containers.

set -u
BASE=/home/ronyzap/rig-archive
DAY=$(date -u +%F)
HOUR=$(date -u +%H)
DIR="$BASE/$DAY"
mkdir -p "$DIR"

# Vast host agent logs (current and rotated)
cp -a /var/lib/vastai_kaalia/kaalia.log* "$DIR"/ 2>/dev/null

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

# Keep 30 days
find "$BASE" -mindepth 1 -maxdepth 1 -type d -mtime +30 -exec rm -rf {} + 2>/dev/null

exit 0
