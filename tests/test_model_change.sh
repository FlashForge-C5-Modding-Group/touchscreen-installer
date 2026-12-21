#!/bin/sh
# Tools: model-set switches MACHINE, PID and the USB update file name in the
# stock boot scripts both ways, backs them up, and changes nothing on errors.
set -eu

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/oc-test-model.XXXXXX")
trap 'rm -rf "$TEST_DIR"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

root=$TEST_DIR/root
backup=$TEST_DIR/backup
app=$root/usr/prog/app_startup.sh

backend() {  # backend MODEL
    OC_DEMO_ROOT=$root OC_STATE_DIR=$root/usr/data/opencreator OC_MODEL=$1 \
        /bin/sh "$REPO_ROOT/scripts/install.sh" model-set "$REPO_ROOT/payload-template" \
        "$backup" soc fluidd yes > "$TEST_DIR/out" 2>&1
}
stock_script() {  # stock_script MACHINE PID
    printf '#!/bin/sh\n\nMACHINE=%s\nPID=%s\n\t\tls -1t /mnt/%s-*.tgz\n\t\t\tUPDATEFILE=`ls -1t /mnt/%s-*.tgz | head -n 1`\n\t\t\t\t\trm -rf /usr/data/%s-*.tgz\n/mnt/runFirmwareExe.sh ${MACHINE} ${PID}\n' \
        "$1" "$2" "$1" "$1" "$1"
}
reset_printer() {
    rm -rf "$root" "$backup"
    mkdir -p "$root/usr/prog/PROGRAM" "$backup"
    stock_script Creator5Pro 0029 > "$app"
    chmod 755 "$app"
    stock_script Creator5Pro 0029 > "$app.opencreator-legacy"
}

# Pro -> Creator 5 -> Pro, every line that names the model, both copies.
reset_printer
cp "$app" "$TEST_DIR/pro"
backend Creator5 || { cat "$TEST_DIR/out" >&2; fail "model-set Creator5 failed"; }
stock_script Creator5 0028 | cmp -s - "$app" || { cat "$app" >&2; fail "app_startup.sh not switched to Creator5"; }
stock_script Creator5 0028 | cmp -s - "$app.opencreator-legacy" || fail "legacy copy not switched"
[ -x "$app" ] || fail "app_startup.sh lost its execute bit"
grep -q '^MODEL Creator5 0028$' "$TEST_DIR/out" || fail "no MODEL line"
set -- "$backup"/app_startup.sh.*
[ -f "$1" ] && cmp -s "$1" "$TEST_DIR/pro" || fail "old app_startup.sh not backed up"
[ ! -e "$root/usr/prog/PROGRAM/runFirmwareExe.sh" ] || fail "created a runFirmwareExe.sh that wasn't there"
sleep 1  # a new backup name
backend Creator5Pro || { cat "$TEST_DIR/out" >&2; fail "model-set Creator5Pro failed"; }
cmp -s "$TEST_DIR/pro" "$app" || { cat "$app" >&2; fail "back to Creator5Pro is not the original"; }

# Already that model: nothing written.
reset_printer
backend Creator5Pro || fail "same model failed"
grep -q 'already a Creator5Pro' "$TEST_DIR/out" || fail "same model not reported"
[ -z "$(ls "$backup")" ] || fail "same model wrote a backup"

# Errors change nothing.
for bad in "" Creator6 "Creator5;reboot"; do
    reset_printer
    if backend "$bad"; then fail "model-set accepted '$bad'"; fi
    cmp -s "$TEST_DIR/pro" "$app" || fail "'$bad' changed app_startup.sh"
done
reset_printer
rmdir "$backup"
if backend Creator5; then fail "model-set ran without a backup drive"; fi
cmp -s "$TEST_DIR/pro" "$app" || fail "no backup drive, but app_startup.sh changed"
reset_printer
printf '#!/bin/sh\necho no model\n' > "$app"
rm -f "$app.opencreator-legacy"
if backend Creator5; then fail "model-set ran with no model declared"; fi

printf 'test_model_change passed\n'
