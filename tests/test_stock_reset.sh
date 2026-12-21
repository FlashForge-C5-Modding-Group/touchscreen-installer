#!/bin/sh
# Full rollback (stock-reset) with the printer's BusyBox, whose od has no
# -A/-t/-N: it must still restore the stock logo (issue #17: "the installer
# has no stock boot logo"). It installs the archive's whole software package
# with its control package: a firmwareExe and Klipper from another release
# than the MCU firmware left a rolled back printer stuck on the boot logo.
set -eu

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/oc-test-stock-reset.XXXXXX")
trap 'rm -rf "$TEST_DIR"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

root=$TEST_DIR/root
files=$TEST_DIR/archive
bin=$TEST_DIR/bin
mkdir -p "$TEST_DIR/backup" "$bin"

# The stock archive, served by the curl stub.
archive_file() {  # archive_file PATH CONTENT
    mkdir -p "$files/$(dirname "$1")"
    printf '%s\n' "$2" > "$files/$1"
}
for f in run.sh IAPCommand ISPCommand eBoard.hex heaterBoard.hex levelBoard.hex mainBoardGD.hex; do
    archive_file "control/$f" "stock $f"
done
archive_file software/app_startup.sh '#!/bin/sh
MACHINE=Creator5Pro
PID=0029
CONTROL_DIR=/usr/prog/PROGRAM/control/'
archive_file software/firmwareExe/firmwareExe "$(printf '\177ELF') archive firmwareExe"
archive_file software/klipper/klippy/klippy.py "archive klippy"
archive_file software/klipper/klippy/mcu.py "archive mcu"
archive_file software/klipper/extras/bed_mesh.py "archive bed_mesh"
archive_file software/klipper/extras/display/menu.cfg "archive menu"
archive_file software/klipper/kinematics/corexy.py "archive corexy"
archive_file software/klipper/chelper/chelper/c_helper.so "archive chelper"
archive_file software/klipper/config/printer.base.cfg "archive base cfg"
archive_file software/klipper/start.sh "archive start"
archive_file software/klipper/klipper_pri.sh "archive pri"
archive_file software/8821cu.ko "archive wifi"
archive_file software/bin/unTar "archive unTar"
archive_file software/auth/shadow "archive shadow"
archive_file software/camera/x1226.bin "camera, not installed"
archive_file software/run.sh "FlashForge's updater, not installed"
archive_file software/md5sum.list "0123  ./control/1.3.1/run.sh"
archive_file kernel/2.0.8/run.sh "kernel, not installed"

blob_sha() {
    { printf 'blob %s\0' "$(wc -c < "$1" | tr -d ' ')"; cat "$1"; } | sha1sum | cut -d' ' -f1
}
make_tree() {
    {
        printf '{"sha":"top","url":"https://api.test/tree","tree":['
        sep=
        (cd "$files" && find . -type f | sed 's#^\./##' | sort) > "$TEST_DIR/paths"
        while read -r p; do
            printf '%s{"path":"%s","mode":"100644","type":"blob","sha":"%s","size":%s,"url":"https://api.test/blob"}' \
                "$sep" "$p" "$(blob_sha "$files/$p")" "$(wc -c < "$files/$p" | tr -d ' ')"
            sep=,
        done < "$TEST_DIR/paths"
        printf '%s{"path":"software","mode":"040000","type":"tree","sha":"dir","url":"https://api.test/tree"}' "$sep"
        printf '],"truncated":false}\n'
    } > "$TEST_DIR/tree.json"
}
make_tree

cat > "$bin/curl" <<EOF
#!/bin/sh
out=
while [ \$# -gt 1 ]; do
    case "\$1" in
        -o) out=\$2; shift 2 ;;
        -H) shift 2 ;;
        *) shift ;;
    esac
done
case "\$1" in
    */git/trees/main\?recursive=1) src=$TEST_DIR/tree.json ;;
    */commits\?path=software*) src=$TEST_DIR/commits.json ;;
    https://raw.githubusercontent.com/*/main/*)
        path=\${1#https://raw.githubusercontent.com/*/*/main/}
        printf '%s\n' "\$path" >> "$TEST_DIR/fetched"
        src=$files/\$path ;;
    *) echo "curl stub: unexpected \$1" >&2; exit 22 ;;
esac
[ -f "\$src" ] || exit 22
if [ -n "\$out" ]; then cat "\$src" > "\$out"; else cat "\$src"; fi
EOF
printf '[{"sha":"c0ffee","commit":{"message":"Update software to 2.0.0\\n\\nArtifact-MD5: 0123"}}]\n' \
    > "$TEST_DIR/commits.json"
# The printer's BusyBox od
printf '#!/bin/sh\necho "od: invalid option -- '"'"'A'"'"'" >&2\nexit 1\n' > "$bin/od"
chmod 755 "$bin/curl" "$bin/od"

make_printer() {
    rm -rf "$root" "$TEST_DIR/fetched"
    mkdir -p "$root/usr/prog/PROGRAM/software/1.9.9" "$root/usr/prog/PROGRAM/control/1.3.0" \
        "$root/usr/prog/klipper/klippy" "$root/usr/data/opencreator" "$root/usr/data/config"
    cat > "$root/usr/prog/app_startup.sh" <<'EOF'
#!/bin/sh
MACHINE=Creator5Pro
PID=0029
[ -f /usr/prog/PROGRAM/control/*/Update ] && echo update
EOF
    printf '#!/bin/sh\nexit 0\n' > "$root/usr/prog/PROGRAM/software/firmwareExe"
    printf 'old zip\n' > "$root/usr/prog/PROGRAM/software/1.9.9/firmwareExe.zip"
    printf 'old control\n' > "$root/usr/prog/PROGRAM/control/1.3.0/run.sh"
    printf 'old klippy\n' > "$root/usr/prog/klipper/klippy/klippy.py"
    printf '\177ELF 1.9.9 firmware fixture\n' > "$root/usr/data/opencreator/firmwareExe.stock"
    printf '[mcu]\nserial: calibrated\n' > "$root/usr/data/config/printer.cfg"
    printf 'OpenCreator logo\n' > "$root/usr/prog/logo.jpeg"
    printf '{}\n' > "$root/usr/data/opencreator/install.json"
}
run_reset() {
    PATH=$bin:$PATH OC_DEMO_ROOT=$root OC_STATE_DIR=$root/usr/data/opencreator \
        /bin/sh "$REPO_ROOT/scripts/install.sh" stock-reset "$REPO_ROOT/payload-template" \
        "$TEST_DIR/backup" soc fluidd yes > "$TEST_DIR/out" 2>&1
}

make_printer
run_reset || { cat "$TEST_DIR/out" >&2; fail "stock-reset failed"; }

installed() {  # installed ARCHIVE_PATH PRINTER_PATH
    cmp -s "$files/$1" "$root/$2" || fail "$1 not installed at /$2"
}
cmp -s "$REPO_ROOT/payload-template/common/stock-logo.jpeg" "$root/usr/prog/logo.jpeg" ||
    fail "stock boot logo not restored"
installed software/firmwareExe/firmwareExe usr/prog/PROGRAM/software/firmwareExe
installed software/firmwareExe/firmwareExe usr/prog/PROGRAM/software/2.0.0/firmwareExe
[ ! -e "$root/usr/prog/PROGRAM/software/1.9.9" ] || fail "older software version left in place"
installed software/app_startup.sh usr/prog/app_startup.sh
installed software/klipper/klippy/klippy.py usr/prog/klipper/klippy/klippy.py
installed software/klipper/klippy/mcu.py usr/prog/klipper/klippy/mcu.py
installed software/klipper/extras/bed_mesh.py usr/prog/klipper/klippy/extras/bed_mesh.py
installed software/klipper/extras/display/menu.cfg usr/prog/klipper/klippy/extras/display/menu.cfg
installed software/klipper/kinematics/corexy.py usr/prog/klipper/klippy/kinematics/corexy.py
installed software/klipper/chelper/chelper/c_helper.so usr/prog/klipper/klippy/chelper/c_helper.so
installed software/klipper/start.sh usr/prog/klipper/start.sh
installed software/klipper/klipper_pri.sh usr/prog/klipper/klipper_pri.sh
installed software/klipper/config/printer.base.cfg usr/data/config/printer.base.cfg
installed software/8821cu.ko usr/prog/modules/8821cu.ko
installed software/bin/unTar usr/prog/bin/unTar
installed software/auth/shadow usr/prog/etc/shadow
[ -x "$root/usr/prog/bin/unTar" ] || fail "bin/unTar not executable"
[ -x "$root/usr/prog/app_startup.sh" ] || fail "app_startup.sh not executable"
grep -q calibrated "$root/usr/data/config/printer.cfg" || fail "printer.cfg calibration lost"
for f in run.sh IAPCommand ISPCommand eBoard.hex heaterBoard.hex levelBoard.hex mainBoardGD.hex; do
    installed "control/$f" "usr/prog/PROGRAM/control/1.3.1/$f"
done
[ ! -e "$root/usr/prog/PROGRAM/control/1.3.0" ] || fail "old control package left in place"
[ -f "$root/usr/prog/PROGRAM/control/1.3.1/Update" ] || fail "control package not flagged for update"
[ -f "$root/usr/data/opencreator/install.json.rolled-back" ] || fail "install record not moved"
# What it replaced is on the drive, under a name Restore backup doesn't pick up.
set -- "$TEST_DIR/backup"/rollback-*
[ -d "$1" ] || fail "no backup of the replaced files"
gunzip -c "$1/usr_prog_klipper.tar.gz" | tar -xOf - usr/prog/klipper/klippy/klippy.py | grep -q 'old klippy' ||
    fail "the old Klipper is not in the backup"
[ -z "$(ls -d "$TEST_DIR/backup"/opencreator-* 2>/dev/null)" ] || fail "rollback backup would be restored as a full one"
! grep -q '^software/camera/\|^software/run.sh$\|^kernel/' "$TEST_DIR/fetched" ||
    fail "camera, FlashForge's updater or the kernel downloaded"

# A download that fails its checksum changes nothing.
make_printer
printf 'tampered\n' >> "$files/software/klipper/extras/bed_mesh.py"
before=$(cd "$root" && find . -type f | sort | xargs md5sum)
if run_reset; then fail "stock-reset passed with a tampered download"; fi
grep -q "bed_mesh.py from .* failed its checksum" "$TEST_DIR/out" || { cat "$TEST_DIR/out" >&2; fail "no checksum error"; }
[ "$(cd "$root" && find . -type f | sort | xargs md5sum)" = "$before" ] ||
    fail "a failed download changed the printer"

printf '%s\n' "archive bed_mesh" > "$files/software/klipper/extras/bed_mesh.py"

# Without a writable drive for the backup, nothing changes.
make_printer
before=$(cd "$root" && find . -type f | sort | xargs md5sum)
mv "$TEST_DIR/backup" "$TEST_DIR/backup.away"
if run_reset; then fail "stock-reset ran without a backup drive"; fi
mv "$TEST_DIR/backup.away" "$TEST_DIR/backup"
[ "$(cd "$root" && find . -type f | sort | xargs md5sum)" = "$before" ] ||
    fail "stock-reset without a backup drive changed the printer"

# A failure halfway (here: the boot logo can't be replaced, after Klipper and
# the control package were) puts everything back.
make_printer
mkdir -p "$root/usr/data/opencreator/mcu-flash-pending"
printf 'pending\n' > "$root/usr/data/opencreator/mcu-flash-pending/flash.sh"
before=$(cd "$root" && find . -type f | sort | xargs md5sum)
cat > "$bin/mv" <<'EOF'
#!/bin/sh
case "$*" in *logo.jpeg.new*) exit 1 ;; esac
exec /usr/bin/mv "$@"
EOF
chmod 755 "$bin/mv"
if run_reset; then fail "stock-reset passed with a failing mv"; fi
rm -f "$bin/mv" "$root/usr/prog/logo.jpeg.new"
grep -q "^STAGE Staging FlashForge's control package" "$TEST_DIR/out" || fail "failed before anything was replaced"
grep -q '^ERROR could not replace the boot logo. The old files were put back$' "$TEST_DIR/out" ||
    { cat "$TEST_DIR/out" >&2; fail "no put back message"; }
after=$(cd "$root" && find . -type f | sort | xargs md5sum)
[ "$after" = "$before" ] || { printf '%s\n---\n%s\n' "$before" "$after" >&2; fail "a failed rollback left files changed"; }

printf 'test_stock_reset passed\n'
