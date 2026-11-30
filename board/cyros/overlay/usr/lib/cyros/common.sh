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
CYROS_SHARE="${CYROS_SHARE:-/usr/share/cyros}"   # read-only system files

CYROS_PROFILES="performance balanced powersave"

# --- configuration --------------------------------------------------------
# Defaults; /etc/cyros/cyros.conf overrides them.

TELEMETRY_INTERVAL=5
DECISION_INTERVAL=10
AUTOPROFILE_INTERVAL=5
AUTOPROFILE_STABLE=2
WATCHDOG_INTERVAL=15
HEAVY_CPU=70
INTERACTIVE_CPU=15
IDLE_FORECAST=10
LOW_MEM_KB=50000
BATTERY_CRITICAL=15
BATTERY_LOW=30
THERMAL_HOT=80
THERMAL_CRITICAL=90
POWERSAVE_FREQ_CAP=60
LEARN_MIN_SAMPLES=30
CHARGE_LIMIT=
UI_DIM_SECONDS=120
UI_SUSPEND_SECONDS=0
BACKLIGHT_PERFORMANCE=
BACKLIGHT_BALANCED=
BACKLIGHT_POWERSAVE=
TDP_PERFORMANCE=
TDP_BALANCED=
TDP_POWERSAVE=

# shellcheck disable=SC1091
[ -r "$CYROS_ETC/cyros.conf" ] && . "$CYROS_ETC/cyros.conf"

cyros_version() {
    cyros_read "$CYROS_SHARE/version" unknown
}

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

# Log an event to syslog (tag "cyros") and to /var/log/cyros/cyros.log.
cyros_log() {
    if [ "${CYROS_SYSLOG:-yes}" = yes ]; then
        logger -t cyros "$*" 2>/dev/null || true
    fi
    mkdir -p "$CYROS_LOG" 2>/dev/null
    cyros_rotate "$CYROS_LOG/cyros.log" 131072
    echo "$(cyros_timestamp) $*" >> "$CYROS_LOG/cyros.log" 2>/dev/null || true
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

# --- thermal --------------------------------------------------------------

# Print the hottest thermal zone in whole degrees C, or "none".
cyros_temp() {
    _max=""
    for _z in "$CYROS_SYS"/class/thermal/thermal_zone*; do
        [ -r "$_z/temp" ] || continue
        _t=$(cyros_read "$_z/temp" "")
        case "$_t" in ''|*[!0-9-]*) continue ;; esac
        _t=$(( _t / 1000 ))
        if [ -z "$_max" ] || [ "$_t" -gt "$_max" ]; then _max=$_t; fi
    done
    echo "${_max:-none}"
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

CYROS_DAEMONS="cyros-telemetryd cyros-decisiond cyros-autoprofiled cyros-keyd cyros-watchdogd"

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

# Print "<profile> <source>" for a game with its own profile, where source
# is "user" (/etc/cyros/game-profiles.conf) or "learned" (written by
# cyros-learn), or nothing. User entries win over learned ones.
cyros_game_profile() {
    [ -n "$1" ] && [ "$1" != "-" ] || return 1
    if [ -r "$CYROS_ETC/game-profiles.conf" ]; then
        _p=$(awk -F= -v g="$1" '
            /^[[:space:]]*(#|$)/ { next }
            { k = $1; v = $2
              gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
              gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
              gsub(/[[:space:]]+/, "_", k)
              if (k == g) { print v; exit } }' "$CYROS_ETC/game-profiles.conf")
        if cyros_is_profile "$_p"; then echo "$_p user"; return 0; fi
    fi
    if [ -r "$CYROS_LIB/learned-profiles" ]; then
        _p=$(awk -v g="$1" '$1 == g { print $2; exit }' "$CYROS_LIB/learned-profiles")
        if cyros_is_profile "$_p"; then echo "$_p learned"; return 0; fi
    fi
    return 1
}

# cyros_decide CLASS PREDICTED_CPU BATTERY_CAPACITY BATTERY_STATUS [TEMP_C] [GAME]
# Print "<profile> <reason>". Rules, first match wins:
#   battery critical        -> powersave
#   temperature critical    -> powersave
#   gaming                  -> the game's own profile, else performance;
#                              performance drops to balanced on low battery
#   heavy / high forecast   -> performance
#   idle and quiet forecast -> powersave
#   low battery, light load -> powersave
#   otherwise               -> balanced
# Then, when hot, performance is lowered to balanced.
cyros_decide() {
    _class=$1
    _pred=$2
    _cap=$3
    _status=$4
    _temp=${5:-none}
    _game=${6:--}

    _on_battery=0
    if [ "$_cap" != "none" ] && [ "$_status" = "Discharging" ]; then
        _on_battery=1
    fi
    _hot=0
    _critical=0
    if [ "$_temp" != "none" ]; then
        [ "$_temp" -ge "$THERMAL_HOT" ] && _hot=1
        [ "$_temp" -ge "$THERMAL_CRITICAL" ] && _critical=1
    fi

    if [ "$_on_battery" -eq 1 ] && [ "$_cap" -le "$BATTERY_CRITICAL" ]; then
        _r="powersave battery-critical"
    elif [ "$_critical" -eq 1 ]; then
        _r="powersave thermal-critical"
    elif [ "$_class" = "gaming" ]; then
        if _gp=$(cyros_game_profile "$_game"); then
            set -- $_gp
            _r="$1 game-$2"
        else
            _r="performance gaming"
        fi
        if [ "${_r%% *}" = performance ] && [ "$_on_battery" -eq 1 ] && [ "$_cap" -le "$BATTERY_LOW" ]; then
            _r="balanced gaming-low-battery"
        fi
    elif [ "$_class" = "heavy" ] || [ "$_pred" -ge "$HEAVY_CPU" ]; then
        _r="performance high-load"
    elif [ "$_class" = "idle" ] && [ "$_pred" -lt "$IDLE_FORECAST" ]; then
        _r="powersave idle"
    elif [ "$_on_battery" -eq 1 ] && [ "$_cap" -le "$BATTERY_LOW" ] && [ "$_pred" -lt 40 ]; then
        _r="powersave battery-low"
    else
        _r="balanced default"
    fi

    if [ "$_hot" -eq 1 ] && [ "${_r%% *}" = performance ]; then
        _r="balanced thermal-hot"
    fi
    echo "$_r"
}

# Reasons that bypass autoprofiled's hysteresis.
cyros_urgent_reason() {
    case "$1" in battery-critical|thermal-critical) return 0 ;; esac
    return 1
}

# --- disk layout and A/B slots ---------------------------------------------
# The CyrOS disk image has four partitions on one disk:
#   1 boot (GRUB config and environment)   2 system A   3 system B   4 data
# GRUB passes the slot it booted as cyros.slot=A|B on the kernel command line.

CYROS_DEV="${CYROS_DEV:-/dev}"

# Print the slot this system booted from (A or B), or "none".
cyros_booted_slot() {
    [ -r "$CYROS_PROC/cmdline" ] || { echo none; return; }
    _s=$(tr ' ' '\n' < "$CYROS_PROC/cmdline" 2>/dev/null | sed -n 's/^cyros\.slot=//p' | head -1)
    case "$_s" in A|B) echo "$_s" ;; *) echo none ;; esac
}

cyros_other_slot() {
    [ "$1" = A ] && echo B || echo A
}

# Partition number of a slot.
cyros_slot_part() {
    [ "$1" = A ] && echo 2 || echo 3
}

# Print the name of the disk holding the root filesystem (e.g. vda).
cyros_disk() {
    _mm=$(awk '$5 == "/" { print $3; exit }' "$CYROS_PROC/self/mountinfo" 2>/dev/null)
    [ -n "$_mm" ] && [ -e "$CYROS_SYS/dev/block/$_mm" ] || return 1
    _path=$(cd -P "$CYROS_SYS/dev/block/$_mm" 2>/dev/null && pwd) || return 1
    basename "$(dirname "$_path")"
}

# Print the device node of partition $1 on the root disk.
cyros_part_dev() {
    _disk=$(cyros_disk) || return 1
    for _p in "$CYROS_SYS/block/$_disk/$_disk"*; do
        [ "$(cyros_read "$_p/partition")" = "$1" ] || continue
        echo "$CYROS_DEV/$(basename "$_p")"
        return 0
    done
    return 1
}

# Size of partition $1 in bytes.
cyros_part_size() {
    _disk=$(cyros_disk) || return 1
    for _p in "$CYROS_SYS/block/$_disk/$_disk"*; do
        [ "$(cyros_read "$_p/partition")" = "$1" ] || continue
        echo $(( $(cyros_read "$_p/size" 0) * 512 ))
        return 0
    done
    return 1
}

# --- GRUB environment block -----------------------------------------------
# The boot partition holds /boot/grub/grubenv: exactly 1024 bytes, a
# header line, "key=value" lines and '#' padding. CYROS_BOOTENV points
# at the file directly (tests, or a boot partition mounted elsewhere).

cyros_bootenv_path() {
    if [ -n "${CYROS_BOOTENV:-}" ]; then
        echo "$CYROS_BOOTENV"
        return 0
    fi
    _mnt="$CYROS_RUN/bootpart"
    if ! mountpoint -q "$_mnt" 2>/dev/null; then
        _dev=$(cyros_part_dev 1) || return 1
        mkdir -p "$_mnt"
        mount -t ext2 "$_dev" "$_mnt" 2>/dev/null || mount "$_dev" "$_mnt" || return 1
    fi
    echo "$_mnt/boot/grub/grubenv"
}

cyros_bootenv_close() {
    [ -n "${CYROS_BOOTENV:-}" ] && return 0
    sync
    mountpoint -q "$CYROS_RUN/bootpart" 2>/dev/null && umount "$CYROS_RUN/bootpart"
    return 0
}

cyros_env_get() {
    _f=$(cyros_bootenv_path) || return 1
    sed -n "s/^$1=//p" "$_f" 2>/dev/null | head -1
}

# cyros_env_set key=value ... (an empty value removes the key)
cyros_env_set() {
    _f=$(cyros_bootenv_path) || return 1
    _new="$_f.new.$$"
    {
        echo "# GRUB Environment Block"
        # keep the keys we are not changing
        grep -v '^#' "$_f" 2>/dev/null | grep '=' | while IFS= read -r _line; do
            _k=${_line%%=*}
            _keep=1
            for _a in "$@"; do [ "${_a%%=*}" = "$_k" ] && _keep=0; done
            [ "$_keep" -eq 1 ] && echo "$_line"
        done
        for _a in "$@"; do
            [ -n "${_a#*=}" ] && echo "$_a"
        done
    } > "$_new"
    _size=$(wc -c < "$_new")
    if [ "$_size" -gt 1024 ]; then
        rm -f "$_new"
        return 1
    fi
    head -c $((1024 - _size)) /dev/zero | tr '\0' '#' >> "$_new"
    cat "$_new" > "$_f" && rm -f "$_new"
    sync
}
