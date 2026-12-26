#!/bin/sh
# OpenCreator installer backend. Arguments are supplied by the LVGL frontend.
set -eu

ACTION=${1:?action required}
PAYLOAD=${2:?payload path required}
BACKUP_ROOT=${3:?backup path required}
MODE=${4:-soc}
WEB=${5:-fluidd}
TOUCHSCREEN=${6:-happy}  # yes is GrumpyScreen, from when it was the only one
# Demo mode: when set, `install` writes everything under this one
# directory instead of the real system paths, and skips the root
# requirement, so the whole payload-stage pipeline can be run and
# inspected on an ordinary dev machine. Exported so every payload
# script (payload-template/{soc,tunnel,common}/*.sh) sees it and
# prefixes its own absolute paths the same way.
DEMO_ROOT=${OC_DEMO_ROOT:-}
export OC_DEMO_ROOT="$DEMO_ROOT"
# Entware (installed by the first payload step) provides git, curl, gcc
# and Python; later steps find it here, ahead of the system's tools. Only
# while it works: a broken or half-installed /opt/bin would shadow the
# system's tar, grep, find, xz and curl and stop the installer before the
# Entware step can repair it. OC_OPT stands in for /opt in tests.
OPT=${OC_OPT:-/opt}
SYSTEM_PATH=
oc_ifs=$IFS
IFS=:
for dir in $PATH; do  # shell only: any external tool could be a broken one
    case $dir in "$OPT/bin"|"$OPT/sbin"|"") ;; *) SYSTEM_PATH=${SYSTEM_PATH:+$SYSTEM_PATH:}$dir ;; esac
done
IFS=$oc_ifs
entware_ok() {
    "$OPT/bin/opkg" print-architecture >/dev/null 2>&1 || return 1
    for tool in tar grep find xz curl; do
        [ ! -e "$OPT/bin/$tool" ] || "$OPT/bin/$tool" --version >/dev/null 2>&1 || return 1
    done
}
ENTWARE_WARNED=0
use_entware() {
    if entware_ok; then
        export PATH="$OPT/bin:$OPT/sbin:$SYSTEM_PATH"
        return 0
    fi
    export PATH="$SYSTEM_PATH"
    if [ -e "$OPT/bin" ] && [ "$ENTWARE_WARNED" = 0 ]; then
        ENTWARE_WARNED=1
        printf 'WARN Entware on %s does not work; using the system tools until it is repaired\n' "$OPT"
    fi
}
use_entware
# Started from the USB boot hook, HOME is the read-only / (pip then fails to
# write /.cache), and /tmp is a small RAM disk; use /usr/data for both.
if [ -z "$DEMO_ROOT" ]; then
    if [ -z "${HOME:-}" ] || ! touch "$HOME/.oc-write-test" 2>/dev/null; then
        export HOME=/usr/data/opencreator/home
    fi
    rm -f "$HOME/.oc-write-test"
    export TMPDIR=/usr/data/opencreator/tmp
    mkdir -p "$HOME" "$TMPDIR"
    rm -rf "${TMPDIR:?}"/* 2>/dev/null || true
fi
STATE_DIR=${OC_STATE_DIR:-"$DEMO_ROOT/usr/data/opencreator"}
INSTALL_STATE=$STATE_DIR/install.json
INSTALLER_VERSION=0.2.3
INSTALLER_RELEASE="Public Beta 0.2.3"
MIN_FREE_KB=${OC_MIN_FREE_KB:-262144}
BACKUP_FOLDERS="usr/prog/PROGRAM/software/firmwareExe usr/prog/moonraker usr/data/opencreator
usr/data/mainsail usr/data/fluidd usr/data/nginx usr/prog/c5-tunnel-socat
usr/prog/logo.jpeg usr/prog/app_startup.sh usr/data/firmwareRes/camera/jpeg"
# Everything a full rollback replaces, saved first as rollback-<date>: not
# opencreator-<date>, which Restore backup would take for a whole backup.
ROLLBACK_FOLDERS="usr/prog/klipper usr/data/config usr/prog/modules/8821cu.ko usr/prog/bin
usr/prog/etc usr/prog/PROGRAM/control usr/prog/PROGRAM/software usr/prog/logo.jpeg
usr/data/opencreator/mcu-flash-pending usr/data/opencreator/mcu-firmware.commit
usr/prog/app_startup.sh"
# Stock timelapse frames: already JPEG, and they can be large
NO_GZIP_FOLDERS="usr/data/firmwareRes/camera/jpeg"

# Other custom firmware OpenCreator replaces, and the old Moonraker copies
# left in /usr/prog/moonraker (moonraker-old, moonraker-env-old, numbered or
# not): backed up, then removed.
FOREIGN_FOLDERS="usr/data/zmod usr/data/.mod usr/data/anvil"
# A new install needs this much free on /usr/data (updates and config changes don't).
NEW_INSTALL_MIN_KB=${OC_NEW_INSTALL_MIN_KB:-2097152}

stage() { printf 'STAGE %s\n' "$*"; }
warn() { printf 'WARN %s\n' "$*"; }
progress() { printf 'PROGRESS %s %s\n' "$1" "$2"; }
DIE_MSG=
die() { DIE_MSG=$*; printf 'ERROR %s\n' "$*"; exit 1; }
STARTUP_RECOVERY_MODE=auto
ensure_app_startup() {
    /bin/sh "$PAYLOAD/common/recover-app-startup.sh" "$STARTUP_RECOVERY_MODE" ||
        die "could not recover app_startup.sh"
}
# Sets MACHINE/PID from the stock boot script, which declares exactly
# one of the two supported pairs. OC_MACHINE/OC_PID override it.
detect_model() {
    ensure_app_startup
    MACHINE=${OC_MACHINE:-}
    PID=${OC_PID:-}
    if [ -z "$MACHINE" ]; then
        for f in "$DEMO_ROOT/usr/prog/app_startup.sh" \
                 "$DEMO_ROOT/usr/prog/app_startup.sh.opencreator-legacy" \
                 "$DEMO_ROOT/usr/prog/PROGRAM/runFirmwareExe.sh"; do
            [ -r "$f" ] || continue
            MACHINE=$(sed -n 's/^[[:space:]]*MACHINE=\([A-Za-z0-9]*\).*/\1/p' "$f" | head -n 1)
            PID=$(sed -n 's/^[[:space:]]*PID=\([0-9]*\).*/\1/p' "$f" | head -n 1)
            [ -n "$MACHINE" ] && break
        done
    fi
    if [ -z "$MACHINE" ] && [ -n "$DEMO_ROOT" ]; then
        MACHINE=Creator5Pro
        PID=0029
    fi
    case "$MACHINE:$PID" in
        Creator5Pro:0029|Creator5:0028) return 0 ;;
    esac
    MACHINE=unknown
    PID=unknown
    return 1
}
# Sets KERNEL_PACKAGE to the running kernel's package and NAN_ADDR to its
# legacy-NaN switch (as in 01-fixnan.sh). The kernel is recognised by its
# build banner: after a FlashForge update /usr/prog/PROGRAM/kernel/ can hold
# the old package too, and writing the old package's address flips another
# byte of the running kernel. An unknown banner falls back to the newest
# package folder. OC_KERNEL_PACKAGE overrides it, and demo installs default to
# 2.0.7 (FlashForge 1.9.9).
running_kernel() {
    case "$(cat "$DEMO_ROOT/proc/version" 2>/dev/null)" in
        *"#1 SMP PREEMPT Wed Sep 16 09:24:52 CST 2026"*) echo 2.0.8 ;;
        *"#6 SMP PREEMPT Tue Aug 25 10:37:57 CST 2026"*) echo 2.0.7 ;;
        *"#156 SMP PREEMPT Mon Jul 20 22:18:57 PDT 2026"*) echo 2.0.6 ;;
        *"#126 SMP PREEMPT Mon Oct 28 18:48:28 PDT 2024"*) echo 2.0.1 ;;
        *) ls "$DEMO_ROOT/usr/prog/PROGRAM/kernel/" 2>/dev/null | sort | tail -n 1 ;;
    esac
}
kernel_supported() {
    KERNEL_PACKAGE=${OC_KERNEL_PACKAGE:-$(running_kernel)}
    if [ -z "$KERNEL_PACKAGE" ] && [ -n "$DEMO_ROOT" ]; then KERNEL_PACKAGE=2.0.7; fi
    case "$KERNEL_PACKAGE" in
        2.0.1|2.0.2|2.0.3|2.0.4|2.0.5|2.0.6) NAN_ADDR=0x00a130d1 ;;
        2.0.7) NAN_ADDR=0x00B330D1 ;;
        2.0.8) NAN_ADDR=0x00B030D1 ;;
        *) KERNEL_PACKAGE=${KERNEL_PACKAGE:-unknown}; NAN_ADDR=; return 1 ;;
    esac
}
free_kb() {
    df -kP "$1" 2>/dev/null | awk 'NR == 2 { print $4 }'
}
preflight() {
    data_dir=$DEMO_ROOT/usr/data
    [ -d "$data_dir" ] || data_dir=${DEMO_ROOT:-/}
    avail=$(free_kb "$data_dir")
    if [ -n "$avail" ] && [ "$avail" -lt "$MIN_FREE_KB" ]; then
        warn "Low space on /usr/data: $((avail / 1024)) MB free, $((MIN_FREE_KB / 1024)) MB recommended"
    fi
    if [ ! -d "$BACKUP_ROOT" ]; then
        warn "Backup destination missing: $BACKUP_ROOT"
    elif [ ! -w "$BACKUP_ROOT" ]; then
        warn "Backup destination is not writable: $BACKUP_ROOT"
    else
        avail=$(free_kb "$BACKUP_ROOT")
        if [ -n "$avail" ] && [ "$avail" -lt "$MIN_FREE_KB" ]; then
            warn "Low space on backup drive: $((avail / 1024)) MB free"
        fi
    fi
    for m in soc tunnel; do
        set -- "$PAYLOAD/installers/$m"/*.sh
        [ -f "$1" ] || warn "No $m installer scripts in payload"
    done
}
# Everything an install needs is downloaded; demo installs count as online.
online() {
    [ -n "$DEMO_ROOT" ] && return 0
    ping -c1 -W3 github.com >/dev/null 2>&1 || ping -c1 -W3 1.1.1.1 >/dev/null 2>&1
}
require_online() {
    online || die "No internet connection. Connect the printer to Wi-Fi and try again; nothing was changed"
}

# Wi-Fi through FlashForge's own wpa_supplicant (control socket, update_config).
WPA_CONF=/usr/prog/wifi/wpa_supplicant.conf
wpa() { wpa_cli -i wlan0 "$@"; }
wifi_up() {
    [ -e /sys/class/net/wlan0 ] || die "No Wi-Fi adapter found"
    ifconfig wlan0 up 2>/dev/null
    if ! pidof wpa_supplicant >/dev/null; then
        wpa_supplicant -Dnl80211 -iwlan0 -c"$WPA_CONF" -B || die "Cannot start Wi-Fi"
        sleep 2
    fi
    pidof udhcpc >/dev/null || udhcpc -i wlan0 -b >/dev/null 2>&1
}
# WIFI <signal dBm> <secured 0|1> <ssid>, strongest first, one line per SSID.
wifi_scan() {
    wifi_up
    stage "Scanning for Wi-Fi networks"
    current=$(wpa status 2>/dev/null | sed -n 's/^ssid=//p' | head -n 1)
    [ -z "$current" ] || printf 'WIFINOW %s\n' "$current"
    wpa scan >/dev/null
    sleep 4
    # Hidden networks show up as an empty SSID or as \x00 escapes.
    wpa scan_results | awk -F'\t' 'NR > 1 && $5 ~ /[[:graph:]]/ && index($5, "\\x00") == 0 {
            secured = ($4 ~ /WPA|WEP|RSN/) ? 1 : 0
            if (!($5 in best) || $3 > best[$5]) { best[$5] = $3; sec[$5] = secured }
        }
        END { for (s in best) printf "WIFI %d %d %s\n", best[s], sec[s], s }' |
        sort -k2,2nr | head -n 15
}
# OC_WIFI_SSID / OC_WIFI_PSK (empty for an open network). Saved to the config
# only once it connects; a failure reloads the saved config.
wifi_connect() {
    ssid=${OC_WIFI_SSID:?}
    psk=${OC_WIFI_PSK:-}
    if [ -n "$psk" ] && { [ ${#psk} -lt 8 ] || [ ${#psk} -gt 63 ]; }; then
        die "Wi-Fi passwords are 8 to 63 characters"
    fi
    wifi_up
    stage "Connecting to $ssid"
    id=$(wpa add_network | tail -n 1) || true
    case "$id" in *[!0-9]*|'') die "Cannot add the Wi-Fi network" ;; esac
    # Quoted: wpa_supplicant reads up to the last quote, so spaces, quotes
    # and UTF-8 in the name are fine (busybox od can't make hex here).
    ok=$(wpa set_network "$id" ssid "\"$ssid\"") || true
    if [ -n "$psk" ]; then
        ok="$ok $(wpa set_network "$id" psk "\"$psk\"" || true)"
    else
        ok="$ok $(wpa set_network "$id" key_mgmt NONE || true)"
    fi
    if [ "$(echo $ok)" != "OK OK" ]; then
        wpa remove_network "$id" >/dev/null 2>&1
        die "Cannot set up $ssid (wpa_cli: $(echo $ok))"
    fi
    wpa select_network "$id" >/dev/null
    i=0
    until wpa status | grep -q '^wpa_state=COMPLETED' || [ $i -ge 30 ]; do
        sleep 1; i=$((i + 1))
    done
    if ! wpa status | grep -q '^wpa_state=COMPLETED'; then
        wpa reconfigure >/dev/null
        die "Could not join $ssid. Check the password and try again"
    fi
    stage "Joined $ssid; getting an address"
    udhcpc -i wlan0 -n -q -t 10 >/dev/null 2>&1 || true
    i=0
    until online || [ $i -ge 15 ]; do sleep 2; i=$((i + 1)); done
    online || { wpa reconfigure >/dev/null; die "Joined $ssid but there is no internet through it"; }
    wpa save_config >/dev/null || warn "Connected, but the Wi-Fi settings could not be saved"
    set_clock
    stage "Connected to $ssid"
}
# The clock is wrong after a boot without network, and HTTPS downloads fail
# on a wrong date. common/install-helpers.sh has the fallbacks.
set_clock() {
    stage "Setting the clock"
    ( . "$PAYLOAD/common/install-helpers.sh" && oc_set_clock ) || true
}
# FlashForge firmware version: app_startup.sh runs the highest numbered
# folder in software/. OC_FF_VERSION overrides it; demo installs count as 1.9.9.
detect_ff_version() {
    FF_VERSION=${OC_FF_VERSION:-}
    [ -z "$FF_VERSION" ] || return 0
    for dir in "$DEMO_ROOT"/usr/prog/PROGRAM/software/[0-9]*/; do
        [ -d "$dir" ] && basename "$dir"
    done | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1 > "${TMPDIR:-/tmp}/oc-ffver.$$"
    FF_VERSION=$(cat "${TMPDIR:-/tmp}/oc-ffver.$$"); rm -f "${TMPDIR:-/tmp}/oc-ffver.$$"
    [ -n "$FF_VERSION" ] || { [ -n "$DEMO_ROOT" ] && FF_VERSION=1.9.9; } || FF_VERSION=unknown
}
foreign_name() {
    case "$1" in
        usr/data/zmod|usr/data/.mod) echo ZMod ;;
        usr/data/anvil) echo Reforge ;;
        usr/prog/moonraker/*) echo Moonraker ;;
    esac
}
# The foreign folders present on this printer, one per line.
foreign_folders() {
    for folder in $FOREIGN_FOLDERS; do
        [ ! -e "$DEMO_ROOT/$folder" ] || echo "$folder"
    done
    for dir in "$DEMO_ROOT"/usr/prog/moonraker/moonraker-old* \
               "$DEMO_ROOT"/usr/prog/moonraker/moonraker-env-old*; do
        [ ! -e "$dir" ] || echo "${dir#"$DEMO_ROOT"/}"
    done
}
# Old FlashForge versions in /usr/prog/PROGRAM, one per line: leftover
# update archives (*.tar.xz), and every version folder of software, library
# and control but the newest, which is the one the stock startup runs.
# Kernel folders stay; the installer reads the kernel package from them.
old_ff_versions() {
    for kind in kernel library software control; do
        dir=$DEMO_ROOT/usr/prog/PROGRAM/$kind
        for f in "$dir"/*.tar.xz; do
            [ ! -f "$f" ] || echo "${f#"$DEMO_ROOT"/}"
        done
        [ "$kind" != kernel ] || continue
        newest=$(for d in "$dir"/[0-9]*/; do [ -d "$d" ] && basename "$d"; done |
            sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)
        for d in "$dir"/[0-9]*/; do
            [ -d "$d" ] && [ "$(basename "$d")" != "$newest" ] || continue
            d=${d%/}
            echo "${d#"$DEMO_ROOT"/}"
        done
    done
}
# Free KB on /usr/data, counting what removing ZMod/Reforge frees up.
usable_kb() {
    data_dir=$DEMO_ROOT/usr/data
    [ -d "$data_dir" ] || data_dir=${DEMO_ROOT:-/}
    kb=$(free_kb "$data_dir")
    [ -n "$kb" ] || return 1
    for folder in $(foreign_folders); do
        used=$(du -sk "$DEMO_ROOT/$folder" 2>/dev/null | awk '{print $1}')
        kb=$((kb + ${used:-0}))
    done
    echo "$kb"
}
# Only a new install (no install record) is held to NEW_INSTALL_MIN_KB.
space_ok() {
    [ -f "$INSTALL_STATE" ] && return 0
    usable=$(usable_kb) || return 0
    [ "$usable" -ge "$NEW_INSTALL_MIN_KB" ]
}
remove_foreign() {
    for old in $(old_ff_versions); do
        case $old in
            usr/prog/PROGRAM/?*/?*) ;;
            *) die "refusing to remove unexpected path /$old" ;;
        esac
        stage "Removing the old FlashForge version /$old"
        rm -rf "$DEMO_ROOT/$old" || die "could not remove /$old"
    done
    for folder in $(foreign_folders); do
        case $folder in
            usr/prog/moonraker/*) stage "Removing the old Moonraker copy /$folder" ;;
            *) stage "Removing the previous $(foreign_name "$folder") install (/$folder)" ;;
        esac
        rm -rf "$DEMO_ROOT/$folder" || die "could not remove /$folder"
    done
}
latest_backup() {
    LATEST_BACKUP=
    if [ -f "$INSTALL_STATE" ]; then
        recorded=$(sed -n 's/^  "backup": "\([^"]*\)",$/\1/p' "$INSTALL_STATE" | head -n 1)
        if [ -n "$recorded" ] && [ -d "$recorded" ]; then LATEST_BACKUP=$recorded; fi
    fi
    if [ -z "$LATEST_BACKUP" ] && [ -d "$BACKUP_ROOT" ]; then
        for dir in "$BACKUP_ROOT"/opencreator-*; do
            if [ -d "$dir" ]; then LATEST_BACKUP=$dir; fi
        done
    fi
    [ -n "$LATEST_BACKUP" ]
}
# Stock firmwareExe on a printer that has had OpenCreator: a rollback or a
# FlashForge update. Either can leave FlashForge's firmware on the MCUs.
reverted_to_stock() {
    fe=$DEMO_ROOT/usr/prog/PROGRAM/software/firmwareExe
    [ -f "$fe" ] && [ "$(dd if="$fe" bs=1 skip=1 count=3 2>/dev/null)" = ELF ] &&
        { [ -f "$INSTALL_STATE" ] || [ -f "$INSTALL_STATE.rolled-back" ] ||
          [ -f "$STATE_DIR/firmwareExe.stock" ]; }
}
# Some Creator 5 units have 512 MB, some 256 MB (MemTotal about 470 MB
# or 225 MB). HelixScreen may use up to 60 MB more than GrumpyScreen during
# memory-heavy tasks, which a
# 256 MB unit running Klipper and Moonraker can barely spare: the app warns
# (NOHELIX) and asks again, but installs it when the user insists.
HELIX_MIN_KB=393216
mem_kb() {
    [ -z "${OC_MEM_KB:-}" ] || { echo "$OC_MEM_KB"; return; }
    awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo 2>/dev/null
}
helix_ok() {
    kb=$(mem_kb)
    [ -z "$kb" ] || [ "$kb" -ge "$HELIX_MIN_KB" ]
}
# HelixScreen on a 256 MB unit: allowed (the app warned and the user insisted,
# or an earlier install recorded it), but noted in the log.
# Tunneled, Klipper and Moonraker run on the SBC, so HelixScreen fits in 256 MB.
gate_helix() {
    if [ "$TOUCHSCREEN" = helix ] && [ "$MODE" = soc ] && ! helix_ok; then
        warn "HelixScreen on a $(($(mem_kb) / 1024)) MB printer: not recommended; it may run the printer out of memory."
    fi
}
# A bigger eMMC than stock (the 256 MB units seen so far have 64 GB) still carries the
# stock partition table, made for FlashForge's 8 GB eMMC: the rest is
# unallocated. At the end of an install, EMMC <disk GB> <unallocated GB> tells
# the app, which asks; "emmc-expand" then grows /usr/data (userdata, the last
# partition) to the end of the eMMC with common/emmc_expand.py, the
# emmc-expand plugin's script. Never without the user saying so.
EMMC_MIN_SECTORS=15625000   # 8 GB; FlashForge's eMMC is 15.3 million sectors
stock_python() {
    LD_LIBRARY_PATH=/usr/prog/Python-3.8.2/lib:/usr/prog/openssl-1.0.2d/lib:/usr/prog/libffi-3.4.4/lib \
        /usr/prog/Python-3.8.2/bin/python3 "$@"
}
emmc_offer() {
    [ -z "$DEMO_ROOT" ] || return 0
    dev=$(awk '$2 == "/usr/data" { d = $1 } END { print d }' /proc/mounts)
    sys=/sys/class/block/${dev##*/}
    [ -n "$dev" ] && [ -f "$sys/partition" ] || return 0
    disk=$(basename "$(dirname "$(readlink -f "$sys")")")
    disk_sectors=$(cat "/sys/class/block/$disk/size" 2>/dev/null) || return 0
    [ "$disk_sectors" -gt "$EMMC_MIN_SECTORS" ] || return 0
    end=$(($(cat "$sys/start") + $(cat "$sys/size")))
    # Its check changes nothing; "would grow" only on a layout it can expand.
    stock_python "$PAYLOAD/common/emmc_expand.py" 2>&1 | grep -q '^emmc-expand: would grow' || return 0
    stage "eMMC: $((disk_sectors / 1953125)) GB, $(((disk_sectors - end) / 1953125)) GB of it unallocated"
    printf 'EMMC %s %s\n' "$((disk_sectors / 1953125))" "$(((disk_sectors - end) / 1953125))"
}
emmc_expand() {
    [ -z "$DEMO_ROOT" ] || die "the eMMC isn't expanded in the demo"
    [ "$(id -u)" -eq 0 ] || die "expanding the eMMC requires root"
    progress 0 1
    stage "Expanding /usr/data onto the whole eMMC. Do not power off."
    { stock_python "$PAYLOAD/common/emmc_expand.py" --expand 2>&1; echo $? > /tmp/oc-emmc.rc; } |
        tee /tmp/oc-emmc.log | sed 's/^emmc-expand: /STAGE /'
    rc=$(cat /tmp/oc-emmc.rc 2>/dev/null || echo 1)
    rm -f /tmp/oc-emmc.rc
    sync
    [ "$rc" = 0 ] || die "eMMC expansion failed; see the log. /usr/data was left as the log says"
    progress 1 1
    # The kernel wouldn't take the new size while /usr/data is mounted: the
    # table is written, and the next boot reads it. A one-shot startup script
    # grows the filesystem then (online, as here) and removes itself.
    if grep -q 'reboot the printer to finish' /tmp/oc-emmc.log; then
        dev=$(awk '$2 == "/usr/data" { d = $1 } END { print d }' /proc/mounts)
        hook=/usr/data/opencreator/startup/scripts/00-emmc-resize.sh
        mkdir -p "${hook%/*}" /usr/data/logs
        cat > "$hook" <<EOF
#!/bin/sh
# Written by the OpenCreator installer: /usr/data's partition was grown onto
# the whole eMMC; this grows its filesystem to match, then removes itself.
if /sbin/resize2fs $dev >> /usr/data/logs/oc-emmc-resize.log 2>&1; then
    rm -f "\$0"
fi
EOF
        chmod 755 "$hook"
        sync
        printf 'EMMCREBOOT\n'
        stage "Partition table updated; /usr/data grows to the whole eMMC at the next start"
    else
        stage "eMMC expansion complete"
    fi
}
check() {
    printf 'VERSION %s\n' "$INSTALLER_VERSION"
    printf 'RELEASE %s\n' "$INSTALLER_RELEASE"
    if detect_model; then
        printf 'MODEL %s %s\n' "$MACHINE" "$PID"
    else
        printf 'MODEL unknown unknown\n'
        warn "Printer model not detected (expected Creator5 or Creator5Pro in /usr/prog/app_startup.sh)"
    fi
    if kernel_supported; then
        printf 'KERNEL OK %s\n' "$KERNEL_PACKAGE"
    else
        printf 'KERNEL MISMATCH %s\n' "$KERNEL_PACKAGE"
    fi
    # MCU firmware on the drive for this model, and what the boards last got.
    # The newest build wins, the same pick as common/flash-mcu-firmware.sh.
    manifest=$(for m in "$PAYLOAD/mcu-firmware/${MACHINE:-none}"-*.tgz.manifest.json; do
        [ -f "$m" ] && [ -f "${m%.manifest.json}" ] || continue
        built=$(sed -n 's/.*"build_timestamp_utc": *"\([^"]*\)".*/\1/p' "$m" | head -n 1)
        echo "${built:-0} $m"
    done | sort | tail -n 1)
    mcu=none
    [ -z "$manifest" ] ||
        mcu=$(sed -n 's/.*"commit": *"\([0-9a-f]\{7,40\}\)".*/\1/p' "${manifest#* }" | head -n 1)
    flashed=$(head -n 1 "$STATE_DIR/mcu-firmware.commit" 2>/dev/null) || flashed=
    flashed=${flashed:-none}
    printf 'MCU %s %s\n' "${mcu:-none}" "$flashed"
    if [ -f "$INSTALL_STATE" ]; then
        previous_version=$(sed -n 's/^  "installer_version": "\([^"]*\)",$/\1/p' "$INSTALL_STATE" | head -n 1)
        previous_mode=$(sed -n 's/^  "mode": "\([^"]*\)",$/\1/p' "$INSTALL_STATE" | head -n 1)
        previous_web=$(sed -n 's/^  "web_ui": "\([^"]*\)",$/\1/p' "$INSTALL_STATE" | head -n 1)
        previous_touch=$(sed -n 's/^  "touchscreen": "\([^"]*\)",$/\1/p' "$INSTALL_STATE" | head -n 1)
        stage "Previous OpenCreator $previous_version: $previous_mode, $previous_web, touchscreen $previous_touch"
        printf 'PREVIOUS %s %s %s %s\n' "${previous_version:-?}" "${previous_mode:-?}" \
            "${previous_web:-?}" "${previous_touch:-?}"
    else
        stage "No prior OpenCreator install record"
    fi
    preflight
    kb=$(mem_kb)
    [ -z "$kb" ] || printf 'MEMORY %s\n' "$((kb / 1024))"
    # The printer's whole eMMC, rounded: 8 GB (7.65 or 8 GB units) or 64 GB. The app shows it
    # beside the RAM size; EMMC below is the unallocated space, and only when there is some.
    emmc_disk=$(cat /sys/class/block/mmcblk0/size 2>/dev/null) || emmc_disk=
    [ -z "$emmc_disk" ] || printf 'EMMCDISK %s\n' "$(((emmc_disk + 976562) / 1953125))"
    helix_ok || printf 'NOHELIX\n'
    if online; then printf 'NETWORK OK\n'; else printf 'NETWORK DOWN\n'; fi
    warned=
    for folder in $(foreign_folders); do
        name=$(foreign_name "$folder")
        case " $warned " in *" $name "*) continue ;; esac
        warned="$warned $name"
        if [ "$name" = Moonraker ]; then
            warn "Old Moonraker copies found in /usr/prog/moonraker! These will be backed up and removed!"
        else
            warn "Previous $name install detected! This will be backed up and removed!"
        fi
    done
    detect_ff_version
    printf 'FIRMWARE %s\n' "$FF_VERSION"
    if ! space_ok; then
        printf 'SPACE LOW %s\n' "$(($(usable_kb) / 1024))"
        warn "Only $(($(usable_kb) / 1024)) MB free on the printer (/usr/data). A new install needs 2 GB free: free up space first. Updates and config changes still work."
    fi
    if latest_backup; then printf 'BACKUP %s\n' "$LATEST_BACKUP"; fi
    # The LoopScript launcher is a shell script; stock firmwareExe is ELF.
    fe=$DEMO_ROOT/usr/prog/PROGRAM/software/firmwareExe
    if [ -f "$fe" ] && [ "$(dd if="$fe" bs=1 skip=1 count=3 2>/dev/null)" != ELF ] &&
        stock=$(stock_firmware_exe); then
        printf 'STOCK %s\n' "$stock"
    fi
    # Stock firmwareExe on a printer that has had OpenCreator (a rollback or a
    # FlashForge update): an update wouldn't bring the launcher back, so the
    # app sends this to a full install. After PREVIOUS, which this overrides.
    if reverted_to_stock; then
        printf 'REVERTED\n'
        warn "firmwareExe is back to stock, so OpenCreator is not running. Continuing will reinstall OpenCreator."
    fi
}
# One folder into the backup drive (the USB stick). Compressed as it is read
# (the printer's busybox tar has no -z), so no uncompressed copy ever has to
# fit on the stick; a stick that fills up says so instead of tar's
# "Wrote only 4096 of 10240 bytes", and leaves no half-written archive.
backup_one() {
    folder=$1 out=$2 gz=$3
    if [ "$gz" = 1 ] && command -v gzip >/dev/null 2>&1; then
        file=$out.tar.gz
        rm -f "$out.rc"
        { tar -C "${DEMO_ROOT:-/}" -cf - "$folder"; echo $? > "$out.rc"; } | gzip -c > "$file.tmp"
        rc=$?
        [ "$rc" = 0 ] && rc=$(cat "$out.rc" 2>/dev/null || echo 1)
        rm -f "$out.rc"
    else
        file=$out.tar
        tar -C "${DEMO_ROOT:-/}" -cf "$file.tmp" "$folder"
        rc=$?
    fi
    if [ "$rc" != 0 ]; then
        rm -f "$file.tmp"
        size=$(du -sk "$DEMO_ROOT/$folder" 2>/dev/null | awk '{ print $1 }')
        avail=$(free_kb "${out%/*}")
        if [ -n "$avail" ] && [ "$avail" -lt 102400 ]; then
            die "backup failed: the USB drive is full ($((avail / 1024)) MB free; /$folder is $((${size:-0} / 1024)) MB before compression). Free up space on it (older backups are in its opencreator/backups folder) or use a bigger drive"
        fi
        die "backup failed: /$folder"
    fi
    mv "$file.tmp" "$file" || die "backup failed: /$folder"
}
backup_folders() {  # backup_folders [FOLDERS [NAME]]
    [ -n "$DEMO_ROOT" ] || [ "$(id -u)" -eq 0 ] || die "backup requires root"
    [ -d "$BACKUP_ROOT" ] || die "backup destination missing: $BACKUP_ROOT"
    [ -w "$BACKUP_ROOT" ] || die "backup destination is not writable"
    case "$BACKUP_ROOT" in
        /*) ;;
        *) die "backup destination must be absolute" ;;
    esac
    BACKUP_ROOT=$(readlink -f "$BACKUP_ROOT") || die "cannot resolve backup destination"
    case "$BACKUP_ROOT" in
        /usr/prog/PROGRAM|/usr/prog/PROGRAM/*|/usr/prog/moonraker|/usr/prog/moonraker/*|\
/usr/data/opencreator|/usr/data/opencreator/*|/usr/data/mainsail|/usr/data/mainsail/*|\
/usr/data/fluidd|/usr/data/fluidd/*|/usr/data/nginx|/usr/data/nginx/*|\
/usr/prog/c5-tunnel-socat|/usr/prog/c5-tunnel-socat/*)
            die "backup destination cannot be inside a source directory" ;;
        *[!A-Za-z0-9_./-]*) die "backup path contains unsupported characters" ;;
    esac
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    target=$BACKUP_ROOT/${2:-opencreator}-$stamp-$$
    mkdir "$target" || die "cannot create backup directory"
    : > "$target/absent.list"
    ensure_app_startup
    # Old Moonraker copies are already inside the usr/prog/moonraker archive.
    for folder in ${1:-$BACKUP_FOLDERS $(foreign_folders | grep -v '^usr/prog/moonraker/') $(old_ff_versions)}; do
        if [ -e "$DEMO_ROOT/$folder" ]; then
            name=$(printf '%s' "$folder" | tr / _)
            case " $NO_GZIP_FOLDERS " in
                *" $folder "*)
                    size=$(du -sk "$DEMO_ROOT/$folder" 2>/dev/null | awk '{ print $1 }')
                    avail=$(free_kb "$target")
                    if [ -n "$size" ] && [ -n "$avail" ] && [ $((size + 10240)) -gt "$avail" ]; then
                        warn "Not enough space on the backup drive for /$folder ($((size / 1024)) MB); skipping it"
                        continue
                    fi
                    gz=0 ;;
                *) gz=1 ;;
            esac
            stage "Backing up /$folder"
            backup_one "$folder" "$target/$name" "$gz"
        else
            stage "Not present, skipping /$folder"
            case "$folder" in
                usr/prog/app_startup.sh) ;;
                *) printf '%s\n' "$folder" >> "$target/absent.list" ;;
            esac
        fi
    done
    BACKUP_TARGET=$target
    stage "Backup complete: $BACKUP_TARGET"
}
# Faster storage while installing: the eMMC at 100 MHz instead of FlashForge's
# 25 MHz (payload/common/emmc_clock.py; it stays until the next boot, where
# OpenCreator raises it again), and /usr/data and /usr/prog without the
# stock "sync" mount option, which makes every write of an opkg or pip
# install wait for the flash. The option comes back when the installer
# exits, however it exits.
fast_storage() {
    [ -z "$DEMO_ROOT" ] || return 0
    PY=/usr/prog/Python-3.8.2
    LD_LIBRARY_PATH=$PY/lib:/usr/prog/openssl-1.0.2d/lib:/usr/prog/libffi-3.4.4/lib \
        "$PY/bin/python3" "$PAYLOAD/common/emmc_clock.py" 2>&1 | sed 's/^/STAGE /' || true
    trap 'mount -o remount,sync /usr/data; mount -o remount,sync /usr/prog; sync' EXIT
    mount -o remount,async /usr/data && mount -o remount,async /usr/prog ||
        warn "cannot remount without sync; installing at the normal speed"
}
install_payload() {
    [ -n "$DEMO_ROOT" ] || [ "$(id -u)" -eq 0 ] || die "installation requires root"
    case "$MODE" in soc|tunnel) ;; *) die "invalid install mode" ;; esac
    case "$WEB" in mainsail|fluidd|none) ;; *) die "invalid web UI" ;; esac
    case "$TOUCHSCREEN" in happy|yes|helix|no) ;; *) die "invalid touchscreen choice" ;; esac
    gate_helix
    [ "$MODE" != tunnel ] || [ "$WEB" = none ] || die "tunnel mode must skip web UI"
    [ "$MODE" != soc ] || [ "$WEB" != none ] || die "SoC mode requires a web UI"
    detect_model || die "unsupported or undetected printer model"
    stage "Detected $MACHINE (PID $PID)"
    # Over an existing install the steps update in place and keep user files
    # and custom configs; the web UIs are left to Moonraker's update manager.
    UPDATE=0
    [ ! -f "$INSTALL_STATE" ] || UPDATE=1
    missing_tools=
    for tool in tar gzip gunzip md5sum sed grep awk find mktemp wget dd; do
        command -v "$tool" >/dev/null 2>&1 || missing_tools="$missing_tools $tool"
    done
    [ -z "$missing_tools" ] || die "the printer is missing:$missing_tools; nothing was changed"
    kernel_supported || die "unsupported FlashForge kernel package $KERNEL_PACKAGE (legacy NaN address unknown)"
    space_ok || die "only $(($(usable_kb) / 1024)) MB free on /usr/data; a new install needs $((NEW_INSTALL_MIN_KB / 1024)) MB. Nothing was changed"
    stage "Kernel package $KERNEL_PACKAGE"
    fast_storage
    scripts=$PAYLOAD/installers/$MODE
    [ -d "$scripts" ] || die "install scripts missing: $scripts"
    found=0
    total=2
    for script in "$scripts"/*.sh; do
        [ -f "$script" ] || continue
        found=1
        total=$((total + 1))
        [ ! -L "$script" ] || die "symlinked installer refused: $script"
    done
    [ "$found" -eq 1 ] || die "no installer scripts in $scripts"
    progress 0 "$total"
    if [ "${OC_SKIP_BACKUP:-0}" = 1 ]; then
        stage "Skipping the backup (Install without backup)"
        # ZMod/Reforge, old Moonraker copies and old FlashForge versions are
        # still archived before they are removed.
        foreign="$(foreign_folders) $(old_ff_versions)"
        [ -z "${foreign# }" ] || backup_folders "$foreign"
        # Payload steps still keep small "previous" copies here.
        BACKUP_TARGET=$STATE_DIR/no-backup
        mkdir -p "$BACKUP_TARGET"
        RECORDED_BACKUP=none
    else
        backup_folders
        RECORDED_BACKUP=$BACKUP_TARGET
    fi
    remove_foreign
    # Back from stock: the boards' firmware is unknown, so the MCU step
    # flashes them whatever its marker says.
    if reverted_to_stock; then
        stage "Coming back from stock: the MCUs will be flashed"
        rm -f "$STATE_DIR/mcu-firmware.commit"
    fi
    n=1
    progress "$n" "$total"
    for script in "$scripts"/*.sh; do
        [ -f "$script" ] || continue
        n=$((n + 1))
        stage "Running ${script##*/}"
        OC_PAYLOAD="$PAYLOAD" OC_MODE="$MODE" OC_WEB_UI="$WEB" \
            OC_TOUCHSCREEN="$TOUCHSCREEN" OC_MACHINE="$MACHINE" OC_PID="$PID" \
            OC_KERNEL_PACKAGE="$KERNEL_PACKAGE" OC_NAN_ADDR="$NAN_ADDR" \
            OC_BACKUP="$BACKUP_TARGET" OC_UPDATE="$UPDATE" OC_KEEP_WEB="$UPDATE" \
            /bin/sh "$script" || { ensure_app_startup; die "failed: ${script##*/}"; }
        # The Entware step may just have installed or repaired it: on a new
        # printer /opt/bin didn't exist when install.sh started
        use_entware
        # Remember activation even if a later step loses the launcher source.
        if [ "$STARTUP_RECOVERY_MODE" = auto ] &&
            cmp -s "$DEMO_ROOT/usr/prog/PROGRAM/software/firmwareExe" \
                "$DEMO_ROOT/usr/data/opencreator/firmware/firmwareExe"; then
            startup_magic=$(dd if="$DEMO_ROOT/usr/prog/PROGRAM/software/firmwareExe" \
                bs=1 skip=1 count=3 2>/dev/null) || die "cannot inspect the active firmware launcher"
            [ "$startup_magic" = ELF ] || STARTUP_RECOVERY_MODE=opencreator
        fi
        ensure_app_startup
        progress "$n" "$total"
    done
    ensure_app_startup
    [ -f "$DEMO_ROOT/usr/prog/app_startup.sh" ] &&
        [ -x "$DEMO_ROOT/usr/prog/app_startup.sh" ] ||
        die "critical boot script missing or not executable after installation"
    write_state
    progress "$total" "$total"
    stage "OpenCreator installation complete"
    emmc_offer
}
# Restores the newest backup. Archives may be rooted at / (backup_folders)
# or (older installers) at the folder's parent, so check the first entry.
unpack() {
    case "$1" in
        *.gz) gunzip -c "$1" ;;
        *) cat "$1" ;;
    esac
}
restore_backup() {
    [ -n "$DEMO_ROOT" ] || [ "$(id -u)" -eq 0 ] || die "restore requires root"
    latest_backup || die "no OpenCreator backup found in $BACKUP_ROOT"
    case "$LATEST_BACKUP" in
        *[!A-Za-z0-9_./-]*) die "backup path contains unsupported characters" ;;
    esac
    # Select recovery for the launcher actually restored (firmwareExe is first).
    # If restore fails before that first step, recover for the current launcher.
    trap '/bin/sh "$PAYLOAD/common/recover-app-startup.sh" || echo "ERROR startup recovery failed during restore cleanup"' EXIT
    stage "Restoring from $LATEST_BACKUP"
    total=0
    for folder in $BACKUP_FOLDERS; do total=$((total + 1)); done
    n=0
    progress 0 "$total"
    for folder in $BACKUP_FOLDERS; do
        n=$((n + 1))
        archive=$LATEST_BACKUP/$(printf '%s' "$folder" | tr / _).tar
        [ -f "$archive" ] || archive=$archive.gz
        if [ -f "$archive" ]; then
            case "$archive" in
                *.gz) gunzip -t "$archive" || die "backup archive damaged: ${archive##*/}" ;;
            esac
            first=$(unpack "$archive" | tar -tf - | head -n 1) || die "backup archive unreadable: ${archive##*/}"
            case "$first" in
                usr/*) dest=${DEMO_ROOT:-/} ;;
                *) dest=$DEMO_ROOT/${folder%/*} ;;
            esac
            stage "Restoring /$folder"
            rm -rf "$DEMO_ROOT/$folder"
            mkdir -p "$dest"
            if ! unpack "$archive" | tar -C "$dest" -xf -; then
                ensure_app_startup
                die "restore failed: /$folder"
            fi
        elif grep -qx "$folder" "$LATEST_BACKUP/absent.list" 2>/dev/null; then
            case "$folder" in
                usr/prog/app_startup.sh) ;;
                *)
                    stage "Removing /$folder (absent before install)"
                    rm -rf "$DEMO_ROOT/$folder"
                    ;;
            esac
        fi
        ensure_app_startup
        progress "$n" "$total"
    done
    # Old FlashForge versions the install removed (archives rooted at /)
    for archive in "$LATEST_BACKUP"/usr_prog_PROGRAM_*.tar*; do
        [ -f "$archive" ] || continue
        case "${archive##*/}" in usr_prog_PROGRAM_software_firmwareExe.tar*) continue ;; esac
        stage "Restoring ${archive##*/}"
        unpack "$archive" | tar -C "${DEMO_ROOT:-/}" -xf - || die "restore failed: ${archive##*/}"
    done
    rm -f "$INSTALL_STATE"
    ensure_app_startup
    if [ ! -f "$DEMO_ROOT/usr/prog/app_startup.sh" ]; then
        die "critical boot script missing after restore: /usr/prog/app_startup.sh"
    fi
    [ -x "$DEMO_ROOT/usr/prog/app_startup.sh" ] || chmod 777 "$DEMO_ROOT/usr/prog/app_startup.sh"
    sync
    trap - EXIT
    stage "Restore complete; unplug the USB drive and power cycle the printer to start the restored stack"
}

write_state() {
    mkdir -p "$STATE_DIR"
    stage "Writing install record"
    printf '{\n  "installer_version": "%s",\n  "machine": "%s",\n  "pid": "%s",\n  "kernel_package": "%s",\n  "mode": "%s",\n  "web_ui": "%s",\n  "touchscreen": "%s",\n  "backup": "%s",\n  "installed_utc": "%s"\n}\n' \
        "$INSTALLER_VERSION" "$MACHINE" "$PID" "$KERNEL_PACKAGE" "$MODE" "$WEB" "$TOUCHSCREEN" \
        "$RECORDED_BACKUP" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$INSTALL_STATE.tmp"
    mv "$INSTALL_STATE.tmp" "$INSTALL_STATE"
    sync
}
state_value() {
    sed -n "s/^  \"$1\": \"\\([^\"]*\\)\",\$/\\1/p" "$INSTALL_STATE" | head -n 1
}
run_step() {  # run_step installers/MODE/NN-name.sh
    stage "Running ${1##*/}"
    OC_PAYLOAD="$PAYLOAD" OC_MODE="$MODE" OC_WEB_UI="$WEB" \
        OC_TOUCHSCREEN="$TOUCHSCREEN" OC_MACHINE="$MACHINE" OC_PID="$PID" \
        OC_KERNEL_PACKAGE="$KERNEL_PACKAGE" OC_NAN_ADDR="$NAN_ADDR" \
        OC_BACKUP="$BACKUP_TARGET" OC_UPDATE=1 OC_KEEP_WEB=1 /bin/sh "$PAYLOAD/$1" ||
        { ensure_app_startup; die "failed: ${1##*/}"; }
    # The Entware step may just have installed or repaired it
    use_entware
}
# Update Configs: compares the choices with the install record and only
# applies what differs. Nothing is backed up and nothing already installed
# is downloaded again.
reconfigure() {
    [ -n "$DEMO_ROOT" ] || [ "$(id -u)" -eq 0 ] || die "changing the setup requires root"
    case "$MODE" in soc|tunnel) ;; *) die "invalid install mode" ;; esac
    case "$WEB" in mainsail|fluidd|none) ;; *) die "invalid web UI" ;; esac
    case "$TOUCHSCREEN" in happy|yes|helix|no) ;; *) die "invalid touchscreen choice" ;; esac
    gate_helix
    [ "$MODE" != tunnel ] || [ "$WEB" = none ] || die "tunnel mode must skip web UI"
    [ "$MODE" != soc ] || [ "$WEB" != none ] || die "SoC mode requires a web UI"
    [ -f "$INSTALL_STATE" ] || die "no OpenCreator install record; use Recovery instead"
    detect_model || die "unsupported or undetected printer model"
    kernel_supported || die "unsupported FlashForge kernel package $KERNEL_PACKAGE"
    fast_storage
    old_mode=$(state_value mode)
    old_web=$(state_value web_ui)
    old_touch=$(state_value touchscreen)
    RECORDED_BACKUP=$(state_value backup)
    BACKUP_TARGET=$STATE_DIR/no-backup
    mkdir -p "$BACKUP_TARGET"
    OC=$DEMO_ROOT/usr/data/opencreator
    MR=$DEMO_ROOT/usr/prog/moonraker
    TUNNELED=$OC/tunneled/tunneled.sh
    GRUMPY_DIR=$DEMO_ROOT/usr/data/grumpyscreen
    HAPPY_DIR=$DEMO_ROOT/usr/data/happyscreen

    steps=
    if [ "$MODE" != "$old_mode" ]; then
        stage "Switching from $old_mode to $MODE"
        if [ "$MODE" = tunnel ]; then
            steps="installers/tunnel/01-install-entware.sh installers/tunnel/05-install-python.sh installers/tunnel/10-install-tunnel.sh"
        else
            steps="installers/soc/01-install-entware.sh installers/soc/02-install-loopscript.sh installers/soc/05-install-python.sh"
            [ -f "$OC/klipper/klipper/klippy/klippy.py" ] && [ -x "$OC/klipper/klippy-env/bin/python" ] ||
                steps="$steps installers/soc/10-install-stack.sh"
            # Tunnel installs leave FlashForge's own Moonraker in place.
            git -C "$MR/moonraker" remote get-url origin 2>/dev/null | grep -q Arksine &&
                [ -x "$MR/moonraker-env/bin/python" ] ||
                steps="$steps installers/soc/15-install-moonraker.sh"
            steps="$steps installers/soc/17-install-timelapse.sh"
            steps="$steps installers/soc/20-install-web.sh"
        fi
    elif [ "$MODE" = soc ] && [ "$WEB" != "$old_web" ]; then
        steps="installers/soc/20-install-web.sh"
    fi
    if [ "$TOUCHSCREEN" = yes ] && [ "$old_touch" != yes ]; then
        [ -f "$GRUMPY_DIR/grumpyscreen" ] ||
            steps="$steps installers/$MODE/30-install-grumpyscreen.sh"
        [ -f "$GRUMPY_DIR/grumpyscreen.cfg" ] || case " $steps " in
            *" installers/$MODE/02-install-loopscript.sh "*) ;;
            *) steps="installers/$MODE/02-install-loopscript.sh $steps" ;;
        esac
    fi
    if [ "$TOUCHSCREEN" = happy ] && [ "$old_touch" != happy ]; then
        [ -f "$HAPPY_DIR/happyscreen" ] ||
            steps="$steps installers/$MODE/32-install-happyscreen.sh"
        [ -f "$HAPPY_DIR/happyscreen.cfg" ] || case " $steps " in
            *" installers/$MODE/02-install-loopscript.sh "*) ;;
            *) steps="installers/$MODE/02-install-loopscript.sh $steps" ;;
        esac
    fi
    # 31-install-helixscreen.sh also brings HelixScreen to its newest release.
    if [ "$TOUCHSCREEN" = helix ] && [ "$old_touch" != helix ]; then
        steps="$steps installers/$MODE/31-install-helixscreen.sh"
        [ -f "$OC/startup/scripts/41-helixscreen.sh" ] || case " $steps " in
            *" installers/$MODE/02-install-loopscript.sh "*) ;;
            *) steps="installers/$MODE/02-install-loopscript.sh $steps" ;;
        esac
    fi

    total=2
    for step in $steps; do total=$((total + 1)); done
    progress 0 "$total"
    n=0
    for step in $steps; do
        run_step "$step"
        ensure_app_startup
        n=$((n + 1))
        progress "$n" "$total"
    done
    # firmwareExe starts the bridge instead of startup.sh when this is
    # executable; set every time, since 02-install-loopscript.sh resets it.
    if [ -f "$TUNNELED" ]; then
        if [ "$MODE" = tunnel ]; then chmod 755 "$TUNNELED"; else chmod 644 "$TUNNELED"; fi
    fi
    [ "$MODE" = "$old_mode" ] || stage "LoopScript now starts the $MODE setup"
    # The startup scripts only start an executable binary, and only the recorded
    # choice: failing to turn the others off here is no reason to stop.
    case $TOUCHSCREEN in
        happy) screen=HappyScreen binary=$HAPPY_DIR/happyscreen ;;
        yes) screen=GrumpyScreen binary=$GRUMPY_DIR/grumpyscreen ;;
        helix) screen=HelixScreen binary= ;;  # its step has turned it on
        *) screen= binary= ;;
    esac
    (. "$PAYLOAD/common/install-helpers.sh" && oc_screens_off "$screen") || true
    if [ "$TOUCHSCREEN" != "$old_touch" ] && [ -n "$binary" ] && [ -f "$binary" ]; then
        chmod 755 "$binary"
        stage "$screen turned on"
    fi
    ensure_app_startup
    [ -f "$DEMO_ROOT/usr/prog/app_startup.sh" ] &&
        [ -x "$DEMO_ROOT/usr/prog/app_startup.sh" ] ||
        die "critical boot script missing or not executable after configuration"
    write_state
    progress "$total" "$total"
    stage "Changes applied; unplug the USB drive and power cycle the printer to start with them"
    emmc_offer
}

# Rollback to stock: only FlashForge's firmwareExe goes back. Everything
# OpenCreator runs is started by the LoopScript firmwareExe, so the printer
# then boots as stock; OpenCreator's files stay on disk for a reinstall.
stock_firmware_exe() {
    versioned=$(ls -d "$DEMO_ROOT"/usr/prog/PROGRAM/software/[0-9]*/firmwareExe 2>/dev/null | tail -n 1)
    for f in "$STATE_DIR/firmwareExe.stock" $versioned \
        "$DEMO_ROOT/usr/prog/c5-tunnel-socat/firmwareExe.previous"; do
        if [ -f "$f" ] && [ "$(dd if="$f" bs=1 skip=1 count=3 2>/dev/null)" = ELF ]; then
            echo "$f"
            return 0
        fi
    done
    return 1
}
# OpenCreator's login banner hook lives in /etc, outside /usr/data
remove_login_hook() {
    rm -f "$DEMO_ROOT/etc/profile.d/opencreator.sh"
}
# The early boot hook stock runs at S11 (opencreator-fs firmware/driver.sh);
# FlashForge never ships one, but only ours is removed.
remove_early_hook() {
    hook=$DEMO_ROOT/usr/prog/module/driver.sh
    ! grep -q runRecovery.sh "$hook" 2>/dev/null || rm -f "$hook"
}
rollback_stock() {
    [ -n "$DEMO_ROOT" ] || [ "$(id -u)" -eq 0 ] || die "rollback requires root"
    FE=$DEMO_ROOT/usr/prog/PROGRAM/software/firmwareExe
    src=$(stock_firmware_exe) || die "no stock firmwareExe found on the printer; nothing was changed"
    progress 0 2
    stage "Restoring FlashForge's firmwareExe from $src"
    cp "$src" "$FE.new" || die "could not copy $src"
    chmod 755 "$FE.new"
    sync
    mv "$FE.new" "$FE" || die "could not replace firmwareExe"
    sync
    progress 1 2
    # Without the record the next installer run offers a fresh install.
    [ ! -f "$INSTALL_STATE" ] || mv "$INSTALL_STATE" "$INSTALL_STATE.rolled-back"
    remove_login_hook
    remove_early_hook
    sync
    progress 2 2
    stage "Rolled back to stock; unplug the USB drive and power cycle the printer to start FlashForge's firmware"
}

# Full stock rollback: nothing from backups. FlashForge's newest software and
# control packages come from the model's firmware archive, every file checked
# against its git blob hash, and are installed as a FlashForge update (and the
# stock-2.0 USB drive) installs them: firmwareExe, FlashForge's Klipper and its
# printer.*.cfg includes, app_startup.sh, bin, auth and the Wi-Fi module. Only
# the control package and firmwareExe left the printer with a firmwareExe and
# Klipper from another release than the MCU firmware, stuck on the boot logo.
# The kernel and library stay as they are. The boot logo is the stock one from
# the OpenCreator docs, shipped in the payload: the archive's kernel logo is
# the 800x480 splash, not the 480x800 screen logo. The control package goes
# where a FlashForge update leaves it, with its Update flag, so the new
# app_startup.sh flashes the boards at the next boot.
ARCHIVE_OWNER=FlashForge-C5-Modding-Group
STOCK_LOGO=$PAYLOAD/common/stock-logo.jpeg
STOCK_RESET_MIN_KB=${OC_STOCK_RESET_MIN_KB:-131072}
# archive_tree: "path sha" for every file on the archive's main branch.
archive_tree() {
    curl -fsSL -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/$ARCHIVE/git/trees/main?recursive=1" |
        tr ',{}' '\n\n\n' | awk '
            /"truncated": *true/ { bad = 1 }
            /"path":/ { p = $0; sub(/^.*"path": *"/, "", p); sub(/".*$/, "", p) }
            /"type":/ { t = $0; sub(/^.*"type": *"/, "", t); sub(/".*$/, "", t) }
            /"sha":/ { s = $0; sub(/^.*"sha": *"/, "", s); sub(/".*$/, "", s) }
            /"url":/ { if (t == "blob" && p != "") print p, s; p = t = s = "" }
            END { exit bad }'
}
# The release the archive's software folder holds, from its commit message.
archive_software_version() {
    curl -fsSL -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/$ARCHIVE/commits?path=software&per_page=1" |
        sed -n 's/.*"message": *"Update software to \([0-9][0-9.]*\).*/\1/p' | head -n 1
}
blob_sha() {
    { printf 'blob %s\0' "$(wc -c < "$1" | tr -d ' ')"; cat "$1"; } | sha1sum | cut -d' ' -f1
}
fetch_blob() {  # fetch_blob PATH SHA DEST
    curl -fsSL -o "$3" "https://raw.githubusercontent.com/$ARCHIVE/main/$1" ||
        die "could not download $1 from $ARCHIVE; nothing was changed"
    [ "$(blob_sha "$3")" = "$2" ] || die "$1 from $ARCHIVE failed its checksum; nothing was changed"
}
# EXIT trap of stock_reset once it starts replacing files: after a failure,
# puts the backup it just made back, so the printer isn't left half stock.
undo_stock_reset() {
    rc=$?
    trap - EXIT
    [ "$rc" != 0 ] || return 0
    set +e
    cause=${DIE_MSG:-the full rollback stopped unexpectedly}
    stage "Full rollback stopped; putting the old files back"
    rm -rf "$WORK"
    failed=
    for folder in $ROLLBACK_FOLDERS; do
        archive=$BACKUP_TARGET/$(printf '%s' "$folder" | tr / _).tar
        [ -f "$archive" ] || archive=$archive.gz
        if [ -f "$archive" ]; then
            case $archive in
                *.gz) gunzip -t "$archive" || { failed="$failed /$folder"; continue; } ;;
            esac
            # Written over, not removed first: the system runs from these two
            case $folder in
                usr/prog/bin|usr/prog/etc) ;;
                *) rm -rf "$DEMO_ROOT/$folder" ;;
            esac
            unpack "$archive" | tar -C "${DEMO_ROOT:-/}" -xf - || failed="$failed /$folder"
        elif grep -qx "$folder" "$BACKUP_TARGET/absent.list" 2>/dev/null; then
            rm -rf "$DEMO_ROOT/$folder"
        fi
    done
    sync
    if [ -n "$failed" ]; then
        printf 'ERROR %s. Not everything could be put back (%s); the old files are in %s\n' \
            "$cause" "${failed# }" "$BACKUP_TARGET"
    else
        printf 'ERROR %s. The old files were put back\n' "$cause"
    fi
    exit "$rc"
}
stock_reset() {
    [ -n "$DEMO_ROOT" ] || [ "$(id -u)" -eq 0 ] || die "rollback requires root"
    detect_model || die "unsupported or undetected printer model"
    case "$MACHINE" in
        Creator5Pro) ARCHIVE=$ARCHIVE_OWNER/creator-5-pro-firmware-archive ;;
        *) ARCHIVE=$ARCHIVE_OWNER/creator-5-firmware-archive ;;
    esac
    PROG=$DEMO_ROOT/usr/prog
    WORK=${TMPDIR:-/tmp}/stock-reset
    data_dir=$DEMO_ROOT/usr/data
    [ -d "$data_dir" ] || data_dir=${DEMO_ROOT:-/}
    avail=$(free_kb "$data_dir")
    [ -z "$avail" ] || [ "$avail" -ge "$STOCK_RESET_MIN_KB" ] ||
        die "/usr/data needs $((STOCK_RESET_MIN_KB / 1024)) MB free for the stock files, $((avail / 1024)) MB free; nothing was changed"
    rm -rf "$WORK"
    mkdir -p "$WORK"
    progress 0 6
    stage "Downloading stock files for the $MACHINE from $ARCHIVE"
    ver=$(curl -fsSL "https://raw.githubusercontent.com/$ARCHIVE/main/software/md5sum.list" |
        sed -n 's#^[0-9a-f]*  *\./control/\([0-9][0-9.]*\)/run\.sh$#\1#p' | head -n 1) || ver=
    sw_ver=$(archive_software_version) || sw_ver=
    [ -n "$sw_ver" ] || die "could not read the software version in $ARCHIVE; nothing was changed"
    archive_tree > "$WORK/tree" && [ -s "$WORK/tree" ] ||
        die "could not list $ARCHIVE; nothing was changed"
    for f in run.sh IAPCommand ISPCommand eBoard.hex heaterBoard.hex levelBoard.hex mainBoardGD.hex; do
        grep -q "^control/$f " "$WORK/tree" || die "$ARCHIVE/control has no $f; nothing was changed"
    done
    for f in app_startup.sh firmwareExe/firmwareExe klipper/klippy/klippy.py klipper/start.sh \
        klipper/klipper_pri.sh 8821cu.ko; do
        grep -q "^software/$f " "$WORK/tree" || die "$ARCHIVE/software has no $f; nothing was changed"
    done
    # Not installed: the camera firmware (the installer has its own step), and
    # FlashForge's update script and its checksum list.
    while read -r path sha; do
        case $path in
            software/camera/*|software/md5sum.list|software/run.sh) continue ;;
            control/*|software/*) ;;
            *) continue ;;
        esac
        stage "Downloading $path"
        mkdir -p "$WORK/${path%/*}"
        fetch_blob "$path" "$sha" "$WORK/$path"
    done < "$WORK/tree"
    progress 1 6
    S=$WORK/software
    [ "$(dd if="$S/firmwareExe/firmwareExe" bs=1 skip=1 count=3 2>/dev/null)" = ELF ] ||
        die "the archive's firmwareExe is not ELF; nothing was changed"
    grep -q "^MACHINE=$MACHINE\$" "$S/app_startup.sh" ||
        die "the archive's app_startup.sh is for another model; nothing was changed"
    grep -q 'PROGRAM/control' "$S/app_startup.sh" ||
        die "the archive's app_startup.sh has no control update check, so the MCU firmware could not be flashed; nothing was changed"
    # JPEG starts FF D8 FF. Compared with dd, not od: the printer's BusyBox od
    # has no -A/-t/-N, so an od check failed for every logo.
    [ "$(dd if="$STOCK_LOGO" bs=1 count=3 2>/dev/null)" = "$(printf '\377\330\377')" ] ||
        die "the installer has no stock boot logo; nothing was changed"
    backup_folders "$ROLLBACK_FOLDERS" rollback
    trap undo_stock_reset EXIT
    progress 2 6

    stage "Installing FlashForge's Klipper and printer config from software $sw_ver"
    K=$PROG/klipper/klippy
    rm -rf "$K/__pycache__" "$K"/*/__pycache__
    mkdir -p "$K/extras" "$K/kinematics" "$K/chelper"
    cp "$S"/klipper/klippy/*.py "$K/" || die "could not install FlashForge's Klipper"
    cp -a "$S/klipper/extras/." "$K/extras/" || die "could not install Klipper's extras"
    cp -a "$S/klipper/kinematics/." "$K/kinematics/" || die "could not install Klipper's kinematics"
    cp -a "$S/klipper/chelper/chelper/." "$K/chelper/" || die "could not install Klipper's chelper"
    cp "$S/klipper/klipper_pri.sh" "$S/klipper/start.sh" "$PROG/klipper/" ||
        die "could not install Klipper's start scripts"
    chmod 755 "$PROG/klipper/klipper_pri.sh" "$PROG/klipper/start.sh"
    mkdir -p "$DEMO_ROOT/usr/data/config" "$PROG/modules" "$PROG/bin" "$PROG/etc"
    cp -a "$S/klipper/config/." "$DEMO_ROOT/usr/data/config/" || die "could not install the printer config"
    cp "$S/8821cu.ko" "$PROG/modules/8821cu.ko" || die "could not install the Wi-Fi module"
    for f in "$S"/bin/*; do
        cp "$f" "$PROG/bin/" && chmod 755 "$PROG/bin/${f##*/}" || die "could not install bin/${f##*/}"
    done
    cp "$S"/auth/* "$PROG/etc/" || die "could not install the stock login"
    sync
    progress 3 6

    stage "Staging FlashForge's control package ${ver:-(unversioned)} for the next boot"
    : > "$WORK/control/Update"
    chmod 755 "$WORK/control/run.sh" "$WORK/control/IAPCommand" "$WORK/control/ISPCommand"
    mkdir -p "$PROG/PROGRAM/control"
    rm -rf "$PROG/PROGRAM/control/"*
    mv "$WORK/control" "$PROG/PROGRAM/control/${ver:-1.0.0}" || die "could not stage the control package"
    # OpenCreator's own MCU flash must not run over it.
    rm -rf "$STATE_DIR/mcu-flash-pending" "$STATE_DIR/mcu-firmware.commit"
    sync
    progress 4 6
    stage "Restoring the stock boot logo"
    cp "$STOCK_LOGO" "$PROG/logo.jpeg.new" && mv "$PROG/logo.jpeg.new" "$PROG/logo.jpeg" ||
        die "could not replace the boot logo"
    stage "Installing FlashForge's firmwareExe and app_startup.sh from software $sw_ver"
    SW=$PROG/PROGRAM/software
    # The stock boot runs the newest software/<version>; drop the others, as a
    # FlashForge update does.
    for d in "$SW"/[0-9]*/; do
        [ ! -d "$d" ] || [ "${d%/}" = "$SW/$sw_ver" ] || rm -rf "${d%/}"
    done
    mkdir -p "$SW/$sw_ver"
    cp "$S/firmwareExe/firmwareExe" "$SW/$sw_ver/firmwareExe" || die "could not copy firmwareExe"
    cp "$S/firmwareExe/firmwareExe" "$SW/firmwareExe.new" || die "could not copy firmwareExe"
    chmod 755 "$SW/$sw_ver/firmwareExe" "$SW/firmwareExe.new"
    sync
    mv "$SW/firmwareExe.new" "$SW/firmwareExe" || die "could not replace firmwareExe"
    cp "$S/app_startup.sh" "$PROG/app_startup.sh.new" || die "could not copy app_startup.sh"
    chmod 755 "$PROG/app_startup.sh.new"
    sync
    mv "$PROG/app_startup.sh.new" "$PROG/app_startup.sh" || die "could not replace app_startup.sh"
    sync
    trap - EXIT
    progress 5 6
    [ ! -f "$INSTALL_STATE" ] || mv "$INSTALL_STATE" "$INSTALL_STATE.rolled-back"
    remove_login_hook
    remove_early_hook
    rm -rf "$WORK"
    sync
    progress 6 6
    stage "Rolled back to stock software $sw_ver; the MCUs are flashed with FlashForge's firmware ${ver:-} at the next boot"
}

# Frees space: print files, timelapse videos and logs, other mods' leftovers,
# docs and man pages, caches and FlashForge update downloads. Git checkouts
# and the stock firmware's own model files are kept.
CLEANUP_FOLDERS="usr/data/anvil usr/data/anvil-data usr/data/anvil-timelapse usr/data/zmod
usr/data/.mod/.zmod usr/prog/klipper/docs usr/prog/openssl-1.0.2d/man
usr/prog/ffmpeg-4.0.2/share/man usr/prog/libzip-1.10.1/share/man"
CLEANUP_EMPTY="usr/data/bin/opt/var/cache opt/var/cache usr/data/logs usr/data/update
usr/data/opencreator/timelapse usr/data/opencreator/klipper/logs"
cleanup_storage() {
    [ -n "$DEMO_ROOT" ] || [ "$(id -u)" -eq 0 ] || die "cleanup requires root"
    before=$(free_kb "$DEMO_ROOT/usr/data")
    progress 0 3
    stage "Removing print files, videos and logs"
    set -- -path "$DEMO_ROOT/usr/prog/PROGRAM/library"
    for git in $(find "$DEMO_ROOT/usr/data" "$DEMO_ROOT/usr/prog" -name .git 2>/dev/null); do
        set -- "$@" -o -path "${git%/.git}"
    done
    find "$DEMO_ROOT/usr/data" "$DEMO_ROOT/usr/prog" \( "$@" \) -prune -o -type f \
        \( -name '*.gcode' -o -name '*.3mf' -o -name '*.stl' -o -name '*.mp4' -o -name '*.log' \) \
        ! -name opencreator-installer.log -print -exec rm -f {} + 2>/dev/null || true
    progress 1 3
    stage "Removing other mods' leftovers, old Moonraker copies, docs and man pages"
    for d in $CLEANUP_FOLDERS "$DEMO_ROOT"/usr/prog/moonraker/moonraker-old* \
        "$DEMO_ROOT"/usr/prog/moonraker/moonraker-env-old*; do
        case $d in /*) ;; *) d=$DEMO_ROOT/$d ;; esac
        [ ! -e "$d" ] || { echo "$d"; rm -rf "$d"; }
    done
    progress 2 3
    stage "Emptying caches, logs and FlashForge update downloads"
    for d in $CLEANUP_EMPTY; do
        [ ! -d "$DEMO_ROOT/$d" ] || find "$DEMO_ROOT/$d" -type f ! -name opencreator-installer.log \
            -print -exec rm -f {} + 2>/dev/null || true
    done
    sync
    progress 3 3
    after=$(free_kb "$DEMO_ROOT/usr/data")
    stage "Cleanup complete: $(( (after - before) / 1024 )) MB freed, $(( after / 1024 )) MB free"
}

# The printer's serial number: firmwareExe keeps it as serial_num under
# [DEVICE] in this INI file (with the print hours under [WORK_MINUTES]).
DEVICE_CONFIG=$DEMO_ROOT/usr/data/firmwareRes/config/device_config.conf
read_serial() {
    [ -f "$DEVICE_CONFIG" ] || return 0
    awk '{ sub(/\r$/, "") }
        /^\[/ { section = $0; next }
        section == "[DEVICE]" && /^serial_num=/ { sub(/^serial_num=/, ""); print; exit }' "$DEVICE_CONFIG"
}
# Letters, digits and dashes, as on the label on the back of the printer.
serial_valid() {
    case $1 in ''|*[!A-Za-z0-9-]*) return 1 ;; esac
    [ ${#1} -ge 4 ] && [ ${#1} -le 32 ]
}
# Sets serial_num to OC_SERIAL, keeping every other line of the file. The old
# file is copied to the backup drive first.
set_serial() {
    [ -n "$DEMO_ROOT" ] || [ "$(id -u)" -eq 0 ] || die "editing the serial number requires root"
    new=${OC_SERIAL:-}
    serial_valid "$new" || die "A serial number is 4 to 32 letters, digits or dashes; nothing was changed"
    old=$(read_serial)
    if [ -f "$DEVICE_CONFIG" ]; then
        [ -d "$BACKUP_ROOT" ] && [ -w "$BACKUP_ROOT" ] ||
            die "No writable backup drive for the old device_config.conf; nothing was changed"
        copy=$BACKUP_ROOT/device_config.conf.$(date -u +%Y%m%dT%H%M%SZ)
        cp "$DEVICE_CONFIG" "$copy" || die "could not back up device_config.conf; nothing was changed"
        stage "Saved the old device_config.conf to $copy"
    else
        mkdir -p "$(dirname "$DEVICE_CONFIG")"
    fi
    { [ ! -f "$DEVICE_CONFIG" ] || cat "$DEVICE_CONFIG"; } | awk -v sn="$new" '
        { line = $0; sub(/\r$/, "", line) }
        line ~ /^\[/ {
            if (section == "[DEVICE]" && !done) { print "serial_num=" sn; done = 1 }
            section = line; print; next
        }
        section == "[DEVICE]" && line ~ /^serial_num=/ {
            if (!done) print "serial_num=" sn
            done = 1; next
        }
        { print }
        END {
            if (done) exit
            if (section != "[DEVICE]") print "[DEVICE]"
            print "serial_num=" sn
        }' > "$DEVICE_CONFIG.tmp" || die "could not write device_config.conf; nothing was changed"
    mv "$DEVICE_CONFIG.tmp" "$DEVICE_CONFIG"
    sync
    [ "$(read_serial)" = "$new" ] || die "device_config.conf does not hold the new serial number"
    printf 'SERIAL %s\n' "$new"
    stage "Serial number set: ${old:-none} -> $new. The stock firmware reads it at the next start"
}
# The model is MACHINE and PID in the stock boot scripts; the installer,
# OpenCreator's startup (printer.model.cfg) and FlashForge's updates all read
# it there. model-set switches every copy to OC_MODEL, along with the USB
# update file name app_startup.sh looks for, after copying each to the drive.
MODEL_SCRIPTS="usr/prog/app_startup.sh usr/prog/app_startup.sh.opencreator-legacy
usr/prog/PROGRAM/runFirmwareExe.sh"
set_model() {
    [ -n "$DEMO_ROOT" ] || [ "$(id -u)" -eq 0 ] || die "changing the model requires root"
    new=${OC_MODEL:-}
    case $new in
        Creator5) new_pid=0028 ;;
        Creator5Pro) new_pid=0029 ;;
        *) die "Unknown model '$new': it is Creator5 or Creator5Pro; nothing was changed" ;;
    esac
    detect_model || die "The current model could not be detected; nothing was changed"
    old=$MACHINE
    [ "$old" != "$new" ] || { stage "This printer is already a $new; nothing was changed"; return 0; }
    [ -d "$BACKUP_ROOT" ] && [ -w "$BACKUP_ROOT" ] ||
        die "No writable backup drive for the old boot scripts; nothing was changed"
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    model_abort() {
        for f in $MODEL_SCRIPTS; do rm -f "$DEMO_ROOT/$f.oc-model"; done
        die "$1; nothing was changed"
    }
    set --
    for f in $MODEL_SCRIPTS; do
        path=$DEMO_ROOT/$f
        [ -f "$path" ] && grep -q '^[[:space:]]*MACHINE=' "$path" || continue
        cp "$path" "$BACKUP_ROOT/$(basename "$f").$stamp" || model_abort "could not back up $f"
        sed -e "s/^\([[:space:]]*\)MACHINE=[A-Za-z0-9]*/\1MACHINE=$new/" \
            -e "s/^\([[:space:]]*\)PID=[0-9]*/\1PID=$new_pid/" \
            -e "s#/Creator5Pro-\*\.tgz#/$new-*.tgz#g" \
            -e "s#/Creator5-\*\.tgz#/$new-*.tgz#g" "$path" > "$path.oc-model" ||
            model_abort "could not write $f"
        set -- "$@" "$f"
    done
    [ $# -gt 0 ] || die "No boot script declares the model; nothing was changed"
    # Every copy is written before any replaces its original, so a failure
    # above leaves the printer as it was.
    for f in "$@"; do
        path=$DEMO_ROOT/$f
        [ ! -x "$path" ] || chmod 755 "$path.oc-model"
        mv "$path.oc-model" "$path"
        stage "Set $new (PID $new_pid) in /$f; the old copy is $BACKUP_ROOT/$(basename "$f").$stamp"
    done
    sync
    detect_model && [ "$MACHINE" = "$new" ] || die "The boot script does not declare $new after the change"
    printf 'MODEL %s %s\n' "$MACHINE" "$PID"
    stage "Model changed from $old to $new. Restart the printer to use it"
}
# Model, serial number, RAM, storage and versions, as INFO label|value lines,
# also written to the backup drive as system-info.txt.
system_info() {
    info_file=
    if [ -d "$BACKUP_ROOT" ] && [ -w "$BACKUP_ROOT" ]; then
        info_file=$BACKUP_ROOT/system-info.txt
        printf 'OpenCreator %s, %s\n\n' "$INSTALLER_RELEASE" "$(date -u '+%Y-%m-%d %H:%M UTC')" > "$info_file.tmp"
    fi
    info() {
        printf 'INFO %s|%s\n' "$1" "$2"
        [ -z "$info_file" ] || printf '%s: %s\n' "$1" "$2" >> "$info_file.tmp"
    }
    if detect_model; then info Model "$MACHINE (PID $PID)"; else info Model unknown; fi
    serial=$(read_serial)
    printf 'SERIAL %s\n' "$serial"
    info "Serial number" "${serial:-not set}"
    kb=$(mem_kb)
    if [ -n "$kb" ]; then
        if [ "$kb" -ge "$HELIX_MIN_KB" ]; then size=512; else size=256; fi
        info RAM "$size MB ($((kb / 1024)) MB usable)"
    fi
    sectors=$(cat /sys/class/block/mmcblk0/size 2>/dev/null) || sectors=
    [ -z "$sectors" ] || info eMMC "$(((sectors + 976562) / 1953125)) GB ($((sectors / 2048)) MB)"
    data_dir=$DEMO_ROOT/usr/data
    [ -d "$data_dir" ] || data_dir=${DEMO_ROOT:-/}
    df -kP "$data_dir" 2>/dev/null | awk 'NR == 2 { printf "%d MB free of %d MB\n", $4 / 1024, $2 / 1024 }' > "${TMPDIR:-/tmp}/oc-df.$$"
    space=$(cat "${TMPDIR:-/tmp}/oc-df.$$"); rm -f "${TMPDIR:-/tmp}/oc-df.$$"
    [ -z "$space" ] || info /usr/data "$space"
    detect_ff_version
    info "FlashForge firmware" "$FF_VERSION"
    kernel_supported || true
    info "Kernel package" "$KERNEL_PACKAGE"
    flashed=$(head -n 1 "$STATE_DIR/mcu-firmware.commit" 2>/dev/null) || flashed=
    info "MCU firmware" "${flashed:-FlashForge's}"
    if [ -f "$INSTALL_STATE" ]; then
        info OpenCreator "$(state_value installer_version), $(state_value mode)"
    else
        info OpenCreator "not installed"
    fi
    addresses=$(ip -4 -o addr show scope global 2>/dev/null |
        awk '{ sub(/\/.*/, "", $4); printf "%s%s %s", n++ ? ", " : "", $2, $4 }') || addresses=
    [ -n "$addresses" ] || addresses=$(ifconfig 2>/dev/null |
        awk '/^[^ \t]/ { dev = $1 } /inet addr:/ { sub(/addr:/, "", $2)
             if ($2 != "127.0.0.1") printf "%s%s %s", n++ ? ", " : "", dev, $2 }') || addresses=
    info "IP address" "${addresses:-none}"
    if [ -n "$info_file" ]; then
        mv "$info_file.tmp" "$info_file"
        sync
        printf 'INFOFILE %s\n' "$info_file"
    fi
}
# Logs, configs and system details as one support-<date>.tar.gz on the backup
# drive, for a printer whose web UI and SSH don't come up. Needs nothing of
# OpenCreator's. Collected on the drive, not in RAM (256 MB printers).
redact() {  # passwords, tokens and URLs that carry them, as support-zip.sh does
    sed -E 's/^([[:space:]]*[A-Za-z_]*(url|password|token|secret|key|psk)[A-Za-z_]*[[:space:]]*[:=]).*/\1 <removed>/I'
}
support_logs() {
    [ -d "$BACKUP_ROOT" ] && [ -w "$BACKUP_ROOT" ] || die "The USB drive isn't writable, so the logs weren't saved"
    name=support-$(date -u +%Y%m%dT%H%M%SZ)
    work=$BACKUP_ROOT/$name
    mkdir -p "$work/logs" "$work/config" || die "could not write to the USB drive; the logs weren't saved"
    stage "Collecting logs"
    klipper=$DEMO_ROOT/usr/data/opencreator/klipper
    for f in "$klipper"/logs/*.log "$DEMO_ROOT"/usr/data/logs/*.log "$DEMO_ROOT"/tmp/*.log \
        "$BACKUP_ROOT/opencreator-installer.log" "$BACKUP_ROOT"/opencreator-installer.[1-5].log \
        "$BACKUP_ROOT/../runFirmwareExe.log"; do
        [ -f "$f" ] || continue
        # The printer's copies of earlier installer runs: the drive's are enough
        case $f in "$DEMO_ROOT"/usr/data/logs/opencreator-installer.*.log) continue ;; esac
        case $f in
            "$BACKUP_ROOT"/*) to=usb_${f##*/} ;;
            *) to=$(printf '%s' "${f#"$DEMO_ROOT"/}" | tr / _) ;;
        esac
        tail -c 2000000 "$f" | redact > "$work/logs/$to" || true
    done
    stage "Collecting configs"
    for f in "$klipper"/config/*.cfg "$klipper"/config/*.conf "$klipper"/config/AFC/*.cfg \
        "$klipper"/config/AFC/AFC.var.unit "$klipper"/config/ace/*.cfg \
        "$DEMO_ROOT/usr/prog/app_startup.sh" "$INSTALL_STATE" "$INSTALL_STATE.rolled-back"; do
        [ -f "$f" ] || continue
        redact < "$f" > "$work/config/$(printf '%s' "${f#"$DEMO_ROOT"/}" | tr / _)" || true
    done
    (system_info) > /dev/null 2>&1 || true
    cp "$BACKUP_ROOT/system-info.txt" "$work/" 2>/dev/null || true
    for cmd in date "uname -a" "df -h" free mount "ps w" dmesg \
        "ls -l $DEMO_ROOT/usr/prog $DEMO_ROOT/usr/prog/PROGRAM $DEMO_ROOT/usr/prog/PROGRAM/software $DEMO_ROOT/usr/prog/PROGRAM/control"; do
        printf '=== %s\n' "$cmd"
        $cmd || true
    done > "$work/system.txt" 2>&1 || true
    stage "Packing the logs"
    out=$work.tar.gz
    tar -C "$BACKUP_ROOT" -cf - "$name" 2>/dev/null | gzip -c > "$out.tmp" || true
    rm -rf "$work"
    if ! gunzip -c "$out.tmp" 2>/dev/null | tar -tf - 2>/dev/null | grep -q "^$name/system.txt$"; then
        rm -f "$out.tmp"
        die "could not save the logs; is the USB drive full?"
    fi
    mv "$out.tmp" "$out"
    sync
    printf 'LOGFILE %s\n' "$out"
    stage "Logs saved to $out"
}

case "$ACTION" in
    check) check ;;
    rollback) rollback_stock ;;
    stock-reset) require_online; stock_reset ;;
    cleanup) cleanup_storage ;;
    install) require_online; install_payload ;;
    reconfigure) require_online; reconfigure ;;
    wifi-scan) wifi_scan ;;
    wifi-connect) wifi_connect ;;
    restore) restore_backup ;;
    emmc-expand) emmc_expand ;;
    sysinfo) system_info ;;
    support-logs) support_logs ;;
    serial-set) set_serial ;;
    model-set) set_model ;;
    *) die "unknown action" ;;
esac
