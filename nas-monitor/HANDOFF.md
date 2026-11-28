# Handoff: Synology DS1515+ burn-in

Context for picking up this work in another session. Everything below is current as of the first power-on (around Nov 27–28, 2026).

## The device

- **Synology DS1515+** (5-bay, Intel Atom C2538 quad-core, original 2 GB Synology RAM stick, internal power supply). Got it free from a classified ad. The seller said it "restarts randomly". **No drives came with it.**
- **Test drive:** a spare 160 GB SATA drive, now holding DSM. It's old, so it is itself a suspect until its extended S.M.A.R.T. test passes.
- **Network:** UniFi. The NAS is on "Mini Switch Office", port 4, with the DHCP address `192.168.10.191` (hostname DiskStation, MAC ends `49:ff`). The user's Mac mini is on the same /24 at `.25` and `.26`, with Ethernet (en0) and Wi-Fi both connected. Tailscale runs on the Mac at `100.83.247.91`.

## What could be wrong (suspects, most likely first)

1. **Power supply.** The RAM is the original stick, so incompatible RAM is unlikely, which moves the PSU to the top. A PSU crash usually happens under load or when the load changes.
2. **Intel Atom C2000 clock fault (erratum AVR54).** Affects every DS1515+. It shows up as random reboots or freezes, then failure to boot: the power LED blinks blue forever and the drives don't spin. The community fix is a 100 Ω resistor between the LPC clock line and 3.3 V. Pin locations differ between boards, so confirm the DS1515+ pins against a model-specific guide before soldering.
3. **Failing drive.** The 160 GB drive is old and can hang the NAS.
4. **Heat or fans.** Two rear fans.

## What has happened so far

1. Powered on with network. It booted, got `192.168.10.191`, and `find.synology.com` found it.
2. `http://192.168.10.191:5000` timed out in the browser. Pinging from the Mac gave timeouts, then `sendto: Host is down` / `No route to host`, meaning no ARP reply. UniFi still listed it as connected for 13m17s, rated "Excellent". The power LED was solid blue and the LAN LED flickered. The phone couldn't reach it either, nor could the Mac with Wi-Fi off and Tailscale quit. UniFi then dropped it, while the LAN LED kept flickering.
   - **Read as a possible stall or freeze about 10–15 minutes after power-on.** Not confirmed.
3. The user restarted it, and after that **DSM installed successfully and is running**.
4. **Open questions for the user:**
   - Did the 3-second power-button press shut it down cleanly, or did it need the 10-second force-off? A force-off would confirm a freeze.
   - Was the 160 GB drive inserted during the stall?
   - Which DSM version is installed (Control Panel → Update & Restore)?

## Security decisions already made

- **Treat it as no longer getting security updates.** Community sources say its last DSM is 7.1.1, with no 7.2. Synology's lifecycle policy puts the end of DSM 7.1's extended life around June 2025, though those dates may be extended.
- **LAN only.** No QuickConnect, no port forwarding, UPnP off on the router, and decline DSM's router setup.
- **Logins:** a strong, unique admin password. Turn on Auto Block and Account Protection (Control Panel → Security → Protection). 2FA is optional.
- **Malware risk is low.** DSM, settings and data live on the drives, none came with the unit, and DSM was installed fresh from Synology.
- **Remote access plan, for after the burn-in:**
  - Put Tailscale on the NAS. Use Tailscale's own DSM 7 x86_64 package, not the Package Center copy, which lags.
  - Add a weekly root Task Scheduler task: `/var/packages/Tailscale/target/bin/tailscale update --yes`
  - If DSM's firewall is on, allow `100.64.0.0/10`.
  - The `tailscale configure-host` boot task is only needed if the NAS must connect out to the tailnet.
  - **Never** enable Funnel. Don't make the NAS an exit node or subnet router. Protect the Tailscale account with 2FA.
  - The alternative is a Tailscale subnet router on another always-on device, with nothing installed on the NAS.

## Tools built

Repo `johnsonrb333/test`, branch `claude/sweet-hopper-feu8no`, folder `nas-monitor/`:

- `nasmon.sh`: the monitor and stress tester, runs on the NAS.
- `viewer.html`: the report page. It is also published (private to the user) at https://claude.ai/artifact/GAT8cCdWy6vVpBwMLHyvtY. You load `nasmon.csv` into it, and it is parsed in the browser only.
- `README.md`: the full setup guide.

### nasmon.sh

Run as root from DSM Task Scheduler. It writes to the folder it lives in (`/volume1/monitor/`).

| Command | What it does |
|---|---|
| `start` | Boot-up task. Starts a background heartbeat loop that writes a line every 60 s. |
| `shutdown` | Shutdown task. Logs a clean shutdown, and also ends any running stress test. |
| `summary` | Plain-text report. Good for a daily scheduled task with "send run details by email". |
| `stop` | Stops the monitor without logging a shutdown. |
| `stress 2h` | Runs a stress test. Accepts `90m`, `45s`, or a bare number of minutes; range 10 s–48 h. |
| `stress-stop` | Ends a stress test early. |

**How restarts are classified.** It compares the kernel `boot_id` (first 8 characters) with the last complete log line.
- **Same boot:** logs `start`, meaning the monitor itself was restarted.
- **New boot with a `shutdown` line for the previous boot:** a clean restart.
- **New boot without one:** **unexpected**. It records `went_down`, `down_s`, `prev_up_s` and `boot_epoch`, and saves the tail of `/var/log/messages` and `kern.log` (plus pstore) to `boots/<time>-unexpected/`.

**Stress test.**
- **CPU:** `sha256sum /dev/zero` on every core.
- **Disk:** a `dd` loop that writes a scratch file of 2× RAM (at least 1 GB, at most ¼ of free space, skipped under 256 MB) with `fdatasync`, then reads it back with `iflag=direct`.
- **Pattern:** 10 minutes on, 2 minutes off.
- **Safety:** checks temperatures every 30 s and aborts at CPU ≥ 90 °C or drive ≥ 55 °C.
- **How each run ends**, logged in `stress_off`: `reason=done|stopped|shutdown|too_hot`. A crash leaves no `stress_off` line, and the viewer marks that run as cut short by the NAS going down.

**Fan sources.** It uses the first one that works and logs which as `fan_src=` on the boot line:
- `sysfs`: RPM from `/sys/class/hwmon/*/fan*_input`.
- `snmp`: DSM's own normal/failed status from SYNOLOGY-SYSTEM-MIB, read from localhost over UDP 161 with community `public`. Needs SNMP turned on in DSM. The OIDs are `1.3.6.1.4.1.6574.1.4.1.0` (system fans) and `.4.2.0` (CPU fan).
- `none`: no per-minute fan reading.
- **In every case** it scans `/var/log/messages` and `/var/log/scemd.log` for fan-failure messages and logs them as `fan_alert`.

**Other readings.**
- CPU temperature comes from hwmon/thermal, with DSM's `synowebapi` as a fallback; logged as `cpu_src=`.
- Drive temperatures come from `smartctl -n standby` every 10 minutes, so sleeping drives aren't woken.

**CSV columns:** `epoch,time,type,boot_id,uptime_s,load1,cpu_c,mem_pct,disk_c,note,fan`
- **Types:** `boot`, `hb`, `shutdown`, `start`, `stress_on`, `stress_off`, `fan_alert`.
- **Examples:** `disk_c` looks like `sda:34;sdb:36`, and `fan` looks like `fan1:1250;fan2:1230` or `system:ok`.

**Other files it creates:** `.nasmon.pid`, `.nasmon-stress.pid`, `.nasmon-stress.tmp` (deleted after each run, and on the next boot after a crash), and `.nasmon-logpos`.

**Settings:** `NASMON_INTERVAL`, `NASMON_DISK_EVERY`, `NASMON_STRESS_ON`, `NASMON_STRESS_OFF`, `NASMON_MAX_CPU`, `NASMON_MAX_DISK`, `NASMON_STRESS_MB`, `NASMON_SNMP_COMMUNITY`. These are used only for testing: `NASMON_SNMP_PORT`, `NASMON_SYSLOGS`, `NASMON_DIR`, `NASMON_BOOT_ID`.

### viewer.html

Shows:
- a verdict with a status lamp;
- 8 readout tiles;
- uptime, temperature and fan charts, with stress runs shaded and off periods hatched;
- a table of restarts, stress tests and alerts;
- a day-by-day table and a guide to reading the result.

**"Hot at idle" check.**
- **Idle** means load below 1, outside stress tests, and more than 30 minutes after one ends.
- **Baseline** is the 25th percentile of idle temperatures.
- **It flags** CPU at or above min(baseline + 15, 75 °C), or a drive at or above min(baseline + 10, 50 °C), lasting at least 10 minutes.
- **A fan reading below 200 rpm** counts as stopped.

### What has been tested, and what hasn't

- **Tested in a Linux container:**
  - Clean, unexpected and monitor-restart classification.
  - Stress tests ending as done, stopped, shutdown and crash, plus scratch-file cleanup.
  - The SNMP query, against a stand-in agent.
  - The fan-alert log scan, on a fake log.
  - The viewer, with example and synthetic logs.
- **Not yet tested on real DSM:**
  - The sensor paths, `smartctl` and the `synowebapi` fallback.
  - Real SNMP.
  - `dd iflag=direct` on the volume.
  - Whether DSM's Shutdown trigger also fires on a reboot. The test restart in step 7 below checks this.

## Next steps (in DSM, in this order)

1. Storage Manager: create a storage pool and volume (`/volume1`).
2. Control Panel → Shared Folder: create `monitor`. Upload the latest `nasmon.sh` with File Station.
3. Task Scheduler → Triggered Task → User-defined script, user **root**:
   - `nasmon start`, event Boot-up: `bash /volume1/monitor/nasmon.sh start`
   - `nasmon shutdown`, event Shutdown: `bash /volume1/monitor/nasmon.sh shutdown`
4. Select `nasmon start` → Run. Check that `nasmon.csv` appears.
5. **Optional:** for fan status, turn on SNMP (v1/v2c, community `public`) in Control Panel → Terminal & SNMP, then restart the monitor.
6. **Optional:** a daily scheduled task running `summary`, with run details sent by email.
7. **Test restart from DSM.** The viewer should then show **1 clean restart**. Check the "Monitoring started" event to see which sensors it found.
8. **Extended S.M.A.R.T. test** on the 160 GB drive (Storage Manager → HDD/SSD → Health Info). Run it after the test restart, because a restart cancels it.
9. **Once that passes,** schedule a nightly stress test: a Scheduled Task, daily at 01:00, root, `bash /volume1/monitor/nasmon.sh stress 2h`.
10. **Burn in for 1–2 weeks** with a few cold starts. After the real drives go in, run a few more nights of stress tests, since one drive barely loads the PSU.
11. **Before swapping in the real drives,** download `nasmon.csv`, because a fresh DSM install loses the `monitor` folder.

## How to read the result

| What the log shows | What it points to |
|---|---|
| Only clean restarts, and stress tests finish | Fine. Those restarts came from updates, a power schedule, or the user. |
| Unexpected restart during a stress test | The power supply first; heat if temperatures were near the limit. |
| Unexpected restart while idle, back within minutes | The power supply first; the C2000 fault can also do this early on. |
| Went down and stayed down (long `down_s`), power LED blinking blue | The C2000 fault. The resistor mod is the fix. |
| A fan stopped, or hot at idle | A dead or clogged fan. |
| Readings stopped without a reboot | A stall or freeze. Watch for repeats. Compare with the stall on first power-on. |

## Useful from a machine on the LAN

- **A timestamped reachability log**, in case the NAS stalls again:
  - macOS: `ping --apple-time 192.168.10.191`
  - Linux: `ping -D 192.168.10.191`
- **Read the log without SSH:** mount the `monitor` SMB share (`smb://192.168.10.191/monitor`) and read `nasmon.csv` directly. The user enters the credentials.
- **Keep it simple:** leave SSH off on the NAS unless it's needed. Don't store DSM passwords. Never expose the NAS to the internet.
