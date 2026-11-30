# CyrOS

A small Linux image for handheld gaming devices, built with [Buildroot](https://buildroot.org). It boots straight into a graphical, controller-driven launcher. From there you launch games, and the CyrOS services tune the hardware on their own. They recognise when a game is running, forecast CPU load, watch the battery and temperature, and learn what each game needs. Then they set the CPU, GPU, power limit and screen to match.

> **Status: CyrOS 0.5.0, feature-complete prototype.** Everything below is built, covered by 257 tests and verified in QEMU. It has not run on real handheld hardware yet. See [Project status](#project-status).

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

### Disk layout

The image (`buildroot/output/images/disk.img`) uses an A/B layout, so a system update can never leave the device unbootable:

| Partition | Contents |
| --- | --- |
| 1 boot | GRUB's config and its environment block, which records the slot to boot |
| 2 system A | A complete system: kernel and root filesystem |
| 3 system B | A second complete system |
| 4 data | Everything you change, mounted at `/data` |

At boot, `cyros-data` moves your state onto the data partition by bind-mounting it over the system. That covers `/etc/cyros` (settings, library, per-game profiles, current profile), `/var/lib/cyros` (learned profiles, play time, update state), saved Wi-Fi networks and `/root` (game saves). `/data/games` is there for game files. Files a new system version ships are copied over on its first boot, and your changes are never overwritten. `cyros-data status` shows usage.

### Updates

There are two kinds of update bundle, and `cyros-update install` handles both:

| Bundle | Built with | What it does |
| --- | --- | --- |
| System | `make system-bundle` → `output/cyros-system-<version>.tar` | Writes a whole new system (kernel included) to the slot you are *not* running, then reads it back to verify it. The next boot tries it. Once its services have run for 20 s, it is marked good and becomes the default. If it crashes or hangs during boot three times, GRUB goes back to the old slot by itself. If GRUB can't even load its kernel, the old slot boots straight away. Either way, `cyros-update status` reports what happened. |
| Files | `make bundle` → `output/cyros-update-<version>.tar` | Replaces CyrOS's own scripts and launcher on the running system, and saves the old ones for `cyros-update rollback`. |

```bash
cyros-update install /path/to/cyros-system-0.5.0.tar --reboot   # or an http(s):// URL
cyros-update status          # version, running slot, the other slot's version, pending trial
cyros-update switch-slot     # boot the other slot (also a trial, with the same fallback)
cyros-update rollback        # undo the last files update
```

**Signing.** The first build creates an ed25519 key pair in `keys/` (not in git; `scripts/make-keys.sh` makes one by hand). The public key goes into the image. `make bundle` and `make system-bundle` sign every bundle, and the device refuses a bundle unless:

- its signature matches the image's key (unsigned bundles need `--allow-unsigned`)
- every file matches the signed checksums
- it carries no file the checksums don't cover

Back up `keys/update.pem`: devices only accept updates signed with the key their image was built with. `--sha256 <hash>` additionally pins the exact bundle you expect.

### Hardware buttons

`cyros-keyd` handles the device's own keys, whether the launcher or a game is in front:

| Key | Action |
| --- | --- |
| Power, short press | Suspend (`POWER_BUTTON=suspend\|poweroff\|ignore`). The press that wakes the device is ignored |
| Power, held 3 s | Power off (`POWER_LONG_PRESS`, 0 to disable) |
| Volume up / down, mute | Volume, repeating while held |
| Brightness up / down | Screen brightness |

### Battery care

Set `CHARGE_LIMIT=80` in `cyros.conf`, or run `cyros-battery --limit 80`, to stop charging at 80 %. This greatly extends the life of a battery that spends its time on the charger, and needs a driver with `charge_control_end_threshold`. `cyros-battery` also reports battery health (capacity left versus design) and cycle count.

### Commands

| Command | What it does |
| --- | --- |
| `cyros-ui` | Graphical launcher (starts on the built-in display) |
| `cyros-keyd` | Power, volume and brightness key daemon (a service) |
| `cyros-menu` | Text menu for everything below |
| `cyros-games` | Game library with play time |
| `cyros-launch <number\|name>` | Start a game from the library |
| `cyros-learn [--show]` | Learn per-game profiles from history, or list them |
| `cyros-status` | Profile and mode, governor, recommendation and why, workload, CPU now and forecast, temperature, battery, service state |
| `cyros-profile [performance\|balanced\|powersave\|auto]` | Show the profile, set one by hand (manual mode), or hand control back to CyrOS |
| `cyros-applyprofile [profile]` | Apply a profile (default: the active one) to the hardware |
| `cyros-classify [cpu%]` | Print the current workload class |
| `cyros-battery [--limit N\|off]` | Charge, state, power draw, time remaining, health; set a charge limit |
| `cyros-update status\|install\|rollback\|switch-slot` | Install signed system or files updates, roll back, switch slots |
| `cyros-data [status]` | Data partition usage |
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
| `/etc/cyros/cyros.conf` | Thresholds, intervals, TDP and brightness per profile, charge limit, login, launcher dimming, power button |
| `/data` | The data partition: everything below that you change lives here (A/B image) |
| `/usr/share/cyros/` | `version` and the update signing key `update.pub` (part of the system) |
| `/etc/cyros/library.conf` | Game library |
| `/etc/cyros/game-profiles.conf` | Your per-game profiles (override learned ones) |
| `/etc/cyros/games.conf` | Process names treated as games |
| `/etc/cyros/default_profile`, `/etc/cyros/mode` | Active profile and `auto`/`manual` (persist) |
| `/var/lib/cyros/` | `learned-profiles`, `playtime`, `benchmark.log`, `update/` state (persist) |
| `/run/cyros/` | Live state: recommendation, reason, class, cpu, predicted, battery, temp, applied, pid files |
| `/var/log/cyros/` | `telemetry.log`, `decisions.csv`, `profile.log`, `cyros.log` (RAM-backed) |

## Build

```bash
git clone --recursive https://github.com/beastb728/cyros.git
cd cyros
make          # configures Buildroot with board/cyros/configs/cyros_defconfig and builds
make run      # boots the image in QEMU in this terminal
make bundle          # signed files update bundle
make system-bundle   # signed whole-system bundle for the A/B slots
```

The repository is a [Buildroot external tree](https://buildroot.org/downloads/manual/manual.html#outside-br-custom) (`external.desc`, `Config.in`, `external.mk`), and the top-level Makefile passes `BR2_EXTERNAL` for you. The launcher's source is in [`src/ui`](src/ui) and is built by the `cyros-ui` package in [`package/cyros-ui`](package/cyros-ui).

`make` fetches Buildroot (pinned at commit `aed60cb`) if the submodule is missing. The first build downloads and compiles a toolchain, kernel and root filesystem, which takes a while. `make run` uses the serial console (log in as `root`). To see the launcher, run `buildroot/output/images/start-qemu.sh` without `--serial-only`. In QEMU, `modprobe test_power` adds a fake battery so you can try the battery logic.

Other targets: `make menuconfig`, `make linux-menuconfig`, `make savedefconfig` (writes your changes back to `cyros_defconfig`), `make clean`.

`make` produces `buildroot/output/images/disk.img`, the A/B disk image above, booted by GRUB. Write it to the device's disk to install CyrOS. `start-qemu.sh` boots it, and changes persist in `disk.img`. The image includes the launcher, OpenSSL (to verify updates), ALSA utilities, evtest, wpa_supplicant, iw and the wireless regulatory database. The kernel is Buildroot's QEMU x86_64 config plus [`board/cyros/linux.fragment`](board/cyros/linux.fragment), which adds:

- every cpufreq governor, plus the intel_pstate, amd-pstate and acpi-cpufreq drivers
- thermal sensors (k10temp, coretemp), RAPL power capping and backlight support
- suspend to RAM and ACPI battery support
- a framebuffer (`/dev/fb0`) on top of the DRM driver for the launcher
- NVMe, eMMC/SD and SATA storage
- controller drivers: Xbox, PlayStation, Nintendo, Steam and generic HID, with rumble and uinput
- HDA and USB audio
- the Wi-Fi stack with iwlwifi, rtw88, rtw89 and ath11k drivers

Wi-Fi firmware is device-specific and not included. Add the matching `BR2_PACKAGE_LINUX_FIRMWARE_*` option for your device.

## Tests

```bash
make test
```

[`tests/run.sh`](tests/run.sh) builds the launcher for the host and runs every script against fake `/proc`, `/sys` and `/etc` trees. The launcher has a `--render` mode that draws a frame to a PPM file and prints the commands it would run, so its navigation is tested too. There are 257 tests covering:

- CPU accounting, battery and thermal parsing, the forecast and the decision policy
- configuration overrides, game detection, per-game and learned profiles
- governor, GPU, TDP and backlight control
- hysteresis, manual mode, the launcher and play time, the watchdog
- the input, power, Wi-Fi and reporting tools, and the charge limit
- launcher navigation, actions and rendering
- update bundles: install, checksum and hash refusal, keeping user config, rollback
- signatures: unsigned, wrong-key, tampered and extra-file bundles are refused
- A/B: disk discovery, the GRUB environment block, writing and verifying the inactive slot, confirming a trial, recording a fallback, switching slots
- the data partition (first boot, keeping user changes, new files from an update) and the button daemon

Set `TEST_SHELL="busybox sh"` to run the scripts under the same shell as the target. `make lint` runs shellcheck.

## Project status

**Version 0.5.0.** All planned features are built and merged.

### Done

| Area | What works |
| --- | --- |
| Power management | Game detection, CPU load forecasting, battery- and temperature-aware decisions, learned per-game profiles, and control of the CPU governor and clocks, GPU, power limit (TDP) and backlight |
| Launcher | Boots straight into a graphical, controller-driven launcher: game library with play time, settings, live status, power menu |
| Updates | Signed (ed25519) whole-system A/B updates that fall back to the old system automatically, files updates with rollback, and a data partition so user state survives updates |
| Device support | Controllers, audio, Wi-Fi, suspend, power/volume/brightness keys, battery charge limit and health, a watchdog that restarts crashed services |
| Build and tests | One-command build (`make`) of a bootable disk image, and 257 tests that run on any Linux machine |

### Verified in QEMU

- Booting the A/B disk image into the launcher, and driving it with key presses (the screenshot in this README comes from these runs)
- Launching a game, switching profile, recording play time
- Installing a signed system update over HTTP, booting into it, confirming it
- Automatic fallback when the new system cannot start
- The data partition surviving a system update, and the watchdog restarting a killed service

### Not verified yet

- **Real hardware.** QEMU has no CPU frequency scaling, GPU, real battery, temperature sensors, gamepad or Wi-Fi chip. The code that controls them has only been tested against simulated `/sys` trees.
- The "crashes during boot three times, then falls back" path. The "cannot start at all, falls back at once" path has been tested.
- A system that hangs during boot, rather than crashing, needs a hardware watchdog to restart. None is configured yet.
- `make lint` (shellcheck) has not been run.

### Important

**Back up `keys/update.pem`.** The first build creates this signing key, and it is not in git. Devices only accept updates signed with the key their image was built with. Lose it and you can only update them by reflashing.

### Next steps

- Boot `buildroot/output/images/disk.img` on a real x86 handheld or an old laptop, then fix whatever the hardware turns up
- Board configs for ARM handhelds
- A hardware watchdog for boot hangs
- AMD TDP control
- Read-only system partitions, now that user state lives on `/data`
- UEFI boot
- Box art and game metadata in the launcher
