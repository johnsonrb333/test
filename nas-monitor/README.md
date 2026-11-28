# DS1515+ burn-in monitor

Watches a Synology NAS for a week or two and records every restart, so you can
tell whether "it restarts randomly" is real and what kind of fault it points to.

- `nasmon.sh` runs on the NAS. Once a minute it appends uptime, load, memory and
  temperatures to `nasmon.csv`. It logs every clean shutdown and every boot, so a
  boot without a clean shutdown before it is flagged as **unexpected**, with how
  long the NAS had been up and how long it was down.
- `viewer.html` turns `nasmon.csv` into a report: verdict, uptime chart,
  temperatures, and a list of restarts and gaps. The file is read in your browser
  and never uploaded.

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
5. **Start it now.** Select `nasmon start` in the list and click **Run**. Within a
   minute, `nasmon.csv` appears in the `monitor` folder.
6. **Test it once.** Restart the NAS from DSM (your user menu at the top right >
   Restart). Once it's back, load `nasmon.csv` into the viewer. It should show
   **1 clean restart**. If it shows an unexpected restart instead, the shutdown task
   didn't run, so check step 4.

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
- To stop: disable both tasks, then run `bash /volume1/monitor/nasmon.sh stop`, or
  just restart the NAS.

## Reading the result

| What the log shows | What it points to |
|---|---|
| Only clean restarts | DSM updates, a power schedule, or you. Nothing wrong. |
| Unexpected restart, back within minutes | Crash while running. With the original RAM, the power supply is the first suspect; the C2000 fault can also do this early on. |
| Went down and stayed down | It didn't come back by itself. A blinking blue power LED with drives not spinning is the Atom C2000 clock fault; the 100 Ω resistor mod fixes it. |
| Readings stopped with no reboot | A stall or freeze. Watch for repeats. |

## Log format

`nasmon.csv` columns: `epoch,time,type,boot_id,uptime_s,load1,cpu_c,mem_pct,disk_c,note`

- `type`: `boot`, `hb` (heartbeat), `shutdown`, or `start` (the monitor restarted
  without a reboot)
- `disk_c`: `sda:34;sdb:36`
- `note` on `boot` lines: `prev=clean|unexpected|first_run went_down=<epoch>
  down_s=<seconds> prev_up_s=<seconds> boot_epoch=<epoch> cpu_src=sysfs|dsm|none`
