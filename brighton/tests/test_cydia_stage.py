import bz2
import gzip
import importlib.util
import io
import json
import lzma
import pathlib
import tarfile
import tempfile
import unittest
from unittest.mock import patch

ROOT = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('stage_cydia', ROOT / 'scripts/stage_cydia.py')
stage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stage)


class CydiaStageTests(unittest.TestCase):
    @staticmethod
    def deb_member(name, content):
        header = f'{name:<16}{0:<12}{0:<6}{0:<6}{644:<8}{len(content):<10}`\n'.encode('ascii')
        return header + content + (b'\n' if len(content) % 2 else b'')

    def test_reads_pinned_package_compression_formats(self):
        payload = io.BytesIO()
        with tarfile.open(fileobj=payload, mode='w:') as archive:
            member = tarfile.TarInfo('./control')
            member.size = 3
            archive.addfile(member, io.BytesIO(b'abc'))
        version = b'!<arch>\n' + self.deb_member('debian-binary', b'2.0\n')
        compressors = {
            'gz': gzip.compress,
            'bz2': bz2.compress,
            'lzma': lambda data: lzma.compress(data, format=lzma.FORMAT_ALONE),
        }
        for extension, compress in compressors.items():
            contents = self.deb_member('control.tar.' + extension, compress(payload.getvalue()))
            with self.subTest(extension=extension), stage.archive(version + contents, control=True) as archive:
                self.assertEqual(archive.extractfile('./control').read(), b'abc')
        with self.assertRaisesRegex(ValueError, 'truncated'):
            stage.archive(version + self.deb_member('data.tar.gz', b'bad!')[:-1])

    def test_paths_reject_traversal_and_absolute_members(self):
        for name in ['../etc/passwd', '/etc/passwd', 'bin/../../etc/passwd', 'bin//sh', 'bin/./sh', 'bin/\0sh']:
            with self.subTest(name=name), self.assertRaises(ValueError):
                stage.safe_path(name)
        self.assertEqual(stage.safe_path('./usr/bin/dpkg'), '/usr/bin/dpkg')
        self.assertEqual(stage.safe_path('./'), '/')

    def test_bootstrap_uses_unix_line_endings_on_windows_checkouts(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = pathlib.Path(scratch)
            cydia = root / 'ios-tools/cydia'
            cydia.mkdir(parents=True)
            (cydia / 'packages.json').write_text('[]')
            (cydia / 'bootstrap.sh').write_bytes(b'#!/bin/bash\r\nset -euo pipefail\r\n')
            output = root / 'output'
            with patch.object(stage, 'ROOT', root):
                stage.stage(output, root / 'cache')
            entries = json.loads((output / 'manifest.json').read_text())
            script = next(e for e in entries if e['path'] == '/usr/libexec/brighton-cydia/bootstrap')
            data = (output / script['source']).read_bytes()
            self.assertEqual(data, b'#!/bin/bash\nset -euo pipefail\n')
            self.assertEqual(script['size'], len(data))

    def test_corrupt_cached_package_fails_before_extraction(self):
        package = json.loads((ROOT / 'ios-tools/cydia/packages.json').read_text())[0]
        with tempfile.TemporaryDirectory() as scratch:
            root = pathlib.Path(scratch)
            cache = root / 'cache'
            cache.mkdir()
            (cache / package['filename']).write_bytes(b'corrupt')
            with self.assertRaisesRegex(ValueError, 'checksum mismatch'):
                stage.stage(root / 'output', cache)


if __name__ == '__main__':
    unittest.main()
