#!/bin/sh
# Tools: serial-set changes only serial_num under [DEVICE] in firmwareExe's
# device_config.conf and backs the old file up; sysinfo reports it.
set -eu

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/oc-test-serial.XXXXXX")
trap 'rm -rf "$TEST_DIR"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

root=$TEST_DIR/root
backup=$TEST_DIR/backup
conf=$root/usr/data/firmwareRes/config/device_config.conf

backend() {  # backend ACTION [SERIAL]
    OC_DEMO_ROOT=$root OC_STATE_DIR=$root/usr/data/opencreator OC_SERIAL=${2:-} \
        /bin/sh "$REPO_ROOT/scripts/install.sh" "$1" "$REPO_ROOT/payload-template" \
        "$backup" soc fluidd yes > "$TEST_DIR/out" 2>&1
}
reset_printer() {
    rm -rf "$root" "$backup"
    mkdir -p "$(dirname "$conf")" "$root/usr/prog" "$backup"
    printf '#!/bin/sh\nMACHINE=Creator5Pro\nPID=0029\n' > "$root/usr/prog/app_startup.sh"
}

# The serial and the print hours around it stay as they were, apart from serial_num.
reset_printer
printf '[DEVICE]\nmodel.=Creator5Pro\nserial_num=abcdefgh\n[WORK_MINUTES]\ntotal_a=1234\ntotal_b=56\n[FILAMENT]\n' > "$conf"
cp "$conf" "$TEST_DIR/before"
backend serial-set SNMQ12345678 || { cat "$TEST_DIR/out" >&2; fail "serial-set failed"; }
printf '[DEVICE]\nmodel.=Creator5Pro\nserial_num=SNMQ12345678\n[WORK_MINUTES]\ntotal_a=1234\ntotal_b=56\n[FILAMENT]\n' |
    cmp -s - "$conf" || { cat "$conf" >&2; fail "device_config.conf not updated as expected"; }
set -- "$backup"/device_config.conf.*
[ -f "$1" ] && cmp -s "$1" "$TEST_DIR/before" || fail "old device_config.conf not backed up"
grep -q '^SERIAL SNMQ12345678$' "$TEST_DIR/out" || fail "no SERIAL line after serial-set"

# sysinfo reports it, and saves the rows to the drive.
backend sysinfo || { cat "$TEST_DIR/out" >&2; fail "sysinfo failed"; }
grep -q '^SERIAL SNMQ12345678$' "$TEST_DIR/out" || fail "sysinfo has no SERIAL line"
grep -q '^INFO Serial number|SNMQ12345678$' "$TEST_DIR/out" || fail "sysinfo has no serial row"
grep -q '^INFO Model|Creator5Pro (PID 0029)$' "$TEST_DIR/out" || fail "sysinfo has no model row"
grep -q '^Serial number: SNMQ12345678$' "$backup/system-info.txt" || fail "system-info.txt missing the serial"

# A [DEVICE] section without serial_num gets one inside it, not at the end.
reset_printer
printf '[DEVICE]\nmodel.=Creator5\n[WORK_MINUTES]\ntotal_a=1\n' > "$conf"
backend serial-set SN-0001 || { cat "$TEST_DIR/out" >&2; fail "serial-set without serial_num failed"; }
printf '[DEVICE]\nmodel.=Creator5\nserial_num=SN-0001\n[WORK_MINUTES]\ntotal_a=1\n' | cmp -s - "$conf" ||
    { cat "$conf" >&2; fail "serial_num not added to [DEVICE]"; }

# A missing file gets a [DEVICE] section; sysinfo said "not set" before.
reset_printer
backend sysinfo || fail "sysinfo without device_config.conf failed"
grep -q '^SERIAL $' "$TEST_DIR/out" && grep -q '^INFO Serial number|not set$' "$TEST_DIR/out" ||
    fail "a missing serial number is not reported as not set"
backend serial-set SNMQ0002 || { cat "$TEST_DIR/out" >&2; fail "serial-set without a file failed"; }
printf '[DEVICE]\nserial_num=SNMQ0002\n' | cmp -s - "$conf" || { cat "$conf" >&2; fail "new device_config.conf wrong"; }

# Bad serial numbers change nothing.
for bad in "" abc "SN 0001" "SN;reboot" 123456789012345678901234567890123; do
    printf '[DEVICE]\nserial_num=KEEP0001\n' > "$conf"
    if backend serial-set "$bad"; then fail "serial-set accepted '$bad'"; fi
    grep -q '^ERROR A serial number is 4 to 32' "$TEST_DIR/out" || fail "no error for '$bad'"
    printf '[DEVICE]\nserial_num=KEEP0001\n' | cmp -s - "$conf" || fail "'$bad' changed the file"
done

# No drive to back the old file up to: nothing changes.
printf '[DEVICE]\nserial_num=KEEP0001\n' > "$conf"
rm -rf "$backup"
if backend serial-set SNMQ0003; then fail "serial-set ran without a backup drive"; fi
grep -q '^ERROR No writable backup drive' "$TEST_DIR/out" || fail "no error without a backup drive"
printf '[DEVICE]\nserial_num=KEEP0001\n' | cmp -s - "$conf" || fail "serial changed without a backup"

printf 'test_serial_number passed\n'
