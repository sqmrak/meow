import re
import shutil
import subprocess
from pathlib import Path


def windows_libraries(binaries, search, dest):
    pending = list(binaries)
    libraries = {}
    for path in search:
        for dll in path.glob("*.dll"):
            libraries.setdefault(dll.name.lower(), dll)
    copied = {p.name.lower() for p in dest.glob("*.dll")}
    while pending:
        binary = pending.pop()
        output = subprocess.check_output(["dumpbin", "/nologo", "/dependents", binary], text=True)
        for name in re.findall(r"^\s+(\S+\.dll)\s*$", output, re.I | re.M):
            key = name.lower()
            if key in libraries and key not in copied:
                copied.add(key)
                pending.append(Path(shutil.copy2(libraries[key], dest / name)))
            elif key not in copied and key.startswith(("swift", "foundation", "libegl", "libgles", "zlib")):
                raise ValueError(f"missing Windows runtime dependency {name} for {binary.name}")
