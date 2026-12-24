# Runbook: "failed to inject CDI devices" / stuck gpu_occupancy

## Symptom

- Vast.ai dashboard shows a red banner: `failed to inject CDI devices: unresolvable CDI devices`
  and "Your machine is no longer visible in search due to an error."
- `vastai show machine <ID> --raw` shows:
  - `error_description`: `"failed to inject CDI devices: unresolvable CDI devices"` (or later `null`)
  - `gpu_occupancy`: stuck as `"x x "` (both GPUs flagged errored) even after fixes below
  - `listed: true` but `current_rentals_running: 0`, `earn_hour` collapses (e.g. ~$0.90/hr → ~$0.05/hr)
- `vastai self-test machine <ID> --ignore-requirements` fails with `Root state: zero_active_offers`
  ("no on-demand offer found") even though the machine is listed and hardware is healthy.

> If the banner instead reads `--storage-opt is supported only for overlay over xfs with
> "pquota" mount option`, that is a different fault -- see TROUBLESHOOTING-STORAGE-OPT.md.
> Root cause #2 below (stray self-rented instance) still applies to both.

## Root causes seen (check in this order)

1. **A GPU has fallen off the bus (Xid 79). CHECK THIS FIRST.**
   The CDI error is a *symptom* here, not the fault. If a GPU drops off PCIe, kaalia cannot write
   a CDI spec that includes it, so the next container asks for a device with no spec behind it and
   fails to launch. The visible error points at Docker; the cause is hardware, minutes earlier.

   **The check is fast and it invalidates every cause below it:** does `nvidia-smi` list all the
   GPUs the machine is supposed to have?

   ```bash
   nvidia-smi --query-gpu=index,name,pci.bus_id --format=csv
   journalctl -k --since "6 hours ago" | grep -iE 'Xid|fallen off the bus|recovery action'
   ```

   Signature (zappa1, machine 138419, 2026-09-15 00:48):
   ```
   NVRM: Xid (PCI:0000:01:00): 79, pid=..., name=nvidia-smi, GPU has fallen off the bus.
   NVRM: Xid (PCI:0000:01:00): 154, GPU recovery action changed from 0x0 (None) to 0x2 (Node Reboot Required)
   ```
   with `nvidia-smi` showing 1 GPU on a 2-GPU machine, and the monitor logging
   `Unable to determine the device handle for GPU0: 0000:01:00.0: Unknown Error`.

   **The Xid 154 wording varies.** Confirmed live on zappa1 (2026-10-30 08:32), the same
   fallen-off-the-bus fault produced `0x0 (None) to 0x1 (GPU Reset Required)` instead of
   `0x2 (Node Reboot Required)`. Treat both the same way -- they are the identical underlying
   fault, just a different recovery-action code from the driver. `gpu-monitor/xid79-autoreboot.sh`
   matches both strings for this reason; if you're grepping manually, match on
   `recovery action changed from 0x0` generally, not on one specific wording.

   **`Node Reboot Required` / `GPU Reset Required` means exactly that.** Xid 79 is not recoverable
   in software: the GPU stopped responding on PCIe and cannot be reset without a power cycle.
   Restarting Docker, regenerating CDI specs, or bouncing vastai will not bring it back. Do not
   waste an outage window on them.

   ```bash
   sudo reboot
   ```

   **`sudo reboot` can hang instead of completing.** The affected GPU's own PCIe device is what
   `reboot` needs to quiesce, and a card that has already fallen off the bus may not respond to
   that shutdown handshake — the command (and your SSH session) can just sit there. Confirmed live
   on zappa1 (2026-09-25): `sudo reboot` after a dual-GPU Xid 79 never returned; only pressing the
   physical reset button on the motherboard actually cycled the box. **Give `sudo reboot` at most
   ~30s to drop the SSH session — if it doesn't, stop waiting and power-cycle at the machine**
   (physical reset/power button, or IPMI/BMC power-cycle if you have remote access to it). Don't
   keep re-running `sudo reboot` from a hung session; it won't retry, it's just stuck.

   If you have no physical/IPMI access, the remote equivalent of a power-cycle is a magic SysRq
   hard reset, which bypasses the graceful shutdown path entirely instead of waiting on it:
   ```bash
   echo 1 > /proc/sys/kernel/sysrq
   echo b > /proc/sysrq-trigger
   ```
   Confirmed live on zappa1 (2026-10-30): recovered a dual-GPU-down state after `sudo reboot`
   hung, instantly. `xid79-autoreboot.sh` now goes straight to SysRq (sync `s`, read-only `u`,
   reboot `b`). It used to run `systemctl reboot` and fall back to SysRq after 30 s, but that
   fallback ran inside the watcher's own service, which the shutdown stops first. Its log shows
   every automatic reboot hanging that way: 2026-10-30 10:25:50 (back 10:39), 2026-10-31
   12:01:39 (back 12:17) and 2026-11-02 15:48:31 (back 16:02, only after someone pressed the
   power button). None of them logged the SysRq fallback.

   **A second, milder hang variant exists and is not Xid-related.** Also on zappa1 (2026-10-30,
   ~50 min after the Xid 79 above, on the next boot), an ordinary `reboot`/`shutdown` -- with no
   Xid 79/154 in the log at all -- hung for 7+ minutes on GPU0 during the Docker-unmount shutdown
   step:
   ```
   systemd: Failed unmounting var-lib-docker.mount - /var/lib/docker.
   kernel: nvidia-modeset: ERROR: GPU:0: Error while waiting for GPU progress: 0x0000ca7d:0 2:0:4048:4040
   ```
   (repeating every ~5s). This is `journalctl -b -1 -p err`'s signature for it -- different
   subsystem (`nvidia-modeset`, not `NVRM`/Xid), same family of problem: a GPU not releasing
   cleanly for shutdown. It self-resolved without intervention that time (box came up ~7 min
   later), so it is not yet known whether it ever needs the SysRq fallback above -- but if a
   reboot is stuck specifically on repeating `nvidia-modeset: ... waiting for GPU progress` lines
   rather than silence, this is why, and the same SysRq remedy applies if it doesn't self-resolve.

   **Reboot immediately if the machine is vacant** (`gpu_occupancy` all `x`, no running
   containers). A delisted machine earns $0, so there is no reliability left to protect and
   waiting only extends the outage. This is the one case that overrides the "never reboot for
   cleanup" rule below — it is a real fault, not cosmetics.

   After the reboot:
   ```bash
   nvidia-smi --query-gpu=index,name,pci.bus_id --format=csv   # expect the full count back
   vastai show machine <ID> --raw | grep -E '"listed"|"listed_gpu_cost"'
   ```
   Relisting takes a few minutes while kaalia re-registers; `VAST.AI INIT: API call failed` in the
   monitor log right after boot is just the agent not being up yet, not a fault.

   If the GPU does **not** come back, it is hardware — riser, power cable, or the card. The
   `PCI:0000:xx:00` address in the Xid line gives you the slot. Xid 79 after days of clean uptime
   on a rig that has been renting normally is more often a transient link drop than a dead card,
   so do not order parts off one event; do log it and watch for a repeat on the same bus address.

   **zappa1 repeat log, bus `0000:01:00` (GPU 0):** Xid 79 + 154 at 2026-10-31 12:01:08,
   2026-11-02 15:48:00 and 2026-11-03 06:38:52, each while that GPU was under a renter's full
   load (the 11-02 one with the mining throttle active at 450 W). The 11-03 line read `79,
   pid=175798, name=python, GPU has fallen off the bus`, which the watcher's exact-text match
   missed, so no auto-reboot fired and GPU 0 stayed dead until a manual reboot. Three times on
   the same bus in four days is a hardware fault, not a transient.

   **Reseated 2026-11-03 ~11:00-11:17 UTC:** GPU 0 (bus `01:00`) removed and reinserted during
   a SysRq power-off. Both GPUs back after boot (`01:00.0` and `03:00.0`, Gen5 x8 under load).
   If bus `01:00` drops again after this, reseat both ends of its power cable (not done this
   time), and if it repeats after that, swap GPU 0 and GPU 1 between slots to see whether the
   fault follows the card or the slot.

   **Repeat after the reseat, 2026-11-04 10:23:08:** Xid 79 + 154 on bus `01:00` again (4th
   time in 5 days), with GPU 0 under a renter (python3) and GPU 1 mining at 400 W. The fixed
   watcher caught it and SysRq-rebooted at 10:23:39; back up at 10:24 with both GPUs and both
   renters resumed (about 1 minute down, versus hours before). It happened ~1 min after zappa2
   came back from its own SysRq reboot (8 GPUs initialising); the PDU at `192.168.1.251`
   reads 4-4.8 kW, more than zappa1 alone draws, so the rigs likely share that circuit and a
   power sag is a candidate trigger. Reseating the card did not fix it. Next: reseat both ends
   of GPU 0's 12V-2x6 power cable and inspect the connector pins/housing for browning or
   melting; if it drops again, swap the two cards between slots.

   **Power cable reseated 2026-11-04 ~10:38-10:46 UTC** (during the driver-upgrade power-off):
   both ends of GPU 0's 12V-2x6 cable reseated; connector pins and housing looked normal, no
   browning or melting. Card and cable have now both been reseated. If bus `01:00` drops
   again, swap GPU 0 and GPU 1 between slots: fault follows the card -> RMA the card; stays at
   `01:00` -> slot/riser/motherboard.

   **zappa1 repeat, 2026-11-09 17:44:37:** bus `01:00` again, after 3.5 days clean (longest run
   yet). The watcher rebooted within a minute. Reliability fell 0.97 to 0.58. The same diag
   showed both GPUs at **525 W**, not the conf's `POWER_LIMITS=("5090:400")`. The source was
   `GPU_POWER_LIMIT=525` on line 21 of `/etc/gpu_monitor.conf` (install.sh's 5th argument
   can also put it in the systemd unit as `Environment=GPU_POWER_LIMIT=`). It forces one value
   on every GPU, logged as `GPU n -> 525W OK (override)`, and the per-model curve never
   applies. Removed 2026-11-09 and set `POWER_LIMITS=("5090:450")`; both GPUs now 450 W.
   diag.sh now prints `GPU_POWER_LIMIT` so this can't hide again.

   **zappa1 repeat, 2026-11-10 20:00:18:** bus `01:00` again, at 450 W this time, about 27 h
   after the last one and 7 min after a new 2-GPU ComfyUI renter (60115542, $0.47) started.
   The watcher rebooted at 20:00:49, back at 20:01:20 (~1 min). Reliability fell 0.90 to 0.50.
   The 450 W cap did not prevent it, so power limit is ruled out for this card. With every drop
   on `01:00`, the next step is the physical swap: put the `01:00` card in the other slot (or
   its riser/cable on the other card) at the next power-off. If the fault follows the card,
   it's the card; if it stays on `01:00`, it's the slot/riser.
   `01:00` is the **liquid-cooled ZOTAC** (subsystem `19da:1761`, VBIOS 98.02.2E.80.4A); `03:00`
   is an air-cooled MSI (`1462:5303`) that has never dropped. Before the swap, check the AIO
   tubing/radiator isn't pulling on the card (on an open rig the weight can twist the slot or
   riser connector, which gives exactly this intermittent fall-off-the-bus), check the
   pump/fan power lead, and the 12V-2x6 connector for browning and full seating.
   **2026-11-13 06:50:41: fifth `01:00` drop, the first at 475 W** (the owner raised POWER_LIMITS
   from 450 to 475 at 00:09). It came 3 min after a pytorch renter started (06:47). The watcher's
   SysRq reboot ran at 06:51:12, but **the ZOTAC did not come back**: after boot only the MSI
   (`03:00`, UUID `94d80956...`) enumerates, while Vast still lists the machine as 2 GPUs. A
   warm reset is no longer enough for this card; it needs a cold power-off, and zappa1 has no
   BMC (the APC PDU is metered, not switched), so that has to be done by hand. Reliability fell
   0.958 to 0.513. Set POWER_LIMITS back to 450 W.
   Owner did a manual cold power-off; after boot at 12:35 both GPUs enumerate again (ZOTAC on
   `01:00` at its usual ~40% pump/fan reading, MSI on `03:00`). This confirms the card had
   latched in a state that only removing power clears. POWER_LIMITS was still 475 at that boot.
   Afterwards Vast still showed `error_description: failed to inject CDI devices: unresolvable
   CDI devices` (verified, listed), left over from the hours the ZOTAC was missing; the 13:36
   Vast self-test did not overwrite it. Base spec regenerated at ~15:30 as a precaution
   (`nvidia-ctk cdi generate`): `gpu=0`, `gpu=1` and both UUIDs (`027f63a3` ZOTAC, `94d80956`
   MSI) present; 170 CDI devices total, i.e. ~33 accumulated per-container `D.*` specs.
   2026-11-14: renter churn on the ZOTAC. `vast-activity` section 4 shows both pytorch renters
   placed on GPU 0 (`01:00`, ZOTAC) destroyed their instance after exactly 2m05s (13:58 and
   15:07), while the ComfyUI renter on GPU 1 (MSI) stayed 26 min. Containers started cleanly
   and there was no Xid, so renters are rejecting the card itself (a quick benchmark or check
   that fails). The ZOTAC had run ~10 h of renter load at 450 W without a drop before this.
   The owner set zappa1 POWER_LIMITS to 500 W at ~15:35.
   **2026-11-15 20:56:02: ZOTAC (`01:00`) dropped again, the first drop at Gen4** (500 W).
   A new renter (`ha-tracking/pod`, 300 GB disk) had started on GPU 0 at 20:49-20:53; the drop
   came ~3 min later, the same "minutes after a new heavy job starts" pattern as before. The
   watcher's SysRq reboot at 20:56:33 brought both GPUs back this time (no cold power-off needed);
   the renter's instance restarted. Reliability 0.958 -> 0.504. Gen4 did not fix it. The card has
   now dropped on `01:00` at Gen5 and Gen4, at 450/475/500 W, and `vast-activity` shows renters on
   GPU 0 repeatedly leaving within 1-4 min while the MSI on GPU 1 holds 12 h+ rentals. Next: slot
   swap to separate card from slot; if the fault follows the card, RMA the ZOTAC.
   **2026-11-16 00:40:25: ZOTAC dropped again, now capped at 400 W** (`GPU_POWER_OVERRIDE=("0:400")`,
   the 5090 minimum, applied 21:57). Trigger as before: a stopped renter instance (C.60743878) was
   restarted on GPU 0 at 00:36:19 and the card fell off 4 min later. SysRq reboot recovered it.
   Two drops in under 4 h, at 400 W and Gen4, so neither power nor link speed is the cause.

   **2026-11-18 22:31:51 and 2026-11-21 14:08:46: ZOTAC (`01:00`) dropped twice more**, both at
   400 W and Gen4. The 11-21 drop came while the long-term ComfyUI LTX renter (C.60891455, GPU 0,
   since 11-16) was running, with no new job starting on GPU 0 just before it, so "minutes after a
   new job starts" no longer covers every drop. SysRq watcher rebooted at 14:09:17, back at 14:09:47
   (~1 min); the renter's container resumed after the reboot. Reliability fell 0.963 to 0.578.
   No `gpu-monitor` restart near either drop (the 11-18 restart was at 11:58, 10.5 h earlier).
   Next step stays the card/slot swap; after it, `GPU_POWER_OVERRIDE` is index-based, so move the
   400 W override to the ZOTAC's new index.

   **2026-11-23 15:51:47 and 2026-11-24 06:25:47: two more ZOTAC drops** (14 in total), again
   at 400 W and Gen4; the 11-24 one names the renter's `python3` (the same long-term ComfyUI LTX
   renter on GPU 0). Drops are getting more frequent: 11-18, 11-21, 11-23, 11-24. SysRq reboot
   recovered each in ~1 min. Reliability 0.856 -> 0.587. After 11-24 both GPUs were vacant and
   `dump-machine-json` showed `listed_gpu_cost = None`, `end_date = None`.

   **2026-11-24 slot swap (rig unlisted for maintenance).** B850 AI TOP: PCIEX16 and PCIEX8
   share 16 CPU lanes (x8/x8 with both used); the bottom slot is PCIe 4.0 x2 (chipset). The MSI
   is ~3.5 slots thick, so in slot 1 it leaves only ~1 cm above PCIEX8. First try put the ZOTAC
   in the bottom slot (`0D:00`, Gen4 x2): no drop in ~50 min of stress. Final layout: **MSI in
   PCIEX16 = GPU 0 `01:00` x8, ZOTAC in PCIEX8 = GPU 1 `03:00` x8**, both 450 W
   (`GPU_POWER_OVERRIDE` commented out). 20 min of both cards at 450 W / 100 %: no Xid. The MSI
   reached 80 C with its fan at 38 % (the lazy-fan card formerly zappa2 GPU 5), so
   `GPU_FAN_FLOOR=("0:70")` was added; the monitor logged `FAN: GPU 0 0% -> 70% (floor)`.
   Reading from now on: a drop on `03:00` = the ZOTAC card (RMA); a drop on `01:00` = slot 1/board.
   2026-11-11: AIO tubing/radiator checked by the owner, no strain on the card, so tube strain is ruled out. 2026-11-13: all 12V-2x6 plugs checked by the owner (seated, no browning), so the power connector is ruled out too. 2026-11-14 ~16:00: BIOS Settings > Miscellaneous > PCIEX16 and PCIEX8 Slot Link Speed set to Gen4 (Gigabyte AM5; the option is not under AMD CBS > NBIO). After boot both GPUs report `pcie.link.gen.max` 4, width x8; no slot swap, ZOTAC still on `01:00`, MSI on `03:00`. The ZOTAC/MSI slot swap was done 2026-11-24 (see above).

   **2026-12-16 00:23:17: ZOTAC dropped on `03:00`.** Xid 79 + 154 on `0000:03:00`, SysRq watcher reboot. This is the first drop on `03:00` this runbook records since the swap. It was not logged here at the time.

   **2026-12-18 19:21:19: ZOTAC dropped on `03:00` again.** Xid 79 `pid=3213283, name=python` on `0000:03:00`, with Xid 154 on both GPUs. Renter C.66662198 (pytorch, GPU 1, 27 min into its rental) was running. SysRq watcher reboot at 19:21:50, back at 19:22. Reliability fell 0.967 to 0.641 (0.686 at 20:13). The 5 V rail (`VDD_5_RUN`) was not checked at the time.

   **Verdict: the fault follows the card, not the slot.** Two drops on `03:00` after the swap, and all earlier drops on `01:00` were with this card in slot 1. Per the rule above, RMA the ZOTAC. Post-reboot GPU 1 rentals ended in 7m27s and 1m15s. Keep GPU 1 out of rotation until the card is replaced.

   **Again 2026-11-10 21:06:43, 65 min after that reboot:** the ZOTAC on `01:00` went into a
   `NV_ERR_GPU_IN_FULLCHIP_RESET` storm (`nvidia-smi`: "Unable to determine the device handle
   for GPU0: 0000:01:00.0: Unknown Error"). Inside the 2 h guard window, so the watcher alerted
   instead of rebooting, as designed. It also sent one Telegram alert per 5 log lines (5 in
   2 s); now limited to one per 30 min. Two failures in about an hour: the card or slot is
   getting worse, so take it out of service at the next power-off rather than reboot-looping.

   Full zappa1 list from diag (all `01:00`, the ZOTAC): 11-09 17:44:37, 11-09 20:59:56,
   11-10 20:00:18, 11-10 21:06:43. The last two each came within ~10 min of a new 2-GPU
   renter starting (19:53, then 60122040 at 20:57), so the card now fails as soon as it is
   loaded. Still dead at 22:24 with the guard window over: the watcher only reacts to new log
   lines, so a GPU that stays dead after the window waits for a human. By 22:24 the Vast
   snapshot showed `listed_gpu_cost`/`end_date` = None (offer gone).

   **zappa2 drop log (8x 5090, TYAN), from `journalctl _TRANSPORT=kernel | grep 'fallen off'`:**

   | When (UTC) | Bus | Index | Context |
   |---|---|---|---|
   | 2026-11-04 02:54:30 | `04:00` | GPU 0 | |
   | 2026-11-05 14:31:39 | `85:00` | GPU 5 (MSI) | renter python under load |
   | 2026-11-05 14:47:29 | `c2:00` | GPU 6 | renter python, 16 min after the one above |
   | 2026-11-06 19:33:33 | `85:00` | GPU 5 (MSI) | long-term renter at full 450 W; inlet *not* hot (no SEL alert since 15:13) |
   | 2026-11-07 05:32:06 | `c2:00` | GPU 6 | ~4 min after an 8-GPU renter started (05:28); renter ended `GPU_ERROR` |
   | 2026-11-09 15:38:05 | `c2:00` | GPU 6 | renter vLLM engine; card was already capped at 400 W by `GPU_POWER_OVERRIDE`, so the cap did not prevent it. Third drop on `c2:00` in 5 days |
   | 2026-11-09 21:47:09 | `c2:00` | slot 101 | 5.5 h after the 16:09 power-off/reboot. Afterwards the periodic bandwidthTest failed on the idle GPUs 0/1/3/4: a knock-on effect of the Xid 154 "Node Reboot Required" state, not four new faults |
   | 2026-11-10 13:32:52 | `83:00` | slot 105 | first drop on this slot; ~14 h after the Gen4 boot. `c2:00` (Gen4 + reseat) stayed up. Renter on GPU 0 (`04:00`, vLLM 400-450 W) unaffected; another renter ended `GPU_ERROR` at 13:50. With `83:00` gone the indices shift (idx4=`85:00`, idx5=`c2:00`, idx6=`c4:00`), so the index-based 400 W override sat on the wrong cards until the reboot. Recovered by a BMC power reset at 15:26, back at 15:32 with 8 GPUs, about 2 h down; reliability fell 0.866 to 0.56. A renter opened a Vast support ticket: their GPU (UUID `a0dab2ed...`, which is `06:00`/slot 110, the x4 card; the ticket's "C2:00" was wrong) gave `cuInit` error 999 with "GPU Recovery Action: Reboot". That is the Xid 154 state every surviving GPU enters after any drop, not a second fault, and only a host reboot clears it |
   | 2026-11-13 18:37:37 | `42:00` | slot 113 (GPU 2, UUID `bb45dbe5...`) | first drop on this slot, ~3 days after the 11-10 recovery, with 6 of 8 GPUs at 400-460 W under vLLM renters. The watcher confirmed Xid 154 in 2 s and BMC-power-cycled at 18:38:09; back at 18:40:34 with 8 GPUs, about 3 min down, so the auto-reboot worked as designed. Reliability still fell 0.964 to 0.589. Fifth different slot to drop (109, 106, 101, 105, 113): the fault is not one card or riser, which leaves shared power delivery (PSUs / 12 V distribution) or the board |
   | 2026-11-15 16:21:41 | `04:00` | slot 109 (GPU 0) | second drop on slot 109 (first 11-04), ~46 h after the previous one. Watcher BMC power cycle at 16:22:13, back 16:24:34 (~3 min). That evening (21:58-21:59) the BMC SEL shows `VDD_5_RUN` Lower Critical flapping, readings 4.45-4.56 V against the 4.49 V threshold; on 11-11 the same sensor sat at a constant 4.658 V across 1.9-2.6 kW GPU load, so the 5 V rail is now genuinely moving (sag), not just a fixed offset. In-band `ipmitool` also returned `Get Device ID command failed: 0x95` / `unexpected ID` errors. 23:09-23:10 log: 5 V read 4.487-4.555 V at 1.6-1.9 kW GPU draw (11-11: constant 4.658 V at 1.9-2.6 kW), so the baseline fell ~0.1-0.17 V in 4 days; no clear tracking with load in 6 samples. The SEL is flooding with these flaps (~1/s, ids 225b-2aaf in 100 min): the oldest retained entry is 20:16:52, so the start time is lost and real events (PERR at a drop) get overwritten. Next: multimeter on a spare Molex/SATA 5 V from the board's PSU to confirm the sag independently of the BMC sensor |
   | 2026-11-18 11:59:37 | `04:00` | slot 109 (GPU 0) | third drop on slot 109 (11-04, 11-15), ~68 h after the previous one. GPU 0 was running a vLLM renter at its 400 W override (411.9 W at 11:59:24; ~2.26 kW across all GPUs), so the 400 W cap did not prevent it. `gpu-monitor` had been restarted 30 s earlier (11:59:07) to apply `PRICE_FLOORS` 45; a causal link is unproven, since the other drops had no restart close by. Watcher confirmed at 11:59:38, BMC power cycle at 12:00:08, back at 12:02:34 with 8 GPUs (~3 min). `VDD_5_RUN` was still flapping at 4.45-4.52 V after boot |
   | 2026-11-26 15:55:52 | all 8 | all | **power event, not a card fault**: all 8 zappa2 GPUs and both zappa1 GPUs logged Xid 79 in the same second. The watcher saw `c4:00` first and BMC-power-cycled at 15:56:23, back 15:58:48 with 8 GPUs. Do not count it against any slot (or the zappa1 ZOTAC) |
   | 2026-12-07 10:40:40 | `04:00` | GPU 0 | single Xid 79, pid `nvtop` running on the rig |
   | 2026-12-17 07:03:25 to 2026-12-19 21:56:38 | `c4:00` | GPU 7 | 10 Xid 79 events in 3 days (12-17 07:03, 07:11 during `bandwidthTest`; 12-18 20:18; 12-19 05:12, 06:14, 19:41, 19:54, 21:39, 21:50 during `bandwidthTest`, 21:56). Each was a separate drop with a watcher reboot in between, not logged per event in this table. Last GPU 7 drop before today |
   | 2026-12-23 19:55:22 | `85:00` | GPU 5 | Root cause not established. Telemetry: GPU 5 ran at 474 W / 94 % at 19:18 with no drop, then idle at 19:29 (2.9 W). GPU 2 was at 475 W / 100 % at 19:50 and 19:55. Watcher confirmed Xid 154 and IPMI-rebooted at 19:55:53, back at ~19:58 with 8 GPUs. Renter C.67540339 on GPU 5 ended at the reboot. BMC SEL: 13x `PCI PERR` at 19:58:02, then `VDD_5_RUN` Lower Critical at 4.49 V at 19:59:14 (4.59 V at 19:59:15), the same 5 V sag as 12-22 15:08. Reliability 0.969 to 0.583, 0.682 at 23:19. Previous GPU 7 (`c4:00`) drops are in the rows above; this is the first `85:00` drop since 11-06. Root cause still open. |

   **2026-11-26: GPU 1 (`06:00`) MCIO cable replaced; x4 is fixed.** The owner rebooted after a
   power outage (~14:00 UTC; reliability 0.983 -> 0.591), then replaced GPU 1's MCIO cable. With
   the new cable the card trained x8, but its BAR0 got "can't assign; no space" and bridge
   `00:03.2` showed "Memory behind bridge [disabled]": the board ran out of 32-bit MMIO for that
   port, so only 7 GPUs came up. A reboot and `pci=realloc` (added to grub) did not fix it at
   first, and the BIOS has no MMIO/Above-4G option for it. During the 7-GPU window Vast hit
   `unresolvable CDI devices .../gpu=7` (C.62703356 at 14:08). After the 15:56 BMC power cycle
   (the power-event drop above), the rig came up with all 8 GPUs at x8, new cable still in, and
   `pci=realloc` active; CDI lists 8 UUIDs and the 17:13 Vast self-test ran on all 8.
   `pci=realloc` was then removed from `/etc/default/grub` (pending the next boot). **Check at
   the next reboot:** 8 GPUs = fixed; 7 with `06:00` missing = `pci=realloc` is needed, put it
   back (`sudo sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT="/&pci=realloc /' /etc/default/grub && sudo update-grub`).
   Pricing while reliability recovers: `PRICE_FLOORS` 30, `LONG_RENTAL_DAYS=0`,
   `MAX_RENTAL_DAYS=7` (temporary; revert to 45 / 30 / 14 once reliability is back over 0.9).
   **Result:** the boots at 19:56, 20:56, 21:08 and 03:10 (after `pci=realloc` was removed) all came up
   with 8 GPUs at x8, so the new cable fixed GPU 1 for good; `pci=realloc` is not needed.

   **2026-11-26/27: repeated house power loss.** zappa1 and zappa2 rebooted together at ~15:56,
   ~19:52, ~20:54 and ~03:08 UTC (journal boot markers on both; zappa2 SEL `ACPI S0/G0 working` at
   03:09:07). Only the 15:55 event left Xid lines (a dip both rigs rode through briefly); the others
   were full power cuts with no Xid. Reliability: zappa1 0.416 / 0.447, zappa2 0.341 at the low points.
   No UPS on either rig. Right after the 03:10 boot zappa2's BMC logged a burst of `PCI PERR` and the
   NVMe (`03:00.0`) corrected AER errors; watch whether PERR repeats outside a boot.

   **2026-11-09 ~23:50: BIOS PCIe link speed forced to Gen4 on all GPU slots** (was Auto/Gen5).
   After boot all 8 GPUs report `pcie.link.gen.max` 4, all x8 except `06:00` (slot 110, GPU 1),
   which has trained x4 since the 16:09 power-off and stayed x4 at Gen4 too, so it is physical
   (MCIO cable or seating), not signal speed. Judge Gen4 by `c2:00`: it dropped every 1-2 days
   (once 5.5 h after boot); 5+ days clean means Gen4 fixed it, then apply the same to zappa1.
   Also during the 2026-11-10 00:06 power-off, the MCIO cable for `c2:00` (slot 101) was
   reseated, so the 5-day test covers Gen4 plus the reseat together. The card was physically
   identified with a 2-minute load on index 6 (only that card's fan spins up; GPU 2 always
   idles at ~80% fan and GPU 5 at ~30%, so ignore those):
   `docker run --rm --device nvidia.com/gpu=6 --entrypoint python <local pytorch image> -c "..."`.

   **BMC PSU check, 2026-11-10: inconclusive.** `ipmitool sdr` lists PSU0/PSU1 sensors as
   `disabled` / `Not Readable`, so the BMC has no telemetry from these PSUs. The only power SEL
   events are `AC lost | Deasserted` (AC restored) at the planned power-ons (11-02, 11-07 04:16,
   11-09 16:08, 11-10 00:08), none at any drop time, so the board never lost AC input during a
   drop. Per-GPU 12V rails and the PSUs themselves remain unchecked; the PDU (`pdu-power.sh`) is
   the only power data source left.

   **BMC sensor snapshot, 2026-11-11 02:36, all 8 GPUs loaded (~3.5 kW):** 12V rails 12.00 /
   11.91 V, 3.3V 3.35 V: no sag at full load. `VDD_5_RUN` 4.66 V, below the usual 4.75 V
   (-5%) floor; the GPUs don't use 5V, but MCIO risers powered by SATA connectors would. Check
   whether it changes between idle and load (`ipmitool sensor get VDD_5_RUN`: 4.658 +/- 0.017 V, BMC lower critical 4.487 V = -10%, so "ok" to the board but under the ATX -5% spec). 10-min log 2026-11-11 10:34-10:45 with total GPU draw swinging 1905-2621 W: 5V stayed at 4.658 V and 12V at 11.913 V on every sample, so neither rail moves with load. The 5V is a fixed sensor offset, not sag; ruled out. Inlet MB 41 /
   OCP 35 C (50 C critical; last alert 11-06 15:13), CPU 48, VRM 48, DIMMs 35-37 C. No BMC fan
   or PSU readings on this open rig, and `dcmi power reading` returns 0 W, so the PDU is the
   only power meter. The SEL shows `Watchdog2 IPMI_Watchdog | Hard reset` at 11-07 07:07,
   11-09 23:49 and 11-10 15:26: those three recoveries were the BMC watchdog resetting a
   reboot that had hung, not someone pressing reset. That is why the zappa2 watcher ends
   with a BMC power cycle instead of a warm reboot.

   **GPU 5 (`85:00`; not the MSI, which the owner moved to zappa1) at 90 C with its fan at 30%, 2026-11-13 (nvtop):** clocks pulled back
   to 2415 MHz (thermal throttling) at 385/400 W while the other loaded cards ran 62-69 C at
   42-80% fan. Earlier readings had this card at 30% fan from idle to 76 C, and only once at
   66%, so its fans are not following temperature. During the 2026-11-10 fan test the owner
   saw one card with only 2 of its 3 fans spinning. `85:00` has dropped twice (11-05, 11-06),
   so a weak or failed fan on this card is a live suspect for those drops. Later the same day, idle at 9 W, it sat at 62 C with the fan still at exactly 30% while idle neighbours were 40-47 C at 0%: the fan reading never moves with temperature, at idle or under load. Next: read the fan control policy and target over NVML, and check whether the fans physically spin. **Root cause found 2026-11-13 03:05 (NVML via `/opt/nvml` venv + `nvidia-ml-py`):** both of GPU 5's fans were in **MANUAL** fan-control policy, pinned at a 30% target, so the card's own fan curve never ran. GPU 5 is an **ASUS** board (subsystem `1043:89ee`). GPU 2's fan 0 is also MANUAL, pinned at 80%, which is why GPU 2 "always idles at 80%". GPU 2's 80% was seen across the 11-07, 11-09 and 11-10 boots. GPU 5's earlier 30% readings came from the MSI that used to sit in `85:00`, so they say nothing about this ASUS card. Host check 2026-11-13: no X server, no fan or coolbits service, and nothing under /etc/systemd, cron, rc.local or /usr/local/bin sets fans (only gpu_monitor.sh's inert nvidia-settings path matches). The dashboard's cooling_api.py drives the AC Infinity room fan, not GPUs. `nvmlDeviceSetDefaultFanSpeed_v2` fixed GPU 2 (both fans now auto) but GPU 5 stayed MANUAL with no error, so either the ASUS card ignores the reset or a process with access to it (e.g. the renter's container) sets it back. **Actual cause (2026-11-13 03:18): our own fan floor.** After the 03:05 reset, GPU 2's fan 0 went back to MANUAL 80% before the monitor restart, then stayed fixed once `GPU_FAN_FLOOR=("5:80")` (left over for the MSI) was removed from the conf. `gpu_monitor.sh`'s nvidia-settings path set `[gpu:5]/GPUFanControlState=1`, which put GPU 5 in MANUAL at its 30% target. Then, unable to read GPU 5's fan list, it fell back to `[fan:5]`. nvidia-settings numbers fans globally, so fan 5 is GPU 2's fan 0 (GPU 0 = fans 0-1, GPU 1 = fans 2-4), and that fan got driven to 80%. The floor stopped GPU 5's fan curve and pinned the wrong card, every 60 s. **Confirmed:** the log has `FAN: GPU 5 30% → 80% (floor)` every ~60 s up to 03:17:59, then `FAN: restored automatic fan control on floored GPU(s)` when the monitor stopped at 03:18:45. nvidia-settings did reach a display, despite the earlier "control unavailable" assumption. The fan floor now uses NVML per GPU (each card's own fans), so this can't recur. **Fixed 2026-11-13:** `nvmlDeviceSetFanControlPolicy(h, fan, 0)` put both fans on automatic, and they stayed there for the 22 s watched (0% at 37 C idle, i.e. normal fan-stop). It didn't snap back at once, so a renter re-applying it within seconds is unlikely, but who set it originally is still unknown. `gpu_monitor.sh` now runs a fan-policy guard every 5 min: it resets any MANUAL fan and alerts on Telegram, so a repeat shows when and on which GPU (needs `/opt/nvml` with `nvidia-ml-py`). 400 W is the 5090
   minimum power limit, so power can't cool it further; lock its clocks lower until the fans
   are checked.

   **2026-11-10: `xid79-autoreboot` installed on zappa2** after the 83:00 drop sat for 2 h.
   On a rig whose BMC answers `ipmitool mc info` it ends with `ipmitool chassis power cycle`
   (cold boot by the BMC, with SysRq `b` as the fallback after 60 s); zappa1 still uses SysRq.
   Install, then test BEFORE enabling (an injected line with the service running reboots for real):
   ```bash
   cd /home/ronyzap/ronyzap.github.io && git pull
   install -m 755 gpu-monitor/xid79-autoreboot.sh /usr/local/bin/
   install -m 644 gpu-monitor/xid79-autoreboot.service /etc/systemd/system/
   # terminal 1: dry run (logs + TEST Telegram, never reboots)
   AUTOREBOOT_DRY_RUN=1 /usr/local/bin/xid79-autoreboot.sh
   # terminal 2: fake fault on bus ff:00, marked TEST so it can't be mistaken for a real drop
   echo 'NVRM: Xid (PCI:0000:ff:00): 79, TEST ONLY GPU has fallen off the bus' > /dev/kmsg
   echo 'NVRM: Xid (PCI:0000:ff:00): 154, TEST ONLY Node Reboot Required' > /dev/kmsg
   tail -5 /var/log/xid79_autoreboot.log   # expect "reboot method: ipmi" and "DRY RUN"
   # Ctrl-C terminal 1, then:
   systemctl daemon-reload && systemctl enable --now xid79-autoreboot
   ```
   Enabled on zappa2 2026-11-10 ~20:00 UTC; startup log confirmed `reboot method: ipmi`. The
   TEST lines on bus `ff:00` in that day's kernel log were written after the dry run had
   exited, so detection was not exercised on zappa2 (the same matching code has caught real
   drops on zappa1). Ignore those `ff:00` lines in diag. Pasting the steps above into one
   terminal does not work: the dry run blocks it and the rest runs only after Ctrl-C.

   Bus to physical slot (from `/sys/bus/pci/slots/*/address`; GPUs report serial `0`, so slot
   is the only way to find the card): `04:00`=109, `06:00`=110, `42:00`=113, `44:00`=114,
   `83:00`=105, `85:00`=106, `c2:00`=101, `c4:00`=102. Pairs (101/102, 105/106, 109/110,
   113/114) share a PCIe switch.

   UUIDs never change with index shifts or reboots, so use them to match a renter ticket or
   a Vast error to a card (`nvidia-smi --query-gpu=index,pci.bus_id,uuid --format=csv`, 2026-11-10):

   | Bus | Slot | UUID |
   |---|---|---|
   | `04:00` | 109 | `GPU-566e5ae0-abb3-e627-f417-440f91768b67` |
   | `06:00` | 110 | `GPU-a0dab2ed-9b32-a1bb-a1e8-50e48ac95468` |
   | `42:00` | 113 | `GPU-bb45dbe5-4d67-b43c-348b-5d46d5626a1f` |
   | `44:00` | 114 | `GPU-ada5ae30-f911-9eae-aa7a-6a02e49997e0` |
   | `83:00` | 105 | `GPU-09430fe5-1897-ef75-3b74-0741bb7c1f3e` |
   | `85:00` | 106 | `GPU-8e951f0f-b7b6-64fd-5a69-db3cc5de782f` (not the MSI: the MSI moved to zappa1, where it has a different UUID) |
   | `c2:00` | 101 | `GPU-4ca80fb9-44d5-485c-a75c-917c34a84f7c` |
   | `c4:00` | 102 | `GPU-819437f8-b208-8190-e7ef-0eb7e233edb8` |

   **As of 2026-11-10, four different slots have dropped (109, 106, 101, 105; 106 and 101 repeatedly) across all four PCIe switches**, so a single card, cable or link speed cannot explain them all. Gen4 did not stop drops on other slots; power delivery is now the main suspect.

   Two slots repeat (`85:00` twice, `c2:00` twice) and a third dropped once, on different root
   complexes. The two most recent drops had no inlet alert and one came minutes after a cold
   boot, so room heat no longer explains them; shared power delivery (PSUs, 12V-2x6 cables, the
   circuit shared with zappa1 via PDU `192.168.1.251`) is the leading suspect. The reboot sent
   at 2026-11-06 23:42 hung until ~04:17 (4.5 h down), and the 05:32 drop needed a BMC power
   reset at 07:07; reliability fell from 0.93 to 0.65 and the 30-day 4-GPU renter left.
   Mitigation in place 2026-11-07: `GPU_POWER_OVERRIDE` caps GPU 5 at 400 W. The `70@350` step does nothing: 400 W is the RTX 5090's minimum power limit, and `clamp_power_limit` raises any lower request to 400 W (seen 2026-11-12: GPU 5 at 71-76 C with a 400 W limit). So 400 W is as low as a power limit can take these cards; going lower would need clock locking (`nvidia-smi -lgc`).
   Next: check BMC PSU sensors/SEL, then in a window reseat the 12V-2x6 cables on `85:00` and
   `c2:00` (inspect for browning) and swap one of them with a card that has never dropped.

2. **Leftover self-test/self-rented instance holding the GPUs.**
   This is the most common cause and the one that resolved the Sep 2026 zappa1 (machine 138419)
   incident. A self-test container (e.g. image `vastai/test:self-test-cu128`) can stay "running"
   for many hours in the instance list, pinning both GPUs and keeping `gpu_occupancy` at `"x x "`
   even though no real rental is running.

   Check:
   ```bash
   vastai show instances-v1
   ```
   Look for an instance on your machine ID with a self-test image and a long `age(hours)` /
   `uptime(mins)` with `Util. % == 0.0`. Destroy it:
   ```bash
   vastai destroy instance <INSTANCE_ID>
   ```
   Then recheck after ~30-60s:
   ```bash
   vastai show machine <ID> --raw | grep -E '"error_description"|"gpu_occupancy"|"listed"'
   ```

3. **A missing per-container CDI spec.**

   **How CDI actually works on these rigs** (measured on zappa1 2026-09-15 — an earlier version
   of this runbook described it wrongly, so read this before judging any `cdi list` output):

   - Specs live in `/etc/cdi/` as YAML, one file per vendor.
   - `nvidia.yaml` is the **base** spec, vendor `nvidia.com/gpu=*`.
   - kaalia writes an **additional spec per container** at launch, vendor `D.<container-hash>`,
     named `/etc/cdi/D.<hash>.yaml`. These accumulate; they are not cleaned up on exit.
   - Each vendor contributes 5 devices: `gpu=0`, `gpu=1`, one per GPU UUID, and `gpu=all`.

   So on a healthy 2-GPU host: **5 x (1 base + N container specs)**. zappa1 showed `Found 35 CDI
   devices` (7 vendors) while completely healthy. A large number is normal and is **not** the
   fault. Only two things matter:

   - every vendor lists every GPU the machine has, and
   - the `D.<hash>` named in the error actually exists.

   ```bash
   nvidia-ctk cdi list
   ls -la /etc/cdi/
   docker ps -a
   ```

   **The real signature.** Take the hash out of the error message and look for it:
   ```
   unresolvable CDI devices D.da39805c259ed6a4...e200e2d621e/gpu=0: unknown
   ```
   If that `D.<hash>` is **absent** from `nvidia-ctk cdi list`, the spec was never written. That is
   not a corrupt registry — it means kaalia could not enumerate the GPUs at launch time, which
   sends you back to **root cause #1**. Regenerating specs will not fix it.

   **What regenerating can and cannot do:**
   ```bash
   sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml && nvidia-ctk cdi list
   ```
   This rewrites **only** `nvidia.yaml`. It is safe while listed and needs no service restart.
   It fixes a stale *base* spec (e.g. one written while a GPU was missing, or after a driver
   upgrade). It **cannot** create a missing `D.<hash>` spec — only kaalia writes those.

   **Fresh `D.*.yaml` files appearing every few minutes means the CDI path is working.** On zappa1
   four specs were written in 20 minutes (02:11, 02:16, 02:20, 02:25) while the console still
   showed the old banner — containers were launching fine and the banner was stale.

   **Orphaned specs:** correlate `/etc/cdi/D.*.yaml` against `docker ps -a`. A spec whose container
   is gone is dead weight, but it is ~15KB and harms nothing. **Never delete a spec whose container
   still exists** — that recreates exactly the unresolvable-device failure.

   **Dead containers.** `docker rm` is safe only once you know the rental is over:
   ```bash
   docker ps -a --format '{{.ID}}  {{.Names}}  {{.Status}}  {{.Image}}'
   ```
   `Exited (137)` is SIGKILL — how Vast stops an instance a renter **paused**, not necessarily one
   they abandoned. Those show as `current_rentals_resident` and the renter may still be paying for
   the disk and expecting to resume. Check the console for those instance IDs first. Deleting a
   paused renter's container destroys their data and invites a report against the machine, which
   costs far more than a stale banner. `clients: []` is suggestive, not proof.

4. **GPU GSP/UVM firmware crash (real hardware-adjacent fault).**
   Check `dmesg` / `journalctl -k` for:
   ```
   NVRM: ... rpcSendMessage failed
   NVRM: GspRmFree failed
   NVRM: nvGpuOpsReportFatalError: uvm encountered global fatal error 0x60, requiring os reboot to recover
   ```
   If present, a full host reboot is required (not fixable at the container/software level).
   ```bash
   sudo reboot
   ```

5. **Orphaned kaalia processes** from repeated `systemctl restart vastai.service` can cause
   inconsistent status reporting. Check with `pgrep -a kaalia` — should be exactly one
   `launch_kaalia.sh` and one `kaalia`.

   **Kill the orphan by PID. Do NOT stop the service, and do NOT reboot for this.**
   ```bash
   pgrep -a kaalia          # identify the extra PID by its shorter elapsed time
   kill <orphan_pid>
   pgrep -a kaalia          # confirm one pair remains
   ```

   An orphaned kaalia on its own costs nothing measurable — it is untidiness, not a fault.
   Taking the machine offline to clean it up costs real reliability score (see below), so
   the cure is worse than the disease unless the machine is genuinely misreporting.

## The banner outlives the fault: `listed` is the field that matters

`error_description` is the **last error Vast recorded**, not live state. It does not clear on a
timer and nothing on the host clears it directly — it is overwritten the next time the machine
reports an instance outcome (a renter's container starting, or a passing self-test).

So after a fix, judge recovery by these, in this order:

```bash
vastai show machine <ID> --raw | grep -E '"listed"|"listed_gpu_cost"|"error_description"'
```

- `listed: true` **and** `listed_gpu_cost: <number>` → you are back in search and rentable. This is
  the part that earns. On zappa1 these flipped from `false`/`null` within ~3 minutes of the reboot.
- `error_description` still set while the above are good → **stale string, not a blocker.** It is
  gating nothing.

Do not reboot, restart vastai, or delete a renter's container to clear a banner. Per the
reliability rules below, that spends real score on a cosmetic field. Let the next rental or
self-test overwrite it.

If `listed` stays `false`, or `gpu_occupancy` stays `"x x "` after everything above, that is the
backend desync described in the escalation section — a support ticket, not more host-side work.

## Reliability score: do not spend it on cosmetics

The console's thumbs-up percentage is a rolling window that Vast weights heavily in search
ranking. Every minute the agent is not reporting counts against it.

On 2026-09-14 zappa2 climbed 57.86% -> 88.01% over ~20 hours of clean uptime after the PCI
SERR fix, then gave some of it back because `systemctl stop vastai` was used to clear a
duplicate kaalia — about four minutes offline for a cleanup that was not urgent.

Rules:

- **Never `systemctl stop vastai` for non-urgent work.** Target the specific process instead.
- Only an actual fault, or a deliberately scheduled test (e.g. the reboot test after fstab
  changes), justifies an offline window.
- Batch anything that *does* need downtime into one window rather than several.
- Do not try to compensate for a dip. The score recovers by itself as uptime accrues, the
  same way it climbed in the first place.

## Benign log noise that is NOT a fault

`gpu_monitor.sh`'s fault watcher greps broadly for `NVRM`, so some harmless driver messages
page as "GPU Fault". Before acting, check the BMC SEL (`ipmitool sel elist`) — a real fault
leaves a trace there; these do not.

```
NVRM: GPU7 gpuValidateRegOffset_IMPL: User does not have permission to access register offset 0x...
```

The driver **denying** an unprivileged register read. Mining and tuning software inside a
renter's container tries to poke GPU registers directly and cannot, so each attempt logs a
line — across 8 GPUs that is easily hundreds of lines. Seen on zappa2 2026-09-14 from a
`quantus-mining-fleet` rental. No Xid, no MCE, nothing in the SEL. Nothing to fix.

## Diagnostics to run (in order, before escalating)

```bash
nvidia-smi --query-gpu=index,name,pci.bus_id --format=csv   # FIRST: is every GPU present?
journalctl -k --since "6 hours ago" | grep -iE 'Xid|fallen off the bus'   # FIRST: Xid 79?
nvidia-smi                                   # GPU health/temps
vastai show machine <ID> --raw               # error_description, gpu_occupancy, listed, earn_hour
vastai self-test machine <ID> --ignore-requirements   # NOTE: space before flag, not "138419--ignore..."
nvidia-ctk cdi list
docker ps -a
vastai show instances-v1                     # check for stray self-test/self-rented instances
dmesg | grep -iE 'nvrm|xid|gsp'
```

## Escalation to Vast.ai support

If `gpu_occupancy` stays stuck as `"x x "` after all of the above (especially after confirming
no stray self-test instance and no GSP crash), it's a backend-side desync between Vast.ai's
occupancy tracker and actual machine state — not fixable locally. Message support with:

- Machine ID, how long it's been stuck, earn_hour before/after
- Confirmation that: machine is listed, nvidia-smi is clean, CDI registry is correct, bandwidth
  test passes on both GPUs, no process/container is holding the GPUs
- Explicit ask: "Can you manually clear/reset the gpu_occupancy flag for machine <ID>?"

Support may ask you to unlist/relist — this does NOT help if the machine never actually
delisted (`listed: true` the whole time); say so if you've already tried it.

## Key gotcha

`vastai self-test machine <ID> --ignore-requirements` needs a **space** before the flag.
Missing it (`138419--ignore-requirements`) produces a malformed request / 400 error that looks
like a different problem.
