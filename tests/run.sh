#!/bin/sh
#
# CyrOS test suite. Runs the overlay scripts on the host against fake
# /proc, /sys and /etc trees. Usage: sh tests/run.sh
# Set TEST_SHELL to run the scripts under a specific shell (e.g. "busybox sh").

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OVERLAY="$ROOT/board/cyros/overlay"
SH="${TEST_SHELL:-sh}"

export CYROS_LIBDIR="$OVERLAY/usr/lib/cyros"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Put the scripts on PATH, each wrapped so it runs under $SH.
mkdir -p "$WORK/bin"
for f in "$OVERLAY"/usr/bin/*; do
    printf '#!/bin/sh\nexec %s "%s" "$@"\n' "$SH" "$f" > "$WORK/bin/$(basename "$f")"
    chmod +x "$WORK/bin/$(basename "$f")"
done
PATH="$WORK/bin:$PATH"

PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; [ -n "$2" ] && echo "       $2"; }

expect_eq() {   # name expected actual
    if [ "$2" = "$3" ]; then ok "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}

expect_match() {   # name pattern actual
    case "$3" in
        *$2*) ok "$1" ;;
        *) fail "$1" "expected to contain '$2', got '$3'" ;;
    esac
}

# Fresh fake system in $WORK/sys-N, exported through the CYROS_* variables.
N=0
new_system() {
    N=$((N + 1))
    S="$WORK/sys-$N"
    mkdir -p "$S/proc" "$S/sys/class/power_supply" "$S/sys/devices/system/cpu/cpufreq" \
             "$S/etc" "$S/run" "$S/lib" "$S/log"
    export CYROS_PROC="$S/proc" CYROS_SYS="$S/sys" CYROS_ETC="$S/etc" \
           CYROS_RUN="$S/run" CYROS_LIB="$S/lib" CYROS_LOG="$S/log"
    cp "$OVERLAY/etc/cyros/games.conf" "$S/etc/"
    echo balanced > "$S/etc/default_profile"
    echo auto > "$S/etc/mode"
    set_mem 4000000 2000000
    set_cpu 100 0 100 800
    echo "0.10 0.20 0.30 1/80 1234" > "$S/proc/loadavg"
    echo "1234.56 2000.00" > "$S/proc/uptime"
    echo "model name	: Test CPU" > "$S/proc/cpuinfo"
}

set_mem() {   # total_kb available_kb
    printf 'MemTotal:       %s kB\nMemFree:        1000 kB\nMemAvailable:   %s kB\n' \
        "$1" "$2" > "$CYROS_PROC/meminfo"
}

set_cpu() {   # user nice system idle (jiffies)
    echo "cpu  $1 $2 $3 $4 0 0 0 0 0 0" > "$CYROS_PROC/stat"
}

add_process() {   # pid comm
    mkdir -p "$CYROS_PROC/$1"
    echo "$2" > "$CYROS_PROC/$1/comm"
}

add_battery() {   # name capacity status
    B="$CYROS_SYS/class/power_supply/$1"
    mkdir -p "$B"
    echo Battery > "$B/type"
    echo 1 > "$B/present"
    echo "$2" > "$B/capacity"
    echo "$3" > "$B/status"
}

add_policy() {   # name available-governors
    P="$CYROS_SYS/devices/system/cpu/cpufreq/$1"
    mkdir -p "$P"
    echo "$2" > "$P/scaling_available_governors"
    echo schedutil > "$P/scaling_governor"
    echo 400000 > "$P/cpuinfo_min_freq"
    echo 3000000 > "$P/cpuinfo_max_freq"
    echo 3000000 > "$P/scaling_max_freq"
}

lib() {   # run a common.sh function in a subshell
    $SH -c '. "$CYROS_LIBDIR/common.sh"; "$@"' lib "$@"
}

echo "== common.sh"
new_system
expect_eq "mem available" 2000000 "$(lib cyros_mem_available_kb)"
expect_eq "mem total" 4000000 "$(lib cyros_mem_total_kb)"
expect_eq "first cpu sample is 0" 0 "$(lib cyros_cpu_percent)"
set_cpu 400 0 100 1300   # +300 busy, +800 total
expect_eq "cpu percent from delta" 38 "$(lib cyros_cpu_percent)"
expect_eq "no battery" "none AC" "$(lib cyros_battery)"
add_battery BAT0 42 "Not charging"
expect_eq "battery status with space" "42 Not_charging" "$(lib cyros_battery)"
mkdir -p "$CYROS_SYS/class/power_supply/AC"; echo Mains > "$CYROS_SYS/class/power_supply/AC/type"
expect_eq "mains supply ignored" "42 Not_charging" "$(lib cyros_battery)"
echo garbage > "$CYROS_ETC/default_profile"
expect_eq "invalid stored profile falls back" balanced "$(lib cyros_profile)"
printf 'x%.0s' $(seq 1 200) > "$CYROS_LOG/big.log"
lib cyros_rotate "$CYROS_LOG/big.log" 100
[ -f "$CYROS_LOG/big.log.1" ] && [ ! -f "$CYROS_LOG/big.log" ] && ok "log rotation" || fail "log rotation"

echo "== prediction"
new_system
expect_eq "first forecast equals sample" 20 "$(lib cyros_predict 20)"
lib cyros_predict 40 >/dev/null
lib cyros_predict 60 >/dev/null
F=$(lib cyros_predict 80)
[ "$F" -gt 80 ] && ok "rising load forecasts above last sample ($F)" || fail "rising forecast" "got $F"
new_system
for x in 90 70 50 30; do F=$(lib cyros_predict $x); done
[ "$F" -lt 30 ] && ok "falling load forecasts below last sample ($F)" || fail "falling forecast" "got $F"
new_system
for x in 0 0 0 0; do F=$(lib cyros_predict $x); done
expect_eq "forecast clamps at 0" 0 "$F"

echo "== policy"
expect_eq "gaming on mains"        "performance gaming"          "$(lib cyros_decide gaming 50 none AC)"
expect_eq "gaming low battery"     "balanced gaming-low-battery" "$(lib cyros_decide gaming 50 25 Discharging)"
expect_eq "gaming while charging"  "performance gaming"          "$(lib cyros_decide gaming 50 25 Charging)"
expect_eq "critical battery wins"  "powersave battery-critical"  "$(lib cyros_decide gaming 90 10 Discharging)"
expect_eq "heavy workload"         "performance high-load"       "$(lib cyros_decide heavy 50 none AC)"
expect_eq "forecast high"          "performance high-load"       "$(lib cyros_decide interactive 75 80 Discharging)"
expect_eq "idle"                   "powersave idle"              "$(lib cyros_decide idle 5 none AC)"
expect_eq "low battery light load" "powersave battery-low"       "$(lib cyros_decide interactive 20 25 Discharging)"
expect_eq "default"                "balanced default"            "$(lib cyros_decide interactive 30 80 Discharging)"

echo "== cyros-classify"
new_system
add_process 1 init
add_process 200 sh
expect_eq "idle" "idle -" "$(cyros-classify 3)"
expect_eq "interactive" "interactive -" "$(cyros-classify 30)"
expect_eq "heavy cpu" "heavy -" "$(cyros-classify 85)"
set_mem 4000000 30000
expect_eq "heavy low memory" "heavy -" "$(cyros-classify 5)"
set_mem 4000000 2000000
add_process 300 retroarch
expect_eq "known game" "gaming retroarch" "$(cyros-classify 5)"
rm -rf "$CYROS_PROC/300"
add_process 301 Witcher3.exe
touch "$WORK/decoy.exe"   # glob must not expand against cwd
expect_eq "wine game by glob" "gaming Witcher3.exe" "$(cd "$WORK" && cyros-classify 5)"
rm -rf "$CYROS_PROC/301"
OUT=$(cyros-classify)
expect_match "measures cpu itself" " -" "$OUT"

echo "== cyros-applyprofile"
new_system
OUT=$(cyros-applyprofile performance)
expect_match "no cpufreq is not an error" "no CPU frequency scaling" "$OUT"
expect_eq "applied recorded" "performance (no cpufreq)" "$(cat "$CYROS_RUN/applied")"
add_policy policy0 "performance powersave schedutil"
add_policy policy1 "performance conservative ondemand"
cyros-applyprofile powersave >/dev/null
P0="$CYROS_SYS/devices/system/cpu/cpufreq/policy0"
P1="$CYROS_SYS/devices/system/cpu/cpufreq/policy1"
expect_eq "powersave governor" powersave "$(cat "$P0/scaling_governor")"
expect_eq "powersave caps clocks" 1800000 "$(cat "$P0/scaling_max_freq")"
cyros-applyprofile balanced >/dev/null
expect_eq "balanced picks schedutil" schedutil "$(cat "$P0/scaling_governor")"
expect_eq "balanced falls back to ondemand" ondemand "$(cat "$P1/scaling_governor")"
expect_eq "balanced restores clocks" 3000000 "$(cat "$P0/scaling_max_freq")"
echo balance_power > "$P0/energy_performance_preference"
cyros-applyprofile performance >/dev/null
expect_eq "performance governor" performance "$(cat "$P1/scaling_governor")"
expect_eq "EPP hint set" performance "$(cat "$P0/energy_performance_preference")"
echo powersave > "$CYROS_ETC/default_profile"
cyros-applyprofile >/dev/null
expect_eq "no arg applies stored profile" powersave "$(cat "$P0/scaling_governor")"
expect_eq "powersave falls back to conservative" conservative "$(cat "$P1/scaling_governor")"
cyros-applyprofile turbo >/dev/null 2>&1 && fail "rejects unknown profile" || ok "rejects unknown profile"

echo "== cyros-profile"
new_system
add_policy policy0 "performance powersave schedutil"
cyros-profile performance >/dev/null
expect_eq "manual set stores profile" performance "$(cat "$CYROS_ETC/default_profile")"
expect_eq "manual set enters manual mode" manual "$(cat "$CYROS_ETC/mode")"
expect_eq "manual set applies governor" performance "$(cat "$CYROS_SYS/devices/system/cpu/cpufreq/policy0/scaling_governor")"
expect_match "show mode" "Mode: manual" "$(cyros-profile)"
cyros-profile auto >/dev/null
expect_eq "auto mode" auto "$(cat "$CYROS_ETC/mode")"
cyros-profile bogus >/dev/null && fail "rejects bogus" || ok "rejects bogus"

echo "== cyros-decisiond"
new_system
add_process 1 init
add_battery BAT0 80 Discharging
OUT=$(cyros-decisiond --once)
expect_match "idle system recommends powersave" "powersave (idle)" "$OUT"
expect_eq "recommendation file" powersave "$(cat "$CYROS_RUN/recommendation")"
expect_eq "class file" "idle -" "$(cat "$CYROS_RUN/class")"
add_process 400 supertuxkart
set_cpu 700 0 100 1000   # +600 busy of +800
OUT=$(cyros-decisiond --once)
expect_match "game recommends performance" "performance (gaming)" "$OUT"
expect_eq "cpu measured" 75 "$(cat "$CYROS_RUN/cpu")"
LINES=$(wc -l < "$CYROS_LOG/decisions.csv")
expect_eq "history has header + 2 rows" 3 "$LINES"
expect_match "history row" ",gaming,supertuxkart,performance,gaming" "$(tail -1 "$CYROS_LOG/decisions.csv")"

echo "== cyros-autoprofiled"
new_system
add_policy policy0 "performance powersave schedutil"
echo performance > "$CYROS_RUN/recommendation"
echo gaming > "$CYROS_RUN/reason"
cyros-autoprofiled --once
expect_eq "first sighting is held" balanced "$(cat "$CYROS_ETC/default_profile")"
cyros-autoprofiled --once
expect_eq "stable recommendation applied" performance "$(cat "$CYROS_ETC/default_profile")"
expect_eq "governor follows" performance "$(cat "$CYROS_SYS/devices/system/cpu/cpufreq/policy0/scaling_governor")"
expect_match "switch logged" "balanced -> performance (gaming)" "$(cat "$CYROS_LOG/profile.log")"
echo balanced > "$CYROS_RUN/recommendation"
cyros-autoprofiled --once
echo performance > "$CYROS_RUN/recommendation"
cyros-autoprofiled --once
echo balanced > "$CYROS_RUN/recommendation"
cyros-autoprofiled --once
expect_eq "flapping recommendation ignored" performance "$(cat "$CYROS_ETC/default_profile")"
echo powersave > "$CYROS_RUN/recommendation"
echo battery-critical > "$CYROS_RUN/reason"
cyros-autoprofiled --once
expect_eq "critical battery applied at once" powersave "$(cat "$CYROS_ETC/default_profile")"
echo manual > "$CYROS_ETC/mode"
echo performance > "$CYROS_RUN/recommendation"
echo gaming > "$CYROS_RUN/reason"
cyros-autoprofiled --once; cyros-autoprofiled --once
expect_eq "manual mode respected" powersave "$(cat "$CYROS_ETC/default_profile")"

echo "== reporting tools"
new_system
add_battery BAT0 55 Discharging
echo 15000000 > "$CYROS_SYS/class/power_supply/BAT0/power_now"
echo 30000000 > "$CYROS_SYS/class/power_supply/BAT0/energy_now"
OUT=$(cyros-battery)
expect_match "battery charge" "Charge   : 55%" "$OUT"
expect_match "battery remaining" "Remaining: 2h 0m" "$OUT"
expect_match "health memory" "Memory Usage: 50%" "$(cyros-health)"
expect_match "status services" "cyros-decisiond: stopped" "$(cyros-status)"
expect_match "status battery" "Battery        : 55 Discharging" "$(cyros-status)"
expect_match "scores empty" "No benchmarks yet" "$(cyros-scores)"
OUT=$(CYROS_BENCH_LOOPS=1000 CYROS_BENCH_IO_KB=16 cyros-benchmark)
expect_match "benchmark score" "CyrOS Score" "$OUT"
expect_match "benchmark history" "CyrOS Score" "$(cyros-scores)"
cyros-telemetryd --once
expect_match "telemetry snapshot" "Battery: 55 Discharging" "$(cat "$CYROS_LOG/telemetry.log")"
expect_match "menu exits" "===== CyrOS =====" "$(echo 0 | cyros-menu)"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
