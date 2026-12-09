import re
import shutil
import subprocess
from pathlib import Path


def copy_libraries(binaries, search, dest):
    pending = list(binaries)
    while pending:
        binary = pending.pop()
        output = subprocess.check_output(["readelf", "-d", binary], text=True)
        for name in re.findall(r"Shared library: \[([^\]]+)\]", output):
            if (dest / name).exists():
                continue
            dependency = next((path / name for path in search if (path / name).is_file()), None)
            if dependency is not None:
                pending.append(Path(shutil.copy2(dependency, dest / name)))


def stage_runtime(binaries, search, dest, patchelf):
    # the swift driver leaves a toolchain rpath even with -no-stdlib-rpath
    for binary in binaries:
        subprocess.run([patchelf, "--page-size", "16384", "--set-rpath", "$ORIGIN", binary], check=True)
    copy_libraries(binaries, search, dest)
