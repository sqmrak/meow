#!/usr/bin/env python3
import argparse
import pathlib
import tempfile
import zipfile
from stage_cydia import stage

ROOT = pathlib.Path(__file__).resolve().parent.parent

def build(output):
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='brighton-app-tools-') as temporary:
        root = pathlib.Path(temporary)
        stage(root / 'cydia')
        target = output / 'ios-tools.zip'
        pending = output / 'ios-tools.zip.part'
        try:
            with zipfile.ZipFile(pending, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
                resources = ROOT / 'ios-tools/prebuilt'
                for name in ['keybag_bootstrap.bin', 'keybag_bootstrap_ios5.bin', 'brighton_syncd.bin', 'brighton_netd.bin', 'brighton_netd_ios5.bin', 'brighton_wifi_ios5.dylib', 'first_boot_state.plist', 'boot_read_files.txt', 'boot_read_files_ios3.txt']:
                    archive.write(resources / name, 'resources/' + name)
                for file in sorted((root / 'cydia').iterdir()):
                    archive.write(file, 'cydia/' + file.name)
            pending.replace(target)
        finally:
            if pending.exists():
                pending.unlink()

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('output', type=pathlib.Path)
    build(parser.parse_args().output)
