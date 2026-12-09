#!/usr/bin/env python3
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile

SYSTEM_LIBRARIES = {"libc.so", "libm.so", "libdl.so", "liblog.so", "libandroid.so", "libz.so", "libEGL.so", "libGLESv2.so", "libGLESv3.so"}
SESSION_SYMBOLS = {
    "brighton_ios_prepare", "brighton_ios_prepare_with_options", "brighton_ios_prepare_for_device", "brighton_ios_resize",
    "brighton_session_create", "brighton_session_start", "brighton_session_stop",
    "brighton_session_destroy", "brighton_session_snapshot", "brighton_session_frame",
    "brighton_session_boot_screen", "brighton_session_input", "brighton_session_error", "brighton_session_messages",
    "brighton_session_vibration",
    "brighton_session_audio", "brighton_session_wait_audio",
    "brighton_session_create_with_memory", "brighton_session_set_frame_rate",
    "brighton_session_display_size",
}


def check_elf(path):
    data = path.read_bytes()
    if len(data) < 64 or data[:6] != b"\x7fELF\x02\x01":
        raise ValueError(f"not a little-endian elf64 library: {path}")
    header = struct.unpack_from("<HHIQQQIHHHHHH", data, 16)
    kind, machine, _, _, phoff = header[:5]
    phsize, phcount = header[8:10]
    if kind != 3 or machine != 183 or phsize != 56 or phoff + phsize * phcount > len(data):
        raise ValueError(f"not an aarch64 shared library: {path}")
    load_count = 0
    for index in range(phcount):
        kind, flags, offset, address, _, file_size, memory_size, alignment = struct.unpack_from("<IIQQQQQQ", data, phoff + index * phsize)
        if kind == 1:
            load_count += 1
            if file_size > memory_size or offset + file_size > len(data):
                raise ValueError(f"invalid load segment bounds: {path}")
            if alignment < 16384 or alignment & (alignment - 1) or (address - offset) % alignment:
                raise ValueError(f"load segment is not aligned for 16 kb pages: {path}")
            if flags & 3 == 3:
                raise ValueError(f"writable executable segment: {path}")
        if kind == 0x6474E551 and flags & 1:
            raise ValueError(f"executable stack: {path}")
    if not load_count:
        raise ValueError(f"shared library has no load segments: {path}")


def readelf(tool, path, *options):
    return subprocess.check_output([tool, *options, str(path)], text=True)


def stage(args):
    output = args.output.absolute()
    if output.is_symlink():
        raise ValueError("output must not be a symlink")
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = Path(tempfile.mkdtemp(prefix="brighton-android-", dir=output.parent))
    try:
        abi = temporary / "arm64-v8a"
        abi.mkdir()
        pending = [args.core]
        copied = {}
        while pending:
            source = pending.pop()
            name = source.name
            if name in copied:
                continue
            check_elf(source)
            dynamic = readelf(args.readelf, source, "--dynamic", "--wide")
            for search_path in re.findall(r"(?:RUNPATH|RPATH).*?\[(.*?)\]", dynamic):
                if any(part not in {"$ORIGIN", "${ORIGIN}"} for part in search_path.split(":")):
                    raise ValueError(f"nonportable library search path in {source}: {search_path}")
            for dependency in re.findall(r"Shared library: \[(.*?)\]", dynamic):
                if dependency in SYSTEM_LIBRARIES:
                    continue
                if Path(dependency).name != dependency:
                    raise ValueError(f"invalid dependency name: {dependency}")
                candidate = next((directory / dependency for directory in [args.swift_libs, args.ndk_libs]
                                  if (directory / dependency).is_file()), None)
                if candidate is None:
                    raise ValueError(f"missing android dependency of {name}: {dependency}")
                pending.append(candidate)
            target = abi / name
            shutil.copyfile(source, target)
            target.chmod(0o644)
            copied[name] = hashlib.sha256(target.read_bytes()).hexdigest()
        symbols = readelf(args.readelf, abi / args.core.name, "--dyn-syms", "--wide")
        exported = set()
        for line in symbols.splitlines():
            fields = line.split()
            if len(fields) == 8 and fields[4] == "GLOBAL" and fields[5] in {"DEFAULT", "PROTECTED"} and fields[6] != "UND":
                exported.add(fields[7])
        if not SESSION_SYMBOLS <= exported:
            raise ValueError(f"missing session exports: {sorted(SESSION_SYMBOLS - exported)}")
        manifest = {"abi": "arm64-v8a", "android_api": args.api,
                    "libraries": dict(sorted(copied.items()))}
        (temporary / "native-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
        if output.exists():
            shutil.rmtree(output)
        temporary.rename(output)
        print(f"staged {len(copied)} android arm64 libraries in {output}")
    finally:
        if temporary.exists():
            shutil.rmtree(temporary)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--core", type=Path, required=True)
    parser.add_argument("--swift-libs", type=Path, required=True)
    parser.add_argument("--ndk-libs", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--api", type=int, required=True)
    parser.add_argument("--readelf", default="readelf")
    args = parser.parse_args()
    try:
        stage(args)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"android staging failed: {error}\n")


if __name__ == "__main__":
    main()
