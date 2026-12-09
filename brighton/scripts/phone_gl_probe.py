#!/usr/bin/env python3
"""Build an owned source snapshot and run standalone GPU probes, without opening the app."""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ["brighton_egl.c", "brighton_stats.c", "brighton_ios_gl.c", "brighton_ios_gl_transfer.c",
           "brighton_ios_gl_extra.c", "brighton_ios_gl_format.c", "brighton_pvrtc.c", "brighton_ios_gl_fixed.c", "brighton_ios_gl_fixed_program.c"]
FIXTURES = ["ios_gl_gpu_test.c", "ios_gl_bench.c", "ios_gl_present_bench.c", "ios_gl_stream_test.c", "ios_gl_shadow_test.c"]


def snapshot(stage):
    destination = stage / "source"
    if destination.exists():
        raise RuntimeError("source snapshot already exists; choose another --output to preserve provenance")
    files = list((ROOT / "app/native").glob("*.h")) + list((ROOT / "app/native").glob("*.inc"))
    files += [ROOT / "app/native" / name for name in SOURCES]
    files += list((ROOT / "core/session").glob("*.h"))
    files += [ROOT / "tests" / name for name in FIXTURES]
    manifest = {"utc": datetime.datetime.now(datetime.timezone.utc).isoformat(), "sha256": {}}
    for source in sorted(set(files)):
        relative = source.relative_to(ROOT)
        data = source.read_bytes()
        target = destination / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
        manifest["sha256"][str(relative)] = hashlib.sha256(data).hexdigest()
    stage.mkdir(parents=True, exist_ok=True)
    (stage / "source-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print("snapshot", manifest["utc"], "files", len(manifest["sha256"]), flush=True)
    return destination


def build(source, directory, compiler, flags, libraries):
    directory.mkdir(parents=True, exist_ok=True)
    shared = [str(source / "app/native" / name) for name in SOURCES]
    includes = ["-I" + str(source / "app/native"), "-I" + str(source / "core/session")]
    fixtures = [("gpu", "ios_gl_gpu_test.c"), ("bench", "ios_gl_bench.c"), ("present", "ios_gl_present_bench.c"),
                ("stream", "ios_gl_stream_test.c"), ("shadow", "ios_gl_shadow_test.c")]
    binaries = {}
    for name, fixture in fixtures:
        output = directory / ("brighton-perf-" + name)
        command = [compiler] + flags + ["-std=c99", "-Wall", "-Wextra", "-Werror", "-O2"] + includes + shared
        command += [str(source / "tests" / fixture)]
        command += libraries + ["-o", str(output)]
        print("build", output.name, flush=True)
        subprocess.run(command, check=True, cwd=ROOT)
        binaries[name] = output
    return binaries


def run_cases(binaries, output, runner, samples):
    results = []
    cases = [("gpu", []), ("stream", []), ("shadow", []), ("bench", ["all", "20000"])]
    cases += [("present", ["300"]) for sample in range(samples)]
    for number, (name, args) in enumerate(cases):
        command = runner(binaries[name], args)
        print("run", name, args, flush=True)
        completed = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=120)
        log = output / (f"{number:02d}-{name}.txt")
        log.write_text(completed.stdout)
        print(completed.stdout[-3500:], end="", flush=True)
        print("exit", completed.returncode, "log", log, flush=True)
        results.append({"case": name, "args": args, "status": completed.returncode, "log": str(log)})
    (output / "results.json").write_text(json.dumps(results, indent=2) + "\n")
    return all(result["status"] == 0 for result in results)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--serial", required=True)
    parser.add_argument("--output", type=Path, default=ROOT / ".build/performance-pass2/phone")
    parser.add_argument("--host", action="store_true")
    parser.add_argument("--samples", type=int, default=3)
    args = parser.parse_args()
    if not 1 <= args.samples <= 10: parser.error("samples must be 1 to 10")
    output = args.output.resolve()
    source = snapshot(output)
    compiler = os.environ.get("BRIGHTON_HOST_CC") or shutil.which("clang")
    if not compiler: raise RuntimeError("set BRIGHTON_HOST_CC to a native clang compiler")
    ok = True
    if args.host:
        host = output / "host"
        binaries = build(source, host, compiler, [], ["-lEGL", "-lGLESv2", "-lpthread", "-lm"])
        def host_runner(binary, argv): return ["env", "EGL_PLATFORM=surfaceless", str(binary)] + argv
        ok = run_cases(binaries, host, host_runner, args.samples)
    ndk = Path(os.environ.get("BRIGHTON_NDK", ROOT / ".toolchains/android-ndk-r30"))
    prebuilts = list((ndk / "toolchains/llvm/prebuilt").glob("*"))
    if len(prebuilts) != 1: raise RuntimeError("expected one NDK prebuilt directory")
    resources = list((prebuilts[0] / "lib/clang").glob("*"))
    if len(resources) != 1: raise RuntimeError("expected one NDK clang resource directory")
    flags = ["--target=aarch64-linux-android28", "--sysroot=" + str(prebuilts[0] / "sysroot"),
             "-resource-dir=" + str(resources[0]), "-fuse-ld=lld", "-fPIE", "-pie"]
    binaries = build(source, output, compiler, flags, ["-lEGL", "-lGLESv2", "-lGLESv3", "-landroid", "-llog", "-lm"])
    adb = os.environ.get("BRIGHTON_ADB", "adb")
    prefix = [adb, "-s", args.serial]
    for binary in binaries.values():
        remote = "/data/local/tmp/" + binary.name
        subprocess.run(prefix + ["push", str(binary), remote], check=True)
        subprocess.run(prefix + ["shell", "chmod", "700", remote], check=True)
    def phone_runner(binary, argv): return prefix + ["shell", "/data/local/tmp/" + binary.name] + argv
    ok = run_cases(binaries, output, phone_runner, args.samples) and ok
    return 0 if ok else 1


if __name__ == "__main__":
    try: sys.exit(main())
    except (RuntimeError, subprocess.SubprocessError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
