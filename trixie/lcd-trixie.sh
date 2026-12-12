#!/bin/bash
#
# LCD-show for Raspberry Pi OS Trixie (Debian 13) and newer.
#
# The old LCD-show scripts drive the SPI panels with the legacy fbtft
# framebuffer driver and start X11 by hand. On Trixie the desktop is labwc on
# Wayland, which can only draw on DRM/KMS displays, so the panel stays white or
# only shows a text console. This installer uses the kernel's DRM drivers
# instead, so the panel becomes a normal display output of the desktop:
#
#   * 8-bit SPI panels (LCD24, LCD28, LCD32, LCD24-3A+, NANO24):
#       panel-mipi-dbi driver (stock "mipi-dbi-spi" overlay) with the original
#       init sequence stored in /lib/firmware/lcdshow-<controller>-r<rot>.bin
#   * ILI9486 3.5" panels with 16-bit interface (LCD35, MHS35, LCD154):
#       ili9486 DRM driver (stock "piscreen,drm" overlay)
#   * 16-bit panels with other controllers (MHS24, MHS32, MHS35B, MHS35IPS,
#       MHS40, MIS35): no DRM driver exists for them, so these keep fbtft and
#       run the desktop on X11 with the fbdev driver, started by the normal
#       display manager (no console autologin / startx hacks).
#   * HDMI panels: KMS video mode on the kernel command line, touch overlay,
#       rotation through the compositor.
#   * DPI panels: stock vc4-kms-dpi-generic overlay (experimental).
#
# Touch calibration is converted from LCD-show's own X11 calibration files into
# a libinput calibration matrix (udev), which works for Wayland and X11 alike.
#
# Usage:
#   sudo ./trixie/lcd-trixie.sh install <MODEL> [rotation]
#   sudo ./trixie/lcd-trixie.sh rotate <rotation>
#   sudo ./trixie/lcd-trixie.sh resolution [WxH|native]   (no argument: menu)
#   sudo ./trixie/lcd-trixie.sh restore
#   ./trixie/lcd-trixie.sh status
#   ./trixie/lcd-trixie.sh list
#   ./trixie/lcd-trixie.sh is-modern      (exit 0 on Trixie or newer)
#
# rotation works like in the old scripts: 0, 90, 180, 270 relative to the
# default orientation of the panel (360/450 = flip, HDMI panels only).
#
# resolution: the desktop size, e.g. 640x480 on a 320x240 panel. The desktop
# is laid out at that size and scaled down to the panel, so more fits on the
# screen (text gets smaller). "native" = the panel's own pixel size.
#
# Environment:
#   LCDSHOW_NO_REBOOT=1     do not reboot at the end
#   LCDSHOW_SPEED=<Hz>      override the SPI clock of the panel
#   LCDSHOW_RGB=1           8-bit SPI panels: use RGB instead of BGR colour
#                           order (if red and blue are swapped)
#   LCDSHOW_FORCE_MODERN=1  use this installer on Bookworm too
#   LCDSHOW_LEGACY=1        never use this installer (old scripts only)
#   LCDSHOW_ROOT=<dir>      test mode: work on a copy of / in <dir>, run no
#                           system commands

set -u

SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(dirname "$SELF_DIR")
R="${LCDSHOW_ROOT:-}"

STATE_DIR="$R/etc/lcd-show"
STATE_FILE="$STATE_DIR/state"
SESSION_CONF="$STATE_DIR/session.conf"
LIB_DIR="$R/usr/local/lib/lcd-show"
UDEV_RULE="$R/etc/udev/rules.d/90-lcd-show.rules"
AUTOSTART="$R/etc/xdg/autostart/lcd-show-session.desktop"
XORG_CONF="$R/etc/X11/xorg.conf.d/99-lcd-show.conf"
FW_DIR="$R/lib/firmware"
BLOCK_BEGIN="# >>> LCD-show >>>"
BLOCK_END="# <<< LCD-show <<<"
DISABLED_PREFIX="#lcd-show-disabled# "

if [ -d "$R/boot/firmware" ]; then
    BOOT="$R/boot/firmware"
else
    BOOT="$R/boot"
fi
CONFIG="$BOOT/config.txt"
CMDLINE="$BOOT/cmdline.txt"
OVERLAYS="$BOOT/overlays"

TS=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR="$R/var/backups/lcd-show/$TS"

# ----------------------------------------------------------------------------
# helpers

info() { printf '\033[32m[LCD-show]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[LCD-show] WARNING:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m[LCD-show] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# Run a system command (only logged in test mode).
run() {
    if [ -n "$R" ]; then
        echo "[test] $*" >> "$R/commands.log"
        return 0
    fi
    "$@"
}

need_root() {
    if [ -z "$R" ] && [ "$(id -u)" -ne 0 ]; then
        die "please run with sudo"
    fi
}

debian_major() {
    local v
    v=$(cat "$R/etc/debian_version" 2>/dev/null)
    v=${v%%.*}
    case "$v" in
        ''|*[!0-9]*) echo 0 ;;
        *) echo "$v" ;;
    esac
}

is_modern() {
    [ "${LCDSHOW_LEGACY:-0}" = 1 ] && return 1
    [ "${LCDSHOW_FORCE_MODERN:-0}" = 1 ] && return 0
    [ "$(debian_major)" -ge 13 ]
}

backup_file() {
    local f=$1 rel
    [ -e "$f" ] || return 0
    rel=${f#"$R"}
    mkdir -p "$BACKUP_DIR$(dirname "$rel")"
    cp -a "$f" "$BACKUP_DIR$rel"
}

# Move a file into the backup directory.
retire_file() {
    local f=$1
    [ -e "$f" ] || [ -L "$f" ] || return 0
    backup_file "$f"
    rm -f "$f"
    info "removed ${f#"$R"} (saved in ${BACKUP_DIR#"$R"})"
}

install_file() {   # src dst mode
    mkdir -p "$(dirname "$2")"
    cp -f "$1" "$2"
    chmod "$3" "$2"
}

desktop_users() {
    local u
    for u in "$R"/home/*; do
        [ -d "$u" ] && echo "$u"
    done
}

# ----------------------------------------------------------------------------
# model table

ALL_MODELS="LCD24 LCD28 LCD32 LCD24-3A+ NANO24 LCD35 MHS35 LCD154 MHS24 MHS32
MHS35B MHS35IPS MHS40 MIS35 LCD5 LCD55 LCD7B LCD7C LCD7H LCD7S LCD101H LCD101S
LCD101TMP LCD101Y MPI3508 MPI3508_480_320 MPI4008 MPI4009 MPI5001 MPI5094
MHS40C DPI5_7_800_480 DPI7_1024_600"

# Resistive touch overlay line used by LCD-show for most HDMI panels
ADS_HDMI="dtoverlay=ads7846,cs=1,penirq=25,penirq_pull=2,speed=50000,keep_vref_on=0,swapxy=0,pmax=255,xohms=150,xmin=200,xmax=3900,ymin=200,ymax=3900"

load_model() {
    MODEL=$1
    KIND=""            # dbi | ili9486 | fbtft | hdmi | dpi
    CTRL=""; NATIVE_W=0; NATIVE_H=0; RST=0; DC=0; SPEED=0
    DEF_ROT=0          # default rotation (same numbers as the old scripts)
    TOUCH=none         # ads7846 | piscreen | ft6236 | goodix | usb | none
    TOUCH_LINE=""      # extra dtoverlay line for the touch controller
    CAL_ID=""          # usr/99-calibration.conf-<CAL_ID>-<rot>
    TOUCH_OFF=0        # rotation offset between display and touch files
    AXMIN=0; AXMAX=4095; AYMIN=0; AYMAX=4095
    KSWAP=0            # 1 = our overlay swaps X/Y compared to LCD-show's
    OVL_SRC=""; OVL_NAME=""
    HDMI_W=0; HDMI_H=0; VIDEO=""
    DPI_LINE=""
    PRE_LINES=()       # config.txt lines before the display overlay

    case "$MODEL" in
        LCD24|LCD28|LCD32|LCD24-3A+)
            KIND=dbi; CTRL=ili9340; NATIVE_W=240; NATIVE_H=320
            RST=27; DC=22; SPEED=16000000; DEF_ROT=270
            [ "$MODEL" = "LCD24-3A+" ] && DEF_ROT=90
            TOUCH=ads7846; CAL_ID=32
            TOUCH_LINE="dtoverlay=ads7846,cs=1,penirq=17,penirq_pull=2,speed=2000000,xohms=60,pmax=255"
            ;;
        NANO24)
            KIND=dbi; CTRL=st7789v; NATIVE_W=240; NATIVE_H=320
            RST=25; DC=24; SPEED=32000000; DEF_ROT=90
            TOUCH=ft6236; CAL_ID=nano24; AXMAX=239; AYMAX=319
            PRE_LINES=("dtparam=i2c_arm=on" "dtoverlay=spi0-2cs,cs1_pin=4")
            TOUCH_LINE="dtoverlay=lcdshow-ft6236"
            ;;
        LCD35)
            KIND=ili9486; SPEED=16000000; DEF_ROT=90
            TOUCH=piscreen; CAL_ID=35; KSWAP=1
            ;;
        MHS35|LCD154)
            KIND=ili9486; SPEED=32000000; DEF_ROT=90
            TOUCH=piscreen; CAL_ID=mhs35; KSWAP=1
            ;;
        MHS24)    KIND=fbtft; OVL_SRC=mhs24-overlay.dtb;    DEF_ROT=90;  TOUCH=ads7846; CAL_ID=mhs24 ;;
        MHS32)    KIND=fbtft; OVL_SRC=mhs32-overlay.dtb;    DEF_ROT=270; TOUCH=ads7846; CAL_ID=mhs32 ;;
        MHS35IPS) KIND=fbtft; OVL_SRC=mhs35ips-overlay.dtb; DEF_ROT=90;  TOUCH=ads7846; CAL_ID=mhs35ips ;;
        MHS40)    KIND=fbtft; OVL_SRC=mhs395-overlay.dtb;   DEF_ROT=90;  TOUCH=ads7846; CAL_ID=mhs395 ;;
        MIS35)    KIND=fbtft; OVL_SRC=mis35-overlay.dtb;    DEF_ROT=90;  TOUCH=ads7846; CAL_ID=mis35 ;;
        MHS35B)
            KIND=fbtft; OVL_SRC=mhs35b-overlay.dtb; DEF_ROT=90
            TOUCH=goodix; CAL_ID=mhs35b; AXMAX=319; AYMAX=479
            PRE_LINES=("dtparam=i2c_arm=on")
            TOUCH_LINE="dtoverlay=lcdshow-goodix"
            ;;
        LCD5)
            KIND=hdmi; HDMI_W=800; HDMI_H=480; VIDEO="800x480M@60"
            TOUCH=ads7846; TOUCH_LINE=$ADS_HDMI; CAL_ID=5
            AXMIN=200; AXMAX=3900; AYMIN=200; AYMAX=3900
            ;;
        LCD7B|MPI5001)
            KIND=hdmi; HDMI_W=800; HDMI_H=480; VIDEO="800x480M@60"; TOUCH=usb ;;
        LCD7C|LCD7H|LCD7S)
            KIND=hdmi; HDMI_W=1024; HDMI_H=600; VIDEO="1024x600M@60"; TOUCH=usb ;;
        LCD101H)
            KIND=hdmi; HDMI_W=1024; HDMI_H=600; TOUCH=usb ;;
        LCD101S|LCD101Y)
            KIND=hdmi; HDMI_W=1280; HDMI_H=800; VIDEO="1280x800M@60"; TOUCH=usb ;;
        LCD101TMP)
            KIND=hdmi; HDMI_W=800; HDMI_H=1280; DEF_ROT=270; TOUCH=usb ;;
        LCD55)
            KIND=hdmi; HDMI_W=1920; HDMI_H=1080; TOUCH=usb; TOUCH_OFF=90 ;;
        MPI3508|MPI3508_480_320)
            KIND=hdmi; HDMI_W=640; HDMI_H=480; VIDEO="640x480M@60"
            if [ "$MODEL" = MPI3508_480_320 ]; then
                HDMI_W=480; HDMI_H=320; VIDEO="480x320M@60"
            fi
            TOUCH=ads7846; TOUCH_LINE=$ADS_HDMI; CAL_ID=3508
            AXMIN=200; AXMAX=3900; AYMIN=200; AYMAX=3900
            ;;
        MPI4008|MPI4009)
            KIND=hdmi; HDMI_W=480; HDMI_H=800; VIDEO="480x800M@60"; DEF_ROT=270
            [ "$MODEL" = MPI4009 ] && VIDEO="480x800M@65"
            TOUCH=ads7846; TOUCH_LINE=$ADS_HDMI; CAL_ID=397
            [ "$MODEL" = MPI4009 ] && CAL_ID=3971
            AXMIN=200; AXMAX=3900; AYMIN=200; AYMAX=3900
            ;;
        MHS40C)
            KIND=hdmi; HDMI_W=800; HDMI_H=480; VIDEO="800x480M@60"
            TOUCH=ads7846; CAL_ID=mhs397
            TOUCH_LINE="dtoverlay=ads7846,cs=1,penirq=17,penirq_pull=2,speed=1000000,keep_vref_on=1,swapxy=1,pmax=255,xohms=60,xmin=200,xmax=3900,ymin=200,ymax=3900"
            AXMIN=200; AXMAX=3900; AYMIN=200; AYMAX=3900
            ;;
        MPI5094)
            KIND=hdmi; HDMI_W=800; HDMI_H=480; VIDEO="800x480M@60"
            TOUCH=goodix; TOUCH_LINE="dtoverlay=lcdshow-goodix"
            PRE_LINES=("dtparam=i2c_arm=on")
            ;;
        DPI7_1024_600)
            KIND=dpi; TOUCH=goodix
            DPI_LINE="dtoverlay=vc4-kms-dpi-generic,clock-frequency=45000000,hactive=1024,hfp=160,hsync=20,hbp=140,vactive=600,vfp=12,vsync=3,vbp=20,rgb666-padhi"
            PRE_LINES=("dtoverlay=i2c5,pins_10_11")
            TOUCH_LINE="dtoverlay=lcdshow-goodix-dpi,interrupt=26,reset=18"
            ;;
        DPI5_7_800_480)
            KIND=dpi; TOUCH=goodix
            DPI_LINE="dtoverlay=vc4-kms-dpi-generic,clock-frequency=33000000,hactive=800,hfp=210,hsync=1,hbp=46,vactive=480,vfp=22,vsync=1,vbp=23,rgb666-padhi"
            PRE_LINES=("dtoverlay=i2c5,pins_10_11")
            TOUCH_LINE="dtoverlay=lcdshow-goodix-dpi,interrupt=26,reset=18"
            ;;
        *)
            return 1 ;;
    esac
    [ -n "$OVL_SRC" ] && OVL_NAME="lcdshow-${OVL_SRC%-overlay.dtb}"
    if [ -n "${LCDSHOW_SPEED:-}" ] && [ "$SPEED" -gt 0 ]; then
        SPEED=$LCDSHOW_SPEED
    fi
    return 0
}

touch_device_name() {
    case "$TOUCH" in
        ads7846|piscreen) echo "ADS7846 Touchscreen" ;;
        goodix) echo "Goodix Capacitive TouchScreen" ;;
        *) echo "" ;;
    esac
}

output_name() {
    case "$KIND" in
        dbi|ili9486) echo "SPI-1" ;;
        hdmi) echo "HDMI-A-1" ;;
        dpi) echo "DPI-1" ;;
        *) echo "" ;;
    esac
}

# Rotation actually used, from the user's relative value (like rotate.sh).
effective_rotation() {
    local rel=${1:-0}
    case "$rel" in
        0|90|180|270) echo $(( (DEF_ROT + rel) % 360 )) ;;
        360|450)
            [ "$KIND" = hdmi ] || [ "$KIND" = dpi ] || return 1
            echo "$rel" ;;
        *) return 1 ;;
    esac
}

rot_suffix() {   # 360/450 -> FLIP-H/FLIP-V
    case "$1" in
        360) echo FLIP-H ;;
        450) echo FLIP-V ;;
        *) echo "$1" ;;
    esac
}

# ----------------------------------------------------------------------------
# touch calibration

# Convert an X11 evdev calibration ("Calibration" minx maxx miny maxy and
# "SwapAxes") into a libinput calibration matrix. evdev swaps first, then maps
# [min,max] of each axis to the screen; libinput works on 0..1 coordinates.
evdev_to_matrix() {
    local file=$1
    awk -v axmin="$AXMIN" -v axmax="$AXMAX" -v aymin="$AYMIN" -v aymax="$AYMAX" \
        -v kswap="$KSWAP" '
        tolower($0) ~ /option[ \t]+"calibration"/ {
            n = split($0, q, "\"")
            split(q[4], c, " ")
            minx = c[1]; maxx = c[2]; miny = c[3]; maxy = c[4]; have = 1
        }
        tolower($0) ~ /option[ \t]+"swapaxes"/ {
            n = split($0, q, "\""); swap = (q[4] + 0 != 0)
        }
        END {
            if (!have || maxx == minx || maxy == miny) exit 1
            s = (swap + kswap) % 2
            ax = (axmax - axmin) / (maxx - minx); cx = (axmin - minx) / (maxx - minx)
            ay = (aymax - aymin) / (maxy - miny); cy = (aymin - miny) / (maxy - miny)
            if (s == 0)
                printf "%.6f 0 %.6f 0 %.6f %.6f\n", ax, cx, ay, cy
            else
                printf "0 %.6f %.6f %.6f 0 %.6f\n", ax, cx, ay, cy
        }' "$file"
}

libinput_conf_matrix() {
    awk 'tolower($0) ~ /calibrationmatrix/ {
            n = split($0, q, "\""); split(q[4], m, " ")
            printf "%s %s %s %s %s %s\n", m[1], m[2], m[3], m[4], m[5], m[6]; found = 1; exit
         }
         END { if (!found) exit 1 }' "$1"
}

# Prints the libinput matrix for the current model and rotation $1, or
# nothing if no calibration is known.
touch_matrix() {
    local rot=$1 suffix f
    suffix=$(rot_suffix "$(( rot < 360 ? (rot + TOUCH_OFF) % 360 : rot ))")
    if [ "$TOUCH" = usb ] || { [ "$TOUCH" = goodix ] && [ -z "$CAL_ID" ]; }; then
        f="$REPO_DIR/usr/40-libinput.conf-$suffix"
        [ -f "$f" ] && libinput_conf_matrix "$f"
        return 0
    fi
    [ -n "$CAL_ID" ] || return 0
    f="$REPO_DIR/usr/99-calibration.conf-$CAL_ID-$suffix"
    if [ ! -f "$f" ] && [ "$rot" = "$DEF_ROT" ]; then
        f="$REPO_DIR/usr/99-calibration.conf-$CAL_ID"
    fi
    if [ -f "$f" ]; then
        evdev_to_matrix "$f"
    else
        warn "no touch calibration for $MODEL at rotation $rot; touch may be rotated"
    fi
}

udev_touch_match() {
    case "$TOUCH" in
        ads7846|piscreen) echo 'ATTRS{name}=="ADS7846 Touchscreen"' ;;
        goodix) echo 'ATTRS{name}=="Goodix Capacitive TouchScreen"' ;;
        ft6236) echo 'DRIVERS=="edt_ft5x06"' ;;
        usb) echo 'ENV{ID_BUS}=="usb"' ;;
    esac
}

fb_name_glob() {
    case "$KIND" in
        dbi) echo "panel-mipi-dbi*" ;;
        ili9486) echo "ili9486*" ;;
        fbtft) echo "fb_*" ;;
    esac
}

write_udev_rules() {
    local rot=$1 matrix match glob
    matrix=$(touch_matrix "$rot")
    [ "$matrix" = "1 0 0 0 1 0" ] && matrix=""   # identity: nothing to do
    match=$(udev_touch_match)
    glob=$(fb_name_glob)
    mkdir -p "$(dirname "$UDEV_RULE")"
    {
        echo "# Generated by LCD-show ($MODEL, rotation $rot) - lcd-trixie.sh"
        if [ -n "$matrix" ] && [ -n "$match" ]; then
            echo "# Touch calibration for libinput (Wayland and X11)"
            echo "ACTION==\"add|change\", SUBSYSTEM==\"input\", KERNEL==\"event*\", ENV{ID_INPUT_TOUCHSCREEN}==\"1\", $match, ENV{LIBINPUT_CALIBRATION_MATRIX}=\"$matrix\""
        fi
        if [ -n "$glob" ]; then
            echo "# Show the text console on the LCD; /dev/fb_lcdshow for X11 fbdev"
            echo "ACTION==\"add\", SUBSYSTEM==\"graphics\", KERNEL==\"fb[0-9]*\", ATTR{name}==\"$glob\", SYMLINK+=\"fb_lcdshow\", RUN+=\"/usr/local/lib/lcd-show/lcd-show-console %k\""
        fi
    } > "$UDEV_RULE"
    [ -n "$matrix" ] && info "touch calibration matrix: $matrix"
}

# Tell labwc which output the touchscreen belongs to (matters when an HDMI
# monitor is connected too) and turn taps into mouse clicks.
LABWC_BEGIN="<!-- LCD-show begin -->"
LABWC_END="<!-- LCD-show end -->"

labwc_strip() {
    local f=$1
    [ -f "$f" ] || return 0
    grep -qF "$LABWC_BEGIN" "$f" || return 0
    sed -i "/$LABWC_BEGIN/,/$LABWC_END/d" "$f"
}

labwc_add() {
    local f=$1 name=$2 out=$3 tmp
    labwc_strip "$f"
    if [ ! -f "$f" ]; then
        mkdir -p "$(dirname "$f")"
        printf '<?xml version="1.0"?>\n<openbox_config xmlns="http://openbox.org/3.4/rc">\n</openbox_config>\n' > "$f"
    fi
    if ! grep -q '</openbox_config>\|</labwc_config>' "$f"; then
        warn "cannot add touch mapping to ${f#"$R"} (unexpected format)"
        return 0
    fi
    tmp=$(mktemp)
    awk -v b="$LABWC_BEGIN" -v e="$LABWC_END" -v name="$name" -v out="$out" '
        /<\/(openbox|labwc)_config>/ && !done {
            print "  " b
            print "  <touch deviceName=\"" name "\" mapToOutput=\"" out "\" mouseEmulation=\"yes\"/>"
            print "  " e
            done = 1
        }
        { print }' "$f" > "$tmp"
    cat "$tmp" > "$f"
    rm -f "$tmp"
}

labwc_files() {
    echo "$R/etc/xdg/labwc/rc.xml"
    local h
    while read -r h; do
        [ -n "$h" ] && [ -f "$h/.config/labwc/rc.xml" ] && echo "$h/.config/labwc/rc.xml"
    done < <(desktop_users)
}

write_labwc() {
    local name out f
    name=$(touch_device_name)
    out=$(output_name)
    while read -r f; do labwc_strip "$f"; done < <(labwc_files)
    [ -n "$name" ] && [ -n "$out" ] || return 0
    while read -r f; do
        backup_file "$f"
        labwc_add "$f" "$name" "$out"
    done < <(labwc_files)
}

# ----------------------------------------------------------------------------
# config.txt / cmdline.txt

config_strip_block() {
    [ -f "$CONFIG" ] || return 0
    sed -i "/^$BLOCK_BEGIN/,/^$BLOCK_END/d" "$CONFIG"
}

# Disable settings written by the old LCD-show scripts (outside our block).
# They are kept as comments with a marker, nothing is deleted.
config_disable_legacy() {
    local re
    re='^(dtoverlay=(tft35a|tft9341|tft7789|mhs24|mhs32|mhs35|mhs35b|mhs35ips|mhs395|mis35|waveshare35a|waveshare32b|piscreen|mipi-dbi-spi|ads7846|goodix|goodix_dpi|qddpi18|qddpi24|ft6236|spi0-2cs|i2c5|lcdshow-[a-z0-9-]+)([,:].*)?|hdmi_cvt.*|hdmi_group=.*|hdmi_mode=.*|hdmi_drive=.*|hdmi_timings=.*|display_rotate=.*|display_hdmi_rotate=.*|enable_dpi_lcd=.*|display_default_lcd=.*|dpi_[a-z_]+=.*|config_hdmi_boost=.*)[[:space:]]*$'
    if grep -Eq "$re" "$CONFIG"; then
        grep -E "$re" "$CONFIG" | while read -r l; do info "config.txt: disabling old setting: $l"; done
        sed -i -E "s/$re/${DISABLED_PREFIX}&/" "$CONFIG"
    fi
}

# Old LCD-show versions comment out the KMS driver; the new drivers need it.
config_ensure_kms() {
    if grep -Eq '^[[:space:]]*dtoverlay=vc4-kms-v3d' "$CONFIG"; then
        return 0
    fi
    if grep -Eq '^[[:space:]]*#+[[:space:]]*dtoverlay=vc4-kms-v3d' "$CONFIG"; then
        sed -i -E '0,/^[[:space:]]*#+[[:space:]]*dtoverlay=vc4-kms-v3d/s//dtoverlay=vc4-kms-v3d/' "$CONFIG"
        info "config.txt: re-enabled dtoverlay=vc4-kms-v3d"
    else
        NEED_KMS_LINE=1
    fi
}

config_add_block() {
    local rot=$1 line
    {
        echo "$BLOCK_BEGIN"
        echo "# $MODEL, rotation $rot - managed by trixie/lcd-trixie.sh, do not edit"
        echo "[all]"
        [ "${NEED_KMS_LINE:-0}" = 1 ] && echo "dtoverlay=vc4-kms-v3d"
        case "$KIND" in
            dbi)
                local w=$NATIVE_W h=$NATIVE_H
                if [ "$rot" = 90 ] || [ "$rot" = 270 ]; then w=$NATIVE_H; h=$NATIVE_W; fi
                echo "dtparam=spi=on"
                for line in "${PRE_LINES[@]}"; do echo "$line"; done
                echo "dtoverlay=mipi-dbi-spi,spi0-0,speed=$SPEED"
                # firmware file /lib/firmware/lcdshow-<ctrl>-r<rot>.bin
                printf '%s\n' "dtparam=compatible=$(fw_base "$rot")\\0panel-mipi-dbi-spi"
                echo "dtparam=width=$w,height=$h"
                echo "dtparam=reset-gpio=$RST,dc-gpio=$DC"
                echo "dtparam=write-only"
                ;;
            ili9486)
                echo "dtparam=spi=on"
                # The DRM driver's rotation is 90 degrees ahead of fbtft's
                echo "dtoverlay=piscreen,drm,speed=$SPEED,rotate=$(( (rot + 90) % 360 )),xohms=60"
                ;;
            fbtft)
                echo "dtparam=spi=on"
                for line in "${PRE_LINES[@]}"; do echo "$line"; done
                echo "dtoverlay=$OVL_NAME,rotate=$rot"
                ;;
            hdmi)
                echo "hdmi_force_hotplug=1"
                for line in "${PRE_LINES[@]}"; do echo "$line"; done
                [ "$TOUCH" = ads7846 ] && echo "dtparam=spi=on"
                ;;
            dpi)
                for line in "${PRE_LINES[@]}"; do echo "$line"; done
                echo "$DPI_LINE"
                ;;
        esac
        [ -n "$TOUCH_LINE" ] && echo "$TOUCH_LINE"
        echo "$BLOCK_END"
    } >> "$CONFIG"
}

cmdline_set_video() {
    local rot=$1 token=""
    [ -f "$CMDLINE" ] || return 0
    # remove video=HDMI-A-1:... added by old LCD-show versions or by us
    sed -i -E 's/[[:space:]]+video=HDMI-A-1:[^[:space:]]*//g; s/^video=HDMI-A-1:[^[:space:]]*[[:space:]]*//' "$CMDLINE"
    if [ "$KIND" = hdmi ] && [ -n "$VIDEO" ]; then
        token="video=HDMI-A-1:$VIDEO"
        # console rotation (counter-clockwise in DRM terms)
        case "$rot" in
            90) token="$token,rotate=270" ;;
            180) token="$token,rotate=180" ;;
            270) token="$token,rotate=90" ;;
        esac
        sed -i -E "1s/[[:space:]]*\$/ $token/" "$CMDLINE"
        info "cmdline.txt: added $token"
    fi
}

# ----------------------------------------------------------------------------
# clean up what older LCD-show runs did to this system

cleanup_old_lcdshow() {
    local h f arch pkg

    # ~/.bash_profile stub that runs startx on the console
    while read -r h; do
        f="$h/.bash_profile"
        if [ -f "$f" ] && grep -q 'startx' "$f" && grep -q 'FRAMEBUFFER=' "$f" \
           && [ "$(grep -cv '^[[:space:]]*$' "$f")" -le 3 ]; then
            retire_file "$f"
            OLD_STARTX=1
        fi
    done < <(desktop_users)

    # xrandr lines added to the X11 session autostart
    for f in "$R/etc/xdg/lxsession/rpd-x/autostart" "$R/etc/xdg/lxsession/LXDE-pi/autostart"; do
        if [ -f "$f" ] && grep -q '^xrandr ' "$f"; then
            backup_file "$f"
            sed -i '/^xrandr /d' "$f"
            info "removed xrandr lines from ${f#"$R"}"
        fi
    done

    # X11 configuration files copied by LCD-show
    retire_file "$R/usr/share/X11/xorg.conf.d/99-fbturbo.conf"
    retire_file "$R/usr/share/X11/xorg.conf.d/99-fbturbo.~"
    retire_file "$R/usr/share/X11/xorg.conf.d/45-evdev.conf"
    retire_file "$R/etc/X11/xorg.conf.d/99-calibration.conf"
    retire_file "$R/etc/X11/xorg.conf.d/40-libinput.conf"
    retire_file "$R/etc/modprobe.d/fbtft.conf"

    # fbcp / con2fbmap started from rc.local
    f="$R/etc/rc.local"
    if [ -f "$f" ] && grep -Eq '^[[:space:]]*(fbcp|con2fbmap)' "$f"; then
        backup_file "$f"
        sed -i -E '/^[[:space:]]*(fbcp|con2fbmap)/d' "$f"
        info "removed fbcp/con2fbmap from /etc/rc.local"
    fi

    # 32-bit .deb packages force-installed on a 64-bit system break apt
    if [ -z "$R" ] && command -v dpkg >/dev/null 2>&1; then
        arch=$(dpkg --print-architecture 2>/dev/null)
        if [ "$arch" = arm64 ]; then
            for pkg in xserver-xorg-input-evdev:armhf xinput-calibrator:armhf; do
                if dpkg-query -W -f='${Status}' "$pkg" >/dev/null 2>&1; then
                    info "purging broken 32-bit package $pkg"
                    dpkg --purge "$pkg" >/dev/null 2>&1 || warn "could not purge $pkg"
                fi
            done
        fi
    fi
}

# Desktop session: display manager + labwc (Wayland) or X11.
set_session() {
    local want=$1   # wayland | x11
    if [ ! -f "$R/etc/lightdm/lightdm.conf" ]; then
        info "no desktop (lightdm) installed - console only"
        return 0
    fi
    if [ "$want" = x11 ]; then
        run raspi-config nonint do_wayland W1
    else
        run raspi-config nonint do_wayland W2
    fi
    # Old LCD-show switched to console autologin + startx; undo that.
    if [ "${OLD_STARTX:-0}" = 1 ] || \
       { [ -z "$R" ] && [ "$(systemctl get-default 2>/dev/null)" = multi-user.target ] \
         && [ -f /etc/systemd/system/getty@tty1.service.d/autologin.conf ]; }; then
        info "switching back to booting into the desktop"
        run raspi-config nonint do_boot_behaviour B4
    elif [ -z "$R" ] && [ "$(systemctl get-default 2>/dev/null)" = multi-user.target ]; then
        warn "the system boots to the console; enable the desktop with: sudo raspi-config nonint do_boot_behaviour B4"
    fi
}

apt_install() {
    local missing=() p
    for p in "$@"; do
        if [ -n "$R" ] || ! dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'ok installed'; then
            missing+=("$p")
        fi
    done
    [ ${#missing[@]} -eq 0 ] && return 0
    info "installing: ${missing[*]}"
    run apt-get install -y --no-install-recommends "${missing[@]}" || {
        run apt-get update && run apt-get install -y --no-install-recommends "${missing[@]}"
    } || warn "could not install ${missing[*]} (no network?)"
}

# ----------------------------------------------------------------------------
# per-kind files

install_overlays() {
    mkdir -p "$OVERLAYS"
    [ -n "$OVL_SRC" ] && install_file "$REPO_DIR/usr/$OVL_SRC" "$OVERLAYS/$OVL_NAME.dtbo" 644
    case "$TOUCH_LINE" in
        *lcdshow-ft6236*)     install_file "$REPO_DIR/usr/ft6236.dtb" "$OVERLAYS/lcdshow-ft6236.dtbo" 644 ;;
        *lcdshow-goodix-dpi*) install_file "$REPO_DIR/usr/goodix_dpi.dtb" "$OVERLAYS/lcdshow-goodix-dpi.dtbo" 644 ;;
        *lcdshow-goodix*)     install_file "$REPO_DIR/usr/goodix.dtbo" "$OVERLAYS/lcdshow-goodix.dtbo" 644 ;;
    esac
}

# Firmware name (without .bin) = first compatible string of the panel
fw_base() {
    if [ "${LCDSHOW_RGB:-0}" = 1 ]; then
        echo "lcdshow-$CTRL-rgb-r$1"
    else
        echo "lcdshow-$CTRL-r$1"
    fi
}

install_firmware() {
    local rot=$1 src
    [ "$KIND" = dbi ] || return 0
    src="$SELF_DIR/firmware/$(fw_base "$rot").bin"
    [ -f "$src" ] || die "missing firmware file $src"
    rm -f "$FW_DIR"/lcdshow-*.bin
    install_file "$src" "$FW_DIR/$(fw_base "$rot").bin" 644
}

write_session() {
    local rot=$1 out tf="" mode="" fix=0 size=${DESKTOP_SIZE:-}
    out=$(output_name)
    case "$KIND" in
        ili9486) fix=1 ;;
        hdmi|dpi)
            case "$rot" in
                90|180|270) tf=$rot ;;
                360) tf=flipped ;;
                450) tf=flipped-180 ;;
            esac
            [ "$KIND" = hdmi ] && mode="${HDMI_W}x${HDMI_H}"
            ;;
    esac
    rm -f "$SESSION_CONF" "$AUTOSTART"
    if [ "$fix" = 0 ] && [ -z "$tf" ] && [ -z "$mode" ] && [ -z "$size" ]; then
        return 0
    fi
    [ -z "$tf" ] && tf=normal
    mkdir -p "$STATE_DIR"
    {
        echo "# Generated by LCD-show ($MODEL)"
        echo "OUTPUT=$out"
        echo "REFRESH_FIX=$fix"
        echo "MODE=$mode"
        echo "TRANSFORM=$tf"
        echo "SIZE=$size"
    } > "$SESSION_CONF"
    mkdir -p "$(dirname "$AUTOSTART")"
    cat > "$AUTOSTART" <<'EOF'
[Desktop Entry]
Type=Application
Name=LCD-show display settings
Exec=/usr/local/lib/lcd-show/lcd-show-session
NoDisplay=true
X-GNOME-Autostart-enabled=true
EOF
}

write_xorg_fbdev() {
    mkdir -p "$(dirname "$XORG_CONF")"
    cat > "$XORG_CONF" <<'EOF'
# Generated by LCD-show: run the X11 desktop on the SPI LCD (fbtft framebuffer).
# /dev/fb_lcdshow is created by /etc/udev/rules.d/90-lcd-show.rules.
Section "ServerFlags"
    Option "AutoAddGPU" "false"
    Option "AutoBindGPU" "false"
EndSection

Section "Device"
    Identifier "LCD-show fbdev"
    Driver     "fbdev"
    Option     "fbdev" "/dev/fb_lcdshow"
EndSection

Section "Screen"
    Identifier "LCD-show screen"
    Device     "LCD-show fbdev"
EndSection

Section "ServerLayout"
    Identifier "LCD-show layout"
    Screen     "LCD-show screen"
EndSection
EOF
}

install_helpers() {
    install_file "$SELF_DIR/files/lcd-show-session" "$LIB_DIR/lcd-show-session" 755
    install_file "$SELF_DIR/files/lcd-show-console" "$LIB_DIR/lcd-show-console" 755
}

# ----------------------------------------------------------------------------
# commands

apply_model() {   # rotation (effective)
    local rot=$1
    [ -f "$CONFIG" ] || die "${CONFIG#"$R"} not found"
    backup_file "$CONFIG"
    backup_file "$CMDLINE"
    backup_file "$UDEV_RULE"

    config_strip_block
    config_disable_legacy
    NEED_KMS_LINE=0
    config_ensure_kms
    config_add_block "$rot"
    cmdline_set_video "$rot"

    install_helpers
    install_overlays
    install_firmware "$rot"
    write_udev_rules "$rot"
    write_session "$rot"
    write_labwc
    if [ "$KIND" = fbtft ]; then
        write_xorg_fbdev
    else
        rm -f "$XORG_CONF"
    fi

    mkdir -p "$STATE_DIR"
    {
        echo "MODEL=$MODEL"
        echo "KIND=$KIND"
        echo "ROTATION=$rot"
        echo "REPO=$REPO_DIR"
        echo "RGB=${LCDSHOW_RGB:-0}"
        echo "RESOLUTION=${DESKTOP_SIZE:-}"
        echo "INSTALLED=$TS"
    } > "$STATE_FILE"
}

cmd_install() {
    local model=${1:-} rel=${2:-0} rot
    [ -n "$model" ] || die "usage: $0 install <MODEL> [rotation]"
    load_model "$model" || die "unknown or unsupported model '$model' (see: $0 list)"
    rot=$(effective_rotation "$rel") || die "invalid rotation '$rel' (0, 90, 180, 270; 360/450 for HDMI)"
    DESKTOP_SIZE=""
    if [ -n "${3:-}" ]; then
        DESKTOP_SIZE=$(parse_size "$3") || die "invalid resolution '$3' (e.g. 640x480 or native)"
        [ "$KIND" = fbtft ] && [ "$DESKTOP_SIZE" != native ] && die "$MODEL runs on X11; the desktop resolution cannot be changed"
    fi
    need_root

    info "installing $MODEL for Raspberry Pi OS $(cat "$R/etc/debian_version" 2>/dev/null) (rotation $rot)"
    mkdir -p "$BACKUP_DIR"
    OLD_STARTX=0
    cleanup_old_lcdshow
    apply_model "$rot"

    case "$KIND" in
        fbtft)
            apt_install xserver-xorg-video-fbdev xserver-xorg-input-libinput
            set_session x11
            warn "$MODEL has no DRM driver in the kernel: the desktop runs on X11 (fbtft)."
            ;;
        *)
            apt_install wlr-randr
            set_session wayland
            ;;
    esac
    [ "$KIND" = dpi ] && warn "DPI support is experimental; if the screen stays dark, run: sudo ./LCD-hdmi"

    info "done. Files changed are backed up in ${BACKUP_DIR#"$R"}"
    finish_reboot
}

cmd_rotate() {
    local rel=${1:-} rot
    [ -f "$STATE_FILE" ] || die "please install the LCD driver first (sudo ./LCDxx-show)"
    [ -n "$rel" ] || die "usage: sudo ./rotate.sh 0|90|180|270 (360|450 = flip, HDMI only)"
    # shellcheck disable=SC1090
    . "$STATE_FILE"
    LCDSHOW_RGB=${LCDSHOW_RGB:-${RGB:-0}}
    DESKTOP_SIZE=${RESOLUTION:-}
    load_model "$MODEL" || die "unknown model in $STATE_FILE"
    rot=$(effective_rotation "$rel") || die "invalid rotation '$rel'"
    need_root
    mkdir -p "$BACKUP_DIR"
    info "$MODEL: rotation $rel -> $rot"
    apply_model "$rot"
    finish_reboot
}

# ----------------------------------------------------------------------------
# desktop resolution

# "640x480" -> "640x480", "native"/"0" -> "native"; anything else fails
parse_size() {
    case "$1" in
        native|NATIVE|0) echo native ;;
        *)
            local w=${1%%[xX*]*} h=${1##*[xX*]}
            case "$w$h" in ''|*[!0-9]*) return 1 ;; esac
            [ "$w" != "$1" ] && [ "$w" -ge 100 ] && [ "$h" -ge 100 ] \
                && [ "$w" -le 7680 ] && [ "$h" -le 4320 ] || return 1
            echo "${w}x${h}" ;;
    esac
}

# Pixel size of the panel as the desktop sees it at rotation $1 ("WxH")
panel_size() {
    local rot=$1 w h
    case "$KIND" in
        dbi) w=$NATIVE_W; h=$NATIVE_H
             if [ "$rot" = 90 ] || [ "$rot" = 270 ]; then w=$NATIVE_H; h=$NATIVE_W; fi ;;
        ili9486) w=320; h=480
             if [ "$rot" = 90 ] || [ "$rot" = 270 ]; then w=480; h=320; fi ;;
        hdmi) w=$HDMI_W; h=$HDMI_H
             if [ "$rot" = 90 ] || [ "$rot" = 270 ]; then w=$HDMI_H; h=$HDMI_W; fi ;;
        dpi) w=$(echo "$DPI_LINE" | sed -n 's/.*hactive=\([0-9]*\).*/\1/p')
             h=$(echo "$DPI_LINE" | sed -n 's/.*vactive=\([0-9]*\).*/\1/p')
             if [ "$rot" = 90 ] || [ "$rot" = 270 ]; then local t=$w; w=$h; h=$t; fi ;;
        *) return 1 ;;
    esac
    echo "${w}x${h}"
}

# Suggested desktop sizes for a panel: native, then 1.25x ... 2.5x (even numbers)
size_choices() {
    local w=${1%x*} h=${1#*x} f
    for f in 100 125 150 200 250; do
        echo "$(( (w * f / 100 + 1) / 2 * 2 ))x$(( (h * f / 100 + 1) / 2 * 2 ))"
    done
}

# Apply the desktop size right away if a desktop session is running.
apply_live() {
    [ -z "$R" ] || return 0
    local user=${SUDO_USER:-} uid
    [ -n "$user" ] && [ "$user" != root ] || return 0
    uid=$(id -u "$user" 2>/dev/null) || return 0
    [ -S "/run/user/$uid/wayland-0" ] || return 0
    sudo -u "$user" XDG_RUNTIME_DIR="/run/user/$uid" WAYLAND_DISPLAY=wayland-0 \
        LCDSHOW_ONESHOT=1 /usr/local/lib/lcd-show/lcd-show-session >/dev/null 2>&1 \
        && info "applied to the running desktop"
}

cmd_resolution() {
    local arg=${1:-} rot phys choices c sel
    [ -f "$STATE_FILE" ] || die "please install the LCD driver first (sudo ./LCDxx-show)"
    # shellcheck disable=SC1090
    . "$STATE_FILE"
    load_model "$MODEL" || die "unknown model in $STATE_FILE"
    LCDSHOW_RGB=${LCDSHOW_RGB:-${RGB:-0}}
    rot=$ROTATION
    [ "$KIND" = fbtft ] && die "$MODEL runs on X11 (fbtft); the desktop resolution cannot be changed"
    phys=$(panel_size "$rot") || die "unknown panel size"
    mapfile -t choices < <(size_choices "$phys")
    local cur=${RESOLUTION:-native}
    [ "$cur" = native ] && cur=$phys

    if [ -z "$arg" ]; then
        if command -v whiptail >/dev/null 2>&1 && [ -t 0 ]; then
            local items=()
            for c in "${choices[@]}"; do
                if [ "$c" = "$phys" ]; then items+=("$c" "native (sharpest, largest text)")
                else items+=("$c" "scaled"); fi
            done
            items+=("custom" "enter a size")
            sel=$(whiptail --title "LCD-show: desktop resolution" --default-item "$cur" \
                --menu "$MODEL panel: $phys pixels. Current desktop: $cur\nLarger = more fits on the screen, smaller text." \
                18 64 7 "${items[@]}" 3>&1 1>&2 2>&3) || exit 0
            if [ "$sel" = custom ]; then
                sel=$(whiptail --inputbox "Desktop size (e.g. 560x420):" 8 50 3>&1 1>&2 2>&3) || exit 0
            fi
            arg=$sel
        else
            echo "$MODEL panel: $phys pixels, current desktop: $cur"
            echo "usage: sudo ./resolution.sh <WxH|native>, for example:"
            for c in "${choices[@]}"; do echo "  $c"; done
            exit 0
        fi
    fi
    [ "$arg" = "$phys" ] && arg=native
    DESKTOP_SIZE=$(parse_size "$arg") || die "invalid resolution '$arg' (e.g. 640x480 or native)"
    need_root
    mkdir -p "$BACKUP_DIR"
    install_helpers
    write_session "$rot"
    sed -i '/^RESOLUTION=/d' "$STATE_FILE"
    echo "RESOLUTION=$DESKTOP_SIZE" >> "$STATE_FILE"
    if [ "$DESKTOP_SIZE" = native ]; then
        info "$MODEL: desktop resolution $phys (native)"
    else
        info "$MODEL: desktop resolution $DESKTOP_SIZE on a $phys panel"
    fi
    apply_live
    info "it is applied at every login (no reboot needed if it was applied now)"
}

# Back to plain HDMI. Also cleans up after the old LCD-show scripts, so this
# is what LCD-hdmi and system_restore.sh run on Trixie.
cmd_restore() {
    need_root
    mkdir -p "$BACKUP_DIR"
    local f
    [ -f "$CONFIG" ] || die "${CONFIG#"$R"} not found"
    OLD_STARTX=0
    cleanup_old_lcdshow
    backup_file "$CONFIG"
    backup_file "$CMDLINE"
    config_strip_block
    config_disable_legacy
    NEED_KMS_LINE=0
    config_ensure_kms
    if [ "$NEED_KMS_LINE" = 1 ]; then
        printf '[all]\ndtoverlay=vc4-kms-v3d\n' >> "$CONFIG"
    fi
    if [ -f "$CMDLINE" ]; then
        sed -i -E 's/[[:space:]]+video=HDMI-A-1:[^[:space:]]*//g' "$CMDLINE"
    fi
    while read -r f; do labwc_strip "$f"; done < <(labwc_files)
    rm -f "$UDEV_RULE" "$AUTOSTART" "$SESSION_CONF" "$STATE_FILE" "$XORG_CONF"
    rm -f "$FW_DIR"/lcdshow-*.bin "$OVERLAYS"/lcdshow-*.dtbo
    rm -rf "$LIB_DIR"
    set_session wayland
    # the old scripts' marker file, so rotate.sh does not act on stale data
    rm -f "$REPO_DIR/.have_installed"
    info "LCD-show settings removed; the system uses HDMI again."
    info "files changed are backed up in ${BACKUP_DIR#"$R"}"
    finish_reboot
}

cmd_status() {
    if [ -f "$STATE_FILE" ]; then
        cat "$STATE_FILE"
    else
        echo "LCD-show (Trixie) is not installed"
    fi
    echo "--- config.txt block"
    [ -f "$CONFIG" ] && sed -n "/^$BLOCK_BEGIN/,/^$BLOCK_END/p" "$CONFIG"
    echo "--- display outputs"
    for f in "$R"/sys/class/drm/card*-*/status; do
        [ -f "$f" ] && echo "$(basename "$(dirname "$f")"): $(cat "$f")"
    done
    echo "--- framebuffers"
    for f in "$R"/sys/class/graphics/fb*/name; do
        [ -f "$f" ] && echo "$(basename "$(dirname "$f")"): $(cat "$f")"
    done
    echo "--- touch"
    grep -h -A1 -i 'touch' "$R/proc/bus/input/devices" 2>/dev/null | grep 'Name=' || echo "no touchscreen found"
    if [ -z "$R" ] && command -v dmesg >/dev/null 2>&1; then
        echo "--- kernel messages"
        dmesg 2>/dev/null | grep -Ei 'panel-mipi-dbi|ili9486|ads7846|fbtft|fb_ili|spi0|goodix|edt_ft5x06' | tail -n 20
    fi
}

finish_reboot() {
    if [ -n "$R" ] || [ "${LCDSHOW_NO_REBOOT:-0}" = 1 ]; then
        info "reboot to apply the changes"
        return 0
    fi
    sync
    info "rebooting now"
    sleep 1
    reboot
}

case "${1:-}" in
    install) shift; cmd_install "$@" ;;
    rotate)  shift; cmd_rotate "$@" ;;
    resolution) shift; cmd_resolution "$@" ;;
    restore) cmd_restore ;;
    status)  cmd_status ;;
    list)    echo "$ALL_MODELS" | tr -s " \n" " "; echo ;;
    is-modern) is_modern ;;
    is-supported) load_model "${2:-}" ;;
    *)
        sed -n '2,/^set -u/p' "$0" | sed -e '/^set -u/d' -e 's/^# \{0,1\}//'
        exit 1 ;;
esac
