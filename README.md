# CyrOS

A small Linux image for handheld gaming devices, built with [Buildroot](https://buildroot.org). It boots into a BusyBox system with a set of CyrOS services that watch the machine, recognise when a game is running, forecast CPU load and switch the CPU's power profile on their own.

> **Status: prototype.** Telemetry, workload classification, load forecasting, battery-aware decisions and applying profiles to the CPU frequency governor all work and are covered by tests. It has been run under QEMU, which has no CPU frequency scaling, so profile switching on real handheld hardware is still untested.

## What's in it

Everything CyrOS adds lives in a Buildroot root filesystem overlay at [`board/cyros/overlay`](board/cyros/overlay). At boot, `/etc/init.d/S99cyros` starts three background services:

| Service | What it does |
| --- | --- |
| `cyros-telemetryd` | Every 5 s, logs CPU, load, memory, process count, battery and profile to `/var/log/cyros/telemetry.log` (rotated at 512 KB) |
| `cyros-decisiond` | Every 10 s, measures CPU use, classifies the workload, forecasts load, reads the battery and recommends a profile. Keeps a CSV history in `/var/log/cyros/decisions.csv` |
| `cyros-autoprofiled` | Every 5 s, adopts the recommendation once it has held for two checks in a row (critical battery is adopted at once) and applies it to the hardware. Does nothing in manual mode |

```
/proc/stat, /proc/meminfo ─┐
/proc/<pid>/comm ──────────┼─> cyros-decisiond ──> /run/cyros/recommendation
/sys/class/power_supply ───┘    classify · forecast · decide        │
                                                                    ▼
          /sys/devices/system/cpu/cpufreq <── cyros-applyprofile <── cyros-autoprofiled
                                                                    │
                                                    /etc/cyros/default_profile
```

### How a profile is chosen

1. **Workload class** (`cyros-classify`): `gaming` if any running process matches [`/etc/cyros/games.conf`](board/cyros/overlay/etc/cyros/games.conf) (emulators, native games, `*.exe` under Wine/Proton); `heavy` at ≥ 70 % CPU or under 50 MB free memory; `interactive` at ≥ 15 % CPU; otherwise `idle`.
2. **Forecast**: CPU use is fed into a Holt double-exponential smoothing model, which tracks level and trend, and the load is projected two intervals (about 20 s) ahead. Rising load moves the profile up before it peaks, and falling load lets it settle.
3. **Policy**, first match wins:

| Condition | Profile |
| --- | --- |
| On battery at ≤ 15 % | `powersave` |
| Gaming, on battery at ≤ 30 % | `balanced` |
| Gaming | `performance` |
| Heavy, or forecast ≥ 70 % | `performance` |
| Idle and forecast < 10 % | `powersave` |
| On battery at ≤ 30 % and forecast < 40 % | `powersave` |
| Otherwise | `balanced` |

### What a profile does to the hardware

`cyros-applyprofile` writes to every policy under `/sys/devices/system/cpu/cpufreq`. For each policy it picks the first governor in the list below that the driver offers:

| Profile | Governor preference | Clock ceiling | EPP hint (intel/amd-pstate) |
| --- | --- | --- | --- |
| `performance` | performance, schedutil, ondemand | 100 % | `performance` |
| `balanced` | schedutil, ondemand, conservative, powersave | 100 % | `balance_performance` |
| `powersave` | powersave, conservative, schedutil, ondemand | 60 % | `power` |

On machines without cpufreq (QEMU, for example), the profile is recorded and nothing is written.

### Commands

| Command | What it does |
| --- | --- |
| `cyros-menu` | Numbered menu for the tools below |
| `cyros-status` | Profile and mode, governor, recommendation and why, workload, CPU now and forecast, battery, service state |
| `cyros-profile` | Show the profile and mode |
| `cyros-profile performance\|balanced\|powersave` | Set a profile by hand. This switches to manual mode so the services leave it alone |
| `cyros-profile auto` | Hand control back to CyrOS |
| `cyros-applyprofile [profile]` | Apply a profile (default: the active one) to the CPU |
| `cyros-classify [cpu%]` | Print the current workload class |
| `cyros-battery` | Charge, state, power draw and time remaining |
| `cyros-info` | Version, kernel, architecture, uptime |
| `cyros-health` | Memory use, load average, process count |
| `cyros-benchmark` | CPU loop and storage write test; prints a score and logs it to `/var/lib/cyros/benchmark.log` |
| `cyros-scores` | Benchmark history |
| `cyros-telemetry` | One detailed system snapshot |

Services can be controlled with `/etc/init.d/S99cyros start|stop|restart|status`.

### Files

| Path | Contents |
| --- | --- |
| `/etc/cyros/default_profile` | Active profile (persists across reboots) |
| `/etc/cyros/mode` | `auto` or `manual` |
| `/etc/cyros/games.conf` | Process names treated as games. Add your own |
| `/run/cyros/` | Live state: recommendation, reason, class, cpu, predicted, battery, applied, pid files |
| `/var/log/cyros/` | `telemetry.log`, `decisions.csv`, `profile.log` (RAM-backed) |
| `/var/lib/cyros/benchmark.log` | Benchmark history (persists) |

## Build

```bash
git clone --recursive https://github.com/beastb728/cyros.git
cd cyros
make          # configures Buildroot with board/cyros/configs/cyros_defconfig and builds
make run      # boots the image in QEMU in this terminal
```

`make` fetches Buildroot (pinned at commit `aed60cb`) if the submodule is missing. The first build downloads and compiles a toolchain, kernel and root filesystem, which takes a while. Log in as `root` and run `cyros-menu`. To try the battery logic in QEMU, run `modprobe test_power` to add a fake battery.

Other targets: `make menuconfig`, `make linux-menuconfig`, `make savedefconfig` (writes your changes back to `cyros_defconfig`), `make clean`.

The kernel uses Buildroot's QEMU x86_64 config plus [`board/cyros/linux.fragment`](board/cyros/linux.fragment), which enables every cpufreq governor, the intel_pstate, amd-pstate and acpi-cpufreq drivers, and ACPI battery support.

## Tests

```bash
make test
```

[`tests/run.sh`](tests/run.sh) runs every script on the host against fake `/proc`, `/sys` and `/etc` trees: CPU accounting, battery parsing, the forecast, the decision policy, game detection, governor selection and fallbacks, hysteresis, manual mode and the reporting tools. Set `TEST_SHELL="busybox sh"` to run the scripts under the same shell as the target. `make lint` runs shellcheck.

## Roadmap

- Test on real handheld hardware, and add board configs for ARM handhelds
- GPU frequency and TDP control (amdgpu `power_dpm_force_performance_level`, RAPL)
- Learn per-game profiles from the decision history
- Thermal awareness from `/sys/class/thermal`
