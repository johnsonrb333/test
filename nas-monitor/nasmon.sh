#!/bin/bash
# nasmon.sh - watches a Synology NAS for unexpected restarts.
#
# Every minute it appends one line to nasmon.csv (next to this script) with
# uptime, load, memory and temperatures. It also logs each boot and each clean
# shutdown, so a restart that was not preceded by a clean shutdown is flagged
# as "unexpected", along with how long the NAS had been up and how long it
# was down.
#
# Set up in DSM > Control Panel > Task Scheduler, both as user root:
#   Triggered task, event "Boot-up":   bash /volume1/monitor/nasmon.sh start
#   Triggered task, event "Shutdown":  bash /volume1/monitor/nasmon.sh shutdown
#
# Other commands:
#   bash nasmon.sh summary   plain-text report (also good for a daily email task)
#   bash nasmon.sh stop      stop monitoring without logging a shutdown

set -u
export PATH="$PATH:/usr/sbin:/usr/bin:/sbin:/bin:/usr/syno/sbin:/usr/syno/bin:/usr/local/bin"

SCRIPT_PATH=$(readlink -f "$0" 2>/dev/null || echo "$0")
DIR=${NASMON_DIR:-$(dirname "$SCRIPT_PATH")}
LOG="$DIR/nasmon.csv"
PIDFILE="$DIR/.nasmon.pid"
INTERVAL=${NASMON_INTERVAL:-60}        # seconds between heartbeats
DISK_EVERY=${NASMON_DISK_EVERY:-10}    # read disk temperatures every N heartbeats
HEADER="epoch,time,type,boot_id,uptime_s,load1,cpu_c,mem_pct,disk_c,note"
CPU_SRC=""

# ---------- readings ----------

now_epoch() { date +%s; }
now_iso()   { date +%Y-%m-%dT%H:%M:%S%z; }
uptime_s()  { cut -d. -f1 /proc/uptime; }
load1()     { cut -d' ' -f1 /proc/loadavg; }

boot_id() {
    if [ -n "${NASMON_BOOT_ID:-}" ]; then echo "$NASMON_BOOT_ID"; return; fi
    if [ -r /proc/sys/kernel/random/boot_id ]; then
        cut -c1-8 /proc/sys/kernel/random/boot_id
    else
        echo "b$(( $(now_epoch) - $(uptime_s) ))"
    fi
}

mem_pct() {
    awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} /^MemFree:/{f=$2}
         /^Buffers:/{b=$2} /^Cached:/{c=$2}
         END{ if (a == "") a = f + b + c; if (t > 0) printf "%d", (t - a) * 100 / t }' /proc/meminfo
}

# Highest reading from the kernel's temperature sensors, in whole degrees C.
cpu_temp_sysfs() {
    local f t max=""
    for f in /sys/class/hwmon/hwmon*/temp*_input \
             /sys/class/hwmon/hwmon*/device/temp*_input \
             /sys/devices/platform/coretemp.*/temp*_input \
             /sys/devices/platform/coretemp.*/hwmon/hwmon*/temp*_input \
             /sys/class/thermal/thermal_zone*/temp; do
        [ -r "$f" ] || continue
        t=$(cat "$f" 2>/dev/null)
        case "$t" in ''|*[!0-9]*) continue ;; esac
        if [ "$t" -gt 1000 ]; then t=$((t / 1000)); fi
        if [ "$t" -le 0 ] || [ "$t" -gt 125 ]; then continue; fi
        if [ -z "$max" ] || [ "$t" -gt "$max" ]; then max=$t; fi
    done
    echo "$max"
}

# DSM's own system temperature, used when the kernel exposes no sensors.
cpu_temp_dsm() {
    command -v synowebapi >/dev/null 2>&1 || return
    local t=""
    command -v timeout >/dev/null 2>&1 && t="timeout 15"
    $t synowebapi --exec api=SYNO.Core.System method=info version=1 2>/dev/null \
        | grep -o '"sys_temp"[[:space:]]*:[[:space:]]*[0-9]*' | grep -o '[0-9]*$' | head -n 1
}

detect_cpu_src() {
    if [ -n "$(cpu_temp_sysfs)" ]; then echo sysfs
    elif [ -n "$(cpu_temp_dsm)" ]; then echo dsm
    else echo none
    fi
}

cpu_temp() {
    case "$CPU_SRC" in
        sysfs) cpu_temp_sysfs ;;
        dsm)   cpu_temp_dsm ;;
    esac
}

# "sda:34;sdb:36". Drives that are spun down are skipped rather than woken.
disk_temps() {
    command -v smartctl >/dev/null 2>&1 || return
    local dev name t out=""
    for dev in /sys/block/sd? /sys/block/sata[0-9]*; do
        [ -e "$dev" ] || continue
        name=${dev##*/}
        t=$(smartctl -n standby -A -d sat "/dev/$name" 2>/dev/null \
            | awk '$1 == 194 || $1 == 190 { print $10; exit }')
        if [ -z "$t" ]; then
            t=$(smartctl -n standby -A "/dev/$name" 2>/dev/null \
                | awk '$1 == 194 || $1 == 190 { print $10; exit }')
        fi
        case "$t" in ''|*[!0-9]*) continue ;; esac
        out="${out:+$out;}$name:$t"
    done
    echo "$out"
}

# ---------- log ----------

ensure_log() {
    mkdir -p "$DIR"
    if [ ! -s "$LOG" ]; then echo "$HEADER" > "$LOG"; fi
}

# log_line TYPE [NOTE] [DISK]
log_line() {
    local type=$1 note=${2:-} disk=${3:-}
    note=$(printf '%s' "$note" | tr ',"\r\n' ';   ')
    ensure_log
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$(now_epoch)" "$(now_iso)" "$type" "$(boot_id)" "$(uptime_s)" \
        "$(load1)" "$(cpu_temp)" "$(mem_pct)" "$disk" "$note" >> "$LOG"
}

# Last complete line of the log (a crash can leave a half-written one).
last_good_line() {
    awk -F, 'NR > 1 && $1 ~ /^[0-9]+$/ && NF >= 10 { l = $0 } END { print l }' "$LOG"
}

# Copy the tail of the system logs after an unexpected restart, for later reading.
snapshot_logs() {
    local snap f
    [ -r /var/log/messages ] || [ -r /var/log/kern.log ] || [ -d /sys/fs/pstore ] || return
    snap="$DIR/boots/$(date +%Y%m%d-%H%M%S)-unexpected"
    mkdir -p "$snap" || return
    for f in /var/log/messages /var/log/kern.log; do
        [ -r "$f" ] && tail -n 400 "$f" > "$snap/${f##*/}.txt" 2>/dev/null
    done
    if [ -d /sys/fs/pstore ] && [ -n "$(ls -A /sys/fs/pstore 2>/dev/null)" ]; then
        cp -r /sys/fs/pstore "$snap/pstore" 2>/dev/null
    fi
}

# Decide what kind of start this is and log it.
log_start() {
    local cur last last_epoch last_type last_boot last_up now boot_epoch prev down_s
    cur=$(boot_id)
    now=$(now_epoch)
    ensure_log
    last=$(last_good_line)

    if [ -z "$last" ]; then
        log_line boot "prev=first_run cpu_src=$CPU_SRC" "$(disk_temps)"
        return
    fi

    IFS=, read -r last_epoch _ last_type last_boot last_up _ <<< "$last"

    if [ "$last_boot" = "$cur" ]; then
        # Same boot: the monitor itself was restarted.
        log_line start "gap_s=$((now - last_epoch)) cpu_src=$CPU_SRC" "$(disk_temps)"
        return
    fi

    if awk -F, -v b="$last_boot" '$3 == "shutdown" && $4 == b { found = 1 } END { exit !found }' "$LOG"; then
        prev=clean
    else
        prev=unexpected
    fi
    boot_epoch=$((now - $(uptime_s)))
    down_s=$((boot_epoch - last_epoch))
    if [ "$down_s" -lt 0 ]; then down_s=0; fi

    log_line boot "prev=$prev went_down=$last_epoch down_s=$down_s prev_up_s=$last_up boot_epoch=$boot_epoch cpu_src=$CPU_SRC" "$(disk_temps)"
    if [ "$prev" = unexpected ]; then snapshot_logs; fi
}

# ---------- process control ----------

running_pid() {
    local pid
    [ -r "$PIDFILE" ] || return 1
    pid=$(cat "$PIDFILE" 2>/dev/null)
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$pid" 2>/dev/null || return 1
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q 'nasmon' || return 1
    echo "$pid"
}

cmd_run() {
    local n=0 disk sleep_pid=""
    if running_pid >/dev/null; then exit 0; fi
    echo $$ > "$PIDFILE"
    trap '[ -n "$sleep_pid" ] && kill "$sleep_pid" 2>/dev/null; rm -f "$PIDFILE"; exit 0' TERM INT
    CPU_SRC=$(detect_cpu_src)
    log_start
    sync
    while :; do
        sleep "$INTERVAL" &
        sleep_pid=$!
        wait "$sleep_pid"
        sleep_pid=""
        n=$((n + 1))
        disk=""
        if [ $((n % DISK_EVERY)) -eq 0 ]; then disk=$(disk_temps); fi
        log_line hb "" "$disk"
    done
}

cmd_start() {
    local pid
    if pid=$(running_pid); then
        echo "nasmon is already running (pid $pid). Log: $LOG"
        return 0
    fi
    ensure_log
    if command -v setsid >/dev/null 2>&1; then
        setsid nohup bash "$SCRIPT_PATH" run </dev/null >/dev/null 2>&1 &
    else
        nohup bash "$SCRIPT_PATH" run </dev/null >/dev/null 2>&1 &
    fi
    sleep 1
    if pid=$(running_pid); then
        echo "nasmon started (pid $pid). Log: $LOG"
    else
        echo "nasmon did not start. Check that $DIR is writable." >&2
        return 1
    fi
}

cmd_stop() {
    local pid
    if pid=$(running_pid); then
        kill "$pid"
        echo "nasmon stopped."
    else
        echo "nasmon is not running."
    fi
}

cmd_shutdown() {
    local pid
    if pid=$(running_pid); then kill "$pid" 2>/dev/null; fi
    # Only the quick sensor read here: DSM services are already stopping.
    if [ -n "$(cpu_temp_sysfs)" ]; then CPU_SRC=sysfs; fi
    log_line shutdown "clean"
    sync
}

cmd_summary() {
    local pid state
    if [ ! -s "$LOG" ]; then
        echo "No log yet at $LOG. Run: bash $SCRIPT_PATH start"
        return 1
    fi
    if pid=$(running_pid); then state="running (pid $pid)"; else state="NOT running"; fi
    awk -F, -v now="$(now_epoch)" -v state="$state" -v log_path="$LOG" -v interval="$INTERVAL" '
    function dur(s,   d, h, m) {
        if (s < 0) s = 0
        d = int(s / 86400); h = int((s % 86400) / 3600); m = int((s % 3600) / 60)
        if (d > 0) return d "d " h "h"
        if (h > 0) return h "h " m "m"
        return m "m"
    }
    function kv(note, key,   i, n, parts, p) {
        n = split(note, parts, " ")
        for (i = 1; i <= n; i++) {
            split(parts[i], p, "=")
            if (p[1] == key) return p[2]
        }
        return ""
    }
    NR == 1 || $1 !~ /^[0-9]+$/ || NF < 10 { next }
    {
        if (first == "") { first = $1; first_t = $2 }
        if (prev_boot == $4 && $1 - prev_epoch > 5 * interval) {
            stalls++
            stall_list = stall_list sprintf("  %s  no heartbeat for %s (same boot)\n", prev_t, dur($1 - prev_epoch))
        }
        last = $1; last_t = $2; last_up = $5
        prev_epoch = $1; prev_t = $2; prev_boot = $4
        if ($7 != "" && $7 + 0 > cpu_max) { cpu_max = $7 + 0; cpu_max_t = $2 }
        n = split($9, disks, ";")
        for (i = 1; i <= n; i++) {
            split(disks[i], dv, ":")
            if (dv[2] + 0 > disk_max) { disk_max = dv[2] + 0; disk_max_t = $2; disk_max_n = dv[1] }
        }
        if ($3 == "boot") {
            p = kv($10, "prev")
            if (p == "unexpected") {
                unexpected++
                ev = ev sprintf("  %s  UNEXPECTED restart: had been up %s, was down %s\n", $2, dur(kv($10, "prev_up_s")), dur(kv($10, "down_s")))
            } else if (p == "clean") {
                clean++
                ev = ev sprintf("  %s  clean restart: was down %s\n", $2, dur(kv($10, "down_s")))
            }
        }
    }
    END {
        if (first == "") { print "The log has no readings yet."; exit }
        printf "NAS monitor summary\n"
        printf "Log               %s\n", log_path
        printf "Monitor           %s\n", state
        printf "Watching since    %s  (%s)\n", first_t, dur(last - first)
        printf "Last reading      %s  (%s ago)\n", last_t, dur(now - last)
        printf "Current uptime    %s\n", dur(last_up)
        printf "Restarts          %d unexpected, %d clean\n", unexpected, clean
        if (ev != "") printf "%s", ev
        if (stalls > 0) { printf "Stalls            %d\n%s", stalls, stall_list }
        if (cpu_max > 0) printf "Peak CPU temp     %d C at %s\n", cpu_max, cpu_max_t
        else printf "Peak CPU temp     not available on this unit\n"
        if (disk_max > 0) printf "Peak disk temp    %d C (%s) at %s\n", disk_max, disk_max_n, disk_max_t
        print ""
        if (unexpected == 0) printf "Verdict: no unexpected restarts in %s of watching.\n", dur(last - first)
        else printf "Verdict: %d unexpected restart(s). Load nasmon.csv into the viewer for details.\n", unexpected
    }' "$LOG"
}

case "${1:-}" in
    start)    cmd_start ;;
    run)      cmd_run ;;
    stop)     cmd_stop ;;
    shutdown) cmd_shutdown ;;
    summary|status) cmd_summary ;;
    *)
        echo "Usage: bash $0 {start|shutdown|summary|stop}"
        exit 2
        ;;
esac
