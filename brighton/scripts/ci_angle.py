import hashlib
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import urllib.request

revision = "a96fca8d5ee2ca61e8de419e38cd577579281c9e"
checksums = {
    "macos-x64": "2f619e06bcdddc1e3e6fdfdf1abd3d7ada67483780d17577b668247ab6eeb266",
    "macos-arm64": "c8d1f7e51ae89a21cf4caafd0405430dce498e97f9080cdf9c1e265cccb0148e",
    "windows-x64": "e0e195e9b8ac3e6dd50418d2284ab0c3803d7587c7473a2fa97cbd373d15e650",
}


def prepare(target, sdk):
    expected = checksums[target]
    name = f"angle-{target}-{revision}"
    sdk.mkdir(parents=True, exist_ok=True)
    archive = sdk / "angle.tar.gz"
    url = f"https://github.com/yorickreum/angle-libs/releases/download/{revision[:7]}/{name}.tar.gz"
    with urllib.request.urlopen(url, timeout=90) as response, archive.open("wb") as output:
        shutil.copyfileobj(response, output)
    with archive.open("rb") as source:
        if hashlib.file_digest(source, "sha256").hexdigest() != expected:
            raise ValueError("ANGLE archive checksum mismatch")
    with tarfile.open(archive) as source:
        source.extractall(sdk, filter="data")
    root = sdk / name
    (root / "include").rename(sdk / "include")
    (root / "LICENSE").rename(sdk / "LICENSE")
    lib = sdk / "lib"
    lib.mkdir()
    if target == "windows-x64":
        (sdk / "bin").mkdir()
    for stem in ("libEGL", "libGLESv2"):
        if target.startswith("macos-"):
            (root / f"{stem}.dylib").rename(lib / f"{stem}.dylib")
            continue
        # the windows archive ships dlls without import libraries
        dll = sdk / "bin" / f"{stem}.dll"
        (root / dll.name).rename(dll)
        output = subprocess.check_output(["dumpbin", "/nologo", "/exports", dll], text=True)
        symbols = re.findall(r"^\s*\d+\s+[\da-fA-F]+\s+[\da-fA-F]+\s+(\w+)", output, re.M)
        if not symbols:
            raise ValueError(f"no exports in {dll}")
        definition = lib / f"{stem}.def"
        definition.write_text(f"LIBRARY {dll.name}\nEXPORTS\n" + "\n".join(symbols) + "\n")
        subprocess.run(["lib.exe", "/nologo", "/machine:x64", f"/def:{definition}",
                        f"/out:{lib / stem}.lib"], check=True)


if __name__ == "__main__":
    prepare(sys.argv[1], Path(sys.argv[2]))
