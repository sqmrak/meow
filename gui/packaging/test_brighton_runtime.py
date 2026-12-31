import hashlib
import io
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import brighton_runtime as runtime


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.directory = self.root / 'runtime'
        self.name = 'Brighton-v2.2.0-stable-linux-arm64'

    def test_update_keeps_guest_and_rolls_back_on_bad_download(self):
        guest = self.root / '10B500/disk.hfs'
        guest.parent.mkdir()
        guest.write_bytes(b'guest')
        archive = self.root / (self.name + '.tar.gz')
        with tarfile.open(archive, 'w:gz') as package:
            for path in [*runtime.TOOLS, 'scripts/prepare_ios.py', 'scripts/stage_cydia.py',
                         'ios-tools/cydia/bootstrap.sh', 'ios-tools/cydia/packages.json',
                         'ios-tools/prebuilt/brighton_netd_desktop.bin']:
                entry = tarfile.TarInfo(self.name + '/runtime/' + path)
                entry.mode = 0o755
                entry.size = 3
                package.addfile(entry, io.BytesIO(b'abc'))
            package.addfile(tarfile.TarInfo(self.name + '/flutter'))
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        sums = f'{digest}  {archive.name}'

        def download(url, output, limit):
            if output.name == 'SHA256SUMS.txt':
                output.write_text(sums)
            else:
                output.write_bytes(archive.read_bytes())

        with patch.object(runtime, 'download', side_effect=download) as fetch:
            runtime.install(self.directory, 'linux', 'arm64')
            marker = self.directory / 'current'
            installed = marker.read_text()
            self.assertEqual(installed, 'v2.2.0-stable-linux-arm64')
            self.assertEqual({p.name for p in (self.directory / installed).iterdir()},
                             {'bin', 'ios-tools', 'scripts'})
            runtime.install(self.directory, 'linux', 'arm64')
            self.assertEqual(fetch.call_count, 3)
            sums = sums.replace('v2.2', 'v2.3').replace(digest, '0' * 64)
            with self.assertRaisesRegex(ValueError, 'SHA-256'):
                runtime.install(self.directory, 'linux', 'arm64')
            self.assertEqual(marker.read_text(), installed)
            self.assertEqual(guest.read_bytes(), b'guest')
            self.assertEqual(len(list(self.directory.iterdir())), 2)

    def test_zip_rejects_traversal_and_skips_ui(self):
        archive = self.root / 'brighton.zip'
        for path in ('../disk.hfs', 'scripts/../../disk.hfs', 'C:/bad', 'scripts/..\\bad'):
            with zipfile.ZipFile(archive, 'w') as package:
                package.writestr('brighton/flutter.dll', b'app')
                package.writestr('brighton/runtime/' + path, b'bad')
            with self.assertRaises(ValueError):
                runtime.unpack(archive, self.directory, 'windows')
            self.assertFalse(self.directory.exists())

    def test_dmg_resources_are_copied_outside_the_app(self):
        contents = self.root / 'brighton.app/Contents'
        for path in ['Resources/scripts/prepare_ios.py', 'Resources/ios-tools/cydia/packages.json',
                     'MacOS/runtime/brighton-desktop', 'MacOS/brighton']:
            (contents / path).parent.mkdir(parents=True, exist_ok=True)
            (contents / path).touch()
        runtime.copy_macos(contents, self.directory)
        self.assertTrue((self.directory / 'scripts/prepare_ios.py').is_file())
        self.assertTrue((self.directory / 'bin/brighton-desktop').is_file())
        self.assertFalse((self.directory / 'bin/brighton').exists())

    def test_checksum_must_match_one_host(self):
        entry = 'a' * 64 + '  ' + self.name + '.tar.gz\n'
        for text in ('', entry * 2, entry.replace('arm64', 'x64'), entry.replace('stable', 'beta')):
            with self.assertRaises(ValueError):
                runtime.release(text, 'linux', 'arm64')
