#!/usr/bin/env python3
"""Subset the regular Noto Sans CJK collection for the built-in translations."""

import argparse
from pathlib import Path

from fontTools import subset
from fontTools.ttLib import TTCollection


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("collection", type=Path, help="NotoSansCJK-Regular.ttc")
    args = parser.parse_args()
    gui = Path(__file__).resolve().parents[1]
    messages = (gui / "src/messages.rs").read_text(encoding="utf-8")
    picker = (gui / "src/locale.rs").read_text(encoding="utf-8")
    chars = {char for char in messages + picker if ord(char) > 127 and not char.isspace()}

    with TTCollection(args.collection, lazy=True) as collection:
        for region in ("SC", "JP"):
            family = f"Noto Sans CJK {region}"
            font = next(font for font in collection.fonts if font["name"].getBestFamilyName() == family)
            options = subset.Options()
            options.name_IDs = ["*"]
            subsetter = subset.Subsetter(options)
            subsetter.populate(text="".join(sorted(chars)))
            subsetter.subset(font)

            # renamed subsets carry the original copyright and license metadata
            name = f"Meow Sans {region}"
            postscript = f"MeowSans-{region}"
            for record in font["name"].names:
                if record.nameID in (1, 3, 4, 6, 16, 18, 21):
                    record.string = postscript if record.nameID in (3, 6) else name
            cff = font["CFF "].cff
            cff[cff.fontNames[0]].FamilyName = name
            cff[cff.fontNames[0]].FullName = name
            cff.fontNames[0] = postscript
            font.save(gui / "assets" / f"{postscript}.otf")


if __name__ == "__main__":
    main()
