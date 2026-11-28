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
#   bash nasmon.sh summary       plain-text report (also good for a daily email task)
#   bash nasmon.sh stop          stop monitoring without logging a shutdown
#   bash nasmon.sh stress 2h     load CPU and disk for 2 hours (or 90m, 45s; plain number = minutes)
#   bash nasmon.sh stress-stop   end a running stress test early
#
# Fans: logs RPM when the kernel exposes it, otherwise DSM's normal/failed
# fan status over SNMP (turn SNMP on in DSM), and in every case any fan
# failure DSM writes to the system log.
#
# A stress test runs every CPU core flat out and reads and writes a large file
# on the volume, in 10-minute bursts with 2-minute pauses, while the monitor
# keeps logging. It stops itself if the CPU reaches 90 C or a drive 55 C.

set -u
export PATH="$PATH:/usr/sbin:/usr/bin:/sbin:/bin:/usr/syno/sbin:/usr/syno/bin:/usr/local/bin"

SCRIPT_PATH=$(readlink -f "$0" 2>/dev/null || echo "$0")
DIR=${NASMON_DIR:-$(dirname "$SCRIPT_PATH")}
LOG="$DIR/nasmon.csv"
PIDFILE="$DIR/.nasmon.pid"
STRESS_PIDFILE="$DIR/.nasmon-stress.pid"
STRESS_FILE="$DIR/.nasmon-stress.tmp"
INTERVAL=${NASMON_INTERVAL:-60}        # seconds between heartbeats
DISK_EVERY=${NASMON_DISK_EVERY:-10}    # read disk temperatures every N heartbeats
STRESS_ON=${NASMON_STRESS_ON:-600}     # seconds of full load per burst
STRESS_OFF=${NASMON_STRESS_OFF:-120}   # seconds of rest between bursts
MAX_CPU=${NASMON_MAX_CPU:-90}          # stop a stress test at this CPU temperature (C)
MAX_DISK=${NASMON_MAX_DISK:-55}        # ... or at this drive temperature (C)
HEADER="epoch,time,type,boot_id,uptime_s,load1,cpu_c,mem_pct,disk_c,note,fan"
CPU_SRC=""
FAN_SRC=""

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

# Fan speeds from the kernel, if this model exposes them: "fan1:1250;fan2:1230".
fan_rpm_sysfs() {
    local f v name real seen="" out=""
    for f in /sys/class/hwmon/hwmon*/fan*_input /sys/class/hwmon/hwmon*/device/fan*_input; do
        [ -r "$f" ] || continue
        real=$(readlink -f "$f" 2>/dev/null || echo "$f")
        case " $seen " in *" $real "*) continue ;; esac
        seen="$seen $real"
        v=$(cat "$f" 2>/dev/null)
        case "$v" in ''|*[!0-9]*) continue ;; esac
        name=${f##*/}
        name=${name%_input}
        while case ";$out" in *";$name:"*) true ;; *) false ;; esac; do name="$name-2"; done
        out="${out:+$out;}$name:$v"
    done
    echo "$out"
}

# --- A tiny SNMP v2c GET, so no extra tools are needed. ---
# BER-encode a dotted OID that starts with 1.3 into hex.
oid_hex() {
    local part b bytes out="2b"
    local -a parts
    IFS=. read -ra parts <<< "${1#1.3.}"
    for part in "${parts[@]}"; do
        bytes=$(printf '%02x' $((part & 127)))
        part=$((part >> 7))
        while [ "$part" -gt 0 ]; do
            b=$(( (part & 127) | 128 ))
            bytes="$(printf '%02x' "$b")$bytes"
            part=$((part >> 7))
        done
        out="$out$bytes"
    done
    echo "$out"
}
tlv() { printf '%s%02x%s' "$1" $(( ${#2} / 2 )) "$2"; }   # tlv TAG HEXVALUE

# snmp_get_int OID: prints the integer value from the local SNMP agent.
snmp_get_int() {
    command -v timeout >/dev/null 2>&1 || return 1
    command -v od >/dev/null 2>&1 || return 1
    local community=${NASMON_SNMP_COMMUNITY:-public} comm vb pdu msg resp
    comm=$(printf '%s' "$community" | od -An -tx1 | tr -d ' \n')
    vb=$(tlv 30 "$(tlv 06 "$(oid_hex "$1")")0500")
    pdu=$(tlv a0 "020101020100020100$(tlv 30 "$vb")")
    msg=$(tlv 30 "020101$(tlv 04 "$comm")$pdu")
    resp=$(
        exec 3<>/dev/udp/127.0.0.1/"${NASMON_SNMP_PORT:-161}" || exit 1
        printf "$(printf '%s' "$msg" | sed 's/../\\x&/g')" >&3
        timeout 2 dd bs=1500 count=1 <&3 2>/dev/null | od -An -tx1 | tr -d ' \n'
    ) 2>/dev/null
    case "$resp" in
        *0201??) echo $((16#${resp: -2})) ;;
        *) return 1 ;;
    esac
}

# DSM's fan status over SNMP (SYNOLOGY-SYSTEM-MIB): 1 = normal, 2 = failed.
fan_status_snmp() {
    local v out=""
    if v=$(snmp_get_int 1.3.6.1.4.1.6574.1.4.1.0); then
        case "$v" in 1) out="system:ok" ;; 2) out="system:failed" ;; esac
    fi
    if v=$(snmp_get_int 1.3.6.1.4.1.6574.1.4.2.0); then
        case "$v" in 1) out="${out:+$out;}cpu:ok" ;; 2) out="${out:+$out;}cpu:failed" ;; esac
    fi
    echo "$out"
}

detect_fan_src() {
    if [ -n "$(fan_rpm_sysfs)" ]; then echo sysfs
    elif [ -n "$(fan_status_snmp)" ]; then echo snmp
    else echo none
    fi
}

fan_reading() {
    case "$FAN_SRC" in
        sysfs) fan_rpm_sysfs ;;
        snmp)  fan_status_snmp ;;
    esac
}

# Log a fan_alert line for each new fan failure DSM writes to its logs.
# Remembers how far it has read in each log in .nasmon-logpos.
scan_fan_alerts() {
    local f size pos key state="$DIR/.nasmon-logpos" line msg
    for f in ${NASMON_SYSLOGS:-/var/log/messages /var/log/scemd.log}; do
        [ -r "$f" ] || continue
        key=$(printf '%s' "$f" | tr '/' '_')
        size=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
        case "$size" in ''|*[!0-9]*) continue ;; esac
        pos=$(grep "^$key " "$state" 2>/dev/null | cut -d' ' -f2)
        if [ -z "$pos" ]; then pos=$size; fi        # first run: start from now
        if [ "$size" -lt "$pos" ]; then pos=0; fi   # the log was rotated
        if [ "$size" -gt "$pos" ]; then
            tail -c +"$((pos + 1))" "$f" 2>/dev/null | head -c 2000000 \
                | grep -iE '(^|[^a-z])fans?([^a-z]|$)|fan_?[0-9]' \
                | grep -iE 'fail|stop|malfunction|abnormal|error|not work|broken' \
                | tail -n 5 | while IFS= read -r line; do
                    msg=$(printf '%s' "$line" | tr -c 'A-Za-z0-9.:-' '_' | cut -c1-160)
                    log_line fan_alert "msg=$msg"
                done
        fi
        { grep -v "^$key " "$state" 2>/dev/null; echo "$key $size"; } > "$state.tmp" && mv "$state.tmp" "$state"
    done
}

# ---------- log ----------

ensure_log() {
    mkdir -p "$DIR"
    if [ -s "$LOG" ] && [ "$(head -n 1 "$LOG")" != "$HEADER" ]; then
        mv "$LOG" "$DIR/nasmon-$(date +%Y%m%d-%H%M%S)-old-format.csv"
    fi
    if [ ! -s "$LOG" ]; then echo "$HEADER" > "$LOG"; fi
}

# log_line TYPE [NOTE] [DISK]
log_line() {
    local type=$1 note=${2:-} disk=${3:-}
    note=$(printf '%s' "$note" | tr ',"\r\n' ';   ')
    ensure_log
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$(now_epoch)" "$(now_iso)" "$type" "$(boot_id)" "$(uptime_s)" \
        "$(load1)" "$(cpu_temp)" "$(mem_pct)" "$disk" "$note" "$(fan_reading)" >> "$LOG"
}

# Last complete line of the log (a crash can leave a half-written one).
last_good_line() {
    awk -F, 'NR > 1 && $1 ~ /^[0-9]+$/ && NF >= 11 { l = $0 } END { print l }' "$LOG"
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
        log_line boot "prev=first_run cpu_src=$CPU_SRC fan_src=$FAN_SRC" "$(disk_temps)"
        return
    fi

    IFS=, read -r last_epoch _ last_type last_boot last_up _ <<< "$last"

    if [ "$last_boot" = "$cur" ]; then
        # Same boot: the monitor itself was restarted.
        log_line start "gap_s=$((now - last_epoch)) cpu_src=$CPU_SRC fan_src=$FAN_SRC" "$(disk_temps)"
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

    log_line boot "prev=$prev went_down=$last_epoch down_s=$down_s prev_up_s=$last_up boot_epoch=$boot_epoch cpu_src=$CPU_SRC fan_src=$FAN_SRC" "$(disk_temps)"
    if [ "$prev" = unexpected ]; then snapshot_logs; fi
}

# ---------- process control ----------

# pid_from PIDFILE PATTERN: print the pid if that process is alive and is ours.
pid_from() {
    local pid
    [ -r "$1" ] || return 1
    pid=$(cat "$1" 2>/dev/null)
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$pid" 2>/dev/null || return 1
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q "$2" || return 1
    echo "$pid"
}
running_pid() { pid_from "$PIDFILE" 'nasmon.sh run'; }
stress_pid()  { pid_from "$STRESS_PIDFILE" 'nasmon.sh stress-run'; }

# Start this script detached in the background, so Task Scheduler returns at once.
launch() {
    if command -v setsid >/dev/null 2>&1; then
        setsid nohup bash "$SCRIPT_PATH" "$@" </dev/null >/dev/null 2>&1 &
    else
        nohup bash "$SCRIPT_PATH" "$@" </dev/null >/dev/null 2>&1 &
    fi
}

cmd_run() {
    local n=0 disk sleep_pid=""
    if running_pid >/dev/null; then exit 0; fi
    echo $$ > "$PIDFILE"
    trap '[ -n "$sleep_pid" ] && kill "$sleep_pid" 2>/dev/null; rm -f "$PIDFILE"; exit 0' TERM INT
    # A stress test cut short by a crash leaves its scratch file behind.
    if ! stress_pid >/dev/null; then rm -f "$STRESS_FILE"; fi
    CPU_SRC=$(detect_cpu_src)
    FAN_SRC=$(detect_fan_src)
    log_start
    scan_fan_alerts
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
        scan_fan_alerts
    done
}

cmd_start() {
    local pid
    if pid=$(running_pid); then
        echo "nasmon is already running (pid $pid). Log: $LOG"
        return 0
    fi
    ensure_log
    launch run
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
    local pid i=0
    if pid=$(stress_pid); then
        kill -USR1 "$pid" 2>/dev/null
        while stress_pid >/dev/null && [ "$i" -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
    fi
    if pid=$(running_pid); then kill "$pid" 2>/dev/null; fi
    # Only the quick sensor read here: DSM services are already stopping.
    if [ -n "$(cpu_temp_sysfs)" ]; then CPU_SRC=sysfs; fi
    if [ -n "$(fan_rpm_sysfs)" ]; then FAN_SRC=sysfs; fi
    log_line shutdown "clean"
    sync
}

# ---------- stress test ----------

# "90" or "90m" = minutes, "2h" = hours, "45s" = seconds. Prints seconds.
parse_duration() {
    local n=${1%[smh]}
    case "$n" in ''|*[!0-9]*) return 1 ;; esac
    case "$1" in
        *h) echo $((n * 3600)) ;;
        *s) echo "$n" ;;
        *)  echo $((n * 60)) ;;
    esac
}

human() {
    local s=$1
    if [ "$s" -ge 3600 ]; then
        if [ $((s % 3600)) -eq 0 ]; then echo "$((s / 3600)) h"; else echo "$((s / 3600)) h $((s % 3600 / 60)) min"; fi
    elif [ "$s" -ge 60 ]; then echo "$((s / 60)) min"
    else echo "$s s"
    fi
}

cpu_count() {
    nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 2
}

# Size of the scratch file in MB: twice the RAM, so reads have to come from
# the drive rather than the memory cache, but never more than a quarter of the
# free space. 0 means not enough space for the disk part of the test.
stress_disk_mb() {
    local free_mb mem_mb size
    if [ -n "${NASMON_STRESS_MB:-}" ]; then echo "$NASMON_STRESS_MB"; return; fi
    free_mb=$(df -Pk "$DIR" 2>/dev/null | awk 'NR == 2 { print int($4 / 1024) }')
    mem_mb=$(awk '/^MemTotal:/ { print int($2 / 1024) }' /proc/meminfo)
    size=$(( ${mem_mb:-1024} * 2 ))
    if [ "$size" -lt 1024 ]; then size=1024; fi
    if [ $(( ${free_mb:-0} / 4 )) -lt "$size" ]; then size=$(( ${free_mb:-0} / 4 )); fi
    if [ "$size" -lt 256 ]; then size=0; fi
    echo "$size"
}

# One core flat out. exec makes the worker's pid the hashing process itself.
cpu_worker() {
    if command -v sha256sum >/dev/null 2>&1; then exec sha256sum /dev/zero
    elif command -v md5sum >/dev/null 2>&1; then exec md5sum /dev/zero
    else while :; do :; done
    fi
}

# Write the scratch file, read it back past the cache, repeat.
disk_worker() {
    local size=$1 ddpid="" fails=0
    trap '[ -n "$ddpid" ] && kill "$ddpid" 2>/dev/null; exit 0' TERM
    while :; do
        dd if=/dev/zero of="$STRESS_FILE" bs=1M count="$size" conv=fdatasync 2>/dev/null &
        ddpid=$!
        if wait "$ddpid"; then fails=0; else fails=$((fails + 1)); fi
        dd if="$STRESS_FILE" of=/dev/null bs=1M iflag=direct 2>/dev/null &
        ddpid=$!
        if ! wait "$ddpid"; then
            dd if="$STRESS_FILE" of=/dev/null bs=1M 2>/dev/null &
            ddpid=$!
            wait "$ddpid"
        fi
        ddpid=""
        if [ "$fails" -ge 3 ]; then exit 1; fi
        if [ "$fails" -gt 0 ]; then sleep 5; fi
    done
}

hottest_disk() {
    disk_temps | tr ';' '\n' | cut -d: -f2 | grep -E '^[0-9]+$' | sort -n | tail -n 1
}

cmd_stress_run() {
    local total_s=$1 start end now burst_end chunk cpu dmax ncpu size i workers="" sleep_pid=""
    if stress_pid >/dev/null; then exit 0; fi
    echo $$ > "$STRESS_PIDFILE"
    CPU_SRC=$(detect_cpu_src)
    FAN_SRC=$(detect_fan_src)
    ncpu=$(cpu_count)
    size=$(stress_disk_mb)
    start=$(now_epoch)
    end=$((start + total_s))

    stop_workers() {
        local p
        for p in $workers; do kill "$p" 2>/dev/null; done
        for p in $workers; do wait "$p" 2>/dev/null; done
        workers=""
    }
    # finish REASON [EXTRA]
    finish() {
        [ -n "$sleep_pid" ] && kill "$sleep_pid" 2>/dev/null
        stop_workers
        rm -f "$STRESS_FILE" "$STRESS_PIDFILE"
        log_line stress_off "reason=$1 ran_s=$(( $(now_epoch) - start ))${2:+ $2}"
        sync
        exit 0
    }
    trap 'finish stopped' TERM INT
    trap 'finish shutdown' USR1

    log_line stress_on "planned_s=$total_s cpu_workers=$ncpu disk_mb=$size burst_s=$STRESS_ON pause_s=$STRESS_OFF max_cpu=$MAX_CPU max_disk=$MAX_DISK"
    sync
    while :; do
        now=$(now_epoch)
        if [ "$now" -ge "$end" ]; then break; fi

        # Burst: every core plus the disk.
        i=0
        while [ "$i" -lt "$ncpu" ]; do cpu_worker & workers="$workers $!"; i=$((i + 1)); done
        if [ "$size" -gt 0 ]; then disk_worker "$size" & workers="$workers $!"; fi
        burst_end=$((now + STRESS_ON))
        if [ "$burst_end" -gt "$end" ]; then burst_end=$end; fi
        while now=$(now_epoch); [ "$now" -lt "$burst_end" ]; do
            chunk=$((burst_end - now))
            if [ "$chunk" -gt 30 ]; then chunk=30; fi
            sleep "$chunk" & sleep_pid=$!
            wait "$sleep_pid"; sleep_pid=""
            cpu=$(cpu_temp)
            dmax=$(hottest_disk)
            if [ -n "$cpu" ] && [ "$cpu" -ge "$MAX_CPU" ]; then finish too_hot "cpu_c=$cpu"; fi
            if [ -n "$dmax" ] && [ "$dmax" -ge "$MAX_DISK" ]; then finish too_hot "disk_c=$dmax"; fi
        done
        stop_workers

        # Rest, so the load swings up and down.
        now=$(now_epoch)
        if [ "$now" -ge "$end" ]; then break; fi
        chunk=$STRESS_OFF
        if [ $((now + chunk)) -gt "$end" ]; then chunk=$((end - now)); fi
        sleep "$chunk" & sleep_pid=$!
        wait "$sleep_pid"; sleep_pid=""
    done
    finish done
}

cmd_stress() {
    local secs pid size
    if ! secs=$(parse_duration "${1:-60}"); then
        echo "Usage: bash $SCRIPT_PATH stress [minutes | 90m | 2h | 45s]" >&2
        return 2
    fi
    if [ "$secs" -lt 10 ] || [ "$secs" -gt 172800 ]; then
        echo "Pick a duration between 10 seconds and 48 hours." >&2
        return 2
    fi
    if pid=$(stress_pid); then
        echo "A stress test is already running (pid $pid). To end it: bash $SCRIPT_PATH stress-stop"
        return 0
    fi
    if ! running_pid >/dev/null; then cmd_start >/dev/null || return 1; fi
    size=$(stress_disk_mb)
    launch stress-run "$secs"
    sleep 1
    if ! pid=$(stress_pid); then
        echo "The stress test did not start. Check that $DIR is writable." >&2
        return 1
    fi
    echo "Stress test running for $(human "$secs") (pid $pid)."
    echo "  CPU: all $(cpu_count) cores at 100%"
    if [ "$size" -gt 0 ]; then
        echo "  Disk: writing and reading a $size MB file in $DIR"
    else
        echo "  Disk: skipped, not enough free space on the volume"
    fi
    echo "  Pattern: $(human "$STRESS_ON") bursts with $(human "$STRESS_OFF") pauses"
    echo "  Stops early if the CPU reaches $MAX_CPU C or a drive $MAX_DISK C."
    echo "To end it early: bash $SCRIPT_PATH stress-stop"
}

cmd_stress_stop() {
    local pid i=0
    if ! pid=$(stress_pid); then
        echo "No stress test is running."
        return 0
    fi
    kill "$pid"
    while stress_pid >/dev/null && [ "$i" -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
    echo "Stress test stopped."
}

cmd_summary() {
    local pid state
    if [ ! -s "$LOG" ]; then
        echo "No log yet at $LOG. Run: bash $SCRIPT_PATH start"
        return 1
    fi
    if pid=$(running_pid); then state="running (pid $pid)"; else state="NOT running"; fi
    if pid=$(stress_pid); then state="$state, stress test running"; fi
    awk -F, -v now="$(now_epoch)" -v state="$state" -v log_path="$LOG" -v interval="$INTERVAL" -v script="$SCRIPT_PATH" '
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
    NR == 1 || $1 !~ /^[0-9]+$/ || NF < 11 { next }
    {
        pb = prev_boot
        if (first == "") { first = $1; first_t = $2 }
        if (pb == $4 && $5 - prev_up > 5 * interval && $3 != "start") {
            stalls++
            stall_list = stall_list sprintf("  %s  no readings for %s (no reboot)\n", prev_t, dur($5 - prev_up))
        }
        last = $1; last_t = $2; last_up = $5
        prev_t = $2; prev_boot = $4; prev_up = $5

        if ($7 != "" && $7 + 0 > cpu_max) { cpu_max = $7 + 0; cpu_max_t = $2 }
        if (($4 in s_open) && $7 != "" && $7 + 0 > s_cpu) s_cpu = $7 + 0
        n = split($9, disks, ";")
        for (i = 1; i <= n; i++) {
            split(disks[i], dv, ":")
            if (dv[2] + 0 > disk_max) { disk_max = dv[2] + 0; disk_max_t = $2; disk_max_n = dv[1] }
        }

        n = split($11, fans, ";")
        for (i = 1; i <= n; i++) {
            split(fans[i], fv, ":")
            if (fv[2] ~ /^[0-9]+$/) {
                fan_rpm = 1
                if (fan_min == "" || fv[2] + 0 < fan_min) { fan_min = fv[2] + 0; fan_min_t = $2; fan_min_n = fv[1] }
                if (fv[2] + 0 > fan_max) fan_max = fv[2] + 0
                if (fv[2] + 0 < 200) fan_stopped++
            } else if (fv[2] == "ok") fan_ok++
            else if (fv[2] == "failed") { fan_failed++; if (fan_failed_t == "") fan_failed_t = $2 }
        }
        if ($3 == "fan_alert") {
            fan_alerts++
            m = kv($10, "msg"); gsub(/_+/, " ", m)
            alert_list = alert_list sprintf("  %s  %s\n", $2, substr(m, 1, 100))
        }

        if ($3 == "stress_on") { s_open[$4] = $1; s_runs++ }
        else if ($3 == "stress_off") {
            if ($4 in s_open) { s_total += $1 - s_open[$4]; delete s_open[$4] }
            r = kv($10, "reason")
            if (r == "done") s_done++
            else if (r == "too_hot") s_hot++
            else s_stopped++
        }

        if ($3 == "boot") {
            p = kv($10, "prev"); during = ""
            if (pb != "" && pb != $4 && (pb in s_open)) {
                wd = kv($10, "went_down") + 0
                during = sprintf(" during a stress test (%s in)", dur(wd - s_open[pb]))
                s_total += wd - s_open[pb]; delete s_open[pb]
                if (p == "unexpected") s_crash++; else s_stopped++
            }
            if (p == "unexpected") {
                unexpected++
                ev = ev sprintf("  %s  UNEXPECTED restart%s: had been up %s, was down %s\n", $2, during, dur(kv($10, "prev_up_s")), dur(kv($10, "down_s")))
            } else if (p == "clean") {
                clean++
                ev = ev sprintf("  %s  clean restart: was down %s\n", $2, dur(kv($10, "down_s")))
            }
        }
    }
    END {
        if (first == "") { print "The log has no readings yet."; exit }
        for (b in s_open) { if (b == prev_boot) s_running = 1; s_total += last - s_open[b] }
        printf "NAS monitor summary\n"
        printf "Log               %s\n", log_path
        printf "Monitor           %s\n", state
        printf "Watching since    %s  (%s)\n", first_t, dur(last - first)
        printf "Last reading      %s  (%s ago)\n", last_t, dur(now - last)
        printf "Current uptime    %s\n", dur(last_up)
        printf "Restarts          %d unexpected, %d clean\n", unexpected, clean
        if (ev != "") printf "%s", ev
        if (stalls > 0) { printf "Stalls            %d\n%s", stalls, stall_list }
        if (s_runs > 0) {
            printf "Stress tests      %d, %s under load in total\n", s_runs, dur(s_total)
            printf "                  %d finished, %d stopped early, %d stopped for heat, %d ended by a crash%s\n", s_done, s_stopped, s_hot, s_crash, (s_running ? ", 1 running now" : "")
            if (s_cpu > 0) printf "Peak CPU in tests %d C\n", s_cpu
        } else {
            printf "Stress tests      none yet. Try: bash %s stress 2h\n", script
        }
        if (cpu_max > 0) printf "Peak CPU temp     %d C at %s\n", cpu_max, cpu_max_t
        else printf "Peak CPU temp     not available on this unit\n"
        if (disk_max > 0) printf "Peak disk temp    %d C (%s) at %s\n", disk_max, disk_max_n, disk_max_t
        if (fan_rpm) {
            printf "Fans              %d to %d rpm (lowest: %s at %s)\n", fan_min, fan_max, fan_min_n, fan_min_t
            if (fan_stopped > 0) printf "                  STOPPED or nearly stopped in %d reading(s)\n", fan_stopped
        } else if (fan_ok + fan_failed > 0) {
            if (fan_failed > 0) printf "Fans              FAILED in %d reading(s), first at %s\n", fan_failed, fan_failed_t
            else printf "Fans              normal in all %d readings (DSM status)\n", fan_ok
        } else printf "Fans              speed not reported by this unit\n"
        if (fan_alerts > 0) printf "Fan alerts        %d from the DSM log\n%s", fan_alerts, alert_list
        print ""
        if (fan_stopped + fan_failed + fan_alerts > 0) print "Fans: a fan stopped or failed at least once. Check the rear fans before trusting this unit."
        if (unexpected == 0) {
            printf "Verdict: no unexpected restarts in %s of watching", dur(last - first)
            if (s_runs > 0) printf ", including %s under stress", dur(s_total)
            print "."
        } else {
            printf "Verdict: %d unexpected restart(s)", unexpected
            if (s_crash > 0) printf ", %d of them during a stress test", s_crash
            print ". Load nasmon.csv into the viewer for details."
        }
    }' "$LOG"
}

case "${1:-}" in
    start)       cmd_start ;;
    run)         cmd_run ;;
    stop)        cmd_stop ;;
    shutdown)    cmd_shutdown ;;
    summary|status) cmd_summary ;;
    stress)      cmd_stress "${2:-60}" ;;
    stress-run)  cmd_stress_run "${2:?}" ;;
    stress-stop) cmd_stress_stop ;;
    *)
        echo "Usage: bash $0 {start|shutdown|summary|stop|stress [90m|2h]|stress-stop}"
        exit 2
        ;;
esac
