"""Install only the desktop engine and guest resources from a Brighton release."""
import hashlib
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile

RELEASES = 'https://github.com/sqmrak/brighton/releases'
EXTENSIONS = {'linux': 'tar.gz', 'windows': 'zip', 'macos': 'dmg'}
TOOLS = ('brighton-desktop', 'BrightonDiskTool', 'BrightonIOSPrep')
RESOURCES = ('scripts', 'ios-tools')


def download(url, output, limit):
    subprocess.run(['curl', '-q', '--fail', '--silent', '--show-error', '--location',
                    '--proto', '=https', '--proto-redir', '=https', '--max-redirs', '6',
                    '--connect-timeout', '30', '--max-time', '900', '--retry', '2',
                    '--max-filesize', str(limit), '--output', str(output), url], check=True,
                   creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0))
    if output.stat().st_size > limit:
        raise ValueError('Brighton download exceeds size limit')


def release(checksums, system, arch):
    suffix = f'-{system}-{arch}.{EXTENSIONS[system]}'
    pattern = r'([a-fA-F0-9]{64}) +Brighton-(v[0-9]+\.[0-9]+\.[0-9]+-stable)' + re.escape(suffix)
    matches = [m.groups() for line in checksums.splitlines() if (m := re.fullmatch(pattern, line))]
    if len(matches) != 1:
        raise ValueError(f'expected one stable Brighton release for {system}-{arch}')
    digest, tag = matches[0]
    return tag, 'Brighton-' + tag + suffix, digest.lower()


def unpack(archive, root, system):
    prefix = archive.name.removesuffix('.' + EXTENSIONS[system]) + '/runtime/'
    remaining = 512 << 20
    count = 0

    def copy(name, size, mode, source):
        nonlocal remaining, count
        if not name.startswith(prefix):
            return
        parts = name[len(prefix):].split('/')
        if any(not p or p in ('.', '..') or p.endswith((' ', '.')) or '\\' in p
               or ':' in p or re.fullmatch(r'(?i)(con|prn|aux|nul|com[1-9]|lpt[1-9])(\..*)?', p) for p in parts):
            raise ValueError(f'invalid runtime path: {name}')
        if len(parts) == 1:
            parts.insert(0, 'bin')
        elif parts[0] not in RESOURCES:
            raise ValueError(f'unexpected runtime directory: {name}')
        count += 1
        if count > 10000 or not 0 <= size <= remaining or stat.S_IFMT(mode) not in (0, stat.S_IFREG):
            raise ValueError(f'invalid runtime entry: {name}')
        remaining -= size
        target = root.joinpath(*parts)
        target.parent.mkdir(parents=True, exist_ok=True)
        with source() as reader, target.open('xb') as writer:
            shutil.copyfileobj(reader, writer)
        if target.stat().st_size != size:
            raise ValueError(f'incomplete runtime file: {name}')
        if mode & 0o111:
            target.chmod(0o755)

    if system == 'windows':
        with zipfile.ZipFile(archive) as package:
            for entry in package.infolist():
                if not entry.is_dir():
                    copy(entry.filename, entry.file_size, entry.external_attr >> 16,
                         lambda: package.open(entry))
    else:
        with tarfile.open(archive, 'r|gz') as package:
            for entry in package:
                if entry.name.startswith(prefix) and not entry.isdir():
                    if not entry.isreg():
                        raise ValueError(f'invalid runtime entry: {entry.name}')
                    copy(entry.name, entry.size, entry.mode, lambda: package.extractfile(entry))


def copy_macos(contents, root):
    runtime = contents / 'MacOS/runtime'
    for name in RESOURCES:
        shutil.copytree(contents / 'Resources' / name, root / name, symlinks=True)
    (root / 'bin').mkdir()
    for path in runtime.iterdir():
        if path.name not in RESOURCES and path.is_file() and not path.is_symlink():
            shutil.copy2(path, root / 'bin')
    if any(path.is_symlink() for path in root.rglob('*')):
        raise ValueError('unexpected link in Brighton resources')


def extract_dmg(archive, root):
    mount = archive.parent / 'volume'
    mount.mkdir()
    subprocess.run(['hdiutil', 'attach', '-readonly', '-nobrowse', '-mountpoint', mount, archive],
                   check=True, stdout=subprocess.DEVNULL)
    try:
        copy_macos(mount / 'brighton.app/Contents', root)
    finally:
        subprocess.run(['hdiutil', 'detach', mount], check=True, stdout=subprocess.DEVNULL)


def verify(root, system):
    ext = '.exe' if system == 'windows' else ''
    for name in TOOLS:
        tool = root / 'bin' / (name + ext)
        if not tool.is_file() or not tool.stat().st_size or (system != 'windows' and not os.access(tool, os.X_OK)):
            raise ValueError(f'missing Brighton executable: {name}')
    for name in ('scripts/prepare_ios.py', 'scripts/stage_cydia.py', 'ios-tools/cydia/packages.json',
                 'ios-tools/cydia/bootstrap.sh', 'ios-tools/prebuilt/brighton_netd_desktop.bin'):
        if not (root / name).is_file():
            raise ValueError(f'missing Brighton resource: {name}')


def install(directory, system, arch):
    directory.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=directory) as tmp:
        work = Path(tmp)
        sums = work / 'SHA256SUMS.txt'
        download(RELEASES + '/latest/download/SHA256SUMS.txt', sums, 65536)
        tag, name, digest = release(sums.read_text('ascii'), system, arch)
        target = directory / f'{tag}-{system}-{arch}'
        if not target.exists():
            archive = work / name
            download(f'{RELEASES}/download/{tag}/{name}', archive, 512 << 20)
            with archive.open('rb') as stream:
                if hashlib.file_digest(stream, 'sha256').hexdigest() != digest:
                    raise ValueError(f'SHA-256 mismatch for {name}')
            stage = work / 'runtime'
            if system == 'macos':
                extract_dmg(archive, stage)
            else:
                unpack(archive, stage, system)
            verify(stage, system)
            stage.rename(target)
        else:
            verify(target, system)
        # publish only after the new runtime is complete, keeping the previous one usable
        marker = work / 'current'
        marker.write_text(target.name, encoding='ascii')
        marker.replace(directory / 'current')
        print(tag)


if __name__ == '__main__':
    if sys.version_info < (3, 11):
        sys.exit('Brighton requires Python 3.11 or newer')
    try:
        install(Path(sys.argv[1]), sys.argv[2], sys.argv[3])
    except (OSError, ValueError, subprocess.CalledProcessError, tarfile.TarError, zipfile.BadZipFile) as error:
        sys.exit(str(error))
