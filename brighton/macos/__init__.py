import shutil
import subprocess
from pathlib import Path


def mac_graphics(graphics, binaries, dest):
    names = ("libEGL.dylib", "libGLESv2.dylib")
    copies = [Path(shutil.copy2(graphics / "lib" / name, dest)) for name in names]
    for binary in (*binaries, *copies):
        dependencies = subprocess.check_output(["otool", "-L", binary], text=True).splitlines()[1:]
        for line in dependencies:
            path = line.strip().rsplit(" (", 1)[0]
            name = Path(path).name
            if name in names and path != f"@loader_path/{name}":
                subprocess.run(["install_name_tool", "-change", path, f"@loader_path/{name}", binary], check=True)
    for binary in (*copies, *binaries):
        subprocess.run(["codesign", "--force", "--sign", "-", binary], check=True)
