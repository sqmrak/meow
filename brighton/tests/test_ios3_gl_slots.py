import os
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class IOS3SlotTableTests(unittest.TestCase):
    @unittest.skipUnless(os.environ.get("BRIGHTON_GL_IOS3_CACHE"), "set BRIGHTON_GL_IOS3_CACHE to the 7C145 dyld_shared_cache_armv7")
    def test_committed_table_matches_the_cache(self):
        output = subprocess.run(
            [sys.executable, "-B", str(ROOT / "scripts/gen_ios3_gl_slots.py"), os.environ["BRIGHTON_GL_IOS3_CACHE"],
             str(ROOT / "app/native/brighton_ios_gl_names.inc")],
            check=True, capture_output=True, text=True).stdout
        self.assertEqual(output, (ROOT / "engine/gl/BrightonIOS3GLSlots.swift").read_text())

    def test_generator_rejects_a_missing_argument(self):
        result = subprocess.run([sys.executable, "-B", str(ROOT / "scripts/gen_ios3_gl_slots.py")], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
