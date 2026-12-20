import os
import re
import shutil
import subprocess
from pathlib import Path


REDIST = {"vcruntime140.dll", "vcruntime140_1.dll", "msvcp140.dll"}
RUNTIME = re.compile(
    r"(?:libegl|libglesv2|swift[a-z0-9_]*|foundation[a-z0-9_]*|_foundationicu|"
    r"blocksruntime|dispatch|zlib1?)\.dll", re.ASCII | re.IGNORECASE)


def runtime_dll(name):
    return name.lower() in REDIST or RUNTIME.fullmatch(name) is not None


def windows_libraries(binaries, search, dest):
    # a system dll beside the exe can replace the one from the user's windows build
    roots = [Path(os.environ[key]).resolve() for key in ("SystemRoot", "WINDIR") if os.environ.get(key)]
    libraries = {}
    for path in search:
        path = path.resolve()
        if not path.is_dir() or any(path.is_relative_to(root) for root in roots):
            continue
        for dll in path.iterdir():
            if not runtime_dll(dll.name) or not dll.is_file():
                continue
            if any(dll.resolve().is_relative_to(root) for root in roots):
                continue
            libraries.setdefault(dll.name.lower(), dll)

    pending = list(binaries)
    copied = set()
    for dll in dest.iterdir():
        if dll.suffix.lower() == ".dll" and not runtime_dll(dll.name):
            raise ValueError(f"unexpected Windows DLL {dll.name}, use a clean output directory")
    while pending:
        binary = pending.pop()
        output = subprocess.check_output(["dumpbin", "/nologo", "/dependents", binary], text=True)
        for name in re.findall(r"^\s+(\S+\.dll)\s*$", output, re.I | re.M):
            key = name.lower()
            if key in copied or not runtime_dll(name):
                continue
            if key not in libraries:
                if key in REDIST:
                    continue
                raise ValueError(f"missing Windows runtime dependency {name} for {binary.name}")
            copied.add(key)
            pending.append(Path(shutil.copy2(libraries[key], dest / name)))
