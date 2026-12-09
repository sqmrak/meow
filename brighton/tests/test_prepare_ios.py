import hashlib
import io
import pathlib
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / 'scripts'))
import prepare_ios


class Response(io.BytesIO):
    def geturl(self):
        return 'https://secure-appldnld.apple.com/fixture.ipsw'


class DesktopPreparationTests(unittest.TestCase):
    def test_verified_firmware_is_cached_and_disk_committed_after_prepare(self):
        payload = b'fixture firmware'
        sha256 = hashlib.sha256(payload).hexdigest()
        firmware = ('iPod3,1', 'n18ap', '', '', '', len(payload), sha256, 'fixture.ipsw')
        with tempfile.TemporaryDirectory() as loc:
            root = pathlib.Path(loc)
            guest = root / '7C145'
            cache = root / 'firmware'

            destinations = iter([guest, root / 'second'])

            def prepare(ipsw, executable, resources, staged):
                self.assertEqual(ipsw.read_bytes(), payload)
                self.assertFalse(next(destinations).exists())
                staged.mkdir()
                (staged / 'disk.hfs').write_bytes(b'disk')

            with patch.dict(prepare_ios.FIRMWARES, {'7C145': firmware}), \
                 patch.object(prepare_ios.urllib.request, 'urlopen', return_value=Response(payload)) as fetch, \
                 patch.object(prepare_ios, 'prepare', side_effect=prepare):
                prepare_ios.download('7C145', guest, cache, None, None)
                prepare_ios.download('7C145', root / 'second', cache, None, None)
                fetch.assert_called_once()
            self.assertEqual((guest / 'disk.hfs').read_bytes(), b'disk')

    def test_rejects_mismatched_firmware_before_publishing(self):
        firmware = ('iPod3,1', 'n18ap', '', '', '', 3, '0' * 64, 'fixture.ipsw')
        with tempfile.TemporaryDirectory() as loc:
            root = pathlib.Path(loc)
            with patch.dict(prepare_ios.FIRMWARES, {'7C145': firmware}), \
                 patch.object(prepare_ios.urllib.request, 'urlopen', return_value=Response(b'bad')), \
                 patch.object(prepare_ios, 'prepare') as prepare:
                with self.assertRaisesRegex(ValueError, 'SHA-256'):
                    prepare_ios.download('7C145', root / 'guest', root / 'cache', None, None)
                prepare.assert_not_called()
            self.assertFalse((root / 'cache' / '7C145.ipsw').exists())
