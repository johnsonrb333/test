# DS1515+ burn-in monitor

Watches a Synology NAS for a week or two, loads it with stress tests, and
records every restart, temperature, and fan reading. That tells you whether "it
restarts randomly" is real and which fault it points to.

- `nasmon.sh` runs on the NAS. Once a minute it appends uptime, load, memory,
  temperatures and fan readings to `nasmon.csv`. It logs every clean shutdown and
  every boot, so a boot without a clean shutdown before it is flagged as
  **unexpected**, with how long the NAS had been up and how long it was down.
  It can also run **stress tests** that load the CPU and disk.
- `viewer.html` turns `nasmon.csv` into a report: a verdict, uptime, temperature
  and fan charts, and a list of restarts, stress tests and alerts. The file is
  read in your browser and never uploaded.

## Setup (DSM 7)

You need one drive in the NAS and DSM installed (`find.synology.com`).

1. **Make a folder.** Control Panel > Shared Folder > Create. Name it `monitor`.
   On a fresh install that's `/volume1/monitor`.
2. **Copy the script in.** Open File Station, open `monitor`, then upload `nasmon.sh`.
3. **Start task.** Control Panel > Task Scheduler > Create > Triggered Task >
   User-defined script.
   - General: name `nasmon start`, user `root`, event `Boot-up`.
   - Task Settings > Run command: `bash /volume1/monitor/nasmon.sh start`
4. **Shutdown task.** Same again:
   - General: name `nasmon shutdown`, user `root`, event `Shutdown`.
   - Run command: `bash /volume1/monitor/nasmon.sh shutdown`
5. **Nightly stress test.** Task Scheduler > Create > Scheduled Task >
   User-defined script.
   - General: name `nasmon stress`, user `root`.
   - Schedule: daily, at 01:00.
   - Run command: `bash /volume1/monitor/nasmon.sh stress 2h`
6. **Optional: fan status.** Control Panel > Terminal & SNMP > SNMP: turn on the
   SNMP service with SNMPv1/v2c and the community `public`. See *Fans* below for why.
7. **Start it now.** Select `nasmon start` in the list and click **Run**. Within a
   minute, `nasmon.csv` appears in the `monitor` folder.
8. **Test it once.** Restart the NAS from DSM (your user menu at the top right >
   Restart). Once it's back, load `nasmon.csv` into the viewer. It should show
   **1 clean restart**. If it shows an unexpected restart instead, the shutdown task
   didn't run, so check step 4.

## Stress tests

`bash /volume1/monitor/nasmon.sh stress 2h` (or `90m`, `45s`; a plain number means minutes):

- runs every CPU core at 100%;
- writes a large file to the volume and reads it back, over and over. The file is
  twice the size of the RAM, so the reads come from the drive and not the memory
  cache. It is never more than a quarter of the free space, and it is deleted
  afterwards;
- works in 10-minute bursts with 2-minute pauses, because a failing power supply
  is more likely to trip on swings in load than on steady load;
- **stops itself** if the CPU reaches 90 °C or a drive 55 °C, and logs that it did.

To end a test early: `bash /volume1/monitor/nasmon.sh stress-stop`. Shutting down
or restarting from DSM also ends it cleanly. If the NAS crashes during a test, the
viewer marks the test as the moment it went down.

With only one test drive, the power supply is far from full load. Once the real
drives are in, run a few more nights of stress tests before you trust it with data.

## Fans

The fans on this model are run by a small controller board, not by the usual
Linux sensor drivers, so fan **speed** may not be visible to software. The monitor
uses whatever it can find, and the first line of the log records which
(`fan_src=`):

| `fan_src` | What you get |
|---|---|
| `sysfs` | Speed of each fan in RPM, every minute. The viewer charts it and flags any fan under 200 rpm as stopped. |
| `snmp` | DSM's own fan status, normal or failed, every minute. Needs step 6 above. |
| `none` | No per-minute fan reading. |

In every case it also watches DSM's system log for fan-failure messages. On top
of that, the viewer's **hot at idle** check flags the CPU or drives running well
above their normal idle temperature while the NAS isn't busy. That is what a dead
or clogged fan looks like, even when no fan data is available.

## Checking on it

- Download `nasmon.csv` from File Station (select it > Action > Download) and open
  it in the viewer. The viewer remembers the last file you loaded.
- For a plain-text summary in DSM, create a Scheduled Task (user `root`) that runs
  `bash /volume1/monitor/nasmon.sh summary`. Its output appears under Action > View
  result.
- **Optional daily email:** set up email in Control Panel > Notification, then on that
  scheduled task turn on "Send run details by email" and set it to run daily.

After an unexpected restart, the script also saves the tail of the system logs to
`monitor/boots/` for a closer look.

## Things to know

- Writing once a minute keeps the drives from going to sleep. That's fine for a
  test week.
- Drive temperatures are read every 10 minutes, and drives that are asleep are
  skipped instead of woken.
- Some units don't expose a CPU temperature. The log then shows `cpu_src=none`
  and the viewer says so.
- To stop everything: disable the three tasks, then run
  `bash /volume1/monitor/nasmon.sh stress-stop` and `bash /volume1/monitor/nasmon.sh stop`,
  or just restart the NAS.
- If you set a different SNMP community, start the monitor with
  `NASMON_SNMP_COMMUNITY=yourname bash /volume1/monitor/nasmon.sh start`.

## Reading the result

| What the log shows | What it points to |
|---|---|
| Only clean restarts, and stress tests finish | Restarts from DSM updates, a power schedule, or you. The hardware is holding up. |
| Went down during a stress test | Power supply first; heat if temperatures were near the limit. |
| Unexpected restart while idle, back within minutes | With the original RAM, the power supply is the first suspect; the C2000 fault can also do this early on. |
| Went down and stayed down | It didn't come back by itself. A blinking blue power LED with drives not spinning is the Atom C2000 clock fault; the 100 Ω resistor mod fixes it. |
| A fan stopped, or hot at idle | A dead or clogged fan. Check that both rear fans spin and are clean. |
| Readings stopped with no reboot | A stall or freeze. Watch for repeats. |

## Log format

`nasmon.csv` columns: `epoch,time,type,boot_id,uptime_s,load1,cpu_c,mem_pct,disk_c,note,fan`

- `type`: `boot`, `hb` (heartbeat), `shutdown`, `start` (the monitor restarted
  without a reboot), `stress_on`, `stress_off`, `fan_alert`
- `disk_c`: `sda:34;sdb:36`
- `fan`: `fan1:1250;fan2:1230` (RPM) or `system:ok` / `system:failed` (SNMP status)
- `note` on `boot` lines: `prev=clean|unexpected|first_run went_down=<epoch>
  down_s=<seconds> prev_up_s=<seconds> boot_epoch=<epoch> cpu_src=… fan_src=…`
- `note` on `stress_off` lines: `reason=done|stopped|shutdown|too_hot ran_s=<seconds>`
