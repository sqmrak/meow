#!/usr/bin/env python3
"""Build the bundled simplified Chinese fallback for the Flutter interface."""

import argparse
import json
from pathlib import Path

from fontTools import subset
from fontTools.ttLib import TTCollection


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("collection", type=Path, help="NotoSansCJK-Regular.ttc")
    args = parser.parse_args()
    flutter = Path(__file__).resolve().parents[1] / "app" / "flutter"
    messages = json.loads(
        (flutter / "lib/l10n/brighton_zh.arb").read_text(encoding="utf-8")
    )
    translations = [value for key, value in messages.items() if not key.startswith("@")]
    desktop = (flutter / "lib/desktop.dart").read_text(encoding="utf-8")
    chars = {
        char
        for char in "".join(translations) + desktop
        if ord(char) > 127 and not char.isspace()
    }

    family = "Brighton Sans SC"
    postscript = "BrightonSans-SC"
    with TTCollection(args.collection, lazy=True) as collection:
        font = next(
            font
            for font in collection.fonts
            if font["name"].getBestFamilyName() == "Noto Sans CJK SC"
        )
        missing = chars - {chr(codepoint) for codepoint in font.getBestCmap()}
        if missing:
            parser.error(f"missing glyphs in source font: {''.join(sorted(missing))}")

        options = subset.Options()
        options.name_IDs = ["*"]
        subsetter = subset.Subsetter(options)
        subsetter.populate(text="".join(sorted(chars)))
        subsetter.subset(font)

        # rename the subset and keep the original copyright and license metadata
        for record in font["name"].names:
            if record.nameID in (1, 3, 4, 6, 16, 18, 21):
                record.string = postscript if record.nameID in (3, 6) else family
        cff = font["CFF "].cff
        top_dict = cff[cff.fontNames[0]]
        top_dict.FamilyName = family
        top_dict.FullName = family
        cff.fontNames[0] = postscript
        font.save(flutter / "assets/fonts" / f"{postscript}.otf")


if __name__ == "__main__":
    main()
