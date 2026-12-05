# RonyZap rig mechanics: debugging reference

Last updated: 2026-12-04. Applies to zappa1, zappa2, zappa3.

## Where evidence lives

| Source | Location | Retention problem | Fix |
|---|---|---|---|
| Vast host agent | `/var/lib/vastai_kaalia/kaalia.log` and `kaalia.logX` | Rotates to one generation only. Older windows are lost. | Hourly snapshot (`rig-archive.sh`) |
| Kernel and GPU events (Xid, AER, PCIe) | `journalctl -k` | Current boot only, and only persistent if journald is set to persistent storage | Persistent journal plus `journalctl -k -b -1 --utc` for the previous boot |
| Memory pressure | earlyoom journal entries, `/proc/pressure/memory` | earlyoom logs only when it acts | Hourly snapshot captures `free -h` and PSI |
| Power and BMC | `ipmitool sensor` (VDD_5_RUN, 5 V rail, lower critical 4.487 V) | Not stored | Log in the hourly snapshot |
| Reboot watcher | xid79-autoreboot (sysrq on zappa1, ipmi on zappa2) | Logs its own actions | Keep watcher log in the archive |
| Rental end reason | Vast instance history (web UI or Vast support) | Not on the rig | Record the instance ID and end time in the incident log |

## Deploy checklist (all rigs)

1. Copy `gpu-monitor/rig-archive.sh` to `/home/ronyzap/rig-archive.sh` on each rig and make it executable: `chmod +x /home/ronyzap/rig-archive.sh`.
2. Test it once by hand: `sudo /home/ronyzap/rig-archive.sh`. Confirm files appear under `/home/ronyzap/rig-archive/<UTC date>/`.
3. Install the hourly job in root's crontab: `sudo crontab -e`, then add
   `0 * * * * /home/ronyzap/rig-archive.sh >/dev/null 2>&1`
4. Make the journal persistent:
   ```
   ls /var/log/journal || echo "volatile: fix below"
   sudo mkdir -p /var/log/journal
   sudo sed -i 's/^#\?Storage=.*/Storage=persistent/' /etc/systemd/journald.conf
   sudo sed -i 's/^#\?SystemMaxUse=.*/SystemMaxUse=5G/' /etc/systemd/journald.conf
   sudo systemctl restart systemd-journald
   ```
   (Restarting journald does not interrupt running rentals.)
5. Verify: `ls /home/ronyzap/rig-archive/$(date -u +%F)/` shows kaalia copies and `kernel-HH.log` after the first hour.
6. Record in the incident log that the archive is live and the date it started.

## Retention and pruning

- Snapshots older than 30 days are deleted by the script. Disk use is roughly small per hour; check with `du -sh /home/ronyzap/rig-archive`.
- Do not stop or delete renter containers when cleaning up. Only the archive directory is touched.

## Incident log

Add one entry for every event: UTC time, rig, GPU index and PCI address, Vast instance ID, what happened, Xid codes, Vast end reason if known, action taken.

Open items:
- zappa2: instances C.63897785, C.63898260, C.63898777, C.63899522 ended about 2026-12-03 19:30 UTC. No rig-side cause found. The kaalia window for that time was already rotated out before the archive existed. Get the end reason from Vast instance history or support.
- zappa2: 5V rail (VDD_5_RUN) dipped to 4.49 V, eight events 2026-12-04 13:07–13:27 UTC. Watch for repeats in the archive.
- zappa2: storage error on `/var/lib/docker`: xfs_quota invalid name for volume V.51278691. Not yet investigated.
- zappa1: ZOTAC 5090 (GPU on 03:00) Xid 79 then Xid 154. RMA draft is prepared; card still in service until the renter ends and power-off is scheduled.

## What the archive does not cover

- It only starts from the day it is installed. It cannot recover earlier windows.
- Renter processes and their logs stay on the renter side.
