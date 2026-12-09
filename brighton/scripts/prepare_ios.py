#!/usr/bin/env python3
import argparse
import hashlib
import pathlib
import shutil
import subprocess
import tempfile
import urllib.request
import zipfile

from stage_cydia import stage as stage_cydia

REFERENCE_SHA256 = '1f6096c3298c87172f431e4924a4cf3c53298e5920f4b6c817929aa32d90c5ff'
FIRMWARES = {
    '7C145': ('iPod3,1', 'n18ap', 'kernelcache.release.s5l8922x', '018-6030-001.dmg',
              'applelogo.s5l8922x.img3', 311702789,
              'c94a100f5100e152679f946beea644224a5c7083d6e5aba78ed095082f6d0273',
              'iPod/SBML/osx/bundles/061-7163.20090909.NtstR/iPod3,1_3.1.1_7C145_Restore.ipsw'),
    '10B500': ('iPod4,1', 'n81ap', 'kernelcache.release.n81', '058-2543-001.dmg',
               'applelogo@2x.s5l8930x.img3', 888894104, REFERENCE_SHA256,
               'iOS6.1/031-3211.20140221.Placef/iPod4,1_6.1.6_10B500_Restore.ipsw'),
    '9B206': ('iPad1,1', 'k48ap', 'kernelcache.release.k48', '038-4291-006.dmg',
              'applelogo.s5l8930x.img3', 761323675,
              '3ced89736d6149c92d59484648e1fffcc61debeeb88e0e528dca9b288707fa18',
              'iOS5.1.1/041-4292.02120427.Tkk0d/iPad1,1_5.1.1_9B206_Restore.ipsw'),
}


def prepare(ipsw, executable, resources, output):
    if output.exists():
        raise ValueError('output already exists')
    with ipsw.open('rb') as source:
        digest = hashlib.file_digest(source, 'sha256').hexdigest()
        firmware = next((entry for entry in FIRMWARES.values() if entry[6] == digest), None)
        if firmware is None:
            raise ValueError('expected a verified 10B500, 9B206 or 7C145 IPSW')
        device, board, kernel, root, logo, *_ = firmware
        flash = f'Firmware/all_flash/all_flash.{board}.production'
        with tempfile.TemporaryDirectory(prefix='brighton-components-', dir=output.parent) as scratch:
            components = pathlib.Path(scratch)
            with zipfile.ZipFile(source) as archive:
                for path, name, limit in [
                    (kernel, 'kernel.img3', 64 << 20),
                    (f'{flash}/DeviceTree.{board}.img3', 'tree.img3', 4 << 20),
                    (root, 'root-encrypted.dmg', 2 << 30),
                    (f'{flash}/{logo}', 'applelogo.img3', 1 << 20),
                ]:
                    entry = archive.getinfo(path)
                    if not 0 < entry.file_size <= limit:
                        raise ValueError('invalid component size')
                    with archive.open(entry) as stream, (components / name).open('xb') as destination:
                        shutil.copyfileobj(stream, destination, 1 << 20)
            cydia = components / 'cydia'
            stage_cydia(cydia)
            subprocess.run([str(executable.resolve()), str(components), str(resources.resolve()),
                            str(output.resolve()), str(cydia), device], check=True)
    for name in ('kernel.macho', 'tree.bin', 'disk.hfs'):
        with (output / name).open('rb') as source:
            print(hashlib.file_digest(source, 'sha256').hexdigest(), name)


def download(build, output, cache, executable, resources):
    if output.exists():
        raise ValueError('output already exists')
    *_, size, digest, path = FIRMWARES[build]
    cache.mkdir(parents=True, exist_ok=True)
    ipsw = cache / f'{build}.ipsw'
    if not ipsw.exists():
        print('brighton-prepare download', flush=True)
        with tempfile.TemporaryDirectory(prefix='download-', dir=cache) as scratch:
            pending = pathlib.Path(scratch) / ipsw.name
            checksum = hashlib.sha256()
            remaining = size
            with urllib.request.urlopen(f'https://secure-appldnld.apple.com/{path}', timeout=60) as response:
                if not response.geturl().startswith('https://'):
                    raise ValueError('firmware download requires HTTPS')
                with pending.open('xb') as destination:
                    while chunk := response.read(1 << 20):
                        remaining -= len(chunk)
                        if remaining < 0:
                            raise ValueError('firmware exceeds expected size')
                        checksum.update(chunk)
                        destination.write(chunk)
            if remaining or checksum.hexdigest() != digest:
                raise ValueError('firmware size or SHA-256 mismatch')
            pending.replace(ipsw)
    print('brighton-prepare disk', flush=True)
    with tempfile.TemporaryDirectory(prefix='guest-', dir=output.parent) as scratch:
        staged = pathlib.Path(scratch) / build
        prepare(ipsw, executable, resources, staged)
        if output.exists():
            raise ValueError('output already exists')
        staged.rename(output)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description='prepare the reference iPod touch or iPad ios for Brighton')
    parser.add_argument('ipsw', nargs='?', type=pathlib.Path)
    parser.add_argument('--download', choices=FIRMWARES)
    parser.add_argument('--cache', type=pathlib.Path)
    parser.add_argument('output', type=pathlib.Path)
    parser.add_argument('--executable', type=pathlib.Path, required=True)
    parser.add_argument('--resources', type=pathlib.Path, default=pathlib.Path('ios-tools/prebuilt'))
    arguments = parser.parse_args()
    if arguments.download is not None and arguments.cache is not None and arguments.ipsw is None:
        download(arguments.download, arguments.output, arguments.cache, arguments.executable, arguments.resources)
    elif arguments.download is None and arguments.ipsw is not None:
        prepare(arguments.ipsw, arguments.executable, arguments.resources, arguments.output)
    else:
        parser.error('pass an IPSW or --download BUILD with --cache')
