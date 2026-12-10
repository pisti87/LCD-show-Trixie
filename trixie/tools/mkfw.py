#!/usr/bin/env python3
"""
Generate the init-sequence firmware files used by the kernel's
panel-mipi-dbi DRM driver (dtoverlay=mipi-dbi-spi) for the 8-bit SPI
panels of LCD-show.

File format (drivers/gpu/drm/tiny/panel-mipi-dbi.c):
    15 bytes magic "MIPI DBI\0\0\0\0\0\0\0", 1 byte version (1),
    then: command, num_parameters, parameters..., ...
    command 0x00 with 1 parameter = sleep <parameter> ms.

The sequences are the same ones the old fbtft drivers sent, so the panels
are initialised exactly as before. The address mode (MADCTL, 0x36) is
written per rotation with the same values fbtft used, so the picture
orientation - and therefore the touch calibration - is unchanged.

Usage:  python3 mkfw.py <output-dir>
"""
import os
import sys

MAGIC = b"MIPI DBI" + bytes(7)
VERSION = 1

MADCTL = 0x36
BGR = 0x08
MX, MY, MV = 0x40, 0x80, 0x20


def sleep(ms):
    out = []
    while ms > 0:
        step = min(ms, 255)
        out.append((0x00, [step]))
        ms -= step
    return out


# --- ILI9340 / ILI9341 (LCD24, LCD28, LCD32, LCD24-3A+) -------------------
# From drivers/staging/fbtft/fb_ili9340.c init_display().
ILI9340_INIT = [
    (0xEF, [0x03, 0x80, 0x02]),
    (0xCF, [0x00, 0xC1, 0x30]),
    (0xED, [0x64, 0x03, 0x12, 0x81]),
    (0xE8, [0x85, 0x00, 0x78]),
    (0xCB, [0x39, 0x2C, 0x00, 0x34, 0x02]),
    (0xF7, [0x20]),
    (0xEA, [0x00, 0x00]),
    (0xC0, [0x23]),                 # Power Control 1
    (0xC1, [0x10]),                 # Power Control 2
    (0xC5, [0x3E, 0x28]),           # VCOM Control 1
    (0xC7, [0x86]),                 # VCOM Control 2
    (0x3A, [0x55]),                 # 16 bits/pixel
    (0xB1, [0x00, 0x18]),           # Frame rate 79 Hz
    (0xB6, [0x08, 0x82, 0x27]),     # Display Function Control
    (0xF2, [0x00]),                 # Gamma function disable
    (0x26, [0x01]),                 # Gamma curve
    (0xE0, [0x0F, 0x31, 0x2B, 0x0C, 0x0E, 0x08, 0x4E, 0xF1,
            0x37, 0x07, 0x10, 0x03, 0x0E, 0x09, 0x00]),
    (0xE1, [0x00, 0x0E, 0x14, 0x03, 0x11, 0x07, 0x31, 0xC1,
            0x48, 0x08, 0x0F, 0x0C, 0x31, 0x36, 0x0F]),
]
# fb_ili9340.c set_var(); the goodtft overlays set "bgr", so BGR is on.
ILI9340_MADCTL = {0: MX, 90: MV | MY | MX, 180: MY, 270: MV}

# --- ST7789V (NANO24) -----------------------------------------------------
# From the "init" property of usr/tft7789-overlay.dtb (the MADCTL write at
# the start is replaced by the per-rotation value below).
ST7789V_INIT = [
    (0x3A, [0x05]),
    (0xB2, [0x0C, 0x0C, 0x00, 0x33, 0x33]),
    (0xB7, [0x35]),
    (0xBB, [0x19]),
    (0xC0, [0x0C]),
    (0xC2, [0x01]),
    (0xC3, [0x12]),
    (0xC4, [0x20]),
    (0xC6, [0x0F]),
    (0xD0, [0xA4, 0xA1]),
    (0xE0, [0xD0, 0x04, 0x0D, 0x11, 0x13, 0x2B, 0x3F, 0x54,
            0x4C, 0x18, 0x0D, 0x0B, 0x1F, 0x23]),
    (0xE1, [0xD0, 0x04, 0x0C, 0x11, 0x13, 0x2C, 0x3F, 0x44,
            0x51, 0x2F, 0x1F, 0x1F, 0x20, 0x23]),
    (0x21, []),                     # display inversion on
]
# fb_st7789v.c set_var()
ST7789V_MADCTL = {0: 0x00, 90: MV | MY, 180: MX | MY, 270: MV | MX}

CONTROLLERS = {
    "ili9340": (ILI9340_INIT, ILI9340_MADCTL),
    "st7789v": (ST7789V_INIT, ST7789V_MADCTL),
}


def sequence(controller, rotation, bgr=True):
    init, madctl = CONTROLLERS[controller]
    cmds = list(init)
    cmds.append((MADCTL, [madctl[rotation] | (BGR if bgr else 0)]))
    cmds.append((0x11, []))         # sleep out
    cmds += sleep(120)
    cmds.append((0x29, []))         # display on
    cmds += sleep(20)
    return cmds


def encode(cmds):
    out = bytearray(MAGIC)
    out.append(VERSION)
    for cmd, params in cmds:
        assert 0 <= cmd <= 0xFF and len(params) <= 255
        out.append(cmd)
        out.append(len(params))
        out.extend(params)
    return bytes(out)


def fw_name(controller, rotation, bgr=True):
    # Must match the compatible string written to config.txt by lcd-trixie.sh
    # ("-rgb" variants: for panels that show red and blue swapped)
    return "lcdshow-%s%s-r%d.bin" % (controller, "" if bgr else "-rgb", rotation)


def main():
    outdir = sys.argv[1] if len(sys.argv) > 1 else "."
    os.makedirs(outdir, exist_ok=True)
    for controller in CONTROLLERS:
        for bgr in (True, False):
            for rotation in (0, 90, 180, 270):
                name = fw_name(controller, rotation, bgr)
                with open(os.path.join(outdir, name), "wb") as f:
                    f.write(encode(sequence(controller, rotation, bgr)))
                print(name)


if __name__ == "__main__":
    main()
