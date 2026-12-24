#!/bin/sh
# HappyScreen, GrumpyScreen and HelixScreen: the chosen one is downloaded from
# its releases and is the only one left executable, on an install and in Update Configs.
set -eu

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/oc-test-screen.XXXXXX")
trap 'rm -rf "$TEST_DIR"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    cat "$TEST_DIR/out" >&2 || true
    exit 1
}

root=$TEST_DIR/root
data=$root/usr/data
conf=$data/opencreator/klipper/config/moonraker.conf

# GitHub: latest/download redirects to the tag, unless there is no release
mkdir -p "$TEST_DIR/bin" "$TEST_DIR/backup"
cat > "$TEST_DIR/bin/curl" <<'EOF'
#!/bin/sh
for url in "$@"; do :; done
[ ! -f "$TEST_NO_RELEASE" ] || exit 22
case "$*" in
    *redirect_url*) echo "$url" | sed 's|/releases/latest/download/|/releases/download/1.2.3/|' ;;
    *) exit 1 ;;
esac
EOF
cat > "$TEST_DIR/bin/wget" <<'EOF'
#!/bin/sh
echo "$4" >> "$TEST_URLS"
printf '\177ELF %s' "$4" > "$3"
EOF
chmod 755 "$TEST_DIR"/bin/*
export PATH="$TEST_DIR/bin:$PATH" TEST_URLS="$TEST_DIR/urls" TEST_NO_RELEASE="$TEST_DIR/no-release"

screens_on() {
    for f in happyscreen/happyscreen grumpyscreen/grumpyscreen helixscreen/bin/helix-screen; do
        [ ! -x "$data/$f" ] || printf '%s ' "${f##*/}"
    done
}
printer() {
    rm -rf "$root" "$TEST_URLS" "$TEST_NO_RELEASE"
    mkdir -p "$root/usr/prog" "$data/helixscreen/bin" "$(dirname "$conf")"
    printf '#!/bin/sh\nMACHINE=Creator5Pro\nPID=0029\n' > "$root/usr/prog/app_startup.sh"
    chmod 755 "$root/usr/prog/app_startup.sh"
    echo helix > "$data/helixscreen/bin/helix-screen"
    chmod 755 "$data/helixscreen/bin/helix-screen"
    echo '[server]' > "$conf"
}
step() {  # step TOUCHSCREEN: the installer's screen steps
    for s in "$REPO_ROOT"/payload-template/installers/soc/3[02]-*.sh; do
        OC_DEMO_ROOT=$root OC_PAYLOAD=$REPO_ROOT/payload-template OC_BACKUP=$TEST_DIR/backup OC_MODE=soc \
            OC_TOUCHSCREEN=$1 /bin/sh "$s" > "$TEST_DIR/out" 2>&1 || return 1
    done
}

printer
step happy || fail "HappyScreen step failed"
[ "$(screens_on)" = "happyscreen " ] || fail "on after installing HappyScreen: $(screens_on)"
[ "$(cat "$TEST_URLS")" = https://github.com/FlashForge-C5-Modding-Group/HappyScreen/releases/download/1.2.3/happyscreen ] ||
    fail "HappyScreen came from $(cat "$TEST_URLS")"
grep -q '"version": "1.2.3", "asset_name": "happyscreen"' "$data/happyscreen/release_info.json" || fail "release_info.json"
step happy || fail "a second time failed"
[ "$(wc -l < "$TEST_URLS")" -eq 1 ] || fail "the same release was downloaded again"
[ "$(grep -c '^\[update_manager happyscreen\]' "$conf")" -eq 1 ] || fail "update manager entry"
step yes || fail "GrumpyScreen step failed"
[ "$(screens_on)" = "grumpyscreen " ] || fail "on after installing GrumpyScreen: $(screens_on)"
[ -f "$data/happyscreen/happyscreen" ] || fail "HappyScreen was not kept"

# no release: a visible error, and nothing turned off
printer
: > "$TEST_NO_RELEASE"
if step happy; then fail "installed without a release"; fi
grep -q '^ERROR could not find a happyscreen release' "$TEST_DIR/out" || fail "no error for a missing release"
[ "$(screens_on)" = "helix-screen " ] || fail "a failed install changed the screen"

# Update Configs between screens that are already there
printer
for s in happyscreen grumpyscreen; do
    mkdir -p "$data/$s"; echo x > "$data/$s/$s"; echo x > "$data/$s/$s.cfg"
done
previous=helix
for want in happy yes helix no happy; do
    printf '{\n  "installer_version": "0",\n  "mode": "soc",\n  "web_ui": "fluidd",\n  "touchscreen": "%s",\n  "backup": ""\n}\n' \
        "$previous" > "$data/opencreator/install.json"
    [ "$want" != helix ] || { previous=$want; continue; }  # its step needs a whole zip
    OC_DEMO_ROOT=$root OC_STATE_DIR=$data/opencreator /bin/sh "$REPO_ROOT/scripts/install.sh" reconfigure \
        "$REPO_ROOT/payload-template" "$TEST_DIR/backup" soc fluidd "$want" > "$TEST_DIR/out" 2>&1 || fail "Update Configs to $want"
    case $want in
        happy) expected="happyscreen " ;;
        yes) expected="grumpyscreen " ;;
        no) expected= ;;
    esac
    [ "$(screens_on)" = "$expected" ] || fail "on after choosing $want: $(screens_on)"
    grep -q "\"touchscreen\": \"$want\"" "$data/opencreator/install.json" || fail "$want was not recorded"
    previous=$want
done

printf 'test_touchscreen_choice passed\n'
