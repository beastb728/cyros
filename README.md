# CyrOS

A small Linux image for handheld gaming devices, built with [Buildroot](https://buildroot.org). It boots straight into a graphical, controller-driven launcher. From there you launch games, and the CyrOS services tune the hardware on their own. They recognise when a game is running, forecast CPU load, watch the battery and temperature, and learn what each game needs. Then they set the CPU, GPU, power limit and screen to match.

> **Status: prototype.** Everything below works and is covered by tests. It has been run under QEMU, which has no CPU frequency scaling, GPU or battery. That means the hardware control has only been tested against simulated `/sys` trees, and still needs testing on real handheld hardware.

## What's in it

Everything CyrOS adds lives in a Buildroot root filesystem overlay at [`board/cyros/overlay`](board/cyros/overlay). At boot, `/etc/init.d/S99cyros` starts four background services:

| Service | What it does |
| --- | --- |
| `cyros-telemetryd` | Every 5 s, logs CPU, load, memory, process count, battery, temperature and profile to `/var/log/cyros/telemetry.log` (rotated at 512 KB) |
| `cyros-decisiond` | Every 10 s, measures CPU use, classifies the workload, forecasts load, reads battery and temperature and recommends a profile. Keeps a CSV history in `/var/log/cyros/decisions.csv` and runs `cyros-learn` every 10 minutes |
| `cyros-autoprofiled` | Every 5 s, adopts the recommendation once it has held for two checks in a row (critical battery or temperature at once) and applies it to the hardware. Does nothing in manual mode |
| `cyros-watchdogd` | Every 15 s, restarts any service that has died. It gives up on a service that crashes 5 times in 10 minutes |

```
/proc/stat, /proc/meminfo ──┐
/proc/<pid>/comm, launcher ─┤
/sys/class/power_supply ────┼─> cyros-decisiond ──> /run/cyros/recommendation
/sys/class/thermal ─────────┤    classify · forecast · decide        │
game-profiles, learned ─────┘                                        ▼
                                                             cyros-autoprofiled
                                                                     │
   cpufreq · amdgpu/i915 · RAPL · backlight <── cyros-applyprofile <─┘
```

### How a profile is chosen

1. **Workload class** (`cyros-classify`): `gaming` if a game started with `cyros-launch` is running, or any process matches [`/etc/cyros/games.conf`](board/cyros/overlay/etc/cyros/games.conf) (emulators, native games, `*.exe` under Wine/Proton). Otherwise `heavy` at ≥ 70 % CPU or under 50 MB free memory, `interactive` at ≥ 15 % CPU, and `idle` below that.
2. **Forecast**: CPU use is fed into a Holt double-exponential smoothing model, which tracks level and trend, and the load is projected two intervals (about 20 s) ahead. Rising load moves the profile up before it peaks, and falling load lets it settle.
3. **Per-game profile**: if the game has an entry in [`/etc/cyros/game-profiles.conf`](board/cyros/overlay/etc/cyros/game-profiles.conf), that is used. Otherwise CyrOS uses the profile `cyros-learn` worked out from play history (see below).
4. **Policy**, first match wins:

| Condition | Profile |
| --- | --- |
| On battery at ≤ 15 % | `powersave` |
| Hottest sensor ≥ 90 °C | `powersave` |
| Gaming | the game's own profile, else `performance`. `performance` drops to `balanced` on battery at ≤ 30 % |
| Heavy, or forecast ≥ 70 % | `performance` |
| Idle and forecast < 10 % | `powersave` |
| On battery at ≤ 30 % and forecast < 40 % | `powersave` |
| Otherwise | `balanced` |

After that, if the hottest sensor is at 80 °C or more, `performance` is lowered to `balanced`. All thresholds are set in [`/etc/cyros/cyros.conf`](board/cyros/overlay/etc/cyros/cyros.conf).

### Learning per-game profiles

`cyros-learn` reads the decision history and, for every game with at least 5 minutes of samples, looks at its 90th-percentile CPU use:

| p90 CPU | Learned profile | Typical game |
| --- | --- | --- |
| ≥ 70 % | `performance` | Demanding 3D games |
| ≥ 35 % | `balanced` | 3D emulation, lighter native games |
| lower | `powersave` | 2D and retro emulation |

Light games then stop running the hardware at full power and use less battery. Results persist in `/var/lib/cyros/learned-profiles`, and `cyros-learn --show` lists them. It runs every 10 minutes and whenever a game launched from the library exits.

### What a profile does to the hardware

`cyros-applyprofile` adjusts whatever hardware is present:

| | `performance` | `balanced` | `powersave` |
| --- | --- | --- | --- |
| CPU governor (first one the driver offers) | performance, schedutil, ondemand | schedutil, ondemand, conservative, powersave | powersave, conservative, schedutil, ondemand |
| CPU clock ceiling | 100 % | 100 % | 60 % (`POWERSAVE_FREQ_CAP`) |
| EPP hint (intel/amd-pstate) | `performance` | `balance_performance` | `power` |
| AMD GPU (`power_dpm_force_performance_level`) | `high` | `auto` | `low` |
| Intel GPU max clock | 100 % | 100 % | 60 % of range |
| Package power limit (RAPL) | `TDP_PERFORMANCE` | `TDP_BALANCED` | `TDP_POWERSAVE` |
| Screen brightness | `BACKLIGHT_PERFORMANCE` | `BACKLIGHT_BALANCED` | `BACKLIGHT_POWERSAVE` |

TDP and brightness are left alone unless they are set in `cyros.conf`. RAPL power limits work on Intel. On AMD handhelds the TDP is usually set with a tool such as ryzenadj, which is not included.

## Using it

The built-in display logs in automatically and opens **`cyros-ui`**, a graphical launcher that draws straight to the framebuffer. You drive it with any game controller or a keyboard:

![The CyrOS launcher](docs/launcher.png)

| Control | Controller | Keyboard |
| --- | --- | --- |
| Move | D-pad or left stick | Arrow keys |
| Select | A | Enter, Space |
| Back | B | Esc, Backspace |
| Switch tab | L1 / R1 | Tab, Page Up / Page Down |
| Games / Settings tab | Start / Select | Home |

It has four tabs:

- **Games**: your library with play time.
- **Settings**: profile (auto or fixed), brightness and volume.
- **System**: what CyrOS is doing and why, CPU now and forecast, temperature, battery, services.
- **Power**: suspend, reboot, power off, exit to shell. Reboot and power off ask for confirmation.

After `UI_DIM_SECONDS` without input the screen dims, and the first press wakes it. With `UI_SUSPEND_SECONDS` set, the device suspends after that long. The serial console gets the text menu `cyros-menu` instead. Set `MENU_ON_LOGIN=no` or `AUTOLOGIN=no` in `cyros.conf` to change either.

Add games to [`/etc/cyros/library.conf`](board/cyros/overlay/etc/cyros/library.conf), one per line as `Name | command`:

```
SuperTuxKart | supertuxkart
SNES - Chrono Trigger | retroarch -L /usr/lib/libretro/snes9x_libretro.so "/games/snes/Chrono Trigger.sfc"
```

Launching a game (from the launcher or with `cyros-launch`) switches straight to the game's profile, records play time, and updates learned profiles when the game exits. The launcher hands the screen and controllers to the game and takes them back afterwards.

### Updates

`make bundle` builds `output/cyros-update-<version>.tar`, which holds the CyrOS scripts, the launcher, a manifest and a checksum. On the device:

```bash
cyros-update install /path/to/cyros-update-0.4.0.tar      # or an http(s):// URL
cyros-update install https://example.com/cyros-update-0.4.0.tar --sha256 <hash>
cyros-update rollback                                      # back to the previous version
cyros-update status
```

The payload checksum is verified before anything changes, and the replaced files are saved for rollback. Your `cyros.conf`, library, per-game profiles and current profile are never overwritten. The checksum inside a bundle only catches corruption. Pass `--sha256` with the hash printed by `make bundle` to check you got the bundle you meant to.

### Battery care

Set `CHARGE_LIMIT=80` in `cyros.conf`, or run `cyros-battery --limit 80`, to stop charging at 80 %. This greatly extends the life of a battery that spends its time on the charger, and needs a driver with `charge_control_end_threshold`. `cyros-battery` also reports battery health (capacity left versus design) and cycle count.

### Commands

| Command | What it does |
| --- | --- |
| `cyros-ui` | Graphical launcher (starts on the built-in display) |
| `cyros-menu` | Text menu for everything below |
| `cyros-games` | Game library with play time |
| `cyros-launch <number\|name>` | Start a game from the library |
| `cyros-learn [--show]` | Learn per-game profiles from history, or list them |
| `cyros-status` | Profile and mode, governor, recommendation and why, workload, CPU now and forecast, temperature, battery, service state |
| `cyros-profile [performance\|balanced\|powersave\|auto]` | Show the profile, set one by hand (manual mode), or hand control back to CyrOS |
| `cyros-applyprofile [profile]` | Apply a profile (default: the active one) to the hardware |
| `cyros-classify [cpu%]` | Print the current workload class |
| `cyros-battery [--limit N\|off]` | Charge, state, power draw, time remaining, health; set a charge limit |
| `cyros-update status\|install\|rollback` | Install update bundles, roll back |
| `cyros-thermal` | Every thermal zone and cooling device |
| `cyros-brightness [0-100\|up\|down]` | Screen brightness |
| `cyros-volume [0-100\|up\|down\|mute\|unmute]` | Master volume (ALSA) |
| `cyros-input` | Connected controllers, keyboards and mice |
| `cyros-wifi status\|scan\|connect SSID [PASS]\|forget SSID\|off` | Wi-Fi, through wpa_supplicant |
| `cyros-power status\|suspend\|reboot\|poweroff` | Power control. The profile is re-applied after resume |
| `cyros-benchmark` / `cyros-scores` | CPU and storage benchmark, and its history |
| `cyros-info` / `cyros-health` / `cyros-telemetry` | System info, memory and load, one detailed snapshot |

Services can be controlled with `/etc/init.d/S99cyros start|stop|restart|status`. Events (profile switches, launches, learned profiles, watchdog restarts) go to `/var/log/cyros/cyros.log` and to syslog (`/var/log/messages`) under the tag `cyros`.

### Files

| Path | Contents |
| --- | --- |
| `/etc/cyros/cyros.conf` | Thresholds, intervals, TDP and brightness per profile, charge limit, login, launcher dimming |
| `/etc/cyros/library.conf` | Game library |
| `/etc/cyros/game-profiles.conf` | Your per-game profiles (override learned ones) |
| `/etc/cyros/games.conf` | Process names treated as games |
| `/etc/cyros/default_profile`, `/etc/cyros/mode` | Active profile and `auto`/`manual` (persist) |
| `/var/lib/cyros/` | `learned-profiles`, `playtime`, `benchmark.log`, `update/` rollback data (persist) |
| `/run/cyros/` | Live state: recommendation, reason, class, cpu, predicted, battery, temp, applied, pid files |
| `/var/log/cyros/` | `telemetry.log`, `decisions.csv`, `profile.log`, `cyros.log` (RAM-backed) |

## Build

```bash
git clone --recursive https://github.com/beastb728/cyros.git
cd cyros
make          # configures Buildroot with board/cyros/configs/cyros_defconfig and builds
make run      # boots the image in QEMU in this terminal
make bundle   # builds an update bundle for cyros-update
```

The repository is a [Buildroot external tree](https://buildroot.org/downloads/manual/manual.html#outside-br-custom) (`external.desc`, `Config.in`, `external.mk`), and the top-level Makefile passes `BR2_EXTERNAL` for you. The launcher's source is in [`src/ui`](src/ui) and is built by the `cyros-ui` package in [`package/cyros-ui`](package/cyros-ui).

`make` fetches Buildroot (pinned at commit `aed60cb`) if the submodule is missing. The first build downloads and compiles a toolchain, kernel and root filesystem, which takes a while. `make run` uses the serial console (log in as `root`). To see the launcher, run `buildroot/output/images/start-qemu.sh` without `--serial-only`. In QEMU, `modprobe test_power` adds a fake battery so you can try the battery logic.

Other targets: `make menuconfig`, `make linux-menuconfig`, `make savedefconfig` (writes your changes back to `cyros_defconfig`), `make clean`.

The image includes the launcher, ALSA utilities, evtest, wpa_supplicant, iw and the wireless regulatory database. The kernel is Buildroot's QEMU x86_64 config plus [`board/cyros/linux.fragment`](board/cyros/linux.fragment), which adds:

- every cpufreq governor, plus the intel_pstate, amd-pstate and acpi-cpufreq drivers
- thermal sensors (k10temp, coretemp), RAPL power capping and backlight support
- suspend to RAM and ACPI battery support
- a framebuffer (`/dev/fb0`) on top of the DRM driver for the launcher
- controller drivers: Xbox, PlayStation, Nintendo, Steam and generic HID, with rumble and uinput
- HDA and USB audio
- the Wi-Fi stack with iwlwifi, rtw88, rtw89 and ath11k drivers

Wi-Fi firmware is device-specific and not included. Add the matching `BR2_PACKAGE_LINUX_FIRMWARE_*` option for your device.

## Tests

```bash
make test
```

[`tests/run.sh`](tests/run.sh) builds the launcher for the host and runs every script against fake `/proc`, `/sys` and `/etc` trees. The launcher has a `--render` mode that draws a frame to a PPM file and prints the commands it would run, so its navigation is tested too. There are 192 tests covering:

- CPU accounting, battery and thermal parsing, the forecast and the decision policy
- configuration overrides, game detection, per-game and learned profiles
- governor, GPU, TDP and backlight control
- hysteresis, manual mode, the launcher and play time, the watchdog
- the input, power, Wi-Fi and reporting tools, and the charge limit
- launcher navigation, actions and rendering
- update bundles: install, checksum and hash refusal, keeping user config, rollback

Set `TEST_SHELL="busybox sh"` to run the scripts under the same shell as the target. `make lint` runs shellcheck.

## Roadmap

- Test on real handheld hardware, and add board configs for ARM handhelds
- AMD TDP control
- Signed updates, and A/B root filesystems for full-image updates
- Box art and game metadata in the launcher
