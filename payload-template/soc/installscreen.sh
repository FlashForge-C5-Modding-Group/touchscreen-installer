#!/bin/sh
# installscreen.sh happyscreen | grumpyscreen
# Downloads the screen's latest release binary (always named as the screen,
# no archive) directly from GitHub releases, verifies it's actually an ELF
# binary, and installs it.
set -eu
: "${OC_PAYLOAD:?}"
: "${OC_BACKUP:?}"
DEMO_ROOT=${OC_DEMO_ROOT:-}
. "$OC_PAYLOAD/common/install-helpers.sh"

die() { echo "ERROR $*"; exit 1; }

ASSET=${1:-}
case $ASSET in
    happyscreen) NAME=HappyScreen REPO=FlashForge-C5-Modding-Group/HappyScreen ;;
    grumpyscreen) NAME=GrumpyScreen REPO=FlashForge-C5-Modding-Group/grumpyscreen ;;
    *) die "unknown touchscreen: $ASSET" ;;
esac
destination="$DEMO_ROOT/usr/data/$ASSET"

url=$(oc_github_latest_asset_url "$REPO" "$ASSET") || die "could not find a $ASSET release asset for $REPO"

tag=$(basename "$(dirname "$url")")
mkdir -p "$destination"
if [ -f "$destination/$ASSET" ] &&
    grep -q "\"version\": \"$tag\"" "$destination/release_info.json" 2>/dev/null; then
    echo "STAGE $NAME $tag already installed"
else
    if [ -f "$destination/$ASSET" ]; then
        cp -p "$destination/$ASSET" "$OC_BACKUP/$ASSET.previous"
    fi
    echo "STAGE Downloading latest $NAME release"
    oc_download "$url" "$destination/$ASSET.new"
    magic=$(dd if="$destination/$ASSET.new" bs=1 skip=1 count=3 2>/dev/null)
    [ "$magic" = ELF ] || die "downloaded $NAME binary is not ELF"
    chmod 755 "$destination/$ASSET.new"
    mv "$destination/$ASSET.new" "$destination/$ASSET"
fi

# Moonraker's update manager ("executable" type) reads the installed version
# from here and compares it with the latest release's tag.
printf '{"project_name": "%s", "project_owner": "%s", "version": "%s", "asset_name": "%s"}\n' \
    "$ASSET" "${REPO%%/*}" "$tag" "$ASSET" > "$destination/release_info.json"
MOONRAKER_CONF=$DEMO_ROOT/usr/data/opencreator/klipper/config/moonraker.conf
if [ "${OC_MODE:-}" = soc ] && [ -f "$MOONRAKER_CONF" ] &&
    ! grep -q "^\[update_manager $ASSET\]" "$MOONRAKER_CONF"; then
    echo "STAGE Adding $NAME to Moonraker's update manager"
    printf '\n[update_manager %s]\ntype: executable\nchannel: stable\nrepo: %s\npath: /usr/data/%s\nis_system_service: False\n' \
        "$ASSET" "$REPO" "$ASSET" >> "$MOONRAKER_CONF"
fi
oc_screens_off "$NAME"
chmod 755 "$destination/$ASSET"
sync
echo "STAGE $NAME installed"
