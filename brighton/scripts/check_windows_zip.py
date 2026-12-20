import sys
import zipfile
from pathlib import Path, PurePosixPath

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from windows import runtime_dll


def check(archive):
    required = {"brighton-desktop.exe", "brightoniosprep.exe", "brightondisktool.exe",
                "libegl.dll", "libglesv2.dll", "swiftcore.dll", "foundation.dll"}
    with zipfile.ZipFile(archive) as package:
        for entry in package.namelist():
            path = PurePosixPath(entry.replace("\\", "/").lower())
            if len(path.parts) < 3 or path.parts[1] != "runtime":
                continue
            if path.suffix == ".dll" and not runtime_dll(path.name):
                raise ValueError(f"unexpected Windows runtime dependency: {entry}")
            if len(path.parts) == 3:
                required.discard(path.name)
    if required:
        raise ValueError(f"missing Windows runtime files: {sorted(required)}")


if __name__ == "__main__":
    check(sys.argv[1])
