#!/bin/sh
# Tools: support-logs packs logs, configs and system details on the USB drive,
# without passwords or tokens, and leaves nothing else there.
set -eu

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/oc-test-logs.XXXXXX")
trap 'rm -rf "$TEST_DIR"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

root=$TEST_DIR/root
backup=$TEST_DIR/usb/opencreator/backups
oc=$root/usr/data/opencreator

backend() {
    OC_DEMO_ROOT=$root OC_STATE_DIR=$oc \
        /bin/sh "$REPO_ROOT/scripts/install.sh" support-logs "$REPO_ROOT/payload-template" \
        "$backup" soc fluidd yes > "$TEST_DIR/out" 2>&1
}
unpack() {
    archive=$(sed -n 's/^LOGFILE //p' "$TEST_DIR/out")
    [ -f "$archive" ] || { cat "$TEST_DIR/out" >&2; fail "no log archive"; }
    rm -rf "$TEST_DIR/x"
    mkdir "$TEST_DIR/x"
    gunzip -c "$archive" | tar -C "$TEST_DIR/x" -xf -
    set -- "$TEST_DIR/x"/support-*
    x=$1
}

mkdir -p "$oc/klipper/logs" "$oc/klipper/config/AFC" "$oc/klipper/config/ace" \
    "$root/usr/data/logs" "$root/usr/prog" "$root/tmp" "$backup"
printf '#!/bin/sh\nMACHINE=Creator5Pro\nPID=0029\n' > "$root/usr/prog/app_startup.sh"
printf 'klippy started\n' > "$oc/klipper/logs/printer.log"
printf 'mcu flash\n' > "$root/usr/data/logs/oc-mcu-flash.log"
printf 'launcher\n' > "$root/tmp/opencreator.log"
printf 'installer\n' > "$backup/opencreator-installer.log"
printf 'usb boot\n' > "$backup/../runFirmwareExe.log"
printf '[notifier x]\nurl: discord://hunter2\napi_key: hunter2\n  Password = hunter2\nport: 7125\n' \
    > "$oc/klipper/config/moonraker.conf"
printf '[AFC_lane lane1]\nmap: T3\n' > "$oc/klipper/config/ace/ace-2-pro.cfg"

backend || { cat "$TEST_DIR/out" >&2; fail "support-logs failed"; }
unpack
grep -rq 'klippy started' "$x/logs" || fail "printer.log missing"
grep -rq 'mcu flash' "$x/logs" || fail "boot logs missing"
grep -rq 'launcher' "$x/logs" || fail "/tmp logs missing"
grep -rq 'installer' "$x/logs" || fail "installer log missing"
grep -rq 'usb boot' "$x/logs" || fail "runFirmwareExe.log missing"
grep -rq 'map: T3' "$x/config" || fail "ace config missing"
grep -rq 'port: 7125' "$x/config" || fail "moonraker.conf missing"
grep -q 'Model: Creator5Pro' "$x/system-info.txt" || fail "system information missing"
! grep -rq hunter2 "$x" || fail "a password or token was exported"
[ "$(ls -d "$backup"/support-* | wc -l)" = 1 ] || fail "working files left on the drive"

# A stock printer with nothing of OpenCreator's still gets an archive.
rm -rf "$oc" "$backup"/support-*
backend || { cat "$TEST_DIR/out" >&2; fail "support-logs failed on a stock printer"; }
unpack
[ -s "$x/system.txt" ] || fail "no system details from a stock printer"

# No drive: an error, not an archive somewhere else.
rm -rf "$TEST_DIR/usb"
if backend; then fail "support-logs passed without a drive"; fi
grep -q "^ERROR The USB drive isn't writable" "$TEST_DIR/out" || fail "no error without a drive"

printf 'test_support_logs passed\n'
