#!/usr/bin/env python3
"""copy armv7 link inputs without changing the legacy sdk"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys


def build(source, output, lipo):
    source = source.resolve(strict=True)
    if output.exists():
        raise ValueError("choose a new output directory, existing sdk inputs are preserved")
    if source == output.resolve() or source in output.resolve().parents:
        raise ValueError("the link sdk must be outside the original sdk")
    inputs = list((source / "usr/lib").rglob("*.dylib"))
    for framework in ("CoreFoundation", "SystemConfiguration", "Security", "AudioToolbox"):
        inputs.append(source / f"System/Library/Frameworks/{framework}.framework/{framework}")
    for path in sorted(inputs):
        if not path.is_file():
            print(f"skipping missing sdk link input: {path.relative_to(source)}", file=sys.stderr)
            continue
        target = output / path.relative_to(source)
        target.parent.mkdir(parents=True, exist_ok=True)
        with path.open("rb") as file:
            magic = file.read(4)
        if magic in (b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"):
            subprocess.run([str(lipo), str(path), "-thin", "armv7", "-output", str(target)], check=True)
        else:
            shutil.copyfile(path, target)
    print(f"wrote armv7 link sdk: {output}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sdk", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--lipo", type=Path, default=Path(os.environ.get("BRIGHTON_IOS_TOOLCHAIN", "")) / "lipo")
    args = parser.parse_args()
    try:
        build(args.sdk, args.output, args.lipo)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"link sdk preparation failed: {error}", file=sys.stderr)
        sys.exit(1)
