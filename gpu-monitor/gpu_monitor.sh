#!/usr/bin/env bash
# GPU Power Management Monitor
# - Sets all GPUs to their per-model power default on startup and every cycle
#   (see POWER_LIMITS)
# - Checks GPU temps every hour; Telegram alert only if >75°C
# - Monitors Vast.ai rental start/end + per-GPU occupancy every 5 min (also
#   triggers an immediate re-price on any occupancy change, see vastai_pricing)
# - Syncs earnings from Vast.ai API on startup and every hour
# - Dynamic pricing every 30 min; Telegram only on price change
# - Rental events (start/end) always alert on Telegram
# - Max rental capped at 14 days (2 weeks) per pricing update

# Intentionally no set -euo pipefail — this is a resilient daemon that
# must survive API errors, transient network failures, and bad GPU readings.

LOG_FILE="/var/log/gpu_monitor.log"
JSONL_FILE="/var/log/gpu_monitor_data.jsonl"
TEMP_THRESHOLD=75        # °C — logged as a temp_warning event only (no Telegram; renters hit this routinely)
# GPU heat Telegram alerts (checked every GPU_CHECK_INTERVAL). Two cases:
#  - any GPU at/above GPU_TEMP_ALERT
#  - a GPU at/above GPU_FAN_STUCK_TEMP whose fan reads at/below GPU_FAN_STUCK_MAX %,
#    i.e. its fans aren't responding to heat. Seen on zappa2 2026-11-13: GPU 5
#    (MSI, 85:00) throttling at 90 °C with its fan at 30% for days, while
#    TEMP_THRESHOLD above only ever wrote a log line nobody read.
# At most one alert per GPU per GPU_HEAT_ALERT_COOLDOWN seconds. Override any of
# these in /etc/gpu_monitor.conf; GPU_TEMP_ALERT=0 turns both alerts off.
GPU_TEMP_ALERT="${GPU_TEMP_ALERT:-85}"
GPU_FAN_STUCK_TEMP="${GPU_FAN_STUCK_TEMP:-80}"
GPU_FAN_STUCK_MAX="${GPU_FAN_STUCK_MAX:-35}"
GPU_HEAT_ALERT_COOLDOWN="${GPU_HEAT_ALERT_COOLDOWN:-1800}"
GPU_HEAT_ALERT_DIR="/var/tmp/gpu_monitor_heat_alert"
# Automatic clock throttle for any GPU that reaches GPU_CLOCK_HOT_TEMP (checked
# every THERMAL_CHECK_INTERVAL). Power can't do this job: 400 W is an RTX 5090's
# minimum power limit, and zappa2's GPU 5 still reached 90 °C at it on
# 2026-11-13. Locking the graphics clock lower (nvidia-smi -lgc) cuts heat
# further. It steps down one GPU_CLOCK_STEPS entry per GPU_CLOCK_STEP_DWELL_SECS
# while still hot, and steps back up one entry after GPU_CLOCK_RESTORE_SECS at
# or below GPU_CLOCK_COOL_TEMP. Back at the top it unlocks (nvidia-smi -rgc). The
# renter keeps running, only slower, which beats the card falling off the bus.
# GPU_CLOCK_THROTTLE=0 in /etc/gpu_monitor.conf turns it off.
GPU_CLOCK_THROTTLE="${GPU_CLOCK_THROTTLE:-1}"
GPU_CLOCK_HOT_TEMP="${GPU_CLOCK_HOT_TEMP:-90}"
GPU_CLOCK_COOL_TEMP="${GPU_CLOCK_COOL_TEMP:-78}"
GPU_CLOCK_STEPS="${GPU_CLOCK_STEPS:-2400 2100 1800}"   # MHz max graphics clock per step
GPU_CLOCK_MIN_MHZ="${GPU_CLOCK_MIN_MHZ:-210}"
GPU_CLOCK_STEP_DWELL_SECS="${GPU_CLOCK_STEP_DWELL_SECS:-120}"
GPU_CLOCK_RESTORE_SECS="${GPU_CLOCK_RESTORE_SECS:-300}"
GPU_CLOCK_STATE_DIR="/var/tmp/gpu_monitor_clock"
# Fan-policy guard (every GPU_CHECK_INTERVAL). On 2026-11-13 zappa2's GPU 5 (ASUS)
# had both fans stuck in NVML MANUAL policy at 30%, so its own fan curve never
# ran and it throttled at 90 °C. GPU 2 had one fan pinned at 80% the same way.
# Nothing on the host set them, so a renter container is the likely source.
# This puts any MANUAL fan back to automatic (nvmlDeviceSetFanControlPolicy, which
# worked where nvmlDeviceSetDefaultFanSpeed_v2 did not) and sends a Telegram
# alert, so the next time it happens we learn when and on which GPU. GPUs listed
# in GPU_FAN_FLOOR are skipped, because that floor deliberately holds them manual.
# Needs Python NVML bindings; set up once with:
#   python3 -m venv /opt/nvml && /opt/nvml/bin/pip install nvidia-ml-py
# FAN_POLICY_GUARD=0 turns it off.
FAN_POLICY_GUARD="${FAN_POLICY_GUARD:-1}"
NVML_PY="${NVML_PY:-/opt/nvml/bin/python}"
FAN_POLICY_ALERT_COOLDOWN="${FAN_POLICY_ALERT_COOLDOWN:-21600}"   # 6 h per GPU
FAN_POLICY_STATE_DIR="/var/tmp/gpu_monitor_fan_policy"
CHECK_INTERVAL=3600      # 1 hour in seconds (earnings sync, power-limit re-apply,
                         # fault/selftest checks — the rate-limit-sensitive stuff)
# How often to refresh /machines/ and react to it: vastai_check() (rental
# start/end + per-GPU occupancy), check_gpu_rental_changes() (partial GPU
# rented/freed detection), and the PRICE_INTERVAL gate for vastai_pricing()
# (dynamic re-pricing of a newly-freed GPU). These all used to be nested
# inside the CHECK_INTERVAL (hourly) cycle, so a partial GPU-occupancy change
# (confirmed live on Zappa1, 2026-07-18 — one GPU released mid-rental) took up
# to ~1-2h to be detected, re-priced, or reflected on the dashboard's per-GPU
# badges. /machines/ is a cheap GET with no evidence of aggressive rate
# limiting (unlike the earnings endpoint, which explicitly needs 2-3s
# spacing) — 5 minutes balances responsiveness against call volume.
GPU_CHECK_INTERVAL=300

# --- CPU thermal monitoring ---
CPU_TEMP_THRESHOLD=90    # °C — CPU Telegram alert if exceeded (Ryzen/EPYC Tjmax ~95°C)
# Opt-in protection: when CPU temp exceeds CPU_TEMP_CRITICAL, temporarily lower
# every GPU's power limit by CPU_PROTECT_DROP watts to cut chassis heat. OFF by
# default (0) because it reduces a paying renter's GPU performance. Set to 1 in
# /etc/gpu_monitor.conf (CPU_THERMAL_PROTECT=1) to enable.
CPU_THERMAL_PROTECT="${CPU_THERMAL_PROTECT:-0}"
CPU_TEMP_CRITICAL=94     # °C — trigger point for the opt-in protective throttle
CPU_PROTECT_DROP=100     # W — how much to drop each GPU's cap while protecting
CPU_ALERT_FILE="/var/tmp/gpu_monitor_cpu_alert"  # throttles the CPU alert to 1/30min

# --- CPU frequency thermal throttle (the direct, effective CPU heat lever) ---
# When CPU temp is high, cap the max CPU frequency to cut heat at the source
# (capping to ~4GHz took Zappa3's Ryzen from 88°C to 65°C). Restores full boost
# once the CPU is clearly cool again. ON by default; disable/tune per rig via
# /etc/gpu_monitor.conf (CPU_FREQ_THROTTLE=0). Runs every THERMAL_CHECK_INTERVAL.
CPU_FREQ_THROTTLE="${CPU_FREQ_THROTTLE:-1}"
CPU_FREQ_HOT_TEMP=85     # °C — cap max CPU frequency at/above this
# Kept well below the temp a capped CPU runs at under load, so a sustained heavy
# workload STAYS capped instead of flapping; the cap lifts only when the CPU is
# genuinely idle-cool (workload lightened). That assumption doesn't hold for
# every workload, though — confirmed live on Zappa1 (2026-07-19): under a
# heavy dual-process load, capping to CPU_FREQ_CAP_MHZ dropped Tctl all the
# way to 60°C within a single ~60s cycle, triggering an immediate restore to
# full boost, which then climbed straight back past 85°C the very next
# cycle — a ~1-2min throttle/restore flap loop that never let the chip
# settle. CPU_FREQ_MIN_THROTTLE_SECS below is the actual fix: once
# throttled, stay throttled for at least that long regardless of a single
# cool reading, so a transient post-cap dip can't undo the cap immediately.
CPU_FREQ_COOL_TEMP=60    # °C — restore full CPU frequency at/below this
CPU_FREQ_CAP_MHZ=4500    # capped max CPU frequency (MHz) while hot
CPU_FREQ_MIN_THROTTLE_SECS="${CPU_FREQ_MIN_THROTTLE_SECS:-300}"  # min time to stay capped before a cool reading can restore full boost

# Per-GPU-model power curve (Watts) as "pattern:base[:TEMP@WATTS...]". Matched
# by substring against the GPU name from nvidia-smi (case-insensitive), first
# match wins. 'base' is the steady/normal cap. Each TEMP@WATTS step lowers the
# cap once the GPU reaches TEMP°C (steps listed low→high temp). The lowest WATTS
# in the curve is the hard floor — power never drops below it.
#   "5090:500:78@475:80@450" → 500W normally, 475W at ≥78°C, 450W at ≥80°C
#
# Base raised 2026-07-20 (500→575 on the 5090, 300→325 on the 5080): a real
# inferencing/training renter can't actually pull full board power out of a
# conservative cap the way a miner can, so the old bases were leaving
# legitimate performance on the table for the common case just to protect
# against the uncommon one — that protection now lives in
# WORKLOAD_THROTTLE_LIMITS below instead, which only engages once a workload
# actually classifies as low-value. Thermal safety steps (78@/80@) are
# unchanged — this only moves the normal-workload ceiling, not the
# overheat floor.
POWER_LIMITS=(
    "5090:575:78@475:80@450"
    "5080:325:80@250"
)
POWER_LIMIT_FALLBACK=500      # base cap if a GPU matches no rule above
POWER_LIMIT_HOT_FALLBACK=450  # floor cap if a GPU matches no rule above

# Per-GPU-INDEX power curve overrides — take precedence over the per-model
# POWER_LIMITS above. Same "base[:TEMP@WATTS...]" encoding, but keyed by the
# physical GPU index instead of model name. Use when ONE card runs hotter than
# its siblings (e.g. a lazy-fan MSI board) and you want just that card to shed
# more power when hot, without touching the others.
#   "5:500:78@450:80@400" → GPU 5 only: 500W normally, 450W at ≥78°C, 400W at ≥80°C
# RIG-SPECIFIC: the right index differs per machine, so DON'T hardcode it here —
# set it in that rig's /etc/gpu_monitor.conf (sourced at startup, overrides this).
# On Zappa2, GPU 5 is the MSI board; its conf carries the rule. Default empty so
# every other rig leaves all cards on their model curve.
#   GPU_POWER_OVERRIDE=("5:500:78@450:80@400")   # ← example, put in the conf
GPU_POWER_OVERRIDE=()

# --- Fast thermal-reactive throttle (runs every THERMAL_CHECK_INTERVAL) ---
THERMAL_HYST=3             # °C hysteresis — restore a step up only once temp is
                           # this far below the step's trigger (prevents flapping)
THERMAL_CHECK_INTERVAL=60  # seconds between thermal checks within the main cycle

# GPU_POWER_LIMIT (optional, via install.sh's power_limit arg) forces every
# GPU on this host to one value, bypassing model detection — manual escape
# hatch for one-off overrides. Leave unset for the dynamic per-model behavior.
# POWER_LIMIT_DEFAULT is only used for the human-readable startup log line.
POWER_LIMIT_DEFAULT="${GPU_POWER_LIMIT:-$POWER_LIMIT_FALLBACK}"

# --- Per-GPU fan floor (runs every THERMAL_CHECK_INTERVAL) ---------------------
# Force a MINIMUM fan speed (%) on specific GPUs, overriding a lazy VBIOS fan
# curve that lets a card sit hot while its fan loafs (classic on some MSI 5090
# boards). Keyed by physical GPU index. Empty = disabled. This is the real fix
# for a card that runs hot at full fan-headroom: power capping only trims heat
# *generation*; the fan is what removes it.
#   "5:80" → keep GPU 5's fan at >=80%
# Uses NVML through $NVML_PY (python3 -m venv /opt/nvml && /opt/nvml/bin/pip
# install nvidia-ml-py); if that's missing the monitor logs one warning and skips
# it, without failing the cycle. On exit it restores each controlled GPU to
# automatic (VBIOS) fan control. The fan-policy guard leaves these GPUs alone.
# RIG-SPECIFIC like GPU_POWER_OVERRIDE: set it in that rig's /etc/gpu_monitor.conf,
# not here. Default empty so no rig touches a fan unless its conf asks for it.
#   GPU_FAN_FLOOR=("5:80")   # ← example, put in the conf
GPU_FAN_FLOOR=()
# (GPU_FAN_DISPLAYS is no longer used: fan control moved from nvidia-settings to NVML.)

# --- Workload-based power throttle (runs every THERMAL_CHECK_INTERVAL) ---------
# Low-value rentals (hash-cracking, mining) aren't worth full power/heat, but we
# don't want to kick the renter. When a GPU compute process classifies (via
# classify_workload) into one of WORKLOAD_THROTTLE_TYPES, cap THAT GPU (and any
# other GPU running an offending workload) to its own model's throttle target —
# see WORKLOAD_THROTTLE_LIMITS below. The cap composes with the thermal curve
# (whichever is lower wins) and lifts automatically the instant the workload
# changes or the rental ends — no manual reset.
#
# Per-GPU on purpose, NOT rig-wide: this used to cap EVERY GPU whenever any one
# of them ran a miner, which silently penalized the *other* tenant on a
# multi-GPU machine — confirmed live on zappa1 (2026-07-20): GPU0's long-term
# miner kept GPU1 capped at 400W (vs. its 500W curve), so every fresh renter of
# the spare 5090 got ~20% less power than the card advertises, benchmarked
# poorly, and churned out within hours. A renter must never inherit another
# renter's throttle.
#
# Per-GPU-model throttle target (Watts) as "pattern:watts" — same substring-
# match convention as POWER_LIMITS. A card with a higher normal ceiling has
# more to give up on a low-value workload than one already closer to
# non-profitable at full power, so this is a curve, not one flat number for
# every model. Falls back to WORKLOAD_THROTTLE_WATTS for any unlisted model.
WORKLOAD_THROTTLE_LIMITS=(
    "5090:400"
    "5080:250"
)
# RIG-SPECIFIC like GPU_POWER_OVERRIDE: the whole array can be overridden per
# rig by simply re-declaring it in that rig's own /etc/gpu_monitor.conf (e.g.
# WORKLOAD_THROTTLE_LIMITS=("5090:500")) — main() sources that file once at
# startup, before this array is ever read, so the conf's assignment wins for
# that rig only. Confirmed live 2026-07-23: zappa1 raised to 500W for its
# 5090s (renters there churn in 24h-2 days regardless of throttle, so the
# extra headroom is worth more than the electricity margin) while zappa2 —
# whose long-running hashcat rental earns steadily at 400W — was deliberately
# left untouched to avoid disturbing income from an active rental.
#
# Override just the flat fallback watts (for a model not listed above) via
# WORKLOAD_THROTTLE_WATTS=0 to disable entirely, or change the type list via
# WORKLOAD_THROTTLE_TYPES below — both already support the ${VAR:-default}
# env-style override without touching this array.
WORKLOAD_THROTTLE_WATTS="${WORKLOAD_THROTTLE_WATTS:-400}"
WORKLOAD_THROTTLE_TYPES="${WORKLOAD_THROTTLE_TYPES:-cracking mining}"

# --- New-rental grace period before the throttle engages (named-match only) ---
# A brand-new rental deserves a fair first look before losing power on a
# process-name match alone — cap the SAME renter's GPU only once it's been
# continuously busy (some compute process, not idle) for this long. Measured
# via a persistent per-GPU state file (_gpu_busy_age_secs/_gpu_busy_clear_idle
# — one file per physical GPU index, created the first time that GPU is seen
# busy, removed once it's been idle for WORKLOAD_THROTTLE_IDLE_TOLERANCE_SECS
# straight), deliberately NOT the age of any one PID: confirmed live on
# Zappa2 (2026-07-20), hashcat's own process restarted mid-rental (job
# chunking/reconnect — same continuous cracking rental, new PID), which would
# silently reset a PID-age-based clock to zero every time, letting a
# persistent miner dodge the cap forever just by relaunching its own binary
# periodically. Also not the machine-level rental_start event: an
# incremental 2nd/3rd GPU renting on an already-rented multi-GPU box wouldn't
# get its own timer from that alone.
WORKLOAD_THROTTLE_GRACE_SECS="${WORKLOAD_THROTTLE_GRACE_SECS:-3600}"  # 60 min
# A single missed poll (a renter-side network blip that doesn't actually stop
# the process on the GPU, or our own nvidia-smi/pmon having one transient
# hiccup) must NOT look identical to a genuinely idle GPU — that would wipe
# out up to the full grace period's progress from one bad sample, the same
# class of bug CPU_FREQ_MIN_THROTTLE_SECS fixed for the thermal throttle
# above. A GPU only actually loses its busy-streak once it's shown no
# compute process for this many CONSECUTIVE seconds straight.
WORKLOAD_THROTTLE_IDLE_TOLERANCE_SECS="${WORKLOAD_THROTTLE_IDLE_TOLERANCE_SECS:-300}"  # 5 min
# Sticky cap: once a GPU has qualified as an offender (busy past the grace
# period), keep it capped while it stays busy, even if the largest-VRAM process
# on that GPU briefly classifies as something else. Released only by the idle
# clock (_gpu_busy_clear_idle). Set WORKLOAD_THROTTLE_STICKY=0 for the old
# per-poll behaviour. Fixes a flap seen on zappa1 2026-12-18: the cap was
# applied and cleared every 1-2 min because the top process alternated.
WORKLOAD_THROTTLE_STICKY="${WORKLOAD_THROTTLE_STICKY:-1}"

# --- Rate-confirmed bypass: don't throttle a mining/cracking rental that's
# actually paying well (runs every THERMAL_CHECK_INTERVAL) --------------------
# The blanket cap above protects against a low-value rental burning full power
# for little return, but it also silently caps hashrate on a renter who IS
# paying well — with zero visibility to them, that's a real churn risk if they
# notice degraded performance and move to an uncapped host. If this host's
# confirmed live rate (Vast's own earn_day — the same ground-truth figure the
# profit throttle uses, not the listing price) per rented GPU is at/above
# MINING_THROTTLE_RATE_STAT's value from the most recent market_snapshot for
# that GPU model (the same fee-discounted comparable-listings data
# vastai_pricing() already writes every cycle — no extra API call needed),
# skip the cap entirely and let the normal per-model curve (500W/5090,
# 300W/5080) stand. Falls through to the normal cap on any missing/unusable
# data — this only ever LIFTS the cap on confirmed good data, never guesses.
# Override per-rig in /etc/gpu_monitor.conf: MINING_THROTTLE_RATE_BYPASS=0
# disables it (always throttle, the original behavior); MINING_THROTTLE_RATE_STAT
# can be raised to "p75" for a stricter bar.
MINING_THROTTLE_RATE_BYPASS="${MINING_THROTTLE_RATE_BYPASS:-1}"
MINING_THROTTLE_RATE_STAT="${MINING_THROTTLE_RATE_STAT:-mean}"    # mean|p75|median|p25

# --- Unnamed-miner heuristic fallback (runs every THERMAL_CHECK_INTERVAL) ------
# classify_workload() only recognizes a fixed list of known miner/cracker binary
# names (e.g. we missed "matador-miner" until it was seen on Zappa1 and added).
# This is a behavioral fallback for names NOT on that list: if the running
# process classifies as "unknown" AND, for MINING_HEURISTIC_SUSTAIN_SECONDS
# straight, every GPU sample shows compute utilization >= MINING_HEURISTIC_MIN_UTIL
# with ~no NVENC/NVDEC use and no VRAM growth (miners settle into a fixed
# working set and never touch the video engines; a training/inference job
# typically doesn't hold that exact combination for that long), treat it the
# same as a named mining/cracking match — same WORKLOAD_THROTTLE_WATTS cap,
# same auto-lift on workload/rental change — plus a one-time Telegram alert
# since (unlike a named match) this is an inference, not a certainty, and
# worth a human glance. ANY disqualifying sample (util dip, encoder/decoder
# activity, VRAM growth) resets the streak — this is deliberately strict to
# keep false positives on legitimate heavy-compute rentals rare.
#
# Override per-rig in /etc/gpu_monitor.conf: MINING_HEURISTIC=0 disables it.
MINING_HEURISTIC="${MINING_HEURISTIC:-1}"
MINING_HEURISTIC_MIN_UTIL="${MINING_HEURISTIC_MIN_UTIL:-95}"     # % GPU compute utilization
MINING_HEURISTIC_MAX_ENCDEC="${MINING_HEURISTIC_MAX_ENCDEC:-2}"  # % — miners don't use NVENC/NVDEC
MINING_HEURISTIC_MAX_MEM_GROWTH_MIB="${MINING_HEURISTIC_MAX_MEM_GROWTH_MIB:-256}"  # vs. previous sample
MINING_HEURISTIC_SUSTAIN_SECONDS="${MINING_HEURISTIC_SUSTAIN_SECONDS:-1800}"  # 30 min
# Absolute per-GPU VRAM ceiling. A miner's working set is tiny and fixed -- the
# hash state, not a model. Real GPU work (LLM inference, diffusion, data
# curation) holds gigabytes. Measured live 2026-09-16:
#   zappa3 `./miner`            502 MiB   ← mining
#   zappa1 llama-server      25,360 MiB   ← inference, NOT mining
#   zappa1 ComfyUI           31,456 MiB   ← diffusion, NOT mining
#   zappa2 ray::StageWorker 2,000-10,600 MiB per worker  ← NeMo-Curator, NOT mining
# A GPU holding more than this is doing real work whatever its utilization
# looks like, so it disqualifies outright. This is the signal that separates a
# miner from sustained legitimate load -- utilization alone does not.
MINING_HEURISTIC_MAX_MEM_MIB="${MINING_HEURISTIC_MAX_MEM_MIB:-4096}"
# How many consecutive below-threshold utilization samples to tolerate before
# giving up on the streak. Real miners are not pegged at 100%: pool handoffs,
# share submission and stale-work restarts show up as brief dips. Zeroing the
# streak on the first dip means a dipping miner NEVER accumulates the window --
# confirmed on zappa3 2026-09-16, where a process literally named ./miner ran
# 90+ minutes at 550W and was never flagged because samples swung 100% -> 20%.
# A dip holds the streak instead of resetting it; the streak only grows on
# qualifying samples, so a genuinely idle GPU still can't creep to a match.
# Encoder/decoder activity, VRAM growth and the VRAM ceiling still reset
# immediately -- those are positive evidence of real work, not noise.
MINING_HEURISTIC_UTIL_DIP_TOLERANCE="${MINING_HEURISTIC_UTIL_DIP_TOLERANCE:-5}"

# --- Profitability-based power throttle (opt-in, runs every THERMAL_CHECK_INTERVAL) ---
# Ties the GPU power cap to what the CURRENT rental is actually EARNING, for
# rigs where a low-end card can lose money on electricity at full power on a
# cheap rental.
#
# Primary signal: actual earned revenue from vastai_sync_earnings() (the most
# recently COMPLETED day's total, or today's partial total extrapolated once
# enough of the day has passed) — ground truth, immune to a stale/misleading
# listing price. Falls back to the LIVE per-machine rate vastai_check() tracks
# in $VASTAI_LAST_STATE_FILE only when no earnings data exists yet (e.g. a
# rental in its first few hours), and even then only trusts a rate actually
# resolved from live /instances/ data — never the fallback listing price
# (listed_gpu_cost/min_bid_price), which is what's advertised for the NEXT
# rental, not what a fully-rented D-type background contract is earning right
# now (a fully-rented machine can't be re-priced anyway — see vastai_pricing's
# "fully rented — skipping price adjustment"). Deliberately does NOT poll the
# earnings API itself here — vastai_sync_earnings() already syncs it every
# cycle; this just reads what's already in the log.
#
# PROFIT_THROTTLE_TIERS is ascending "dailyRateThreshold:watts" pairs. The
# estimated daily rate is compared against each threshold in order; the first
# tier whose threshold the rate is BELOW wins. At/above the last threshold, no
# cap applies (full power / normal thermal curve). The cap composes with the
# thermal curve and WORKLOAD_THROTTLE_WATTS exactly like they compose with
# each other — whichever is lowest wins — and lifts automatically when the
# rental ends or the rate crosses back above a tier. No hysteresis needed:
# this is a slow-moving daily figure re-evaluated every cycle, not a noisy
# tick-to-tick signal — nothing to flap against.
#
# A manual override (the `profit-override` CLI helper) always wins over the
# computed tier, and is cleared automatically the moment the current rental
# ends — so it only ever affects the rental you set it for, never a future one
# you didn't mean it to.
#
# RIG-SPECIFIC: set in that rig's /etc/gpu_monitor.conf, not here. Default
# empty so no rig throttles on profitability unless it opts in.
#   PROFIT_THROTTLE_TIERS="5.00:250 7.00:300"   # ← example, put in the conf
#     rate <  $5.00/day → cap 250W
#     rate <  $7.00/day → cap 300W
#     rate >= $7.00/day → no cap (full power)
PROFIT_THROTTLE_TIERS="${PROFIT_THROTTLE_TIERS:-}"
PROFIT_OVERRIDE_FILE="/var/tmp/gpu_monitor_profit_override"

PRICE_INTERVAL=1800      # 30 minutes in seconds (pricing check)

# --- Telegram config ---
TELEGRAM_TOKEN=""   # real token set per-rig in /etc/gpu_monitor.conf (sourced at startup, overrides this)
TELEGRAM_CHAT_ID=""      # Auto-populated from /etc/gpu_monitor.conf

# --- Vast.ai config ---
VASTAI_API_KEY=""
VASTAI_API="https://console.vast.ai/api/v1"
VASTAI_LAST_STATE_FILE="/var/tmp/gpu_monitor_vastai_state"
# Persists the last KNOWN-GOOD (non-blank) real_instance_id per machine,
# independent of whatever this cycle's snapshot happens to show. The
# handoff-detection comparison below used to rely solely on the PREVIOUS
# cycle's real_iid reading, but Vast's /instances/ API frequently hasn't
# indexed a brand-new instance yet and returns blank for one or more
# cycles -- confirmed live 2026-08-31 on zappa1: a single Rental History
# entry spanned 14 days/334h despite dozens of real renter changes in that
# window, because the old/new pair was blank on one side often enough that
# the "old_rented==rented==True but real_iid changed" handoff check almost
# never actually fired. A blank reading no longer resets this value.
LAST_REAL_IID_STATE_DIR="/var/tmp/gpu_monitor_last_real_iid"
# Some D-type dedicated machines (confirmed zappa2, machine 143690) get
# instance_id:null from /instances/ on EVERY slot, EVERY cycle -- real_iid
# above is then permanently blank, so the handoff comparison never has
# anything to compare and silently never fires (zappa2's Rental History sat
# at 0 sessions for 7+ weeks despite real renter changes). Tracks the full
# SET of locally-running C.<id> containers per machine instead, since an
# 8-GPU box can have several concurrent renters at once -- see
# docker_running_instances() below.
DOCKER_KNOWN_IIDS_DIR="/var/tmp/gpu_monitor_docker_iids"
# vastai_check caches the /machines/ response it successfully fetches each cycle
# here; vastai_pricing reuses it instead of hitting /machines/ a second time in
# the same cycle (Vast rate-limits the repeat call, which would leave pricing
# with an empty machine list and silently do nothing).
MACHINES_CACHE_FILE="/var/tmp/gpu_monitor_machines_cache.json"
# Per-machine count of rented GPUs (from gpu_occupancy) between cycles, so we can
# detect an INCREMENTAL rental (e.g. a 2nd GPU renting on an already-rented box)
# that the machine-level rental_start never fires for. One file per machine id.
GPU_RENTED_COUNT_FILE="/var/tmp/gpu_monitor_gpu_rented_count"

# --- APC PDU power metering (optional) -----------------------------------------
# Reads live load CURRENT from an APC Metered Rack PDU over SNMP and integrates it
# into energy (kWh) + electricity cost, so the dashboard can show real power draw
# and net profit (rental revenue − power cost). The AP7811B and similar metered
# units do NOT expose power (W) or a cumulative kWh register over SNMP — only load
# current — so we compute power = amps × voltage and integrate over time here.
#
# The PDU meters the WHOLE rack (every rig plugged into it), so configure this on
# ONE rig only — the hub (Zappa1). Leave PDU_HOSTS empty on the others; the poller
# no-ops when it's unset, exactly like the Vast key. Set the real values in that
# rig's /etc/gpu_monitor.conf:
#   PDU_HOSTS="192.168.1.x"          # one or more PDU IPs, space/comma separated
#   PDU_SNMP_COMMUNITY="zappa1"      # SNMPv1 read community (NOT "public" here)
#   PDU_VOLTAGE=240                  # line voltage for the amps→watts conversion
#   PDU_ENERGY_RATE=0.25             # $/kWh blended rate for cost
#   PDU_KWH_BASELINE=0               # seed lifetime kWh already consumed before now
PDU_HOSTS="${PDU_HOSTS:-}"
PDU_SNMP_VERSION="${PDU_SNMP_VERSION:-1}"
PDU_SNMP_COMMUNITY="${PDU_SNMP_COMMUNITY:-public}"
PDU_VOLTAGE="${PDU_VOLTAGE:-240}"
PDU_ENERGY_RATE="${PDU_ENERGY_RATE:-0.25}"
PDU_KWH_BASELINE="${PDU_KWH_BASELINE:-0}"
# Phase-current COLUMN OID (PowerNet-MIB rPDULoadStatusLoad). We snmpwalk the whole
# column and SUM every row, so single- and 3-phase PDUs both work. Value is in
# TENTHS of an amp (183 → 18.3 A).
PDU_CURRENT_OID="${PDU_CURRENT_OID:-.1.3.6.1.4.1.318.1.1.26.6.3.1.5}"
PDU_POLL_INTERVAL=300    # seconds between PDU samples (aligned with the 5-min snapshot)
PDU_STATE_FILE="/var/tmp/gpu_monitor_pdu_energy"   # "cumulative_kwh last_epoch"
PDU_SNMP_WARNED_FILE="/var/tmp/gpu_monitor_pdu_snmp_warned"

# --- Cross-rig heartbeat (optional) --------------------------------------------
# Confirmed live 2026-09-01 on zappa2: the host hit a fatal PCI SERR (BMC SEL:
# "Critical Interrupt #0x80 | PCI SERR | Asserted") and halted instantly --
# no panic, no shutdown sequence, nothing left for THIS host's own monitor or
# Telegram alerts to send, because gpu_monitor.sh died in the same instant as
# the kernel. A host can never reliably alert on its own death; only another
# host watching it from outside can. Each rig curls its peers' dashboards
# (already running on every rig for the combined view) and alerts via
# Telegram if one goes unreachable for HEARTBEAT_MISS_THRESHOLD consecutive
# checks, then alerts again on recovery. Requires no new service -- reuses
# the existing gpu-dashboard HTTP server every rig already runs.
#
# Set on EVERY rig, pointing at its OWN peers (not itself) in
# /etc/gpu_monitor.conf, e.g. on zappa2:
#   PEER_HEARTBEAT_URLS="http://192.168.1.171:8080,http://192.168.1.211:8082"
#   PEER_HEARTBEAT_NAMES="zappa1,zappa3"
PEER_HEARTBEAT_URLS="${PEER_HEARTBEAT_URLS:-}"
PEER_HEARTBEAT_NAMES="${PEER_HEARTBEAT_NAMES:-}"
HEARTBEAT_MISS_THRESHOLD="${HEARTBEAT_MISS_THRESHOLD:-3}"
HEARTBEAT_TIMEOUT="${HEARTBEAT_TIMEOUT:-8}"
HEARTBEAT_STATE_DIR="/var/tmp/gpu_monitor_heartbeat"

# --- Pricing rules ---
# Format: "GPU_NAME_SUBSTRING:MIN_PRICE_CENTS"  (price in cents/hr)
# RIG-SPECIFIC like GPU_POWER_OVERRIDE/WORKLOAD_THROTTLE_LIMITS: the whole
# array can be overridden per rig by simply re-declaring it in that rig's own
# /etc/gpu_monitor.conf (e.g. PRICE_FLOORS=("5090:35")) — main() sources that
# file once at startup, before this array is ever read, so the conf's
# assignment wins for that rig only.
PRICE_FLOORS=(
    "5090:30"
    "5080:18"
    "4090:20"
    "4080:15"
    "3090:10"
    "3080:8"
)
# Symmetric small steps toward the (fee-adjusted) market median: move 1-2¢ per
# cycle in whichever direction closes the gap, so price tracks the market without
# lurching.
PRICE_ADJUST_UP_MIN=1    # cents to RAISE per cycle when below target (min)
PRICE_ADJUST_UP_MAX=2    # cents to RAISE per cycle when below target (max)
PRICE_ADJUST_DOWN_MIN=1  # cents to LOWER per cycle when above target (min)
PRICE_ADJUST_DOWN_MAX=2  # cents to LOWER per cycle when above target (max)
MAX_RENTAL_DAYS=14   # max rental/listing duration set on every pricing update (2 weeks)
# Longer listing window, used only while the machine has earned it: reliability2
# at or above LONG_RENTAL_MIN_RELIABILITY and the new ask at or above
# LONG_RENTAL_MIN_PRICE. Otherwise MAX_RENTAL_DAYS applies. 0 = off. Most RTX
# 5090 listings run longer than 2 weeks (2026-11-03: p25 13.5d, median 37d,
# p75 86d), but committing a month at a cheap price or right after an outage
# isn't worth it. Set per rig in /etc/gpu_monitor.conf, e.g. LONG_RENTAL_DAYS=30.
LONG_RENTAL_DAYS="${LONG_RENTAL_DAYS:-0}"
LONG_RENTAL_MIN_RELIABILITY="${LONG_RENTAL_MIN_RELIABILITY:-0.90}"
LONG_RENTAL_MIN_PRICE="${LONG_RENTAL_MIN_PRICE:-0.50}"
# Interruptible ("idle instance") min bid, in cents BELOW the on-demand listing
# price. Empty = old behaviour (min bid = the PRICE_FLOORS floor). Either way the
# min bid never drops under the floor. e.g. 5 → listed $0.67 gives min bid $0.62.
MIN_BID_BELOW_LISTED_CENTS=""
MIN_CHUNK_GPUS=1     # min number of GPUs Vast will bundle into a single rental --
                     # NOT a duration in days, despite this codebase's earlier name
                     # for it (MIN_CHUNK_DAYS). Confirmed live 2026-08-06: setting
                     # it to 3 on zappa3 (a 1-GPU machine) silently blocked all
                     # rentals there until reverted to 1 -- exactly what an
                     # impossible "must rent >=3 GPUs on a 1-GPU box" constraint
                     # would do. RIG-SPECIFIC: override in that rig's
                     # /etc/gpu_monitor.conf, but NEVER set it above that rig's own
                     # GPU count.

# Best-effort "no later than" date for the CURRENT listing window (now +
# MAX_RENTAL_DAYS), used to show a contract-end estimate on the dashboard.
# This is Vast's max LISTING duration, not a confirmed real contract end date
# (Vast doesn't expose the renter's actual commitment to the host API) — it's
# an upper bound, and a D-type/bid rental can end earlier whenever the renter
# releases it. Shared by the rental_start writers and the pricing loop so
# there's one date-math implementation, not three.
estimated_expire_date() {
    date -d "+${MAX_RENTAL_DAYS} days" '+%Y-%m-%d' 2>/dev/null \
        || date -v "+${MAX_RENTAL_DAYS}d" '+%Y-%m-%d' 2>/dev/null \
        || echo "in ${MAX_RENTAL_DAYS} days"
}

# Converts a Unix epoch (int or float string) to YYYY-MM-DD (UTC). Used for
# /machines/'s own end_date field — Vast's REAL contract-end timestamp
# (confirmed 2026-07-18, machine 143953: end_date matched the account
# console's "Contract end" exactly) — preferred over estimated_expire_date()'s
# guess whenever present. Echoes nothing and returns non-zero on bad input.
epoch_to_date() {
    local epoch="$1" epoch_int
    [[ "$epoch" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
    epoch_int=$(printf '%.0f' "$epoch" 2>/dev/null) || return 1
    date -u -d "@${epoch_int}" '+%Y-%m-%d' 2>/dev/null \
        || date -u -r "$epoch_int" '+%Y-%m-%d' 2>/dev/null
}

# Vast.ai's platform fee sits between the host's price and what renters see --
# every stat vastai_market_stats() pulls (p25/median/p75/mean) is the
# customer-facing/listed price, not the host's actual take. Vast's renter-side
# fee is ~15%, but this is set as a wider 35% margin (not just the raw fee)
# so the comparable listings we target already account for that fee plus a
# competitiveness cushion, rather than sitting right at the edge of what a
# post-fee price implies. RIG-SPECIFIC: override in that rig's
# /etc/gpu_monitor.conf like every other tunable here.
MARKET_PRICE_DISCOUNT="${MARKET_PRICE_DISCOUNT:-0.65}"

# Which market-stat vastai_pricing() targets: "mean" (default), "p75",
# "median", or "p25". mean sits above median in a right-skewed market (a few
# premium listings pull it up), so targeting it converges to a modestly
# higher steady-state price than median did — the entry point (see
# START_PRICE_DISCOUNT below) is what keeps a freshly-listed or freshly-idle
# machine competitive despite that higher ceiling. Override per rig in
# /etc/gpu_monitor.conf. Falls back to "median" if unset/unknown.
PRICE_TARGET_STAT="${PRICE_TARGET_STAT:-mean}"

# A never-priced machine (just listed) or one that just crossed
# IDLE_LISTING_THRESHOLD unrented gets anchored to (fee-adjusted median) x
# (1 - START_PRICE_DISCOUNT) — a deliberately low, attractive opening price,
# lower than the PRICE_TARGET_STAT (mean) it'll climb toward — rather than
# jumping straight to the target or the hard floor. From the next pricing
# cycle on, it's indistinguishable from any other below-target machine and
# climbs back toward PRICE_TARGET_STAT via the normal 1-2¢ random step (see
# vastai_pricing()) — so the net effect is "start ~20% under median, then
# slowly walk up toward mean," not a permanent discount. Falls back to the
# hard floor if market median isn't available yet.
START_PRICE_DISCOUNT="${START_PRICE_DISCOUNT:-0.20}"

# How long a listing (or a partially-rented machine's free GPU slot) can sit
# UNRENTED before pricing re-anchors to the START_PRICE_DISCOUNT entry point
# (once) instead of continuing to sit wherever it was — an empty listing
# means the price is already too rich for now, so the re-anchor cuts it back
# to the same attractive opening price a fresh listing gets, then lets it
# climb back toward PRICE_TARGET_STAT the normal way. Resets (both the timer
# and the "already re-anchored this vacancy" flag) the moment the slot gets
# rented again.
IDLE_LISTING_THRESHOLD="${IDLE_LISTING_THRESHOLD:-7200}"  # 2 hours
VACANCY_STATE_DIR="/var/tmp/gpu_monitor_vacancy"

# Timed step-down on vacancy: once a slot has sat UNRENTED and below target
# for at least STEPDOWN_DELAY_SECS (default 3000s = 50min — between the
# 45-60min a human would wait before manually nudging price down), pricing
# starts nudging the ask DOWN a small step every cycle instead of holding
# flat indefinitely (the "below target but vacant — holding" branch below),
# same automated instinct as hand-dropping a stale listing but gradual —
# a small step per cycle toward the hard floor, never a lump jump straight
# to it. Composes with IDLE_LISTING_THRESHOLD's own (much longer, one-time)
# re-anchor: that re-anchor sets a fresh starting point when it fires, and
# this step-down just keeps nudging down from wherever cur_bid sits if the
# slot is still vacant past STEPDOWN_DELAY_SECS afterward too. Never goes
# below the per-GPU-model floor (get_price_floor) — settles there and holds.
STEPDOWN_DELAY_SECS="${STEPDOWN_DELAY_SECS:-3000}"  # ~50 min
STEPDOWN_CENTS_MIN=1
STEPDOWN_CENTS_MAX=2

# Continuous vacancy-decay pricing — an alternative to the
# START_PRICE_DISCOUNT/IDLE_LISTING_THRESHOLD/STEPDOWN_* machinery above,
# opt-in per rig (off by default; every other rig keeps its current,
# already-working behavior untouched). Set DECAY_PRICING=1 in
# /etc/gpu_monitor.conf to try it on a specific rig.
#
# Confirmed live on zappa1 (a 1-free-GPU, low-occupancy rig): the old model
# parks price at target(mean) for the whole vacancy and holds it there for
# hours regardless of how long nothing sells, only dropping via a much
# slower, coarser 1-2c/cycle stepdown. This replaces that — for a machine
# that's WHOLLY free (every GPU, not a partial rental — see the trigger
# condition where this is used) — with a straight linear decay from target
# down to the floor:
#   t     = clamp((vacancy_hours - DECAY_GRACE_HOURS) / DECAY_HOURS, 0, 1)
#   price = max(floor, target - (target - floor) * t)
# i.e. holds near target for DECAY_GRACE_HOURS (still fishing for a
# premium buyer), then walks linearly down to the floor over the next
# DECAY_HOURS. Monotonic while vacant: DECAY_STATE_DIR remembers the last
# decayed price and this mode never raises it again mid-vacancy even if a
# fresh market pull would otherwise justify a higher number — only an
# actual rental (which clears the state file above) resets it back to
# target. FULLY rented machines are unaffected either way — that's the
# separate ratchet-up-only logic. Partial rentals are ALSO unaffected —
# also confirmed live 2026-07-29: three fresh instances launched on zappa1
# in the $0.38-0.44 band while one GPU sat free, direct evidence that
# demand exists well above the floor and that aggressively decaying a
# partially-occupied listing toward floor would give away margin the
# market had already shown it would pay. Retuned again 2026-07-30 (was
# 4h/20h = 24h total, briefly, after the recon-fleet false-vacancy finding):
# now that the vacant target itself is median-anchored instead of mean-
# anchored (see VACANT_TARGET_BLEND below), the price no longer has as far
# to fall in the first place, so the earlier 24h-to-floor was overcorrecting
# for a problem the new target model already mostly fixes. 1h grace + 7h
# decay (8h total) reacts materially faster while still not dumping straight
# to floor on a single bad sample.
DECAY_PRICING="${DECAY_PRICING:-0}"
DECAY_GRACE_HOURS="${DECAY_GRACE_HOURS:-1.0}"
DECAY_HOURS="${DECAY_HOURS:-7.0}"
DECAY_STATE_DIR="/var/tmp/gpu_monitor_decay"

# ─────────────────────────────────────────────
# Target-price model (2026-07-30 redesign)
# ─────────────────────────────────────────────
# Replaces "always target PRICE_TARGET_STAT" with three distinct regimes,
# since a flat mean-target pushed the ask above where rentals actually
# happened (logs showed rentals landing near median $0.36-0.41 while mean
# sat at $0.44-0.49) and reset straight back to mean the instant a rental
# ended, discarding evidence of what price had just worked:
#   - FULLY rented:  target = min(smoothed_mean, smoothed_p75) -- chase the
#     upper band since occupancy proves the ask isn't scaring anyone off,
#     but don't blindly chase p75 past what the average buyer pays.
#   - PARTIALLY rented: target = max(smoothed_median, last_success_price) --
#     hold near whatever price is already demonstrated to work.
#   - FULLY vacant: target = smoothed_median + VACANT_TARGET_BLEND *
#     (smoothed_mean - smoothed_median), floored at 98% of
#     last_success_price so ending a rental doesn't reset the ask all the
#     way back to mean -- the next vacancy starts near where the last one
#     actually got rented, not the market ceiling.
# smoothed_median/mean are an EWMA (MARKET_SMOOTH_ALPHA weight on the new
# sample) of vastai_market_stats()'s per-cycle pull -- raw samples swung
# $0.04-0.07 cycle to cycle live on 2026-07-30, which would otherwise feed
# noise straight into the target.
VACANT_TARGET_BLEND="${VACANT_TARGET_BLEND:-0.10}"
MARKET_SMOOTH_ALPHA="${MARKET_SMOOTH_ALPHA:-0.30}"
MARKET_SMOOTH_STATE_DIR="/var/tmp/gpu_monitor_market_smooth"
LAST_SUCCESS_STATE_DIR="/var/tmp/gpu_monitor_last_success"

# Whether a fully-rented machine's LISTED re-list ask is allowed to climb
# toward target (default 1, existing behavior). Set to 0 per-rig in
# /etc/gpu_monitor.conf for an occupancy-first strategy (e.g. a newer host
# still building utilization/reliability, where the priority is filling the
# NEXT rental rather than maximizing the re-list ask): being full never
# raises the price mid-contract either way (Vast fixes on-demand terms at
# creation), so with this off, occupancy alone no longer nudges the re-list
# ask upward -- only genuine below-median vacancy-driven demand does.
RATCHET_UP_WHILE_FULL="${RATCHET_UP_WHILE_FULL:-1}"

# How long a machine must have been CONTINUOUSLY fully rented before the
# up-ratchet-while-full branch (RATCHET_UP_WHILE_FULL=1) is allowed to raise
# the re-list ask. Confirmed live 2026-08-23 on zappa1: a 2-GPU machine hit
# 2/2 for ~10 minutes on a short-lived InvokeAI renter, the ratchet raised
# $0.32->$0.34 within one cycle, and the InvokeAI slot was destroyed minutes
# later -- leaving the re-list ask higher for a market that had only proven
# it could fill a 10-minute serverless job, not sustained demand at the
# higher price. Default 1800s (30min) requires the full-occupancy signal to
# actually mean something before chasing it upward.
RATCHET_FULL_MIN_SECS="${RATCHET_FULL_MIN_SECS:-1800}"

# Cap on how far last_success (the last price that actually landed a rental)
# is allowed to sit above the CURRENT smoothed mean before it's treated as
# stale and clamped back down. Without this, a rental that happened to land
# during a brief market spike anchors last_success there permanently -- see
# the setup comment where last_success is capped, below.
LAST_SUCCESS_MAX_MULT="${LAST_SUCCESS_MAX_MULT:-1.3}"

# Cap on how far smoothed_mean/smoothed_p75 are allowed to sit above
# smoothed_median before being treated as outlier-polluted and clamped back
# down. Vast's market-stats endpoint has no outlier filtering, so a handful
# of misconfigured/premium listings (seen live 2026-09-11 on zappa1: p75
# spiked to $42.67 and mean to $16.28 while median stayed at $0.43-0.75) can
# drag mean/p75 to 10-50x median in one poll. Since the fully_rented ratchet
# target is min(mean,p75), that outlier pollution feeds straight into the
# ask even though the "capped at p75" design (see fully_rented branch below)
# assumed mean/p75 diverging, not both spiking together. Median has no such
# failure mode observed so far, so it's the trusted anchor here.
MARKET_STAT_MAX_MULT="${MARKET_STAT_MAX_MULT:-2.0}"

# Whether a machine that's occupancy-confirmed FULLY VACANT (free_count ==
# num_gpus, regardless of what Vast's own possibly-stale $rented flag says)
# is allowed to ratchet its price up toward target (default 1, existing
# behavior). Set to 0 per-rig for an occupancy-first strategy: a below-
# target price while genuinely empty should hold (or keep decaying, if
# DECAY_PRICING=1) rather than climb back toward target just because
# $rented hadn't caught up yet. Confirmed live 2026-07-31 (zappa1): a
# gpu-monitor restart left $rented stale "True" for one cycle after
# gpu_occupancy already read "x x", so a manually-set $0.376 got ratcheted
# straight back up to the $0.423 target with no renter in sight.
RATCHET_UP_WHILE_VACANT="${RATCHET_UP_WHILE_VACANT:-1}"

# Whether a PARTIALLY rented machine (some GPUs occupied, at least one still
# free -- distinct from fully_rented and fully_vacant, and NOT covered by
# either flag above) is allowed to ratchet its re-list ask up toward target
# (default 1, existing behavior). Set to 0 per-rig for an occupancy-first
# strategy: confirmed live 2026-08-06 (zappa1, 2-GPU machine): a 1-GPU
# rental landed at $0.27-0.30, and while that single GPU stayed occupied the
# re-list ask (for the OTHER, still-free GPU) climbed $0.27 -> $0.30 -> $0.35
# over the next hour purely from the generic below-target ratchet, unrelated
# to RATCHET_UP_WHILE_FULL (which only gates the fully-rented branch) or
# RATCHET_UP_WHILE_VACANT (which only gates the fully-vacant branch). With
# this off, a partially-rented machine holds its ask flat instead, same
# reasoning as the full/vacant flags: the current contract's price is
# already locked in regardless, so this only affects whether the NEXT
# tenant (for the free GPU) sees a rising or flat ask.
RATCHET_UP_WHILE_PARTIAL="${RATCHET_UP_WHILE_PARTIAL:-1}"

# When Vast's own reliability2 score for a machine is below this threshold,
# the price ratchet-up step (PRICE_ADJUST_UP_MIN..MAX cents/cycle) is slowed
# by RELIABILITY_SLOW_RATCHET_DIVISOR instead of applied at full speed.
# Rationale: reliability2 < ~0.9 already suppresses the listing's marketplace
# ranking/visibility (confirmed live, zappa1: reboot churn from a GPU swap +
# Xid 79 faults dropped reliability2 from 0.97 to 0.72 across a single week),
# so climbing the price back toward target WHILE reliability is depressed
# compounds the problem — a renter is already less likely to see the listing,
# and a higher price makes it less attractive on top of that, extending the
# time needed to rebuild enough rental history to recover the score. Slowing
# (not stopping) the ratchet keeps some upward pressure for when reliability
# does recover, without actively fighting the recovery in the meantime.
# reliability2 is only available when Vast returns it in the machines
# payload; if missing for a cycle, ratchet speed is left at normal (no
# false-positive throttling from a transient field-absence).
RELIABILITY_RATCHET_THRESHOLD="${RELIABILITY_RATCHET_THRESHOLD:-0.90}"
RELIABILITY_SLOW_RATCHET_DIVISOR="${RELIABILITY_SLOW_RATCHET_DIVISOR:-3}"

# Micro-rentals (5-10 min jobs that launch, run briefly, and vanish -- e.g.
# Promera/Goubli/LatentSync/MusicVideo-style short AI jobs, confirmed live
# 2026-07-30) were wiping out hours of accumulated vacancy the instant
# free_count touched 0, so the very next vacant cycle looked like a FRESH
# vacancy and pricing jumped straight back toward the market mean -- even
# though realistically the machine still has weak demand, not none. If the
# occupied gap is shorter than this window, the vacancy clock is paused and
# resumed (not reset) once it goes vacant again; only an occupied stretch
# at least this long counts as a real/meaningful rental and clears it for
# real. 15 min (lowered from 30 min 2026-07-30): a sub-15min rental is
# treated as noise, not real demand, so it should still count toward
# decay/vacancy instead of pausing it -- anything 15min+ is long enough to
# count as a genuine rental and resets the clock.
VACANCY_RESUME_WINDOW_SECS="${VACANCY_RESUME_WINDOW_SECS:-900}"

# --- GPU count watchdog ---
# 0 = auto-detect from first successful nvidia-smi run; set to e.g. 8 to override
EXPECTED_GPU_COUNT=0

# --- Kaalia log fault monitor ---
KAALIA_LOG="/var/lib/vastai_kaalia/kaalia.log"
KAALIA_POS_FILE="/var/tmp/gpu_monitor_kaalia_pos"
# GPU-hardware fault keywords (triggers 🚨 Telegram alert)
# Use \b word boundaries so "default" does not match "fault"
KAALIA_FAULT_PAT='Xid|xid|\bECC\b|\becc\b|[Tt]hermal|[Tt]hrottl|\bNVML\b|\bnvml\b|\b[Ff]ault\b'
# Verification success keywords (triggers ✅ Telegram alert)
# Require unambiguous past-tense or explicit result words — NOT function names like VerifySendMachInfo
KAALIA_VERIFY_PAT='\bverified\b|\bVerified\b|[Vv]erification.*(pass|success|succeed)|[Pp]assed.*verif|machine.*\bverified\b|\b[Ss]ucceeded\b|self.test.*pass|benchmark.*pass|test.*(pass|succeed)'
# Broader watch patterns (pre-filter before fault/verify check)
KAALIA_WATCH_PAT='[Ee]rror|[Ee]xception|[Tt]raceback|[Xx]id|[Ff]ault|ECC|ecc|[Tt]hrottl|[Tt]hermal|[Dd]egrad|[Oo]ffline|[Dd]enied|[Rr]efused|[Ff]ail|[Cc]rash|[Tt]imeout|[Uu]nreachable|NVML|nvml|\bverified\b|[Vv]erification.*(pass|success)|[Ss]ucceeded|self.test.*pass|benchmark.*pass'
# Known-benign noise to suppress
KAALIA_SUPPRESS_PAT='pci_and_minor_no_info|protected_instances|already Enabled for GPU|assign_conts|assign_and_update_used_gpus|diff_conts|ContainerStats2|nvidia_smi_f|nvidia_smi_nvlink_f|send_nvidia_smi_f|streaming output|apt-select-out|_template_id|SubprocessUnsafe cexec_|docker cp |chmod u=rwX|push_ssh_forwarder|read_state:.*unknown|cexec_: docker |status: created|returned exit code 1'

# Vast.ai self-test / verification activity monitoring.
# Self-test verdicts (PASSED/FAILED) are written to self_test.log, NOT kaalia.log;
# kaalia.log only shows the test container being created (cmd::Create ... self-test).
SELFTEST_LOG="/var/lib/vastai_kaalia/self_test.log"
SELFTEST_POS_FILE="/var/tmp/gpu_monitor_selftest_pos"
# Last self-test instance ID we alerted on (Create lines repeat dozens of times per instance)
SELFTEST_LAST_INSTANCE_FILE="/var/tmp/gpu_monitor_selftest_last_instance"

# --- Listing ancillary prices (applied on every price update) ---
PRICE_INET_UP=0.0035   # $/GB upload   ($3.50/TB)
PRICE_INET_DOWN=0.0035 # $/GB download ($3.50/TB)
PRICE_DISK=0.39        # $/GB/month storage

# ─────────────────────────────────────────────
# Logging + structured JSON events
# ─────────────────────────────────────────────
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG_FILE"
}

# Append a JSON event to the JSONL data file for the dashboard
write_event() {
    local type="$1"
    local payload="$2"
    python3 - <<PYEOF 2>/dev/null || true
import json, datetime, socket, os
event = {
    "ts":   datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ"),
    "type": "$type",
    "host": socket.gethostname(),
}
event.update(json.loads(r"""$payload"""))
with open("$JSONL_FILE", "a") as f:
    f.write(json.dumps(event) + "\n")
PYEOF
}

# ─────────────────────────────────────────────
# Telegram
# ─────────────────────────────────────────────
tg_send() {
    local msg="$1"
    if [[ -z "$TELEGRAM_CHAT_ID" || -z "$TELEGRAM_TOKEN" ]]; then
        log "TELEGRAM: not configured, skipping"
        return
    fi
    curl -sf -X POST "https://api.telegram.org/bot${TELEGRAM_TOKEN}/sendMessage" \
        -d chat_id="$TELEGRAM_CHAT_ID" \
        -d parse_mode="HTML" \
        -d text="$msg" >> "$LOG_FILE" 2>&1 \
        && log "TELEGRAM: sent OK" \
        || log "TELEGRAM ERROR: failed to send"
}


# ─────────────────────────────────────────────
# Cross-rig heartbeat (no-op unless PEER_HEARTBEAT_URLS is set)
# ─────────────────────────────────────────────
check_peer_heartbeats() {
    [[ -z "$PEER_HEARTBEAT_URLS" ]] && return
    mkdir -p "$HEARTBEAT_STATE_DIR" 2>/dev/null || true

    local urls names url name i=0
    IFS=',' read -ra urls <<< "$PEER_HEARTBEAT_URLS"
    IFS=',' read -ra names <<< "$PEER_HEARTBEAT_NAMES"

    for url in "${urls[@]}"; do
        url="${url// /}"
        [[ -z "$url" ]] && { i=$((i+1)); continue; }
        name="${names[$i]:-$url}"
        name="${name// /}"
        i=$((i+1))

        local miss_file="$HEARTBEAT_STATE_DIR/${name}_misses"
        local alerted_file="$HEARTBEAT_STATE_DIR/${name}_alerted"
        local misses=0
        [[ -f "$miss_file" ]] && misses=$(cat "$miss_file" 2>/dev/null || echo 0)

        if curl -sf --max-time "$HEARTBEAT_TIMEOUT" -o /dev/null "${url}/api/data" 2>/dev/null; then
            if [[ -f "$alerted_file" ]]; then
                log "HEARTBEAT: $name ($url) is back up"
                tg_send "✅ <b>$name is back online</b> — $(hostname) can reach it again"
                rm -f "$alerted_file" 2>/dev/null || true
            fi
            [[ "$misses" != "0" ]] && echo 0 > "$miss_file" 2>/dev/null || true
        else
            misses=$((misses + 1))
            echo "$misses" > "$miss_file" 2>/dev/null || true
            log "HEARTBEAT: $name ($url) unreachable (miss $misses/${HEARTBEAT_MISS_THRESHOLD})"
            if (( misses >= HEARTBEAT_MISS_THRESHOLD )) && [[ ! -f "$alerted_file" ]]; then
                log "HEARTBEAT: $name ($url) considered DOWN after $misses consecutive misses"
                tg_send "🔴 <b>$name appears DOWN</b> — $(hostname) hasn't been able to reach its dashboard for $misses checks in a row. Check the host directly (it may be unresponsive, not just its network)."
                touch "$alerted_file" 2>/dev/null || true
            fi
        fi
    done
}

tg_load_chat_id() {
    [[ -f "/etc/gpu_monitor.conf" ]] && source "/etc/gpu_monitor.conf"
}

# ─────────────────────────────────────────────
# GPU power management
# ─────────────────────────────────────────────
enable_persistence_mode() {
    log "Enabling nvidia-smi persistence mode..."
    nvidia-smi --persistence-mode=1 >> "$LOG_FILE" 2>&1 || \
        log "WARNING: Could not enable persistence mode"
}


# Echoes the matching "base[:TEMP@WATTS...]" rule body for a GPU (the part after
# the pattern), or empty if none matched. A per-index override (GPU_POWER_OVERRIDE)
# wins over the per-model POWER_LIMITS when the optional gpu index is supplied.
_power_rule_for_gpu() {
    local gpu_name="${1^^}" gpu_idx="${2:-}" rule pattern
    if [[ -n "$gpu_idx" ]]; then
        for rule in "${GPU_POWER_OVERRIDE[@]}"; do
            [[ -z "$rule" ]] && continue
            pattern="${rule%%:*}"
            [[ "$pattern" == "$gpu_idx" ]] && { echo "${rule#*:}"; return; }
        done
    fi
    for rule in "${POWER_LIMITS[@]}"; do
        pattern="${rule%%:*}"
        [[ "$gpu_name" == *"${pattern^^}"* ]] && { echo "${rule#*:}"; return; }
    done
    echo ""
}
# Steady/base cap (watts) for a GPU name (optional index applies any override).
get_power_limit_for_gpu() {
    local body; body=$(_power_rule_for_gpu "$1" "${2:-}")
    [[ -z "$body" ]] && { echo "$POWER_LIMIT_FALLBACK"; return; }
    echo "${body%%:*}"
}
# Mining/cracking throttle target (watts) for a GPU name — see
# WORKLOAD_THROTTLE_LIMITS. Falls back to WORKLOAD_THROTTLE_WATTS for any
# model not listed.
get_workload_throttle_watts_for_gpu() {
    local gpu_name="${1^^}" rule pattern
    for rule in "${WORKLOAD_THROTTLE_LIMITS[@]}"; do
        [[ -z "$rule" ]] && continue
        pattern="${rule%%:*}"
        [[ "$gpu_name" == *"${pattern^^}"* ]] && { echo "${rule#*:}"; return; }
    done
    echo "$WORKLOAD_THROTTLE_WATTS"
}
# Hard-minimum cap (watts) — the lowest WATTS in the curve; power never goes below.
get_hot_power_limit_for_gpu() {
    local body; body=$(_power_rule_for_gpu "$1" "${2:-}")
    [[ -z "$body" ]] && { echo "$POWER_LIMIT_HOT_FALLBACK"; return; }
    local base="${body%%:*}" steps="${body#*:}" lowest step w
    lowest="$base"
    if [[ "$steps" != "$body" ]]; then
        for step in ${steps//:/ }; do w="${step#*@}"; (( w < lowest )) && lowest="$w"; done
    fi
    echo "$lowest"
}
# Target cap (watts) for a GPU given its current temp + current limit, walking
# the per-model curve with THERMAL_HYST hysteresis: drop a step immediately when
# its trigger temp is reached; restore a step up only once temp is THERMAL_HYST
# below that step's trigger.
thermal_target_power() {
    local gpu_name="$1" temp="$2" current="$3" gpu_idx="${4:-}"
    local body; body=$(_power_rule_for_gpu "$gpu_name" "$gpu_idx")
    [[ -z "$body" ]] && { echo "$POWER_LIMIT_FALLBACK"; return; }
    local base="${body%%:*}" steps="${body#*:}" step t w
    local natural="$base" natural_h="$base"   # natural = by temp; _h = temp+hyst
    if [[ "$steps" != "$body" ]]; then
        for step in ${steps//:/ }; do
            t="${step%@*}"; w="${step#*@}"
            (( temp >= t ))               && natural="$w"
            (( temp + THERMAL_HYST >= t )) && natural_h="$w"
        done
    fi
    # Drop (or hold) immediately; only raise when even temp+hyst clears the step.
    if (( natural <= current )); then echo "$natural"; else echo "$natural_h"; fi
}

# Clamp a requested power limit into the card's allowed [min,max] range.
# The driver rejects anything outside it (an RTX 5090 refuses < 400 W) and the
# failed set leaves the card at its previous, often higher, limit -- e.g. a
# 350 W mining throttle silently left zappa1's miner at 525 W (2026-10-19).
clamp_power_limit() {
    local idx="$1" watts="$2" quiet="${3:-}" lo hi
    IFS=', ' read -r lo hi < <(nvidia-smi -i "$idx" --query-gpu=power.min_limit,power.max_limit --format=csv,noheader,nounits 2>/dev/null)
    lo=$(printf "%.0f" "${lo:-0}" 2>/dev/null || echo 0)
    hi=$(printf "%.0f" "${hi:-0}" 2>/dev/null || echo 0)
    if (( lo > 0 && watts < lo )); then
        [[ -z "$quiet" ]] && log "  GPU $idx: ${watts}W is below this card's minimum ${lo}W -- using ${lo}W"
        watts="$lo"
    elif (( hi > 0 && watts > hi )); then
        [[ -z "$quiet" ]] && log "  GPU $idx: ${watts}W is above this card's maximum ${hi}W -- using ${hi}W"
        watts="$hi"
    fi
    echo "$watts"
}

set_power_limits() {
    if [[ -n "$GPU_POWER_LIMIT" ]]; then
        log "Setting all GPUs to ${GPU_POWER_LIMIT}W (manual override via GPU_POWER_LIMIT)..."
        local gpu_count
        gpu_count=$(nvidia-smi --query-gpu=index --format=csv,noheader,nounits | wc -l)
        for (( i=0; i<gpu_count; i++ )); do
            local ow; ow=$(clamp_power_limit "$i" "$GPU_POWER_LIMIT")
            if nvidia-smi -i "$i" --power-limit="$ow" >> "$LOG_FILE" 2>&1; then
                log "  GPU $i → ${ow}W OK (override)"
            else
                log "  GPU $i power limit ERROR"
            fi
        done
        return
    fi

    log "Setting power limits per GPU model..."
    while IFS=',' read -r idx name; do
        idx=$(echo "$idx" | xargs); name=$(echo "$name" | xargs)
        local watts; watts=$(get_power_limit_for_gpu "$name" "$idx")
        watts=$(clamp_power_limit "$idx" "$watts")
        if nvidia-smi -i "$idx" --power-limit="$watts" >> "$LOG_FILE" 2>&1; then
            log "  GPU $idx ($name) → ${watts}W OK"
        else
            log "  GPU $idx power limit ERROR"
        fi
    done < <(nvidia-smi --query-gpu=index,name --format=csv,noheader)
}

# True (0) if a GPU compute process currently running classifies into the
# WORKLOAD_THROTTLE_TYPES set. Reuses build_gpu_proc_map (with its container-
# namespace pmon fallback) and classify_workload (substring match, so a process
# name like "./hashcat.bin" classifies 'cracking' exactly like an image would).
_WORKLOAD_THROTTLE_STATE=0   # edge-tracking so we log the transition, not every tick
_MINING_RATE_BYPASS_STATE=0  # edge-tracking for the "mining detected but rate confirmed high" case
_PROFIT_THROTTLE_LAST_TIER=""   # edge-tracking for the profit throttle below (empty = not capping)
# Space-separated GPU indexes whose CURRENT workload triggered the throttle —
# repopulated by workload_throttle_active()/mining_heuristic_active() every
# detection pass, consumed by thermal_adjust()'s per-GPU loop so the cap lands
# only on the GPUs actually running the offending workload (see the
# WORKLOAD_THROTTLE_WATTS comment block for why this must not be rig-wide).
_WORKLOAD_OFFENDER_GPUS=""
_is_workload_offender() {
    local needle="$1" gi
    for gi in $_WORKLOAD_OFFENDER_GPUS; do
        [[ "$gi" == "$needle" ]] && return 0
    done
    return 1
}
# True (0) if this GPU already qualified as an offender: its busy streak has run
# past the grace period. Read-only; does not create or touch the state file.
_gpu_was_offender() {
    local f="/var/tmp/gpu_monitor_gpu_busy_since_${1}" since
    [[ -f "$f" ]] || return 1
    since=$(cat "$f" 2>/dev/null)
    [[ "$since" =~ ^[0-9]+$ ]] || return 1
    (( $(date +%s) - since >= WORKLOAD_THROTTLE_GRACE_SECS ))
}
workload_throttle_active() {
    _WORKLOAD_OFFENDER_GPUS=""
    [[ "$WORKLOAD_THROTTLE_WATTS" =~ ^[0-9]+$ ]] && (( WORKLOAD_THROTTLE_WATTS > 0 )) || return 1
    [[ -n "$WORKLOAD_THROTTLE_TYPES" ]] || return 1
    local -A _procs; build_gpu_proc_map _procs
    local gi cat t age matched
    for gi in "${!_procs[@]}"; do
        cat=$(classify_workload "${_procs[$gi]}")
        matched=0
        for t in $WORKLOAD_THROTTLE_TYPES; do
            [[ "$cat" == "$t" ]] && matched=1
        done
        if (( matched )); then
            # Grace period: a brand-new rental gets WORKLOAD_THROTTLE_GRACE_SECS
            # before this GPU is added to the offender list, even on a named
            # match — see the WORKLOAD_THROTTLE_GRACE_SECS comment block for why
            # (and why this is keyed off the GPU's own busy streak, not any one
            # process's PID age).
            age=$(_gpu_busy_age_secs "$gi")
            if [[ "$age" =~ ^[0-9]+$ ]] && (( age < WORKLOAD_THROTTLE_GRACE_SECS )); then
                continue
            fi
        else
            # No named match right now. Keep an already-qualified GPU capped
            # while it is still busy (see WORKLOAD_THROTTLE_STICKY). Without
            # this, a single poll where another process has the most VRAM
            # lifts the cap, and the next poll re-applies it.
            if (( ! WORKLOAD_THROTTLE_STICKY )) || ! _gpu_was_offender "$gi"; then
                continue
            fi
        fi
        _WORKLOAD_OFFENDER_GPUS="$_WORKLOAD_OFFENDER_GPUS $gi"
    done
    _WORKLOAD_OFFENDER_GPUS="${_WORKLOAD_OFFENDER_GPUS# }"
    # Any GPU with no active compute process right now is idle — drop its
    # busy-streak file so the next process to appear on it starts the
    # grace-period clock at zero, not wherever a stale file left off.
    _gpu_busy_clear_idle _procs
    [[ -n "$_WORKLOAD_OFFENDER_GPUS" ]]
}

# Behavioral fallback for an UNNAMED miner/cracker — see the MINING_HEURISTIC_*
# comment block above. Only ever consulted when workload_throttle_active()
# found no NAMED match (see thermal_adjust's elif), so it never overrides or
# double-counts a confident classification. Tracks a consecutive-qualifying-
# seconds streak across calls (this function runs every THERMAL_CHECK_INTERVAL
# inside the same long-running process, so plain globals persist as state —
# no state file needed); ANY disqualifying tick resets it to 0.
_MINING_HEURISTIC_STREAK=0
_MINING_HEURISTIC_PREV_MEM=""
_MINING_HEURISTIC_DIPS=0
mining_heuristic_active() {
    [[ "$MINING_HEURISTIC" == "1" ]] || return 1
    _profit_currently_rented || { _MINING_HEURISTIC_STREAK=0; _MINING_HEURISTIC_PREV_MEM=""; _MINING_HEURISTIC_DIPS=0; return 1; }

    local -A _procs; build_gpu_proc_map _procs
    local gi cat any_unknown=0 unknown_gpus=""
    for gi in "${!_procs[@]}"; do
        cat=$(classify_workload "${_procs[$gi]}")
        [[ "$cat" == "unknown" ]] && { any_unknown=1; unknown_gpus="$unknown_gpus $gi"; }
    done
    # Nothing unclassified running (idle, or already a named match) — this
    # fallback has nothing to add.
    (( any_unknown )) || { _MINING_HEURISTIC_STREAK=0; _MINING_HEURISTIC_PREV_MEM=""; _MINING_HEURISTIC_DIPS=0; return 1; }

    local idx util enc dec mem qualifies=1 total_mem=0 util_dip=0
    while IFS=',' read -r idx util enc dec mem; do
        idx=$(echo "$idx" | xargs)
        [[ -n "${_procs[$idx]:-}" ]] || continue   # only judge GPUs with an active compute process
        util=$(echo "$util" | xargs); enc=$(echo "$enc" | xargs)
        dec=$(echo "$dec" | xargs); mem=$(echo "$mem" | xargs)
        if [[ "$util" =~ ^[0-9]+$ ]]; then
            # A util dip is noise, not evidence against mining -- flag it
            # separately so it holds the streak rather than zeroing it.
            (( util < MINING_HEURISTIC_MIN_UTIL )) && util_dip=1
        else
            qualifies=0
        fi
        [[ "$enc" =~ ^[0-9]+$ ]] && (( enc > MINING_HEURISTIC_MAX_ENCDEC )) && qualifies=0
        [[ "$dec" =~ ^[0-9]+$ ]] && (( dec > MINING_HEURISTIC_MAX_ENCDEC )) && qualifies=0
        # Absolute VRAM ceiling: gigabytes resident means a model is loaded,
        # which no miner needs. Hard disqualifier regardless of utilization.
        [[ "$mem" =~ ^[0-9]+$ ]] && (( mem > MINING_HEURISTIC_MAX_MEM_MIB )) && qualifies=0
        [[ "$mem" =~ ^[0-9]+$ ]] && total_mem=$(( total_mem + mem ))
    done < <(nvidia-smi --query-gpu=index,utilization.gpu,utilization.encoder,utilization.decoder,memory.used \
                         --format=csv,noheader,nounits 2>/dev/null)

    if [[ -n "$_MINING_HEURISTIC_PREV_MEM" ]]; then
        (( total_mem - _MINING_HEURISTIC_PREV_MEM > MINING_HEURISTIC_MAX_MEM_GROWTH_MIB )) && qualifies=0
    fi
    _MINING_HEURISTIC_PREV_MEM="$total_mem"

    if (( ! qualifies )); then
        # Hard disqualifier (encode/decode, VRAM growth, VRAM ceiling, or an
        # unreadable utilization figure) -- positive evidence of real work.
        _MINING_HEURISTIC_STREAK=0
        _MINING_HEURISTIC_DIPS=0
    elif (( util_dip )); then
        # Below threshold but nothing says "real work". Hold the streak; give
        # up only if the dips persist past the tolerance.
        _MINING_HEURISTIC_DIPS=$(( _MINING_HEURISTIC_DIPS + 1 ))
        if (( _MINING_HEURISTIC_DIPS > MINING_HEURISTIC_UTIL_DIP_TOLERANCE )); then
            _MINING_HEURISTIC_STREAK=0
            _MINING_HEURISTIC_DIPS=0
        fi
    else
        _MINING_HEURISTIC_DIPS=0
        _MINING_HEURISTIC_STREAK=$(( _MINING_HEURISTIC_STREAK + THERMAL_CHECK_INTERVAL ))
    fi
    if (( _MINING_HEURISTIC_STREAK >= MINING_HEURISTIC_SUSTAIN_SECONDS )); then
        # The suspected miners are the unknown-classified processes the streak
        # was judged on — cap those GPUs, not their neighbors' rentals.
        _WORKLOAD_OFFENDER_GPUS="${unknown_gpus# }"
        return 0
    fi
    return 1
}

# True (0) if this host's confirmed live per-GPU rate is at/above the most
# recent market_snapshot's MINING_THROTTLE_RATE_STAT value for the GPU model
# actually rented — i.e. the mining/cracking rental IS paying competitively,
# so thermal_adjust() should skip the workload-throttle cap. False (1) —
# including any missing/unusable data, the safe default — on anything short
# of a confirmed-good rate. Host-level granularity (like workload_throttle_
# active() itself): this fleet is one machine per host, so summing across
# "the" rented machine here matches the existing all-GPUs-cap scope, not a
# narrowing of it.
_mining_rate_confirmed_high() {
    [[ "$MINING_THROTTLE_RATE_BYPASS" == "1" ]] || return 1
    [[ -f "$VASTAI_LAST_STATE_FILE" ]] || return 1

    local mid rented gpus cost real_iid rented_count earn_day end_epoch
    local rate="" model=""
    while IFS='|' read -r mid rented gpus cost real_iid rented_count earn_day end_epoch; do
        [[ "$rented" == "True" ]] || continue
        [[ "$earn_day" =~ ^[0-9]+(\.[0-9]+)?$ ]] || continue
        (( $(echo "$earn_day > 0" | bc -l) )) || continue
        [[ "$rented_count" =~ ^[1-9][0-9]*$ ]] || continue
        rate=$(echo "scale=6; $earn_day / 24 / $rented_count" | bc -l)
        model="${gpus#*x }"   # "2x RTX 5090" -> "RTX 5090"
    done < "$VASTAI_LAST_STATE_FILE"
    [[ -n "$rate" ]] || return 1

    local market_val
    market_val=$(python3 - "$JSONL_FILE" "$model" "$MINING_THROTTLE_RATE_STAT" <<'PYEOF' 2>/dev/null
import sys, json
jsonl, model, stat = sys.argv[1], sys.argv[2], sys.argv[3]
key = stat if stat in ("mean", "p75", "median", "p25") else "mean"
best = None
try:
    for line in open(jsonl, errors='replace'):
        try:
            e = json.loads(line)
        except Exception:
            continue
        if e.get('type') != 'market_snapshot':
            continue
        if model not in (e.get('gpu_name') or ''):
            continue
        v = e.get(key)
        if v is not None:
            best = (e.get('ts', ''), float(v))
except FileNotFoundError:
    pass
if best:
    print(best[1])
PYEOF
)
    [[ -n "$market_val" ]] || return 1
    (( $(echo "$rate >= $market_val" | bc -l) ))
}

# ── Profitability-based power throttle ────────────────────────────────────
# True if THIS host has ANY machine currently rented, regardless of whether
# its rate is trustworthy. Gates the throttle so it only ever acts while
# something is actually rented — earned-revenue data (below) is historical
# and would otherwise happily "throttle" an idle, unrented card just because
# yesterday was slow.
_profit_currently_rented() {
    [[ -f "$VASTAI_LAST_STATE_FILE" ]] || return 1
    grep -q '^[^|]*|True|' "$VASTAI_LAST_STATE_FILE" 2>/dev/null
}

# Estimated $/day from ACTUAL EARNED revenue (Vast's own daily_earnings sync —
# the same data the dashboard's revenue figures use), rather than a live
# listed/instance rate. This is the PRIMARY signal: a fully-rented D-type
# background contract's live "rate" (see _profit_live_daily_rate below) can
# fall back to its NEXT rental's advertised listing price instead of what it's
# actually earning right now — ground-truth earnings don't have that problem.
# Prefers the most recently COMPLETED day's total (a real 24h sample); falls
# back to extrapolating TODAY's partial total once enough of the day has
# elapsed to not be noise-dominated. Returns nothing (abstain) if there's no
# usable data yet — e.g. a rental still in its first few hours.
_profit_earned_daily_rate() {
    [[ -f "$JSONL_FILE" ]] || return 1
    python3 - "$JSONL_FILE" "$(hostname)" <<'PYEOF' 2>/dev/null
import sys, json, datetime
jsonl, host = sys.argv[1], sys.argv[2]
now = datetime.datetime.now(datetime.timezone.utc)
today = now.strftime('%Y-%m-%d')
yesterday = (now - datetime.timedelta(days=1)).strftime('%Y-%m-%d')
by_date = {}   # date -> (newest ts seen, total)
try:
    for line in open(jsonl, errors='replace'):
        try:
            e = json.loads(line)
        except Exception:
            continue
        # source is missing (not "vast_api") only on entries written before
        # src_ver 3 added that field — same real Vast-sourced data, just an
        # older write format. There's no other writer of daily_earnings
        # events and no other source value ever used, so treat a missing
        # source as equivalent rather than silently discarding real history.
        if (e.get('type') == 'daily_earnings' and e.get('source') in ('vast_api', None)
                and e.get('host') == host):
            d = e.get('date')
            ts = e.get('ts', '')
            prev = by_date.get(d)
            if not prev or ts > prev[0]:
                by_date[d] = (ts, float(e.get('total', 0) or 0))
except FileNotFoundError:
    sys.exit(1)

if yesterday in by_date and by_date[yesterday][1] > 0:
    print(f"{by_date[yesterday][1]:.4f}")
    sys.exit(0)

# Extrapolate today's partial total, but only once at least 3h of the UTC
# day have elapsed — a smaller window amplifies noise (a single short burst
# early in the day would extrapolate to an implausible daily figure).
elapsed_h = now.hour + now.minute / 60.0
if today in by_date and elapsed_h >= 3.0:
    print(f"{by_date[today][1] / elapsed_h * 24:.4f}")
    sys.exit(0)

sys.exit(1)
PYEOF
}

# Estimated $/day from the LIVE rate vastai_check() tracks in
# $VASTAI_LAST_STATE_FILE (already scoped to this host's machines). Fallback
# signal only — used when no earned-revenue data is available yet. Echoes
# nothing (and returns non-zero) if nothing is rented, or every rented
# machine's rate is untrustworthy (see the rented_count check below).
_profit_live_daily_rate() {
    [[ -f "$VASTAI_LAST_STATE_FILE" ]] || return 1
    local rented cost rate total=0 any=0 rented_count
    while IFS='|' read -r _ rented _ cost _ rented_count _ _; do
        [[ "$rented" == "True" ]] || continue
        # rented_count==0 means vastai_check() found no matching /instances/
        # data for this machine (typical for a D-type background contract) and
        # fell back to the LISTING price (listed_gpu_cost/min_bid_price) — the
        # price advertised for the NEXT rental, not what THIS one is earning.
        # That fallback can be wildly off in either direction (frozen/stale
        # once a machine auto-unlists while fully rented) — not trustworthy
        # enough to drive a power-limit decision, so skip it rather than
        # throttle (or fail to throttle) on bad data. (This is now the
        # weakest of three signals — see _profit_live_earn_rate() below,
        # which vastai_check() populates from /machines/'s own earn_hour even
        # in exactly this rented_count==0 case.)
        [[ "$rented_count" =~ ^[1-9][0-9]*$ ]] || continue
        any=1
        rate=$(echo "$cost" | tr -dc '0-9.')
        [[ -n "$rate" ]] && total=$(echo "$total + $rate" | bc -l)
    done < "$VASTAI_LAST_STATE_FILE"
    (( any )) || return 1
    echo "$total * 24" | bc -l
}

# Live per-machine earn_day from /machines/ itself (state file field 7) —
# Vast's own real-time $/day figure, confirmed 2026-07-18 (machine 143953) to
# match the account console's actual "Avg earnings" almost exactly (0.19/hr,
# 3.92/day) — including for a Dedicated (D-type) contract that has no
# /instances/ visibility at all. This is the PRIMARY signal: unlike
# _profit_earned_daily_rate() (yesterday's completed day only) it updates
# every cycle, and unlike _profit_live_daily_rate() it isn't blind to D-type
# contracts. Sums across every currently-rented machine on this host.
_profit_live_earn_rate() {
    [[ -f "$VASTAI_LAST_STATE_FILE" ]] || return 1
    local rented earn_day total=0 any=0
    while IFS='|' read -r _ rented _ _ _ _ earn_day _; do
        [[ "$rented" == "True" ]] || continue
        [[ "$earn_day" =~ ^[0-9]+(\.[0-9]+)?$ ]] || continue
        (( $(echo "$earn_day > 0" | bc -l) )) || continue
        any=1
        total=$(echo "$total + $earn_day" | bc -l)
    done < "$VASTAI_LAST_STATE_FILE"
    (( any )) || return 1
    echo "$total"
}

# Best available $/day estimate: live per-machine earn_day first (see above),
# then yesterday's actual earned revenue, then the weakest live-rate fallback.
_profit_effective_daily_rate() {
    _profit_live_earn_rate || _profit_earned_daily_rate || _profit_live_daily_rate
}

# Echoes the profit-throttle wattage cap for a given daily-$ rate, or nothing
# for "no cap" (full power). PROFIT_THROTTLE_TIERS is ascending
# "threshold:watts" pairs; the first tier whose threshold the rate is BELOW wins.
_profit_tier_watts() {
    local rate="$1" pair thresh watts
    for pair in $PROFIT_THROTTLE_TIERS; do
        thresh="${pair%%:*}"; watts="${pair#*:}"
        if (( $(echo "$rate < $thresh" | bc -l) )); then
            echo "$watts"; return
        fi
    done
}

# Manual profit-throttle override (set via the `profit-override` CLI helper):
# a watt number to force that cap, or "off" to force no cap. Always wins over
# the computed tier. Cleared automatically on rental_end (see vastai_check).
_profit_override_watts() {
    [[ -f "$PROFIT_OVERRIDE_FILE" ]] && cat "$PROFIT_OVERRIDE_FILE"
}
profit_override_clear() {
    [[ -f "$PROFIT_OVERRIDE_FILE" ]] || return
    rm -f "$PROFIT_OVERRIDE_FILE"
    log "  PROFIT THROTTLE: override cleared (rental ended) — resuming automatic tiering"
    write_event "profit_override" "{\"state\":\"cleared\",\"reason\":\"rental_end\"}"
}

# Target wattage cap from the profit throttle this cycle, or empty for "no
# cap". A manual override always wins; otherwise requires something actually
# rented, then looks up the best available daily-rate estimate (earned
# revenue, falling back to the live rate) against PROFIT_THROTTLE_TIERS.
# Empty/disabled unless the rig's conf sets PROFIT_THROTTLE_TIERS.
profit_throttle_target() {
    local ov; ov=$(_profit_override_watts)
    if [[ -n "$ov" ]]; then
        [[ "$ov" == "off" ]] && return
        echo "$ov"; return
    fi
    [[ -n "$PROFIT_THROTTLE_TIERS" ]] || return
    _profit_currently_rented || return
    local rate; rate=$(_profit_effective_daily_rate) || return
    _profit_tier_watts "$rate"
}

# Fast thermal-reactive throttle: walk each GPU's per-model power curve
# (e.g. 500→475@78°C→450@80°C) with hysteresis, adjusting the cap to match its
# current temperature. Runs every THERMAL_CHECK_INTERVAL. Quiet on the common
# no-change path (only logs when it actually moves a cap). When a not-ideal
# workload is running, an extra ceiling (WORKLOAD_THROTTLE_WATTS) is applied on
# top — whichever of curve/throttle is lower wins — and lifts automatically when
# the workload/rental changes.
thermal_adjust() {
    # GPU_POWER_LIMIT (manual override) replaces the thermal curve as the
    # per-GPU baseline below, but must NOT bypass the workload/profit caps —
    # those only ever lower target (never raise it), so a mining rental would
    # otherwise sit at the override wattage forever with no throttle possible.
    # Confirmed live on Zappa1 (2026-09-23): GPU_POWER_LIMIT=550 in
    # /etc/gpu_monitor.conf caused this function to return here on every
    # cycle, so workload_throttle_active() never ran and wildrig-multi mined
    # uncapped at 549W for 1+ hour past the grace period.
    local throttle_cap=0 throttle_src="" workload_detected=0
    if workload_throttle_active; then
        workload_detected=1; throttle_src="named"
    elif mining_heuristic_active; then
        workload_detected=1; throttle_src="heuristic"
    fi
    local rate_bypassed=0
    if (( workload_detected )) && _mining_rate_confirmed_high; then
        rate_bypassed=1
    elif (( workload_detected )); then
        throttle_cap="$WORKLOAD_THROTTLE_WATTS"
    fi
    if (( throttle_cap > 0 )) && (( _WORKLOAD_THROTTLE_STATE == 0 )); then
        _WORKLOAD_THROTTLE_STATE=1
        if [[ "$throttle_src" == "heuristic" ]]; then
            log "  WORKLOAD THROTTLE: unnamed process behaves like mining (${MINING_HEURISTIC_MIN_UTIL}%+ util allowing ${MINING_HEURISTIC_UTIL_DIP_TOLERANCE} dips, ~0% encode/decode, VRAM stable and under ${MINING_HEURISTIC_MAX_MEM_MIB}MiB for ${MINING_HEURISTIC_SUSTAIN_SECONDS}s) → capping GPU(s) ${_WORKLOAD_OFFENDER_GPUS} to their model's mining-throttle limit (other GPUs unaffected; see the THERMAL log line below for the actual watts applied per GPU)"
            write_event "workload_throttle" "{\"state\":\"on\",\"source\":\"heuristic\",\"gpus\":\"$_WORKLOAD_OFFENDER_GPUS\"}"
            tg_send "⚠️ $(hostname): suspected UNNAMED miner (${MINING_HEURISTIC_MIN_UTIL}%+ GPU util, ~0% encode/decode, VRAM under ${MINING_HEURISTIC_MAX_MEM_MIB}MiB) on GPU(s) ${_WORKLOAD_OFFENDER_GPUS} — auto-capped those to their model's mining-throttle limit. Check nvidia-smi / use profit-override if this is wrong."
        else
            log "  WORKLOAD THROTTLE: not-ideal workload (${WORKLOAD_THROTTLE_TYPES}) on GPU(s) ${_WORKLOAD_OFFENDER_GPUS}, past the ${WORKLOAD_THROTTLE_GRACE_SECS}s grace period → capping those to their model's mining-throttle limit (other GPUs unaffected)"
            write_event "workload_throttle" "{\"state\":\"on\",\"types\":\"$WORKLOAD_THROTTLE_TYPES\",\"gpus\":\"$_WORKLOAD_OFFENDER_GPUS\"}"
        fi
    elif (( throttle_cap == 0 )) && (( _WORKLOAD_THROTTLE_STATE == 1 )); then
        _WORKLOAD_THROTTLE_STATE=0
        log "  WORKLOAD THROTTLE: workload cleared → restoring the automatic power curve"
        write_event "workload_throttle" "{\"state\":\"off\"}"
    fi
    if (( rate_bypassed )) && (( _MINING_RATE_BYPASS_STATE == 0 )); then
        _MINING_RATE_BYPASS_STATE=1
        log "  WORKLOAD THROTTLE: ${throttle_src} mining/cracking detected, but confirmed rental rate >= market ${MINING_THROTTLE_RATE_STAT} → NOT capping, full power"
        write_event "workload_throttle" "{\"state\":\"bypassed\",\"reason\":\"rate_above_${MINING_THROTTLE_RATE_STAT}\",\"source\":\"$throttle_src\"}"
    elif (( ! rate_bypassed )) && (( _MINING_RATE_BYPASS_STATE == 1 )); then
        _MINING_RATE_BYPASS_STATE=0
    fi
    local profit_cap=0 profit_target
    profit_target=$(profit_throttle_target)
    [[ "$profit_target" =~ ^[0-9]+$ ]] && profit_cap="$profit_target"
    if (( profit_cap > 0 )) && [[ "$profit_cap" != "$_PROFIT_THROTTLE_LAST_TIER" ]]; then
        _PROFIT_THROTTLE_LAST_TIER="$profit_cap"
        log "  PROFIT THROTTLE: rental rate below tier threshold → capping all GPUs to ${profit_cap}W"
        write_event "profit_throttle" "{\"state\":\"on\",\"watts\":$profit_cap,\"daily_rate_est\":$(_profit_effective_daily_rate 2>/dev/null || echo 0)}"
    elif (( profit_cap == 0 )) && [[ -n "$_PROFIT_THROTTLE_LAST_TIER" ]]; then
        _PROFIT_THROTTLE_LAST_TIER=""
        log "  PROFIT THROTTLE: rental now paying enough (or ended) → restoring full power"
        write_event "profit_throttle" "{\"state\":\"off\"}"
    fi
    local idx name temp curlimit target changed=0
    while IFS=',' read -r idx name temp curlimit; do
        idx=$(echo "$idx" | xargs); name=$(echo "$name" | xargs)
        temp=$(echo "$temp" | xargs)
        curlimit=$(printf "%.0f" "$(echo "$curlimit" | xargs)" 2>/dev/null || echo 0)
        [[ "$temp" =~ ^[0-9]+$ ]] || continue
        if [[ -n "$GPU_POWER_LIMIT" ]]; then
            target="$GPU_POWER_LIMIT"   # manual override owns the baseline; workload/profit caps below still apply
        else
            target=$(thermal_target_power "$name" "$temp" "$curlimit" "$idx")
        fi
        # Not-ideal workload: clamp to this GPU's own model's throttle ceiling
        # (never raise above it) — but ONLY the GPU(s) actually running the
        # offending workload. A neighbor GPU's renter must never inherit this
        # cap (see the WORKLOAD_THROTTLE_LIMITS comment block: rig-wide
        # capping was silently starving the innocent tenant on zappa1's spare
        # 5090 and churning renters). Per-model, not one flat number, since a
        # card with a higher normal ceiling has more to give up than one
        # already closer to non-profitable at full power (WORKLOAD_THROTTLE_LIMITS).
        if (( throttle_cap > 0 )) && _is_workload_offender "$idx"; then
            local model_throttle_cap; model_throttle_cap=$(get_workload_throttle_watts_for_gpu "$name")
            if [[ "$target" =~ ^[0-9]+$ ]] && [[ "$model_throttle_cap" =~ ^[0-9]+$ ]] && (( target > model_throttle_cap )); then
                target="$model_throttle_cap"
            fi
        fi
        # Low-paying rental: clamp to the profit-tier ceiling (never raise above it).
        if (( profit_cap > 0 )) && [[ "$target" =~ ^[0-9]+$ ]] && (( target > profit_cap )); then
            target="$profit_cap"
        fi
        [[ "$target" =~ ^[0-9]+$ ]] && target=$(clamp_power_limit "$idx" "$target" quiet)
        if [[ "$target" =~ ^[0-9]+$ ]] && (( target != curlimit )); then
            nvidia-smi -i "$idx" --power-limit="$target" >> "$LOG_FILE" 2>&1 \
                && { log "  THERMAL: GPU $idx ${temp}°C → ${target}W (was ${curlimit}W)"; changed=1; }
        fi
    done < <(nvidia-smi --query-gpu=index,name,temperature.gpu,power.limit --format=csv,noheader,nounits 2>/dev/null)
    # A cap moved (thermal step, workload throttle, or profit throttle engaging/
    # lifting) — refresh the dashboard's power snapshot now so it reflects
    # reality within ~60s instead of waiting up to 5 min for the next scheduled
    # snapshot.
    (( changed )) && snapshot_gpu_status
}

# ── Per-GPU fan floor ─────────────────────────────────────────────────────────
# Fan control goes through NVML ($NVML_PY with nvidia-ml-py; see FAN_POLICY_GUARD),
# addressing each GPU's OWN fans by NVML index. This used to go through
# nvidia-settings, which numbers fans globally across all GPUs, and fell back to
# "[fan:<gpu index>]" when it couldn't read the coupling. On zappa2 with
# GPU_FAN_FLOOR=("5:80") that put GPU 5 into MANUAL fan control (left at a 30%
# target) and drove global fan 5 to 80%. Global fan 5 is GPU 2's fan 0 (GPU 0
# has fans 0-1, GPU 1 fans 2-4). So the floor stopped GPU 5's fan curve and
# pinned the wrong card. GPU 5 hit 90 °C, and GPU 2 sat at 80% for weeks
# (found 2026-11-13).
_GPU_FAN_WARNED=0
_gpu_fan_ctl_ok() { [[ -x "$NVML_PY" ]]; }
# Set every fan on GPU <idx> to <pct>%. Non-zero if NVML refuses.
_set_gpu_fan() {
    local idx="$1" pct="$2"
    _gpu_fan_ctl_ok || return 1
    timeout 20 "$NVML_PY" - "$idx" "$pct" >/dev/null 2>&1 <<'PYEOF'
import sys, pynvml as n
n.nvmlInit()
h = n.nvmlDeviceGetHandleByIndex(int(sys.argv[1]))
for f in range(n.nvmlDeviceGetNumFans(h)):
    n.nvmlDeviceSetFanSpeed_v2(h, f, int(sys.argv[2]))
PYEOF
}
# Restore automatic (VBIOS) fan control on every GPU we hold a floor on. Called
# on exit so a stopped monitor never leaves a card pinned to a fixed fan speed.
_restore_gpu_fans() {
    local rule idx
    [[ ${#GPU_FAN_FLOOR[@]} -eq 0 ]] && return
    _gpu_fan_ctl_ok || return
    for rule in "${GPU_FAN_FLOOR[@]}"; do
        [[ -z "$rule" ]] && continue
        idx="${rule%%:*}"
        [[ "$idx" =~ ^[0-9]+$ ]] || continue
        timeout 20 "$NVML_PY" - "$idx" >/dev/null 2>&1 <<'PYEOF'
import sys, pynvml as n
n.nvmlInit()
h = n.nvmlDeviceGetHandleByIndex(int(sys.argv[1]))
for f in range(n.nvmlDeviceGetNumFans(h)):
    n.nvmlDeviceSetFanControlPolicy(h, f, 0)
PYEOF
    done
    log "  FAN: restored automatic fan control on floored GPU(s)"
}
# Enforce the configured minimum fan speed on each listed GPU. Runs every
# THERMAL_CHECK_INTERVAL alongside thermal_adjust. Only nudges a fan up when it's
# below floor; quiet otherwise. If fan control isn't available it warns ONCE and
# then no-ops (the power floor still does its job).
fan_floor_adjust() {
    [[ ${#GPU_FAN_FLOOR[@]} -eq 0 ]] && return
    if ! _gpu_fan_ctl_ok; then
        if (( _GPU_FAN_WARNED == 0 )); then
            _GPU_FAN_WARNED=1
            log "  FAN: control unavailable ($NVML_PY missing) -- GPU fan floor disabled. Set up with:"
            log "       python3 -m venv /opt/nvml && /opt/nvml/bin/pip install nvidia-ml-py"
        fi
        return
    fi
    local rule idx floorpct cur
    for rule in "${GPU_FAN_FLOOR[@]}"; do
        [[ -z "$rule" ]] && continue
        idx="${rule%%:*}"; floorpct="${rule#*:}"
        [[ "$idx" =~ ^[0-9]+$ && "$floorpct" =~ ^[0-9]+$ ]] || continue
        cur=$(nvidia-smi -i "$idx" --query-gpu=fan.speed --format=csv,noheader,nounits 2>/dev/null | tr -dc '0-9')
        [[ "$cur" =~ ^[0-9]+$ ]] || continue
        if (( cur < floorpct )); then
            if _set_gpu_fan "$idx" "$floorpct"; then
                log "  FAN: GPU $idx ${cur}% → ${floorpct}% (floor)"
            elif (( _GPU_FAN_WARNED == 0 )); then
                _GPU_FAN_WARNED=1
                log "  FAN: could not set GPU $idx fan (NVML rejected the write) — "
                log "       relying on power floor only."
            fi
        fi
    done
}

# Write a max-frequency (kHz) cap to every CPU core via cpufreq sysfs.
_set_cpu_max_freq() {
    local f="$1" p
    for p in /sys/devices/system/cpu/cpu*/cpufreq/scaling_max_freq; do
        echo "$f" > "$p" 2>/dev/null || true
    done
}

# Fast CPU-frequency thermal throttle: cap max CPU freq when hot, restore full
# boost when genuinely cool. Directly cuts CPU heat at the source. Quiet unless
# it actually changes the cap. Runs every THERMAL_CHECK_INTERVAL.
cpu_freq_adjust() {
    [[ "$CPU_FREQ_THROTTLE" == "1" ]] || return
    local cpu0=/sys/devices/system/cpu/cpu0/cpufreq
    [[ -w "$cpu0/scaling_max_freq" ]] || return   # no writable cpufreq control
    local ct; ct=$(get_cpu_temp)
    [[ "$ct" =~ ^[0-9]+$ ]] || return
    local hw_max cur_max cap_khz
    hw_max=$(cat "$cpu0/cpuinfo_max_freq" 2>/dev/null)
    cur_max=$(cat "$cpu0/scaling_max_freq" 2>/dev/null)
    [[ "$hw_max" =~ ^[0-9]+$ && "$cur_max" =~ ^[0-9]+$ ]] || return
    cap_khz=$(( CPU_FREQ_CAP_MHZ * 1000 ))
    local throttle_since_file="/var/tmp/gpu_monitor_cpu_throttle_since"

    # Make sure the dwell clock is running whenever the CPU is CURRENTLY
    # capped-or-lower — not just on the exact cycle we cap it ourselves.
    # Without this, a gpu-monitor restart (deploy, crash, manual restart)
    # that happens to land while the CPU is already capped from before
    # inherits that state with no recorded start time, so the very next
    # cool reading gets a free pass to restore immediately — confirmed
    # live 2026-07-19: restarted mid-flap, immediately restored once, then
    # self-corrected on the next real cap transition. This closes that gap
    # so it can't happen even once.
    (( cur_max <= cap_khz )) && { [[ -f "$throttle_since_file" ]] || date +%s > "$throttle_since_file" 2>/dev/null; }

    if (( ct >= CPU_FREQ_HOT_TEMP && cur_max > cap_khz )); then
        _set_cpu_max_freq "$cap_khz"
        [[ -f "$throttle_since_file" ]] || date +%s > "$throttle_since_file" 2>/dev/null
        log "  CPU THROTTLE: ${ct}°C ≥ ${CPU_FREQ_HOT_TEMP}°C → CPU max freq capped to ${CPU_FREQ_CAP_MHZ}MHz"
        write_event "cpu_freq_throttle" "{\"cpu_temp\":$ct,\"cap_mhz\":$CPU_FREQ_CAP_MHZ}"
    elif (( ct <= CPU_FREQ_COOL_TEMP && cur_max < hw_max )); then
        # Don't act on a single cool reading right after capping — the chip
        # cools fast once clocked down, so an instant restore here would
        # immediately climb back past CPU_FREQ_HOT_TEMP under a sustained
        # heavy workload and flap every cycle (confirmed live, see comment
        # above CPU_FREQ_MIN_THROTTLE_SECS). Require sustained cool instead.
        local throttled_secs
        if [[ -f "$throttle_since_file" ]]; then
            throttled_secs=$(( $(date +%s) - $(cat "$throttle_since_file" 2>/dev/null || echo 0) ))
        else
            throttled_secs=$CPU_FREQ_MIN_THROTTLE_SECS   # not currently capped at all — nothing to wait on
        fi
        if (( throttled_secs >= CPU_FREQ_MIN_THROTTLE_SECS )); then
            _set_cpu_max_freq "$hw_max"
            rm -f "$throttle_since_file" 2>/dev/null
            log "  CPU THROTTLE: cooled to ${ct}°C → CPU max freq restored to $(( hw_max / 1000 ))MHz"
            write_event "cpu_freq_restore" "{\"cpu_temp\":$ct,\"max_mhz\":$(( hw_max / 1000 ))}"
        else
            log "  CPU THROTTLE: cooled to ${ct}°C but only throttled ${throttled_secs}s (< ${CPU_FREQ_MIN_THROTTLE_SECS}s) — staying capped"
        fi
    fi
}

# Effective per-GPU power cap actually in force, read back from nvidia-smi.
# Returns a single integer when all GPUs share a cap (e.g. "300"), or a
# "/"-joined list on mixed rigs (e.g. "300/500"). Used for the startup event
# and log line so the dashboard shows the real cap, not the fallback default.
get_effective_power_limit() {
    local limits
    limits=$(nvidia-smi --query-gpu=power.limit --format=csv,noheader,nounits 2>/dev/null \
        | awk '{printf "%d\n", $1}' | sort -un | paste -sd'/' -)
    [[ -z "$limits" ]] && limits="$POWER_LIMIT_DEFAULT"
    echo "$limits"
}

# Read the CPU package temperature (°C) from hwmon. AMD reports it via k10temp
# (Tctl) or zenpower; Intel via coretemp. Takes the hottest sensor exposed by
# that chip. Echoes an integer, or nothing if unreadable.
get_cpu_temp() {
    local hw name t
    for hw in /sys/class/hwmon/hwmon*; do
        name=$(cat "$hw/name" 2>/dev/null) || continue
        case "$name" in
            k10temp|zenpower|coretemp)
                t=$(cat "$hw"/temp*_input 2>/dev/null | sort -rn | head -1)
                if [[ -n "$t" ]]; then echo $(( t / 1000 )); return; fi
                ;;
        esac
    done
    # Fallback: parse `sensors` for Tctl/Package
    sensors 2>/dev/null | awk '/Tctl|Package id 0/ { for(i=1;i<=NF;i++) if($i ~ /^\+?[0-9]+\.[0-9]+.C/) { gsub(/[+°C]/,"",$i); print int($i); exit } }'
}

# Read + log CPU temp, alert on threshold, and (opt-in) protectively drop GPU
# power when critically hot. Returns the temp via the CPU_TEMP_LAST global so
# check_gpus can fold it into the gpu_status event.
CPU_TEMP_LAST=""
check_cpu() {
    local ct; ct=$(get_cpu_temp)
    CPU_TEMP_LAST="$ct"
    [[ -z "$ct" || ! "$ct" =~ ^[0-9]+$ ]] && { log "  CPU temp: unavailable"; return; }

    log "  CPU temp: ${ct}°C (threshold ${CPU_TEMP_THRESHOLD}°C)"

    if (( ct > CPU_TEMP_THRESHOLD )); then
        write_event "cpu_temp_warning" "{\"cpu_temp\":$ct,\"threshold\":$CPU_TEMP_THRESHOLD}"
        # Throttle the Telegram alert to at most once per 30 min
        local now_ts last_ts=0
        now_ts=$(date +%s)
        [[ -f "$CPU_ALERT_FILE" ]] && last_ts=$(cat "$CPU_ALERT_FILE" 2>/dev/null || echo 0)
        if (( now_ts - last_ts > 1800 )); then
            tg_send "🔥 <b>High CPU temp</b> — $(hostname)
CPU: <b>${ct}°C</b> (alert >${CPU_TEMP_THRESHOLD}°C)
Check chassis airflow / CPU cooler under the current workload."
            echo "$now_ts" > "$CPU_ALERT_FILE"
        fi

        # Opt-in protective throttle (off unless CPU_THERMAL_PROTECT=1)
        if [[ "$CPU_THERMAL_PROTECT" == "1" ]] && (( ct >= CPU_TEMP_CRITICAL )); then
            log "  CPU ${ct}°C ≥ critical ${CPU_TEMP_CRITICAL}°C — protectively lowering GPU power by ${CPU_PROTECT_DROP}W"
            local idx0 name0 watts0 hotcap0 target
            while IFS=',' read -r idx0 name0; do
                idx0=$(echo "$idx0" | xargs); name0=$(echo "$name0" | xargs)
                watts0=$(get_power_limit_for_gpu "$name0")
                hotcap0=$(get_hot_power_limit_for_gpu "$name0")
                target=$(( watts0 - CPU_PROTECT_DROP ))
                # Respect the per-model hot cap as the hard floor (never below it)
                (( target < hotcap0 )) && target="$hotcap0"
                target=$(clamp_power_limit "$idx0" "$target")
                nvidia-smi -i "$idx0" --power-limit="$target" >> "$LOG_FILE" 2>&1 \
                    && log "    GPU $idx0 → ${target}W (protective, floor ${hotcap0}W)"
            done < <(nvidia-smi --query-gpu=index,name --format=csv,noheader)
            write_event "cpu_thermal_protect" "{\"cpu_temp\":$ct,\"dropped_w\":$CPU_PROTECT_DROP}"
        fi
    else
        rm -f "$CPU_ALERT_FILE" 2>/dev/null || true
    fi
}

# Map each GPU index to the compute process using the most memory on it, via
# nvidia-smi. This reveals what's ACTUALLY running (e.g. FahCore_27 =
# Folding@home, SRBMiner = mining, python3 = ML) even when the rental's base
# image (e.g. linux-desktop) doesn't. Populates the associative array named by
# the first arg: <idx> -> <process name>.
_pid_cmdline_is_miner() {
    local pid="$1" cmd
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    cmd="$(tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline")" || return 1
    case "${cmd,,}" in
        *--pool*|*stratum+*|*stratum://*) return 0 ;;
        # TensorCash "useful work" mining runs a llama.cpp fork as
        # `/opt/prl/tensorcash/bin/llama-server mine --model ... --worker ...`
        # (zappa2, 2026-10-29). Its GPU process is usually named tsc-engine-*,
        # which the name list catches, but match the launcher too in case the
        # GPU process shows up as plain llama-server.
        */tensorcash/*|*"llama-server mine "*) return 0 ;;
    esac
    return 1
}
# Renamed miners (e.g. /tmp/forge/forge --pool qtc-us.kryptex.network:7049)
# dodge the name list; a pool/stratum argument gives them away, so such
# processes are reported as "miner:<name>" and classify_workload's *miner*
# arm picks them up.
build_gpu_proc_map() {
    local -n _map="$1"
    local -A _uuid_idx _best_mem
    local gi guuid pid pname pmem
    # uuid -> index
    while IFS=',' read -r gi guuid; do
        gi="${gi// /}"; guuid="${guuid// /}"
        [[ -n "$guuid" ]] && _uuid_idx["$guuid"]="$gi"
    done < <(nvidia-smi --query-gpu=index,uuid --format=csv,noheader 2>/dev/null)
    # compute apps: keep the highest-memory process per GPU (the workload)
    while IFS=',' read -r guuid pid pname pmem; do
        guuid="$(echo "$guuid" | xargs)"; pname="$(echo "$pname" | xargs)"; pmem="$(echo "$pmem" | xargs)"
        [[ -z "$guuid" ]] && continue
        gi="${_uuid_idx[$guuid]:-}"
        [[ -z "$gi" ]] && continue
        pmem="${pmem//[^0-9]/}"; [[ -z "$pmem" ]] && pmem=0
        pname="$(basename "$pname" 2>/dev/null || echo "$pname")"
        pid="$(echo "$pid" | xargs)"
        _pid_cmdline_is_miner "$pid" && pname="miner:$pname"
        if (( pmem >= ${_best_mem[$gi]:-0} )); then
            _best_mem["$gi"]="$pmem"; _map["$gi"]="$pname"
        fi
    done < <(nvidia-smi --query-compute-apps=gpu_uuid,pid,process_name,used_memory --format=csv,noheader,nounits 2>/dev/null)

    # Fallback: nvidia-smi --query-compute-apps often returns nothing for
    # processes running inside a renter's container (PID-namespace isolation),
    # even while the GPU is at high load. 'pmon' resolves those names via a
    # different path, so fill any still-empty GPU from a one-shot pmon sample.
    local need_fallback=0 idx0
    while IFS=',' read -r idx0 _; do
        idx0="${idx0// /}"; [[ -z "$idx0" ]] && continue
        [[ -z "${_map[$idx0]:-}" ]] && need_fallback=1
    done < <(nvidia-smi --query-gpu=index,uuid --format=csv,noheader 2>/dev/null)
    if (( need_fallback )); then
        # pmon columns: gpu pid type sm mem enc dec [jpg ofa] command
        # command is the last field; skip '#' header lines and '-' (idle) rows.
        while read -r pgi ppid ptype _rest; do
            [[ "$pgi" == "#" || -z "$pgi" ]] && continue
            [[ "$ppid" == "-" ]] && continue
            local pcmd; pcmd="$(awk '{print $NF}' <<< "$pgi $ppid $ptype $_rest")"
            [[ -z "$pcmd" || "$pcmd" == "-" ]] && continue
            _pid_cmdline_is_miner "$ppid" && pcmd="miner:$pcmd"
            # only fill if compute-apps didn't already name this GPU
            [[ -z "${_map[$pgi]:-}" ]] && _map["$pgi"]="$pcmd"
        done < <(timeout 15 nvidia-smi pmon -c 1 2>/dev/null)
    fi
}
# Seconds this GPU index has been continuously busy with SOME compute
# process, tracked via a persistent per-GPU state file rather than any one
# PID's own age. Deliberately NOT tied to a specific PID — confirmed live on
# Zappa2 (2026-07-20): hashcat's own process restarted mid-rental (PID
# 2452920 -> 2466579, same continuous cracking rental), which reset a
# PID-age-based grace-period clock to zero every time, indefinitely evading
# the cap. This clock only resets when the GPU actually goes idle (no
# compute process at all — see _gpu_busy_clear_idle), which is immune to the
# workload's own process bouncing.
_gpu_busy_age_secs() {
    local idx="$1"
    # NOT combined into the local statement above: a single `local a=X b=$a`
    # evaluates every right-hand side against pre-statement values, so $idx
    # would be empty here regardless of the "$1" just assigned above — every
    # GPU silently wrote to the same file-name-with-no-suffix as a result.
    # Confirmed live via `bash -x`: `local idx=0 statef=..._since_${idx}`
    # produced statef=".../gpu_monitor_gpu_busy_since_" (idx missing).
    local statef="/var/tmp/gpu_monitor_gpu_busy_since_${idx}" now since
    now=$(date +%s)
    if [[ -f "$statef" ]]; then
        since=$(cat "$statef" 2>/dev/null)
    fi
    if [[ ! "$since" =~ ^[0-9]+$ ]]; then
        echo "$now" > "$statef" 2>/dev/null
        echo 0
        return
    fi
    echo $(( now - since ))
}
# Drop the busy-since file for any GPU that's been out of the given proc-map
# (no compute process seen) for WORKLOAD_THROTTLE_IDLE_TOLERANCE_SECS
# straight — NOT the instant it's missing for one poll, which would let a
# single renter-side network blip or nvidia-smi/pmon hiccup erase up to a
# full grace period's worth of progress (see the WORKLOAD_THROTTLE_IDLE_
# TOLERANCE_SECS comment above). Uses a second per-GPU file
# (gpu_monitor_gpu_idle_since_<idx>) to track how long the current idle
# streak has run; that file itself is removed the moment the GPU is busy
# again, so a brief blip costs nothing once the GPU is seen busy again.
_gpu_busy_clear_idle() {
    local -n _busy_procs="$1"
    local f idx idlef idle_since now
    now=$(date +%s)
    for f in /var/tmp/gpu_monitor_gpu_busy_since_*; do
        [[ -e "$f" ]] || continue
        idx="${f##*gpu_monitor_gpu_busy_since_}"
        idlef="/var/tmp/gpu_monitor_gpu_idle_since_${idx}"
        if [[ -n "${_busy_procs[$idx]:-}" ]]; then
            rm -f "$idlef"   # busy again -- any in-progress idle streak doesn't count
            continue
        fi
        idle_since=""
        [[ -f "$idlef" ]] && idle_since=$(cat "$idlef" 2>/dev/null)
        if [[ ! "$idle_since" =~ ^[0-9]+$ ]]; then
            echo "$now" > "$idlef" 2>/dev/null   # first idle poll -- start tolerating, don't clear yet
            continue
        fi
        (( now - idle_since >= WORKLOAD_THROTTLE_IDLE_TOLERANCE_SECS )) && rm -f "$f" "$idlef"
    done
}

check_gpus() {
    local gpu_data gpu_stderr
    gpu_stderr=$(mktemp)
    gpu_data=$(nvidia-smi \
        --query-gpu=index,name,temperature.gpu,power.draw,power.limit,fan.speed,utilization.gpu \
        --format=csv,noheader,nounits 2>"$gpu_stderr") || {
        log "ERROR: nvidia-smi failed: $gpu_data $(cat "$gpu_stderr" 2>/dev/null)"
        rm -f "$gpu_stderr"
        return 1
    }
    # A wedged GPU (GSP firmware stuck mid-reset, fallen off the bus) doesn't
    # make nvidia-smi exit non-zero -- it just silently omits that GPU from
    # the CSV rows and prints "Unable to determine the device handle for
    # GPU<n>: ...: Unknown Error" to stderr instead, which the old 2>&1
    # merge into $gpu_data quietly dropped/mis-parsed as a malformed CSV row.
    # Confirmed live 2026-08-17 07:15 UTC on zappa1: GPU0's GSP RPC channel
    # died (NVRM FULLCHIP_RESET asserts in dmesg) and the machine sat
    # delisted from Vast search for ~11h before anyone noticed, because
    # check_gpu_count() alone never got a clean signal to alert on quickly.
    # Catch the handle-loss error directly and alert immediately instead of
    # waiting on the count/dmesg paths.
    local handle_err
    handle_err=$(grep -i "unable to determine the device handle" "$gpu_stderr" 2>/dev/null || true)
    rm -f "$gpu_stderr"
    if [[ -n "$handle_err" ]]; then
        log "  ⚠️ GPU HANDLE ERROR: $handle_err"
        local alert_file="/var/tmp/gpu_handle_alert"
        local now_ts last_ts=0
        now_ts=$(date +%s)
        [[ -f "$alert_file" ]] && last_ts=$(cat "$alert_file" 2>/dev/null || echo 0)
        if (( now_ts - last_ts > 3600 )); then
            local escaped
            escaped=$(python3 -c "import json,sys; print(json.dumps(sys.argv[1]))" "$handle_err" 2>/dev/null || echo "\"$handle_err\"")
            write_event "gpu_fault" "{\"message\":${escaped},\"gpu_hint\":\"HANDLE_LOST\"}"
            tg_send "🚨 <b>GPU Handle Lost — $(hostname)</b>
<code>$(echo "$handle_err" | head -c 300)</code>
GPU likely wedged (GSP stuck in reset) — this can silently delist the machine from Vast search. A reboot is usually required. Check dmesg for NVRM FULLCHIP_RESET/RPC failures."
            echo "$now_ts" > "$alert_file"
        fi
    fi

    local -A gpu_proc
    build_gpu_proc_map gpu_proc

    log "--- GPU Status ---"
    local overtemp=0
    local gpu_count_actual=0
    local gpu_json_arr="["
    local first=1
    while IFS=',' read -r idx name temp power_draw power_limit fan util; do
        idx=$(echo "$idx" | xargs); name=$(echo "$name" | xargs)
        temp=$(echo "$temp" | xargs); power_draw=$(echo "$power_draw" | xargs)
        power_limit=$(echo "$power_limit" | xargs); fan=$(echo "$fan" | xargs)
        util=$(echo "$util" | xargs)
        local proc="${gpu_proc[$idx]:-}"

        log "  GPU $idx | $name | Temp: ${temp}°C | Power: ${power_draw}W/${power_limit}W | Fan: ${fan}% | Util: ${util}%${proc:+ | Proc: $proc}"
        gpu_count_actual=$(( gpu_count_actual + 1 ))

        [[ $first -eq 0 ]] && gpu_json_arr+=","
        gpu_json_arr+="{\"idx\":$idx,\"name\":\"$name\",\"temp\":$temp,\"power_draw\":$power_draw,\"power_limit\":$power_limit,\"fan\":$fan,\"util\":$util,\"proc\":\"$proc\"}"
        first=0

        if [[ "$temp" =~ ^[0-9]+$ ]] && (( temp > TEMP_THRESHOLD )); then
            log "  WARNING: GPU $idx at ${temp}°C exceeds ${TEMP_THRESHOLD}°C!"
            write_event "temp_warning" "{\"gpu_idx\":$idx,\"gpu_name\":\"$name\",\"temp\":$temp,\"power_draw\":$power_draw,\"fan\":$fan}"
            overtemp=$((overtemp + 1))
        fi
        gpu_heat_alert "$idx" "$name" "$temp" "$fan"
    done <<< "$gpu_data"
    gpu_json_arr+="]"

    # CPU temp (also alerts / opt-in protects); fold it into the gpu_status event.
    check_cpu
    local cpu_field=""
    [[ "$CPU_TEMP_LAST" =~ ^[0-9]+$ ]] && cpu_field=",\"cpu_temp\":$CPU_TEMP_LAST"
    write_event "gpu_status" "{\"gpus\":$gpu_json_arr$cpu_field}"

    (( overtemp == 0 )) && log "  All GPUs within thermal limits." \
        || log "  WARNING: $overtemp GPU(s) over temp threshold."

    check_gpu_count "$gpu_count_actual"

    log "--- End GPU Status ---"
}

_FAN_GUARD_WARNED=0
fan_policy_guard() {
    [[ "$FAN_POLICY_GUARD" == "1" ]] || return 0
    if [[ ! -x "$NVML_PY" ]]; then
        if (( _FAN_GUARD_WARNED == 0 )); then
            _FAN_GUARD_WARNED=1
            log "  FAN GUARD: $NVML_PY not found, so stuck (MANUAL) GPU fans can't be detected. Set up with: python3 -m venv /opt/nvml && /opt/nvml/bin/pip install nvidia-ml-py"
        fi
        return 0
    fi
    local skip="" rule
    for rule in "${GPU_FAN_FLOOR[@]}"; do skip+="${rule%%:*},"; done
    local out
    out=$(SKIP="$skip" timeout 30 "$NVML_PY" - 2>&1 <<'PYEOF'
import os, pynvml as n
skip = {int(x) for x in os.environ.get("SKIP", "").split(",") if x.strip().isdigit()}
n.nvmlInit()
for i in range(n.nvmlDeviceGetCount()):
    if i in skip:
        continue
    h = n.nvmlDeviceGetHandleByIndex(i)
    try:
        nf = n.nvmlDeviceGetNumFans(h)
    except n.NVMLError:
        continue
    for f in range(nf):
        try:
            if n.nvmlDeviceGetFanControlPolicy_v2(h, f) != 1:
                continue
            spd = n.nvmlDeviceGetTargetFanSpeed(h, f)
            temp = n.nvmlDeviceGetTemperature(h, 0)
            try:
                n.nvmlDeviceSetFanControlPolicy(h, f, 0)
                ok = n.nvmlDeviceGetFanControlPolicy_v2(h, f) != 1
            except n.NVMLError:
                ok = False
            print(f"MANUAL {i} {f} {spd} {temp} {'fixed' if ok else 'failed'}")
        except n.NVMLError:
            pass
PYEOF
)
    [[ -z "$out" ]] && return 0
    mkdir -p "$FAN_POLICY_STATE_DIR" 2>/dev/null || true
    local line tag idx fan spd temp res now last f
    now=$(date +%s)
    while read -r tag idx fan spd temp res; do
        if [[ "$tag" != "MANUAL" || ! "$idx" =~ ^[0-9]+$ ]]; then
            # A Python/NVML error; log its first line once, not every 5 minutes.
            if [[ -n "$tag" ]] && (( _FAN_GUARD_WARNED < 2 )); then
                _FAN_GUARD_WARNED=2
                log "  FAN GUARD: NVML check failed: $tag $idx $fan $spd $temp $res (further errors not logged)"
            fi
            continue
        fi
        log "  FAN GUARD: GPU $idx fan $fan was MANUAL at ${spd}% (${temp}°C) → reset to automatic: $res"
        write_event "fan_policy_reset" "{\"gpu_idx\":$idx,\"fan\":$fan,\"pinned_pct\":$spd,\"temp\":$temp,\"result\":\"$res\"}"
        f="$FAN_POLICY_STATE_DIR/gpu$idx"; last=0
        [[ -f "$f" ]] && last=$(cat "$f" 2>/dev/null || echo 0)
        [[ "$last" =~ ^[0-9]+$ ]] || last=0
        if (( now - last >= FAN_POLICY_ALERT_COOLDOWN )); then
            echo "$now" > "$f"
            tg_send "🌀 <b>$(hostname): GPU $idx fan was locked at ${spd}%</b>
Fan $fan was in MANUAL fan control (${temp}°C), so the card's own fan curve wasn't running. Reset to automatic: <b>$res</b>. Nothing on the host sets this, so check which rental is on GPU $idx."
        fi
    done <<< "$out"
}

# Clock locks don't survive a reboot and a restarted monitor has no memory of
# why one was set, so start clean: unlock anything a previous run locked.
clock_throttle_reset() {
    [[ -d "$GPU_CLOCK_STATE_DIR" ]] || return 0
    local f idx
    for f in "$GPU_CLOCK_STATE_DIR"/gpu*; do
        [[ -f "$f" ]] || continue
        idx="${f##*/gpu}"
        [[ "$idx" =~ ^[0-9]+$ ]] && nvidia-smi -i "$idx" -rgc >/dev/null 2>&1 \
            && log "  CLOCK: GPU $idx clock lock cleared at startup"
        rm -f "$f"
    done
}

clock_thermal_adjust() {
    [[ "$GPU_CLOCK_THROTTLE" == "1" ]] || return 0
    local -a steps; read -ra steps <<< "$GPU_CLOCK_STEPS"
    local nsteps=${#steps[@]}
    (( nsteps > 0 )) || return 0
    mkdir -p "$GPU_CLOCK_STATE_DIR" 2>/dev/null || return 0
    local now; now=$(date +%s)
    local idx temp f level last cool cap
    while IFS=',' read -r idx temp; do
        idx="${idx// /}"; temp="${temp// /}"
        [[ "$idx" =~ ^[0-9]+$ && "$temp" =~ ^[0-9]+$ ]] || continue
        f="$GPU_CLOCK_STATE_DIR/gpu$idx"
        level=0; last=0; cool=0
        [[ -f "$f" ]] && read -r level last cool < "$f"
        [[ "$level" =~ ^[0-9]+$ ]] || level=0
        [[ "$last" =~ ^[0-9]+$ ]] || last=0
        [[ "$cool" =~ ^[0-9]+$ ]] || cool=0

        if (( temp >= GPU_CLOCK_HOT_TEMP )); then
            cool=0
            if (( level < nsteps )) && { (( level == 0 )) || (( now - last >= GPU_CLOCK_STEP_DWELL_SECS )); }; then
                cap="${steps[$level]}"
                if nvidia-smi -i "$idx" -lgc "${GPU_CLOCK_MIN_MHZ},${cap}" >/dev/null 2>&1; then
                    level=$(( level + 1 )); last=$now
                    log "  CLOCK: GPU $idx at ${temp}°C ≥ ${GPU_CLOCK_HOT_TEMP}°C → max clock ${cap} MHz (step $level/$nsteps)"
                    write_event "gpu_clock_throttle" "{\"gpu_idx\":$idx,\"temp\":$temp,\"cap_mhz\":$cap,\"step\":$level}"
                    if (( level == 1 )); then
                        tg_send "🧊 <b>$(hostname): GPU $idx clock-throttled</b>
${temp}°C ≥ ${GPU_CLOCK_HOT_TEMP}°C, so its max clock is now ${cap} MHz to cool it (renter keeps running, slower). It steps further down if it stays hot and unlocks once it holds ≤${GPU_CLOCK_COOL_TEMP}°C."
                    fi
                else
                    log "  CLOCK: GPU $idx at ${temp}°C but nvidia-smi -lgc was rejected; can't clock-throttle it"
                fi
            fi
        elif (( level > 0 )); then
            if (( temp <= GPU_CLOCK_COOL_TEMP )); then
                (( cool == 0 )) && cool=$now
                if (( now - cool >= GPU_CLOCK_RESTORE_SECS )); then
                    level=$(( level - 1 )); last=$now; cool=$now
                    if (( level == 0 )); then
                        nvidia-smi -i "$idx" -rgc >/dev/null 2>&1
                        log "  CLOCK: GPU $idx held ≤${GPU_CLOCK_COOL_TEMP}°C for ${GPU_CLOCK_RESTORE_SECS}s → clock lock removed"
                        write_event "gpu_clock_throttle" "{\"gpu_idx\":$idx,\"temp\":$temp,\"cap_mhz\":0,\"step\":0}"
                        rm -f "$f"
                        continue
                    fi
                    cap="${steps[$(( level - 1 ))]}"
                    nvidia-smi -i "$idx" -lgc "${GPU_CLOCK_MIN_MHZ},${cap}" >/dev/null 2>&1
                    log "  CLOCK: GPU $idx cooled to ${temp}°C → max clock back up to ${cap} MHz (step $level/$nsteps)"
                fi
            else
                cool=0
            fi
        fi
        if (( level > 0 )); then
            echo "$level $last $cool" > "$f"
        fi
    done < <(nvidia-smi --query-gpu=index,temperature.gpu --format=csv,noheader,nounits 2>/dev/null)
}

# Telegram alert for a hot GPU or one whose fans aren't keeping up (see
# GPU_TEMP_ALERT). Cards that report no fan reading (e.g. some AIO boards) only
# get the plain temperature alert.
gpu_heat_alert() {
    local idx="$1" name="$2" temp="$3" fan="$4" kind=""
    [[ "$GPU_TEMP_ALERT" =~ ^[0-9]+$ ]] && (( GPU_TEMP_ALERT > 0 )) || return 0
    [[ "$temp" =~ ^[0-9]+$ ]] || return 0
    if [[ "$fan" =~ ^[0-9]+$ ]] && (( temp >= GPU_FAN_STUCK_TEMP && fan <= GPU_FAN_STUCK_MAX )); then
        kind="fan"
    elif (( temp >= GPU_TEMP_ALERT )); then
        kind="temp"
    else
        return 0
    fi
    mkdir -p "$GPU_HEAT_ALERT_DIR" 2>/dev/null || true
    local f="$GPU_HEAT_ALERT_DIR/gpu${idx}" now last=0
    now=$(date +%s)
    [[ -f "$f" ]] && last=$(cat "$f" 2>/dev/null || echo 0)
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    (( now - last < GPU_HEAT_ALERT_COOLDOWN )) && return 0
    echo "$now" > "$f"
    local bus; bus=$(nvidia-smi -i "$idx" --query-gpu=pci.bus_id --format=csv,noheader 2>/dev/null | sed -E 's/^[0-9A-Fa-f]+://; s/\.[0-9]+$//' | tr 'A-F' 'a-f')
    write_event "gpu_heat_alert" "{\"gpu_idx\":$idx,\"kind\":\"$kind\",\"temp\":$temp,\"fan\":\"$fan\"}"
    log "  HEAT ALERT ($kind): GPU $idx ${bus:+($bus) }${temp}°C, fan ${fan}%"
    if [[ "$kind" == "fan" ]]; then
        tg_send "🌡️ <b>$(hostname): GPU $idx fan not keeping up</b>
${name}${bus:+ (bus $bus)}: <b>${temp}°C</b> with fan at <b>${fan}%</b>.
Its fans aren't responding to heat — check that all of them spin (dead fan or loose fan cable). It will throttle and may drop off the bus."
    else
        tg_send "🌡️ <b>$(hostname): GPU $idx at ${temp}°C</b>
${name}${bus:+ (bus $bus)}, fan ${fan}% (alert ≥${GPU_TEMP_ALERT}°C). Check airflow / inlet temperature."
    fi
}

# Lean gpu_status refresh — same event check_gpus writes (power/temp/util/fan/
# proc + cpu_temp) but without the fault/count/alert work. Called every few
# minutes from the fast loop so the dashboard's per-GPU power/temp stay current
# instead of lagging the hourly cycle. Silent (no log spam).
snapshot_gpu_status() {
    local gpu_data
    gpu_data=$(nvidia-smi --query-gpu=index,name,temperature.gpu,power.draw,power.limit,fan.speed,utilization.gpu \
        --format=csv,noheader,nounits 2>/dev/null) || return
    local -A gpu_proc
    build_gpu_proc_map gpu_proc
    local gpu_json_arr="[" first=1 idx name temp power_draw power_limit fan util proc
    while IFS=',' read -r idx name temp power_draw power_limit fan util; do
        idx=$(echo "$idx" | xargs); name=$(echo "$name" | xargs)
        temp=$(echo "$temp" | xargs); power_draw=$(echo "$power_draw" | xargs)
        power_limit=$(echo "$power_limit" | xargs); fan=$(echo "$fan" | xargs); util=$(echo "$util" | xargs)
        proc="${gpu_proc[$idx]:-}"
        [[ $first -eq 0 ]] && gpu_json_arr+=","
        gpu_json_arr+="{\"idx\":$idx,\"name\":\"$name\",\"temp\":$temp,\"power_draw\":$power_draw,\"power_limit\":$power_limit,\"fan\":$fan,\"util\":$util,\"proc\":\"$proc\"}"
        first=0
        gpu_heat_alert "$idx" "$name" "$temp" "$fan"
    done <<< "$gpu_data"
    gpu_json_arr+="]"
    local cpu_field="" ct; ct=$(get_cpu_temp)
    [[ "$ct" =~ ^[0-9]+$ ]] && cpu_field=",\"cpu_temp\":$ct"
    write_event "gpu_status" "{\"gpus\":$gpu_json_arr$cpu_field}"
}

# ─────────────────────────────────────────────
# APC PDU power metering
# ─────────────────────────────────────────────
# Sample live load current from each configured PDU over SNMP, convert amps→watts
# (× PDU_VOLTAGE), integrate the elapsed interval into cumulative energy (kWh),
# and log a pdu_power event for the dashboard. No-ops silently when PDU_HOSTS is
# unset (only the hub rig configures it). The metered AP7811B exposes ONLY load
# current — no watt or kWh register — so all energy/cost here is derived.
pdu_poll() {
    [[ -z "$PDU_HOSTS" ]] && return
    if ! command -v snmpwalk >/dev/null 2>&1; then
        if [[ ! -f "$PDU_SNMP_WARNED_FILE" ]]; then
            log "PDU: snmpwalk not found — install net-snmp (apt install snmp) to meter PDU power. Skipping."
            touch "$PDU_SNMP_WARNED_FILE"
        fi
        return
    fi

    # Collect "host=tenthsOfAmps" pairs; SUM every row of the current column so a
    # 3-phase PDU (multiple rows) totals correctly. A host that doesn't answer is
    # dropped from this sample (its current is treated as absent, not zero-forever).
    local host raw sum pairs=""
    for host in ${PDU_HOSTS//,/ }; do
        [[ -z "$host" ]] && continue
        raw=$(snmpwalk -v"$PDU_SNMP_VERSION" -c "$PDU_SNMP_COMMUNITY" -Oqv -t 3 -r 1 \
              "$host" "$PDU_CURRENT_OID" 2>>"$LOG_FILE")
        if [[ -z "$raw" ]]; then
            if [[ ! -f "$PDU_SNMP_WARNED_FILE" ]]; then
                log "PDU: no SNMP response from $host (check IP / community / v$PDU_SNMP_VERSION). Skipping this sample."
                touch "$PDU_SNMP_WARNED_FILE"
            fi
            continue
        fi
        # Sum integer rows (tenths of amps). Non-numeric lines contribute 0.
        sum=$(awk '{v=$1+0; s+=v} END{print s+0}' <<< "$raw")
        pairs+="${host}=${sum};"
        rm -f "$PDU_SNMP_WARNED_FILE" 2>/dev/null   # clear the warned latch on success
    done
    [[ -z "$pairs" ]] && return

    # Math + energy integration + event write in python (float-safe, atomic state).
    local out
    out=$(python3 - "$PDU_STATE_FILE" "$JSONL_FILE" "$PDU_VOLTAGE" "$PDU_ENERGY_RATE" \
                    "$PDU_KWH_BASELINE" "$(hostname)" "$pairs" "$PDU_POLL_INTERVAL" <<'PYEOF' 2>>"$LOG_FILE"
import sys, os, time, json, datetime

state_f, jsonl, voltage, rate, baseline, host, pairs, poll_int = sys.argv[1:9]
voltage = float(voltage); rate = float(rate); baseline = float(baseline)
poll_int = float(poll_int)

readings, total_a = [], 0.0
for part in pairs.split(";"):
    if "=" not in part:
        continue
    h, v = part.split("=", 1)
    try:
        a = float(v) / 10.0            # tenths of amps -> amps
    except ValueError:
        continue
    w = a * voltage
    readings.append({"host": h, "amps": round(a, 1), "watts": round(w)})
    total_a += a
if not readings:
    sys.exit(0)
total_w = total_a * voltage

now = time.time()
cum, last = 0.0, now
if os.path.exists(state_f):
    try:
        parts = open(state_f).read().split()
        cum, last = float(parts[0]), float(parts[1])
    except Exception:
        cum, last = 0.0, now
dt = now - last
# Ignore absurd gaps (service restart, clock jump, long downtime) so a stale
# last-timestamp can't manufacture a huge energy spike. Fall back to one nominal
# poll interval's worth of accrual instead.
if dt <= 0 or dt > 3 * poll_int:
    dt = poll_int
kwh_int = total_w * dt / 3_600_000.0
cum += kwh_int

tmp = state_f + ".tmp"
with open(tmp, "w") as f:
    f.write("%f %f" % (cum, now))
os.replace(tmp, state_f)

ev = {
    "ts":   datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ"),
    "type": "pdu_power",
    "host": host,
    "amps": round(total_a, 1),
    "watts": round(total_w),
    "kwh_interval": round(kwh_int, 5),
    "cumulative_kwh": round(cum, 3),
    "cumulative_kwh_total": round(cum + baseline, 3),
    "rate": rate,
    "cost_interval": round(kwh_int * rate, 5),
    "pdus": readings,
}
with open(jsonl, "a") as f:
    f.write(json.dumps(ev) + "\n")
print("%d %.1f %.3f" % (round(total_w), total_a, cum + baseline))
PYEOF
)
    [[ -n "$out" ]] && log "PDU: ${out%% *}W  $(awk '{print $2}' <<<"$out")A  lifetime $(awk '{print $3}' <<<"$out") kWh (\$$(awk -v k="$(awk '{print $3}' <<<"$out")" -v r="$PDU_ENERGY_RATE" 'BEGIN{printf "%.2f", k*r}'))"
}

# ─────────────────────────────────────────────
# Tapo smart-plug power metering (for a rig NOT on the shared APC PDU)
# ─────────────────────────────────────────────
# A rig on its own regular outlet (e.g. Zappa3) can meter itself with a
# TP-Link Tapo P110/P115/P100 energy-monitoring plug instead of the shared
# APC PDU — set TAPO_HOST (+ TAPO_EMAIL/TAPO_PASSWORD, your TP-Link account)
# in THAT rig's own /etc/gpu_monitor.conf. This writes the same pdu_power
# event pdu_poll() does, tagged with this rig's own hostname, so multiple
# meters covering different hardware combine correctly on the dashboard
# (see combined.html's renderPower()) instead of needing a second panel.
# No-ops silently when TAPO_HOST is unset, exactly like PDU_HOSTS.
#   TAPO_HOST="192.168.1.x"      # the plug's local IP
#   TAPO_EMAIL="you@example.com"  # TP-Link account (local-auth handshake only)
#   TAPO_PASSWORD="..."
#   TAPO_ENERGY_RATE=0.25          # $/kWh — defaults to PDU_ENERGY_RATE if unset
#   TAPO_KWH_BASELINE=0             # seed lifetime kWh already consumed before now
TAPO_HOST="${TAPO_HOST:-}"
TAPO_EMAIL="${TAPO_EMAIL:-}"
TAPO_PASSWORD="${TAPO_PASSWORD:-}"
TAPO_ENERGY_RATE="${TAPO_ENERGY_RATE:-$PDU_ENERGY_RATE}"
TAPO_KWH_BASELINE="${TAPO_KWH_BASELINE:-0}"
TAPO_POLL_INTERVAL="${TAPO_POLL_INTERVAL:-300}"   # matches PDU_POLL_INTERVAL's default
TAPO_WARNED_FILE="/var/tmp/gpu_monitor_tapo_warned"
tapo_poll() {
    [[ -z "$TAPO_HOST" ]] && return
    if [[ -z "$TAPO_EMAIL" || -z "$TAPO_PASSWORD" ]]; then
        if [[ ! -f "$TAPO_WARNED_FILE" ]]; then
            log "TAPO: TAPO_HOST set but TAPO_EMAIL/TAPO_PASSWORD missing — skipping."
            touch "$TAPO_WARNED_FILE"
        fi
        return
    fi
    if ! python3 -c "import kasa" >/dev/null 2>&1; then
        if [[ ! -f "$TAPO_WARNED_FILE" ]]; then
            log "TAPO: python-kasa not installed — pip3 install python-kasa to meter this plug. Skipping."
            touch "$TAPO_WARNED_FILE"
        fi
        return
    fi
    local out
    # Credentials via environment, not argv (argv is readable by anyone via ps).
    out=$(TAPO_EMAIL="$TAPO_EMAIL" TAPO_PASSWORD="$TAPO_PASSWORD" \
          python3 "$(dirname "$0")/tapo-poll.py" --host "$TAPO_HOST" \
          --jsonl "$JSONL_FILE" --rig "$(hostname)" \
          --rate "$TAPO_ENERGY_RATE" --baseline-kwh "$TAPO_KWH_BASELINE" 2>&1)
    if [[ $? -ne 0 || -n "$out" ]]; then
        if [[ ! -f "$TAPO_WARNED_FILE" ]]; then
            log "TAPO: $out"
            touch "$TAPO_WARNED_FILE"
        fi
    else
        rm -f "$TAPO_WARNED_FILE" 2>/dev/null
    fi
}

# ─────────────────────────────────────────────
# Container runtime fault detection
# ─────────────────────────────────────────────
# A renter whose container cannot START or STOP looks, from the console, like
# nothing more than "the renter left quickly" -- the only visible trace is a
# short rental and a container in Exited(137). The host-side cause is invisible
# unless you go looking in dmesg and the docker journal, which nobody does
# unprompted. Confirmed live on zappa3 2026-09-16: two renters lost in two
# hours because AppArmor's docker-default profile was denying runc permission
# to deliver SIGTERM/SIGKILL into containers:
#
#   apparmor="DENIED" operation="signal" class="signal" profile="docker-default"
#     comm="runc" requested_mask="receive" denied_mask="receive" peer="runc"
#   kaalia_docker_shim did not terminate successfully: unable to signal init:
#     permission denied
#
# A stale docker-default profile was pinned in the kernel (AppArmor logged
# "same as current profile, skipping" when docker tried to reload it), and
# `systemctl restart docker` regenerated it. zappa3 is the fleet's only
# Ubuntu 26.04 / kernel 7.0 / Docker 29.x host, which is why only it was hit.
#
# These three patterns are host faults with no legitimate cause -- unlike a
# short rental, which is normal renter behaviour and would false-positive
# constantly. Alerts fire once per episode and a recovery message follows when
# a later cycle comes back clean, the same shape as the peer-down watcher.
CONTAINER_RUNTIME_ALERTS="${CONTAINER_RUNTIME_ALERTS:-1}"
CONTAINER_FAULT_SEQ_FILE="/var/tmp/gpu_monitor_container_fault_seq"
CONTAINER_FAULT_ACTIVE_FILE="/var/tmp/gpu_monitor_container_fault_active"

check_container_runtime_faults() {
    [[ "${CONTAINER_RUNTIME_ALERTS:-1}" == "1" ]] || return
    command -v docker >/dev/null 2>&1 || return

    local last_seq=0 cur_count
    [[ -f "$CONTAINER_FAULT_SEQ_FILE" ]] && last_seq=$(cat "$CONTAINER_FAULT_SEQ_FILE" 2>/dev/null || echo 0)
    [[ "$last_seq" =~ ^[0-9]+$ ]] || last_seq=0
    cur_count=$(dmesg 2>/dev/null | wc -l || echo 0)

    # dmesg was cleared (dmesg -C) or rotated -- restart the watermark rather
    # than re-reading the whole buffer and re-alerting on old events.
    (( cur_count < last_seq )) && last_seq=0

    local apparmor_hits=0
    if (( cur_count > last_seq )); then
        apparmor_hits=$(dmesg 2>/dev/null | tail -n +"$((last_seq + 1))" \
            | grep -cE 'apparmor="DENIED".*class="signal"' || true)
    fi
    echo "$cur_count" > "$CONTAINER_FAULT_SEQ_FILE"

    # Docker's own journal, over the window we just covered. Deliberately a
    # fixed lookback rather than a timestamp watermark: these errors repeat
    # while the condition holds, so a missed window self-corrects next cycle.
    local shim_hits=0 hc_hits=0
    if command -v journalctl >/dev/null 2>&1; then
        shim_hits=$(journalctl -u docker --since "${CHECK_INTERVAL:-3600} seconds ago" --no-pager 2>/dev/null \
            | grep -c 'unable to signal init' || true)
        hc_hits=$(journalctl -u docker --since "${CHECK_INTERVAL:-3600} seconds ago" --no-pager 2>/dev/null \
            | grep -c 'healthcheck failed fatally' || true)
    fi

    [[ "$apparmor_hits" =~ ^[0-9]+$ ]] || apparmor_hits=0
    [[ "$shim_hits"     =~ ^[0-9]+$ ]] || shim_hits=0
    [[ "$hc_hits"       =~ ^[0-9]+$ ]] || hc_hits=0
    local total=$(( apparmor_hits + shim_hits + hc_hits ))

    if (( total == 0 )); then
        if [[ -f "$CONTAINER_FAULT_ACTIVE_FILE" ]]; then
            rm -f "$CONTAINER_FAULT_ACTIVE_FILE"
            log "  CONTAINER RUNTIME: fault cleared — containers signalling normally again"
            tg_send "✅ <b>Container runtime recovered — $(hostname)</b>
No AppArmor signal denials or docker shim errors this cycle. Rentals should start and stop cleanly again."
        fi
        return
    fi

    # Already alerted and still broken -- log it, but don't re-page every cycle.
    if [[ -f "$CONTAINER_FAULT_ACTIVE_FILE" ]]; then
        log "  CONTAINER RUNTIME: still faulting (apparmor=$apparmor_hits shim=$shim_hits healthcheck=$hc_hits) — already alerted"
        return
    fi
    touch "$CONTAINER_FAULT_ACTIVE_FILE"

    log "  CONTAINER RUNTIME FAULT: apparmor-signal-denials=$apparmor_hits shim-signal-errors=$shim_hits fatal-healthchecks=$hc_hits"
    tg_send "🚨 <b>Container Runtime Fault — $(hostname)</b>
Renters' containers cannot be started or stopped cleanly. This looks like short rentals / renters leaving fast, but the cause is host-side.

AppArmor signal denials: <b>$apparmor_hits</b>
Docker shim signal errors: <b>$shim_hits</b>
Fatal healthchecks: <b>$hc_hits</b>

Most likely a stale <code>docker-default</code> AppArmor profile. Fix (safe while vacant):
<code>sudo systemctl restart docker</code>
Then confirm: <code>sudo dmesg | grep -cE 'apparmor.*DENIED.*signal'</code> → expect 0.
See TROUBLESHOOTING-CONTAINER-RUNTIME.md"
}

# ─────────────────────────────────────────────
# GPU fault detection (Xid / NVRM PCIe errors)
# ─────────────────────────────────────────────

# Tracks the dmesg sequence number seen last cycle to avoid re-alerting.
GPU_FAULT_LAST_SEQ_FILE="/var/tmp/gpu_monitor_fault_seq"
GPU_COUNT_STATE_FILE="/var/tmp/gpu_monitor_gpu_count"

# Tracks the last BMC SEL record ID (hex, e.g. "308") seen last cycle.
# Confirmed live 2026-09-01/02 on zappa2 (Tyan S8056GME): recurring "Critical
# Interrupt | PCI SERR" events auto-recover via the AC-power-restore policy
# within ~3-7min, so the box comes back up looking like a normal reboot --
# nothing else here would ever surface that a crash happened at all unless
# something reads the SEL directly. ipmitool sel elist is the only place
# these show up.
BMC_SEL_LAST_ID_FILE="/var/tmp/gpu_monitor_sel_last_id"

# Alert when GPUs silently vanish from PCIe (nvidia-smi reports fewer than expected).
# Called from check_gpus() with the actual detected count.
check_gpu_count() {
    local actual="$1"

    local expected=0
    if [[ "$EXPECTED_GPU_COUNT" -gt 0 ]]; then
        expected="$EXPECTED_GPU_COUNT"
    elif [[ -f "$GPU_COUNT_STATE_FILE" ]]; then
        expected=$(cat "$GPU_COUNT_STATE_FILE" 2>/dev/null || echo 0)
    fi

    if [[ "$expected" -eq 0 ]]; then
        echo "$actual" > "$GPU_COUNT_STATE_FILE"
        log "  GPU count baseline set: $actual GPU(s)"
        return
    fi

    if [[ "$actual" -lt "$expected" ]]; then
        local missing=$(( expected - actual ))
        log "  ⚠️ GPU COUNT MISMATCH: expected $expected, found $actual ($missing missing)"

        # Throttle to once per 4 hours so we don't spam every hourly cycle
        local alert_file="/var/tmp/gpu_count_alert"
        local now_ts last_ts=0
        now_ts=$(date +%s)
        [[ -f "$alert_file" ]] && last_ts=$(cat "$alert_file" 2>/dev/null || echo 0)
        if (( now_ts - last_ts > 14400 )); then
            local msg
            msg="GPU count dropped: expected ${expected}, found only ${actual} (${missing} GPU(s) missing from PCIe)"
            local escaped
            escaped=$(python3 -c "import json,sys; print(json.dumps(sys.argv[1]))" "$msg" 2>/dev/null || echo "\"$msg\"")
            write_event "gpu_fault" "{\"message\":${escaped},\"gpu_hint\":\"GPU_MISSING\"}"
            tg_send "🚨 <b>GPU(s) Missing — $(hostname)</b>
Expected: <b>${expected} GPUs</b>  |  Detected: <b>${actual} GPUs</b>
<b>${missing} GPU(s) disappeared from PCIe!</b>
Check dmesg for Xid/badf errors. Physical reboot may be required."
            echo "$now_ts" > "$alert_file"
        fi
    elif [[ "$actual" -gt "$expected" ]]; then
        log "  GPU count increased: $expected → $actual (updating baseline)"
        echo "$actual" > "$GPU_COUNT_STATE_FILE"
        rm -f "/var/tmp/gpu_count_alert" 2>/dev/null || true
    fi
}

check_gpu_faults() {
    # Read last seen dmesg sequence number (or 0 on first run)
    local last_seq=0
    [[ -f "$GPU_FAULT_LAST_SEQ_FILE" ]] && last_seq=$(cat "$GPU_FAULT_LAST_SEQ_FILE" 2>/dev/null || echo 0)

    # Grab dmesg with sequence numbers, filter to only new entries
    local new_faults
    new_faults=$(dmesg --notime --level=err,warn --facility=kern 2>/dev/null \
        | grep -iE "NVRM|Xid|badf[0-9a-f]{4}|gpu.*error|gpuHandleSanityCheck" \
        || true)

    # Also scan without level filter in case NVRM logs as info
    local nvrm_faults
    nvrm_faults=$(dmesg -T 2>/dev/null \
        | grep -iE "Xid \(|badf[0-9a-f]{4}|gpuHandleSanityCheck|NVRM:.*error|NVRM:.*fault|NVRM:.*GPU[0-9]" \
        | tail -20 \
        || true)

    # Save current dmesg line count as new watermark
    local cur_count
    cur_count=$(dmesg 2>/dev/null | wc -l || echo 0)

    # Only alert on lines beyond last watermark
    if [[ "$cur_count" -le "$last_seq" ]]; then
        echo "$cur_count" > "$GPU_FAULT_LAST_SEQ_FILE"
        return
    fi

    local new_lines
    new_lines=$(dmesg 2>/dev/null | tail -n +"$((last_seq + 1))" \
        | grep -iE "Xid \(|badf[0-9a-f]{4}|gpuHandleSanityCheck|NVRM:.*error|NVRM:.*fault|NVRM:.*GPU[0-9]" \
        || true)

    echo "$cur_count" > "$GPU_FAULT_LAST_SEQ_FILE"

    [[ -z "$new_lines" ]] && return

    log "  GPU FAULT DETECTED in dmesg:"
    local fault_count=0 first_fault="" all_gpu_hints=""
    while IFS= read -r fault_line; do
        [[ -z "$fault_line" ]] && continue
        log "    $fault_line"
        fault_count=$(( fault_count + 1 ))
        [[ -z "$first_fault" ]] && first_fault="$fault_line"

        local gpu_hint=""
        if echo "$fault_line" | grep -qiE "GPU([0-9]+)"; then
            gpu_hint=$(echo "$fault_line" | grep -oiE "GPU[0-9]+" | head -1)
            [[ "$all_gpu_hints" != *"$gpu_hint"* ]] && all_gpu_hints="${all_gpu_hints}${all_gpu_hints:+,}${gpu_hint}"
        fi

        local escaped
        escaped=$(echo "$fault_line" | python3 -c "import sys,json; print(json.dumps(sys.stdin.read().strip()))" 2>/dev/null || echo "\"$fault_line\"")
        write_event "gpu_fault" "{\"message\":${escaped},\"gpu_hint\":\"${gpu_hint}\"}"
    done <<< "$new_lines"

    # A wedged GPU can spew dozens of near-identical NVRM RPC-failure lines in
    # one burst (confirmed live 2026-08-17 on zappa1: ~50 lines in the same
    # second) -- sending one Telegram message per line drowns the channel and
    # makes the real signal easy to miss. Summarize into a single alert.
    [[ "$fault_count" -eq 0 ]] && return
    tg_send "⚠️ <b>GPU Fault — $(hostname)</b>
${all_gpu_hints:+GPU(s): <b>$all_gpu_hints</b>
}<b>${fault_count} new dmesg line(s)</b> since last check
<code>$(echo "$first_fault" | head -c 300)</code>"
}

# Watches the BMC's own System Event Log for hardware-level faults (PCI SERR,
# machine check exceptions, critical temperature) that fire and auto-recover
# faster than a human notices -- see BMC_SEL_LAST_ID_FILE comment above for
# why this exists. Requires ipmitool + local /dev/ipmi0 access (root); no-ops
# silently if ipmitool isn't installed so this is safe to ship to every rig
# regardless of BMC vendor.
check_bmc_sel_faults() {
    have ipmitool || return

    local last_id=""
    [[ -f "$BMC_SEL_LAST_ID_FILE" ]] && last_id=$(cat "$BMC_SEL_LAST_ID_FILE" 2>/dev/null || true)

    local sel_raw
    sel_raw=$(ipmitool sel elist 2>/dev/null) || { log "BMC SEL: ipmitool read failed"; return; }
    [[ -z "$sel_raw" ]] && return

    # Record ID is the first "|"-delimited field, e.g. " 307 | 09/02/2026 | ..."
    local newest_id
    newest_id=$(echo "$sel_raw" | tail -1 | awk -F'|' '{gsub(/ /,"",$1); print $1}')
    [[ -z "$newest_id" ]] && return

    # First run ever: just seed the watermark, don't alert on the entire
    # historical SEL (it can carry years of entries, including the bogus
    # 2003-dated ones this Tyan board logs from clock-not-yet-synced boots).
    if [[ -z "$last_id" ]]; then
        echo "$newest_id" > "$BMC_SEL_LAST_ID_FILE"
        return
    fi
    [[ "$newest_id" == "$last_id" ]] && return

    # New entries are everything after the last-seen record ID, filtered to
    # the fault types worth waking someone up for. Ignore benign lines like
    # "Timestamp Clock Sync" and normal ACPI power-state transitions.
    local new_entries
    new_entries=$(echo "$sel_raw" | awk -F'|' -v last="$last_id" '
        { rid=$1; gsub(/ /,"",rid) }
        found { print; next }
        rid == last { found=1 }
    ')
    [[ -z "$new_entries" ]] && new_entries="$sel_raw"   # last_id fell off the log (SEL wrapped) — scan everything visible

    local hw_faults
    hw_faults=$(echo "$new_entries" | grep -iE "PCI SERR|Machine Check|Uncorrectable|Critical.*going high|Critical.*Asserted" || true)

    echo "$newest_id" > "$BMC_SEL_LAST_ID_FILE"

    [[ -z "$hw_faults" ]] && return

    log "  BMC SEL HARDWARE FAULT DETECTED:"
    log "    $hw_faults"
    write_event "bmc_sel_fault" "{\"entries\":$(echo "$hw_faults" | python3 -c "import sys,json; print(json.dumps(sys.stdin.read().strip()))" 2>/dev/null || echo '""')}"

    tg_send "🚨 <b>BMC Hardware Fault — $(hostname)</b>
SEL logged a hardware-level event (PCI SERR / MCE / critical threshold) — this can crash the host even if it auto-recovers before anyone notices.
<code>$(echo "$hw_faults" | head -c 500)</code>"
}

check_kaalia_faults() {
    [[ ! -f "$KAALIA_LOG" ]] && return

    local cur_size
    cur_size=$(wc -c < "$KAALIA_LOG" 2>/dev/null || echo 0)

    # First run: set watermark to current end of file, skip historical content
    if [[ ! -f "$KAALIA_POS_FILE" ]]; then
        echo "$cur_size" > "$KAALIA_POS_FILE"
        log "  Kaalia fault monitor: watermark set to byte $cur_size (skipping history)"
        return
    fi

    local last_pos
    last_pos=$(cat "$KAALIA_POS_FILE" 2>/dev/null || echo 0)

    # Handle log rotation — file shrank
    [[ "$cur_size" -lt "$last_pos" ]] && last_pos=0

    # Nothing new
    if [[ "$cur_size" -le "$last_pos" ]]; then
        echo "$cur_size" > "$KAALIA_POS_FILE"
        return
    fi

    # Read only new bytes since last check
    local new_content
    new_content=$(tail -c +"$((last_pos + 1))" "$KAALIA_LOG" 2>/dev/null || true)
    echo "$cur_size" > "$KAALIA_POS_FILE"

    [[ -z "$new_content" ]] && return

    # Pre-filter: lines that match WATCH and are not suppressed
    local filtered
    filtered=$(echo "$new_content" \
        | grep -E "$KAALIA_WATCH_PAT" \
        | grep -Ev "$KAALIA_SUPPRESS_PAT" \
        || true)

    [[ -z "$filtered" ]] && return

    # --- GPU-HW faults → 🚨 alert ---
    local faults
    faults=$(echo "$filtered" | grep -E "$KAALIA_FAULT_PAT" || true)
    if [[ -n "$faults" ]]; then
        local fault_count first_fault
        fault_count=$(echo "$faults" | wc -l)
        first_fault=$(echo "$faults" | head -1)
        log "  ⚠️ Kaalia GPU fault(s): $fault_count new line(s)"
        log "    $first_fault"
        local escaped
        escaped=$(echo "$first_fault" | python3 -c "import sys,json; print(json.dumps(sys.stdin.read().strip()))" 2>/dev/null || echo "\"$first_fault\"")
        write_event "gpu_fault" "{\"message\":${escaped},\"gpu_hint\":\"KAALIA_FAULT\"}"
        tg_send "🚨 <b>Kaalia GPU Fault — $(hostname)</b>
<b>${fault_count} fault line(s)</b> in kaalia.log
<code>$(echo "$first_fault" | head -c 350)</code>"
    fi

    # --- Verification success → ✅ alert ---
    local verified
    verified=$(echo "$filtered" | grep -E "$KAALIA_VERIFY_PAT" | grep -Ev "[Ff]ail|[Ee]rror|null|skip|receiv" || true)
    if [[ -n "$verified" ]]; then
        local first_ver
        first_ver=$(echo "$verified" | head -1)
        log "  ✅ Kaalia verification success detected"
        log "    $first_ver"
        tg_send "✅ <b>Vast.ai Verification — $(hostname)</b>
<code>$(echo "$first_ver" | head -c 350)</code>"
    fi

    # --- Self-test instance created → 🧪 alert (once per instance) ---
    # kaalia.log shows dozens of repeated "cmd::Create( name: C.xxx ... self-test" lines
    # per test; dedupe on the instance ID so we alert exactly once.
    local st_instance
    st_instance=$(echo "$new_content" \
        | grep -oE 'cmd::Create\( name: (C\.[0-9]+)[^)]*self-test' \
        | grep -oE 'C\.[0-9]+' | head -1 || true)
    if [[ -n "$st_instance" ]]; then
        local last_instance=""
        [[ -f "$SELFTEST_LAST_INSTANCE_FILE" ]] && last_instance=$(cat "$SELFTEST_LAST_INSTANCE_FILE" 2>/dev/null || true)
        if [[ "$st_instance" != "$last_instance" ]]; then
            echo "$st_instance" > "$SELFTEST_LAST_INSTANCE_FILE"
            log "  🧪 Vast.ai self-test instance created: $st_instance"
            write_event "selftest_start" "{\"instance\":\"$st_instance\"}"
            tg_send "🧪 <b>Vast.ai Self-Test Started — $(hostname)</b>
Instance <code>$st_instance</code> launched by Vast. Result alert follows when it finishes."
        fi
    fi
}

# Watch self_test.log for verdicts (PASSED/FAILED). Results are written here,
# not to kaalia.log, so the kaalia watcher alone never sees them.
check_selftest_log() {
    [[ ! -f "$SELFTEST_LOG" ]] && return

    local cur_size
    cur_size=$(wc -c < "$SELFTEST_LOG" 2>/dev/null || echo 0)

    # First run: skip history
    if [[ ! -f "$SELFTEST_POS_FILE" ]]; then
        echo "$cur_size" > "$SELFTEST_POS_FILE"
        log "  Self-test monitor: watermark set to byte $cur_size (skipping history)"
        return
    fi

    local last_pos
    last_pos=$(cat "$SELFTEST_POS_FILE" 2>/dev/null || echo 0)
    [[ "$cur_size" -lt "$last_pos" ]] && last_pos=0
    if [[ "$cur_size" -le "$last_pos" ]]; then
        echo "$cur_size" > "$SELFTEST_POS_FILE"
        return
    fi

    local new_content
    new_content=$(tail -c +"$((last_pos + 1))" "$SELFTEST_LOG" 2>/dev/null || true)
    echo "$cur_size" > "$SELFTEST_POS_FILE"
    [[ -z "$new_content" ]] && return

    if echo "$new_content" | grep -q "Self-test PASSED"; then
        log "  🧪✅ Self-test PASSED"
        write_event "selftest_result" "{\"result\":\"passed\"}"
        tg_send "🧪✅ <b>Vast.ai Self-Test PASSED — $(hostname)</b>
All tests completed successfully. Verification should progress."
    elif echo "$new_content" | grep -qE "Self-test FAILED|Self-test exit code: [^0]"; then
        local detail
        detail=$(echo "$new_content" | grep -E "Self-test FAILED|Self-test exit code:|ERROR|error" | head -2 || true)
        log "  🧪❌ Self-test FAILED"
        write_event "selftest_result" "{\"result\":\"failed\"}"
        tg_send "🧪❌ <b>Vast.ai Self-Test FAILED — $(hostname)</b>
<code>$(echo "$detail" | head -c 350)</code>"
    elif echo "$new_content" | grep -q "Starting self-test"; then
        log "  🧪 Self-test starting (self_test.log)"
    fi
}

# ─────────────────────────────────────────────
# Vast.ai rental monitoring
# ─────────────────────────────────────────────

# On startup: backfill rental_start events for any currently RENTED machine
# not yet in the JSONL log (handles monitor installed mid-rental).
# Uses /machines/ endpoint (host view) — rented=True means someone is renting your GPU.
vastai_init_state() {
    [[ -z "$VASTAI_API_KEY" ]] && return

    log "VAST.AI INIT: checking machines for active rentals..."

    local response tmpfile slots_tmpfile
    response=$(vastai_get "$VASTAI_API/machines/") || {
        log "VAST.AI INIT: API call failed — skipping startup scan"
        return
    }

    tmpfile=$(mktemp)
    echo "$response" > "$tmpfile"

    slots_tmpfile=$(mktemp)
    vastai_fetch_gpu_slots > "$slots_tmpfile"

    # Running contract ids (C.<id> containers), so the backfill can price
    # only the contracts that are actually running.
    local running_cids
    running_cids=$(docker ps --format '{{.Names}}' 2>/dev/null \
        | sed -nE 's/^C\.([0-9]+)$/\1/p' | paste -sd, -)

    VASTAI_API_KEY="$VASTAI_API_KEY" python3 - "$tmpfile" "$JSONL_FILE" "$slots_tmpfile" \
        "$MAX_RENTAL_DAYS" "$running_cids" <<'PYEOF' 2>/dev/null >> "$LOG_FILE" || true
import sys, json, datetime, socket, glob, re, os, urllib.request, urllib.parse

tmpf, jsonl, slots_f = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    max_rental_days = int(sys.argv[4])
except Exception:
    max_rental_days = 5
running_cids = set(x for x in (sys.argv[5] if len(sys.argv) > 5 else '').split(',') if x)

def contract_total(mid):
    """(total $/hr, GPU count) of this machine's running contracts, from
    GET /api/v0/machines/{id}/contracts/ (gpu_price_dph is per GPU), or None."""
    key = os.environ.get('VASTAI_API_KEY', '')
    if not key or not running_cids:
        return None
    url = ('https://console.vast.ai/api/v0/machines/%s/contracts/?api_key=%s'
           % (urllib.parse.quote(mid), urllib.parse.quote(key)))
    req = urllib.request.Request(url, headers={'Authorization': 'Bearer ' + key})
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            cs = json.load(r).get('contracts') or []
    except Exception:
        return None
    total, gpus = 0.0, 0
    for c in cs:
        if str(c.get('contract_id')) not in running_cids:
            continue
        n = int(c.get('num_gpus') or 0)
        total += float(c.get('gpu_price_dph') or 0) * max(n, 1)
        gpus += n
    return (total, gpus) if total > 0 else None

def get_instance_image(instance_id):
    if not instance_id:
        return ''
    pattern = re.compile(r'name: C\.' + re.escape(str(instance_id)) + r'  base_image_: (\S+)')
    last = ''
    for path in glob.glob('/var/lib/vastai_kaalia/kaalia.log*'):
        try:
            with open(path, errors='ignore') as f:
                for line in f:
                    m = pattern.search(line)
                    if m:
                        last = m.group(1)
        except Exception:
            pass
    return last

def classify_workload(image):
    img = (image or '').lower()
    if not img:
        return 'unknown'
    if 'self-test' in img:
        return 'selftest'
    if any(k in img for k in ('miner', 'srbminer', 'xmrig', 'nbminer', 't-rex', 'phoenixminer', 'lolminer', 'gminer', 'teamredminer', 'matador', 'wildrig', 'tsc-engine', 'tensorcash')):
        return 'mining'
    if any(k in img for k in ('hashcat', 'hcxdump', 'hcxtools', 'johntheripper', 'john-the-ripper')):
        return 'cracking'
    if any(k in img for k in ('jupyter', 'linux-desktop', 'vscode', 'desktop', 'vnc')):
        return 'desktop'
    if any(k in img for k in ('llama', 'vllm', 'ollama', 'text-generation', 'tgi', 'triton', 'comfyui', 'stable-diffusion', 'automatic1111')):
        return 'inference'
    if any(k in img for k in ('pytorch', 'tensorflow', 'axolotl', 'unsloth', 'deepspeed', 'train')):
        return 'training'
    return 'unknown'

try:
    with open(tmpf) as f:
        data = json.load(f)
except Exception as e:
    print(f"[INIT] JSON parse error: {e}")
    sys.exit(0)

try:
    with open(slots_f) as f:
        slots_by_machine = json.load(f)
except Exception:
    slots_by_machine = {}

machines = data.get('machines', [])

# Track machines with an OPEN rental (rental_start not yet followed by rental_end)
open_rentals = set()
try:
    with open(jsonl) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                ev = json.loads(line)
                mid = str(ev.get('machine_id', ev.get('instance_id', '')))
                if ev.get('type') == 'rental_start':
                    open_rentals.add(mid)
                elif ev.get('type') == 'rental_end':
                    open_rentals.discard(mid)
            except Exception:
                pass
except FileNotFoundError:
    pass

count = 0
now_str = datetime.datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%SZ')

# Reconcile stale open rentals: a machine-level rental_start with no
# matching rental_end, for a machine that /machines/ now reports as NOT
# rented (or that no longer belongs to this host at all). Without this,
# a rental_end that never got written (e.g. a monitor restart/gap that
# missed the transition) leaves that machine_id in open_rentals forever —
# every future startup just prints "already has open rental — skipping"
# and the record can never be corrected or used for history/analytics.
# This is a best-effort correction (we don't know the real end time), so
# it's tagged 'reconciled_stale' rather than a normal 'ended'/'gone'.
hn = socket.gethostname()
currently_rented = {}
for m in machines:
    if m.get('hostname', '') != hn:
        continue
    mid = str(m.get('id', ''))
    if not mid:
        continue
    r = m.get('rented', False)
    if int(m.get('current_rentals_resident', 0) or 0) > 0:
        r = True
    if int(m.get('current_rentals_running', 0) or 0) > 0:
        r = True
    if int(m.get('num_running_instances', 0) or 0) > 0:
        r = True
    currently_rented[mid] = r

for mid in sorted(open_rentals):
    if currently_rented.get(mid) is True:
        continue
    event = {
        'ts':          now_str,
        'type':        'rental_end',
        'host':        hn,
        'machine_id':  mid,
        'instance_id': mid,
        'gpus':        '',
        'rate':        '',
        'status':      'reconciled_stale',
    }
    with open(jsonl, 'a') as f:
        f.write(json.dumps(event) + '\n')
    print(f"[INIT] Closed stale open rental: machine {mid} has no matching rental_end and is not currently rented — wrote reconciled_stale rental_end")
    open_rentals.discard(mid)

for m in machines:
    mid      = str(m.get('id', ''))
    # Only manage machines that belong to this rig (by hostname)
    if m.get('hostname', '') != socket.gethostname():
        continue
    rented   = m.get('rented', False)
    # current_rentals_resident is the reliable field; rented field can be stale
    if int(m.get('current_rentals_resident', 0) or 0) > 0:
        rented = True
    # current_rentals_running is the reliable "a contract is running" signal
    # (num_running_instances isn't returned by the /machines/ API at all). This
    # catches D-type background jobs that don't always register as resident.
    if int(m.get('current_rentals_running', 0) or 0) > 0:
        rented = True
    if int(m.get('num_running_instances', 0) or 0) > 0:
        rented = True
    gpu_name = m.get('gpu_name', 'unknown')
    num_gpus = m.get('num_gpus', 0)
    cur_bid  = float(m.get('listed_gpu_cost') or m.get('min_bid_price', m.get('min_bid', 0)) or 0)
    earn_hour = float(m.get('earn_hour') or 0)

    # Prefer the actual total $/hr being earned (sum of rented instances' real
    # dph_total) over the per-GPU listed price — otherwise a partial rental
    # (e.g. 4 of 8 GPUs) gets backfilled at the single-GPU rate and the
    # dashboard's revenue math undercounts by the number of GPUs rented.
    rented_slots = [s for s in slots_by_machine.get(mid, {}).values() if s.get('instance_id')]
    occ_count = sum(1 for c in (m.get('gpu_occupancy', '') or '').split() if c != 'x')
    ct = contract_total(mid) if (rented and not rented_slots) else None
    if rented_slots:
        cur_bid = sum(float(s.get('rate', 0) or 0) for s in rented_slots)
    elif ct:
        # The running contracts' own prices. Preferred over earn_hour, which
        # is a trailing 24h average: after zappa2's 2026-11-02 power outage it
        # backfilled $3.235/hr "8x RTX 5090" with only 2 GPUs still rented.
        cur_bid = ct[0]
    elif earn_hour > 0 and not occ_count:
        # No /instances/ match at all — typical for a Dedicated (D-type)
        # background contract, invisible to that endpoint. earn_hour is
        # /machines/'s own live per-machine rate; confirmed 2026-07-18
        # (machine 143953) to match the account console's real "Avg earnings"
        # almost exactly — this is exactly the case that used to backfill a
        # stale/wrong rate from the listed price below.
        cur_bid = earn_hour
    elif rented:
        # Weakest fallback: no /instances/ match AND no earn_hour data yet.
        # listed_gpu_cost/min_bid_price are PER-GPU (Vast's console labels
        # them "$/GPU") — multiply by the actually-rented GPU count (from
        # gpu_occupancy; num_gpus if missing) so this is a correct TOTAL,
        # not an understated per-GPU rate on a multi-GPU machine.
        occ_chars = (m.get('gpu_occupancy', '') or '').split()
        # Only 'x' counts as free -- see the pricing loop's free_count calc
        # for why (an 'I'/transitional GPU already has a renter, confirmed
        # live 2026-07-29).
        occ_count = sum(1 for c in occ_chars if c != 'x') or int(num_gpus or 1)
        cur_bid = cur_bid * occ_count

    if not mid or not rented:
        continue

    if mid in open_rentals:
        print(f"[INIT] Machine {mid} already has open rental — skipping")
        continue

    # If min_bid_price is 0, try to get rate from last price_change event in the log
    if cur_bid <= 0:
        try:
            with open(jsonl) as ff:
                for ll in ff:
                    try:
                        evv = json.loads(ll.strip())
                        if evv.get('type') == 'price_change' and str(evv.get('machine_id', '')) == mid:
                            p = float(evv.get('new_price', 0) or 0)
                            if p > 0:
                                cur_bid = p
                    except Exception:
                        pass
        except Exception:
            pass

    if cur_bid <= 0:
        print(f"[INIT] Machine {mid}: rate unknown, skipping backfill (will retry next cycle)")
        continue

    real_iid = rented_slots[0]['instance_id'] if rented_slots else ''
    image = get_instance_image(real_iid)
    workload_type = classify_workload(image)

    # Report GPUs actually rented, not the machine total — a partial rental
    # (4 of 8) should read "4x RTX 5090", matching the live vastai_check() path.
    rented_count = (len(rented_slots) if rented_slots
                    else (ct[1] if ct and ct[1] else (occ_count or num_gpus)))
    gpus_str = f'{rented_count}x {gpu_name}'

    # end_date is /machines/'s own real contract-end timestamp; confirmed
    # 2026-07-18 (machine 143953) to match the account console's "Contract
    # end" exactly. Prefer it over the max_rental_days guess whenever present.
    end_date_raw = m.get('end_date')
    expire_source = 'estimated'
    expire_date = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=max_rental_days)).strftime('%Y-%m-%d')
    if end_date_raw:
        try:
            expire_date = datetime.datetime.fromtimestamp(float(end_date_raw), tz=datetime.timezone.utc).strftime('%Y-%m-%d')
            expire_source = 'vast_api'
        except Exception:
            pass

    event = {
        'ts':              now_str,
        'type':            'rental_start',
        'host':            socket.gethostname(),
        'machine_id':      mid,
        'instance_id':     mid,
        'real_instance_id': real_iid,
        'gpus':            gpus_str,
        'rate':            f'${cur_bid:.3f}/hr',
        'status':          'running',
        'backfilled':      True,
        'image':           image,
        'workload_type':   workload_type,
        'expire_date':     expire_date,
        'expire_date_source': expire_source,
    }
    with open(jsonl, 'a') as f:
        f.write(json.dumps(event) + '\n')
    print(f"[INIT] Backfilled rental_start: machine {mid} ({gpus_str} @ ${cur_bid:.3f}/hr, {workload_type}: {image or 'unknown'})")
    count += 1

if not count:
    print("[INIT] No backfill needed — no newly rented machines")
PYEOF

    # Per-instance (C.*) tracking — seed it at startup too, same as the
    # machine-level backfill above, so instance records exist from boot
    # instead of only appearing once the first rented-state change fires.
    # Reuses the slots fetch already made above (slots_tmpfile) — no extra call.
    vastai_track_instances "$(cat "$slots_tmpfile" 2>/dev/null || echo '{}')" "$tmpfile"

    rm -f "$tmpfile" "$slots_tmpfile"
}

# Pull REAL host earnings from Vast's billing API and write accurate per-day
# daily_earnings events for THIS rig's machine(s) — the source of truth. The
# rental-based estimate undercounts D-type background contracts (hashcat/mining),
# so those numbers were always low; this replaces them with Vast's own figures.
#
# Endpoint (from the vastai CLI `show earnings`):
#   GET /api/v0/users/me/machine-earnings?owner=me&sday=&eday=&machid=&api_key=
#   sday/eday are epoch DAYS (unix_seconds / 86400). Response has per_day[] with
#   {day, gpu_earn, sto_earn, bwu_earn, bwd_earn}.
# Scoped per-rig by machid so each rig logs only its own machine(s); the combined
# dashboard sums across rigs (no double counting). Idempotent: only appends a day
# when its total changes, and the dashboard keeps the newest per (date, machine).
vastai_sync_earnings() {
    [[ -z "$VASTAI_API_KEY" ]] && return
    { [[ -f "$MACHINES_CACHE_FILE" ]] && grep -q '"machines"' "$MACHINES_CACHE_FILE" 2>/dev/null; } || return

    local machids
    machids=$(python3 - "$MACHINES_CACHE_FILE" <<'PYEOF' 2>/dev/null
import sys, json, socket
try: d = json.load(open(sys.argv[1]))
except Exception: sys.exit(0)
hn = socket.gethostname()
ids = []
for m in d.get('machines', []):
    if m.get('hostname', '') == hn:
        mid = m.get('id', m.get('machine_id'))
        if mid is not None: ids.append(str(mid))
print(" ".join(sorted(set(ids))))
PYEOF
)
    if [[ -z "$machids" ]]; then
        log "[EARNINGS] no Vast machine matches hostname $(hostname); skipping earnings sync"
        return
    fi

    # Pull per-day, per-MACHINE earnings for THIS rig only. The API's per_day
    # array is ACCOUNT-WIDE (machid does not filter it), so reading it made every
    # rig log the same account total and the combined view triple-counted. Instead
    # query one day at a time and read per_machine — the only per-machine
    # breakdown — keeping just our own machine(s). Idempotent: refreshes the last
    # 3 days each run and backfills older days once. src_ver=2 marks the corrected
    # per-machine entries; older account-wide entries are re-queried and replaced.
    local days
    days="${EARNINGS_SYNC_DAYS:-60}"
    python3 - "$JSONL_FILE" "$(hostname)" "$VASTAI_API_KEY" "$machids" "$days" <<'PYEOF' 2>>"$LOG_FILE"
import sys, json, time, datetime, subprocess
jsonl, host, apikey, machids_s, days_s = sys.argv[1:6]
machids = set(machids_s.split())
days = int(float(days_s))
base = "https://console.vast.ai"

# API-sourced daily_earnings already stored for this host. Deliberately
# does NOT require a specific src_ver: the write format has changed more
# than once (src_ver 2 -> 3, and older entries have no src_ver/source field
# at all), and requiring the latest version here silently invalidated every
# prior day's entry on each format bump — the "have" cache came up empty for
# history that was already correct, so every bump triggered a full re-fetch
# of the whole EARNINGS_SYNC_DAYS window and re-appended it, which is almost
# certainly how the doubled/tripled entries that necessitated purge-earnings
# happened in the first place. There's only one writer of daily_earnings
# events and it's always real Vast API data regardless of format version, so
# any entry for this (host, date) counts as "have."
have = {}
try:
    for line in open(jsonl, errors='replace'):
        try: e = json.loads(line)
        except Exception: continue
        if (e.get('type') == 'daily_earnings' and e.get('source') in ('vast_api', None)
                and e.get('host') == host):
            have[e.get('date')] = float(e.get('total', 0) or 0)
except FileNotFoundError:
    pass

today = datetime.datetime.utcnow().date()
todo = []
for i in range(days):
    d = today - datetime.timedelta(days=i)
    if i < 3 or d.strftime('%Y-%m-%d') not in have:   # last 3 days always; backfill the rest once
        todo.append(d)
todo.sort()

def fetch_day(d, mid):
    s = datetime.datetime(d.year, d.month, d.day, tzinfo=datetime.timezone.utc).timestamp()
    # Single-day window [00:00:00, 23:59:59] of day d, in epoch-days. eday is
    # INCLUSIVE, so using next midnight (s+86400) pulls day d+1 in too and every
    # day gets double-counted — end at 23:59:59 instead. Need 6 decimals or
    # 23:59:59 rounds back up to the next whole day.
    sday = s / 86400.0
    eday = (s + 86399) / 86400.0
    url = (f"{base}/api/v0/users/me/machine-earnings/?owner=me"
           f"&sday={sday:.6f}&eday={eday:.6f}&machid={mid}&api_key={apikey}")
    for attempt in range(3):
        try:
            out = subprocess.run(["curl", "-sL", "--max-time", "30", "-w", "__HTTP__%{http_code}", url],
                                 capture_output=True, text=True, timeout=45).stdout
        except Exception:
            return None
        code = out.rsplit("__HTTP__", 1)[-1].strip() if "__HTTP__" in out else ""
        body = out.rsplit("__HTTP__", 1)[0]
        if code == "200":
            try: return json.loads(body)
            except Exception: return None
        if code == "429":
            time.sleep((attempt + 1) * 3); continue
        print(f"[EARNINGS] {d} machine {mid}: HTTP {code} — {body[:100]}")
        return None
    return None

nowts = datetime.datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%SZ')
mids = machids_s.replace(' ', ',')
written = 0
first = True
# Append+flush each day as it's fetched so a restart mid-backfill keeps its
# progress (the batch-at-end approach lost everything on interruption).
f = open(jsonl, 'a')
try:
    for d in todo:
        ds = d.strftime('%Y-%m-%d')
        tot, got = 0.0, False
        for mid in sorted(machids):
            if not first: time.sleep(3)      # rate-limit spacing (endpoint threshold ~2s)
            first = False
            data = fetch_day(d, mid)
            if not data: continue
            for m in (data.get('per_machine') or []):
                if str(m.get('machine_id')) in machids:
                    tot += sum(float(m.get(k, 0) or 0) for k in ('gpu_earn','sto_earn','bwu_earn','bwd_earn'))
                    got = True
        if not got: continue
        tot = round(tot, 4)
        if abs(have.get(ds, -1.0) - tot) < 0.005:   # unchanged since last sync
            have[ds] = tot
            continue
        f.write(json.dumps({"ts": nowts, "type": "daily_earnings", "host": host,
                            "date": ds, "total": tot, "machine_id": mids,
                            "source": "vast_api", "src_ver": 3}) + "\n")
        f.flush()
        have[ds] = tot
        written += 1
finally:
    f.close()
# have now covers every day this host has ever synced (up to EARNINGS_SYNC_DAYS
# back) — sum it for the real running total, not just the days queried THIS
# run (which shrinks to ~3 days once the backfill is done, and printing that
# partial sum as "total" made it look like revenue was swinging wildly).
print(f"[EARNINGS] Vast API sync ({host} machids {mids}): queried {len(todo)} day(s), wrote {written}, {len(have)}-day running total ${sum(have.values()):.2f}")
PYEOF
}

# Fetch per-GPU rental slot assignments from instances API.
# Returns JSON: {"<machine_id>": {"<gpu_idx>": {"instance_id":"C.x","rate":0.42}, ...}}
vastai_fetch_gpu_slots() {
    local raw
    # Try cloud then console — instances endpoint works with API key auth
    for base in "https://console.vast.ai" "https://cloud.vast.ai"; do
        raw=$(curl -sf -H "Authorization: Bearer ${VASTAI_API_KEY}" \
            "${base}/api/v0/instances/?api_key=${VASTAI_API_KEY}" 2>/dev/null || true)
        [[ -n "$raw" ]] && break
    done
    [[ -z "$raw" ]] && echo "{}" && return

    python3 -c "
import json, sys, socket
try:
    data = json.loads(sys.stdin.read())
    hn = socket.gethostname()
    instances = data.get('instances', data if isinstance(data, list) else [])
    result = {}
    for inst in instances:
        mid = str(inst.get('machine_id', inst.get('machine', '')))
        if not mid:
            continue
        # gpu_ids is a list of GPU slot indices used by this instance
        gpu_ids = inst.get('gpu_ids', inst.get('gpus', []))
        if not gpu_ids:
            # Fall back: assume starts at slot 0 for num_gpus count
            n = int(inst.get('num_gpus', 1) or 1)
            gpu_ids = list(range(n))
        rate = float(inst.get('dph_total', inst.get('dph_base', 0)) or 0)
        iid  = str(inst.get('id', ''))
        # A transitional/terminating instance (confirmed live 2026-08-06: a
        # customer replaced one container with another on the same machine)
        # can appear in /instances/ with a literal id of 0 rather than being
        # absent entirely. The string zero is non-empty, so every downstream
        # truthiness check was treating it as a REAL instance id, poisoning
        # real_instance_id/rate with a bogus value and skipping the retry and
        # fallback chain that exists specifically to avoid that. Reject it
        # here so it is dropped to unresolved instead, same as a slot with no
        # instances match at all.
        if iid in ('', '0'):
            continue
        if mid not in result:
            result[mid] = {}
        for g in gpu_ids:
            result[mid][str(g)] = {'instance_id': iid, 'rate': round(rate / max(len(gpu_ids),1), 4)}
    print(json.dumps(result))
except Exception as e:
    import sys as _s; _s.stderr.write(str(e)+'\n')
    print('{}')
" <<< "$raw" 2>/dev/null || echo "{}"
}

# Look up the Docker image an instance is running, from vastai_kaalia's own
# create-container log lines (same source vast-activity uses). Best-effort —
# kaalia.log rotates, so older instances may not be found.
get_instance_image() {
    local instance_id="$1"
    [[ -z "$instance_id" ]] && return
    grep -ahoE "name: C\.${instance_id}  base_image_: [^ ]+" \
        /var/lib/vastai_kaalia/kaalia.log* 2>/dev/null \
        | tail -1 \
        | sed -E 's/.*base_image_: //'
}

# Fallback for D-type dedicated contracts that Vast's own /instances/ API has
# no record of at all (confirmed live 2026-08-06, machine 138419: docker ps
# clearly showed a running "C.46992807" container, but /instances/ never
# returned a matching entry -- not the transitional "id 0" case, a genuine
# total absence, so no retry against that same endpoint can ever help).
# gpu_monitor.sh runs directly on the host, so it can see the real running
# container the API can't -- prints "<instance_id> <image>" for the single
# vastai-managed container running right now, or nothing if zero or more
# than one is running (ambiguous which maps to which machine, so refuse to
# guess rather than attribute the wrong rental's container).
docker_running_instance() {
    if ! command -v docker >/dev/null 2>&1; then
        log "  docker ps fallback: docker command not found"
        return
    fi
    local raw out
    raw=$(docker ps --format '{{.Names}}\t{{.Image}}' 2>&1)
    if [[ $? -ne 0 ]]; then
        log "  docker ps fallback: docker ps failed -- ${raw:0:200}"
        return
    fi
    out=$(grep -E '^C\.[0-9]+\s' <<< "$raw")
    if [[ -z "$out" ]]; then
        log "  docker ps fallback: no C.<id>-named container running -- raw: ${raw:0:200}"
        return
    fi
    if [[ $(wc -l <<< "$out") -ne 1 ]]; then
        log "  docker ps fallback: found $(wc -l <<< "$out") matching containers, need exactly 1 -- ${out:0:200}"
        return
    fi
    local name image
    IFS=$'\t' read -r name image <<< "$out"
    echo "${name#C.} $image"
}

# Like docker_running_instance() but returns ALL currently-running C.<id>
# containers (one "iid<TAB>image" per line) instead of bailing when more
# than one is active. Needed on multi-GPU boxes where several renters can
# be running simultaneously -- the single-container version above always
# returns nothing in that case, which is normal there but useless for
# detecting handoffs on an 8-GPU rig.
docker_running_instances() {
    if ! command -v docker >/dev/null 2>&1; then
        return
    fi
    local raw
    raw=$(docker ps --format '{{.Names}}\t{{.Image}}' 2>/dev/null) || return
    grep -E '^C\.[0-9]+\s' <<< "$raw" | while IFS=$'\t' read -r name image; do
        [[ -n "$name" ]] && printf '%s\t%s\n' "${name#C.}" "$image"
    done
}

# Which GPUs each running C.<id> contract container holds, from docker
# inspect. Prints JSON {"<iid>": {"gpus": [idx, ...], "created": epoch,
# "disk_gb": n|null}}, or {} if docker is unavailable. The container is
# created when the contract starts, so "created" is the contract start (a
# stop/resume keeps the same container). GPUs come from the container's
# DeviceRequests, then NVIDIA_VISIBLE_DEVICES, then /dev/nvidiaN device
# mounts; UUIDs and device minors are mapped to nvidia-smi indices.
docker_gpu_contracts() {
    command -v docker >/dev/null 2>&1 || { echo "{}"; return; }
    local names
    names=$(docker ps --format '{{.Names}}' 2>/dev/null | grep -E '^C\.[0-9]+$')
    [[ -z "$names" ]] && { echo "{}"; return; }
    # shellcheck disable=SC2086
    docker inspect $names 2>/dev/null | python3 -c '
import json, sys, re, glob, datetime
smi = sys.argv[1]
by_uuid, by_bus = {}, {}
for line in smi.splitlines():
    p = [x.strip() for x in line.split(",")]
    if len(p) >= 3 and p[0].isdigit():
        by_uuid[p[1].upper()] = int(p[0])
        by_bus[p[2].lower()[-12:]] = int(p[0])
by_minor = {}
for f in glob.glob("/proc/driver/nvidia/gpus/*/information"):
    bus = f.split("/")[-2].lower()[-12:]
    m = re.search(r"Device Minor:\s*(\d+)", open(f).read())
    if m and bus in by_bus:
        by_minor[int(m.group(1))] = by_bus[bus]
def idx(v):
    v = str(v).strip()
    if v.isdigit():
        return int(v)
    return by_uuid.get(v.upper())
out = {}
for c in json.load(sys.stdin):
    iid = c.get("Name", "").lstrip("/")[2:]
    hc = c.get("HostConfig") or {}
    ids = []
    for r in hc.get("DeviceRequests") or []:
        ids += r.get("DeviceIDs") or []
    if not ids:
        for e in (c.get("Config") or {}).get("Env") or []:
            if e.startswith("NVIDIA_VISIBLE_DEVICES="):
                ids = e.split("=", 1)[1].split(",")
    gpus = [idx(v) for v in ids if str(v).strip() not in ("all", "none", "void", "")]
    if not ids:
        for d in hc.get("Devices") or []:
            m = re.fullmatch(r"/dev/nvidia(\d+)", d.get("PathOnHost", ""))
            if m:
                gpus.append(by_minor.get(int(m.group(1)), int(m.group(1))))
    gpus = sorted({g for g in gpus if g is not None})
    try:
        created = int(datetime.datetime.strptime(c["Created"][:19], "%Y-%m-%dT%H:%M:%S")
                      .replace(tzinfo=datetime.timezone.utc).timestamp())
    except Exception:
        created = None
    size = str((hc.get("StorageOpt") or {}).get("size", ""))
    m = re.fullmatch(r"(\d+(?:\.\d+)?)\s*([GgMmTt])?[Bb]?", size)
    disk = None
    if m:
        disk = float(m.group(1)) * {"t": 1024, "g": 1, "m": 1 / 1024}.get((m.group(2) or "g").lower(), 1)
        disk = round(disk, 1)
    if iid.isdigit() and gpus:
        out[iid] = {"gpus": gpus, "created": created, "disk_gb": disk}
print(json.dumps(out))
' "$(nvidia-smi --query-gpu=index,uuid,pci.bus_id --format=csv,noheader 2>/dev/null)" 2>/dev/null || echo "{}"
}

# Classify a Docker image string into a coarse workload bucket for the
# rental-analysis dashboard. Vast.ai does not expose renter identity, so
# image name is the only signal available for "what's this rental doing".
classify_workload() {
    local image="${1,,}"
    [[ -z "$image" ]] && { echo "unknown"; return; }
    case "$image" in
        *self-test*)                                                  echo "selftest" ;;
        *miner*|*srbminer*|*xmrig*|*nbminer*|*t-rex*|*phoenixminer*|*lolminer*|*gminer*|*teamredminer*|*matador*|*wildrig*|*tsc-engine*|*tensorcash*) echo "mining" ;;
        *hashcat*|*hcxdump*|*hcxtools*|*johntheripper*|*john-the-ripper*) echo "cracking" ;;
        *jupyter*|*linux-desktop*|*vscode*|*desktop*|*vnc*)            echo "desktop" ;;
        *llama*|*vllm*|*ollama*|*text-generation*|*tgi*|*triton*|*comfyui*|*stable-diffusion*|*automatic1111*) echo "inference" ;;
        *pytorch*|*tensorflow*|*axolotl*|*unsloth*|*deepspeed*|*train*) echo "training" ;;
        *) echo "unknown" ;;
    esac
}

# Every rental_end so far just recorded a bare "ended/gone" status, which made
# a successful 43-second benchmark job and an actual crash/OOM look identical
# in the history -- confirmed live 2026-08-20 on zappa1: a wave of "Exited
# (137)" containers turned out to be normal Vast-initiated `kill -9` cleanup
# (kaalia.log showed deliberate `Task(Destroy C.xxx)` for each one) plus
# short-lived serverless jobs that finished cleanly (OOMKilled=false,
# benchmark+healthcheck 200 OK), not host instability. Exit code 137 alone
# does NOT mean OOM -- it just means SIGKILL, which Vast's own orchestrator
# sends on every deliberate destroy. Use the real docker exit state plus the
# kaalia log's own record of *why* the container was torn down so the history
# records something meaningful instead of a generic status code.
classify_rental_exit() {
    local real_iid="$1"
    [[ -z "$real_iid" ]] && { echo "UNKNOWN"; return; }
    if ! command -v docker >/dev/null 2>&1; then
        echo "UNKNOWN"
        return
    fi
    local cid
    cid=$(docker ps -a --filter "name=^C\.${real_iid}\$" --format '{{.ID}}' 2>/dev/null | head -1)
    if [[ -z "$cid" ]]; then
        echo "UNKNOWN"
        return
    fi
    local exit_code oom
    read -r exit_code oom < <(docker inspect --format '{{.State.ExitCode}} {{.State.OOMKilled}}' "$cid" 2>/dev/null)

    # A real kernel/GPU fault in the last few minutes outranks any lifecycle
    # guess below -- a container dying because its GPU fell off the bus looks
    # exactly like a plain crash otherwise.
    if dmesg -T 2>/dev/null | tail -200 | grep -qiE "Xid \(|NVRM:.*error|NVRM:.*fault|NVRM:.*GPU[0-9].*(reset|rpc)"; then
        echo "GPU_ERROR|${exit_code:-}|${oom:-}"
        return
    fi
    if [[ "$oom" == "true" ]]; then
        echo "OOM|${exit_code:-}|${oom}"
        return
    fi
    if [[ "$exit_code" == "0" ]]; then
        echo "NORMAL_SHORT_JOB|${exit_code}|${oom:-false}"
        return
    fi
    if grep -aqE "Destroy[^0-9]*C\.${real_iid}\b" "$KAALIA_LOG" 2>/dev/null; then
        echo "VAST_DESTROY|${exit_code:-}|${oom:-false}"
        return
    fi
    # Confirmed live 2026-09-02 on zappa2 (C.49660843): Vast's control plane
    # dispatched an explicit stop (server_dispatched_cmd ... docker container
    # stop C.<iid>) -- a normal renter-ended-rental, not a fault -- but
    # docker's SIGTERM/SIGKILL sequence still produces the same non-zero exit
    # code (137) as an actual crash, so without this check it was
    # misclassified as CONTAINER_CRASH and looked like a hardware/software
    # failure worth investigating when it wasn't.
    if grep -aqE "server_dispatched_cmd:.*stop.*C\.${real_iid}\b|Task\(Stop C\.${real_iid}\)" "$KAALIA_LOG" 2>/dev/null; then
        echo "VAST_STOP|${exit_code:-}|${oom:-false}"
        return
    fi
    if [[ -n "$exit_code" && "$exit_code" != "0" ]]; then
        echo "CONTAINER_CRASH|${exit_code}|${oom:-false}"
        return
    fi
    echo "UNKNOWN|${exit_code:-}|${oom:-false}"
}

# ─────────────────────────────────────────────
# Vast.ai PER-INSTANCE (C.*) rental tracking
# ─────────────────────────────────────────────
# Runs ALONGSIDE the machine-level rental_start/rental_end tracking above,
# not in place of it (dashboard/profit_api.py still consume the old event
# shape). The machine-level events only know "rented: true/false" for a
# whole machine, so a multi-GPU machine that goes from 1 to 2 concurrent
# renters (e.g. C.46220527 already running, C.46229712 lands on the other
# GPU) produces no event at all — old_rented was already True. This diffs
# the real per-instance slot map from vastai_fetch_gpu_slots() (already
# queried once per cycle for pricing) against the last-known set of active
# instance ids and emits instance_start/instance_end events with real GPU
# index, image, workload type, and a best-effort rate — no extra API call:
# the rate is the same per-GPU share of the instance's real dph_total that
# vastai_fetch_gpu_slots() already computes.
VASTAI_INSTANCE_STATE_FILE="${VASTAI_INSTANCE_STATE_FILE:-/var/tmp/gpu_monitor_active_instances.json}"

vastai_track_instances() {
    local gpu_slots_json="$1" machines_resp_file="$2"
    [[ -z "$VASTAI_API_KEY" ]] && return

    python3 - "$gpu_slots_json" "$machines_resp_file" "$VASTAI_INSTANCE_STATE_FILE" "$JSONL_FILE" <<'PYEOF' 2>>"$LOG_FILE"
import sys, json, socket, datetime, glob, re, os

slots_arg, machines_f, state_f, jsonl = sys.argv[1:5]

def get_instance_image(instance_id):
    if not instance_id:
        return ''
    pattern = re.compile(r'name: C\.' + re.escape(str(instance_id)) + r'  base_image_: (\S+)')
    last = ''
    for path in glob.glob('/var/lib/vastai_kaalia/kaalia.log*'):
        try:
            with open(path, errors='ignore') as f:
                for line in f:
                    m = pattern.search(line)
                    if m:
                        last = m.group(1)
        except Exception:
            pass
    return last

def classify_workload(image):
    img = (image or '').lower()
    if not img:
        return 'unknown'
    if 'self-test' in img:
        return 'selftest'
    if any(k in img for k in ('miner', 'srbminer', 'xmrig', 'nbminer', 't-rex', 'phoenixminer', 'lolminer', 'gminer', 'teamredminer', 'matador', 'wildrig', 'tsc-engine', 'tensorcash')):
        return 'mining'
    if any(k in img for k in ('hashcat', 'hcxdump', 'hcxtools', 'johntheripper', 'john-the-ripper')):
        return 'cracking'
    if any(k in img for k in ('jupyter', 'linux-desktop', 'vscode', 'desktop', 'vnc')):
        return 'desktop'
    if any(k in img for k in ('llama', 'vllm', 'ollama', 'text-generation', 'tgi', 'triton', 'comfyui', 'stable-diffusion', 'automatic1111')):
        return 'inference'
    if any(k in img for k in ('pytorch', 'tensorflow', 'axolotl', 'unsloth', 'deepspeed', 'train')):
        return 'training'
    return 'unknown'

# Vast assigns a GPU slot (and a real dph_total/instance_id in /instances/)
# the moment it targets a machine for a rental -- BEFORE Kaalia has actually
# managed to create the renter's container. If the renter's own image pull
# fails (bad/expired GHCR credentials, private image with no pull access,
# typo'd tag, ...), Kaalia keeps retrying Create and eventually Vast tears
# the target down -- confirmed live 2026-07-30 (C.46310644/C.46310821,
# ghcr.io/chr0nict/recon-fleet:latest, "denied: denied" / "docker login
# failed!"). That slot still shows up here as a normal instance_start/
# instance_end pair even though no GPU work ever ran, which would make a
# renter's failed auth attempt look identical to genuine short-lived demand
# (and wrongly count against "the low price attracted a real rental").
#
# The failure text does NOT appear in kaalia.log (confirmed live 2026-07-30
# -- kaalia.log just shows the same "new cmd::Create(...)" retried every
# ~1.2s forever, no error text at all). It's in Kaalia's own per-instance
# log: /var/lib/vastai_kaalia/data/instance_extra_logs/C.<instance_id>
# (same directory vast-activity.sh already reads). Best-effort: only the
# auth/pull failure cases are reliably detectable from that file, so
# anything else with a resolved image is assumed SUCCESS_RUNNING.
def get_instance_lifecycle_status(instance_id, image):
    if not instance_id:
        return 'UNKNOWN'
    auth_re = re.compile(r'denied: denied|docker login failed', re.I)
    pull_re = re.compile(r'manifest unknown|pull access denied|no such host|repository does not exist', re.I)
    log_path = '/var/lib/vastai_kaalia/data/instance_extra_logs/C.%s' % instance_id
    try:
        with open(log_path, errors='ignore') as f:
            text = f.read()
        if auth_re.search(text):
            return 'CUSTOMER_IMAGE_AUTH_FAILURE'
        if pull_re.search(text):
            return 'IMAGE_PULL_FAILURE'
    except Exception:
        pass
    return 'SUCCESS_RUNNING' if image else 'UNKNOWN'

try:
    slots_by_machine = json.loads(slots_arg or "{}")
except Exception:
    slots_by_machine = {}

hn = socket.gethostname()
my_mids = set()
try:
    with open(machines_f) as f:
        mdata = json.load(f)
    for m in mdata.get('machines', []):
        if m.get('hostname', '') == hn:
            my_mids.add(str(m.get('id', '')))
except Exception:
    pass

# Current active instance map: instance_id -> {machine_id, gpu_ids, rate}
current = {}
for mid, gpus in slots_by_machine.items():
    if mid not in my_mids:
        continue
    per_instance = {}
    for gidx, slot in gpus.items():
        iid = slot.get('instance_id')
        if not iid:
            continue
        rec = per_instance.setdefault(iid, {'gpu_ids': [], 'rate': 0.0})
        rec['gpu_ids'].append(gidx)
        rec['rate'] += float(slot.get('rate', 0) or 0)
    for iid, rec in per_instance.items():
        current[iid] = {
            'machine_id': mid,
            'gpu_ids': sorted(rec['gpu_ids'], key=lambda x: int(x) if str(x).isdigit() else 0),
            'rate': round(rec['rate'], 4),
        }

state_existed = os.path.exists(state_f)
prev = {}
try:
    with open(state_f) as f:
        prev = json.load(f)
except Exception:
    prev = {}

now = datetime.datetime.now(datetime.timezone.utc)
now_str = now.strftime('%Y-%m-%dT%H:%M:%SZ')

started = 0
ended = 0
new_state = {}

with open(jsonl, 'a') as jf:
    for iid, rec in current.items():
        if iid in prev:
            entry = dict(prev[iid])
            entry['rate'] = rec['rate']
            entry['gpu_ids'] = rec['gpu_ids']
            entry['machine_id'] = rec['machine_id']
            new_state[iid] = entry
            continue
        image = get_instance_image(iid)
        workload_type = classify_workload(image)
        lifecycle_status = get_instance_lifecycle_status(iid, image)
        new_state[iid] = {
            'machine_id': rec['machine_id'],
            'gpu_ids': rec['gpu_ids'],
            'rate': rec['rate'],
            'image': image,
            'workload_type': workload_type,
            'lifecycle_status': lifecycle_status,
            'start_ts': now_str,
        }
        event = {
            'ts': now_str,
            'type': 'instance_start',
            'host': hn,
            'instance_id': iid,
            'machine_id': rec['machine_id'],
            'gpu_ids': rec['gpu_ids'],
            'rate': '$%.3f/hr' % rec['rate'],
            'image': image,
            'workload_type': workload_type,
            'lifecycle_status': lifecycle_status,
            'backfilled': not state_existed,
        }
        jf.write(json.dumps(event) + '\n')
        started += 1

    for iid, rec in prev.items():
        if iid in current:
            continue
        try:
            start_dt = datetime.datetime.strptime(rec.get('start_ts', ''), '%Y-%m-%dT%H:%M:%SZ').replace(tzinfo=datetime.timezone.utc)
            duration_hours = max((now - start_dt).total_seconds() / 3600.0, 0)
        except Exception:
            duration_hours = 0
        rate = float(rec.get('rate', 0) or 0)
        # Re-check lifecycle status at end time too -- the auth/pull-failure
        # log lines can land a cycle or two after the instance_start event
        # already fired with a SUCCESS_RUNNING/UNKNOWN guess.
        lifecycle_status = get_instance_lifecycle_status(iid, rec.get('image', ''))
        event = {
            'ts': now_str,
            'type': 'instance_end',
            'host': hn,
            'instance_id': iid,
            'machine_id': rec.get('machine_id', ''),
            'gpu_ids': rec.get('gpu_ids', []),
            'rate': '$%.3f/hr' % rate,
            'image': rec.get('image', ''),
            'workload_type': rec.get('workload_type', 'unknown'),
            'lifecycle_status': lifecycle_status,
            'duration_hours': round(duration_hours, 3),
            'revenue_estimate': round(rate * duration_hours, 4),
        }
        jf.write(json.dumps(event) + '\n')
        ended += 1

try:
    with open(state_f, 'w') as f:
        json.dump(new_state, f)
except Exception as e:
    sys.stderr.write("[INSTANCE-TRACK] failed to write state: %s\n" % e)

if started or ended:
    print("[INSTANCE-TRACK] %d started, %d ended, %d active" % (started, ended, len(new_state)))
PYEOF
}

# Check machine rental status from HOST perspective.
# Uses /machines/?owner=me — 'rented' field = someone is renting your GPU.
# Fires rental_start/end Telegram alerts only when rented status changes.
vastai_check() {
    [[ -z "$VASTAI_API_KEY" ]] && { log "VAST.AI: API key not set, skipping"; return; }

    local response
    response=$(vastai_get "$VASTAI_API/machines/") || {
        log "VAST.AI: API call failed"; return
    }

    # Fetch per-GPU slot assignments from instances API
    local gpu_slots_json
    gpu_slots_json=$(vastai_fetch_gpu_slots)

    # State: one line per machine: {mid}|{rented}|{num_gpus}x{gpu_name}|{bid}/hr|
    # {real_instance_id}|{rented_count}|{earn_day}|{end_date}
    # {bid} is the ACTUAL total $/hr being earned (sum of rented instances' real
    # dph_total from gpu_slots_json), not the per-GPU listed price — otherwise a
    # partial rental (e.g. 4 of 8 GPUs) would record only the single-GPU rate and
    # the dashboard's revenue math would undercount by the number of GPUs rented.
    # {real_instance_id} is Vast's actual numeric instance id (not the machine id)
    # — used to look up the rental's Docker image for workload classification.
    # {earn_day} is /machines/'s own live earn_day field — Vast's real per-machine
    # $/day figure, confirmed (2026-07-18, machine 143953) to match the account
    # console's "Avg earnings" almost exactly (0.19/hr, 3.92/day) even for a
    # Dedicated (D-type) contract that {bid} above can't see via /instances/. This
    # is the ONLY host-visible live rate source for D-type contracts — see
    # _profit_live_earn_rate() below. {end_date} is /machines/'s own end_date
    # (epoch seconds) — Vast's real contract-end timestamp, confirmed to match the
    # console's "Contract end" exactly; used in place of the estimated_expire_date()
    # guess whenever present.
    # Parse the machine state. The /machines/ response goes through a temp file
    # (not argv) so a large or awkward body can't get mangled, and both json
    # loads are guarded: Vast.ai intermittently answers with a 200 whose body is
    # an HTML error / rate-limit page / truncated JSON, which curl -sf accepts.
    # On such a hiccup we log the real reason + response head and skip THIS cycle
    # (exit 3) rather than silently dying — skipping is safe (no false
    # rental_end), and next cycle recovers.
    local mc_resp_tmp current_state parse_rc
    mc_resp_tmp=$(mktemp)
    printf '%s' "$response" > "$mc_resp_tmp"
    current_state=$(python3 - "$gpu_slots_json" "$mc_resp_tmp" <<'PYEOF' 2>>"$LOG_FILE"
import sys, json, socket
try:
    slots_by_machine = json.loads(sys.argv[1] or "{}")
except Exception:
    slots_by_machine = {}
raw = ""
try:
    with open(sys.argv[2]) as f:
        raw = f.read()
    data = json.loads(raw)
except Exception as e:
    head = raw[:200].replace("\n", " ") if raw else "(empty)"
    sys.stderr.write("VAST.AI parse: /machines/ not JSON: %s | len=%d head=%r\n"
                     % (e, len(raw), head))
    sys.exit(3)
hn = socket.gethostname()
lines = []
for m in data.get('machines', []):
    if m.get('hostname', '') != hn:
        continue
    mid      = m.get('id', '?')
    rented   = m.get('rented', False)
    if int(m.get('current_rentals_resident', 0) or 0) > 0:
        rented = True
    # current_rentals_running is the reliable "a contract is running" signal
    # (num_running_instances isn't returned by the /machines/ API at all). This
    # catches D-type background jobs that don't always register as resident.
    if int(m.get('current_rentals_running', 0) or 0) > 0:
        rented = True
    if int(m.get('num_running_instances', 0) or 0) > 0:
        rented = True
    gpu_name = m.get('gpu_name', '?')
    num_gpus = m.get('num_gpus', 0)
    per_gpu_price = float(m.get('listed_gpu_cost') or m.get('min_bid_price', m.get('min_bid', 0)) or 0)

    rented_slots = [s for s in slots_by_machine.get(str(mid), {}).values() if s.get('instance_id')]
    actual_rate = sum(float(s.get('rate', 0) or 0) for s in rented_slots)
    real_iid = rented_slots[0]['instance_id'] if rented_slots else ''
    rented_count = len(rented_slots)
    earn_hour = float(m.get('earn_hour') or 0)
    earn_day = float(m.get('earn_day') or 0)
    end_date = m.get('end_date') or ''

    if rented and rented_slots:
        cost_val = actual_rate
    elif rented and earn_hour > 0:
        # No /instances/ match — typical for a Dedicated (D-type) background
        # contract, which that endpoint can't see at all. earn_hour is
        # /machines/'s own live per-machine rate; confirmed 2026-07-18
        # (machine 143953) to match the account console's real "Avg earnings"
        # almost exactly, so it's far more trustworthy here than falling back
        # to the listed/advertised price (which may be for a different,
        # future rental entirely).
        cost_val = earn_hour
    elif rented:
        # Weakest fallback: no /instances/ match AND no earn_hour data yet
        # (e.g. a rental in its very first moments). listed_gpu_cost/
        # min_bid_price are PER-GPU prices (Vast's own console labels them
        # "$/GPU") — multiply by the actually-rented GPU count (from
        # gpu_occupancy; num_gpus if that string is missing) so this is a
        # correct TOTAL, not an understated per-GPU rate on a multi-GPU machine.
        occ_chars = (m.get('gpu_occupancy', '') or '').split()
        # Only 'x' counts as free -- see the pricing loop's free_count calc
        # for why (an 'I'/transitional GPU already has a renter, confirmed
        # live 2026-07-29).
        occ_count = sum(1 for c in occ_chars if c != 'x') or int(num_gpus or 1)
        cost_val = per_gpu_price * occ_count
    else:
        # Not rented — informational only (nothing is being earned), so the
        # per-GPU listed price is left as-is rather than multiplied by the
        # full machine's GPU count.
        cost_val = per_gpu_price
    # Field 3 keeps the TOTAL gpu count (num_gpus) — the per-GPU slot renderer
    # needs it to draw every physical slot. Field 6 is how many are actually
    # rented, used for the Telegram/dashboard 'GPUs rented' display so a partial
    # rental (e.g. 4 of 8) doesn't misreport as the whole machine. Fields 7-8 are
    # earn_day/end_date — see the comment above vastai_check() for why these matter.
    lines.append('%s|%s|%sx %s|$%.3f/hr|%s|%s|%.4f|%s'
                 % (mid, rented, num_gpus, gpu_name, cost_val, real_iid, rented_count, earn_day, end_date))
print('\n'.join(lines))
PYEOF
)
    parse_rc=$?
    rm -f "$mc_resp_tmp"
    if (( parse_rc != 0 )); then
        log "VAST.AI: Parse error (skipping this cycle — see reason above)"
        return
    fi
    # Response parsed cleanly — cache it so vastai_pricing (later this cycle) can
    # reuse it instead of re-fetching /machines/ and getting rate-limited.
    printf '%s' "$response" > "$MACHINES_CACHE_FILE" 2>/dev/null || true

    # Per-instance (C.*) tracking — alongside the machine-level tracking below.
    vastai_track_instances "$gpu_slots_json" "$MACHINES_CACHE_FILE"

    local last_state=""
    [[ -f "$VASTAI_LAST_STATE_FILE" ]] && last_state=$(cat "$VASTAI_LAST_STATE_FILE")

    if [[ "$current_state" != "$last_state" ]]; then
        log "VAST.AI: Machine state changed"

        # Check each current machine for rental status changes
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            IFS='|' read -r mid rented gpus cost real_iid rented_count earn_day end_epoch <<< "$line"

            # GPUs actually rented (e.g. "4x RTX 5090"), not the whole machine.
            # gpus is "8x RTX 5090"; strip the count and prepend the rented count.
            local gpu_model rented_gpus
            gpu_model="${gpus#*x }"
            if [[ "$rented" == "True" && "${rented_count:-0}" -gt 0 ]]; then
                rented_gpus="${rented_count}x ${gpu_model}"
            else
                rented_gpus="$gpus"
            fi

            local old_line
            old_line=$(grep "^${mid}|" "$VASTAI_LAST_STATE_FILE" 2>/dev/null || true)

            if [[ -z "$old_line" ]]; then
                # Machine not in state file yet — just log current status.
                # vastai_init_state() already backfilled rental_start on startup.
                log "VAST.AI: Machine $mid | $rented_gpus | $cost | Rented: $rented (first seen)"
            else
                local old_rented old_cost old_rented_count old_real_iid
                IFS='|' read -r _ old_rented _ old_cost old_real_iid old_rented_count _ _ <<< "$old_line"

                # Known-good real_iid, persisted across cycles where this
                # cycle's own reading is blank -- see LAST_REAL_IID_STATE_DIR's
                # setup comment above for why old_real_iid alone is unreliable.
                mkdir -p "$LAST_REAL_IID_STATE_DIR" 2>/dev/null || true
                local last_real_iid_file="$LAST_REAL_IID_STATE_DIR/$mid" known_real_iid=""
                [[ -f "$last_real_iid_file" ]] && known_real_iid=$(cat "$last_real_iid_file" 2>/dev/null || true)
                [[ -z "$known_real_iid" ]] && known_real_iid="$old_real_iid"

                # A D-type dedicated contract can hand off from one renter to
                # another WITHOUT ever dropping rented=True in between (the
                # slot stays occupied the whole time), so the False->True
                # check below never fires for the handoff -- confirmed live
                # 2026-08-14, machine (zappa3): C.47572309 was replaced by
                # C.47614434 while gpu_occupancy stayed "D" throughout, and
                # rental_start silently kept recording the OLD instance id.
                # Detect a real_instance_id change while still rented and
                # treat it as an implicit end-of-old/start-of-new, so
                # attribution and per-rental economics stay accurate.
                if [[ "$old_rented" == "True" && "$rented" == "True" && -n "$known_real_iid" && -n "$real_iid" && "$known_real_iid" != "$real_iid" ]]; then
                    local handoff_exit_reason handoff_exit_code handoff_oom
                    IFS='|' read -r handoff_exit_reason handoff_exit_code handoff_oom <<< "$(classify_rental_exit "$known_real_iid")"
                    log "VAST.AI: Machine $mid — renter CHANGED ($known_real_iid -> $real_iid) while rented continuously [${handoff_exit_reason}]"
                    write_event "rental_end" "{\"machine_id\":\"$mid\",\"instance_id\":\"$mid\",\"real_instance_id\":\"$known_real_iid\",\"gpus\":\"$rented_gpus\",\"rate\":\"${old_cost:-$cost}\",\"status\":\"ended\",\"exit_reason\":\"${handoff_exit_reason}\",\"exit_code\":\"${handoff_exit_code:-}\",\"oom_killed\":\"${handoff_oom:-}\"}"
                    local image workload_type
                    image=$(get_instance_image "$real_iid")
                    workload_type=$(classify_workload "$image")
                    tg_send "🔄 <b>Vast.ai Renter Changed</b> — $(hostname)
Machine: <b>$mid</b> | $known_real_iid → $real_iid
Rate: <b>$cost</b>"
                    write_event "rental_start" "{\"machine_id\":\"$mid\",\"instance_id\":\"$mid\",\"real_instance_id\":\"$real_iid\",\"gpus\":\"$rented_gpus\",\"rate\":\"$cost\",\"status\":\"running\",\"image\":\"$image\",\"workload_type\":\"$workload_type\"}"
                    echo "$real_iid" > "$last_real_iid_file" 2>/dev/null || true
                elif [[ -n "$real_iid" ]]; then
                    # Same renter (or no handoff detected this cycle) -- keep
                    # the known-good value current so a later blank reading
                    # can't fall back to something even staler.
                    echo "$real_iid" > "$last_real_iid_file" 2>/dev/null || true
                fi

                # Vast's own real_iid is blank above -- fall back to diffing
                # the actual set of C.<id> containers docker sees running
                # locally. Only engages when Vast gives us nothing (leaves
                # the real_iid-based path above, which already works fine on
                # zappa1/zappa3, untouched).
                if [[ -z "$real_iid" && "$rented" == "True" ]] && command -v docker >/dev/null 2>&1; then
                    mkdir -p "$DOCKER_KNOWN_IIDS_DIR" 2>/dev/null || true
                    local docker_known_file="$DOCKER_KNOWN_IIDS_DIR/$mid"
                    declare -A current_iids=()
                    local d_iid d_image
                    while IFS=$'\t' read -r d_iid d_image; do
                        [[ -n "$d_iid" ]] && current_iids["$d_iid"]="$d_image"
                    done < <(docker_running_instances)

                    if [[ -f "$docker_known_file" ]]; then
                        local known_iid known_image
                        while IFS=$'\t' read -r known_iid known_image; do
                            [[ -z "$known_iid" ]] && continue
                            if [[ -z "${current_iids[$known_iid]+x}" ]]; then
                                local dh_exit_reason dh_exit_code dh_oom
                                IFS='|' read -r dh_exit_reason dh_exit_code dh_oom <<< "$(classify_rental_exit "$known_iid")"
                                log "VAST.AI: Machine $mid — docker-detected renter ENDED ($known_iid) [${dh_exit_reason}]"
                                write_event "rental_end" "{\"machine_id\":\"$mid\",\"instance_id\":\"$mid\",\"real_instance_id\":\"$known_iid\",\"gpus\":\"$rented_gpus\",\"rate\":\"$cost\",\"status\":\"ended\",\"exit_reason\":\"${dh_exit_reason}\",\"exit_code\":\"${dh_exit_code:-}\",\"oom_killed\":\"${dh_oom:-}\",\"source\":\"docker_diff\"}"
                            fi
                        done < "$docker_known_file"
                    fi

                    # Instances this machine has run in the last 7 days. A
                    # renter who stops and restarts their own instance
                    # brings back the same C.<id>; that was being reported
                    # as a brand-new renter (zappa1 2026-10-26: C.57683066,
                    # running since 10/25, logged as rental_start at 17:38
                    # and again at 17:48), which overstated churn.
                    local docker_seen_file="$DOCKER_KNOWN_IIDS_DIR/$mid.seen"

                    local new_iid
                    for new_iid in "${!current_iids[@]}"; do
                        if ! { [[ -f "$docker_known_file" ]] && grep -qF "${new_iid}"$'\t' "$docker_known_file"; }; then
                            local d_workload="${current_iids[$new_iid]}"
                            d_workload=$(classify_workload "$d_workload")
                            local d_cost="$cost"
                            if [[ -z "$real_iid" ]]; then
                                local d_est; d_est=$(listing_rate_estimate "$mid" "${rented_count:-1}")
                                [[ -n "$d_est" ]] && d_cost="$d_est"
                            fi
                            local d_resumed=false
                            [[ -f "$docker_seen_file" ]] && grep -qF "${new_iid}"$'\t' "$docker_seen_file" && d_resumed=true
                            if [[ "$d_resumed" == true ]]; then
                                log "VAST.AI: Machine $mid — docker-detected renter RESUMED ($new_iid, ${current_iids[$new_iid]}) — same instance restarted, not a new renter"
                                tg_send "▶️ <b>Vast.ai Renter Resumed</b> — $(hostname)
Machine: <b>$mid</b> | $new_iid restarted (same renter)
Rate: <b>$d_cost</b>"
                            else
                                log "VAST.AI: Machine $mid — docker-detected renter STARTED ($new_iid, ${current_iids[$new_iid]})"
                                tg_send "🔄 <b>Vast.ai Renter Changed</b> — $(hostname)
Machine: <b>$mid</b> | new renter $new_iid (docker-detected)
Rate: <b>$d_cost</b>"
                            fi
                            write_event "rental_start" "{\"machine_id\":\"$mid\",\"instance_id\":\"$mid\",\"real_instance_id\":\"$new_iid\",\"gpus\":\"$rented_gpus\",\"rate\":\"$d_cost\",\"status\":\"running\",\"image\":\"${current_iids[$new_iid]}\",\"workload_type\":\"$d_workload\",\"resumed\":$d_resumed,\"source\":\"docker_diff\"}"
                        fi
                    done

                    : > "$docker_known_file"
                    for new_iid in "${!current_iids[@]}"; do
                        printf '%s\t%s\n' "$new_iid" "${current_iids[$new_iid]}" >> "$docker_known_file"
                    done

                    # Seen list: running instances get a fresh timestamp
                    # every cycle; ones not seen for 7 days are dropped.
                    local seen_now; seen_now=$(date +%s)
                    {
                        [[ -f "$docker_seen_file" ]] && awk -F'\t' -v c="$(( seen_now - 7 * 86400 ))" \
                            -v cur="${!current_iids[*]}" \
                            'BEGIN { n = split(cur, a, " "); for (i = 1; i <= n; i++) s[a[i]] = 1 }
                             $2 >= c && !($1 in s)' "$docker_seen_file"
                        for new_iid in "${!current_iids[@]}"; do
                            printf '%s\t%s\n' "$new_iid" "$seen_now"
                        done
                    } > "$docker_seen_file.tmp" 2>/dev/null && mv "$docker_seen_file.tmp" "$docker_seen_file"
                    unset current_iids
                fi

                if [[ "$old_rented" != "$rented" ]]; then
                    if [[ "$rented" != "True" ]]; then
                        rm -f "$last_real_iid_file" 2>/dev/null || true
                        rm -f "$DOCKER_KNOWN_IIDS_DIR/$mid" 2>/dev/null || true
                    fi
                    if [[ "$rented" == "True" ]]; then
                        local image workload_type expire_date expire_source
                        image=$(get_instance_image "$real_iid")
                        workload_type=$(classify_workload "$image")
                        if expire_date=$(epoch_to_date "$end_epoch") && [[ -n "$expire_date" ]]; then
                            expire_source="vast_api"
                        else
                            expire_date=$(estimated_expire_date)
                            expire_source="estimated"
                        fi
                        # At the exact moment of transition, /instances/ often
                        # hasn't indexed the brand-new instance yet (real_iid
                        # empty), so $cost fell back to earn_hour -- Vast's
                        # own rolling/smoothed average rate, NOT a live figure.
                        # After a vacancy, that average is diluted by the
                        # unrented hours and reads far below the real rate
                        # (confirmed live 2026-07-31: machine 138419 logged
                        # "$0.138/hr" for a rental that actually landed at
                        # $0.3717/GPU x2, because earn_hour hadn't caught up
                        # after ~4.5h vacant).
                        #
                        # real_instance_id/rate are the primary record tying a
                        # rental window to Vast's own instance id -- treated as
                        # a recordkeeping requirement (attribution if a rental's
                        # traffic is ever the subject of an abuse report), not
                        # just a cosmetic dashboard figure. So a single missed
                        # index isn't accepted silently: retry /instances/ once
                        # after a short delay (it typically catches up within a
                        # few seconds) before falling back to an estimate.
                        local rate_exact=0
                        [[ -n "$real_iid" ]] && rate_exact=1
                        if [[ -z "$real_iid" ]]; then
                            sleep 8
                            local retry_slots_json retry_real_iid retry_rate
                            retry_slots_json=$(vastai_fetch_gpu_slots)
                            read -r retry_real_iid retry_rate < <(python3 - "$retry_slots_json" "$mid" <<'PYEOF' 2>/dev/null
import sys, json
slots = json.loads(sys.argv[1] or "{}")
mid = sys.argv[2]
m = slots.get(mid, {})
rented = [s for s in m.values() if s.get('instance_id')]
iid = rented[0]['instance_id'] if rented else ''
rate = sum(float(s.get('rate', 0) or 0) for s in rented)
# An empty iid printed as "" leaves only ONE whitespace-separated token on
# the line (e.g. " 0") -- bash's `read` collapses the leading space and
# assigns that lone token to the FIRST variable, so retry_real_iid silently
# became the STRING "0" (from the numeric rate) instead of staying empty.
# Confirmed live 2026-08-06, machine 138419: logged "real_instance_id
# indexed on retry (0)" and treated it as a real id, right after the
# vastai_fetch_gpu_slots() fix started correctly leaving `rented` empty
# more often than before. Always emit a non-empty placeholder for iid so
# there are always exactly two tokens on the line.
print(iid or '-', rate)
PYEOF
)
                            [[ "$retry_real_iid" == "-" ]] && retry_real_iid=""
                            if [[ -n "$retry_real_iid" ]]; then
                                real_iid="$retry_real_iid"
                                cost="\$$(printf '%.3f' "$retry_rate")/hr"
                                rate_exact=1
                                image=$(get_instance_image "$real_iid")
                                workload_type=$(classify_workload "$image")
                                log "  Machine $mid: real_instance_id indexed on retry ($real_iid) -- using live rate $cost instead of an estimate"
                            fi
                        fi
                        # Still no real_iid -- typical for a D-type dedicated
                        # contract, which /instances/ can have NO record of at
                        # all (confirmed live 2026-08-06, machine 138419: a
                        # real running container was visible in `docker ps`
                        # the entire time, but /instances/ never returned a
                        # match, so retrying that same endpoint above can
                        # never help this case). This host can see what the
                        # API can't -- recover real_instance_id/image from the
                        # single running vastai container directly, leaving
                        # the rate estimate (below) to whatever source it
                        # already has, since docker has no price info.
                        if [[ -z "$real_iid" ]]; then
                            local docker_iid docker_image
                            read -r docker_iid docker_image < <(docker_running_instance)
                            if [[ -n "$docker_iid" ]]; then
                                real_iid="$docker_iid"
                                image="$docker_image"
                                workload_type=$(classify_workload "$image")
                                log "  Machine $mid: real_instance_id recovered from docker ps ($real_iid, $image) -- /instances/ had no record at all"
                            fi
                        fi
                        # Rate still needs a real source -- $0.000/hr (the
                        # placeholder cost_val is initialized to before any
                        # of the above runs) means no live rate was ever
                        # found, regardless of whether real_instance_id/image
                        # got resolved via the docker fallback just now. Fall
                        # back to our own most recent price_change for this
                        # machine, a far better one-time estimate than a
                        # lagging account-wide earn_hour average (we set that
                        # listed price ourselves moments earlier).
                        # No live per-instance rate (typical for D-type contracts).
                        # earn_hour is a lagging 24h average that reads far too low
                        # right after a vacancy (logged $0.278 for a $0.67 rental on
                        # zappa3, 2026-10-17), so estimate from the listing instead --
                        # the lower of the live listing and our last price_change, so
                        # a manual console price cut is honoured and a later raise
                        # can't inflate the record.
                        if (( ! rate_exact )); then
                            local listing_est
                            listing_est=$(listing_rate_estimate "$mid" "${rented_count:-1}")
                            if [[ -n "$listing_est" ]]; then
                                log "  Machine $mid: no live instance rate -- estimating $listing_est from the listing (was $cost)"
                                cost="$listing_est"
                            elif [[ "$cost" == '$0.000/hr' && -n "${earn_day:-}" ]] && (( $(echo "${earn_day:-0} > 0" | bc -l) )); then
                                local est_hourly
                                est_hourly=$(printf "%.3f" "$(echo "scale=4; $earn_day / 24" | bc)")
                                cost="\$${est_hourly}/hr"
                                log "  Machine $mid: no instance rate or listing on record -- using earn_day/24 = $cost as last-resort rate estimate"
                            fi
                        fi
                        log "VAST.AI: Machine $mid — rental STARTED ($rented_gpus, $workload_type: ${image:-unknown}, ${expire_source} end: $expire_date)"
                        tg_send "✅ <b>Vast.ai Rental STARTED</b> — $(hostname)
Machine: <b>$mid</b> | GPUs rented: $rented_gpus
Rate: <b>$cost</b>"
                        write_event "rental_start" "{\"machine_id\":\"$mid\",\"instance_id\":\"$mid\",\"real_instance_id\":\"$real_iid\",\"gpus\":\"$rented_gpus\",\"rate\":\"$cost\",\"status\":\"running\",\"image\":\"$image\",\"workload_type\":\"$workload_type\",\"expire_date\":\"$expire_date\",\"expire_date_source\":\"$expire_source\"}"
                    else
                        # Rental just ended — current rented_count is 0, so report
                        # what WAS rented (from the prior state) for a consistent
                        # "4x RTX 5090 ended" instead of the machine total.
                        local ended_gpus="$gpus"
                        [[ "${old_rented_count:-0}" -gt 0 ]] && ended_gpus="${old_rented_count}x ${gpu_model}"
                        local exit_reason exit_code_val oom_val
                        IFS='|' read -r exit_reason exit_code_val oom_val <<< "$(classify_rental_exit "$old_real_iid")"
                        log "VAST.AI: Machine $mid — rental ENDED ($ended_gpus) [${exit_reason}]"
                        tg_send "🔴 <b>Vast.ai Rental ENDED</b> — $(hostname)
Machine: <b>$mid</b> | GPUs freed: $ended_gpus
Last rate: ${old_cost:-$cost} | Reason: <b>${exit_reason}</b>"
                        write_event "rental_end" "{\"machine_id\":\"$mid\",\"instance_id\":\"$mid\",\"real_instance_id\":\"${old_real_iid:-}\",\"gpus\":\"$ended_gpus\",\"rate\":\"${old_cost:-$cost}\",\"status\":\"ended\",\"exit_reason\":\"${exit_reason}\",\"exit_code\":\"${exit_code_val:-}\",\"oom_killed\":\"${oom_val:-}\"}"
                        profit_override_clear
                    fi
                fi
            fi
        done <<< "$current_state"

        # Check for machines that disappeared while rented
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            IFS='|' read -r mid old_rented gpus cost gone_real_iid old_rented_count _ _ <<< "$line"
            if ! echo "$current_state" | grep -q "^${mid}|"; then
                if [[ "$old_rented" == "True" ]]; then
                    local gone_gpus="$gpus"
                    [[ "${old_rented_count:-0}" -gt 0 ]] && gone_gpus="${old_rented_count}x ${gpus#*x }"
                    # A machine vanishing from /machines/ right after THIS host
                    # rebooted almost always means the reboot, not a real
                    # rental loss — the API just hasn't reconciled yet.
                    local gone_exit_reason gone_exit_code gone_oom uptime_secs
                    uptime_secs=$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 999999)
                    if [[ "$uptime_secs" -lt 600 ]]; then
                        gone_exit_reason="HOST_REBOOT"; gone_exit_code=""; gone_oom=""
                    else
                        IFS='|' read -r gone_exit_reason gone_exit_code gone_oom <<< "$(classify_rental_exit "$gone_real_iid")"
                    fi
                    log "VAST.AI: Machine $mid disappeared while rented ($gone_gpus) [${gone_exit_reason}]"
                    write_event "rental_end" "{\"machine_id\":\"$mid\",\"instance_id\":\"$mid\",\"real_instance_id\":\"${gone_real_iid:-}\",\"gpus\":\"$gone_gpus\",\"rate\":\"$cost\",\"status\":\"gone\",\"exit_reason\":\"${gone_exit_reason}\",\"exit_code\":\"${gone_exit_code:-}\",\"oom_killed\":\"${gone_oom:-}\"}"
                    rm -f "$LAST_REAL_IID_STATE_DIR/$mid" 2>/dev/null || true
                    rm -f "$DOCKER_KNOWN_IIDS_DIR/$mid" 2>/dev/null || true
                    profit_override_clear
                fi
            fi
        done <<< "$last_state"

        echo "$current_state" > "$VASTAI_LAST_STATE_FILE"
    else
        # No change — just log current status quietly
        if [[ -n "$current_state" ]]; then
            log "VAST.AI: Machine status (unchanged):"
            while IFS= read -r line; do
                [[ -z "$line" ]] && continue
                IFS='|' read -r mid rented gpus cost _ rented_count _ _ <<< "$line"
                local disp="$gpus"
                [[ "$rented" == "True" && "${rented_count:-0}" -gt 0 ]] && disp="${rented_count}x ${gpus#*x } (of ${gpus%%x*})"
                log "  Machine $mid | $disp | $cost | Rented: $rented"
            done <<< "$current_state"
        else
            log "VAST.AI: No machines found."
        fi
    fi

    # Write per-GPU rental status events (for dashboard GPU cards). One Python
    # pass over this host's machines emits one slot event per line; we consume it
    # via process substitution (runs in THIS shell — no pipe-subshell surprises)
    # and write each. Response goes through a temp file to avoid argv issues.
    # Per-GPU rented comes from /instances/ slot data; for D-type background
    # contracts (invisible to /instances/) it falls back to gpu_occupancy
    # ("D D D D…", one char per GPU — D/R = rented, x/I/blank = free).
    #
    # Per-GPU contract price comes from Vast's host contracts endpoint,
    # GET /api/v0/machines/{id}/contracts/ (found 2026-10-28 with
    # vast-contracts-probe.sh): contract_id, gpu_price_dph, rental_type,
    # disk_size_gb, disk_price_dpgbm, start/end_date, earn_day. It does not
    # say which GPUs a contract holds, so that comes from the running C.<id>
    # containers (docker_gpu_contracts). Every contract is also emitted under
    # "contracts", including stopped ones that only earn storage.
    #
    # When the endpoint fails, the slot falls back to the listing price in
    # effect when the container was created ("listing_at_start"; an
    # on-demand contract locks that price), or today's listed price
    # ("listing_now", shown as approximate). Rates are kept per contract in
    # $mid.rates so an exact price survives an API outage and the JSONL is
    # not rescanned every cycle.
    local rs_resp_tmp
    rs_resp_tmp=$(mktemp)
    printf '%s' "$response" > "$rs_resp_tmp"
    local slot_contracts_json
    slot_contracts_json=$(docker_gpu_contracts)
    mkdir -p "$DOCKER_KNOWN_IIDS_DIR" 2>/dev/null || true
    local slot_event
    while IFS= read -r slot_event; do
        [[ -n "$slot_event" ]] && write_event "gpu_rental_status" "$slot_event"
    done < <(VASTAI_API_KEY="$VASTAI_API_KEY" python3 - "$gpu_slots_json" "$rs_resp_tmp" \
        "$slot_contracts_json" "$JSONL_FILE" "$DOCKER_KNOWN_IIDS_DIR" <<'PYEOF' 2>>"$LOG_FILE"
import json, sys, socket, os, datetime, urllib.request, urllib.parse
try:
    slots_by_machine = json.loads(sys.argv[1] or "{}")
except Exception:
    slots_by_machine = {}
with open(sys.argv[2]) as f:
    data = json.load(f)
try:
    contracts = json.loads(sys.argv[3] or "{}")
except Exception:
    contracts = {}
jsonl, state_dir = sys.argv[4], sys.argv[5]
hn = socket.gethostname()
mine = [m for m in data.get('machines', []) if m.get('hostname', '') == hn]
# docker sees every container on the host, so it can only be attributed to a
# machine when this host lists exactly one.
if len(mine) != 1:
    contracts = {}

def iso(epoch):
    return datetime.datetime.fromtimestamp(epoch, datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')

def price_history(mid):
    out = []
    try:
        for line in open(jsonl):
            if '"price_change"' not in line:
                continue
            try:
                ev = json.loads(line)
            except Exception:
                continue
            if ev.get('type') == 'price_change' and str(ev.get('machine_id', '')) == mid:
                p = float(ev.get('new_price', 0) or 0)
                if p > 0:
                    out.append((ev.get('ts', ''), p))
    except Exception:
        pass
    return out

def api_contracts(mid):
    """Vast's host contracts list for one machine, or None if unavailable."""
    key = os.environ.get('VASTAI_API_KEY', '')
    if not key:
        return None
    url = ('https://console.vast.ai/api/v0/machines/%s/contracts/?api_key=%s'
           % (urllib.parse.quote(mid), urllib.parse.quote(key)))
    req = urllib.request.Request(url, headers={'Authorization': 'Bearer ' + key})
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            d = json.load(r)
    except Exception as e:
        sys.stderr.write('slot contracts: machine %s contracts API failed: %s\n'
                         % (mid, str(e).replace(key, '***')))
        return None
    if not isinstance(d, dict) or not isinstance(d.get('contracts'), list):
        return None
    return d

def num(v):
    try:
        return float(v)
    except (TypeError, ValueError):
        return None

for m in mine:
    mid = str(m.get('id', ''))
    total = int(m.get('num_gpus', 0) or 0)
    gpu_name = m.get('gpu_name', '?')
    listed = round(float(m.get('listed_gpu_cost') or 0), 4)
    occ_chars = (m.get('gpu_occupancy', '') or '').split()
    slots = slots_by_machine.get(mid, {})

    api = api_contracts(mid)
    api_by_id = {}
    for ac in (api or {}).get('contracts', []):
        if isinstance(ac, dict) and ac.get('contract_id') is not None:
            api_by_id[str(ac['contract_id'])] = ac

    rates_file = os.path.join(state_dir, mid + '.rates')
    try:
        rates = json.load(open(rates_file))
    except Exception:
        rates = {}
    hist = None
    by_gpu = {}
    for iid, c in contracts.items():
        ac = api_by_id.get(iid)
        # gpu_price_dph is per GPU: the console shows it as "1 x $0.520/hr".
        if ac and (num(ac.get('gpu_price_dph')) or 0) > 0:
            rates[iid] = {'rate': round(num(ac['gpu_price_dph']), 4), 'source': 'contract'}
        elif iid not in rates:
            if hist is None:
                hist = price_history(mid)
            created = c.get('created')
            r, src = 0, 'listing_now'
            if created:
                at = iso(created)
                before = [p for ts, p in hist if ts and ts <= at]
                if before:
                    r, src = before[-1], 'listing_at_start'
            if not r:
                r = listed
            rates[iid] = {'rate': round(r, 4), 'source': src}
        for g in c.get('gpus', []):
            by_gpu[g] = (iid, c)
    rates = {k: v for k, v in rates.items() if k in contracts}
    try:
        with open(rates_file + '.tmp', 'w') as f:
            json.dump(rates, f)
        os.replace(rates_file + '.tmp', rates_file)
    except Exception:
        pass

    rows = []
    for i in range(total):
        s = slots.get(str(i))
        c = occ_chars[i] if i < len(occ_chars) else ''
        if s:
            rows.append({'gpu_idx': i, 'rented': True,
                         'instance_id': s['instance_id'], 'rate': s['rate'],
                         'rate_source': 'instance'})
        elif i in by_gpu:
            iid, ct = by_gpu[i]
            row = {'gpu_idx': i, 'rented': True, 'instance_id': iid,
                   'rate': rates[iid]['rate'], 'rate_source': rates[iid]['source'],
                   'contract_gpus': len(ct.get('gpus', []))}
            if ct.get('created'):
                row['since'] = iso(ct['created'])
            if ct.get('disk_gb'):
                row['disk_gb'] = ct['disk_gb']
            ac = api_by_id.get(iid)
            if ac:
                if ac.get('rental_type'):
                    row['rental_type'] = ac['rental_type']
                if num(ac.get('start_date')):
                    row['since'] = iso(num(ac['start_date']))
                if num(ac.get('end_date')):
                    row['end'] = iso(num(ac['end_date']))
                if num(ac.get('disk_size_gb')):
                    row['disk_gb'] = round(num(ac['disk_size_gb']), 1)
            rows.append(row)
        else:
            # Only Vast's actual "nothing here" marker ('x') counts as
            # free -- 'D'/'R' obviously, but also 'I' (a transitional/
            # initializing state seen live 2026-07-29 on a GPU with a
            # container already starting and VRAM already allocated) and
            # anything unrecognized. See the matching fix in the pricing
            # loop's free_count calc for the full story.
            rows.append({'gpu_idx': i, 'rented': c != 'x',
                         'instance_id': None, 'rate': 0})
    out = {'machine_id': mid, 'gpu_name': gpu_name,
           'total_gpus': total, 'listed_gpu_cost': listed, 'slots': rows}
    if api is not None:
        # Every contract on the machine, running or stopped. A stopped
        # contract holds no GPU but still pays for its disk.
        clist = []
        for cid, ac in sorted(api_by_id.items()):
            gp = round(num(ac.get('gpu_price_dph')) or 0, 4)
            dgb = num(ac.get('disk_size_gb')) or 0
            dpr = num(ac.get('disk_price_dpgbm')) or 0
            clist.append({
                'contract_id': cid,
                'rental_type': ac.get('rental_type'),
                'num_gpus': int(num(ac.get('num_gpus')) or 0),
                'gpu_price': gp,
                'disk_gb': round(dgb, 1),
                'disk_price_gb_month': dpr,
                'disk_dph': round(dgb * dpr / 730, 4),
                'start': iso(num(ac['start_date'])) if num(ac.get('start_date')) else None,
                'end': iso(num(ac['end_date'])) if num(ac.get('end_date')) else None,
                'earn_day': round(num(ac.get('earn_day')) or 0, 4),
                'running': cid in contracts,
                'gpus': contracts.get(cid, {}).get('gpus', []),
            })
        out['contracts'] = clist
        out['contracts_source'] = 'machines_contracts_api'
        if api.get('omitted_count'):
            out['contracts_omitted'] = api.get('omitted_count')
    print(json.dumps(out))
PYEOF
)
    rm -f "$rs_resp_tmp"
}

# ─────────────────────────────────────────────
# Dynamic pricing
# ─────────────────────────────────────────────

# Returns floor price in dollars for a given GPU name (always 4 decimal places, valid JSON number)
get_price_floor() {
    local gpu_name="${1^^}"
    for rule in "${PRICE_FLOORS[@]}"; do
        local pattern="${rule%%:*}"
        local floor_cents="${rule##*:}"
        if [[ "$gpu_name" == *"${pattern^^}"* ]]; then
            printf "%.4f\n" "$(echo "scale=4; $floor_cents / 100" | bc)"
            return
        fi
    done
    echo "0.0500"
}

# Vast.ai GET helper: /machines/ requires api_key= query param (not Bearer token).
# Try api_key param first; fall back to Bearer for endpoints that need it.
vastai_get() {
    local url="$1"
    local sep; [[ "$url" == *"?"* ]] && sep="&" || sep="?"
    curl -sf "${url}${sep}api_key=${VASTAI_API_KEY}" 2>/dev/null || \
    curl -sf -H "Authorization: Bearer $VASTAI_API_KEY" "$url" 2>/dev/null
}

vastai_get_machines() {
    vastai_get "$VASTAI_API/machines/" 2>/dev/null || echo '{"machines":[]}'
}

vastai_market_stats() {
    local gpu_name="$1"
    # Confirmed working format: operator-style {"eq":...} inside q parameter.
    local encoded_q
    encoded_q=$(python3 -c "
import urllib.parse, json, sys
q = json.dumps({'gpu_name': {'eq': sys.argv[1]}, 'rentable': {'eq': True}, 'datacenter': {'eq': False}})
print(urllib.parse.quote(q))
" "$gpu_name" 2>/dev/null || echo "")
    local raw=""
    for base_url in "https://cloud.vast.ai/api/v0/bundles" "https://console.vast.ai/api/v0/bundles"; do
        local url="${base_url}/?q=${encoded_q}"
        raw=$(vastai_get "$url" 2>/dev/null || true)
        local n
        n=$(echo "$raw" | python3 -c "import sys,json; d=json.load(sys.stdin); print(len(d.get('offers',d.get('bundles',[]))))" 2>/dev/null || echo "0")
        [[ "$n" -gt 0 ]] && break
        raw=""
    done
    if [[ -z "$raw" ]]; then
        log "  market_stats: bundles API returned no data for '$gpu_name'"
        echo "null"; return
    fi
    # Write raw JSON to a temp file — avoids bash stdin conflict between pipe and heredoc.
    # "echo $raw | python3 - <<'PYEOF'" causes heredoc to win over pipe, leaving stdin empty.
    local raw_file
    raw_file=$(mktemp)
    printf '%s' "$raw" > "$raw_file"
    python3 - "$gpu_name" "$raw_file" <<'PYEOF' 2>>"$LOG_FILE"
import sys, json
try:
    with open(sys.argv[2]) as _f:
        data = json.load(_f)
    gpu_filter = sys.argv[1].upper() if len(sys.argv) > 1 else ''
    offers = data.get('offers', data.get('instances', data.get('bundles', [])))
    if not offers:
        sys.stderr.write(f'market_stats: no offers key; got keys={list(data.keys())[:8]}\n')
    # Filter by GPU name similarity when the API returned unfiltered results
    if gpu_filter:
        offers = [o for o in offers if gpu_filter in str(o.get('gpu_name', '')).upper()]
    # Belt-and-suspenders: exclude datacenter hosts even if the API's own
    # datacenter:false query param isn't honored server-side. We compete
    # against community/non-datacenter listings, not enterprise bulk hosts,
    # so letting those into the sample skews the median/mean down.
    offers = [o for o in offers if not o.get('datacenter', False)]
    # dph_total is Vast's price for the WHOLE bundle, not per-GPU -- an 8x
    # RTX 5090 offer's dph_total (~$2-3/hr total) was being treated as a
    # single "price" on equal footing with a 1x offer's dph_total (~$0.30/hr)
    # with no normalization, so multi-GPU bundles entering/leaving the sample
    # between cycles could swing median/p75/mean by 3x in minutes. Confirmed
    # live 2026-08-25 on zappa1: market median oscillated $0.29 <-> $0.83
    # cycle to cycle, which then poisoned the EWMA-smoothed target and drove
    # the pricing engine to ratchet up while the machine sat vacant. Normalize
    # every offer to its actual per-GPU price before building the stats.
    per_gpu_prices = []
    for o in offers:
        dph = float(o.get('dph_total', 0) or 0)
        n_gpus = int(o.get('num_gpus', 1) or 1)
        if dph > 0 and n_gpus > 0:
            per_gpu_prices.append(dph / n_gpus)
    prices = sorted(per_gpu_prices)
    if prices:
        n = len(prices)
        def pct(p): return prices[min(n-1, int(p*(n-1)/100))]
        print(json.dumps({
            'p25':    round(pct(25), 4),
            'median': round(pct(50), 4),
            'p75':    round(pct(75), 4),
            'mean':   round(sum(prices)/n, 4),
            'min':    round(prices[0], 4),
            'max':    round(prices[-1], 4),
            'count':  n
        }))
    else:
        print('null')
except Exception as e:
    sys.stderr.write(f'market_stats error: {e}\n')
    print('null')
PYEOF
    rm -f "$raw_file"
}

# Rental-start rate estimate (total $/hr) when Vast gives no per-instance rate:
# lower of the live listed per-GPU price and our last price_change, x GPUs rented.
# Taking the lower one keeps a manual console price cut (live listing is lower)
# from being overstated by our older, higher price_change. Empty if neither known.
listing_rate_estimate() {
    local mid="$1" count="${2:-1}"
    python3 - "$MACHINES_CACHE_FILE" "$JSONL_FILE" "$mid" "$count" <<'PYEOF' 2>/dev/null
import sys, json
cache, jsonl, mid, count = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4] or 1)
cands = []
try:
    for m in json.load(open(cache)).get('machines', []):
        if str(m.get('id')) == mid:
            p = float(m.get('listed_gpu_cost') or 0)
            if p > 0: cands.append(p)
except Exception:
    pass
last = None
try:
    for line in open(jsonl):
        if '"price_change"' not in line: continue
        try: ev = json.loads(line)
        except Exception: continue
        if ev.get('type') == 'price_change' and str(ev.get('machine_id', '')) == mid:
            p = float(ev.get('new_price', 0) or 0)
            if p > 0: last = p
except Exception:
    pass
if last: cands.append(last)
if cands:
    print('$%.3f/hr' % (min(cands) * max(count, 1)))
PYEOF
}

vastai_set_price() {
    local machine_id="$1"
    local new_price="$2"
    local floor_price="${3:-0.10}"
    local reliability="${4:-}"
    local http_code tmpf resp end_ts body
    new_price=$(printf "%.4f" "$new_price")
    floor_price=$(printf "%.4f" "$floor_price")
    if [[ "$MIN_BID_BELOW_LISTED_CENTS" =~ ^[0-9]+$ ]]; then
        local min_bid
        min_bid=$(echo "scale=4; $new_price - $MIN_BID_BELOW_LISTED_CENTS / 100" | bc)
        (( $(echo "$min_bid > $floor_price" | bc) )) && floor_price=$(printf "%.4f" "$min_bid")
    fi
    tmpf=$(mktemp)

    # Listing end = now + MAX_RENTAL_DAYS (Unix epoch), or LONG_RENTAL_DAYS once
    # reliability and price both qualify. Extends the listing on every price update.
    local rental_days="$MAX_RENTAL_DAYS"
    if [[ "$LONG_RENTAL_DAYS" =~ ^[0-9]+$ ]] && (( LONG_RENTAL_DAYS > MAX_RENTAL_DAYS )) \
        && [[ "$reliability" =~ ^[0-9.]+$ ]] \
        && (( $(echo "$reliability >= $LONG_RENTAL_MIN_RELIABILITY && $new_price >= $LONG_RENTAL_MIN_PRICE" | bc -l) )); then
        rental_days="$LONG_RENTAL_DAYS"
    fi
    log "  Machine $machine_id: listing window ${rental_days}d (reliability2=${reliability:-unknown}, ask \$$new_price)"
    end_ts=$(date -d "+${rental_days} days" '+%s' 2>/dev/null || \
             python3 -c "import time; print(int(time.time() + ${rental_days}*86400))" 2>/dev/null || \
             echo "0")

    body=$(python3 -c "
import json, sys
obj = {
    'machine':            int(sys.argv[1]),
    'price_gpu':          float(sys.argv[2]),
    'price_disk':         float(sys.argv[8]),
    'price_inetu':        float(sys.argv[5]),
    'price_inetd':        float(sys.argv[6]),
    'price_min_bid':      float(sys.argv[3]),
    'min_chunk':          int(sys.argv[7]),
    'end_date':           int(sys.argv[4]) if sys.argv[4] != '0' else None,
    'credit_discount_max': 0,
}
print(json.dumps(obj))
" "$machine_id" "$new_price" "$floor_price" "$end_ts" \
  "$PRICE_INET_UP" "$PRICE_INET_DOWN" "$MIN_CHUNK_GPUS" "$PRICE_DISK" 2>/dev/null)

    if [[ -z "$body" ]]; then
        log "  ERROR: could not build create_asks body"; rm -f "$tmpf"; return 1
    fi

    # PUT /api/v0/machines/create_asks/ sets the on-demand listing price
    # (the blue-button price in the Vast.ai console). Confirmed correct endpoint.
    for base in "https://console.vast.ai" "https://cloud.vast.ai"; do
        http_code=$(curl -s -o "$tmpf" -w "%{http_code}" -X PUT \
            -H "Content-Type: application/json" \
            -H "Authorization: Bearer ${VASTAI_API_KEY}" \
            -d "$body" \
            "${base}/api/v0/machines/create_asks/?api_key=${VASTAI_API_KEY}" 2>/dev/null)
        resp=$(head -c 300 "$tmpf" 2>/dev/null)
        log "  PUT ${base##*/}/create_asks/ HTTP ${http_code}: ${resp:0:200}"
        if [[ "$http_code" =~ ^2 ]]; then rm -f "$tmpf"; return 0; fi
    done

    rm -f "$tmpf"
    return 1
}

# Detect per-GPU rental count changes from the gpu_occupancy string, so an
# incremental rental (a 2nd GPU renting while the 1st is still busy) or a partial
# release gets a timestamped event + Telegram alert — the machine-level
# rental_start/end only fires on the whole box going rented↔free and misses these.
# Uses the /machines/ list vastai_check cached this cycle. Rate is the current
# listing price (the exact locked rate for D-type contracts isn't host-visible).
# First time it sees a machine it just seeds the count silently (no alert).
#
# Also sets the global _GPU_OCC_CHANGED=1 whenever any machine's rented count
# actually moved (either direction) this cycle, so the caller (main's loop)
# can trigger an immediate vastai_pricing() re-price of the newly-freed GPU
# instead of waiting for the next PRICE_INTERVAL cooldown to expire.
_GPU_OCC_CHANGED=0
check_gpu_rental_changes() {
    _GPU_OCC_CHANGED=0
    [[ -z "$VASTAI_API_KEY" ]] && return
    [[ -f "$MACHINES_CACHE_FILE" ]] && grep -q '"machines"' "$MACHINES_CACHE_FILE" 2>/dev/null || return

    local mid gpu_name total occ_rented price
    while IFS='|' read -r mid gpu_name total occ_rented price; do
        [[ -z "$mid" ]] && continue
        [[ "$occ_rented" =~ ^[0-9]+$ ]] || continue
        local statef="${GPU_RENTED_COUNT_FILE}.${mid}"
        # First sighting — seed silently so a deploy/restart doesn't fake alerts.
        if [[ ! -f "$statef" ]]; then
            echo "$occ_rented" > "$statef"
            continue
        fi
        local prev; prev=$(cat "$statef" 2>/dev/null || echo 0)
        [[ "$prev" =~ ^[0-9]+$ ]] || prev=0
        if (( occ_rented > prev )); then
            local added=$(( occ_rented - prev ))
            log "  GPU RENTAL: +${added} GPU(s) rented on $mid → ${occ_rented}/${total} (listing ~\$${price}/hr)"
            write_event "gpu_rental_change" "{\"machine_id\":\"$mid\",\"gpu_name\":\"$gpu_name\",\"direction\":\"up\",\"delta\":$added,\"rented\":$occ_rented,\"total\":$total,\"rate_estimate\":$price}"
            tg_send "🟢 <b>GPU Rented</b> — $(hostname)
Machine <b>$mid</b> | $gpu_name
Now <b>${occ_rented}/${total}</b> rented (+${added})
Listing rate: ~\$${price}/hr"
            _GPU_OCC_CHANGED=1
        elif (( occ_rented < prev )); then
            local removed=$(( prev - occ_rented ))
            log "  GPU RENTAL: -${removed} GPU(s) freed on $mid → ${occ_rented}/${total} still rented"
            write_event "gpu_rental_change" "{\"machine_id\":\"$mid\",\"gpu_name\":\"$gpu_name\",\"direction\":\"down\",\"delta\":-$removed,\"rented\":$occ_rented,\"total\":$total,\"rate_estimate\":$price}"
            tg_send "🔴 <b>GPU Freed</b> — $(hostname)
Machine <b>$mid</b> | $gpu_name
Now <b>${occ_rented}/${total}</b> rented (-${removed})"
            _GPU_OCC_CHANGED=1
        fi
        echo "$occ_rented" > "$statef"
    done < <(python3 - "$MACHINES_CACHE_FILE" <<'PYEOF' 2>>"$LOG_FILE"
import sys, json, socket
with open(sys.argv[1], encoding='utf-8', errors='replace') as f:
    data = json.load(f)
hn = socket.gethostname()
for m in data.get('machines', []):
    if m.get('hostname', '') != hn:
        continue
    mid = m.get('id', '')
    gpu_name = m.get('gpu_name', 'unknown')
    total = int(m.get('num_gpus', 0) or 0)
    occ = (m.get('gpu_occupancy', '') or '').split()
    occ_rented = sum(1 for c in occ[:total] if c in ('D', 'R'))
    price = float(m.get('listed_gpu_cost') or m.get('min_bid_price', m.get('min_bid', 0)) or 0)
    print('%s|%s|%s|%s|%.4f' % (mid, gpu_name, total, occ_rented, price))
PYEOF
)
}

# bc-based min/max for the target-price model below (bash has no float
# comparison operators, and these are called every machine every cycle).
bc_max() { echo "$(( $(echo "$1 > $2" | bc -l) )) $1 $2" | awk '{print ($1==1)?$2:$3}'; }
bc_min() { echo "$(( $(echo "$1 < $2" | bc -l) )) $1 $2" | awk '{print ($1==1)?$2:$3}'; }

vastai_pricing() {
    [[ -z "$VASTAI_API_KEY" ]] && return
    # PRICING_ENABLED=0 in /etc/gpu_monitor.conf fully disables dynamic
    # re-pricing (e.g. zappa2, 2026-09-02, while its GPU-load stability is
    # still under investigation) without touching rental/occupancy syncing.
    # Defaults to 1 (on) so every other rig's existing behavior is unchanged.
    [[ "${PRICING_ENABLED:-1}" == "0" ]] && { log "PRICING: disabled via PRICING_ENABLED=0 — skipping"; return; }

    log "--- Pricing Check ---"

    # Feed the machine list to the parser as a FILE, never through a shell
    # variable + `echo … | python3 -c`. That old path did not reliably deliver the
    # (large) /machines/ JSON to the parser — pricing saw an empty list and
    # silently skipped everything, even though the same bytes parse fine when read
    # from a file (which is how vastai_check does it). Prefer the cache vastai_check
    # wrote this cycle (avoids a second, rate-limited /machines/ hit); else fetch
    # fresh into a temp file. Either way python reads the file directly.
    local src_file="" fetched_tmp=""
    if [[ -f "$MACHINES_CACHE_FILE" ]] && grep -q '"machines"' "$MACHINES_CACHE_FILE" 2>/dev/null; then
        src_file="$MACHINES_CACHE_FILE"
        log "  Using machine list cached by vastai_check this cycle"
    else
        log "  No usable cache — fetching /machines/ directly"
        fetched_tmp=$(mktemp)
        vastai_get_machines > "$fetched_tmp" 2>/dev/null
        if ! grep -q '"machines"' "$fetched_tmp" 2>/dev/null; then
            log "PRICING: Could not fetch machines"; rm -f "$fetched_tmp"; return
        fi
        src_file="$fetched_tmp"
    fi

    local tmpfile
    tmpfile=$(mktemp)
    python3 - "$src_file" <<'PYEOF' 2>> "$LOG_FILE" > "$tmpfile"
import sys, json, socket
with open(sys.argv[1], encoding='utf-8', errors='replace') as f:
    data = json.load(f)
hn = socket.gethostname()
for m in data.get('machines', []):
    if m.get('hostname', '') != hn:
        continue
    mid      = m.get('id', '')
    rented   = m.get('rented', False)
    if int(m.get('current_rentals_resident', 0) or 0) > 0:
        rented = True
    # current_rentals_running is the reliable "a contract is running" signal
    # (num_running_instances isn't returned by the /machines/ API at all). This
    # catches D-type background jobs that don't always register as resident.
    if int(m.get('current_rentals_running', 0) or 0) > 0:
        rented = True
    if int(m.get('num_running_instances', 0) or 0) > 0:
        rented = True
    listed   = m.get('listed', False)
    gpu_name = m.get('gpu_name', 'unknown')
    # listed_gpu_cost is the on-demand listing price (the blue-button price in Vast.ai console).
    # min_bid_price is the interruptible bid floor — use as fallback only.
    listed_v  = m.get('listed_gpu_cost')
    min_bid_v = m.get('min_bid_price', m.get('min_bid', 0))
    cur_bid   = float(listed_v or min_bid_v or 0)
    num_gpus = int(m.get('num_gpus', 1) or 1)
    # Per-GPU occupancy ('x D D …') → free count, so pricing can tell a
    # PARTIAL rental (some GPUs free) from a FULL one. Confirmed live
    # 2026-07-29 (zappa1, machine 138419): treating anything OTHER than
    # D/R as free (the previous rule) miscounted a freshly-launched
    # instance's 'I' (initializing/transitional — VRAM already allocated,
    # a container already starting) as a free slot, which let vacancy-decay
    # pricing keep cutting the price while that GPU was actually already
    # spoken for. Only 'x' (Vast's actual "nothing here" marker) counts as
    # free now; every other character — D, R, I, or anything not
    # explicitly recognized — counts as occupied. Conservative on purpose:
    # undercounting vacancy (treating a genuinely free slot as occupied)
    # just means one fewer pricing nudge upward toward target; overcounting
    # it (this bug) actively discounted a GPU that already had a renter.
    # If the occupancy string is missing entirely, fall back to the old
    # conservative view (rented ⇒ treat as full ⇒ don't price).
    KNOWN_FREE_CHARS = {'x'}
    occ_chars = (m.get('gpu_occupancy', '') or '').split()
    if occ_chars:
        free_count = sum(1 for c in occ_chars[:num_gpus] if c in KNOWN_FREE_CHARS)
    else:
        free_count = 0 if rented else num_gpus
    end_date = m.get('end_date') or ''
    reliability2 = m.get('reliability2')
    reliability2 = '%.4f' % reliability2 if reliability2 is not None else ''
    print('%s|%s|%s|%s|%s|%s|%s|%s|%s' % (mid, rented, listed, gpu_name, cur_bid, num_gpus, free_count, end_date, reliability2))
PYEOF
    [[ -n "$fetched_tmp" ]] && rm -f "$fetched_tmp"

    while IFS='|' read -r mid rented listed gpu_name cur_bid num_gpus free_count end_epoch reliability2; do

        [[ -z "$mid" ]] && continue

        # Round cur_bid to 4 decimal places to avoid floating point noise in logs/events
        cur_bid=$(printf "%.4f" "$cur_bid" 2>/dev/null || echo "$cur_bid")

        log "  Machine $mid | GPU: $gpu_name x$num_gpus | Listed: $listed | Rented: $rented | Bid: \$$cur_bid/hr"

        local floor
        floor=$(get_price_floor "$gpu_name")

        # Track how long this machine has had a free (unrented) GPU slot to
        # sell, so we can tell "just freed up" apart from "been sitting empty
        # for hours" — see the idle-mode branch below. idle_reset_file marks
        # "already re-anchored to the START_PRICE_DISCOUNT entry point during
        # THIS vacancy" so that re-anchor happens once per vacancy, not every
        # cycle (which would pin the price at the anchor forever instead of
        # climbing back up).
        mkdir -p "$VACANCY_STATE_DIR" 2>/dev/null || true
        local vacancy_file="$VACANCY_STATE_DIR/$mid" idle_reset_file="$VACANCY_STATE_DIR/${mid}.idle_reset" vacancy_secs=0 now_epoch
        local paused_file="$VACANCY_STATE_DIR/${mid}.paused"
        now_epoch=$(date +%s)
        if [[ "${free_count:-0}" -gt 0 ]]; then
            # Vacant. If the machine just came off a short occupied gap (a
            # micro-rental, not a meaningful one), resume the paused vacancy
            # clock instead of starting a fresh one at 0.
            if [[ -f "$paused_file" ]]; then
                local paused_secs paused_since
                read -r paused_secs paused_since < "$paused_file" 2>/dev/null
                paused_secs="${paused_secs:-0}"; paused_since="${paused_since:-$now_epoch}"
                local occupied_secs=$(( now_epoch - paused_since ))
                if (( occupied_secs < VACANCY_RESUME_WINDOW_SECS )); then
                    echo "$(( now_epoch - paused_secs ))" > "$vacancy_file"
                    log "  Machine $mid: micro-rental ended after ${occupied_secs}s — resuming vacancy clock (was ${paused_secs}s, not reset)"
                fi
                rm -f "$paused_file"
            fi
            [[ -f "$vacancy_file" ]] || echo "$now_epoch" > "$vacancy_file"
            local vacant_since
            vacant_since=$(cat "$vacancy_file" 2>/dev/null || echo "$now_epoch")
            # An empty or non-numeric vacancy_file (e.g. truncated by a crash
            # mid-write) would otherwise be treated as 0 by bash arithmetic,
            # making vacancy_secs equal to the raw epoch timestamp.
            [[ "$vacant_since" =~ ^[0-9]+$ ]] || { vacant_since="$now_epoch"; echo "$now_epoch" > "$vacancy_file"; }
            vacancy_secs=$(( now_epoch - vacant_since ))
        else
            # Occupied. On the transition edge (vacancy_file still present),
            # stash the accumulated vacancy into paused_file instead of
            # discarding it outright -- it's only a real reset once occupied
            # for VACANCY_RESUME_WINDOW_SECS (see restore branch above).
            if [[ -f "$vacancy_file" ]]; then
                local prior_vacant_since
                prior_vacant_since=$(cat "$vacancy_file" 2>/dev/null || echo "$now_epoch")
                echo "$(( now_epoch - prior_vacant_since )) $now_epoch" > "$paused_file"
                rm -f "$vacancy_file" "$idle_reset_file" "$DECAY_STATE_DIR/$mid" 2>/dev/null || true
            elif [[ -f "$paused_file" ]]; then
                local paused_secs2 paused_since2
                read -r paused_secs2 paused_since2 < "$paused_file" 2>/dev/null
                paused_since2="${paused_since2:-$now_epoch}"
                if (( now_epoch - paused_since2 >= VACANCY_RESUME_WINDOW_SECS )); then
                    # Occupied long enough now to count as a real rental --
                    # clear the paused vacancy so the NEXT vacancy starts at 0.
                    rm -f "$paused_file"
                fi
            fi
        fi

        # Fetch market stats; parse p25/median/p75/mean in one Python call
        # (avoids quoting fragility of separate inline python -c expressions)
        local stats_json market_price market_median market_p75 market_mean
        local target_value="0" target_label="median"
        stats_json=$(vastai_market_stats "$gpu_name")

        if [[ -n "$stats_json" && "$stats_json" != "null" ]]; then
            local mraw
            mraw=$(python3 - "$stats_json" <<'PYEOF' 2>/dev/null
import json, sys
d = json.loads(sys.argv[1])
print(f"{d.get('p25', 0):.4f}")
print(f"{d.get('median', 0):.4f}")
print(f"{d.get('p75', 0):.4f}")
print(f"{d.get('mean', 0):.4f}")
print(int(d.get('count', 0)))
PYEOF
)
            market_price=$(printf '%s\n' "$mraw" | sed -n '1p')
            market_median=$(printf '%s\n' "$mraw" | sed -n '2p')
            market_p75=$(printf '%s\n' "$mraw" | sed -n '3p')
            market_mean=$(printf '%s\n' "$mraw" | sed -n '4p')
            market_count=$(printf '%s\n' "$mraw" | sed -n '5p')
            [[ -z "$market_price"  ]] && market_price="0"
            [[ -z "$market_median" ]] && market_median="0"
            [[ -z "$market_p75"    ]] && market_p75="0"
            [[ -z "$market_mean"   ]] && market_mean="0"
            [[ -z "$market_count" || ! "$market_count" =~ ^[0-9]+$ ]] && market_count="0"

            # Visibility into actual 5090 (or whatever model) availability
            # behind the percentiles above -- a price increase driven by a
            # thin sample (a handful of offers) isn't the same evidence as
            # one driven by a deep, liquid market. Flag thin samples so a
            # rising target can be sanity-checked against real scarcity
            # instead of taken at face value.
            if (( market_count > 0 && market_count < "${MIN_MARKET_SAMPLE:-5}" )); then
                log "  Machine $mid: market sample is thin (${market_count} non-datacenter ${gpu_name} offers) — percentiles less reliable than usual"
            fi

            # Keep the raw, Vast-advertised (pre-discount) stats around too --
            # solely so the Telegram alert below can show both figures
            # clearly labeled. Without this, the alert silently displayed
            # ONLY the post-MARKET_PRICE_DISCOUNT numbers under plain
            # "median"/"p75"/"mean" labels, indistinguishable from Vast's
            # own advertised stats -- misleading, since Vast's own displayed
            # price already has its listing/commission cut baked in, and a
            # reader had no way to tell our target was already discounted
            # further on top of that. Confirmed flagged live 2026-08-06.
            local market_median_raw="$market_median" market_p75_raw="$market_p75" market_mean_raw="$market_mean"

            # Vast.ai displays prices with ~15% platform markup already baked in.
            # Discount our target so we compete at the real post-fee price.
            if [[ "${MARKET_PRICE_DISCOUNT:-1}" != "1" && "$market_price" != "0" ]]; then
                market_price=$(printf "%.4f" "$(echo "scale=4; $market_price * $MARKET_PRICE_DISCOUNT" | bc)")
                market_median=$(printf "%.4f" "$(echo "scale=4; $market_median * $MARKET_PRICE_DISCOUNT" | bc)")
                [[ "$market_p75"  != "0" ]] && market_p75=$(printf "%.4f" "$(echo "scale=4; $market_p75 * $MARKET_PRICE_DISCOUNT" | bc)")
                [[ "$market_mean" != "0" ]] && market_mean=$(printf "%.4f" "$(echo "scale=4; $market_mean * $MARKET_PRICE_DISCOUNT" | bc)")
                log "  Machine $mid: market prices after ${MARKET_PRICE_DISCOUNT} discount → p25=\$$market_price median=\$$market_median p75=\$$market_p75 mean=\$$market_mean"
            fi

            # Pick the configured target stat, falling back to median if the
            # chosen one is unset/unavailable/unrecognized.
            case "$PRICE_TARGET_STAT" in
                p75)    target_value="$market_p75";  target_label="p75" ;;
                mean)   target_value="$market_mean"; target_label="mean" ;;
                p25)    target_value="$market_price"; target_label="p25" ;;
                *)      target_value="$market_median"; target_label="median" ;;
            esac
            if [[ "$target_value" == "0" ]]; then
                target_value="$market_median"; target_label="median"
            fi

            # Write market_snapshot event — pass JSON via argv to avoid shell quoting issues
            local snap_json
            snap_json=$(python3 - "$stats_json" "$mid" "$gpu_name" "$num_gpus" "$cur_bid" <<'PYEOF' 2>/dev/null
import json, sys
stats   = json.loads(sys.argv[1])
mid_v   = sys.argv[2]
gpu_n   = sys.argv[3]
n_gpus  = int(sys.argv[4])
my_p    = float(sys.argv[5])
stats.update({
    'machine_id':   mid_v,
    'gpu_name':     gpu_n,
    'num_gpus':     n_gpus,
    'my_price':     my_p,
    'below_median': my_p < stats.get('median', 99),
})
print(json.dumps(stats))
PYEOF
)
            [[ -n "$snap_json" ]] && write_event "market_snapshot" "$snap_json"

            # Below-target Telegram alert (throttled to once per 4 hours per
            # machine) — compares against whichever stat PRICE_TARGET_STAT
            # picked (median by default, p75/mean for a verified rig priced
            # at a premium), not always the raw median.
            if [[ -n "$target_value" && "$target_value" != "0" ]] && \
               (( $(echo "$cur_bid < $target_value - 0.02" | bc -l) )); then
                local alert_file="/var/tmp/gpu_mkt_alert_${mid}"
                local now_ts last_ts=0
                now_ts=$(date +%s)
                [[ -f "$alert_file" ]] && last_ts=$(cat "$alert_file" 2>/dev/null || echo 0)
                if (( now_ts - last_ts > 14400 )); then
                    local rented_tag=""
                    [[ "$rented" == "True" && "${free_count:-0}" -le 0 ]] && rented_tag="
<i>Fully rented — auto-pricing paused. Check market page for trends.</i>"
                    [[ "$rented" == "True" && "${free_count:-0}" -gt 0 ]] && rented_tag="
<i>Partially rented — ${free_count} free GPU(s) still auto-pricing.</i>"
                    tg_send "⚠️ <b>Price Below Target</b> — $(hostname)
Machine <b>$mid</b> | $gpu_name x${num_gpus}
Your price: <b>\$$cur_bid/hr</b>
Target (${target_label}, ${MARKET_PRICE_DISCOUNT:-1}x of Vast's advertised price): <b>\$$target_value/hr</b> | median: \$$market_median | p75: \$$market_p75 | mean: \$$market_mean
<i>Vast advertised (before our discount): median \$$market_median_raw | p75 \$$market_p75_raw | mean \$$market_mean_raw</i>$rented_tag"
                    echo "$now_ts" > "$alert_file"
                    log "  BELOW-TARGET ALERT sent: \$$cur_bid < ${target_label} \$$target_value"
                fi
            else
                rm -f "/var/tmp/gpu_mkt_alert_${mid}" 2>/dev/null || true
            fi
        else
            market_price="0"
            market_median="0"
            market_p75="0"
            market_mean="0"
            market_count="0"
            target_value="0"
            target_label="median"
            log "  Machine $mid: market data unavailable"
        fi

        # Skip unlisted machines (fully rented machines auto-unlist on Vast.ai)
        if [[ "$listed" != "True" ]]; then
            log "  Machine $mid: not listed — skipping price adjustment"
            continue
        fi
        # FULLY rented (no free GPUs) no longer skips pricing outright — it
        # still can't touch the open contract's locked-in rate, but the
        # LISTED ask matters for whenever this contract ends and the machine
        # re-lists, so it's worth ratcheting UP toward target while full
        # instead of sitting frozen at whatever price attracted the renter
        # (previously this branch just skipped entirely, so the ask could
        # never rise into demand). Deliberately one-directional: below, the
        # down-adjustment branch explicitly excludes fully_rented, since
        # there's no free inventory a lower ask would even attract right
        # now — only the below-target up-ratchet applies while full.
        local fully_rented=0
        if [[ "$rented" == "True" && "${free_count:-0}" -le 0 ]]; then
            fully_rented=1
            log "  Machine $mid: fully rented — ratcheting toward ${target_label} only (no downward moves while full)"
        elif [[ "$rented" == "True" ]]; then
            log "  Machine $mid: partially rented — ${free_count} free GPU(s), pricing them toward ${target_label}"
        fi

        # How long this machine has been CONTINUOUSLY fully rented, so the
        # up-ratchet below (gated by RATCHET_FULL_MIN_SECS) can tell a brief
        # full-occupancy blip from sustained demand. Mirrors the vacancy_file
        # pattern above but tracks the opposite state.
        local full_state_file="$VACANCY_STATE_DIR/${mid}.full_since" fully_rented_secs=0
        if (( fully_rented )); then
            [[ -f "$full_state_file" ]] || echo "$now_epoch" > "$full_state_file"
            local full_since
            full_since=$(cat "$full_state_file" 2>/dev/null || echo "$now_epoch")
            fully_rented_secs=$(( now_epoch - full_since ))
        else
            rm -f "$full_state_file" 2>/dev/null || true
        fi

        # Occupancy-confirmed fully vacant, independent of Vast's own $rented
        # flag -- that flag can lag the real gpu_occupancy string by a cycle
        # or more (confirmed live 2026-07-31: right after a gpu-monitor
        # restart, $rented read stale "True" while gpu_occupancy already
        # showed "x x", causing the up-ratchet branch below -- which only
        # ever checked $rented -- to raise a manually-set $0.376 back to the
        # $0.423 target even though the machine was actually empty). Use the
        # occupancy-derived free_count as the source of truth for "is this
        # genuinely vacant" instead of trusting $rented alone.
        local fully_vacant=0
        [[ "${free_count:-0}" -ge "$num_gpus" ]] && fully_vacant=1

        # ── Target-price model (2026-07-30 redesign) ──────────────────────
        # Smooth median/mean per machine (EWMA) so a single noisy market
        # sample doesn't whipsaw the target -- raw samples swung $0.04-0.07
        # cycle to cycle live on 2026-07-30.
        mkdir -p "$MARKET_SMOOTH_STATE_DIR" "$LAST_SUCCESS_STATE_DIR" 2>/dev/null || true
        local smooth_file="$MARKET_SMOOTH_STATE_DIR/$mid"
        local smoothed_median="$market_median" smoothed_mean="$market_mean" smoothed_p75="$market_p75"
        if [[ "$market_median" != "0" && "$market_mean" != "0" ]]; then
            local prev_smed="$market_median" prev_smean="$market_mean" prev_smp75="$market_p75"
            if [[ -f "$smooth_file" ]]; then
                read -r prev_smed prev_smean prev_smp75 < "$smooth_file" 2>/dev/null
                prev_smed="${prev_smed:-$market_median}"; prev_smean="${prev_smean:-$market_mean}"; prev_smp75="${prev_smp75:-$market_p75}"
            fi
            smoothed_median=$(printf "%.4f" "$(echo "scale=4; $MARKET_SMOOTH_ALPHA * $market_median + (1 - $MARKET_SMOOTH_ALPHA) * $prev_smed" | bc)")
            smoothed_mean=$(printf "%.4f" "$(echo "scale=4; $MARKET_SMOOTH_ALPHA * $market_mean + (1 - $MARKET_SMOOTH_ALPHA) * $prev_smean" | bc)")
            smoothed_p75=$(printf "%.4f" "$(echo "scale=4; $MARKET_SMOOTH_ALPHA * $market_p75 + (1 - $MARKET_SMOOTH_ALPHA) * $prev_smp75" | bc)")
            echo "$smoothed_median $smoothed_mean $smoothed_p75" > "$smooth_file"
        elif [[ -f "$smooth_file" ]]; then
            read -r smoothed_median smoothed_mean smoothed_p75 < "$smooth_file" 2>/dev/null
        fi
        smoothed_median="${smoothed_median:-0}"; smoothed_mean="${smoothed_mean:-0}"; smoothed_p75="${smoothed_p75:-0}"

        # Clamp smoothed_mean/smoothed_p75 to MARKET_STAT_MAX_MULT x
        # smoothed_median before they're used for anything below. See
        # MARKET_STAT_MAX_MULT's setup comment -- without this, a handful of
        # outlier listings can drag mean/p75 to 10-50x median in one poll and
        # feed straight into the fully_rented ratchet target.
        if (( $(echo "$smoothed_median > 0" | bc -l) )); then
            local market_stat_cap
            market_stat_cap=$(printf "%.4f" "$(echo "scale=4; $smoothed_median * $MARKET_STAT_MAX_MULT" | bc)")
            if (( $(echo "$smoothed_mean > $market_stat_cap" | bc -l) )); then
                log "  Machine $mid: smoothed_mean \$$smoothed_mean is outlier-polluted (>${MARKET_STAT_MAX_MULT}x median \$$smoothed_median) — capping to \$$market_stat_cap"
                smoothed_mean="$market_stat_cap"
            fi
            if (( $(echo "$smoothed_p75 > $market_stat_cap" | bc -l) )); then
                log "  Machine $mid: smoothed_p75 \$$smoothed_p75 is outlier-polluted (>${MARKET_STAT_MAX_MULT}x median \$$smoothed_median) — capping to \$$market_stat_cap"
                smoothed_p75="$market_stat_cap"
            fi
        fi

        # Remember the last price that actually had a renter attached, so a
        # vacancy right after a rental ends starts near what just worked
        # instead of resetting all the way to mean.
        local success_file="$LAST_SUCCESS_STATE_DIR/$mid" last_success="0"
        [[ "$rented" == "True" ]] && echo "$cur_bid" > "$success_file"
        [[ -f "$success_file" ]] && last_success=$(cat "$success_file" 2>/dev/null || echo "0")

        # last_success is meant to keep the ask from resetting all the way to
        # mean right after a normal rental ends -- but a rental that happened
        # to land during a brief market spike anchors it there permanently,
        # since nothing ever lowers it except a NEW (lower) rental actually
        # landing. Confirmed live 2026-08-24 on zappa1: raw market median
        # spiked to $1.28/hr for one sample window, a rental landed near
        # that spike, last_success got pinned at $0.71, and the ask kept
        # climbing back toward that stale floor for hours afterward even as
        # the smoothed median settled back to ~$0.30 -- a >2x gap between
        # what the ask targeted and what the market actually supported. Cap
        # last_success at LAST_SUCCESS_MAX_MULT x the CURRENT smoothed mean
        # so a one-off spike can't outlive the market condition that caused
        # it, while still letting a normal-range last_success do its job.
        if (( $(echo "$smoothed_mean > 0 && $last_success > $smoothed_mean * $LAST_SUCCESS_MAX_MULT" | bc -l) )); then
            log "  Machine $mid: last_success \$$last_success is stale (>${LAST_SUCCESS_MAX_MULT}x current mean \$$smoothed_mean) — capping"
            last_success=$(printf "%.4f" "$(echo "scale=4; $smoothed_mean * $LAST_SUCCESS_MAX_MULT" | bc)")
        fi

        local target target_label
        if (( fully_rented )); then
            # Occupancy proves the ask isn't scaring anyone off -- chase the
            # upper band, capped at p75 so a couple of premium outliers can't
            # drag the ask past what the average renter actually pays.
            target=$(bc_min "$smoothed_mean" "$smoothed_p75")
            [[ "$target" == "0" ]] && target="$smoothed_median"
            target_label="min(mean,p75)"
        elif [[ "$rented" == "True" ]]; then
            # Partial rental: hold near whatever price is already
            # demonstrated to work, not the (higher) full-vacancy target.
            target=$(bc_max "$smoothed_median" "$last_success")
            target_label="max(median,last_success)"
        else
            # Fully vacant: stay just above median (blended toward mean by
            # VACANT_TARGET_BLEND), floored at 98% of the last price that
            # actually attracted a renter so the ask doesn't reset all the
            # way back to mean the moment a rental ends.
            local blend_target
            blend_target=$(printf "%.4f" "$(echo "scale=4; $smoothed_median + $VACANT_TARGET_BLEND * ($smoothed_mean - $smoothed_median)" | bc)")
            if (( $(echo "$last_success > 0" | bc -l) )); then
                local last_success_floor
                last_success_floor=$(printf "%.4f" "$(echo "scale=4; $last_success * 0.98" | bc)")
                target=$(bc_max "$blend_target" "$last_success_floor")
            else
                target="$blend_target"
            fi
            target_label="vacant-base"
        fi
        if [[ -z "$target" || "$target" == "0" ]]; then
            target="$floor"
            target_label="floor"
            log "  Machine $mid: market data unavailable, targeting floor \$$floor"
        fi

        local vacancy_hours=$(( vacancy_secs / 3600 ))
        local idle_mode=0
        [[ "${free_count:-0}" -gt 0 ]] && (( vacancy_secs >= IDLE_LISTING_THRESHOLD )) && idle_mode=1

        log "  Machine $mid: market p25=\$$market_price | median=\$$market_median | p75=\$$market_p75 | mean=\$$market_mean | available=${market_count:-0} offers | smoothed median=\$$smoothed_median mean=\$$smoothed_mean | last_success=\$$last_success | target(${target_label})=\$$target | floor=\$$floor | current=\$$cur_bid | vacant=${vacancy_hours}h$([[ $idle_mode -eq 1 ]] && echo ' (idle mode)')"

        # Trace-level decision inputs -- added 2026-07-31 to diagnose a
        # reproducible case (zappa1, machine 138419) where a manually-set
        # below-target price got raised back toward target on a cycle where
        # neither RATCHET_UP_WHILE_FULL nor RATCHET_UP_WHILE_VACANT should
        # have allowed it. Logs the EXACT raw inputs each branch condition
        # actually evaluates against, so the next occurrence pinpoints which
        # branch fired instead of requiring after-the-fact inference from
        # the summary line above.
        log "  Machine $mid: [TRACE] rented=$rented free_count=$free_count num_gpus=$num_gpus fully_rented=$fully_rented fully_rented_secs=$fully_rented_secs fully_vacant=$fully_vacant vacancy_secs=$vacancy_secs idle_mode=$idle_mode idle_reset_file_exists=$([[ -f "$idle_reset_file" ]] && echo yes || echo no) RATCHET_UP_WHILE_FULL='${RATCHET_UP_WHILE_FULL:-1}' RATCHET_UP_WHILE_VACANT='${RATCHET_UP_WHILE_VACANT:-1}' RATCHET_UP_WHILE_PARTIAL='${RATCHET_UP_WHILE_PARTIAL:-1}' RATCHET_FULL_MIN_SECS='${RATCHET_FULL_MIN_SECS:-1800}' listed=$listed reliability2=${reliability2:-unknown}"

        # Random 1-2¢ step, either direction, applied below whenever more
        # than 2¢ off ${target_label} (or walking up from the start_price
        # anchor computed below, which is also more than 2¢ under target).
        local up_cents=$(( RANDOM % (PRICE_ADJUST_UP_MAX - PRICE_ADJUST_UP_MIN + 1) + PRICE_ADJUST_UP_MIN ))
        local down_cents=$(( RANDOM % (PRICE_ADJUST_DOWN_MAX - PRICE_ADJUST_DOWN_MIN + 1) + PRICE_ADJUST_DOWN_MIN ))

        # Depressed reliability2 already suppresses this listing's marketplace
        # ranking -- see RELIABILITY_RATCHET_THRESHOLD's setup comment above.
        # Slow (not stop) the up-step so price doesn't fight the recovery.
        if [[ -n "$reliability2" ]] && (( $(echo "$reliability2 < ${RELIABILITY_RATCHET_THRESHOLD:-0.90}" | bc -l) )); then
            local up_cents_before=$up_cents
            up_cents=$(( (up_cents + RELIABILITY_SLOW_RATCHET_DIVISOR - 1) / RELIABILITY_SLOW_RATCHET_DIVISOR ))
            (( up_cents < 1 )) && up_cents=1
            log "  Machine $mid: reliability2=$reliability2 below ${RELIABILITY_RATCHET_THRESHOLD:-0.90} — slowing ratchet-up ${up_cents_before}¢ → ${up_cents}¢"
        fi

        local adjust_up adjust_down
        adjust_up=$(printf "%.4f" "$(echo "scale=4; $up_cents / 100" | bc)")
        adjust_down=$(printf "%.4f" "$(echo "scale=4; $down_cents / 100" | bc)")

        # Low, attractive opening anchor for a never-priced machine or one
        # that just crossed the idle threshold: fee-adjusted median x
        # (1 - START_PRICE_DISCOUNT) — deliberately based on median, not the
        # (higher) mean target, so the opening price is aggressive relative
        # to where it's climbing toward. Falls back to the hard floor if
        # market median isn't available this cycle.
        local start_price="$floor"
        if [[ -n "$market_median" && "$market_median" != "0" ]]; then
            start_price=$(printf "%.4f" "$(echo "scale=4; $market_median * (1 - $START_PRICE_DISCOUNT)" | bc)")
        fi

        local new_price direction
        if [[ "${DECAY_PRICING:-0}" == "1" ]] && [[ "${free_count:-0}" -eq "$num_gpus" ]]; then
            # Continuous vacancy-decay (opt-in — see DECAY_PRICING's setup
            # comment above). Requires the WHOLE machine free (free_count
            # == num_gpus), never a partial rental. Confirmed live
            # 2026-07-29 (zappa1): demand was already showing up at
            # $0.38-0.44 (three fresh instances launched in that band) while
            # one GPU sat genuinely free -- aggressively decaying a
            # partially-occupied listing toward floor in that situation
            # would have undercut a price the market had already shown it
            # would pay. A partial rental instead falls through to the
            # existing gentler ratchet-up-toward-target branch below, same
            # as it always has. Holds near target for DECAY_GRACE_HOURS,
            # then walks linearly down to floor over the next DECAY_HOURS.
            # Monotonic while vacant — never ticks back up mid-vacancy even
            # if this cycle's fresh market pull moved target higher than
            # last cycle's.
            mkdir -p "$DECAY_STATE_DIR" 2>/dev/null || true
            local decay_file="$DECAY_STATE_DIR/$mid"
            local vacancy_hours_f decay_t decay_price
            vacancy_hours_f=$(printf "%.4f" "$(echo "scale=4; $vacancy_secs / 3600" | bc)")
            decay_t=$(printf "%.6f" "$(echo "scale=6; ($vacancy_hours_f - $DECAY_GRACE_HOURS) / $DECAY_HOURS" | bc)")
            (( $(echo "$decay_t < 0" | bc -l) )) && decay_t="0"
            (( $(echo "$decay_t > 1" | bc -l) )) && decay_t="1"
            decay_price=$(printf "%.4f" "$(echo "scale=4; $target - ($target - $floor) * $decay_t" | bc)")
            (( $(echo "$decay_price < $floor" | bc -l) )) && decay_price="$floor"
            if [[ -f "$decay_file" ]]; then
                local last_decay
                last_decay=$(cat "$decay_file" 2>/dev/null || echo "$decay_price")
                (( $(echo "$decay_price > $last_decay" | bc -l) )) && decay_price="$last_decay"
            fi
            echo "$decay_price" > "$decay_file"
            new_price="$decay_price"
            direction="↓ decay (vacant ${vacancy_hours}h, t=${decay_t}, ${target_label} \$$target → floor \$$floor over ${DECAY_GRACE_HOURS}h grace + ${DECAY_HOURS}h decay)"
        elif (( $(echo "${cur_bid:-0} < 0.01" | bc -l) )); then
            new_price="$start_price"
            direction="↑ (was \$0 — anchored to median-${START_PRICE_DISCOUNT} \$$start_price)"
        elif (( $(echo "$cur_bid < $floor" | bc -l) )); then
            if [[ -n "$reliability2" ]] && (( $(echo "$reliability2 < ${RELIABILITY_RATCHET_THRESHOLD:-0.90}" | bc -l) )); then
                # Same reliability-dampening as the ratchet-up branch below,
                # applied to the floor-clamp too. Confirmed live 2026-09-30
                # (zappa1, machine 138419): reliability2 fell 0.80->0.59 in
                # under an hour (GPU0 handle/power-limit error, renter left
                # with GPU_ERROR) while vacancy-decay had walked price to
                # $0.32 (below the $0.42 floor); next cycle snapped straight
                # back to $0.42 in one step, fighting the reliability
                # recovery the same way an undamped target-ratchet would.
                # Step toward the floor gradually instead of snapping.
                local floor_gap floor_step
                floor_gap=$(printf "%.4f" "$(echo "scale=4; $floor - $cur_bid" | bc)")
                floor_step=$(printf "%.4f" "$(echo "scale=4; $floor_gap / ${RELIABILITY_SLOW_RATCHET_DIVISOR:-3}" | bc)")
                (( $(echo "$floor_step < 0.01" | bc -l) )) && floor_step="0.01"
                new_price=$(printf "%.4f" "$(echo "scale=4; $cur_bid + $floor_step" | bc)")
                (( $(echo "$new_price > $floor" | bc -l) )) && new_price="$floor"
                direction="↑ (below floor \$$floor, reliability2=$reliability2 — stepping toward floor \$$new_price instead of snapping)"
            else
                new_price="$floor"
                direction="↑ (below floor \$$floor)"
            fi
        elif (( idle_mode )) && [[ ! -f "$idle_reset_file" ]]; then
            # Just crossed IDLE_LISTING_THRESHOLD unrented — re-anchor to the
            # same low entry point a fresh listing gets, once per vacancy
            # (idle_reset_file prevents re-anchoring every cycle, which would
            # pin the price at the anchor instead of climbing back up). From
            # the next cycle on, this machine falls through to the below-target
            # check below — but that only climbs once $rented confirms the
            # discount actually attracted someone (see that branch).
            #
            # Must be $start_price (the aggressive low anchor), NOT $target --
            # $target can be inflated by last_success (max(median,last_success)
            # for a partial rental) and end up ABOVE the current ask. Confirmed
            # live 2026-08-25 on zappa1: idle-reset jumped $0.31 -> $0.4347 in
            # one step (target, not start_price), raising the ask 40% while
            # SITTING IDLE -- exactly backwards from "re-anchor low to
            # re-attract a renter". Clamped to never exceed the current price
            # either, so this branch can only ever move the ask down.
            touch "$idle_reset_file" 2>/dev/null || true
            new_price=$(bc_min "$start_price" "$cur_bid")
            direction="↓ (idle ${vacancy_hours}h+ unrented — re-anchored to entry point \$$new_price to re-attract)"
        elif (( fully_rented )) && (( $(echo "$cur_bid > $target + 0.02" | bc -l) )); then
            # Fully rented and above target — hold rather than lower. There's
            # no free inventory a lower ask would attract right now, so a
            # downward move here would only give away margin on the eventual
            # re-list for no reason; see the fully_rented set-up above.
            log "  Machine $mid: fully rented and above ${target_label} (\$$target) — holding at \$$cur_bid (no downward moves while full)"
            continue
        elif (( fully_rented )) && [[ "${RATCHET_UP_WHILE_FULL:-1}" != "1" ]] && (( $(echo "$cur_bid < $target - 0.02" | bc -l) )); then
            # Occupancy-first mode (RATCHET_UP_WHILE_FULL=0, per-rig override
            # -- e.g. zappa1, where a newer host benefits from staying priced
            # to build utilization/reliability rather than chasing margin):
            # don't raise the re-list ask just because the machine happens to
            # be full right now. The current contract's price is already
            # locked in regardless (Vast fixes on-demand terms at rental
            # creation -- this only ever affected the future re-list ask
            # anyway), so ratcheting up here only risks pricing the NEXT
            # tenant out and hurting occupancy, with no effect on this rental.
            log "  Machine $mid: fully rented, below ${target_label} (\$$target) — RATCHET_UP_WHILE_FULL=0, holding re-list ask at \$$cur_bid"
            continue
        elif (( $(echo "$cur_bid > $target + 0.02" | bc -l) )); then
            new_price=$(printf "%.4f" "$(echo "scale=4; $cur_bid - $adjust_down" | bc)")
            direction="↓ ${down_cents}¢ (above ${target_label})"
        elif (( fully_vacant )) && [[ "${RATCHET_UP_WHILE_VACANT:-1}" != "1" ]] && (( $(echo "$cur_bid < $target - 0.02" | bc -l) )); then
            # Occupancy (free_count) says genuinely empty, even if $rented
            # is stale-True this cycle -- see RATCHET_UP_WHILE_VACANT's
            # setup comment above. Hold instead of climbing back toward
            # target; DECAY_PRICING (if enabled) still applies below and can
            # lower this further, just never raise it.
            log "  Machine $mid: occupancy-confirmed fully vacant, below ${target_label} (\$$target) — RATCHET_UP_WHILE_VACANT=0, holding at \$$cur_bid"
            continue
        elif [[ "$rented" == "True" ]] && (( ! fully_rented )) && (( ! fully_vacant )) && (( vacancy_secs >= STEPDOWN_DELAY_SECS )) && (( $(echo "$cur_bid > $floor" | bc -l) )); then
            # Partially rented, and the still-free slot(s) have sat unrented
            # past STEPDOWN_DELAY_SECS -- same instinct as the fully-vacant
            # step-down below, just missing from this branch until now. An
            # occupied GPU's contract price is already locked in regardless
            # of what happens here; this only affects the free slot's re-list
            # ask, which was otherwise climbing toward target forever with no
            # step-down, as long as *any* GPU on the machine stayed rented.
            #
            # MUST come before the RATCHET_UP_WHILE_PARTIAL hold branch below:
            # that branch's only condition is cur_bid < target, true almost
            # always, so with RATCHET_UP_WHILE_PARTIAL=0 (zappa1) it matched
            # and `continue`d every cycle regardless of vacancy_secs, making
            # this step-down unreachable dead code since it was added
            # 2026-10-04. Confirmed live: GPU0 sat unrented a full week
            # pinned at the $0.42 floor with zero price movement either way.
            local stepdown_cents_p=$(( RANDOM % (STEPDOWN_CENTS_MAX - STEPDOWN_CENTS_MIN + 1) + STEPDOWN_CENTS_MIN ))
            local stepdown_amt_p
            stepdown_amt_p=$(printf "%.4f" "$(echo "scale=4; $stepdown_cents_p / 100" | bc)")
            new_price=$(printf "%.4f" "$(echo "scale=4; $cur_bid - $stepdown_amt_p" | bc)")
            direction="↓ ${stepdown_cents_p}¢ (partially rented, free slot vacant ${vacancy_hours}h+ — stepping toward floor \$$floor)"
        elif [[ "$rented" == "True" ]] && (( ! fully_rented )) && (( ! fully_vacant )) && [[ "${RATCHET_UP_WHILE_PARTIAL:-1}" != "1" ]] && (( $(echo "$cur_bid < $target - 0.02" | bc -l) )); then
            # Partially rented (some GPUs occupied, at least one still free) --
            # distinct from both branches above, and NOT gated by either of
            # their flags. Confirmed live 2026-08-06 (zappa1, 2-GPU machine):
            # a 1-GPU rental landed at $0.27-0.30, then the re-list ask for
            # the still-free GPU climbed $0.27 -> $0.30 -> $0.35 over the next
            # hour via this exact branch, unaffected by RATCHET_UP_WHILE_FULL
            # or RATCHET_UP_WHILE_VACANT. Same reasoning as those flags: the
            # occupied GPU's contract price is already locked in regardless,
            # so holding here only affects the free GPU's re-list ask.
            log "  Machine $mid: partially rented, below ${target_label} (\$$target) — RATCHET_UP_WHILE_PARTIAL=0, holding re-list ask at \$$cur_bid"
            continue
        elif (( fully_rented )) && (( fully_rented_secs < RATCHET_FULL_MIN_SECS )) && (( $(echo "$cur_bid < $target - 0.02" | bc -l) )); then
            # Fully rented, below target, and RATCHET_UP_WHILE_FULL=1 (the
            # branch above already handled ==0) -- but not yet fully rented
            # long enough to trust it. A brief full-occupancy blip (a short
            # serverless/benchmark job filling the last slot) isn't evidence
            # the market supports a higher sustained price; see
            # RATCHET_FULL_MIN_SECS's setup comment above.
            log "  Machine $mid: fully rented for only ${fully_rented_secs}s (<${RATCHET_FULL_MIN_SECS}s required), below ${target_label} (\$$target) — holding at \$$cur_bid until occupancy is sustained"
            continue
        elif [[ "$rented" == "True" ]] && (( $(echo "$cur_bid < $target - 0.02" | bc -l) )); then
            new_price=$(printf "%.4f" "$(echo "scale=4; $cur_bid + $adjust_up" | bc)")
            direction="↑ ${up_cents}¢ (below ${target_label})"
        elif (( $(echo "$cur_bid < $target - 0.02" | bc -l) )); then
            # Below target but currently vacant (no GPU on this machine is
            # rented) — hold instead of climbing. Confirmed live 2026-07-23:
            # a machine re-anchored to an attractive discount after an idle
            # streak would otherwise creep back up 1-2¢/cycle purely from
            # elapsed time, with zero evidence the discount ever attracted a
            # renter — undoing the point of the re-anchor before it had a
            # chance to work. Climbing back toward ${target_label} now only
            # resumes once $rented confirms demand at the current price.
            #
            # But holding FLAT forever isn't right either once it's been
            # vacant a while past STEPDOWN_DELAY_SECS — same instinct as
            # manually nudging a stale listing down, just automated and
            # gradual (a small step per cycle, not a lump jump to floor).
            if (( vacancy_secs >= STEPDOWN_DELAY_SECS )) && (( $(echo "$cur_bid > $floor" | bc -l) )); then
                local stepdown_cents=$(( RANDOM % (STEPDOWN_CENTS_MAX - STEPDOWN_CENTS_MIN + 1) + STEPDOWN_CENTS_MIN ))
                local stepdown_amt
                stepdown_amt=$(printf "%.4f" "$(echo "scale=4; $stepdown_cents / 100" | bc)")
                new_price=$(printf "%.4f" "$(echo "scale=4; $cur_bid - $stepdown_amt" | bc)")
                direction="↓ ${stepdown_cents}¢ (vacant ${vacancy_hours}h+ — stepping toward floor \$$floor)"
            else
                log "  Machine $mid: below ${target_label} (\$$target) but vacant — holding at \$$cur_bid (climb resumes once rented)"
                continue
            fi
        else
            log "  Machine $mid: within 2¢ of ${target_label} (\$$target) — no change"
            continue
        fi

        if (( $(echo "$new_price < $floor" | bc -l) )); then
            new_price="$floor"
            direction="↑ floored at \$$floor"
        fi

        # Branch-independent safety clamp: no matter which of the branches
        # above decided to raise the price, never let it exceed cur_bid
        # while RATCHET_UP_WHILE_FULL/VACANT=0 applies. Confirmed live
        # 2026-07-31 (zappa1, machine 138419): the dedicated elif guards
        # above matched every logged condition (fully_vacant=1,
        # RATCHET_UP_WHILE_VACANT='0', cur_bid < target-0.02) yet the price
        # still moved from $0.37 to $0.419 that cycle -- something in the
        # elif chain let it through despite the guard, still unexplained.
        # Rather than keep chasing which branch misfired, enforce the
        # invariant unconditionally right before the price is actually sent,
        # so it holds regardless of which upstream branch computed the raise.
        #
        # The cap is never below the floor: the floor clamp above runs first,
        # and capping at a below-floor cur_bid undid it every cycle. zappa2
        # 2026-11-02: the ask sat at $0.40-0.42 under its $0.45 floor while
        # partially rented ("negligible change, skipping"), and a 4-GPU
        # TensorCash contract took it at $0.40.
        local hold_cap
        hold_cap=$(bc_max "$cur_bid" "$floor")
        if (( fully_vacant )) && [[ "${RATCHET_UP_WHILE_VACANT:-1}" != "1" ]] && (( $(echo "$new_price > $hold_cap" | bc -l) )); then
            log "  Machine $mid: RATCHET_UP_WHILE_VACANT=0 safety clamp -- computed \$$new_price > current \$$cur_bid while fully vacant, capping at \$$hold_cap"
            new_price="$hold_cap"
        fi
        if (( fully_rented )) && [[ "${RATCHET_UP_WHILE_FULL:-1}" != "1" ]] && (( $(echo "$new_price > $hold_cap" | bc -l) )); then
            log "  Machine $mid: RATCHET_UP_WHILE_FULL=0 safety clamp -- computed \$$new_price > current \$$cur_bid while fully rented, capping at \$$hold_cap"
            new_price="$hold_cap"
        fi
        if [[ "$rented" == "True" ]] && (( ! fully_rented )) && (( ! fully_vacant )) && [[ "${RATCHET_UP_WHILE_PARTIAL:-1}" != "1" ]] && (( $(echo "$new_price > $hold_cap" | bc -l) )); then
            log "  Machine $mid: RATCHET_UP_WHILE_PARTIAL=0 safety clamp -- computed \$$new_price > current \$$cur_bid while partially rented, capping at \$$hold_cap"
            new_price="$hold_cap"
        fi

        if (( $(echo "($new_price - $cur_bid)^2 < 0.0001" | bc -l) )); then
            log "  Machine $mid: negligible change, skipping"
            continue
        fi

        # Prefer Vast's own real end_date (confirmed to match the account
        # console's "Contract end" exactly -- see vastai_check()'s comment
        # above) over the rough MAX_RENTAL_DAYS guess, so the dashboard's
        # "ends ~" doesn't stay pinned to whatever the ORIGINAL rental_start
        # event estimated on day one, even after the underlying tenant has
        # renewed/changed multiple times since (confirmed live 2026-07-31,
        # machine 138419: dashboard showed "ends ~2026-07-31", the exact
        # estimate from the 2026-06-28 rental_start, despite the machine
        # having been continuously rented and repriced dozens of times since).
        local expire_date
        if expire_date=$(epoch_to_date "$end_epoch") && [[ -n "$expire_date" ]]; then
            :
        else
            expire_date=$(estimated_expire_date)
        fi

        log "  Machine $mid: \$$cur_bid → \$$new_price/hr $direction (max rental: $expire_date)"

        if vastai_set_price "$mid" "$new_price" "$floor" "${reliability2:-}"; then
            log "  Machine $mid: price updated OK"
            tg_send "💰 <b>Price Adjusted</b> — $(hostname)
Machine: <b>$mid</b> | GPU: $gpu_name x$num_gpus
<b>\$$cur_bid → \$$new_price/hr</b> $direction
Target (${target_label}): \$$target/hr | p25: \$$market_price | median: \$$market_median | p75: \$$market_p75 | mean: \$$market_mean | Floor: \$$floor/hr"
            write_event "price_change" "{\"machine_id\":\"$mid\",\"gpu_name\":\"$gpu_name\",\"num_gpus\":$num_gpus,\"old_price\":$cur_bid,\"new_price\":$new_price,\"market_price\":$market_price,\"market_median\":$market_median,\"market_p75\":$market_p75,\"market_mean\":$market_mean,\"smoothed_median\":$smoothed_median,\"smoothed_mean\":$smoothed_mean,\"smoothed_p75\":$smoothed_p75,\"last_success_price\":$last_success,\"target_stat\":\"$target_label\",\"target_value\":$target,\"floor\":$floor,\"expire_date\":\"$expire_date\",\"idle_mode\":$([[ $idle_mode -eq 1 ]] && echo true || echo false),\"vacancy_hours\":$vacancy_hours}"
        else
            log "  Machine $mid: price update FAILED"
        fi

    done < "$tmpfile"

    rm -f "$tmpfile"
    log "--- End Pricing Check ---"
}

# ─────────────────────────────────────────────
# Main loop
# ─────────────────────────────────────────────
main() {
    tg_load_chat_id

    local host
    host=$(hostname)

    log "======================================"
    log "GPU Monitor started (PID $$) on $host"
    if [[ -n "$GPU_POWER_LIMIT" ]]; then
        log "Power limit         : ${GPU_POWER_LIMIT}W per GPU (manual override)"
    else
        # Built from the POWER_LIMITS array itself (not hardcoded numbers) so
        # this line can't silently drift out of sync with the actual curve
        # the way it did before 2026-07-20 (still said 500/300 after the
        # base was raised to 575/325).
        local plsumm="" rule patt rest base
        for rule in "${POWER_LIMITS[@]}"; do
            patt="${rule%%:*}"; rest="${rule#*:}"; base="${rest%%:*}"
            plsumm+="${patt}=${base}W, "
        done
        log "Power limit         : per-model (${plsumm%, }, fallback=${POWER_LIMIT_FALLBACK}W)"
    fi
    log "Temp threshold      : ${TEMP_THRESHOLD}°C"
    (( ${#GPU_POWER_OVERRIDE[@]} )) && log "Per-GPU power ovr    : ${GPU_POWER_OVERRIDE[*]}"
    (( ${#GPU_FAN_FLOOR[@]} ))      && log "Per-GPU fan floor    : ${GPU_FAN_FLOOR[*]} (via NVML, $NVML_PY)"
    if [[ "$WORKLOAD_THROTTLE_WATTS" =~ ^[1-9] ]]; then
        local wtsumm="" wrule
        for wrule in "${WORKLOAD_THROTTLE_LIMITS[@]}"; do
            wtsumm+="${wrule%%:*}=${wrule#*:}W, "
        done
        log "Workload throttle   : ${WORKLOAD_THROTTLE_TYPES:-<none>} → ${wtsumm%, } (fallback=${WORKLOAD_THROTTLE_WATTS}W), ${WORKLOAD_THROTTLE_GRACE_SECS}s grace period on new rentals (auto, lifts when rental flips)"
    fi
    [[ -n "$PROFIT_THROTTLE_TIERS" ]] && log "Profit throttle     : ${PROFIT_THROTTLE_TIERS} (auto, lifts when rental ends or rate improves)"
    [[ -n "$PDU_HOSTS" ]] && log "PDU metering        : ${PDU_HOSTS} @ ${PDU_VOLTAGE}V, \$${PDU_ENERGY_RATE}/kWh (every ${PDU_POLL_INTERVAL}s)"
    [[ -n "$TAPO_HOST" ]] && log "Tapo metering       : ${TAPO_HOST} @ \$${TAPO_ENERGY_RATE}/kWh (every ${TAPO_POLL_INTERVAL}s)"
    log "GPU/rental interval : ${CHECK_INTERVAL}s (1 hour, earnings sync/fault checks)"
    log "Rental/occupancy    : ${GPU_CHECK_INTERVAL}s (rentals, per-GPU occupancy, partial re-pricing)"
    log "Pricing interval    : ${PRICE_INTERVAL}s (30 min)"
    log "Telegram : $([ -n "$TELEGRAM_CHAT_ID" ] && echo 'configured' || echo 'NOT configured — run setup.sh')"
    log "Vast.ai  : $([ -n "$VASTAI_API_KEY"   ] && echo 'configured' || echo 'NOT configured')"
    log "======================================"

    # Restore automatic fan control if we exit (stop/restart/crash) so a card is
    # never left pinned to a fixed fan speed by a dead monitor. EXIT alone
    # covers every case (normal return, INT/TERM, or an explicit exit) since
    # bash always runs the EXIT trap on process exit — but a *trapped*
    # INT/TERM does NOT exit the script by itself, it just resumes execution
    # where it was interrupted. Without this second trap, `systemctl stop`/
    # `restart` never terminates the process on its own: the script silently
    # absorbs SIGTERM and keeps looping until systemd's TimeoutStopSec (90s
    # default) expires and force-kills it with SIGKILL — confirmed live
    # 2026-07-20, every restart took the full 90s and needed a hard kill.
    trap _restore_gpu_fans EXIT
    trap 'exit 0' INT TERM

    touch "$JSONL_FILE" && chmod 644 "$JSONL_FILE"
    enable_persistence_mode
    set_power_limits
    # set_power_limits() resets every GPU to its raw per-model default (e.g.
    # 575W on a 5090), with no awareness of the workload/mining/profit
    # throttle — only thermal_adjust() re-applies those. Call it immediately
    # so a rig that starts up mid-rental (e.g. a hashcat/mining workload
    # already running, or an already-low-paying rental) doesn't sit at full
    # power for up to THERMAL_CHECK_INTERVAL before being reclamped.
    thermal_adjust
    clock_throttle_reset
    clock_thermal_adjust
    fan_policy_guard
    # Report the power cap actually applied (read back from nvidia-smi), so the
    # dashboard shows 325 on an RTX 5080 rig rather than the 575 fallback.
    local effective_power_limit
    effective_power_limit=$(get_effective_power_limit)
    log "Effective power cap : ${effective_power_limit}W (read back from nvidia-smi)"
    write_event "startup" "{\"power_limit\":\"$effective_power_limit\",\"temp_threshold\":$TEMP_THRESHOLD}"

    # Sync past rental events from Vast.ai API (backfills revenue history).
    # Earnings sync is left to the main loop (runs right after vastai_check
    # populates the machine cache) so the rate-limited earnings endpoint isn't
    # hit twice within seconds at startup.
    vastai_init_state
    pdu_poll   # seed a PDU reading immediately so the dashboard isn't blank
    tapo_poll  # same, for a rig metered by its own Tapo plug instead

    local last_price_check=0

    while true; do
        log ">>> Cycle start"
        vastai_sync_earnings
        set_power_limits
        # Same reason as the startup call: set_power_limits() just reset every
        # GPU to its raw per-model default, undoing any active workload/
        # mining/profit throttle cap. Re-apply it now instead of leaving a
        # window of up to THERMAL_CHECK_INTERVAL at full power every single
        # hourly cycle — this was silently happening on every rig, not just
        # after a redeploy (confirmed on Zappa2, 2026-07-18: briefly 500W ->
        # 400W right after `set_power_limits` logged, well before the next
        # scheduled thermal_adjust tick).
        thermal_adjust
        clock_thermal_adjust
        check_gpus
        check_gpu_faults
        check_container_runtime_faults
        check_bmc_sel_faults
        check_kaalia_faults
        check_selftest_log

        # Sleep out the main interval in short slices, running the fast
        # thermal-reactive power check between slices so it reacts within
        # ~${THERMAL_CHECK_INTERVAL}s instead of waiting for the hourly cycle,
        # and refreshing /machines/ (vastai_check: rentals + per-GPU occupancy,
        # check_gpu_rental_changes: partial GPU rented/freed detection, plus
        # the PRICE_INTERVAL-gated vastai_pricing re-pricing of a freed GPU)
        # every ${GPU_CHECK_INTERVAL}s instead of waiting for the hourly cycle
        # — see GPU_CHECK_INTERVAL's definition for why that used to lag by
        # up to ~1-2h on exactly this kind of partial-occupancy change.
        log ">>> Sleeping ${CHECK_INTERVAL}s (thermal check every ${THERMAL_CHECK_INTERVAL}s, rental/pricing refresh every ${GPU_CHECK_INTERVAL}s)"
        local slept=0
        while (( slept < CHECK_INTERVAL )); do
            sleep "$THERMAL_CHECK_INTERVAL"
            slept=$(( slept + THERMAL_CHECK_INTERVAL ))
            thermal_adjust
            clock_thermal_adjust
            fan_floor_adjust
            cpu_freq_adjust
            check_bmc_sel_faults
            if (( slept % GPU_CHECK_INTERVAL == 0 )); then
                check_peer_heartbeats
                vastai_check
                check_gpu_rental_changes
                local pnow; pnow=$(date +%s)
                if (( _GPU_OCC_CHANGED )); then
                    # A GPU was just freed or newly rented on some machine —
                    # re-price now instead of waiting out the normal
                    # PRICE_INTERVAL cooldown (vastai_pricing() no-ops for any
                    # machine that's still fully rented, so this is a no-op
                    # for the "up"/now-fully-rented case and only actually
                    # matters for a freed GPU).
                    log ">>> GPU occupancy changed — re-pricing immediately"
                    vastai_pricing
                    last_price_check=$pnow
                elif (( pnow - last_price_check >= PRICE_INTERVAL )); then
                    vastai_pricing
                    last_price_check=$pnow
                else
                    log ">>> Next pricing check in $(( PRICE_INTERVAL - (pnow - last_price_check) ))s"
                fi
                # Refresh the dashboard's power/temp snapshot on the same
                # cadence so it doesn't lag the hourly cycle either.
                snapshot_gpu_status
                fan_policy_guard
            fi
            # Sample the PDU on its own cadence (no-ops unless PDU_HOSTS is set).
            (( slept % PDU_POLL_INTERVAL == 0 )) && pdu_poll
            # Same, for a rig metered by its own Tapo plug instead (no-ops
            # unless TAPO_HOST is set).
            (( slept % TAPO_POLL_INTERVAL == 0 )) && tapo_poll
        done
    done
}

main "$@"
