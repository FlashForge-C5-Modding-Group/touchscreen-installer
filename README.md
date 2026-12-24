# OpenCreator installer

An LVGL 8.3 touchscreen installer for the Creator 5. The application renders
directly to `/dev/fb0` and reads `/dev/input/event0`; it does not require X11,
SDL, or GrumpyScreen. LVGL is pinned as a Git submodule at `vendor/lvgl`.

The flow is:

1. Check the printer model and the FlashForge kernel package (see below).
   On an unsupported kernel package, stop without changing anything.
2. Choose installation on the printer SoC or tunnel mode. Tunnel mode first shows
   a warning: read the OpenCreator docs (OpenCreator for SBC) and have an SBC with
   USB gadget mode, or the printer won't work. **I understand** unlocks after
   15 seconds (`OC_TUNNEL_WAIT` in `src/main.c`). It's skipped when the install
   record already says tunneled.
3. In SoC mode, choose Fluidd or Mainsail. In both modes, choose the
   touchscreen UI: HappyScreen (recommended), GrumpyScreen, HelixScreen or none.
   With tunnel mode and HappyScreen or GrumpyScreen, the finish page says to set
   `host` under `[moonraker]` in its config (`/usr/data/happyscreen/happyscreen.cfg`
   or `/usr/data/grumpyscreen/grumpyscreen.cfg`) to the SBC; HelixScreen's setup
   wizard asks for the SBC's address itself. On 256 MB printers in SoC mode
   HelixScreen is marked not recommended and has a warning page (see 256 MB
   units below); on 512 MB printers, and in tunnel mode, where Klipper and
   Moonraker run on the SBC, the page only notes that it isn't the recommended
   option and full support for it may not be possible.
4. Back up `/usr/prog/PROGRAM/software/firmwareExe` (the only file changed in
   FlashForge's program folder), `/usr/prog/moonraker`, `/usr/data/opencreator`,
   `/usr/data/mainsail`, `/usr/data/fluidd`, `/usr/data/nginx` and
   `/usr/prog/c5-tunnel-socat` before running any install script.
5. Run the ordered `.sh` files from `payload/installers/soc` or
   `payload/installers/tunnel`, showing `STAGE` and `ERROR` output on screen.

The printer's root filesystem is not changed. Everything is installed on the
writable `/usr/prog` and `/usr/data` partitions, and the printer needs
internet during the install.

The completed installation writes `/usr/data/opencreator/install.json`, with
installer version, printer model and PID, kernel package, mode, web UI,
touchscreen choice, UTC time, and backup location.

## What each mode installs

The printer has no hardware clock, so it can still be at 1970 when the install
starts. HTTPS downloads then fail with "certificate is not yet valid".
`oc_set_clock` in `common/install-helpers.sh` sets it after Wi-Fi connects and
again before Entware:

1. It asks all 14 time servers at once: 10 NTP (pool.ntp.org, Google,
   Cloudflare, Apple, Microsoft, Aliyun, Tencent, NIST) and 4 NIST ones over the
   Time protocol (`rdate`). The first answer sets the clock.
2. If none answers within 8 s, it asks 6 web servers at once and uses the
   `Date` header of the first plain HTTP reply. That's for networks that block
   both time ports.

The rest are stopped as soon as one answers. A blocked network adds about 8 s,
with a progress line before each step, so the install never looks stuck. Whatever happens, the clock is
never left earlier than the `build-date` file that `make-usb.sh` writes into the
payload. Certificates valid when the USB drive was made are then accepted. If
everything fails, the log shows how to set the clock by hand.

Both modes start with:

1. **Entware** (`common/install-entware.sh`), as in the Creator-5-Mods
   "Add Entware Package Manager" guide: set the clock, enable legacy NaN,
   bind-mount `/usr/data/bin/opt` on `/opt`, run Entware's `generic.sh`, then
   `opkg install` git, curl and gcc (plus Python and Moonraker's build
   dependencies in SoC mode, or socat in tunnel mode). Entware's compiler
   headers go in `/opt/include`, and `/etc/profile` gets `/opt/bin` on `PATH`.
   An existing Entware is reused if opkg runs; one that has `/opt/bin/opkg`
   but can't run it (half-extracted, damaged or the wrong architecture) is
   unmounted, moved aside to `/usr/data/bin/opt.broken` (kept, not deleted)
   and installed again, with `generic.sh` run on the system's tools. Packages
   damaged by an interrupted download
   are reinstalled (`opkg install --force-reinstall`): those with a file from
   their opkg file list missing, and those with a program whose shared
   libraries don't all resolve (checked with `LD_TRACE_LOADED_OBJECTS`, which
   lists them without running it).

   If bin.entware.net cannot deliver `opkg`, the installer falls back to the
   static `opkg` binary in the `entware-packages` GitHub release
   (`FlashForge-C5-Modding-Group/entware-packages`), unpacks that release's
   `entware.zip` snapshot for `Packages.gz` and compiler headers, installs the
   needed packages from `packages.zip`, and gets the pinned binutils 2.45.1
   packages from the same GitHub release if the Entware archive is unreachable.
   Until Entware works, the backend leaves `/opt/bin` off `PATH`
   (`use_entware` in `scripts/install.sh`, checked again after each step):
   Entware's tar, grep, find, xz and curl shadow the system's, and a broken
   one would otherwise fail the backup and every other step before the
   Entware step could repair it.
2. **LoopScript** (`common/install-loopscript.sh`): opencreator-fs's
   `firmwareExe` replaces `/usr/prog/PROGRAM/software/firmwareExe` (the stock
   binary is kept once as `/usr/data/opencreator/firmwareExe.stock`), with its
   `startup/`, `tunneled/` and `moonraker/` folders in `/usr/data/opencreator`,
   the nginx snippets in `/usr/data/nginx/conf.d`, the early boot hook
   (`firmware/driver.sh` at `/usr/prog/module/driver.sh`, which stock's S11 runs
   at every boot), and the OpenCreator boot logo
   (`payload/common/logo.jpeg`, made by `scripts/gen-boot-logo.py`) at
   `/usr/prog/logo.jpeg`, the file `/etc/init.d/S10jpeg_display_shell` shows at
   boot. Like FlashForge's, it is 480x800: the landscape logo turned a quarter
   turn counter-clockwise, since the panel's framebuffer is portrait. The stock
   logo is kept as `/usr/data/opencreator/logo.jpeg.stock` and in the backup.
   `/etc/logo.jpeg` (used when `/usr/prog/logo.jpeg` is missing) is left alone.
3. **MCU firmware**, last of all (`95-flash-mcu-firmware.sh`), from the package
   on the drive named for the printer: `Creator5Pro-*.tgz` on a Creator 5 Pro,
   `Creator5-*.tgz` on a Creator 5, as the stock USB update does. Build them
   with Kalico's `scripts/build_c5_update.py all` (one `--template`/`--output`
   pair per model; it needs `C5_UPDATE_PASSPHRASE`) and add them with
   `MCU_PACKAGE="Creator5Pro-....tgz Creator5-....tgz" make usb`.
   If a board fails to flash, `/usr/data/logs/` is copied to the drive as
   `opencreator/logs/mcu-flash-<date>-<time>/`. On FlashForge kernel 2.0.8 the
   boards aren't flashed during the install: the checked firmware is left in
   `/usr/data/opencreator/mcu-flash-pending/`, and `startup.sh` (or
   `tunneled.sh`) flashes it at the next power-on, before anything wakes the
   boards. It tries on up to 3 boots; the log is
   `/usr/data/logs/oc-mcu-flash-pending.log`.
4. **Camera firmware** (`96-flash-camera-firmware.sh`): FlashForge's camera
   firmware 1226 from their 2.0.0 update, which they ship but don't flash yet.
   Only a camera reporting an older version (USB `05a3:9230`) is flashed, with
   FlashForge's own `V4L2_FWUpdate_mips`, after checking `SHA256SUMS`; the
   stream is paused meanwhile. Against 1224 only the image tuning tables and
   the USB maker name change. Any problem is a warning, never a failed install.
   Log: `/usr/data/logs/oc-camera-firmware.log`.

SoC mode then installs:

- **Kalico** (`soc/install-stack.sh`): the `something` branch in
  `/usr/data/opencreator/klipper/klipper`, a `klippy-env` virtualenv on
  Entware's Python with Kalico's requirements, and the built C helper. The
  opencreator-fs printer config goes in `/usr/data/opencreator/klipper/config`;
  files that already exist there are kept. Logs go in `.../klipper/logs`, and
  `.../klipper/gcodes` links to `/usr/data/gcodes`.
- **Moonraker** (`soc/install-moonraker.sh`), as in the "Update Moonraker"
  guide: current Moonraker in `/usr/prog/moonraker/moonraker` with a
  `moonraker-env` virtualenv on Entware's Python. Both virtualenvs are reused
  only if their `python` still runs; otherwise they're recreated.
- **Web UIs** (`soc/install-web.sh`): the latest Mainsail in
  `/usr/data/mainsail` and Fluidd in `/usr/data/fluidd`. The nginx site
  (`/usr/data/nginx/sites-available/mainsail`) serves the chosen one on port 80.
- **The touchscreen UI**, if chosen.

Tunnel mode then installs:

- **Hard-float Python** (`soc/install-python.sh`), as in SoC mode, in
  `/usr/data/python-hf`. `oc-plugin` and `oc-tunneled` run on it; the printer's own Python 3.8 is only a
  fallback.
- **The socat bridge** (`tunnel/install-tunnel.sh`): `c5_socat.py` from
  opencreator-tunnel's `printer-socat` in `/usr/prog/c5-tunnel-socat`, with
  `identify_monitor` built by Entware's gcc and the bundled usb-serial modules
  (`modules/`, loaded by `c5_socat.py` only on FlashForge kernel 2.0.8, which
  has no usb-serial). Making
  `/usr/data/opencreator/tunneled/tunneled.sh` executable switches the board to
  bridge-only mode.
- **The touchscreen UI**, if chosen.

`OC_FS_REPO`, `OC_TUNNEL_REPO`, `OC_KALICO_REPO` and `OC_KALICO_BRANCH`
override where these are downloaded from.

## Boot (LoopScript)

`firmwareExe` boots the SoC coprocessor and joins Wi-Fi. If `tunneled.sh` is
executable it runs that; otherwise it runs `startup/startup.sh`, which starts
every `startup/scripts/*.sh` in the background:

| Script | Does |
| --- | --- |
| `01-fixnan.sh` | Enables legacy NaN for the kernel package |
| `02-fixtime.sh` | Sets the clock once the network is up |
| `05-entfix.sh` | Enables legacy NaN, mounts Entware on `/opt`, starts its services |
| `06-sftp.sh` | Enables SFTP (see [SFTP](#sftp)) |
| `08-mcu-wake.sh` | Wakes MCUs that Klipper can't reach |
| `10-klipper.sh` | Runs Kalico from `klippy-env` (`-a /tmp/uds`), restarting it if it exits |
| `20-msmr.sh` | Starts nginx, and runs Moonraker from `moonraker-env` with `-d /usr/data/opencreator/klipper` |
| `25-fluidd-macros.sh` | Once Moonraker is up, gives Fluidd the OpenCreator macro layout if it has none |
| `30-camera.sh` | Starts the webcam |
| `40-grumpyscreen.sh` | Runs GrumpyScreen on the touchscreen's input device, if installed |
| `41-helixscreen.sh` | Runs HelixScreen instead, if installed |
| `42-happyscreen.sh` | Runs HappyScreen instead, if installed |
| `99-opencreator-updater.sh` | Merges config template updates |

`tunneled.sh` runs `05-entfix.sh`, `06-sftp.sh`, the camera and the touchscreen UI, then the socat
bridge in a restart loop.

## Printer model detection

The `check` step reads `MACHINE=` and `PID=` from the stock
`/usr/prog/app_startup.sh` (falling back to
`/usr/prog/PROGRAM/runFirmwareExe.sh`). Only these pairs are accepted:

| Model         | MACHINE       | PID    |
|---------------|---------------|--------|
| Creator 5     | `Creator5`    | `0028` |
| Creator 5 Pro | `Creator5Pro` | `0029` |

The detected model is shown in the header and on the Ready page, and is passed
to every payload script as `OC_MACHINE` and `OC_PID`. If neither pair is found,
installation is refused. `OC_MACHINE`/`OC_PID` in the environment override
detection; demo installs default to `Creator5Pro`.

## Kernel check

Entware's binaries need legacy NaN, which is switched on by writing one byte
with `busybox devmem` at an address that depends on the FlashForge kernel
package. The running kernel is recognised by its build banner in
`/proc/version` (each archived package has its own), not by the folders in
`/usr/prog/PROGRAM/kernel/`: after a FlashForge update those can hold the old
package too, and its address is another byte of the new kernel. An unknown
banner falls back to the newest folder.

| Kernel package | Address |
| --- | --- |
| 2.0.1 to 2.0.6 | `0x00a130d1` |
| 2.0.7 (FlashForge 1.9.9) | `0x00B330D1` |
| 2.0.8 (FlashForge 2.0.0) | `0x00B030D1` |

On any other package the installer stops on *Unsupported FlashForge firmware*,
and LoopScript's `01-fixnan.sh` writes nothing. `OC_KERNEL_PACKAGE` overrides
the detected package; demo installs default to 2.0.7. In the SDL demo,
`OC_DEMO_OLD_KERNEL=1` previews the refusal page.

## Storage speed while installing

FlashForge's kernels run the eMMC at 25 MHz (HS200, 8 bits): their device
tree caps the host there. Before the install steps, `common/emmc_clock.py`
raises that cap in RAM (`mmc_host.f_max`, found by its value next to the
`caps`/`caps2` words in `/sys/kernel/debug/mmc0`, changed only when it's
found exactly once) and sets 100 MHz through debugfs. A read of the read-only
root filesystem has to give the same data before and after, or it goes back
to 25 MHz. On a Creator 5 Pro (kernel 2.0.7) reads went from 22 to 41 MB/s.
OpenCreator's boot does the same (`startup/scripts/09-emmc-clock.sh`).

`/usr/data` and `/usr/prog` are also remounted without the stock `sync`
option during the install, so opkg and pip don't wait for the flash on every
write. It's put back, followed by a `sync`, when the installer exits, also
after an error.

## Bigger eMMC (expand `/usr/data`)

Some Creator 5 units (the 256 MB ones seen so far) have a 64 GB eMMC, but FlashForge's
image carries the partition table made for its 8 GB eMMC, so the rest is
unallocated. At the end of an install or Update Configs, `emmc_offer` checks for
an eMMC over 8 GB whose `userdata` partition (`/usr/data`, the last one) can grow,
using `common/emmc_expand.py` (the
[emmc-expand](https://github.com/FlashForge-C5-Modding-Group/emmc-expand) plugin's
script) in its check mode, which writes nothing. If it can, `EMMC <disk GB>
<unallocated GB>` makes the app ask before the done page. Its warning says expanding
needs a reliable power source, since losing power while the partition table and
filesystem are written can brick the printer. **Skip** goes straight to the done page;
**Expand** (after a short confirm wait) runs the `emmc-expand` action:
`emmc_expand.py --expand` grows the partition table entry and then the mounted
filesystem with `resize2fs`. If the kernel won't take the new size while
`/usr/data` is mounted (`EMMCREBOOT`), it writes a one-shot
`startup/scripts/00-emmc-resize.sh` that grows the filesystem at the next start
and removes itself. On a stock 8 GB eMMC nothing is offered.

## Other features

- **Preflight warnings**: `check` warns about less than 256 MB free on
  `/usr/data` or the backup drive (`OC_MIN_FREE_KB` overrides the threshold),
  a missing or read-only backup destination, and missing installer scripts.
- **256 MB units**: `check` prints `MEMORY <MB>` and, under 384 MB, `NOHELIX`.
  In SoC mode (not tunneled, where Klipper runs on the SBC)
  HelixScreen is labelled *not recommended*, and its warning page says it may
  freeze the printer or stop a print with an MCU shutdown, may leave no room
  for plugins, and that OpenCreator may give no support for it there, with a
  5 s countdown before
  *Install anyway*. If the user insists, it's
  installed; `install.sh` notes it in the log. `OC_MEM_KB` overrides the
  detected `MemTotal`.
- **Backups**: each folder is compressed while it's written to the USB drive
  (no uncompressed copy has to fit there). A drive that fills up stops the
  install with how much space it had, and leaves no half-written archive.
- **Old FlashForge versions**: `/usr/prog` is under 1 GB, so every install
  backs up and then removes FlashForge's leftover update archives
  (`/usr/prog/PROGRAM/*/*.tar.xz`) and all but the newest `software`, `library`
  and `control` version folders (the stock startup runs the newest). Kernel
  folders stay. They go to the backup drive even with "Install without
  backup", and Restore backup puts them back.
- **Flash anyway**: when the MCU firmware package fails its sha256 (damaged copy
  on the drive, or no working sha256 tool), the error page offers Flash anyway.
  It runs the install again and flashes the package only if every file inside
  matches its `md5sum.list`; otherwise it stops with nothing flashed. MCU
  flashing is never skipped.
- **Old Moonraker environments**: a first install archives any old Moonraker
  venv in `/usr/prog/moonraker` into the backup (`old-moonraker-envs/`), removes
  it, and restores it if the Moonraker step fails.
- **Progress bar and elapsed time** while installing or restoring.
- **Log viewer**: the Log button (top right) shows all backend output. The
  same output is appended, timestamped, to `BACKUP_DIR/opencreator-installer.log`
  (or `/tmp/opencreator-installer.log` if that is not writable), with a copy in
  `/usr/data/logs`. Each run starts a new file; the 20 runs before it are kept
  as `opencreator-installer.1.log` (the newest) to `.20.log`. The Log screen
  and the error pages say where it is.
- **Reinstall notice**: when `firmwareExe` is back to stock on a printer that
  has had OpenCreator, the installer says it will reinstall and goes to the full
  install, as an update wouldn't bring the launcher back. That install drops
  `mcu-firmware.commit`, so the MCUs are flashed even when the marker says
  they're current: stock firmware may have been put back on them.
- **Restore backup**: when a previous OpenCreator backup exists (the one in
  `install.json`, otherwise the newest `BACKUP_DIR/opencreator-*`), the start
  pages' **Restore or rollback** button and the error page after a failed
  install offer to restore it, after a confirmation. Folders
  that did not exist at backup time (listed in `absent.list`) are removed.
  MCU firmware is not rolled back.
- **Rollback to stock**: behind the same **Restore or rollback** button, once
  the model is known. Full rollback asks again on a warning page with a
  countdown first.
  Full rollback (`stock-reset`) needs no earlier backup. It downloads the
  newest `software` and `control` folders for the model from
  `creator-5-pro-firmware-archive` or `creator-5-firmware-archive` and installs
  them as a FlashForge update (and the stock-2.0 USB drive) does: firmwareExe
  (also as `software/<version>/firmwareExe`; older software folders are
  removed), FlashForge's Klipper (`/usr/prog/klipper/klippy`, `start.sh`,
  `klipper_pri.sh`), its `printer.*.cfg` includes in `/usr/data/config`
  (`printer.cfg` and its calibration are kept), `app_startup.sh`,
  `/usr/prog/bin`, the stock `passwd`/`shadow` and the Wi-Fi module. A
  firmwareExe and Klipper from another release than the MCU firmware leave the
  printer on the boot logo, so they always come together. The camera firmware,
  kernel and library are not changed. It needs 128 MB free on `/usr/data`.
  Every file is checked against its git blob hash from the GitHub API before
  anything changes. Then everything it replaces (`ROLLBACK_FOLDERS`) is saved
  to `BACKUP_DIR/rollback-<time>`, a name Restore backup ignores; without a
  writable drive it stops there. If a later step fails, those files are put
  back. It also puts back the stock boot logo
  (`payload/common/stock-logo.jpeg`, the same 480x800 image as the OpenCreator
  docs; the archive's rootfs `etc/logo.jpeg` is the 800x480 kernel splash). The
  control folder (MCU firmware, flash tools and FlashForge's `run.sh`) replaces
  `/usr/prog/PROGRAM/control/*` as `control/<version>` (the version from the
  archive's `software/md5sum.list`) with its `Update` flag, as a FlashForge
  update leaves it, so the new `app_startup.sh` flashes the boards at the next
  boot. OpenCreator's pending MCU flash and firmware marker are removed. Quick rollback, when a stock
  `firmwareExe` copy is on the printer, only puts that back and leaves the MCU
  firmware alone. Both remove the early boot hook (`/usr/prog/module/driver.sh`),
  but only when it's OpenCreator's.
- **Stock timelapse frames**: the backup includes
  `/usr/data/firmwareRes/camera/jpeg`, where the stock firmware keeps its
  timelapse frames. It can be large, so it's archived without gzip (JPEGs
  don't compress). If the backup drive doesn't have room for it plus 10 MB,
  it's skipped with a warning, and Restore backup leaves that folder alone.
- **Tools**: the start pages' Tools button opens System information, Serial
  number, Printer model and Clean up storage. System information (`sysinfo`) lists the model,
  serial number, RAM, eMMC, free space on `/usr/data`, the FlashForge firmware,
  kernel package, MCU firmware, OpenCreator version and IP addresses, and saves
  them to `BACKUP_DIR/system-info.txt`. Serial number (`serial-set`, the new
  value in `OC_SERIAL`) sets `serial_num` under `[DEVICE]` in
  `/usr/data/firmwareRes/config/device_config.conf`, where the stock
  firmwareExe keeps it, and leaves the file's other lines alone. It takes 4 to
  32 letters, digits or dashes, and copies the old file to
  `BACKUP_DIR/device_config.conf.<time>` first; if it can't, nothing changes.
  A warning page with a countdown comes before the serial number can be edited.
  **Save logs to USB** (`support-logs`), on the System information page, packs
  the logs, the configs (passwords, tokens and URLs removed), the system
  information and `dmesg` into `BACKUP_DIR/support-<time>.tar.gz`. It uses
  nothing of OpenCreator's, so it works when the printer doesn't start.
  Printer model (`model-set`, `OC_MODEL=Creator5` or `Creator5Pro`), behind
  its own warning and countdown, switches `MACHINE`, `PID` and the USB update
  file name in `/usr/prog/app_startup.sh` (and its OpenCreator legacy copy and
  `/usr/prog/PROGRAM/runFirmwareExe.sh`, where present), after copying each to
  `BACKUP_DIR`. OpenCreator then loads that model's config at its next start
  (`printer.model.cfg`), and Full rollback downloads that model's firmware;
  FlashForge's firmwareExe stays the old model's until then.
- **Reboot now** button once installation or restore completes.

### Backend output protocol

Lines written by `scripts/install.sh` and payload scripts:

| Line                   | Effect                                     |
|------------------------|--------------------------------------------|
| `STAGE text`           | Status line                                |
| `ERROR text`           | Status line in red                         |
| `WARN text`            | Preflight warning on the mode page         |
| `PROGRESS n total`     | Progress bar                               |
| `MODEL machine pid`    | Detected printer model                     |
| `KERNEL OK/MISMATCH package` | Whether the kernel package is supported |
| `BACKUP path`          | Enables Restore backup                     |
| `NOHELIX`              | Under 384 MB of RAM: HelixScreen warned against |
| `EMMC disk free`       | Bigger eMMC with unallocated GB: ask to expand |
| `EMMCREBOOT`           | Expansion finishes at the next start       |
| `INFO label\|value`    | A System information row                   |
| `INFOFILE path`        | Where System information was saved         |
| `SERIAL value`         | The current serial number (empty: not set) |
| `LOGFILE path`         | Where the logs were saved                  |

## Touch input

The app reads the first input device named goodix or touch in
`/proc/bus/input/devices` (`event2` on the Creator 5, where `event0` is the
camera), falling back to `/dev/input/event0`. `OC_TOUCH_DEV` overrides it.

## Logo

`src/logo.c` is generated from `opencreator-oc-white.svg` by
`scripts/gen-logo.py` (pure Python, no dependencies) as two 8-bit alpha
images, tinted at runtime. Regenerate after changing the SVG with `make logo`.

## Build

```sh
git submodule update --init --depth 1
make
make mips32
file build/mips32/opencreator-installer
```

For an x86-64 Linux SDL preview (install `libsdl2-dev`):

```sh
make sdl
./build/sdl/opencreator-installer
```

Run from the project root. The SDL binary is compiled with `OC_DEMO` and
always uses `scripts/demo.sh`, so it cannot invoke the real install backend.

Where no SDL window can open (WSL without WSLg, a headless machine),
`tools/vnc-demo.sh` runs the SDL build on a virtual display and serves it to a
browser at `http://localhost:6080/vnc.html`, using Xvfb, x11vnc and noVNC. The
demo's `OC_DEMO_*` variables pass through, for example
`OC_DEMO_256=1 tools/vnc-demo.sh` for a 256 MB printer.

`make mips32` uses the Ingenic xburst2 toolchain (r6.0.0, GCC 12.1, glibc
2.33), the same one the stock kernel was built with. Extract
`mips-xburst2-linux-toolchain-r6.0.0.tar.bz2` into
`../ingenic-mips-toolchain-r6.0.0/`, or point `INGENIC_TOOLCHAIN` at the
extracted `mips-xburst2-linux-toolchain-r6.0.0` directory. It builds with
`-mnan=2008` (no legacy NaN, matching the stock userland) and links
statically. `readelf -h` should list `nan2008, o32, mips32r2`. The app has
been tested end to end on a printer.

## Payload layout

```text
payload/
  installers/soc/*.sh              # ordered on-printer steps
  installers/tunnel/*.sh           # ordered tunnel steps
  common/install-entware.sh        # Entware and legacy NaN (both modes)
  common/install-loopscript.sh     # opencreator-fs LoopScript (both modes)
  common/flash-mcu-firmware.sh     # MCU firmware (both modes)
  common/flash-camera-firmware.sh  # camera firmware 1226 (both modes)
  camera-firmware/                 # FlashForge's x1226.bin, V4L2_FWUpdate_mips, SHA256SUMS
  common/enable-root.sh            # root login opencreator / FlashForge2026 (both modes)
  common/enable-sftp.sh            # SFTP on the SSH login (both modes)
  common/import-stock-calibration.sh  # FlashForge's calibration into a first install (SoC)
  common/activate-loopscript.sh    # last step: Legacy LoopScript off, firmwareExe, early boot hook, boot logo
  soc/install-stack.sh             # Kalico and printer config
  soc/install-moonraker.sh         # Moonraker
  soc/install-web.sh               # Mainsail, Fluidd and the nginx web root
  soc/installscreen.sh             # HappyScreen or GrumpyScreen (both modes)
  tunnel/install-tunnel.sh         # socat bridge
```

The wrappers in `payload-template/installers` run in name order: Entware
first, since every later step needs its git, and `90-activate-loopscript.sh`
last. Until that last step the printer still boots the stock `firmwareExe`
and logo, so a failed install leaves a working stock printer. Kalico and
Moonraker are built next to the current ones and only swapped in when they
have built; on failure the current ones are put back. The Kalico step only
pip-installs the Klippy modules that are missing (unpinned), since the pinned
requirements would build numpy from source on the printer. Both modes have
`30-install-grumpyscreen.sh` and `32-install-happyscreen.sh`, which run
`soc/installscreen.sh` when that screen was chosen: it downloads the screen's
latest release (HappyScreen's from
[its releases page](https://github.com/FlashForge-C5-Modding-Group/HappyScreen/releases))
and checks that it is an ELF binary. `31-install-helixscreen.sh` runs `soc/installhelix.sh`
for HelixScreen: it takes the newest release, betas included, of its MIPS
build (static binaries; only the 1.1 prereleases ship it), unpacks it to
`/usr/data/helixscreen`, keeps its settings over an update, and adds it to
Moonraker's update manager on the beta channel, moving an existing entry off
`stable` (stable releases have no MIPS build, so the updater finds nothing). Only one screen
runs: each step turns the others off by clearing their executable bit, as
Update Configs does. The install record's `touchscreen` is `happy`, `yes`
(GrumpyScreen), `helix` or `no`. Everything except the MCU firmware package (a
release input on the drive) is downloaded during the install. A missing
installer fails visibly and leaves the backup intact. Scripts can emit
`STAGE message` to show progress. The backup destination must exist and be
writable; use an external USB mount for recoverability.

## Installer USB drive

`make usb` builds the MIPS app and assembles the drive in `dist/usb`. Copy
everything in that folder to the root of a FAT32 USB drive. `MCU_PACKAGE=path`
also adds an MCU firmware package (with its `.sha256` and `.manifest.json`).
It also zips the folder as the release asset, named from `INSTALLER_RELEASE`
in `scripts/install.sh`: "Public Alpha 7.2" gives
`dist/OpenCreator-Alpha-7.2.zip`. Releases go on the
[OpenCreator](https://github.com/FlashForge-C5-Modding-Group/OpenCreator/releases)
repo as "OpenCreator Alpha 7.2", tagged `0.0.7.2`.

```text
runFirmwareExe.sh            # run by the stock app_startup.sh at boot
opencreator/
  opencreator-installer      # the app
  install.sh                 # backend
  payload/                   # payload-template
  backups/                   # backups and opencreator-installer.log
```

At boot, the stock `/usr/prog/app_startup.sh` mounts the drive at `/mnt` and
runs `runFirmwareExe.sh` before the Wi-Fi driver and the FlashForge UI start.
The script shows the logo (`opencreator-installer --splash "message"`), loads
the Wi-Fi driver, joins the network saved on the printer
(`/usr/prog/wifi/wpa_supplicant.conf`), waits up to a minute for internet and
sets the clock. It then loads the touchscreen driver (`gt9xx_touch.ko`, with
the stock parameters, which `app_startup.sh` would only load later) and starts
the app.

The panel's framebuffer is portrait. The app draws an 800×480 landscape UI and
rotates it with LVGL's software rotation (rotation 1, the same as GrumpyScreen's
`display_rotate: 1`); touch is passed to LVGL in panel pixels and rotated with
it. `OC_DISPLAY_ROTATE=0..3` overrides the rotation. Its own log is
`opencreator/runFirmwareExe.log`. If the app can't start, the printer boots
normally. Unplug the drive after installing, or the installer opens again on
the next boot.

Run by hand as root, with no other touchscreen UI active:

```sh
opencreator-installer /media/usb/opencreator-payload /media/usb/backups \
  /usr/data/opencreator/scripts/install.sh
```

The install backend can be tested without the UI using:

```sh
/bin/sh scripts/install.sh check payload-template /tmp/backups soc mainsail
```

The latest backup can be restored the same way with the `restore` action.
`scripts/demo-install.sh [MODE] [WEB] [TOUCHSCREEN]` runs a whole install in
demo mode under `./demo-root`. Demo mode still downloads from GitHub but skips
Entware, the NaN switch and anything that needs the printer.

Do not start this on a printer until both mode payloads are reviewed and the
backup destination is verified.

## OpenCreator Legacy LoopScript

If `/usr/prog/app_startup.sh` starts OpenCreator Legacy's LoopScript
(`/usr/prog/scripts/loop/loop.sh &`, added by its guide), the activation step
replaces that line with a no-op (`: # OpenCreator: Legacy LoopScript disabled
...`), so `if` blocks around it stay valid. `app_startup.sh` also runs the USB
update check, so a broken copy would brick the printer: the edited copy must
have the same number of lines, differ only in the replaced lines, pass
`sh -n`, and still contain the `runFirmwareExe.sh` check and the `firmwareExe`
launch. Only then does it replace the original, and it is set to `chmod 777`
and checked again. The original is kept as `app_startup.sh.opencreator-legacy`
and in the backup. `/usr/prog/scripts/` itself is left in place.

The guide's webcam start, `sh /usr/prog/mjpg-streamer/start_webcam.sh` followed
by `sleep 2`, is disabled the same way (`: # OpenCreator: Legacy webcam start
disabled ...`, one for each line). Either line on its own is left alone.

Activation also checks for the legacy start line on updates, including when
`app_startup.sh` was recovered from `.opencreator-legacy` by the installer or
activation itself. Already-sanitized startup scripts are left unchanged.

If `app_startup.sh` is missing and `.opencreator-legacy` exists, the shared
`common/recover-app-startup.sh` helper copies the backup to a temporary file
beside startup, checks the copy, shell syntax, USB/firmware hooks, and executable
permissions, then renames it into place. Recovery command failures explicitly
fail the backend operation, including during conditional model detection; a
partial recovery copy is never published as startup.

Recovery runs during model detection (including Check), before backups, between
install and Update Configs steps, and at restore checkpoints. If OpenCreator is
active, the recovered copy disables the old legacy launcher before publication.
The installer remembers successful activation even if a later step loses the
launcher source. With stock ELF firmware active, recovery preserves the original
legacy script instead, even if an old install record remains. Restore selects
recovery after its firmware step, or on exit after an earlier failure, so it uses
the launcher actually left on disk. Older `absent.list` entries cannot delete
startup. Recovery does not replace an existing regular startup file.
Install and Update Configs require an executable regular startup file before
writing their successful completion record, even if no recovery backup exists.

This is not a power-loss guarantee or repair for an already-corrupted startup.
It requires a usable legacy backup and writable storage. The USB boot hook logs
recovery failures but still returns control to the stock boot sequence.

Run `sh tests/test_app_startup_safety.sh` on a Linux checkout to exercise startup
recovery, activation failure cleanup, failed copies, update/reconfigure handling,
stock restore ordering, and a backup/restore round trip without network access
or printer hardware.

## Stock calibration import

On a first SoC install (no OpenCreator `printer.cfg` yet), `install-stack.sh`
runs `import-stock-calibration.sh` on the new config. It reads the
`SAVE_CONFIG` block of FlashForge's `/usr/data/config/printer.cfg` and puts
each section into the new config's block in place of the template's: input
shaper, the four hotends' PID and the bed's PID. Sections only FlashForge's
file has are added; the template's others (resonance damping) stay. The bed
mesh is left out, since OpenCreator measures its own, and so is everything
above the block. An existing OpenCreator config is never touched.

## SFTP

`86-enable-sftp.sh` gives the printer's SSH login SFTP, on port 22, in both
modes. FlashForge's dropbear runs `/usr/libexec/sftp-server` for SFTP, which
isn't there and can't be added to the read-only root. The step installs
Entware's `openssh-sftp-server` (`/opt/libexec/sftp-server`), then runs
opencreator-fs's `startup/scripts/06-sftp.sh`, which also runs at every boot.
That script copies dropbear to `/usr/data/opencreator/bin/dropbear-sftp`,
changes the path in the copy to `/opt/libexec/sftp-server` (the same length,
so only three bytes change), checks the copy, bind-mounts it over
`/usr/sbin/dropbear` and restarts the SSH listener. Nothing on the read-only
root changes: without the script, the next boot runs the stock dropbear.
SFTP is optional, so a problem here is a warning on the installer screen,
not a failed install.

## Filament dryer

`88-detect-dryer.sh` (SoC only) sends `M16` to FlashForge's VDS filament dryer on
`/dev/ttyS3` at 115200 baud, twice if needed. If it answers (`M16 ok. V…`, or
`Boot` from its bootloader), the step writes
`config/printer.accessory.dryer.cfg`, which includes opencreator-fs's
`printer.dryer.cfg`; `printer.base.cfg` loads `printer.accessory.*.cfg`, so
without a dryer nothing about it is loaded. A file from an earlier install is
kept when the dryer doesn't answer this time. Demo runs skip the check.
While that file exists, opencreator-fs's `25-fluidd-macros.sh` puts every
`C5_DRYER_*` macro in a Fluidd category called "VDS Macros" at boot. Macros the
user has already placed somewhere else stay where they are.

## Root login

`85-enable-root.sh` adds the root login `opencreator` with the password
`FlashForge2026` (an MD5-crypt hash, made with
`openssl passwd -1 -salt OpenCr26 FlashForge2026`), the same way OpenCreator
Legacy's root enabler adds one: a uid 0 line in `/etc/passwd`, home
`/usr/data/home/opencreator`, shell `/bin/sh`. `/etc/passwd` is copied once to
`/etc/passwd.opencreator-bak`, and the new copy must still have `root`, one
`opencreator` line and every other line unchanged before it replaces the
original. An existing `opencreator` line is left alone, so a password changed
with `passwd opencreator` survives a reinstall.
