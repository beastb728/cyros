# CyrOS shared shell library. Sourced by every cyros-* command.
#
# All filesystem roots can be overridden from the environment so the
# tools can be tested on a development machine against fake /proc and
# /sys trees (see tests/).

CYROS_PROC="${CYROS_PROC:-/proc}"
CYROS_SYS="${CYROS_SYS:-/sys}"
CYROS_ETC="${CYROS_ETC:-/etc/cyros}"
CYROS_RUN="${CYROS_RUN:-/run/cyros}"
CYROS_LIB="${CYROS_LIB:-/var/lib/cyros}"
CYROS_LOG="${CYROS_LOG:-/var/log/cyros}"

CYROS_PROFILES="performance balanced powersave"

cyros_init_dirs() {
    mkdir -p "$CYROS_RUN" "$CYROS_LIB" "$CYROS_LOG" 2>/dev/null || true
}

# --- small helpers --------------------------------------------------------

# Read the first line of a file, or print $2 if it is missing or empty.
cyros_read() {
    _v=""
    [ -r "$1" ] && read -r _v < "$1" 2>/dev/null
    [ -n "$_v" ] && echo "$_v" || echo "${2:-}"
}

# Write a value atomically, so readers never see a half-written file.
cyros_write() {
    _dir=$(dirname "$1")
    mkdir -p "$_dir" 2>/dev/null || true
    printf '%s\n' "$2" > "$1.tmp.$$" && mv -f "$1.tmp.$$" "$1"
}

cyros_is_profile() {
    case "$1" in
        performance|balanced|powersave) return 0 ;;
    esac
    return 1
}

# Rotate a log file once it grows past $2 bytes, keeping one old copy.
cyros_rotate() {
    [ -f "$1" ] || return 0
    _size=$(wc -c < "$1" 2>/dev/null || echo 0)
    if [ "$_size" -gt "$2" ]; then
        mv -f "$1" "$1.1"
    fi
}

cyros_timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

# --- memory / load --------------------------------------------------------

cyros_meminfo() {
    awk -v k="$1:" '$1 == k { print $2; found=1 } END { if (!found) print 0 }' \
        "$CYROS_PROC/meminfo" 2>/dev/null
}

cyros_mem_available_kb() {
    _a=$(cyros_meminfo MemAvailable)
    # Very old kernels have no MemAvailable; approximate it.
    if [ "$_a" -eq 0 ]; then
        _a=$(( $(cyros_meminfo MemFree) + $(cyros_meminfo Cached) ))
    fi
    echo "$_a"
}

cyros_mem_total_kb() {
    cyros_meminfo MemTotal
}

cyros_loadavg() {
    cut -d' ' -f1 "$CYROS_PROC/loadavg" 2>/dev/null || echo 0.00
}

# --- CPU utilisation ------------------------------------------------------

# Print "busy total" jiffies from the aggregate cpu line of /proc/stat.
cyros_cpu_sample() {
    awk '$1 == "cpu" {
        idle = $5 + $6           # idle + iowait
        total = 0
        for (i = 2; i <= NF; i++) total += $i
        print total - idle, total
        exit
    }' "$CYROS_PROC/stat" 2>/dev/null
}

# CPU utilisation (0-100) since the previous call. The previous sample is
# kept in $CYROS_RUN/cpu_sample, so the first call returns 0.
cyros_cpu_percent() {
    _now=$(cyros_cpu_sample)
    _prev=$(cyros_read "$CYROS_RUN/cpu_sample" "")
    cyros_write "$CYROS_RUN/cpu_sample" "$_now"
    [ -n "$_prev" ] || { echo 0; return; }
    echo "$_prev $_now" | awk '{
        db = $3 - $1; dt = $4 - $2
        if (dt <= 0) { print 0; exit }
        p = int(db * 100 / dt + 0.5)
        if (p < 0) p = 0; if (p > 100) p = 100
        print p
    }'
}

# --- battery --------------------------------------------------------------

# Print the sysfs directory of the first battery, or nothing.
cyros_battery_dir() {
    for _d in "$CYROS_SYS"/class/power_supply/*; do
        [ -d "$_d" ] || continue
        [ "$(cyros_read "$_d/type")" = "Battery" ] || continue
        # Skip batteries that report themselves absent.
        [ "$(cyros_read "$_d/present" 1)" = "1" ] || continue
        echo "$_d"
        return 0
    done
    return 1
}

# Print "capacity status" (e.g. "42 Discharging"), or "none AC" when the
# device has no battery.
cyros_battery() {
    _b=$(cyros_battery_dir) || { echo "none AC"; return; }
    _cap=$(cyros_read "$_b/capacity" "")
    if [ -z "$_cap" ]; then
        # Some fuel gauges only expose energy_now/energy_full.
        _now=$(cyros_read "$_b/energy_now" "$(cyros_read "$_b/charge_now" 0)")
        _full=$(cyros_read "$_b/energy_full" "$(cyros_read "$_b/charge_full" 0)")
        if [ "$_full" -gt 0 ]; then
            _cap=$(( _now * 100 / _full ))
        else
            _cap=none
        fi
    fi
    # Statuses such as "Not charging" contain a space; keep output to two words.
    echo "$_cap $(cyros_read "$_b/status" Unknown | tr ' ' '_')"
}

# --- profiles -------------------------------------------------------------

cyros_profile() {
    _p=$(cyros_read "$CYROS_ETC/default_profile" balanced)
    cyros_is_profile "$_p" && echo "$_p" || echo balanced
}

cyros_mode() {
    _m=$(cyros_read "$CYROS_ETC/mode" auto)
    [ "$_m" = manual ] && echo manual || echo auto
}

# --- services -------------------------------------------------------------

CYROS_DAEMONS="cyros-telemetryd cyros-decisiond cyros-autoprofiled"

cyros_daemon_running() {
    _pid=$(cyros_read "$CYROS_RUN/$1.pid" "")
    [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null
}

# --- prediction -----------------------------------------------------------

# Feed one CPU utilisation sample (0-100) into a Holt double-exponential
# smoothing model and print the utilisation forecast $2 steps ahead
# (default 2). The model state ("level trend", both x100) lives in
# $CYROS_RUN/predictor, so the forecast follows the telemetry history
# rather than the latest sample alone.
CYROS_ALPHA=50   # level smoothing, percent
CYROS_BETA=30    # trend smoothing, percent

cyros_predict() {
    _x=$(( $1 * 100 ))
    _h=${2:-2}
    set -- $(cyros_read "$CYROS_RUN/predictor" "")
    if [ $# -ne 2 ]; then
        _level=$_x
        _trend=0
    else
        _plevel=$1
        _ptrend=$2
        _level=$(( (CYROS_ALPHA * _x + (100 - CYROS_ALPHA) * (_plevel + _ptrend)) / 100 ))
        _trend=$(( (CYROS_BETA * (_level - _plevel) + (100 - CYROS_BETA) * _ptrend) / 100 ))
    fi
    cyros_write "$CYROS_RUN/predictor" "$_level $_trend"
    _f=$(( (_level + _h * _trend) / 100 ))
    [ "$_f" -lt 0 ] && _f=0
    [ "$_f" -gt 100 ] && _f=100
    echo "$_f"
}

# --- policy ---------------------------------------------------------------

# cyros_decide CLASS PREDICTED_CPU BATTERY_CAPACITY BATTERY_STATUS
# Print "<profile> <reason>".
cyros_decide() {
    _class=$1
    _pred=$2
    _cap=$3
    _status=$4

    _on_battery=0
    if [ "$_cap" != "none" ] && [ "$_status" = "Discharging" ]; then
        _on_battery=1
    fi

    if [ "$_on_battery" -eq 1 ] && [ "$_cap" -le 15 ]; then
        echo "powersave battery-critical"
    elif [ "$_class" = "gaming" ]; then
        if [ "$_on_battery" -eq 1 ] && [ "$_cap" -le 30 ]; then
            echo "balanced gaming-low-battery"
        else
            echo "performance gaming"
        fi
    elif [ "$_class" = "heavy" ] || [ "$_pred" -ge 70 ]; then
        echo "performance high-load"
    elif [ "$_class" = "idle" ] && [ "$_pred" -lt 10 ]; then
        echo "powersave idle"
    elif [ "$_on_battery" -eq 1 ] && [ "$_cap" -le 30 ] && [ "$_pred" -lt 40 ]; then
        echo "powersave battery-low"
    else
        echo "balanced default"
    fi
}
