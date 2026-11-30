#!/bin/sh
#
# CyrOS test suite. Runs the overlay scripts on the host against fake
# /proc, /sys and /etc trees. Usage: sh tests/run.sh
# Set TEST_SHELL to run the scripts under a specific shell (e.g. "busybox sh").

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OVERLAY="$ROOT/board/cyros/overlay"
SH="${TEST_SHELL:-sh}"

export CYROS_LIBDIR="$OVERLAY/usr/lib/cyros"
export CYROS_SYSLOG=no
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
    export CYROS_SHARE="$S/share" CYROS_PROC="$S/proc" CYROS_SYS="$S/sys" CYROS_ETC="$S/etc" \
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
expect_eq "applied recorded" "performance (no tunable hardware)" "$(cat "$CYROS_RUN/applied")"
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

echo "== configuration"
new_system
echo "HEAVY_CPU=50" > "$CYROS_ETC/cyros.conf"
expect_eq "config overrides threshold" "heavy -" "$(cyros-classify 55)"
expect_eq "shipped config parses" "" "$($SH -c ". '$OVERLAY/etc/cyros/cyros.conf'" 2>&1)"
cp "$OVERLAY/etc/cyros/cyros.conf" "$CYROS_ETC/cyros.conf"
expect_eq "shipped config keeps defaults" "interactive -" "$(cyros-classify 55)"

echo "== thermal"
new_system
expect_eq "no sensors" none "$(lib cyros_temp)"
add_zone() {   # name type millidegrees
    mkdir -p "$CYROS_SYS/class/thermal/$1"
    echo "$2" > "$CYROS_SYS/class/thermal/$1/type"
    echo "$3" > "$CYROS_SYS/class/thermal/$1/temp"
}
add_zone thermal_zone0 acpitz 45000
add_zone thermal_zone1 x86_pkg_temp 83500
expect_eq "hottest zone" 83 "$(lib cyros_temp)"
expect_match "thermal tool" "x86_pkg_temp" "$(cyros-thermal)"
expect_eq "hot lowers performance"    "balanced thermal-hot"        "$(lib cyros_decide gaming 50 none AC 85 -)"
expect_eq "hot leaves balanced alone" "balanced default"            "$(lib cyros_decide interactive 30 none AC 85 -)"
expect_eq "critical forces powersave" "powersave thermal-critical"  "$(lib cyros_decide gaming 50 none AC 95 -)"
expect_eq "battery critical first"    "powersave battery-critical"  "$(lib cyros_decide gaming 50 5 Discharging 95 -)"
expect_eq "cool is unaffected"        "performance gaming"          "$(lib cyros_decide gaming 50 none AC 60 -)"
add_battery BAT0 80 Discharging
add_zone thermal_zone1 x86_pkg_temp 95000
echo powersave > "$CYROS_RUN/recommendation"
echo thermal-critical > "$CYROS_RUN/reason"
cyros-autoprofiled --once
expect_eq "thermal critical applied at once" powersave "$(cat "$CYROS_ETC/default_profile")"
expect_match "decisiond records temp" "thermal-critical" "$(cyros-decisiond --once)"
expect_eq "temp file" 95 "$(cat "$CYROS_RUN/temp")"

echo "== GPU, TDP and backlight"
new_system
mkdir -p "$CYROS_SYS/class/drm/card0/device" "$CYROS_SYS/class/drm/card0-eDP-1" "$CYROS_SYS/class/drm/card1"
echo auto > "$CYROS_SYS/class/drm/card0/device/power_dpm_force_performance_level"
echo 1450 > "$CYROS_SYS/class/drm/card1/gt_RP0_freq_mhz"
echo 350 > "$CYROS_SYS/class/drm/card1/gt_RPn_freq_mhz"
echo 1450 > "$CYROS_SYS/class/drm/card1/gt_max_freq_mhz"
RAPL="$CYROS_SYS/class/powercap/intel-rapl:0"
mkdir -p "$RAPL" "$CYROS_SYS/class/powercap/intel-rapl:0:0"
echo 15000000 > "$RAPL/constraint_0_power_limit_uw"
echo 15000000 > "$CYROS_SYS/class/powercap/intel-rapl:0:0/constraint_0_power_limit_uw"
mkdir -p "$CYROS_SYS/class/backlight/amdgpu_bl0"
echo 255 > "$CYROS_SYS/class/backlight/amdgpu_bl0/max_brightness"
echo 255 > "$CYROS_SYS/class/backlight/amdgpu_bl0/brightness"
OUT=$(cyros-applyprofile powersave)
expect_eq "amdgpu low" low "$(cat "$CYROS_SYS/class/drm/card0/device/power_dpm_force_performance_level")"
expect_eq "i915 clock capped" 1010 "$(cat "$CYROS_SYS/class/drm/card1/gt_max_freq_mhz")"
expect_eq "TDP untouched when unset" 15000000 "$(cat "$RAPL/constraint_0_power_limit_uw")"
expect_eq "backlight untouched when unset" 255 "$(cat "$CYROS_SYS/class/backlight/amdgpu_bl0/brightness")"
expect_match "summary lists gpu" "gpu card0=low" "$OUT"
printf 'TDP_POWERSAVE=6\nBACKLIGHT_POWERSAVE=50\n' > "$CYROS_ETC/cyros.conf"
cyros-applyprofile powersave >/dev/null
expect_eq "TDP set" 6000000 "$(cat "$RAPL/constraint_0_power_limit_uw")"
expect_eq "RAPL subzone untouched" 15000000 "$(cat "$CYROS_SYS/class/powercap/intel-rapl:0:0/constraint_0_power_limit_uw")"
expect_eq "backlight dimmed" 127 "$(cat "$CYROS_SYS/class/backlight/amdgpu_bl0/brightness")"
cyros-applyprofile performance >/dev/null
expect_eq "amdgpu high" high "$(cat "$CYROS_SYS/class/drm/card0/device/power_dpm_force_performance_level")"
expect_eq "i915 clock restored" 1450 "$(cat "$CYROS_SYS/class/drm/card1/gt_max_freq_mhz")"
expect_eq "brightness tool reads" "Brightness: 50%" "$(cyros-brightness)"
cyros-brightness up >/dev/null
expect_eq "brightness up" 153 "$(cat "$CYROS_SYS/class/backlight/amdgpu_bl0/brightness")"
cyros-brightness 0 >/dev/null
expect_eq "brightness floor" 12 "$(cat "$CYROS_SYS/class/backlight/amdgpu_bl0/brightness")"

echo "== per-game profiles and learning"
new_system
printf '# comment\nretroarch = balanced\nChrono Trigger = powersave\n' > "$CYROS_ETC/game-profiles.conf"
expect_eq "user game profile" "balanced game-user" "$(lib cyros_decide gaming 50 none AC none retroarch)"
expect_eq "names with spaces" "powersave game-user" "$(lib cyros_decide gaming 50 none AC none Chrono_Trigger)"
expect_eq "unknown game" "performance gaming" "$(lib cyros_decide gaming 50 none AC none other)"
H="$CYROS_LOG/decisions.csv"
echo "time,cpu,predicted,load,mem_avail_kb,battery,battery_status,temp_c,class,game,recommendation,reason" > "$H"
i=0
while [ $i -lt 40 ]; do
    echo "$i,$((10 + i % 5)),12,0.5,100000,none,AC,50,gaming,snes9x,performance,gaming" >> "$H"
    echo "$i,$((80 + i % 10)),85,2.0,100000,none,AC,60,gaming,gzdoom,performance,gaming" >> "$H"
    echo "$i,40,40,1.0,100000,none,AC,50,gaming,dolphin-emu,performance,gaming" >> "$H"
    [ $i -lt 10 ] && echo "$i,5,5,0.1,100000,none,AC,50,gaming,rare,performance,gaming" >> "$H"
    i=$((i + 1))
done
cyros-learn >/dev/null
L="$CYROS_LIB/learned-profiles"
expect_eq "light game learns powersave" powersave "$(awk '$1=="snes9x"{print $2}' "$L")"
expect_eq "heavy game learns performance" performance "$(awk '$1=="gzdoom"{print $2}' "$L")"
expect_eq "moderate game learns balanced" balanced "$(awk '$1=="dolphin-emu"{print $2}' "$L")"
expect_eq "too few samples not learned" "" "$(awk '$1=="rare"{print $2}' "$L")"
expect_eq "learned profile used" "powersave game-learned" "$(lib cyros_decide gaming 20 none AC none snes9x)"
echo "snes9x = performance" >> "$CYROS_ETC/game-profiles.conf"
expect_eq "user beats learned" "performance game-user" "$(lib cyros_decide gaming 20 none AC none snes9x)"
expect_eq "learned performance still limited on low battery" "balanced gaming-low-battery" "$(lib cyros_decide gaming 80 20 Discharging none gzdoom)"
echo "time,cpu,predicted,load,mem_avail_kb,battery,battery_status,temp_c,class,game,recommendation,reason" > "$H"
cyros-learn >/dev/null
expect_eq "learning keeps games missing from new history" 3 "$(wc -l < "$L")"
expect_match "learn --show" "dolphin-emu" "$(cyros-learn --show)"

echo "== launcher"
new_system
add_policy policy0 "performance powersave schedutil"
cat > "$CYROS_ETC/library.conf" <<'LIB'
# test library
Quick Game | sleep 1
Failing Game | exit 3
Check Game | cyros-classify 5 > "$CYROS_RUN/seen"
LIB
expect_match "library lists" " 1. Quick Game" "$(cyros-games)"
expect_match "never played" "never played" "$(cyros-games)"
OUT=$(cyros-launch 1)
expect_match "launch by number" "Quick Game exited" "$OUT"
expect_eq "auto mode switched to gaming profile" performance "$(cat "$CYROS_ETC/default_profile")"
expect_eq "launch marker cleaned" "no" "$([ -f "$CYROS_RUN/launched" ] && echo yes || echo no)"
expect_match "playtime recorded" "1 sessions" "$(cyros-games)"
cyros-launch "quick game" >/dev/null
expect_match "launch by name, sessions add up" "2 sessions" "$(cyros-games)"
cyros-launch "Failing Game" >/dev/null
expect_eq "exit status passed through" 3 "$?"
cyros-launch 3 >/dev/null
expect_eq "classifier sees launched game" "gaming Check_Game" "$(cat "$CYROS_RUN/seen")"
cyros-launch nope >/dev/null 2>&1 && fail "unknown game rejected" || ok "unknown game rejected"
expect_match "launch events logged" "launch Quick Game" "$(cat "$CYROS_LOG/cyros.log")"

echo "== watchdog"
new_system
mkdir -p "$WORK/stub"
printf '#!/bin/sh\necho "$@" >> "%s"\nexit 0\n' "$WORK/ssd.log" > "$WORK/stub/start-stop-daemon"
chmod +x "$WORK/stub/start-stop-daemon"
echo 999999 > "$CYROS_RUN/cyros-decisiond.pid"
sh -c 'exit 0' & echo $! > "$CYROS_RUN/cyros-telemetryd.pid"; wait
sleep 60 & echo $! > "$CYROS_RUN/cyros-autoprofiled.pid"; LIVE=$!
CYROS_SSD="$WORK/stub/start-stop-daemon" cyros-watchdogd --once
expect_eq "restarts dead services only" 2 "$(wc -l < "$WORK/ssd.log")"
expect_match "restart logged" "restarted cyros-decisiond" "$(cat "$CYROS_LOG/cyros.log")"
for i in 1 2 3 4 5; do CYROS_SSD="$WORK/stub/start-stop-daemon" cyros-watchdogd --once; done
[ -f "$CYROS_RUN/cyros-decisiond.disabled" ] && ok "gives up after repeated crashes" || fail "gives up after repeated crashes"
expect_match "status shows failed" "cyros-decisiond: failed" "$(cyros-status)"
expect_match "status shows running" "cyros-autoprofiled: running" "$(cyros-status)"
kill $LIVE 2>/dev/null

echo "== input, power, wifi"
new_system
mkdir -p "$CYROS_PROC/bus/input"
cat > "$CYROS_PROC/bus/input/devices" <<'DEV'
I: Bus=0019 Vendor=0000 Product=0001 Version=0000
N: Name="Power Button"
H: Handlers=kbd event0 
B: EV=3
B: KEY=8000 10000000000000 0

I: Bus=0011 Vendor=0001 Product=0001 Version=ab41
N: Name="AT Translated Set 2 keyboard"
H: Handlers=kbd event1 
B: EV=120013
B: KEY=402000007 ff803078f800d001 feffffdfffcfffff fffffffffffffffe
B: LED=7

I: Bus=0011 Vendor=0002 Product=0006 Version=0000
N: Name="ImExPS/2 Generic Explorer Mouse"
H: Handlers=event2 
B: EV=7
B: KEY=1f0000 0 0 0 0
B: REL=143

I: Bus=0003 Vendor=045e Product=028e Version=0110
N: Name="Microsoft X-Box 360 pad"
H: Handlers=event5 js0 
B: ABS=3003f

I: Bus=0003 Vendor=054c Product=0ce6 Version=8111
N: Name="Sony Interactive Entertainment DualSense Wireless Controller"
H: Handlers=event6 
B: ABS=3003f
DEV
OUT=$(cyros-input)
expect_match "controller found" "controller  Microsoft X-Box 360 pad" "$OUT"
expect_match "controller devices" "/dev/input/event5 /dev/input/js0" "$OUT"
expect_match "keyboard found" "keyboard    AT Translated Set 2 keyboard" "$OUT"
expect_match "mouse found" "mouse       ImExPS/2 Generic Explorer Mouse" "$OUT"
expect_match "power button" "button      Power Button" "$OUT"
expect_match "controller by name without joydev" "controller  Sony Interactive" "$OUT"
expect_match "controller count" "2 controller(s) connected" "$OUT"
mkdir -p "$CYROS_SYS/power"; echo "freeze" > "$CYROS_SYS/power/state"
cyros-power suspend >/dev/null && fail "suspend refused without mem" || ok "suspend refused without mem"
expect_match "power status" "Sleep states: freeze" "$(cyros-power status)"
expect_match "no wifi" "No Wi-Fi interface" "$(cyros-wifi status)"
mkdir -p "$CYROS_SYS/class/net/wlan0/wireless"
export CYROS_WPA_CONF="$S/wpa.conf"
printf 'ctrl_interface=/var/run/wpa_supplicant\nnetwork={\n\tssid="Home"\n\tpsk=abc\n}\nnetwork={\n\tssid="Cafe"\n\tkey_mgmt=NONE\n}\n' > "$CYROS_WPA_CONF"
cyros-wifi forget Home >/dev/null
expect_eq "forget removes network" 0 "$(grep -c 'Home' "$CYROS_WPA_CONF")"
expect_eq "forget keeps others" 1 "$(grep -c 'Cafe' "$CYROS_WPA_CONF")"
expect_eq "forget keeps header" 1 "$(grep -c ctrl_interface "$CYROS_WPA_CONF")"

echo "== battery charge limit"
new_system
add_battery BAT0 70 Charging
B="$CYROS_SYS/class/power_supply/BAT0"
expect_match "unsupported limit" "does not support" "$(cyros-battery --limit 80)"
echo 100 > "$B/charge_control_end_threshold"
echo 0 > "$B/charge_control_start_threshold"
cyros-battery --limit 80 >/dev/null
expect_eq "limit set" 80 "$(cat "$B/charge_control_end_threshold")"
expect_eq "resume threshold set" 75 "$(cat "$B/charge_control_start_threshold")"
expect_match "limit shown" "charging stops at 80%" "$(cyros-battery)"
cyros-battery --limit 30 >/dev/null && fail "rejects too-low limit" || ok "rejects too-low limit"
echo "CHARGE_LIMIT=85" > "$CYROS_ETC/cyros.conf"
cyros-battery --limit >/dev/null
expect_eq "limit from config" 85 "$(cat "$B/charge_control_end_threshold")"
cyros-battery --limit off >/dev/null
expect_eq "limit off" 100 "$(cat "$B/charge_control_end_threshold")"
echo 40000000 > "$B/energy_full"; echo 50000000 > "$B/energy_full_design"; echo 212 > "$B/cycle_count"
expect_match "battery health" "Health   : 80% of design capacity" "$(cyros-battery)"
expect_match "cycle count" "Cycles   : 212" "$(cyros-battery)"

echo "== post-build"
TD="$WORK/target"
mkdir -p "$TD/etc"
printf '::sysinit:/bin/mount -a\nconsole::respawn:/sbin/getty -L  console 0 vt100 # GENERIC_SERIAL\ntty1::respawn:/sbin/getty -L  tty1 0 vt100 # QEMU graphical window\n' > "$TD/etc/inittab"
export CYROS_KEYS_DIR="$WORK/buildkeys"
TARGET_DIR="$TD" sh "$ROOT/board/cyros/post-build.sh" >/dev/null
expect_eq "one tty1 entry" 1 "$(grep -c '^tty1::' "$TD/etc/inittab")"
expect_match "tty1 autologin" "getty -L -n -l /usr/lib/cyros/autologin 0 tty1" "$(cat "$TD/etc/inittab")"
TARGET_DIR="$TD" sh "$ROOT/board/cyros/post-build.sh" >/dev/null
expect_eq "post-build is idempotent" 1 "$(grep -c '^tty1::' "$TD/etc/inittab")"
[ -f "$CYROS_KEYS_DIR/update.pem" ] && ok "signing key created on first build" || fail "signing key created on first build"
expect_eq "public key in image" "$(cat "$CYROS_KEYS_DIR/update.pub")" "$(cat "$TD/usr/share/cyros/update.pub" 2>/dev/null)"
[ -d "$TD/data" ] && ok "data mount point" || fail "data mount point"
unset CYROS_KEYS_DIR

echo "== cyros-ui"
UI="$ROOT/src/ui/cyros-ui"
if [ -x "$UI" ]; then
    new_system
    printf '# lib\nSuper Tux | supertuxkart\nDoom | gzdoom\n' > "$CYROS_ETC/library.conf"
    printf 'Doom\t3700\t3\t2026-11-29\n' > "$CYROS_LIB/playtime"
    mkdir -p "$S/share"; echo 0.9.9 > "$S/share/version"
    echo "57 Discharging" > "$CYROS_RUN/battery"
    P="$WORK/ui.ppm"
    "$UI" --render "$P" --size 640x480 >/dev/null
    expect_eq "renders a PPM" "P6" "$(head -c 2 "$P")"
    expect_eq "PPM size" $((640 * 480 * 3 + 15)) "$(wc -c < "$P")"
    TOP=$(od -An -tx1 -j $((15 + (2 * 640 + 2) * 3)) -N3 "$P" | tr -d ' ')
    expect_eq "top bar colour" 1a2029 "$TOP"
    expect_eq "launch on A" "run: cyros-launch Super Tux" "$("$UI" --render "$P" --keys ok)"
    expect_eq "move then launch" "run: cyros-launch Doom" "$("$UI" --render "$P" --keys down,ok)"
    expect_eq "selection wraps" "run: cyros-launch Super Tux" "$("$UI" --render "$P" --keys up,up,ok)"
    expect_eq "settings profile right" "run: cyros-profile performance" "$("$UI" --render "$P" --keys settings,right)"
    expect_eq "settings profile left wraps" "run: cyros-profile powersave" "$("$UI" --render "$P" --keys settings,left)"
    expect_eq "brightness up" "run: cyros-brightness up" "$("$UI" --render "$P" --keys settings,down,right)"
    expect_eq "suspend" "run: cyros-power suspend" "$("$UI" --render "$P" --tab 3 --keys ok)"
    expect_eq "reboot needs confirm" "" "$("$UI" --render "$P" --tab 3 --keys down,ok)"
    expect_eq "reboot confirmed" "run: cyros-power reboot" "$("$UI" --render "$P" --tab 3 --keys down,ok,ok)"
    expect_eq "confirm resets on move" "" "$("$UI" --render "$P" --tab 3 --keys down,ok,down,up,ok)"
    expect_eq "exit to shell" "exit" "$("$UI" --render "$P" --tab 3 --keys up,ok)"
    expect_eq "tabs cycle" "run: cyros-power suspend" "$("$UI" --render "$P" --keys next,next,next,ok)"
    expect_eq "back goes home" "run: cyros-launch Super Tux" "$("$UI" --render "$P" --tab 2 --keys back,ok)"
    "$UI" --render "$P" --size 1280x800 >/dev/null
    expect_eq "renders large screens" $((1280 * 800 * 3 + 16)) "$(wc -c < "$P")"
    rm -f "$CYROS_ETC/library.conf"
    "$UI" --render "$P" >/dev/null && ok "renders empty library" || fail "renders empty library"
    "$UI" --render "$P" --keys bogus >/dev/null 2>&1 && fail "rejects unknown key" || ok "rejects unknown key"
    CYROS_FB=/nonexistent "$UI" >/dev/null 2>&1
    expect_eq "no framebuffer exits 2" 2 "$?"
else
    fail "cyros-ui built" "run make -C src/ui first"
fi

echo "== cyros-update"
new_system
R="$WORK/root"
mkdir -p "$R/etc/cyros" "$R/usr/bin"
mkdir -p "$R/usr/share/cyros"; echo 0.1.0 > "$R/usr/share/cyros/version"
echo "OLD" > "$R/usr/bin/cyros-status"
echo "HEAVY_CPU=55" > "$R/etc/cyros/cyros.conf"
echo "My Game | mygame" > "$R/etc/cyros/library.conf"
printf '#!/bin/sh\necho "$1" >> "%s"\n' "$WORK/init.log" > "$WORK/init"
chmod +x "$WORK/init"
export CYROS_ROOT="$R" CYROS_INIT="$WORK/init"
export CYROS_UI_DIR=/nonexistent CYROS_SIGNING_KEY=/nonexistent
BOUT=$(sh "$ROOT/scripts/make-bundle.sh" "$WORK/out")
BUNDLE=$(echo "$BOUT" | head -1)
BHASH=$(echo "$BOUT" | sed -n 's/^sha256: //p')
NEWV=$(cat "$OVERLAY/usr/share/cyros/version")
[ -f "$BUNDLE" ] && ok "bundle built" || fail "bundle built"
expect_eq "bundle has no user config" "" "$(tar xf "$BUNDLE" -O payload.tar.gz | gunzip -c | tar tf - | grep -E 'cyros.conf|library.conf|default_profile' )"
expect_match "status before" "Version   : 0.1.0" "$(cyros-update status)"
expect_match "install" "CyrOS $NEWV installed" "$(cyros-update install "$BUNDLE" --sha256 "$BHASH")"
expect_eq "version updated" "$NEWV" "$(cat "$R/usr/share/cyros/version")"
expect_eq "files replaced" "$(cat "$OVERLAY/usr/bin/cyros-status")" "$(cat "$R/usr/bin/cyros-status")"
[ -x "$R/usr/bin/cyros-learn" ] && ok "new files added, modes kept" || fail "new files added, modes kept"
expect_eq "user config kept" "HEAVY_CPU=55" "$(cat "$R/etc/cyros/cyros.conf")"
expect_eq "library kept" "My Game | mygame" "$(cat "$R/etc/cyros/library.conf")"
expect_eq "services stopped and started" "stop start" "$(tr '\n' ' ' < "$WORK/init.log" | sed 's/ $//')"
expect_match "status after" "Rollback  : available (to 0.1.0)" "$(cyros-update status)"
expect_match "same version skipped" "already installed" "$(cyros-update install "$BUNDLE")"
expect_match "rollback" "CyrOS 0.1.0 restored" "$(cyros-update rollback)"
expect_eq "version restored" 0.1.0 "$(cat "$R/usr/share/cyros/version")"
expect_eq "old file restored" OLD "$(cat "$R/usr/bin/cyros-status")"
[ ! -e "$R/usr/bin/cyros-learn" ] && ok "added files removed" || fail "added files removed"
cyros-update rollback >/dev/null 2>&1 && fail "second rollback refused" || ok "second rollback refused"
OUT=$(cyros-update install "$BUNDLE" --sha256 0000 2>&1)
expect_match "wrong hash refused" "checksum mismatch" "$OUT"
expect_eq "nothing changed on refusal" 0.1.0 "$(cat "$R/usr/share/cyros/version")"
mkdir -p "$WORK/bad" && (cd "$WORK/bad" && tar xf "$BUNDLE" && echo junk >> payload.tar.gz && tar cf ../bad.tar manifest payload.tar.gz payload.sha256)
expect_match "corrupt payload refused" "corrupt" "$(cyros-update install "$WORK/bad.tar" 2>&1)"
echo "not a tar" > "$WORK/junk.tar"
expect_match "junk refused" "not a CyrOS update bundle" "$(cyros-update install "$WORK/junk.tar" 2>&1)"

echo "== signed updates"
KD="$WORK/sigkeys"; OD="$WORK/otherkeys"
sh "$ROOT/scripts/make-keys.sh" "$KD" >/dev/null
sh "$ROOT/scripts/make-keys.sh" "$OD" >/dev/null
cp "$KD/update.pub" "$R/usr/share/cyros/update.pub"
SB=$(CYROS_SIGNING_KEY="$KD/update.pem" sh "$ROOT/scripts/make-bundle.sh" "$WORK/signed" | head -1)
OB=$(CYROS_SIGNING_KEY="$OD/update.pem" sh "$ROOT/scripts/make-bundle.sh" "$WORK/other" | head -1)
expect_match "status shows signing" "bundles must be signed" "$(cyros-update status)"
expect_match "unsigned refused" "not signed" "$(cyros-update install "$BUNDLE" 2>&1)"
expect_match "wrong key refused" "bad signature" "$(cyros-update install "$OB" 2>&1)"
expect_eq "nothing installed after refusals" 0.1.0 "$(cat "$R/usr/share/cyros/version")"
mkdir -p "$WORK/tamper" && (cd "$WORK/tamper" && tar xf "$SB" && echo "FILES=1" >> manifest && tar cf ../tamper.tar manifest payload.tar.gz payload.sha256 checksums checksums.sig)
expect_match "tampered manifest refused" "corrupt" "$(cyros-update install "$WORK/tamper.tar" 2>&1)"
mkdir -p "$WORK/extra" && (cd "$WORK/extra" && tar xf "$SB" && echo evil > evil.sh && tar cf ../extra.tar manifest payload.tar.gz payload.sha256 checksums checksums.sig evil.sh)
expect_match "unchecked extra file refused" "unchecked file: evil.sh" "$(cyros-update install "$WORK/extra.tar" 2>&1)"
mkdir -p "$WORK/old" && (cd "$WORK/old" && tar xf "$BUNDLE" && tar cf ../old.tar manifest payload.tar.gz payload.sha256)
expect_match "0.4-style unsigned refused" "not signed" "$(cyros-update install "$WORK/old.tar" 2>&1)"
expect_match "signed bundle installs" "CyrOS $NEWV installed" "$(cyros-update install "$SB")"
cyros-update rollback >/dev/null
expect_match "--allow-unsigned" "CyrOS $NEWV installed" "$(cyros-update install "$BUNDLE" --allow-unsigned)"
cyros-update rollback >/dev/null
rm -f "$R/usr/share/cyros/update.pub"
unset CYROS_ROOT CYROS_INIT

echo "== A/B system updates"
new_system
mkdir -p "$S/dev" "$CYROS_PROC/self" "$CYROS_SYS/dev/block"
echo "BOOT_IMAGE=/boot/bzImage root=PARTUUID=c7120000-02 rootwait cyros.slot=A" > "$CYROS_PROC/cmdline"
echo "22 1 253:2 / / rw,noatime - ext4 /dev/vda2 rw" > "$CYROS_PROC/self/mountinfo"
for n in 1 2 3 4; do
    mkdir -p "$CYROS_SYS/block/vda/vda$n"
    echo $n > "$CYROS_SYS/block/vda/vda$n/partition"
    echo 1024 > "$CYROS_SYS/block/vda/vda$n/size"   # 512 KiB partitions
done
ln -s ../../block/vda/vda2 "$CYROS_SYS/dev/block/253:2"
: > "$S/dev/vda3"
export CYROS_DEV="$S/dev" CYROS_BOOTENV="$S/grubenv"
printf '# GRUB Environment Block\nslot=A\n' > "$CYROS_BOOTENV"
head -c $((1024 - $(wc -c < "$CYROS_BOOTENV"))) /dev/zero | tr '\0' '#' >> "$CYROS_BOOTENV"
expect_eq "booted slot" A "$(lib cyros_booted_slot)"
expect_eq "root disk" vda "$(lib cyros_disk)"
expect_eq "slot B device" "$S/dev/vda3" "$(lib cyros_part_dev 3)"
expect_eq "partition size" 524288 "$(lib cyros_part_size 3)"
lib cyros_env_set try_slot=B try_left=3 >/dev/null
expect_eq "env set" B "$(lib cyros_env_get try_slot)"
expect_eq "env keeps other keys" A "$(lib cyros_env_get slot)"
expect_eq "env block is 1024 bytes" 1024 "$(wc -c < "$CYROS_BOOTENV")"
expect_eq "env header" "# GRUB Environment Block" "$(head -1 "$CYROS_BOOTENV")"
lib cyros_env_set try_slot= try_left= >/dev/null
expect_eq "empty value removes key" "" "$(grep '^try_' "$CYROS_BOOTENV")"
expect_eq "env still 1024 bytes" 1024 "$(wc -c < "$CYROS_BOOTENV")"

R="$WORK/abroot"
mkdir -p "$R/usr/share/cyros"; echo 0.4.0 > "$R/usr/share/cyros/version"
cp "$KD/update.pub" "$R/usr/share/cyros/update.pub"
export CYROS_ROOT="$R" CYROS_INIT="$WORK/init"
head -c 262144 /dev/urandom > "$WORK/rootfs.img"
SYSB=$(CYROS_IMAGE="$WORK/rootfs.img" CYROS_SIGNING_KEY="$KD/update.pem" sh "$ROOT/scripts/make-bundle.sh" --system "$WORK/sys" | head -1)
expect_match "system bundle name" "cyros-system-$NEWV.tar" "$SYSB"
expect_match "manifest type" "TYPE=system" "$(tar xf "$SYSB" -O manifest)"
OUT=$(cyros-update install "$SYSB")
expect_match "system install" "CyrOS $NEWV is in slot B" "$OUT"
expect_eq "image written to slot B" "$(sha256sum < "$WORK/rootfs.img")" "$(head -c 262144 "$S/dev/vda3" | sha256sum)"
expect_eq "trial slot set" B "$(lib cyros_env_get try_slot)"
expect_eq "trial attempts" 3 "$(lib cyros_env_get try_left)"
expect_eq "default slot unchanged" A "$(lib cyros_env_get slot)"
expect_match "status shows trial" "slot B on trial, 3 boot attempts left" "$(cyros-update status)"
head -c 1048576 /dev/urandom > "$WORK/big.img"
BIGB=$(CYROS_IMAGE="$WORK/big.img" CYROS_SIGNING_KEY="$KD/update.pem" sh "$ROOT/scripts/make-bundle.sh" --system "$WORK/big" | head -1)
expect_match "too-large image refused" "larger than slot B" "$(cyros-update install "$BIGB" --force 2>&1)"
UNSB=$(CYROS_IMAGE="$WORK/rootfs.img" CYROS_SIGNING_KEY=/nonexistent sh "$ROOT/scripts/make-bundle.sh" --system "$WORK/uns" | head -1)
expect_match "unsigned system bundle refused" "not signed" "$(cyros-update install "$UNSB" --force 2>&1)"

# The trial boot of B succeeds: mark-good makes B the default.
sed -i 's/cyros.slot=A/cyros.slot=B/' "$CYROS_PROC/cmdline"
lib cyros_env_set try_left=2 >/dev/null   # GRUB counted one attempt
cyros-update mark-good >/dev/null
expect_eq "B confirmed as default" B "$(lib cyros_env_get slot)"
expect_eq "trial cleared" "" "$(lib cyros_env_get try_slot)"
expect_match "confirmation logged" "slot B booted fine" "$(cat "$CYROS_LOG/cyros.log")"

# A failed trial: GRUB fell back to B and recorded the failure.
lib cyros_env_set boot_failed=A >/dev/null
cyros-update mark-good >/dev/null
expect_eq "failure flag cleared" "" "$(lib cyros_env_get boot_failed)"
expect_match "failure recorded" "slot A failed to boot 3 times" "$(cyros-update status)"
expect_eq "still on B" B "$(lib cyros_env_get slot)"

expect_match "switch-slot" "Slot A boots next" "$(cyros-update switch-slot)"
expect_eq "switch is a trial" "A 3 B" "$(lib cyros_env_get try_slot) $(lib cyros_env_get try_left) $(lib cyros_env_get slot)"
# GRUB could not load slot A's kernel and booted the fallback entry (B).
lib cyros_env_set try_left=2 >/dev/null
cyros-update mark-good >/dev/null
expect_match "fallback boot records failed trial" "slot A could not be started" "$(cyros-update status)"
expect_eq "trial cleared after fallback" " B" "$(lib cyros_env_get try_slot) $(lib cyros_env_get slot)"
CYROS_MARK_GOOD_DELAY=0 cyros-update mark-good --wait >/dev/null && fail "--wait needs running services" || ok "--wait needs running services"
echo "BOOT_IMAGE=/boot/bzImage root=/dev/vda" > "$CYROS_PROC/cmdline"
expect_match "system bundle needs A/B" "does not use the A/B disk layout" "$(cyros-update install "$SYSB" --force 2>&1)"
unset CYROS_ROOT CYROS_INIT CYROS_DEV CYROS_BOOTENV
if command -v grub-script-check >/dev/null 2>&1; then
    grub-script-check "$ROOT/board/cyros/grub.cfg" && ok "grub.cfg syntax" || fail "grub.cfg syntax"
fi

echo "== data partition"
new_system
DR="$WORK/dataroot"; DD="$WORK/datapart"
mkdir -p "$DR/etc/cyros" "$DR/var/lib/cyros" "$DR/root" "$DD"
echo "HEAVY_CPU=70" > "$DR/etc/cyros/cyros.conf"
echo balanced > "$DR/etc/cyros/default_profile"
echo "rootfs default" > "$DR/root/.profile"
printf 'ctrl_interface=/var/run/wpa_supplicant\n' > "$DR/etc/wpa_supplicant.conf"
printf '#!/bin/sh\necho "mount $*" >> "%s"\n' "$WORK/mount.log" > "$WORK/stubmount"
chmod +x "$WORK/stubmount"
export CYROS_ROOT="$DR" CYROS_DATA="$DD" CYROS_DATA_DEV=/dev/vda4 CYROS_MOUNT="$WORK/stubmount"
expect_match "first boot initialises" "Data partition initialised" "$(cyros-data setup)"
expect_eq "settings copied" "HEAVY_CPU=70" "$(cat "$DD/etc/cyros/cyros.conf")"
expect_eq "home copied" "rootfs default" "$(cat "$DD/root/.profile")"
expect_match "data partition mounted" "mount -t ext4 -o noatime /dev/vda4 $DD" "$(cat "$WORK/mount.log")"
expect_match "settings bound" "mount -o bind $DD/etc/cyros $DR/etc/cyros" "$(cat "$WORK/mount.log")"
expect_match "state bound" "mount -o bind $DD/var/lib/cyros $DR/var/lib/cyros" "$(cat "$WORK/mount.log")"
expect_match "wifi bound" "mount -o bind $DD/etc/wpa_supplicant.conf $DR/etc/wpa_supplicant.conf" "$(cat "$WORK/mount.log")"
echo "HEAVY_CPU=55" > "$DD/etc/cyros/cyros.conf"      # the user changed it
echo "new in update" > "$DR/etc/cyros/newfile.conf"    # an update shipped a new file
: > "$WORK/mount.log"
expect_eq "second boot is quiet" "" "$(cyros-data setup)"
expect_eq "user change kept" "HEAVY_CPU=55" "$(cat "$DD/etc/cyros/cyros.conf")"
expect_eq "new system file copied" "new in update" "$(cat "$DD/etc/cyros/newfile.conf")"
unset CYROS_DATA_DEV
echo "root=/dev/vda" > "$CYROS_PROC/cmdline"
expect_match "no A/B, no data partition" "stays on the system partition" "$(cyros-data setup)"
unset CYROS_ROOT CYROS_DATA CYROS_MOUNT

echo "== cyros-keyd"
KEYD="$ROOT/src/ui/cyros-keyd"
if [ -x "$KEYD" ]; then
    new_system
    expect_eq "short press suspends" "run: cyros-power suspend" "$("$KEYD" --dry-run --events "power:1@0,power:0@0.3")"
    expect_eq "long press powers off once" "run: cyros-power poweroff" "$("$KEYD" --dry-run --events "power:1@0,tick@4,power:0@5")"
    expect_eq "wake-up press ignored" "run: cyros-power suspend
run: cyros-power suspend" "$("$KEYD" --dry-run --events "power:1@0,power:0@0.2,power:1@0.6,power:0@0.7,power:1@3,power:0@3.2")"
    expect_eq "volume repeats" "run: cyros-volume up
run: cyros-volume up
run: cyros-volume down" "$("$KEYD" --dry-run --events "volumeup:1@0,volumeup:2@0.3,volumeup:0@0.4,volumedown:1@1,volumedown:0@1.1")"
    expect_eq "mute toggles" "run: cyros-volume toggle" "$("$KEYD" --dry-run --events "mute:1@0,mute:0@0.1")"
    expect_eq "brightness keys" "run: cyros-brightness up" "$("$KEYD" --dry-run --events "brightnessup:1@0,brightnessup:0@0.1")"
    echo "POWER_BUTTON=ignore" > "$CYROS_ETC/cyros.conf"
    expect_eq "power button ignored" "" "$("$KEYD" --dry-run --events "power:1@0,power:0@0.3")"
    printf 'POWER_BUTTON=poweroff\nPOWER_LONG_PRESS=0\n' > "$CYROS_ETC/cyros.conf"
    expect_eq "power button powers off" "run: cyros-power poweroff" "$("$KEYD" --dry-run --events "power:1@0,tick@5,power:0@6")"
    "$KEYD" --dry-run --events "turbo:1@0" >/dev/null 2>&1 && fail "unknown key rejected" || ok "unknown key rejected"
else
    fail "cyros-keyd built" "run make -C src/ui first"
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
