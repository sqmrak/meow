#!/usr/bin/env python3
import argparse
import os
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
HOSTS = {"Linux": "linux", "Darwin": "macos", "Windows": "windows"}
ARCHES = {"amd64": "x86-64", "x86_64": "x86-64", "arm64": "arm64", "aarch64": "arm64"}
RUST_ARCH = {"x86-64": "x86_64", "arm64": "aarch64"}
RUST_OS = {"linux": "unknown-linux-gnu", "macos": "apple-darwin", "windows": "pc-windows-msvc"}
TARGETS = {f"{system}-{arch}": (system, arch) for system in RUST_OS for arch in RUST_ARCH}



def binary_target(path):
    with path.open("rb") as binary:
        header = binary.read(64)
        if header.startswith(b"\x7fELF") and header[4:6] == b"\x02\x01":
            machine, = struct.unpack_from("<H", header, 18)
            return "linux", {62: "x86-64", 183: "arm64"}.get(machine)
        if header.startswith(b"MZ"):
            offset, = struct.unpack_from("<I", header, 60)
            binary.seek(offset)
            signature, machine = struct.unpack("<4sH", binary.read(6))
            if signature == b"PE\0\0":
                return "windows", {0x8664: "x86-64", 0xaa64: "arm64"}.get(machine)
        if header.startswith(b"\xcf\xfa\xed\xfe"):
            machine, = struct.unpack_from("<I", header, 4)
            return "macos", {0x01000007: "x86-64", 0x0100000c: "arm64"}.get(machine)
        if header[:4] in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
            count, = struct.unpack_from(">I", header, 4)
            if count <= 32:
                size = 20 if header[3] == 0xbe else 32
                cpu_types = [0x01000007, 0x0100000c]
                binary.seek(8)
                slices = [struct.unpack_from(">I", binary.read(size))[0] for _ in range(count)]
                return "macos", tuple(arch for code, arch in zip(cpu_types, ("x86-64", "arm64"))
                                      if code in slices)
    return None


def verify(path, system, arch):
    detected = binary_target(path) if path.is_file() else None
    if not detected or detected[0] != system or (
        arch not in detected[1] if isinstance(detected[1], tuple) else arch != detected[1]
    ):
        raise ValueError(f"{path} must be a {system} {arch} executable or library")


def copy_python(runtime, dest, arch):
    verify(runtime / "python.exe", "windows", arch)
    for binary in runtime.iterdir():
        if binary.suffix.lower() in {".dll", ".pyd"}:
            verify(binary, "windows", arch)
    shutil.copytree(runtime, dest)


def cargo_environment():
    env = os.environ.copy()
    if "CARGO_ENCODED_RUSTFLAGS" in env:
        flags = [flag for flag in env["CARGO_ENCODED_RUSTFLAGS"].split("\x1f") if flag]
    else:
        flags = env.get("RUSTFLAGS", "").split()
    flags += ["--remap-path-prefix", f"{Path.home()}=/build",
              "--remap-path-prefix", f"{ROOT}=/src/meow"]
    env["CARGO_ENCODED_RUSTFLAGS"] = "\x1f".join(flags)
    return env


def check_build_paths(stage):
    paths = [ROOT]
    if len(Path.home().parts) > 2:
        paths.append(Path.home())
    prefixes = {text.encode(encoding) for path in paths
                for text in (str(path) + os.sep, path.as_posix() + "/")
                for encoding in ("utf-8", "utf-16-le")}
    for file in stage.rglob("*"):
        if file.is_file():
            contents = file.read_bytes()
            if any(prefix in contents for prefix in prefixes):
                raise ValueError(f"{file.relative_to(stage)} contains a build machine path")


def package(args):
    host = HOSTS.get(platform.system())
    machine = ARCHES.get(platform.machine().lower())
    default = f"{host}-{machine}"
    target = args.target or default
    if target not in TARGETS:
        raise ValueError(f"unsupported desktop target: {target}")
    system, arch = TARGETS[target]
    if args.gui_binary and args.rust_target:
        raise ValueError("--rust-target only applies when building the GUI")
    windows = system == "windows"
    cpu = RUST_ARCH[arch]
    triple = args.rust_target or f"{cpu}-{RUST_OS[system]}"
    rust_targets = {f"{cpu}-{RUST_OS[system]}"}
    if windows:
        rust_targets.add(f"{cpu}-pc-windows-gnullvm")
        if arch == "x86-64":
            rust_targets.add(f"{cpu}-pc-windows-gnu")
    if triple not in rust_targets:
        raise ValueError(f"{triple} is not a Rust target for {target}")
    if args.python_runtime and not windows:
        raise ValueError("--python-runtime only applies to Windows")
    ext = ".exe" if windows else ""
    name = f"meow{ext}"
    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="meow-desktop-", dir=args.output) as work_dir:
        work = Path(work_dir)
        stage = work / "package"
        stage.mkdir()
        gui = args.gui_binary
        if gui is None:
            cargo_target = ROOT / "target" / "desktop-gui"
            subprocess.run(["cargo", "build", "--release", "--locked", "--target", triple,
                            "--target-dir", cargo_target], cwd=ROOT / "gui",
                           check=True, env=cargo_environment())
            gui = cargo_target / triple / "release" / name
        verify(gui, system, arch)
        shutil.copy2(gui, stage / name)
        for lib in args.gui_library:
            verify(lib, system, arch)
            shutil.copy2(lib, stage)
        if not windows:
            meow = stage / name
            meow.chmod(meow.stat().st_mode | 0o111)
        if args.python_runtime:
            copy_python(args.python_runtime, stage / "python", arch)

        licenses = stage / "licenses"
        licenses.mkdir()
        shutil.copy2(ROOT / "LICENSE", licenses / "meow.txt")
        for license_file in (ROOT / "gui/assets").glob("LICENSE-*"):
            shutil.copy2(license_file, licenses)
        for license_file in args.license:
            shutil.copy2(license_file, licenses)
        check_build_paths(stage)
        archive = args.output / f"meow-{target}.zip"
        temporary = work / archive.name
        with zipfile.ZipFile(temporary, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as output:
            for file in sorted(stage.rglob("*")):
                if file.is_file():
                    output.write(file, file.relative_to(stage))
        with zipfile.ZipFile(temporary) as output:
            if damaged := output.testzip():
                raise ValueError(f"archive verification failed: {damaged}")
        os.replace(temporary, archive)
    print(archive)


def absolute(value):
    return Path(value).resolve()


def main():
    parser = argparse.ArgumentParser(description="Build and package the meow editor.")
    parser.add_argument("--target", choices=sorted(TARGETS), help="default: native host")
    parser.add_argument("--output", type=absolute, default=ROOT / "target/desktop")
    parser.add_argument("--gui-binary", type=absolute, help="already-built meow GUI")
    parser.add_argument("--rust-target", help="Rust target triple for the GUI build")
    parser.add_argument("--gui-library", type=absolute, action="append", default=[], help="additional GUI runtime library")
    parser.add_argument("--python-runtime", type=absolute, help="unpacked Windows embeddable Python")
    parser.add_argument("--license", type=absolute, action="append", default=[], help="additional runtime license")
    try:
        package(parser.parse_args())
    except (OSError, ValueError, struct.error, subprocess.CalledProcessError) as error:
        print(f"meow: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
