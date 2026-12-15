#!/usr/bin/env bash
#
# diag.sh — RonyZap GPU rig diagnostic (zappa1 / zappa2 / zappa3)
# Usage:  sudo ./diag.sh            # full report to stdout
#         sudo ./diag.sh | tee /tmp/diag_$(hostname)_$(date +%Y%m%d_%H%M).txt
#
# Read-only. Runs no repricing, starts/stops nothing. Safe to run anytime.

set -uo pipefail

LOG=/var/log/gpu_monitor.log
DATA=/var/log/gpu_monitor_data.jsonl
# Was hardcoded to 3600 regardless of the rig's actual
# WORKLOAD_THROTTLE_GRACE_SECS -- real enforcement in gpu_monitor.sh always
# used the live conf value correctly (confirmed live on zappa1, 2026-10-31:
# the WORKLOAD THROTTLE log lines said "past the 1800s grace period" the
# whole time), but this display-only estimate silently assumed 3600s, so
# the "throttle in ~Xm" countdown shown here was wrong on any rig that
# overrides the default -- on zappa1 (1800s override) it overstated the
# remaining time by a full 30 minutes. The real cap always fired on
# schedule regardless; only this display estimate was stale.
[[ -f /etc/gpu_monitor.conf ]] && source /etc/gpu_monitor.conf
GRACE_SEC="${WORKLOAD_THROTTLE_GRACE_SECS:-3600}"

sec() { printf '\n\033[1m════ %s ════\033[0m\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

echo "RonyZap diag — host=$(hostname) — $(date -u '+%Y-%m-%d %H:%M:%S UTC')"

# ── 1. GPU state ─────────────────────────────────────────────
sec "1. GPU state (nvidia-smi)"
if have nvidia-smi; then
  nvidia-smi --query-gpu=index,name,temperature.gpu,utilization.gpu,power.draw,power.limit,memory.used,memory.total,pstate \
    --format=csv,noheader,nounits 2>/dev/null \
    | awk -F', ' '{printf "  GPU %s | %s | %s°C | util %s%% | %sW/%sW | %s/%s MiB | %s\n",$1,$2,$3,$4,$5,$6,$7,$8,$9}'
  echo "  -- processes --"
  nvidia-smi --query-compute-apps=gpu_uuid,pid,used_memory,process_name --format=csv,noheader 2>/dev/null \
    | sed 's/^/  /' || echo "  (none)"
else
  echo "  nvidia-smi not found"
fi

# ── 2. Throttle monitor state ────────────────────────────────
sec "2. Throttle state (busy-since files)"
# classify_current_gpu_proc(): same substring patterns gpu_monitor.sh's
# classify_workload() uses for mining/cracking, applied to whatever process
# is CURRENTLY on the GPU right now — a busy-since file only proves the GPU
# has been continuously busy with SOME process (it doesn't clear on a
# workload change, only on true idle), so its age alone doesn't mean the
# throttle actually fired. Confirmed live on Zappa1 (2026-09-23): a
# wildrig-multi rental was replaced by a ComfyUI rental on the same GPU
# without an idle gap, leaving a 127m-old busy-since file while the GPU sat
# uncapped at 550W the whole time — this diag used to print that as
# "THROTTLED", which was wrong.
classify_current_gpu_proc() {
  local idx="$1" pname pid line cmd
  line=$(nvidia-smi --query-compute-apps=gpu_uuid,pid,process_name --format=csv,noheader 2>/dev/null \
    | awk -F', ' -v want="$(nvidia-smi --query-gpu=index,uuid --format=csv,noheader 2>/dev/null | awk -F', ' -v i="$idx" '$1==i{print $2}')" \
      '$1==want{print $2", "$3; exit}')
  pid="${line%%, *}"; pname="${line#*, }"; [[ "$line" == *", "* ]] || pname=""
  pname="${pname,,}"
  # Renamed miners: a pool/stratum argument in the command line gives them away.
  if [[ "$pid" =~ ^[0-9]+$ ]]; then
    cmd="$(tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline")"
    case "${cmd,,}" in *--pool*|*stratum+*|*stratum://*) echo "mining"; return ;; esac
  fi
  case "$pname" in
    *miner*|*srbminer*|*xmrig*|*nbminer*|*t-rex*|*phoenixminer*|*lolminer*|*gminer*|*teamredminer*|*matador*|*wildrig*|*tsc-engine*|*tensorcash*) echo "mining" ;;
    *hashcat*|*hcxdump*|*hcxtools*|*johntheripper*|*john-the-ripper*) echo "cracking" ;;
    *) echo "$pname" ;;
  esac
}
now=$(date +%s); found=0
for f in /var/tmp/gpu_monitor_gpu_busy_since_*; do
  [ -e "$f" ] || continue
  found=1
  idx="${f##*gpu_monitor_gpu_busy_since_}"
  since=$(cat "$f" 2>/dev/null)
  [[ "$since" =~ ^[0-9]+$ ]] || { echo "  GPU $idx: unreadable ($f)"; continue; }
  elapsed=$(( now - since )); remaining=$(( GRACE_SEC - elapsed ))
  if (( remaining <= 0 )); then
    cur_cat=$(classify_current_gpu_proc "$idx")
    if [[ "$cur_cat" == "mining" || "$cur_cat" == "cracking" ]]; then
      echo "  GPU $idx: busy $((elapsed/60))m — THROTTLED (past grace ~$((elapsed/60-60))m ago, current: $cur_cat)"
    else
      echo "  GPU $idx: busy $((elapsed/60))m — NOT throttled (busy-since is stale from an earlier mining/cracking rental; current workload '${cur_cat:-idle}' isn't mining)"
    fi
  else
    echo "  GPU $idx: busy $((elapsed/60))m — throttle in ~$((remaining/60))m"
  fi
done
(( found == 0 )) && echo "  no busy-since files — nothing tracked toward throttle"
echo "  -- recent WORKLOAD THROTTLE lines --"
grep -a "WORKLOAD THROTTLE" "$LOG" 2>/dev/null | tail -5 | sed 's/^/  /' || true

# ── 2b. Hardware fault watcher (SERR / MCE / Xid / OOM) ──────
sec "2b. Hardware fault watcher (SERR/MCE/Xid/OOM, last 3 days)"
if have journalctl; then
  FAULT_RE='PCI SERR|Machine Check Exception|Hardware Error|Xid|NVRM: Xid|mce: \[Hardware Error\]|Out of memory|Killed process'
  # _TRANSPORT=kernel, not -k: -k means this boot only, so after an auto-reboot the Xid that
  # caused it was invisible here (zappa1 2026-11-10 20:00 showed "none" 6 min after one).
  # timeout + head: a flooded kernel journal (878 MB/hour seen 2026-12-15) made this hang.
  faults=$(timeout 60 journalctl --since "3 days ago" --no-pager _TRANSPORT=kernel 2>/dev/null | timeout 60 grep -aiE "$FAULT_RE" | head -5000)
  # Xid lines first: the cold-boot NVMe/AER burst (~170 lines) otherwise pushes them out of tail -30.
  xids=$(echo "$faults" | grep -a 'Xid')
  if [ -n "$xids" ]; then
    echo "  !! Xid lines (all boots, last 3 days; 79 = fell off the bus) !!"
    echo "$xids" | tail -20 | sed 's/^/  /'
  fi
  if [ -n "$faults" ]; then
    echo "  !! fault lines found (last 3 days) !!"
    echo "$faults" | tail -30 | sed 's/^/  /'
    n=$(echo "$faults" | wc -l)
    echo "  total matches: $n"
  else
    echo "  none — no SERR/MCE/Xid/OOM lines in kernel log, last 3 days"
  fi
else
  echo "  journalctl not found"
fi
echo "  -- BMC SEL hardware faults, last 15 entries (PCI SERR/MCE fire at BMC level -- kernel log above won't show these) --"
if have ipmitool; then
  sel=$(ipmitool sel elist 2>/dev/null | tail -15)
  if [ -n "$sel" ]; then
    echo "$sel" | sed 's/^/  /'
    hw=$(echo "$sel" | grep -aiE "PCI SERR|Machine Check|Uncorrectable" | grep -aviE "Temperature")
    temp=$(echo "$sel" | grep -aiE "Temperature.*Asserted" | grep -aviE "Deasserted")
    if [ -n "$hw" ]; then
      echo "  !! hardware fault line(s) in the above window !!"
      last_fault_line=$(echo "$hw" | tail -1)
      last_fault_ts=$(echo "$last_fault_line" | awk -F'|' '{print $2, $3}' | sed 's/UTC//;s/  */ /g')
      last_fault_epoch=$(date -u -d "$last_fault_ts" +%s 2>/dev/null)
      if [ -n "$last_fault_epoch" ]; then
        mins_ago=$(( ($(date -u +%s) - last_fault_epoch) / 60 ))
        echo "  most recent fault: $mins_ago min ago ($last_fault_ts UTC)"
      fi
    fi
    if [ -n "$temp" ]; then
      tcount=$(echo "$temp" | wc -l)
      echo "  note: $tcount temperature-threshold assertion(s) in this window (not a hardware fault — check airflow if frequent/sustained)"
    fi
  else
    echo "  ipmitool sel elist returned nothing (no BMC access / not root?)"
  fi
else
  echo "  ipmitool not installed — run: sudo apt install ipmitool"
fi
echo "  -- PCIe link width sanity (expect GEN4/5 x8 or x16 under load; GEN1 while idle is normal, GEN1 while rented is not) --"
if have nvidia-smi; then
  pcie=$(nvidia-smi --query-gpu=index,pcie.link.gen.current,pcie.link.width.current,utilization.gpu \
    --format=csv,noheader 2>/dev/null)
  echo "$pcie" | sed 's/^/  /'
  stuck=$(echo "$pcie" | awk -F', ' '$2=="1" && $4+0>0 {print}')
  [ -n "$stuck" ] && echo "  !! GPU(s) above are GEN1 while showing non-zero utilization — link failed to retrain under load, investigate slot/riser !!"
fi

# ── 3. Vast machine / rental snapshot ────────────────────────
sec "3. Vast machine snapshot (dump-machine-json)"
if have dump-machine-json; then
  dump-machine-json 2>/dev/null | grep -A0 -E \
    "num_gpus|gpu_occupancy|earn_hour|earn_day|listed_gpu_cost|min_bid_price|cur_state|rentable|end_date|client_run" \
    | sed 's/^/  /'
else
  echo "  dump-machine-json not found"
fi

# ── 4. Rental record the monitor has logged ──────────────────
sec "4. Monitor's rental record (last 3 rental_start)"
if [ -r "$DATA" ]; then
  grep -a '"type": "rental_start"' "$DATA" 2>/dev/null | tail -3 | sed 's/^/  /'
  echo "  -- last 3 data-log lines (any type) --"
  tail -3 "$DATA" 2>/dev/null | sed 's/^/  /'
else
  echo "  $DATA not readable"
fi

# ── 5. Pricing engine: erroring or just skipping? ────────────
sec "5. Pricing engine activity (last 40 relevant)"
if [ -r "$LOG" ]; then
  grep -a -E "Pricing Check|target\(|vacant=|price updated|idle-mode|ERROR|Traceback|Exception|skip" "$LOG" \
    2>/dev/null | tail -40 | sed 's/^/  /'
  echo
  # empty-block detector: Pricing Check immediately followed by End with nothing between
  echo "  -- empty vs non-empty pricing checks (last 20 pairs) --"
  awk '/--- Pricing Check ---/{s=NR; buf=""}
       /--- End Pricing Check ---/{ if(NR==s+1) empty++; else nonempty++ }
       END{printf "  empty=%d  non-empty=%d\n", empty+0, nonempty+0}' "$LOG"
else
  echo "  $LOG not readable"
fi

# Vast recomputes reliability2 in steps, so print only the readings where it changed.
# grep -a: the log has binary bytes, and without it grep prints only "Binary file matches".
# a flat stretch is Vast not having recomputed yet, not the rig doing anything wrong.
if [[ -r "$LOG" ]]; then
  echo
  echo "  -- reliability2 changes (last 15) --"
  grep -ah 'reliability2=' "$LOG" 2>/dev/null \
    | sed -nE 's/^\[([^]]+)\].*reliability2=([0-9.]+).*/\1 \2/p' \
    | awk '{v=sprintf("%.3f",$3)} v!=last {print "  " $1 " " $2 "  " v; last=v}' | tail -15
fi

# ── 6. Monitor service health ────────────────────────────────
sec "6. Monitor service / process health"
if have systemctl; then
  for u in gpu-monitor gpu-dashboard; do
    st=$(systemctl is-active "$u" 2>/dev/null); en=$(systemctl is-enabled "$u" 2>/dev/null)
    echo "  $u: active=$st enabled=$en"
    echo "  -- journal: $u (last 12) --"
    journalctl -u "$u" --no-pager -n 12 2>/dev/null | sed 's/^/    /'
  done
fi
# Xid 79 auto-reboot watcher: "inactive" here means a GPU drop waits for a human again
# (zappa2, 2026-11-10: 2 h down, reliability 0.866 -> 0.56).
if have systemctl; then
  st=$(systemctl is-active xid79-autoreboot 2>/dev/null); en=$(systemctl is-enabled xid79-autoreboot 2>/dev/null)
  echo "  xid79-autoreboot: active=${st:-unknown} enabled=${en:-not-installed}"
  [[ -r /var/log/xid79_autoreboot.log ]] && tail -4 /var/log/xid79_autoreboot.log | sed 's/^/    /'
fi
echo "  -- running processes --"
# redact secrets that leak through argv (Vast API key, bearer tokens, turn creds)
ps -eo pid,etime,cmd 2>/dev/null | grep -i -E "gpu[-_]monitor|gpu[-_]dashboard|vast" | grep -v grep \
  | sed -E 's/(api_key=|[Bb]earer +|token=|password=|--user=[^:]*:)[A-Za-z0-9._:-]+/\1<redacted>/g' \
  | sed -E 's/(--(password|passwd|email|token|api-key|secret)[= ]+)[^ ]+/\1<redacted>/g' \
  | sed -E 's/([A-Za-z0-9_]*(SECRET|TOKEN|PASSWORD|PASSWD|API_KEY|ACCESS_KEY|CLIENT_ID)[A-Za-z0-9_]*=)[^ ]+/\1<redacted>/g' \
  | sed 's/^/  /' || echo "  (none matched)"

# ── 7. Deploy targets + repo git state (for cross-rig sync) ───
sec "7. Deploy targets + repo git state"
for p in /usr/local/bin/gpu_monitor.sh /opt/gpu-monitor/dashboard; do
  [ -e "$p" ] && ls -la "$p" 2>/dev/null | sed 's/^/  /'
done
echo "  -- config override (/etc/gpu_monitor.conf) --"
# Allow-list only. NEVER cat this file or widen to a catch-all: it holds
# VASTAI_API_KEY, TELEGRAM_TOKEN and TELEGRAM_CHAT_ID.
# GPU_POWER_LIMIT forces one wattage on every GPU and silently beats POWER_LIMITS:
# zappa1 ran 525 W for weeks with POWER_LIMITS=400 in this file and nobody saw it.
CONF_KEYS='WORKLOAD_THROTTLE_LIMITS|WORKLOAD_THROTTLE_GRACE_SECS|GPU_POWER_OVERRIDE|POWER_LIMITS|GPU_POWER_LIMIT|GPU_FAN_FLOOR'
CONF_KEYS="$CONF_KEYS|PRICING_ENABLED|PRICE_TARGET_STAT|MARKET_PRICE_DISCOUNT"
CONF_KEYS="$CONF_KEYS|RATCHET_UP_WHILE_FULL|RATCHET_UP_WHILE_VACANT|RATCHET_UP_WHILE_PARTIAL"
CONF_KEYS="$CONF_KEYS|DECAY_PRICING|DECAY_GRACE_HOURS|DECAY_HOURS|PRICE_FLOORS"
CONF_KEYS="$CONF_KEYS|MAX_RENTAL_DAYS|LONG_RENTAL_DAYS|LONG_RENTAL_MIN_RELIABILITY|LONG_RENTAL_MIN_PRICE"
CONF_KEYS="$CONF_KEYS|IDLE_LISTING_THRESHOLD|VACANCY_RESUME_WINDOW_SECS|MIN_PRICE|MAX_PRICE"
conf=$(grep -a -E "^[[:space:]]*(export[[:space:]]+)?($CONF_KEYS)=" /etc/gpu_monitor.conf 2>/dev/null)
if [ -n "$conf" ]; then
  echo "$conf" | sed 's/^/  /'
else
  echo "  (no recognised override in conf — using script defaults)"
fi
echo "  -- repo HEAD (compare across rigs) --"
REPO=/home/ronyzap/ronyzap.github.io
if [ -d "$REPO/.git" ]; then
  git -C "$REPO" log -1 --oneline 2>/dev/null | sed 's/^/  /'
  git -C "$REPO" status -s 2>/dev/null | sed 's/^/  /' || true
  echo "  deployed gpu_monitor.sh matches repo: $(cmp -s "$REPO/gpu-monitor/gpu_monitor.sh" /usr/local/bin/gpu_monitor.sh 2>/dev/null && echo yes || echo 'NO — needs deploy')"
else
  echo "  repo not found at $REPO"
fi

# ── 8. System hygiene ────────────────────────────────────────
sec "8. System hygiene"
echo "  uptime:$(uptime -p 2>/dev/null | sed 's/up //')"
echo "  disk /: $(df -h / | awk 'NR==2{print $5" used, "$4" free"}')"
echo "  load:  $(cut -d' ' -f1-3 /proc/loadavg)"
if have nvidia-smi; then
  echo "  driver: $(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1)"
fi
echo

echo "diag complete — $(date -u '+%H:%M:%S UTC')"
