# Rig Inventory & Network Reference

Deployment/network reference for the Vast.ai GPU rigs and the combined dashboard.
Keep this current when a rig's IP, hardware, or role changes.

_Last updated: 2026-07-16_

## Rigs

| Rig    | Hostname | LAN IP (enp13s0) | Dash port | Role                         | Notes |
|--------|----------|------------------|-----------|------------------------------|-------|
| Zappa1 | zappa1   | 192.168.1.171    | 8080      | **Hub** (serves combined view) | 2× RTX 5090: GPU 0 `01:00` = MSI (subsys 1462:5303, air, 0% fan at idle; the MSI that used to be zappa2's GPU 5), GPU 1 `03:00` = ZOTAC liquid-cooled (subsys 19da:1761, constant ~40% fan/pump at idle; in this slot since the 2026-11-24 swap; Xid 79 drops on `03:00` since then are the card, RMA pending) |
| Zappa2 | zappa2   | 192.168.1.196    | 8081      | Node                         | 8× RTX 5090 (GPU 5 `85:00` was the lazy-fan MSI, since moved to zappa1; the card there now reads a flat ~30% fan and ran 90 °C on 2026-11-13, so the 400 W override stays); AMD EPYC 9 B14 |
| Zappa3 | zappa3   | 192.168.1.211    | 8082      | Node                         | 1× RTX 5090 (replaced the earlier RTX 5080s; mining/cracking throttles to 400W past the 60min grace period) |

> ⚠️ These are **DHCP** addresses and have drifted before (Zappa3 moved
> 192.168.1.150 → .211 on 2026-07-16, which broke the hub's peer link). Set a
> **DHCP reservation / static lease** for each rig's MAC in the router so the
> peer URLs never go stale. Get each rig's MAC with: `ip link show enp13s0`
> (the `link/ether` line).

## Combined dashboard (hub = Zappa1)

Zappa1 proxies the other rigs server-side via `PEER_URLS`. Re-run install on
Zappa1 whenever a peer IP changes:

```bash
# on Zappa1, from its repo clone:
sudo bash gpu-monitor/install.sh 8080 \
  "http://192.168.1.196:8081,http://192.168.1.211:8082" \
  "Zappa2,Zappa3" "Zappa1"
```

- Combined view: http://192.168.1.171:8080/combined
- A **red** rig pill on the dashboard = the hub can't reach that peer
  (peer's IP moved, or its `gpu-dashboard` service is down) — it is NOT a data
  bug. Check `hostname -I` on the peer and the peer URL above.

## Prometheus (historical data, hub only)

Every rig's dashboard exposes a `/metrics` endpoint (Prometheus text format —
per-GPU temp/power/fan/util, per-machine rental rate/rented-count, market
stats, listing price/target, daily earnings). Running `install.sh` **with
peer URLs set** (i.e. on the hub) also installs and configures a central
Prometheus on that rig, scraping itself plus every peer every 30s, retained
for **10 years** (`--storage.tsdb.retention.time=10y` — disk is abundant on
these rigs and this data volume is trivial even over years; **never delete
data** is an explicit design goal here — full historical depth stays
queryable indefinitely for retroactive analysis). Nodes (non-hub) don't run
Prometheus themselves — the whole point of the central design is one place
to query all three rigs' history, matching how the combined dashboard
already proxies peer data.

The JSONL event log's own daily gzip backup (`gpu-backup.timer`, kept
indefinitely by default — see "Daily backup + cross-rig replication" below)
is a **disaster-recovery** copy, not a data-lifecycle policy: its job is
restoring Prometheus (via the backfill procedure below) if a rig's disk is
ever destroyed or corrupted, not limiting how long Prometheus itself keeps
data. The two retentions are intentionally different things. rental_start/
rental_end/price_change records in the JSONL are also the primary
attribution evidence tying a rental window to Vast's own instance id, so
neither retention is trimmed automatically unless explicitly configured.

## Daily backup + cross-rig replication

Two separate, independent safety nets for the JSONL event log — both opt-in
by default retention behavior, neither ever deletes anything unless
explicitly configured to:

- **`gpu-backup.timer`** (every rig, always installed) — runs
  `backup-jsonl` daily, gzipping the local JSONL into
  `/var/backups/gpu-monitor/gpu_monitor_data_<timestamp>.jsonl.gz`. Protects
  against accidental deletion/corruption of the live file on THIS disk.
  Kept indefinitely by default (`BACKUP_RETENTION_DAYS=0` in
  `/etc/gpu_monitor.conf`); set it to a positive number of days to prune
  older snapshots instead.

- **`gpu-replicate.timer`** (opt-in, off by default) — runs
  `replicate-jsonl` daily at 23:50 UTC, rsyncing this rig's live JSONL (plus
  any local gzip backups) to a peer rig over SSH. Protects against losing
  the whole rig — disk failure, theft, seizure — not just a bad write on
  this one disk; a single-host copy of rental attribution records isn't
  durable enough on its own. To enable (e.g. zappa1 → zappa2):

  ```bash
  # on zappa1: passwordless SSH to zappa2 (run once)
  ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519_replicate -N ""
  ssh-copy-id -i /root/.ssh/id_ed25519_replicate.pub ronyzap@192.168.1.196

  # on zappa1: /etc/gpu_monitor.conf
  REPLICATE_TARGET_HOST=192.168.1.196
  REPLICATE_TARGET_USER=ronyzap
  REPLICATE_SSH_KEY=/root/.ssh/id_ed25519_replicate
  # REPLICATE_TARGET_PATH defaults to /var/backups/gpu-monitor-replica/<this-hostname>

  sudo systemctl enable --now gpu-replicate.timer
  sudo replicate-jsonl   # test manually before waiting for the timer
  ```

  The replica lands on zappa2 at
  `/var/backups/gpu-monitor-replica/zappa1/gpu_monitor_data_<date>.jsonl` —
  a plain read-only copy, not merged into zappa2's own JSONL or dashboard,
  so it never affects zappa2's own revenue/pricing calculations.

- Prometheus UI: `http://<hub-ip>:9090` (its own query browser/graphing, if
  you want raw PromQL access beyond the dashboard's History page)
- Config: `/etc/prometheus/prometheus.yml` (regenerated by `install.sh` every
  time it runs with peer URLs — hand edits will be overwritten on next
  install)
- Storage: `/var/lib/prometheus/metrics2/` (Debian/Ubuntu package default;
  confirm with `prometheus --help` if this ever changes)
- Re-run `install.sh` on the hub whenever a peer's IP changes (same as the
  `PEER_URLS` proxy — one command updates both)

## zappa2 hardware notes (as of 2026-09-14)

**CPU: AMD EPYC 9B14, 96-core, SP5.** A `9Bxx` is a semi-custom contract SKU, not a retail
part — it reached us via a system integrator selling decommissioned hardware. `dmidecode`
reports `Serial Number: Unknown`. **There is no AMD warranty path**; a replacement means
buying another 9B14 on the surplus market (confirm the seller states it is NOT vendor-locked
/ PSB-fused, or it will not POST).

**PCI SERR — root port `00:01.4` is dead. Leave it empty.**

Five SERRs on 2026-09-13/14, all with byte-identical event data `a5000c`, decoding to root
port `00:01.4` (bus 03). Each one halted the host instantly. An A/B swap of the two NVMes
proved the fault follows the **slot**, not the drive. Moving the OS drive to `00:01.5` and
leaving `00:01.4` empty took it from failing every 4-7 minutes after boot to 20+ hours clean
through a full 8-GPU stress test and multiple rentals.

Root cause is narrowed but not settled. The path is CPU I/O die -> LGA6096 socket -> board
traces -> M.2 connector, and the SEL only names the root port. Key datum: the **old** board
faulted on GPU slots 0/1, the **new** board on `00:01.4` — a *different* link. A single bad
root port in the CPU silicon would not move when the board changed, so the leading theory is
the **CPU-to-socket interface** (pins, pads, or uneven ILM clamping), where a reseat changes
which lanes end up marginal.

When fitting the next board:

- Inspect the socket pin field under magnification and photograph it before seating.
- Check the CPU package pads for contamination.
- Use a torque-limiting driver and the ILM screw order stamped on the frame (verify the spec
  in the board manual). Loosen in reverse order.
- Put a drive in the slot equivalent to `00:01.4` and load it hard. SERR returns on any link
  -> the CPU is implicated. Clean -> it was board-side.
- **Verify by parent root port, never by bus number** — buses renumber when a port is empty:
  ```bash
  for d in /sys/block/nvme*n1; do n=$(basename $d); p=$(readlink -f $d/device/device); \
    echo "$n @ $(basename $p) parent=$(basename $(dirname $p))"; done
  ```

**Storage layout.** `nvme0n1` is a 4TB Crucial T705: p1 `/boot/efi`, p2 swap, p3 `/` (ext4,
768G), p4 `/var/lib/docker` (XFS, 2.6T, mounted `pquota`). Docker **must** be on XFS with
project quotas or every Vast rental fails — see TROUBLESHOOTING-STORAGE-OPT.md.

The second NVMe (`2529E9C6B11E`) is out of the machine. It was half of a 6.28TB LV spanning
both drives; that VG was destroyed on 2026-09-14. **When it goes back in, give it its own
filesystem** — a linear LV across two drives loses everything if either one fails, and this
rig already has one known-bad M.2 port.

**GPU 5 was the MSI** (moved to zappa1; GPU 0 `01:00` since the 2026-11-24 swap; see TROUBLESHOOTING-CDI-ERROR.md for the card now in `85:00`). It ran a quieter stock fan curve than the others, so it sits warmest at
idle. That is the card, not a fault. `GPU_FAN_FLOOR=("5:80")` needs an X server with Coolbits
to take effect and is currently inert.

**Power limit override: 535W, not the repo default of 575W.** `/etc/gpu_monitor.conf` carries
`POWER_LIMITS=("5090:535:78@475:80@450")`, deliberately below `gpu_monitor.sh`'s own baseline
(575W). History:

- Ran at 500W for a long time (well below the card's true `power.max_limit` of 600W, confirmed
  via `nvidia-smi --query-gpu=power.limit,power.max_limit`). A miner (TensorCash) rented the
  whole 8-GPU box on 2026-09-28, ran ~1h50m at a clean, uncapped 500W/GPU (no dynamic
  `WORKLOAD_THROTTLE` ever fired — `busy-since` never armed), then left. Leading theory: a
  power-sensitive miner checked `power.limit` vs `power.max_limit`, saw a 100W/16.7% deficit
  from stock, reconciled it against real-time yield, and churned out — not a hardware or
  pricing problem, just a visible power ceiling a yield-driven renter can check in seconds.
- Raised **500W → 535W** same day (2026-09-28) as a middle ground: materially closer to stock
  for renter retention, without fully undoing the reasons 500W was chosen in the first place —
  this rig's intake air (`MB_Air_Inlet_T`) was already flapping at the 50°C threshold
  intermittently at 500W, and it sits on a 30A@240V circuit shared with zappa1 (confirmed
  live 2026-09-27: both rigs rebooted within the same minute on a breaker trip, well before
  hitting the circuit's math on paper — see the breaker-trip note below if one gets added).
  535W was picked to narrow the gap to stock without pushing straight to 575W into either of
  those constraints.
- The thermal safety steps (`78@475:80@450`) are unchanged — they're the overheat floor, not
  the normal ceiling, and still apply as a derate curve above 535W's base.
- Applying it requires editing `POWER_LIMITS` in `/etc/gpu_monitor.conf` directly (there is
  no separate per-rig watts-only variable) and restarting `gpu-monitor.service`; confirm with
  `nvidia-smi --query-gpu=power.limit,power.max_limit --format=csv` since the conf is only
  sourced inside `tg_load_chat_id()` at startup, ahead of `set_power_limits()`, not at every
  cycle.
- If airflow or the shared-circuit trip recurs at 535W, that's the signal to drop back toward
  500W rather than push higher — this rig has less thermal/electrical headroom than a clean
  575W baseline assumes.

## Cross-rig heartbeat (opt-in, off by default)

Confirmed live 2026-09-01 on zappa2: the host hit a fatal PCI SERR (BMC SEL:
`Critical Interrupt #0x80 | PCI SERR | Asserted`) and halted instantly — no
kernel panic, no shutdown sequence, nothing left for `gpu_monitor.sh` to send
a Telegram alert with, because it died in the same instant as the kernel. A
host can never reliably alert on its own death; only another host watching
it from outside can catch that.

Each rig curls its peers' dashboard HTTP servers (already running on every
rig for the combined view/API — no new service needed) on the same cadence
as `vastai_check` (`GPU_CHECK_INTERVAL`, default 300s), and sends a Telegram
alert if a peer goes unreachable for `HEARTBEAT_MISS_THRESHOLD` consecutive
checks (default 3 ≈ 15 min), then alerts again on recovery. Set on **every**
rig, pointing at its own peers (not itself) in `/etc/gpu_monitor.conf`:

```bash
# on zappa1:
PEER_HEARTBEAT_URLS="http://192.168.1.196:8081,http://192.168.1.211:8082"
PEER_HEARTBEAT_NAMES="zappa2,zappa3"

# on zappa2:
PEER_HEARTBEAT_URLS="http://192.168.1.171:8080,http://192.168.1.211:8082"
PEER_HEARTBEAT_NAMES="zappa1,zappa3"

# on zappa3:
PEER_HEARTBEAT_URLS="http://192.168.1.171:8080,http://192.168.1.196:8081"
PEER_HEARTBEAT_NAMES="zappa1,zappa2"
```

Restart `gpu-monitor` on each rig after setting these. `HEARTBEAT_MISS_THRESHOLD`
and `HEARTBEAT_TIMEOUT` (default 8s per check) can also be overridden per rig
if the LAN is slower/flakier than usual.

### Dashboard History page (`/history`)

Paginated, DB-backed charts/tables reading from the central Prometheus via a
new `/api/history` endpoint — this is what "per-rig per-GPU historical data,
reliably" actually looks like day to day, instead of the dashboard scanning
a growing JSONL file on every request. Only works from the hub (where
Prometheus lives); on a node it'll show a "could not reach Prometheus" note.

Query params on `/api/history`: `metric` (required, from an allow-list — see
`history_api.py`'s `_METRICS` dict, not raw PromQL: this dashboard has no
auth in front of it, same posture as `/api/data`/`/api/chat`, so inputs are
validated before ever reaching a query string), `rig`, `machine_id`,
`gpu_idx` (all optional filters), `hours` (window size per page, default 24),
`page` (0 = most recent window, 1 = one window further back, ...), `points`
(target sample count, default 200 — the endpoint always aggregates with
`avg_over_time`/`max_over_time` over the page's step size rather than a bare
instant-vector selector, so results stay dense across both the current
30s-scrape density and any coarser backfilled history).

### Historical backfill (best-effort, since ~June 8)

Prometheus only has data from when it started scraping forward — `promtool
tsdb create-blocks-from openmetrics` imports historical samples reconstructed
from each rig's existing `gpu_monitor_data.jsonl` (`gpu_status`,
`market_snapshot`, `price_change`, `daily_earnings` events) plus
`gpu_monitor.log`'s free-text per-GPU lines (including rotated `.gz` siblings)
as a supplemental source for periods/hosts where `gpu_status` wasn't yet
being written. This is **best-effort, not exact**: log density itself changed
over the life of this deployment (hourly early on, 5-min more recently — see
"Rental/occupancy refresh cadence" below), and some fields carry known
inaccuracies from before this session's fixes (the per-GPU vs. machine-total
unit mismatch, D-type rate blindness before `earn_hour` — see "Rate source"
below) that no reconstruction can retroactively correct, only faithfully
reproduce as they were actually logged at the time.

Run once, **per rig, on that rig** (reads local files only):

```bash
backfill-prometheus --rig zappa1 \
  --jsonl /var/log/gpu_monitor_data.jsonl \
  --log-glob '/var/log/gpu_monitor.log*' \
  --out /tmp/zappa1-backfill.om
```

Copy each node's `.om` file to the hub (`scp`), then on the hub, for each file:

```bash
promtool tsdb create-blocks-from openmetrics /tmp/zappa1-backfill.om /tmp/zappa1-blocks
sudo systemctl stop prometheus
sudo cp -r /tmp/zappa1-blocks/* /var/lib/prometheus/metrics2/
sudo chown -R prometheus:prometheus /var/lib/prometheus/metrics2
sudo systemctl start prometheus
```

Repeat for zappa2's and zappa3's `.om` files (all land in the same central
Prometheus, distinguished by the `rig` label). Safe to re-run — `promtool`
just creates additional blocks; duplicate/overlapping samples are harmless
(Prometheus dedupes identical points, and re-importing doesn't erase
anything already scraped live).

⚠️ **Backfilled and live-scraped data are DIFFERENT series** even for the
"same" metric+labels: Prometheus attaches `instance`/`job` labels to
everything it scrapes, while promtool-created blocks carry only the labels
in the `.om` file. So a backfill that includes samples for the day it was
generated leaves two parallel series for that (rig, date) — the backfilled
one frozen at whatever the running total was at `.om`-generation time, and
the live one continuing to the real end-of-day value. Any consumer that
groups by (rig, date) must merge duplicates with max() (a daily running
total's larger value is by definition the more complete one), never
last-write-wins — confirmed live 2026-07-20: the Previous Day Summary
showed zappa2 at $38.09 (backfill frozen mid-day) instead of the real
$77.43 because the stale series happened to be processed last. Fixed in
`profit_api._earnings_by_rig_date()`, which both the profit and daily
summary endpoints flow through.

## Live Profit Metrics (hub only)

The combined dashboard's "Live Profit" row (`/api/profit`, `profit_api.py`) —
revenue/hr, electricity/hr, profit/hr, revenue per GPU/watt/kWh, and
estimated today/month-to-date profit, fleet-wide. Built entirely on gauges
`prom_exporter.py` already computes every scrape:

- **Revenue/hr** — sum of each rig's live rental rate (same `earn_hour`/
  instance-rate data the pricing engine and profit throttle already use).
- **Electricity/hr** — GPU power draw only (not full system draw — CPU/
  fans/PSU losses aren't separately metered anywhere; the APC PDU covers
  Zappa1+Zappa2 collectively so it can't attribute cost to just one of
  those two rigs either, and Zappa3's Tapo plug only sees its own draw) x
  `PDU_ENERGY_RATE`/`TAPO_ENERGY_RATE` from that rig's own conf. A conservative
  (slight under-) estimate of true cost, but the only per-rig-decomposable
  signal actually available on every rig, not just the hub.
- **Revenue per GPU** — revenue/hr ÷ total GPU count (rented + free), a
  fleet-monetization-efficiency figure, not just the rented rate.
- **Today / month-to-date profit** — revenue is summed from
  `rig_daily_earnings_dollars` (Vast's own ground-truth daily sync, one
  series per `(rig, date)` — a still-accumulating running total for today,
  a settled total for a completed day), NOT by integrating the live
  `rig_revenue_dollars_per_hour` rate over the period. That distinction
  matters and was a real bug (2026-07-19): `rig_revenue_dollars_per_hour`
  only exists in Prometheus since this feature was deployed, so
  `avg_over_time(...)` over a multi-week "month to date" window silently
  averaged just the last few hours of real samples and multiplied that
  average across weeks it was never measured for — confirmed inflating
  month-to-date revenue by ~75% against the real total. Electricity has no
  ground-truth equivalent, so it's still estimated — but by integrating
  `gpu_power_draw_watts` (has real backfilled depth, unlike the newer
  `rig_electricity_cost_dollars_per_hour`) against each rig's own
  `rig_energy_rate_dollars_per_kwh`, not the same short-lived derived gauge.

A second, subtler bug in the same revenue path was found and fixed
2026-07-19: `_earnings_by_rig_date()` queried `rig_daily_earnings_dollars`
with a **bare selector** at a coarse (1h) step. That's fine for a
continuously-scraped live gauge, but `gpu_monitor.sh`'s earnings sync
writes each day's sample with `ts=utcnow()` — whenever the sync happened to
run, not a fixed grid time — so a backfilled or otherwise irregularly-timed
sample almost never falls within Prometheus's 5-minute default lookback of
an hourly grid point. Confirmed live: a bare-selector `query_range` at a 1h
step found **zero** of 7 known-good real samples on zappa2 after a
backfill that had genuinely landed in Prometheus (`/api/v1/series`
confirmed the series existed). Fixed by wrapping the query in
`last_over_time(rig_daily_earnings_dollars[2h])` — a window wider than the
step guarantees every real sample falls inside at least one evaluated
window regardless of its exact timestamp. `history_api.py`'s equivalent
metric queries were already safe (they wrap every metric in
`{agg}_over_time(selector[window])` with `window == step`, which tiles the
timeline with no gaps) — this bare-selector pattern only existed in this
one function.

The whole panel hides itself (rather than showing a wall of "—") if
`/api/profit` errors — expected on a standalone node, since Prometheus
only runs on the hub.

## Occupancy Analytics (hub only)

The combined dashboard's "Occupancy" row (`/api/occupancy`,
`occupancy_api.py`) — how much of the fleet's GPU-time is actually rented
vs. idle, per GPU slot, over a selectable window (24h/7d/30d), plus an
estimated dollar cost of the idle time. Built on `gpu_slot_rented` and
`listing_price_dollars_per_hour`, both of which `prom_exporter.py` already
scrapes every cycle:

- **Occupancy %** — `avg_over_time(gpu_slot_rented[window])` per GPU slot
  — the fraction of the window that specific slot was actually rented, not
  just a machine-level rented/not-rented flag. This is exactly what caught
  Zappa1 running at 50% occupancy (GPU 0 mining, GPU 1 idle) when the
  blended per-rig revenue number alone made it easy to miss which GPU
  specifically was sitting empty.
- **Estimated lost revenue** — idle hours × that machine's own average
  *listing* price during the window (what we were actually asking, a
  conservative estimate) — not an optimistic market-rate assumption.
- Per-slot breakdown table, so "which GPU is idle" is immediate instead of
  something you have to reconstruct from `dump-machine-json` and pricing
  logs.

Shares its Prometheus HTTP-query plumbing with `history_api.py` and
`profit_api.py` via `prom_client.py` (label grouping, instant/range query
helpers) — one place for that logic, not three.

### Cleaning up a stale/duplicate `rig` label

Prometheus never deletes a label value just because the exporter stops
writing it — the old series (e.g. a leftover `rig="Zappa1"` from before the
2026-07-19 hostname-labeling fix) stays queryable for as long as any
`avg_over_time(...[window])` still reaches back to touch its last samples.
With 10y retention it won't age out on its own on any useful timescale, so
purge it directly (run on the hub, zappa1, as root):

```bash
# 1. Enable the TSDB admin API (keep the retention flag as-is — only add
#    --web.enable-admin-api, don't reset retention.time back to a stale value)
sudo sed -i 's|^ARGS=.*|ARGS="--storage.tsdb.retention.time=10y --web.enable-admin-api"|' /etc/default/prometheus
sudo systemctl restart prometheus

# restart returns before Prometheus is actually listening — wait for it,
# don't fire the curls immediately after (bit us the first time around)
until curl -s -o /dev/null http://localhost:9090/-/ready; do sleep 1; done

# 2. Delete the stale series — use --data-urlencode, not a raw query string;
#    appending {rig="Zappa1"} directly to the URL loses the "{" in transit
#    and Prometheus rejects it with a parse error (bit us too)
curl -X POST -g 'http://localhost:9090/api/v1/admin/tsdb/delete_series' --data-urlencode 'match[]={rig="Zappa1"}'
curl -X POST 'http://localhost:9090/api/v1/admin/tsdb/clean_tombstones'

# 3. Verify it's gone before moving on
curl -s 'http://localhost:9090/api/v1/label/rig/values'

# 4. Turn the admin API back off
sudo sed -i 's|^ARGS=.*|ARGS="--storage.tsdb.retention.time=10y"|' /etc/default/prometheus
sudo systemctl restart prometheus
```

## Previous Day Summary (hub only)

The combined dashboard's "Previous Day Summary" row (`/api/daily-summary`,
`daily_summary_api.py`) — a end-of-day digest for the most recently
completed full UTC calendar day, per rig and fleet-wide: revenue,
estimated electricity, profit, occupancy %, idle GPU-hours + estimated lost
revenue, peak/avg GPU temp, and a price-change count.

Follows the same ground-truth-vs-estimate rules `profit_api.py`'s
month-to-date fix established:

- **Revenue** — `rig_daily_earnings_dollars` (Vast's own ground truth),
  summed per rig for that specific calendar date. Reuses
  `profit_api._earnings_by_rig_date`.
- **Electricity** — integrates `gpu_power_draw_watts` (has real backfilled
  depth, unlike the newer live-rate gauges) over the target day's 24h
  window, at each rig's own `rig_energy_rate_dollars_per_kwh`.
- **Occupancy** — reuses `occupancy_api.get_occupancy` verbatim, just
  anchored (`now_ts`) at the end of the target day instead of the live
  present moment, so the 24h lookback window lands on that day exactly
  rather than a trailing window from "now".
- **Temps** — `max_over_time`/`avg_over_time(gpu_temp_celsius[24h])`,
  anchored the same way.
- **Price changes** — PromQL's `changes(listing_price_dollars_per_hour[24h])`
  per machine, summed per rig. Not a dedicated counter metric — one added
  today would have no history for "yesterday" anyway (the same short-lived-
  gauge trap the profit fix was about); `changes()` over an existing gauge
  with real depth sidesteps that entirely.

## Major Event Feed (hub only)

The combined dashboard's "Live Event Feed" (all rigs) and each rig's
"Recent Events" tab (`/api/events`, `events_api.py`) — no longer sourced
from each rig's own JSONL log (which requires that rig's dashboard to be
reachable and mixes in a `gpu_status` snapshot every 30s scrape, market
snapshots, etc.). Instead it's derived directly from the central
Prometheus, so the hub can show it for every rig with one source of truth
and no per-rig noise:

- **GPU temp alert** — `gpu_temp_celsius` crossing into the amber zone.
  Rise at 80°C, recovers at 75°C (hysteresis, not a single cutoff) so a
  temperature sitting right at the boundary doesn't flap in and out of
  "alert" on every scrape and flood the feed.
- **CPU temp alert** — same hysteresis band (80°C rise / 75°C fall) on
  `rig_cpu_temp_celsius`.
- **Rental activity change** — `gpu_slot_rented` flipping 0→1 or 1→0, per
  GPU slot (not just a machine-level flag).
- **Price change** — `listing_price_dollars_per_hour` actual value changes
  per machine.

Each event carries `ts`, `rig`, `type`, `severity` (`warning` for a rise,
`info` for everything else including a recovery), a ready-made `badge`
label, and a `detail` string — the frontend just renders them, no per-type
formatting logic duplicated in JS. Query params: `hours` (window, default
24), `limit` (default 60), `rig` (optional filter, case-insensitive —
matches Prometheus's own `rig` label, e.g. `zappa1`, not the display name
`Zappa1`).

## Fleet Health Score + Active Alerts (hub only)

The combined dashboard's "Fleet Health Score" panel and the red "Active
Alerts" banner at the top of the page (`/api/health`, `health_api.py`) —
deliberately narrow in scope, two different questions answered from the
same thresholds:

- **Health Score** (0-100, per rig + fleet, `?hours=` window default 24h):
  the percentage of the window every GPU and the CPU stayed OUT of the same
  amber-zone thresholds `events_api.py` already alerts on (80°C rise / 75°C
  fall hysteresis, imported from there — one source of truth, "Health Score
  dropped" and "a temp alert fired" always agree). 100 = never crossed into
  the amber zone in the window. Computed as time-weighted (integrating the
  actual duration spent over threshold), not a sample-count average, and
  aggregated per rig by summing GPU-hours across that rig's GPUs before
  turning it into a percentage — not by averaging each GPU's own percentage
  (which would let one always-hot GPU get diluted or overrepresented
  depending on how many GPUs happen to exist).
- **Active Alerts** — an INSTANT check (not historical): is any GPU or CPU
  over threshold *right now*. Answers "what needs attention this second,"
  as opposed to the Health Score's rearview window or the Recent Events
  feed's history of things that already happened and resolved.

Deliberately does **not** fold in rental uptime or dashboard reachability —
that's already answered correctly today by each rig's own client-side
`/api/data` fetch succeeding or not (the pill badges on the combined
dashboard). Re-deriving it through Prometheus's `up` metric was considered
and rejected: `up` is labeled by scrape `instance` (host:port), not by the
`rig` label every other metric here carries, and stitching one to the
other would need a static instance-to-rig map — exactly the kind of thing
that quietly drifts out of sync, the same class of bug as the
Zappa1/zappa1 mismatch earlier this session.

## Pricing Advisor (hub only)

The combined dashboard's "Pricing Advisor" table (`/api/pricing-advisor`,
`pricing_advisor_api.py`) — per machine, compares the current listing
price against live market comparables (`market_price_dollars_per_hour`'s
p25/median/p75/mean, already scraped every cycle) and that machine's own
occupancy over the last 7 days (`gpu_slot_rented`, averaged per machine
rather than per rig — a listing price is set per machine, not per GPU).

This is **not** a second pricing engine — `gpu_monitor.sh`'s
`vastai_pricing()` already auto-prices every machine toward a configurable
market stat (`PRICE_TARGET_STAT`, default `median`) on its own schedule,
see "Pricing target" below. The advisor answers a different question:
given the occupancy actually observed at the price the automation
converged on, does that number look right, or does demand disagree with
it?

- **RAISE** — occupancy ≥90% over 7d at a price already at/below market
  median: demand supports charging more, revenue is being left on the
  table.
- **LOWER** — occupancy <50% over 7d at a price >5% above median: demand
  looks price-sensitive, the price itself may be the problem.
- **HOLD** (not a pricing problem) — occupancy <50% but price is already
  at/below median: something other than price is keeping this machine
  empty (machine health, listing visibility, market saturation) — raising
  or lowering price further isn't the fix.
- **UNKNOWN** — no occupancy data at all (new/never-rented machine, or a
  metric gap) AND price deviates ≥25% from median either way: not enough
  signal to call it either reasonable or a problem, flagged for a manual
  look instead of silently assuming it's fine. (Fixed 2026-07-19: this used
  to fall into the "HOLD, looks reasonable" bucket purely because
  `occ_pct` was `None`, so a machine priced +436% vs. median with zero
  occupancy data got told it "looks reasonable, no action needed" —
  confirmed live on zappa2. Missing data now degrades to "unjudged," not
  "assumed fine.")
- **HOLD** (reasonable) — anything else: current price already looks
  sensible given the occupancy signal.

Every row also reports `idle_hours` — hours since that machine's
`gpu_slot_rented` last read ≥0.5 (i.e. how long its *current* idle stretch
has run, derived by walking the raw window rather than a single instant
query so a currently-rented machine correctly reads ~0 and a
never-rented-in-window one reads `null`/"≥7d" instead of a wrong number).
This is what actually answers "has this GPU been sitting idle for hours"
on the dashboard itself, without re-deriving it from `gpu_monitor.sh`'s
own vacancy-file state each time — added 2026-07-19 after a live idle GPU
on zappa1 prompted the question.

`suggested_price` is a concrete number (halfway from current price toward
the relevant market band edge, floor-respecting on the LOWER side) for a
human to act on manually — **this dashboard never writes anything back to
Vast**, same posture as every other endpoint here (no auth in front of
it, so nothing it serves ever has a side effect). Rule-based and
transparent on purpose: every recommendation ships with the plain-English
`reason` that produced it, not a black-box score.

## Per-node install (no peers)

```bash
# on a node, from its repo clone (branch: claude/gpu-rig-power-management-yo6oxs):
git fetch origin claude/gpu-rig-power-management-yo6oxs
git checkout -B claude/gpu-rig-power-management-yo6oxs origin/claude/gpu-rig-power-management-yo6oxs
sudo bash gpu-monitor/install.sh <port>     # Zappa2=8081, Zappa3=8082
```

## Per-rig tuning (in each rig's /etc/gpu_monitor.conf — NOT in the shared script)

Rig-specific overrides live in `/etc/gpu_monitor.conf` (root-only, sourced at
startup). The shared `gpu_monitor.sh` defaults to none.

**Zappa2** — GPU 5 was a lazy-fan MSI board (since moved to zappa1); it runs ~5 °C hotter than its
siblings and its VBIOS won't spin the fan up. Its conf carries:

```bash
GPU_POWER_OVERRIDE=("5:500:78@450:80@400")   # GPU 5 only: 450W@78°C, 400W@80°C
GPU_FAN_FLOOR=("5:80")                        # hold GPU 5 fan >=80% (needs X+Coolbits)
```

Note: fan control needs an X server with Coolbits, which the headless rigs
don't have — so on Zappa2 the fan floor is inert and GPU 5 relies on the 400W
power floor (safe, ~10% hashrate trim only when ≥80 °C). The other rigs have no
override (their GPU 5 is a normal card).

**Zappa3** — the Ryzen 5 9600X runs hot under load, so it uses the CPU-frequency
throttle (`amd-pstate-epp`, `scaling_max_freq` writable). Its conf must carry:

```bash
CPU_FREQ_HOT_TEMP=80     # cap max CPU freq to 4.5GHz at/above 80°C
CPU_FREQ_COOL_TEMP=60    # only restore full boost once genuinely idle-cool (≤60°C)
```

⚠️ `CPU_FREQ_COOL_TEMP` **must be below the temp a capped CPU runs at under load**
(~67°C at 4.5GHz on this chip). An earlier value of 68 sat *above* that, so every
cycle it restored full boost, spiked to ~89°C, re-capped, and flapped once a
minute. At 60 it caps once and holds ~67°C for the whole workload, lifting only
when the job actually ends. If Zappa3 ever flaps between capped/restored in
`/var/log/gpu_monitor.log`, this is the knob — lower it, don't raise it.

**This isn't a one-rig, one-time tuning fix — it's inherently workload-dependent
and recurred on Zappa1 (2026-07-19)**, whose Ryzen 9 9900X under a heavier/more
variable workload (a GPU miner + a large concurrent rental job) cooled all the
way to 60°C within a single throttle cycle at the 4500MHz cap — legitimately,
not misconfigured — triggering an immediate restore, which then climbed back
past 85°C the very next cycle. Same flap pattern as Zappa3's, different chip,
different workload, same root cause: the temp gap between hot/cool thresholds
only prevents flapping if you already know what temp *this* workload settles
at while capped, which isn't knowable in advance and can shift whenever the
workload changes. Retuning `CPU_FREQ_COOL_TEMP` per rig per workload doesn't
scale.

The actual fix (added 2026-07-19): **`CPU_FREQ_MIN_THROTTLE_SECS`** (default
300) — once capped, stay capped for at least this long regardless of a single
cool reading, so a transient post-cap dip can't undo the cap immediately. This
is workload-independent and needs no per-rig tuning; `CPU_FREQ_COOL_TEMP`
still matters (it's still the threshold checked once the dwell time has
elapsed) but no longer has to be hand-tuned below every possible workload's
capped-temp floor to avoid flapping.

> **Zappa3 is now 1× RTX 5090.** The tiers below date from its earlier RTX 5080
> build. A 5090's minimum power limit is 400W, so 250W and 300W caps cannot take
> effect on it. Retune any `PROFIT_THROTTLE_TIERS` still in zappa3's conf.

**Zappa3** also carried the profitability power throttle on its RTX 5080 build:
those cards at full power (360W curve, ~800W wall) could run break-even or at a
loss against a cheap rental once electricity ($0.25/kWh) was counted. Its conf
carried:

```bash
PROFIT_THROTTLE_TIERS="5.00:250 7.00:300"
#   rate <  $5.00/day → cap 250W (5080 VBIOS floor)
#   rate <  $7.00/day → cap 300W
#   rate >= $7.00/day → no cap (full 360W curve)
```

This composes with the thermal curve and workload throttle exactly like they
compose with each other (whichever cap is lowest wins), reacts within one
`THERMAL_CHECK_INTERVAL` (~60s) of a rental starting/ending, and needs no
restart to pick up a conf edit — restart `gpu-monitor` after changing the
tiers themselves.

Rate source (updated 2026-07-18): the primary signal is now `/machines/`'s own
live **`earn_hour`/`earn_day`** fields — confirmed directly against the Vast.ai
console (machine 143953, Zappa3) to match the account's real "Avg earnings"
almost exactly (console: $0.19/hr, $3.92/day; our field: $0.1880/hr,
$3.9189/day). This solved the actual root problem: Zappa3's rental is a
D-type background contract, invisible to Vast's `/instances/` API entirely —
the old live-rate signal (`vastai_check()`'s per-instance `dph_total` sum)
simply had no data for it and fell back to the LISTING price (what's
advertised for the *next* rental, e.g. $2.50/hr), wildly different from what
the current one actually pays. `earn_hour`/`earn_day` have no such gap — they
come from `/machines/` itself, which every rig already polls every cycle, so
there's no dependency on `/instances/` visibility at all.

Priority order now: **live `earn_day`** (`_profit_live_earn_rate()`, updates
every cycle) → yesterday's completed `daily_earnings` total
(`_profit_earned_daily_rate()`, ground truth but a day stale) → the old
`/instances/`-based live rate (`_profit_live_daily_rate()`, weakest — blind to
D-type contracts) as a last resort for a rental in its first few hours before
either of the first two have data. See `profit-override status` to inspect
all the signals directly.

The same `/machines/` fields fixed two related things: `fix-active-rental.sh`
and `vastai_init_state()`'s startup backfill both now fall back to
`earn_hour` (rate) + `gpu_occupancy` (rented GPU count) when there's no
`/instances/` match, instead of guessing from the listed price — this is what
produced Zappa3's stale backfilled `$0.140/hr` in the first place. And
`/machines/`'s own **`end_date`** field (confirmed to match the console's
"Contract end" exactly) now replaces the `estimated_expire_date()` guess
(`expire_date_source: "vast_api"` vs `"estimated"` on the `rental_start`
event) whenever Vast actually reports one.

If you ever want to check for other undocumented `/machines/` fields we
aren't using yet, `sudo dump-machine-json` (see below) dumps the full raw
response.

**Units, since this is an easy place to get wrong**: `earn_hour`/`earn_day`
are confirmed to already be MACHINE TOTALS (not per-GPU) — the
`daily_earnings` cross-check above ($0.191/hr, itself a confirmed machine
total) matched `earn_hour` directly with no ×/÷ needed. `listed_gpu_cost`/
`min_bid_price`, however, genuinely ARE per-GPU (Vast's own console labels
them "$/GPU") — these only surface as the *weakest* fallback tier now (no
`/instances/` match AND no `earn_hour` data yet, e.g. a rental in its very
first moments), and that tier multiplies by the actually-rented GPU count
(from `gpu_occupancy`) before treating it as a total, so a 2-GPU machine
falling all the way back to this tier doesn't understate its rate by half.

To temporarily force a specific cap (e.g. a renter's workload needs full
power despite a low listed rate, or you want to force savings on a
currently-good rental), use the `profit-override` CLI helper on that rig:

```bash
sudo profit-override 360      # force this wattage regardless of the computed tier
sudo profit-override off      # disable profit throttling — full power (thermal curve still applies)
sudo profit-override status   # show current override + live rental rate
sudo profit-override clear    # remove the override, resume automatic tiering
```

The override is scoped to the **current rental only** — `gpu_monitor.sh`
clears it automatically the instant that rental ends (`rental_end`), so it
never silently carries over and controls a future rental you didn't mean it
to. If you raise Zappa3's price and want the new rental to run unthrottled by
default, you don't need to do anything — once the old rental ends the
override (if any) clears and the next rental starts fresh under the normal
tier logic (which will naturally apply no cap if the new rate is ≥$7/day).

Tune the tiers if reality diverges from the plan: if renters bail or jobs
slow unacceptably at 250W, raise the low tier to 300W in the conf; if the
break-even point moves (electricity rate or actual wall power changes),
adjust the thresholds accordingly.

## Rental/occupancy refresh cadence

**Fixed 2026-07-18**: `vastai_check()` (rental start/end + per-GPU
`gpu_occupancy`), `check_gpu_rental_changes()` (partial GPU rented/freed
detection — an incremental rental or partial release on an already-open
multi-GPU machine), and `vastai_pricing()` (re-pricing a newly-freed GPU
toward market median) all used to run only once per hour, nested inside the
`CHECK_INTERVAL` cycle — despite `PRICE_INTERVAL` being 30 minutes, the outer
loop itself never came back around faster than an hour, so that 30-minute
gate could never actually fire twice within an hour. Caught live on Zappa1,
2026-07-18: one GPU on a 2-GPU Dedicated contract was released (`gpu_occupancy`
went from `D D` to `x D`), but the dashboard's per-GPU "Rented" badges, the
Telegram alert, and the freed GPU's ask price all stayed stale for over an
hour, because none of the three depend on anything faster than that hourly
`/machines/` refresh.

Fixed by pulling `vastai_check()` + `check_gpu_rental_changes()` + the
`PRICE_INTERVAL` gate for `vastai_pricing()` into the fast inner loop, on
their own **`GPU_CHECK_INTERVAL` (default 300s / 5 min)** cadence — much
tighter than the hourly `CHECK_INTERVAL`, which stays hourly for the more
rate-limit-sensitive `vastai_sync_earnings()` and the fault/selftest checks.
`PRICE_INTERVAL` (30 min) now actually behaves as documented instead of
silently degrading to hourly. Override `GPU_CHECK_INTERVAL` in a rig's
`/etc/gpu_monitor.conf` if you want a different balance of responsiveness vs.
`/machines/` call volume.

On top of that 5-minute cadence, `check_gpu_rental_changes()` now sets a
global flag (`_GPU_OCC_CHANGED`) whenever it sees an actual occupancy change
(either direction), and the main loop checks it right after calling
`vastai_check`: if set, `vastai_pricing()` runs **immediately**, bypassing
the normal `PRICE_INTERVAL` cooldown (and resetting it, so the next regular
sweep is timed from this point). So end-to-end, a freed GPU is detected and
re-priced within the same ~5-minute tick — not up to another 30 minutes on
top of that. This is safe to fire on either direction of change:
`vastai_pricing()` already no-ops for any machine that's still fully rented,
so an "up" (newly fully-rented) change just triggers a harmless no-op check.

## Max listing/rental duration

`MAX_RENTAL_DAYS` (default **14**, i.e. 2 weeks — raised 2026-07-18 from 5)
sets how far out the on-demand listing's end date is set, refreshed on
**every** `vastai_pricing()` price update (`vastai_set_price()`'s `end_ts`).
A shorter value here caps how far in advance a renter can book — 5 days was
likely discouraging longer, more stable D-type/background contracts. This is
just the *advertised* max window, not a binding commitment: pricing keeps
adjusting normally regardless, and a renter can still release early
whenever they want. Also used as the fallback "estimated" contract-end date
shown on the dashboard when Vast's real `end_date` isn't available yet (see
"Rate source" above — `expire_date_source: "estimated"` vs `"vast_api"`).
Override per rig in `/etc/gpu_monitor.conf` if you want a different window.

## Pricing target: mean (default) vs. p75/median/p25, with a low entry anchor

`vastai_pricing()` targets a configurable market stat, `PRICE_TARGET_STAT`
(default **`mean`**, changed from `median` on 2026-07-19) —
`vastai_market_stats()` already computes `p25`, `median`, `p75`, and `mean`
from live comparable listings, so switching is just picking which one to
converge toward (all four, plus whichever's active as `target`, are logged
and written to `market_snapshot`/`price_change` events either way — nothing
is lost by not targeting it).

```bash
PRICE_TARGET_STAT="p75"    # or "median"/"p25" — default is "mean"
```

`mean` sits above `median` in a right-skewed market (a handful of premium
listings pull the average up), so targeting it converges to a modestly
higher steady-state price than `median` did. That higher ceiling is offset
by a low **entry anchor** (below) so a machine doesn't sit priced at the
full mean while empty — it starts cheap and climbs.

### Entry anchor: start at median − 20%, climb up 1-2¢ at a time toward mean

A **never-priced machine** (just listed, current price is $0) no longer
jumps straight to the hard floor — it's anchored to `market_median x
(1 - START_PRICE_DISCOUNT)` (default **20%** below the fee-adjusted
**median** — deliberately the lower stat, not the mean it's climbing
toward, for an aggressive opening price), a deliberately low, attractive
opening price. Falls back to the hard floor if market median isn't
available that cycle, or if the anchor itself computes below the floor.

```bash
START_PRICE_DISCOUNT=0.20   # 20% below fee-adjusted median = the entry price
```

From the very next pricing cycle on, that machine is indistinguishable from
any other machine sitting more than 2¢ below its target — it climbs back
toward `PRICE_TARGET_STAT` (mean) via the same random 1-2¢ up-step every
cycle that any below-target machine gets (see `PRICE_ADJUST_UP_MIN/MAX`
below). Net effect: **start ~20% under median, then slowly walk up toward
mean** — not a one-time discount that sticks around.

### Idle-listing re-anchor (don't chase the target when nobody's renting)

If a listing (or a partially-rented machine's free GPU slot) sits
**unrented for `IDLE_LISTING_THRESHOLD` (default 2h, 7200s)**, the empty
listing itself is the market telling us the price is already too rich —
continuing to climb toward the target only makes that worse. Once a
machine crosses that threshold, `vastai_pricing()` re-anchors it to the
same low entry price a fresh listing gets (`market_median x (1 -
START_PRICE_DISCOUNT)`) **once** per vacancy — tracked via a per-machine
`<machine_id>.idle_reset` marker file alongside the vacancy timestamp, so
the re-anchor fires on the cycle vacancy first crosses the threshold, not
on every cycle after (which would just pin the price at the anchor forever
instead of climbing back up). From the next cycle on, it's the same
below-target climb described above.

```bash
IDLE_LISTING_THRESHOLD=7200   # seconds unrented before pricing re-anchors to the entry point
```

Vacancy is tracked per-machine in `/var/tmp/gpu_monitor_vacancy/<machine_id>`
(a timestamp of when the slot first went free) plus a same-directory
`<machine_id>.idle_reset` marker (created on re-anchor), both cleared the
instant the slot gets rented — so a machine that fills, empties, and sits
idle again starts a fresh 2h countdown and can re-anchor again, rather than
carrying over the old state. `price_change` events carry `idle_mode` and
`vacancy_hours` so the dashboard/history can tell a normal target-chase
adjustment apart from an idle re-anchor.

Rationale for a **verified** machine (Vast's own trust badge, check
`verification` via `dump-machine-json`) with a strong reliability score
(`reliability2`): it's a legitimately higher-quality listing than the
market's midpoint, so `p75` (top quartile) may still be worth targeting
over `mean` for Zappa1/Zappa2 (verified RTX 5090s); Zappa3 (RTX 5090, unverified
when this was written) is fine at the `mean` default. Falls back to `median` automatically
if the configured stat comes back unavailable/zero, or if
`PRICE_TARGET_STAT` is unset/unknown. The below-market Telegram alert and
the "within 2¢ of target" no-op log line both track whichever stat is
actually configured, so the messaging stays consistent with what's
actually being targeted.

### Known gap: every stat above is ask-side, not rented-side

`vastai_market_stats()` builds `p25`/`median`/`p75`/`mean` — and therefore
every target `PRICE_TARGET_STAT` can point at — entirely from Vast's
`/api/v0/bundles` endpoint with `rentable: true`. That's **currently-listed,
unrented offers**: other hosts' *asking* prices. It's the same cohort Vast's
own dashboard (Market Stats page, `cloud.vast.ai`) labels **"Available."**
Nothing in this pricing engine samples the **"Rented"** cohort — what
renters are actually, successfully paying — no such endpoint is wired in.

Confirmed live on zappa1, 2026-10-22, RTX 5090:

| | Available (asks) | Rented (actually paid) |
|---|---|---|
| P10 | $0.450 | $0.410 |
| Median | $0.572 | **$0.500** |
| P90 | $1.490 | **$0.700** |

Over that same window the pricing engine's computed targets ran
**$0.60-0.74 median, $0.78-0.90 p75** — above even the *Available* side's
official numbers, let alone the *Rented* side deals actually clear at.
`min(mean,p75)` and `mean` both get pulled up by Available's long tail of
aspirational/overpriced listings that may never actually rent; blending that
tail in produces a target noticeably richer than what the market actually
pays. Likely a real contributor to the chronic-vacancy issues this doc's
`IDLE_LISTING_THRESHOLD`/step-down machinery exists to paper over.

Marketplace-wide RTX 5090 supply was genuinely tight at the same snapshot
(90.5% rented, ~85 verified units available globally) — that's a separate,
real signal in favor of pricing *more* aggressively. The ask-vs-rented gap
above is a calibration problem in the target formula, not evidence demand is
weak; don't read it as "lower the target," read it as "the target is
measuring the wrong thing."

**Not yet done:** haven't located/confirmed the API endpoint backing Vast
dashboard's "Rented" series (the Market Stats page has a `CSV` export button,
`Time range` → `CSV`, which may be the fastest way to get that data's shape
without reverse-engineering the frontend's network calls). No code change
made for this yet — next step, if pursued: either (a) wire in a rented-side
data source and reweight the target formula toward it, or (b) as a cruder
stopgap, tune `MARKET_PRICE_DISCOUNT` down further so the Available-side
sample lands closer to where Rented actually sits.

## Workload throttle (global default, all rigs)

Low-value rentals get capped without kicking the renter: when a running GPU
workload classifies as **cracking** (hashcat/john) or **mining**, the GPU(s)
actually running that workload are capped, once past a new-rental grace
period; the cap lifts automatically when the rental flips to anything else or
ends.

**Per-model cap and normal-power base both changed 2026-07-20.** A real
inferencing/training renter can't actually pull full board power the way a
miner can, so the old flat per-model bases (500W/5090, 300W/5080) were
leaving legitimate performance on the table just to guard against the
uncommon low-value case. The base moved up, and the *protection* against a
low-value workload moved into a dedicated per-model throttle target instead
of one flat number for every card:

```bash
POWER_LIMITS=(
    "5090:575:78@475:80@450"   # normal base 575W (was 500W); unchanged thermal steps
    "5080:325:80@250"          # normal base 325W (was 300W); unchanged thermal step
)
WORKLOAD_THROTTLE_LIMITS=(
    "5090:400"   # mining/cracking throttle target for a 5090
    "5080:250"   # mining/cracking throttle target for a 5080 (non-profitable ceiling)
)
WORKLOAD_THROTTLE_WATTS=400     # fallback throttle watts for any model not listed above
WORKLOAD_THROTTLE_TYPES="cracking mining"
WORKLOAD_THROTTLE_GRACE_SECS=3600   # 60 min — see grace period below
```

- `get_workload_throttle_watts_for_gpu()` matches the GPU name against
  `WORKLOAD_THROTTLE_LIMITS` the same substring-match way
  `get_power_limit_for_gpu()` matches `POWER_LIMITS`; falls back to
  `WORKLOAD_THROTTLE_WATTS` for an unlisted model.
- **Zappa3's `/etc/gpu_monitor.conf` `WORKLOAD_THROTTLE_WATTS=250` override, if
  still present, is redundant** (harmless, but can be removed) — the default
  `WORKLOAD_THROTTLE_LIMITS` maps its RTX 5090 to `5090:400`, so the fallback
  value is never reached.
- Override per rig in `/etc/gpu_monitor.conf`: `WORKLOAD_THROTTLE_WATTS=0` to
  disable entirely, or edit `WORKLOAD_THROTTLE_LIMITS`/the type list.

### New-rental grace period (2026-07-20)

A brand-new rental gets `WORKLOAD_THROTTLE_GRACE_SECS` (60 min default)
before a named mining/cracking classification actually caps its GPU — a
process-name match alone shouldn't cost a fresh renter power the instant
their container starts. Measured from the offending process's own age (`ps
etimes` on the PID `nvidia-smi`/`pmon` reports for that GPU), not the
`rental_start` event, since `rental_start` is machine-level and wouldn't give
an incremental 2nd/3rd GPU on an already-rented multi-GPU box its own timer.
If the process's age can't be determined (PID gone, `ps` unavailable), it
throttles immediately rather than silently skipping protection forever —
unknown age fails toward capping, not away from it. Only gates the **named**
classifier path (`workload_throttle_active()`); the unnamed-miner heuristic
below already has its own built-in 30-minute sustained-behavior wait and is
unaffected.

**Per-GPU since 2026-07-20, and this matters a lot on partially-rented
machines.** The original version capped EVERY GPU whenever any one of them ran
a miner — which meant the *other* tenant on a multi-GPU machine silently
inherited the mining tenant's punishment. Confirmed live on Zappa1: GPU0's
long-term `matador-miner` rental kept the spare GPU1 capped at 400W (vs. its
575W curve), so every fresh renter of that 5090 got noticeably less power than
the card advertises, benchmarked below expectations, and churned out within
hours — a ~2-day streak of rapid rent/unrent cycles on the spare GPU that
stopped being mysterious the moment the rig-wide cap was noticed. A renter
must never inherit another renter's throttle.

- `hashcat.bin`, `matador`/`matador-miner`, and `wildrig-multi` are all
  recognized by name (`classify_workload()`'s known list) — `matador-miner`
  was missed until seen live on Zappa1 (2026-07-18) and `wildrig-multi` until
  seen live on Zappa1 again (2026-07-20, confirmed via its own command line:
  `--algo pearlhash --url stratum+tcp://...` connecting to a real mining
  pool), both added the same day they were spotted.
- **Fixed 2026-07-18**: `set_power_limits()` (resets every GPU to its raw
  per-model default) runs unconditionally both at startup and at the top of
  **every hourly cycle** (`CHECK_INTERVAL`), with no awareness of the
  workload/mining/profit throttle — only `thermal_adjust()` re-applies those,
  and it didn't used to run until up to `THERMAL_CHECK_INTERVAL` (60s) later.
  So a throttled rental would briefly spike back to full power **every single
  hour**, not just after a redeploy — caught live on Zappa2 (full power → capped
  within seconds of `set_power_limits` logging, well before the next scheduled
  `thermal_adjust` tick). Fixed by calling `thermal_adjust` immediately after
  every `set_power_limits` call (both at startup and in the main loop), so the
  cap is re-applied within the same cycle instead of leaving a window at full
  power.

### Rate-confirmed bypass — don't throttle a mining/cracking rental that's paying well

The blanket cap protects against a low-value rental burning full power for
little return, but it also silently caps hashrate on a renter who IS paying
well — with zero visibility to them, that's a real churn risk if they notice
degraded performance and move to an uncapped host. If this host's confirmed
live per-GPU rate (Vast's own `earn_day` — the same ground-truth figure the
profit throttle uses, never the listing price) is at/above the most recent
`market_snapshot`'s `MINING_THROTTLE_RATE_STAT` value for that GPU model (the
same fee-discounted comparable-listings data `vastai_pricing()` already
writes every cycle — no extra API call), `thermal_adjust()` skips the cap
entirely and leaves the normal per-model curve (575W/5090, 325W/5080) in
place.

```bash
MINING_THROTTLE_RATE_BYPASS=1       # default on; 0 = always throttle (original behavior)
MINING_THROTTLE_RATE_STAT="mean"    # or "p75" for a stricter bar — mean|p75|median|p25
```

- Falls through to the normal cap on any missing/unusable data (nothing
  rented, no market snapshot yet, bad numbers) — this only ever **lifts** the
  cap on confirmed-good data, never guesses.
- Host-level granularity, matching `workload_throttle_active()` itself: this
  fleet is one machine per host, so summing across "the" rented machine here
  isn't a narrowing of the existing all-GPUs-cap scope.
- Log lines to watch: `WORKLOAD THROTTLE: ... mining/cracking detected, but
  confirmed rental rate >= market {stat} → NOT capping, full power` (bypass
  engaged) vs. the existing `capping all GPUs to {watts}W` (bypass not met).
  `price_change`/`market_snapshot` events already carry per-stat values if you
  want to check what the current comparison basis actually is for a given GPU
  model.

### Unnamed-miner heuristic fallback

`classify_workload()` only recognizes a fixed list of known miner/cracker
binary names (`srbminer`, `xmrig`, `nbminer`, `t-rex`, `phoenixminer`,
`lolminer`, `gminer`, `teamredminer`, `matador`, `wildrig`, `hashcat`, ...) —
we missed `matador-miner` on Zappa1 until it was seen live and added
(2026-07-18), and `wildrig-multi` the same way (2026-07-20). Any future miner
running under a name not on that list would bypass the throttle the same way,
so there's now a behavioral fallback for exactly that case.

If the running process classifies as `unknown` and, for **30 minutes
straight**, every active GPU shows **≥95% compute utilization, ~0% NVENC/NVDEC
use, and no VRAM growth** (miners settle into a fixed working set and never
touch the video engines — a training/inference job doesn't typically hold
that exact combination that long), it's treated the same as a named
mining/cracking match: same per-model `WORKLOAD_THROTTLE_LIMITS` cap, same
auto-lift the instant the workload or rental changes — plus a one-time
Telegram alert, since (unlike a named match) this is an inference worth a
human glance, not a certainty. **Any** disqualifying sample (utilization
dips, encode/decode activity, VRAM growth) resets the 30-minute counter to
zero — deliberately strict, to keep false positives on legitimate
heavy-compute rentals rare. This path does NOT wait for
`WORKLOAD_THROTTLE_GRACE_SECS` on top of its own 30-minute sustain — see the
grace period note above for why.

```bash
MINING_HEURISTIC=1                       # default on; set 0 in a rig's conf to disable
MINING_HEURISTIC_MIN_UTIL=95             # % GPU compute utilization
MINING_HEURISTIC_MAX_ENCDEC=2            # % — ceiling on NVENC/NVDEC use
MINING_HEURISTIC_MAX_MEM_GROWTH_MIB=256  # vs. the previous ~60s sample
MINING_HEURISTIC_SUSTAIN_SECONDS=1800    # 30 min
```

This is a heuristic, not a certainty — a sustained, video-engine-idle,
memory-flat 95%+ compute job is *usually* mining, but check `nvidia-smi` /
the Telegram alert if you want to confirm, and use `profit-override` to force
full power back if it's a false positive.

## Config each rig needs (`/etc/gpu_monitor.conf`, chmod 600)

```bash
VASTAI_API_KEY="<account-level Vast.ai API key>"
TELEGRAM_CHAT_ID="<telegram chat id>"
# LLM_PROVIDER="openai"     # optional — this is the default. Or "anthropic".
OPENAI_API_KEY="<optional — enables the dashboard chat assistant, hub only>"
# plus any per-rig GPU_POWER_OVERRIDE / GPU_FAN_FLOOR (see above)
```

Without this file, Vast.ai rental detection, revenue, pricing and Telegram
alerts are all disabled and the rig shows "Free / $0" regardless of actual
rentals.

## Rig Assistant chat backend (hub only, read-only, swappable LLM provider)

The combined dashboard's chat panel ("Rig Assistant") can answer from the
loaded stats digest alone (no API key — this is the default, fully local and
private), or, if an LLM provider is configured in the **hub's** (Zappa1)
`/etc/gpu_monitor.conf`, it's backed by that provider with **read-only** tool
access to live GPU status, CPU load/temp, network status, and kaalia-log
search on any named rig.

**The provider is a config switch, not a code change.** `dashboard/assistant.py`
defines an `LLMProvider` interface (`complete(system_prompt, turns, tools)`)
that the tool-use loop (`run_chat()`) drives entirely in provider-agnostic
terms — a small list of `{role, text?, tool_calls?}` turns. Each provider
subclass is only responsible for translating that to and from its own wire
format (message shape, tool-call schema, SDK client). Two are built in:

| `LLM_PROVIDER` | Key needed | Default model | Notes |
|---|---|---|---|
| `openai` (default) | `OPENAI_API_KEY` | `gpt-4o-mini` (override: `OPENAI_MODEL`) | Largest complimentary daily token allowance (10M/day on gpt-4o-mini) under OpenAI's data-sharing free-tokens program — see below. |
| `anthropic` | `ANTHROPIC_API_KEY` | `claude-haiku-4-5` (override: `ANTHROPIC_MODEL`) | Cheapest/fastest Claude tier; ~$5 one-time trial credit for new accounts, no ongoing free tier. |

To switch providers on the hub: set `LLM_PROVIDER="anthropic"` (or back to
`"openai"`) plus that provider's own `<PROVIDER>_API_KEY` in
`/etc/gpu_monitor.conf`, `pip3 install anthropic` (or `openai`) if not
already present — `install.sh` does this automatically based on whatever
`LLM_PROVIDER` your conf currently has — then `sudo systemctl restart
gpu-dashboard`. No HTML/JS changes, no changes to the tool set. Adding a
*third* provider later means implementing one `LLMProvider` subclass and
adding it to `PROVIDERS` in `assistant.py` — `run_chat()`, the tools, and the
frontend don't change.

To use OpenAI's free daily tokens instead of paying per-token: enable data
sharing at platform.openai.com/settings/organization/data-controls/sharing
(org owner only). That grants up to 10M tokens/day free on `gpt-4o-mini`,
but means your prompts/tool outputs (rig stats, log lines) may be used for
OpenAI's training — fine for this use case (no secrets in the digest or
diagnostics) but worth knowing. You still need a positive account balance to
use the API at all, sharing or not — this is an account-level toggle, not
something the code here configures.

Architecture (why it's safe to run on a dashboard that has no login):

- The active provider's API key is read server-side only, straight out of
  `/etc/gpu_monitor.conf` (`dashboard/assistant.py`, `_conf_value()` — a plain
  regex read, the file is never `source`d by Python). It never reaches the
  browser; the frontend only ever calls this server's own `POST /api/chat`.
- Every tool is a **fixed, dedicated read function** — `nvidia-smi` with a
  fixed argument list, `/proc/loadavg` + hwmon reads, `ip -brief addr` + a
  ping to a hardcoded target, and kaalia-log search done with Python's `re`
  module directly (never a shelled-out `grep`). There is no raw/bash tool
  exposed to the model, so there's no command-injection surface regardless of
  what the model or a user types — and this holds for any provider, since the
  tool set is defined once, outside any provider class.
- No tool can write, restart, reconfigure, or change price/power on any rig —
  everything is a query. The system prompt also tells the model to say so if
  asked to change something.
- To answer about a rig other than the hub itself, the hub's `/api/chat`
  handler calls that peer's own `GET /api/diag/<gpu|cpu|network|kaalia>` —
  the same server-side proxy pattern `/api/peer` already uses for `/api/data`.
  Every rig serves its own `/api/diag/*` for itself; only the hub needs an LLM
  API key since only the hub's dashboard has the chat panel.
- `/api/chat` and `/api/diag/*` have no auth (matching every other endpoint
  on this dashboard), so `/api/chat` is rate-limited server-side (20
  requests/hour/IP, 100/hour total) since — unlike the other endpoints — it
  costs real money (or free-tier tokens) per call.

Nothing to do on the node rigs (Zappa2/Zappa3) besides the normal `install.sh`
run — they automatically pick up `/api/diag/*` and will serve it if the hub's
assistant asks about them. Only the hub needs the provider key.

## APC PDU power metering (Zappa1 + Zappa2 only)

The rack's APC Metered PDU (AP7811B) is read over SNMP to show real power draw,
energy (kWh) and electricity cost on the dashboard, plus **net profit** (combined
rental revenue − power cost) on the combined view.

**Configure it on ONE rig only — the hub (Zappa1).** Correction (2026-07-20,
confirmed against a manual meter cross-check): this PDU covers **Zappa1 and
Zappa2 only** — NOT "the whole rack" as earlier revisions of this doc claimed.
Zappa3 is on its own separate 15A outlet, not plugged into this PDU at all, so
it needs its own meter (see the Tapo section right below). Configure the PDU
poller on ONE rig only (the hub) regardless — it still meters two rigs' worth
of draw on one circuit, so if more than one rig polled it that combined energy
would be double/triple-counted. The poller is built into `gpu_monitor.sh` and
no-ops silently unless `PDU_HOSTS` is set, so it's safe that the same script
ships everywhere.

Add to **Zappa1's** `/etc/gpu_monitor.conf`:

```bash
PDU_HOSTS="192.168.1.<pdu-ip>"   # one or more PDU IPs, space/comma separated
PDU_SNMP_COMMUNITY="zappa1"      # SNMPv1 read community (NOT the default "public")
PDU_VOLTAGE=240                  # line voltage for the amps→watts conversion
PDU_ENERGY_RATE=0.25             # $/kWh blended rate
PDU_KWH_BASELINE=0               # optional: kWh already consumed before metering began
```

Then `apt install snmp` (for `snmpwalk`) and `sudo systemctl restart gpu-monitor`.

Why derived, not read directly: the AP7811B exposes **only load current** over
SNMP — its power (W) and cumulative-kWh registers return `notsupported`. The
monitor snmpwalks the phase-current column (`.1.3.6.1.4.1.318.1.1.26.6.3.1.5`,
tenths of an amp), sums all rows (handles 1- or 3-phase), multiplies by
`PDU_VOLTAGE`, and integrates over time into cumulative kWh. Because energy is
accumulated only while the monitor runs, seed `PDU_KWH_BASELINE` with any
pre-existing consumption if you want the lifetime figure to include it.

Check it from the terminal with `sudo pdu-power` (live watts + today + lifetime)
or `sudo pdu-power YYYY-MM-DD` for a past day. If SNMP can't be reached the
monitor logs one clear warning and keeps running; the dashboard power row simply
stays hidden until samples arrive.

## Tapo smart-plug power metering (per-rig, e.g. Zappa3)

For a rig that isn't on the shared APC PDU — Zappa3, on its own regular 15A
outlet — a TP-Link Tapo P110/P115/P100 (energy-monitoring model) plugged
inline meters that rig by itself. It writes the exact same `pdu_power` event
shape the PDU poller does (`gpu-monitor/tapo-poll.py`, called by
`gpu_monitor.sh`'s `tapo_poll()`), just tagged with that rig's own hostname,
so it slots into the existing dashboard/Prometheus pipeline automatically —
no separate panel, no code changes needed on the dashboard side.

**Configure it on the metered rig itself** (e.g. Zappa3's own
`/etc/gpu_monitor.conf`) — unlike the PDU, this is per-rig, not hub-only,
since each Tapo plug only sees its own rig's draw:

```bash
TAPO_HOST="192.168.1.<plug-ip>"    # the plug's local IP (static/reserved recommended)
TAPO_EMAIL="you@example.com"       # TP-Link account email — local-auth handshake only,
TAPO_PASSWORD="..."                # no cloud calls happen per-poll
TAPO_ENERGY_RATE=0.25              # $/kWh — defaults to PDU_ENERGY_RATE if unset
TAPO_KWH_BASELINE=0                # optional: kWh already consumed before metering began
```

Then `pip3 install python-kasa` (auto-installed by `install.sh` when
`TAPO_HOST` is already set at install time) and
`sudo systemctl restart gpu-monitor`. Poller cadence matches the PDU's
(`TAPO_POLL_INTERVAL`, default 300s) and it no-ops silently unless `TAPO_HOST`
is set, so it's safe that the same script ships everywhere.

Verify the plug is actually reachable and reporting before trusting live
polling:

```bash
TAPO_EMAIL="$TAPO_EMAIL" TAPO_PASSWORD="$TAPO_PASSWORD" \
  python3 /usr/local/bin/tapo-poll.py --host $TAPO_HOST --dump
```

`--dump` prints the device's real field values instead of writing an event —
confirm `current_consumption` is a sane instant-watts figure before relying on
it.

Why this integrates its own cumulative kWh instead of trusting the plug's
`consumption_total`: python-kasa documents that field as "total consumption
since last reboot", not a true lifetime counter — a WiFi drop, firmware
update, or power blip can silently reset it, which would cliff-drop a
"lifetime kWh" figure that trusted it directly. `tapo-poll.py` instead
integrates the plug's instant-watts reading into its own persistent state
file every poll, the same approach `pdu_poll()` already uses for the APC
unit.

**Multiple meters combine correctly, they don't need separate panels.** Once
more than one rig is writing `pdu_power` events (PDU covering Zappa1+Zappa2,
Tapo covering Zappa3), the combined dashboard's "Power Now" and "Lifetime
kWh" figures are computed as the latest reading **per host, summed** —
`combined.html`'s `renderPower()` groups by `host` before combining, so
whichever meter polled least recently doesn't silently drop out of the total.
The interval sums (today/30d/daily kWh, and cost) never had this problem —
summing every event's own `kwh_interval` already combines multiple meters
correctly on its own.
