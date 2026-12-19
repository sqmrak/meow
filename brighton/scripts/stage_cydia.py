#!/usr/bin/env python3
"""stage pinned official packages, leave their installation scripts to ios dpkg"""
import bz2
import gzip
import hashlib
import http.client
import io
import json
import lzma
import os
import pathlib
import posixpath
import tarfile
import urllib.error
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
SEED = {'dpkg', 'tar', 'bzip2', 'gzip', 'grep', 'sed', 'lzma', 'bash',
        'readline', 'coreutils-bin', 'diffutils', 'findutils', 'debianutils', 'ncurses'}


def archive(package, control=False):
    if not package.startswith(b'!<arch>\n'):
        raise ValueError('invalid package header')
    offset = 8
    members = {}
    while offset < len(package):
        header = package[offset:offset + 60]
        size = header[48:58].strip()
        if len(header) != 60 or header[58:60] != b'`\n' or not size.isdigit():
            raise ValueError('invalid package member')
        name = header[:16].rstrip().removesuffix(b'/')
        start = offset + 60
        end = start + int(size)
        if end > len(package) or name in members:
            raise ValueError('truncated or duplicate package member')
        members[name] = package[start:end]
        if end % 2 and package[end:end + 1] != b'\n':
            raise ValueError('invalid package member padding')
        offset = end + end % 2
    if members.get(b'debian-binary') != b'2.0\n':
        raise ValueError('unsupported package version')

    prefix = b'control.tar.' if control else b'data.tar.'
    supported = {b'gz': gzip.open, b'bz2': bz2.BZ2File, b'lzma': lzma.LZMAFile, b'xz': lzma.LZMAFile}
    matching = [(name[len(prefix):], payload) for name, payload in members.items()
                if name.startswith(prefix)]
    if len(matching) != 1 or matching[0][0] not in supported:
        raise ValueError('missing or unsupported package archive')
    extension, payload = matching[0]
    limit = 64 << 20
    with supported[extension](io.BytesIO(payload)) as source:
        result = source.read(limit + 1)
    if len(result) > limit:
        raise ValueError('expanded package exceeds 64 MiB')
    return tarfile.open(fileobj=io.BytesIO(result), mode='r:')


def safe_path(name):
    while name.startswith('./'):
        name = name[2:]
    if name in ('', '.'):
        return '/'
    if name.startswith('/') or '\x00' in name or len(name) > 1024:
        raise ValueError('unsafe package path')
    parts = name.rstrip('/').split('/')
    if any(part in ('', '.', '..') for part in parts):
        raise ValueError('unsafe package component')
    return '/' + '/'.join(parts)


def download_package(package):
    name = package['filename']
    if not package['url'].startswith('https://apt.saurik.com/'):
        raise ValueError('unexpected package origin')
    transient = (ConnectionResetError, TimeoutError, http.client.IncompleteRead)
    for attempt in range(3):
        try:
            with urllib.request.urlopen(package['url'], timeout=30) as response:
                data = response.read(package['size'] + 1)
            if len(data) < package['size']:
                raise http.client.IncompleteRead(data, package['size'] - len(data))
            break
        except (urllib.error.URLError, *transient) as error:
            cause = error.reason if isinstance(error, urllib.error.URLError) else error
            retryable = isinstance(cause, transient)
            if not retryable or attempt == 2:
                raise RuntimeError(f'Cydia package download failed for {name}: {error}') from error
    if len(data) != package['size'] or hashlib.sha256(data).hexdigest() != package['sha256']:
        raise ValueError('package download checksum mismatch: ' + name)
    return data


def stage(output, cache=None):
    output.mkdir(parents=True, exist_ok=False)
    cache = cache or pathlib.Path(os.environ.get('BRIGHTON_CYDIA_CACHE', ROOT / '.toolchains/cydia'))
    cache.mkdir(parents=True, exist_ok=True)
    entries, paragraphs = [], []
    def blob(data):
        name = 'blob-' + str(len(entries))
        (output / name).write_bytes(data)
        return name
    packages = json.loads((ROOT / 'ios-tools/cydia/packages.json').read_text())
    for package in packages:
        name = package['filename']
        if pathlib.Path(name).name != name or not name.endswith('.deb'):
            raise ValueError('unsafe package filename')
        local = cache / name
        if not local.exists():
            data = download_package(package)
            temporary = cache / (name + '.tmp')
            temporary.write_bytes(data)
            temporary.replace(local)
        data = local.read_bytes()
        if len(data) != package['size'] or hashlib.sha256(data).hexdigest() != package['sha256']:
            raise ValueError('cached package checksum mismatch: ' + name)
        with archive(data, True) as control:
            members = {safe_path(item.name): item for item in control.getmembers() if item.isfile()}
            fields = control.extractfile(members['/control']).read().decode('utf-8')
            if '\nArchitecture: iphoneos-arm\n' not in '\n' + fields:
                raise ValueError('unexpected package architecture')
            if package['package'] in SEED:
                scripts = set(members) - {'/control', '/md5sums'}
                if scripts and package['package'] != 'ncurses':
                    raise ValueError('seed package has installation scripts')
                # ncurses is only a runtime seed, its preinst still runs through ios dpkg
                state = 'unpacked' if scripts else 'installed'
                paragraphs.append(fields.rstrip() + '\nStatus: install ok ' + state + '\n')
        entries.append(dict(path='/usr/libexec/brighton-cydia/packages/' + name,
                            kind='file', source=blob(data), size=len(data), mode=0o644, owner=0, group=0))
        if package['package'] not in SEED:
            continue
        files = []
        with archive(data) as payload:
            members = payload.getmembers()
            if len(members) > 10000:
                raise ValueError('too many package files')
            for item in members:
                path = safe_path(item.name)
                if path == '/':
                    continue
                files.append(path)
                entry = dict(path=path, mode=item.mode & 0o7777, owner=item.uid, group=item.gid)
                if item.isdir():
                    entry['kind'] = 'directory'
                elif item.isfile() or item.islnk():
                    if item.islnk():
                        safe_path(item.linkname)
                    if item.size > 32 << 20:
                        raise ValueError('package file exceeds 32 MiB')
                    contents = payload.extractfile(item).read()
                    entry.update(kind='file', source=blob(contents), size=len(contents))
                elif item.issym():
                    if not item.linkname or '\x00' in item.linkname:
                        raise ValueError('invalid symlink')
                    target = posixpath.normpath(posixpath.join(posixpath.dirname(path), item.linkname))
                    if not target.startswith('/'):
                        raise ValueError('symlink escapes ios root')
                    entry.update(kind='symlink', target=item.linkname)
                else:
                    raise ValueError('unsupported package entry: ' + path)
                entries.append(entry)
        contents = ('\n'.join(files) + '\n').encode()
        entries.append(dict(path='/var/lib/dpkg/info/' + package['package'] + '.list',
                            kind='file', source=blob(contents), size=len(contents), mode=0o644, owner=0, group=0))
    contents = ('\n'.join(paragraphs) + '\n').encode()
    entries.append(dict(path='/var/lib/dpkg/status', kind='file', source=blob(contents),
                        size=len(contents), mode=0o644, owner=0, group=0))
    # Git may check out CRLF on Windows. iOS bash treats the CR in
    # `set -euo pipefail` as part of the option and exits before dpkg.
    contents = (ROOT / 'ios-tools/cydia/bootstrap.sh').read_bytes().replace(b'\r\n', b'\n')
    entries.append(dict(path='/usr/libexec/brighton-cydia/bootstrap', kind='file', source=blob(contents),
                        size=len(contents), mode=0o755, owner=0, group=0))
    (output / 'manifest.json').write_text(json.dumps(entries))


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument('output', type=pathlib.Path)
    parser.add_argument('--cache', type=pathlib.Path)
    args = parser.parse_args()
    stage(args.output, args.cache)
