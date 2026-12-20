import os
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

from scripts.check_windows_zip import check
from windows import windows_libraries


class WindowsRuntimeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.sdk = root / "sdk"
        self.dest = root / "runtime"
        self.system = root / "Windows" / "System32"
        for folder in (self.sdk, self.dest, self.system):
            folder.mkdir(parents=True)
        env = patch.dict(os.environ, {"SystemRoot": str(self.system.parent), "PATH": str(self.system)})
        env.start()
        self.addCleanup(env.stop)

    def test_only_runtime_imports_followed(self):
        imports = {
            "BrightonIOSPrep.exe": ["WINMM.dll", "swiftCore.dll", "bcrypt.dll", "VCRUNTIME140.dll"],
            "swiftCore.dll": ["Foundation.dll", "ADVAPI32.dll", "api-ms-win-core-file.dll"],
            "Foundation.dll": ["SWIFTCORE.dll", "_FoundationICU.dll", "ext-ms-win-test.dll"],
            "_FoundationICU.dll": ["CRYPT32.dll", "combase.dll"],
        }
        for names in imports.values():
            for name in names:
                if name != "SWIFTCORE.dll":
                    (self.sdk / name).touch()
        (self.sdk / "VCRUNTIME140.dll").unlink()
        (self.system / "VCRUNTIME140.dll").touch()
        (self.system / "swiftCore.dll").write_bytes(b"system")
        (self.sdk / "swiftCore.dll").write_bytes(b"sdk")

        def dumpbin(args, text):
            return "".join(f"    {name}\n" for name in imports[args[-1].name])

        with patch("windows.subprocess.check_output", side_effect=dumpbin):
            windows_libraries([self.dest / "BrightonIOSPrep.exe"], [self.system, self.sdk], self.dest)
        self.assertEqual({p.name for p in self.dest.iterdir()},
                         {"swiftCore.dll", "Foundation.dll", "_FoundationICU.dll"})
        self.assertEqual((self.dest / "swiftCore.dll").read_bytes(), b"sdk")

    def test_missing_swift_dependency(self):
        with patch("windows.subprocess.check_output", return_value="    dispatch.dll\n"):
            with self.assertRaisesRegex(ValueError, "dispatch.dll"):
                windows_libraries([self.dest / "test.exe"], [self.sdk], self.dest)

    def test_stale_output_and_packaged_system_dll(self):
        (self.dest / "WINMM.dll").touch()
        with self.assertRaisesRegex(ValueError, "WINMM"):
            windows_libraries([], [], self.dest)
        archive = self.dest / "test.zip"
        with zipfile.ZipFile(archive, "w") as package:
            package.writestr("Brighton/runtime/WINMM.dll", b"")
        with self.assertRaisesRegex(ValueError, "WINMM"):
            check(archive)
