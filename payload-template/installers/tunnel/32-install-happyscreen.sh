#!/bin/sh
set -eu
: "${OC_PAYLOAD:?}"
: "${OC_TOUCHSCREEN:?}"
[ "$OC_TOUCHSCREEN" = happy ] || { echo "STAGE HappyScreen skipped"; exit 0; }
installer=$OC_PAYLOAD/soc/installscreen.sh
[ -f "$installer" ] || { echo "ERROR Missing HappyScreen installer: $installer"; exit 1; }
echo "STAGE Installing HappyScreen touchscreen"
/bin/sh "$installer" happyscreen
echo "STAGE HappyScreen: set host under [moonraker] in /usr/data/happyscreen/happyscreen.cfg to your SBC's IP"
