# CyrOS

A small Linux image for handheld gaming devices, built with [Buildroot](https://buildroot.org). It boots into a BusyBox system with a set of CyrOS services that watch the machine and pick a power profile on their own.

> **Status: early prototype.** Telemetry, the decision engine and profile switching all run. Profiles are recorded but not yet applied to the hardware (CPU governor, clocks). That is the next step.

## What's in it

Everything CyrOS adds lives in a Buildroot root filesystem overlay at [`board/cyros/overlay`](board/cyros/overlay). At boot, `/etc/init.d/S99cyros` starts three background services:

| Service | What it does |
| --- | --- |
| `cyros-telemetryd` | Every 5 s, logs CPU count, `/proc/stat`, load average, memory and process count to `/tmp/cyros_telemetry.log` |
| `cyros-decisiond` | Every 10 s, reads free memory and load and recommends a profile: `performance` when free memory drops under ~50 MB, `powersave` when the system is idle, otherwise `balanced` |
| `cyros-autoprofiled` | Every 15 s, makes the latest recommendation the active profile |

```
cyros-decisiond ──reads──> /proc/meminfo, /proc/loadavg
       │
       └─writes─> /tmp/cyros_recommendation ──cyros-autoprofiled──> /etc/cyros/default_profile
```

Command-line tools:

| Command | What it does |
| --- | --- |
| `cyros-menu` | Numbered menu for the tools below |
| `cyros-info` | Kernel, architecture, uptime |
| `cyros-health` | Memory use, load average, process count |
| `cyros-status` | Active vs recommended profile, memory and load |
| `cyros-profile [performance\|balanced\|powersave]` | Show or set the profile by hand |
| `cyros-benchmark` | Quick CPU loop and disk write test; prints a CyrOS score and logs it |
| `cyros-scores` | Benchmark history |
| `cyros-telemetry` | One-off system snapshot into the telemetry log |

## Build

Buildroot is pinned at commit `aed60cb`.

```bash
git clone https://github.com/beastb728/cyros.git
cd cyros
git clone https://gitlab.com/buildroot.org/buildroot.git buildroot
git -C buildroot checkout aed60cba39aa2e3e189f8520412c807bf7fcb768

cd buildroot
make qemu_x86_64_defconfig
make menuconfig   # System configuration → Root filesystem overlay directories
                  # → set to the absolute path of board/cyros/overlay
make
```

Boot it with `output/images/start-qemu.sh`, log in as `root` and run `cyros-menu`.

## Roadmap

- Apply profiles to the CPU frequency governor under `/sys/devices/system/cpu/cpufreq`
- Detect running games and classify the workload
- Predict load from telemetry history instead of reacting to it
- Battery readings from `/sys/class/power_supply`
- Commit a `cyros_defconfig` so the build is one command
- Test on real handheld hardware
