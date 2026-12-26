# Nabu Global Auto-Switch & Display Helper

Root module (KernelSU, Magisk, and APatch) for Xiaomi Pad 5 (`nabu`) running MIUI / HyperOS Global ROMs (Android 13–16).

## Features (v2.3.0)

1. **Secondary-User Lifecycle & Auto-Switch (`auto_switch.sh`, `lib/user_lifecycle.sh`)**:
   - Enables `set-stop-user-on-switch true` on boot and in the manual Action button.
   - Dynamically discovers Android users (`cmd user list -v` / `pm list users`) with strict eligibility filtering (protects User `0`, work/managed, clone, private, and guest profiles unless `ALLOW_STOP_GUEST=1`).
   - **Scenario A**: When a secondary user is active and the display enters `OFF` or `DOZING`, waits for `TIMEOUT` (measured via monotonic boottime `/proc/uptime` across deep suspend), restores CPU/GPU caps, switches to User `0`, verifies the switch, and stops the secondary user with `is-user-stopped` confirmation.
   - **Scenario B**: When User `0` is active and the display enters `OFF` or `DOZING`, scans for lingering running eligible secondary users and stops them safely after `TIMEOUT`.
   - Uses multi-signal display detection (`dumpsys power` -> `dumpsys display` -> `panel0-backlight/actual_brightness`).

2. **Display Refresh Rate Lock**:
   - Locks the display to `REFRESH_RATE` (`60` Hz by default) at `1600x2560` across boot, user switches, and screen-on re-apply intervals (`REFRESH_REAPPLY_INTERVAL`).

3. **Dynamic CPU & GPU Thermal Profile (`lib/cpu_thermal.sh`)**:
   - Dynamically enumerates `/sys/devices/system/cpu/cpufreq/policy*` and ranks clusters (`little`, `big`, `prime`) by `cpuinfo_max_freq` with per-policy fail-closed isolation.
   - Dynamically selects and validates thermal zones (`quiet_therm` -> `cpu_therm` -> `battery` -> `xo_therm` -> first enabled zone).
   - Applies stepped caps (36°C, 38°C, 40°C, 42°C+ with 1°C hysteresis) only while a secondary user is active, using ceiling-only writes that respect stricter vendor/HAL throttling (`mi_thermald` / `perf`) and snap to `scaling_available_frequencies`.
   - Tracks `devfreq/max_freq` and `max_pwrlevel` on `kgsl-3d0` when present (gracefully skipping GPU control if absent).
   - Restores daemon caps on return to User `0`, Tier `0`, or `EXIT`/`INT`/`TERM` signal.

4. **Family Link Supervision Fix (`post-fs-data.sh`)**:
   - Dynamically scans `/data/system/users/*/profile_owner.xml` for secondary users containing `com.google.android.gms.supervision`.
   - Preserves a `.orig` backup, sets `isPoOrganizationOwnedDevice="true"`, and verifies `abx2xml` round-trip output before writing (`0600 system:system`).

5. **Configuration, Locking & Log Rotation (`config.conf`, `lib/common.sh`)**:
   - User-editable `config.conf` validated at load time and preserved across module upgrades (new defaults saved as `config.conf.default`).
   - Singleton daemon locking via `flock` (with PID-file fallback) and 3-generation log rotation capped by `MAX_LOG_SIZE`.

## Module Structure

```text
module.prop                             # Module metadata (id, version, versionCode)
config.conf                             # User-configurable defaults (preserved on upgrade)
post-fs-data.sh                         # Dynamic Family Link profile_owner.xml fix
service.sh                              # Boot-wait, 60Hz init, singleton daemon launch
auto_switch.sh                          # Main Scenario A/B, thermal, and 60Hz daemon
action.sh                               # Interactive KernelSU/Magisk/APatch Action script
customize.sh                            # Permissions & config.conf upgrade preservation
lib/
  common.sh                             # Logging/rotation, config validation, boottime, locks
  cpu_thermal.sh                        # Dynamic cpufreq/GPU/thermal engine
  user_lifecycle.sh                     # Dynamic user discovery, eligibility, verified stop
META-INF/com/google/android/
  update-binary                         # Magisk util_functions + standalone KSU/APatch fallback
  updater-script                        # Installer marker
```

## Building

Requires Python 3 (cross-platform) or PowerShell (Windows):

```bash
python build.py
```

```powershell
.\build.ps1
```

Both read `id` and `version` from `module.prop`, normalize script line endings to LF, and output `nabu-global-helper-v2.3.0.zip`.

## Installation

1. Build or download `nabu-global-helper-v2.3.0.zip`.
2. Flash via KernelSU Manager (`ksud module install`), Magisk Manager, or APatch.
3. Reboot to activate. On upgrade, existing `/data/adb/modules/nabu-global-helper/config.conf` settings are preserved.

## Author

Created & maintained by **Ian Perdiansah**.
