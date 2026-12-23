#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# OpenRemote original portions only. Copyright (c) 2026 pepedd864.
# See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
# Third-party materials retain their own licenses. See THIRD_PARTY.md.

"""Rebuilds the small Noto Sans SC files of the web client.

  uvx --with fonttools python scripts/make-web-fonts.py NotoSansSC[wght].ttf

Source: https://github.com/google/fonts/tree/main/ofl/notosanssc (OFL-1.1).
HarmonyOS Sans, which the apps bundle, may not be modified, so the web client
uses Noto instead. Rarer characters come from the slices build-web.sh adds.
"""
import pathlib
import sys

from fontTools import subset
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = ROOT / "apps/openremote/web_fonts"
# HarmonyOS Sans SC line metrics per em, so text keeps its place on the page.
ASCENT, DESCENT = 0.928, 0.244


def characters():
    chars = set(range(0x20, 0x180)) | set(range(0x2010, 0x2028)) | set(range(0x2030, 0x203C))
    for a, b in ((0x20A0, 0x20C0), (0x2100, 0x2180), (0x2190, 0x2200), (0x2460, 0x2474),
                 (0x25A0, 0x2600), (0x3000, 0x3020), (0x3040, 0x3100), (0xFF00, 0xFFEF)):
        chars |= set(range(a, b))
    for lead in range(0xB0, 0xD8):  # GB 2312 level 1: the 3755 most common characters
        for trail in range(0xA1, 0xFF):
            try:
                chars.add(ord(bytes([lead, trail]).decode("gb2312")))
            except UnicodeDecodeError:
                pass
    # Everything the interface itself says.
    for folder in ("apps/openremote/lib", "packages/openremote_ui/lib"):
        for path in (ROOT / folder).rglob("*.dart"):
            chars |= set(map(ord, path.read_text()))
    return chars


def main():
    for name, weight in (("Regular", 400), ("SemiBold", 600)):
        font = TTFont(sys.argv[1])
        font = instantiateVariableFont(font, {"wght": weight}, updateFontNames=False)
        options = subset.Options(layout_features=["kern", "ccmp"], hinting=False,
                                 name_IDs=[0, 1, 2, 3, 4, 5, 6, 13, 14], notdef_outline=True)
        tool = subset.Subsetter(options)
        tool.populate(unicodes=characters())
        tool.subset(font)
        em = font["head"].unitsPerEm
        hhea, os2 = font["hhea"], font["OS/2"]
        hhea.ascent = os2.sTypoAscender = os2.usWinAscent = round(ASCENT * em)
        hhea.descent = os2.sTypoDescender = -round(DESCENT * em)
        os2.usWinDescent = round(DESCENT * em)
        hhea.lineGap = os2.sTypoLineGap = 0
        path = OUT / f"NotoSansSC-{name}.ttf"
        font.save(path)
        print(path.name, path.stat().st_size, "bytes", len(font.getBestCmap()), "characters")


if __name__ == "__main__":
    main()
