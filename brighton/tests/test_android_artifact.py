import importlib.util
from pathlib import Path
import struct
import tempfile
import unittest

spec = importlib.util.spec_from_file_location(
    "android_artifact", Path(__file__).resolve().parents[1] / "scripts/stage_android_core.py")
artifact = importlib.util.module_from_spec(spec)
spec.loader.exec_module(artifact)


class AndroidArtifactTests(unittest.TestCase):
    def library(self, segments=None, machine=183):
        if segments is None:
            segments = [(1, 5, 0, 0, 0, 256, 256, 16384),
                        (0x6474E551, 6, 0, 0, 0, 0, 0, 16)]
        data = bytearray(256)
        data[:7] = b"\x7fELF\x02\x01\x01"
        struct.pack_into("<HHIQQQIHHHHHH", data, 16,
                         3, machine, 1, 0, 64, 0, 0, 64, 56, len(segments), 0, 0, 0)
        for index, segment in enumerate(segments):
            struct.pack_into("<IIQQQQQQ", data, 64 + index * 56, *segment)
        return data

    def check(self, data):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "libios.so"
            path.write_bytes(data)
            artifact.check_elf(path)

    def test_android_16kb_library(self):
        self.check(self.library())
        self.check(self.library([(1, 5, 0, 0, 0, 256, 256, 65536)]))

    def test_truncated_or_wrong_architecture(self):
        for data in [b"", self.library()[:63], self.library()[:100], self.library(machine=62)]:
            with self.subTest(size=len(data)), self.assertRaises(ValueError):
                self.check(data)

    def test_incompatible_page_alignment(self):
        for alignment, address in [(4096, 0), (24576, 0), (16384, 4096), (65536, 16384)]:
            with self.subTest(alignment=alignment, address=address), self.assertRaises(ValueError):
                self.check(self.library([(1, 5, 0, address, 0, 256, 256, alignment)]))

    def test_unsafe_memory_permissions(self):
        for segments in [[(1, 7, 0, 0, 0, 256, 256, 16384)],
                         [(1, 5, 0, 0, 0, 256, 256, 16384),
                          (0x6474E551, 7, 0, 0, 0, 0, 0, 16)]]:
            with self.subTest(segments=segments), self.assertRaises(ValueError):
                self.check(self.library(segments))

    def test_invalid_load_bounds(self):
        for file_size, memory_size in [(257, 257), (256, 255)]:
            with self.subTest(file_size=file_size), self.assertRaises(ValueError):
                self.check(self.library([(1, 5, 0, 0, 0, file_size, memory_size, 16384)]))
        with self.assertRaises(ValueError):
            self.check(self.library([]))


if __name__ == "__main__":
    unittest.main()
