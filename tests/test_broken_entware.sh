#!/bin/sh
# A broken or half-installed Entware must not stop the installer: its /opt/bin
# tools shadow the system's (/etc/profile puts /opt/bin first), so a tar there
# that can't run used to fail the backup before the Entware step could repair
# it. A working Entware is still used.
set -eu

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/oc-test-entware.XXXXXX")
trap 'rm -rf "$TEST_DIR"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

REAL_TAR=$(command -v tar)

# The real backend, with one payload step that does nothing
PAYLOAD=$TEST_DIR/payload
mkdir -p "$PAYLOAD/installers/soc" "$PAYLOAD/common"
cp "$REPO_ROOT/payload-template/common/logo.jpeg" "$REPO_ROOT/payload-template/common/recover-app-startup.sh" \
    "$PAYLOAD/common/"
printf '#!/bin/sh\nexit 0\n' > "$PAYLOAD/installers/soc/01-step.sh"

new_root() {
    root=$TEST_DIR/$1
    mkdir -p "$root/usr/prog/PROGRAM/software" "$root/usr/prog/PROGRAM/kernel/2.0.7" \
        "$root/usr/data/opencreator" "$root/backup"
    cat > "$root/usr/prog/app_startup.sh" <<'EOF'
#!/bin/sh
MACHINE=Creator5Pro
PID=0029
/usr/prog/PROGRAM/software/firmwareExe &
EOF
    chmod 755 "$root/usr/prog/app_startup.sh"
    printf '\177ELFstock firmware fixture\n' > "$root/usr/prog/PROGRAM/software/firmwareExe"
    printf 'stock logo fixture\n' > "$root/usr/prog/logo.jpeg"
}

# fake_opt DIR broken|working
fake_opt() {
    mkdir -p "$1/bin" "$1/sbin"
    if [ "$2" = broken ]; then
        # What a half-extracted Entware looks like: files present, can't run
        for tool in opkg tar grep find; do
            printf '#!/bin/sh\necho "%s: error while loading shared libraries" >&2\nexit 127\n' "$tool" > "$1/bin/$tool"
        done
    else
        printf '#!/bin/sh\nexit 0\n' > "$1/bin/opkg"
        cat > "$1/bin/tar" <<EOF
#!/bin/sh
[ "\${1:-}" = --version ] && exit 0
touch "$1/used"
exec "$REAL_TAR" "\$@"
EOF
    fi
    chmod 755 "$1"/bin/*
}

install() {  # install OPT
    PATH="$1/bin:$1/sbin:$PATH" OC_OPT=$1 \
        OC_DEMO_ROOT=$root OC_STATE_DIR=$root/usr/data/opencreator OC_MACHINE= OC_PID= \
        OC_KERNEL_PACKAGE=2.0.7 OC_NEW_INSTALL_MIN_KB=0 OC_MIN_FREE_KB=0 OC_SKIP_BACKUP=0 \
        /bin/sh "$REPO_ROOT/scripts/install.sh" install "$PAYLOAD" "$root/backup" soc fluidd yes 2>&1 || :
}

new_root broken_root
fake_opt "$TEST_DIR/broken" broken
out=$(install "$TEST_DIR/broken")
if printf '%s\n' "$out" | grep -q '^ERROR'; then
    fail "broken Entware stopped the install: $(printf '%s\n' "$out" | grep '^ERROR' | head -n 1)"
fi
printf '%s\n' "$out" | grep -q '^STAGE Running 01-step.sh' || fail "broken Entware: install never reached its steps"
printf '%s\n' "$out" | grep -q '^WARN Entware on .* does not work' || fail "no broken-Entware warning"

new_root working_root
fake_opt "$TEST_DIR/working" working
out=$(install "$TEST_DIR/working")
if printf '%s\n' "$out" | grep -q '^ERROR'; then fail "working Entware: $(printf '%s\n' "$out" | grep '^ERROR' | head -n 1)"; fi
if printf '%s\n' "$out" | grep -q '^WARN Entware'; then fail "working Entware reported broken"; fi
[ -f "$TEST_DIR/working/used" ] || fail "the backup didn't use a working Entware's tar"

# A brand-new printer: no Entware when install.sh starts. The first step
# installs it, and the next step must find its git on PATH.
new_root fresh_root
FRESH=$TEST_DIR/fresh
cat > "$PAYLOAD/installers/soc/01-step.sh" <<EOF
#!/bin/sh
mkdir -p "$FRESH/bin" "$FRESH/sbin"
printf '#!/bin/sh\nexit 0\n' > "$FRESH/bin/opkg"
printf '#!/bin/sh\ntouch "$FRESH/git-ran"\n' > "$FRESH/bin/git"
chmod 755 "$FRESH/bin/opkg" "$FRESH/bin/git"
EOF
printf '#!/bin/sh\ngit clone x y\n' > "$PAYLOAD/installers/soc/02-step.sh"
out=$(install "$FRESH")
if printf '%s\n' "$out" | grep -q '^ERROR'; then fail "fresh printer: $(printf '%s\n' "$out" | grep '^ERROR' | head -n 1)"; fi
[ -f "$FRESH/git-ran" ] || fail "fresh printer: the step after Entware's didn't find its git"

printf 'test_broken_entware passed\n'
