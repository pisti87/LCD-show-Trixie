#!/bin/bash
# Desktop resolution of the LCD (Raspberry Pi OS Trixie and newer).
#   sudo ./resolution.sh            menu
#   sudo ./resolution.sh 640x480    desktop laid out at 640x480, scaled to the panel
#   sudo ./resolution.sh native     the panel's own pixel size (sharpest)
DIR=$(cd "$(dirname "$0")" && pwd)
if [ ! -f "${LCDSHOW_ROOT:-}/etc/lcd-show/state" ]; then
    echo "Install the LCD driver first (e.g. sudo ./LCD28-show)." >&2
    exit 1
fi
exec sudo --preserve-env=LCDSHOW_NO_REBOOT bash "$DIR/trixie/lcd-trixie.sh" resolution "$@"
