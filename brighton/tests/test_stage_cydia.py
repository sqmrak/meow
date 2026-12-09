import hashlib
import io
import pathlib
import sys
import unittest
import urllib.error
from unittest.mock import patch

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / 'scripts'))
import stage_cydia


class PackageDownloadTests(unittest.TestCase):
    data = b'package bytes'
    package = {
        'filename': 'sample.deb',
        'url': 'https://apt.saurik.com/sample.deb',
        'size': len(data),
        'sha256': hashlib.sha256(data).hexdigest(),
    }

    def test_reset_during_connect_and_read(self):
        body = io.BytesIO()
        with patch.object(body, 'read', side_effect=ConnectionResetError):
            with patch.object(stage_cydia.urllib.request, 'urlopen', side_effect=[
                urllib.error.URLError(ConnectionResetError()), body, io.BytesIO(self.data),
            ]) as open_url:
                self.assertEqual(stage_cydia.download_package(self.package), self.data)
        self.assertEqual(open_url.call_count, 3)

    def test_retry_limit_reports_package(self):
        with patch.object(stage_cydia.urllib.request, 'urlopen',
                          side_effect=ConnectionResetError('connection reset')) as open_url:
            with self.assertRaisesRegex(RuntimeError, r'sample\.deb: connection reset'):
                stage_cydia.download_package(self.package)
        self.assertEqual(open_url.call_count, 3)

    def test_corrupt_content_is_rejected(self):
        with patch.object(stage_cydia.urllib.request, 'urlopen',
                          return_value=io.BytesIO(b'x' * len(self.data))) as open_url:
            with self.assertRaisesRegex(ValueError, 'checksum mismatch'):
                stage_cydia.download_package(self.package)
        self.assertEqual(open_url.call_count, 1)

    def test_short_body_is_retried(self):
        with patch.object(stage_cydia.urllib.request, 'urlopen', side_effect=[
            io.BytesIO(self.data[:-1]), io.BytesIO(self.data),
        ]) as open_url:
            self.assertEqual(stage_cydia.download_package(self.package), self.data)
        self.assertEqual(open_url.call_count, 2)
