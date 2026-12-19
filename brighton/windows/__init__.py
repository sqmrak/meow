import re
import shutil
import subprocess
from pathlib import Path


def windows_libraries(binaries, graphics, search, dest):
    pending = list(binaries)
    # ANGLE loads the Vulkan loader dynamically, so dumpbin cannot see it.
    # Refresh the graphics libraries together when rebuilding into an existing bin/.
    for name in ("libEGL.dll", "libGLESv2.dll", "vulkan-1.dll"):
        source = graphics / name
        if name == "vulkan-1.dll" and not source.is_file():
            continue
        pending.append(Path(shutil.copy2(source, dest / name)))
    libraries = {}
    for path in (graphics, *search):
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
