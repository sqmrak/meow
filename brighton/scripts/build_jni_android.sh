#!/usr/bin/env bash
set -euo pipefail
: "${BRIGHTON_NDK:?set BRIGHTON_NDK to an android ndk root}"
BRIGHTON_SWIFT=${BRIGHTON_SWIFT:-swift}
if [[ -z ${BRIGHTON_CC:-} ]]; then
    swift_driver=$(command -v "$BRIGHTON_SWIFT")
    BRIGHTON_CC="$(dirname "$(readlink -f "$swift_driver")")/clang"
fi
BRIGHTON_ANDROID_API=${BRIGHTON_ANDROID_API:-28}
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
case "$BRIGHTON_ANDROID_API" in *[!0-9]*|'') echo 'invalid android api' >&2; exit 1 ;; esac
prebuilt=("$BRIGHTON_NDK"/toolchains/llvm/prebuilt/*)
[[ ${#prebuilt[@]} == 1 && -d ${prebuilt[0]}/sysroot ]] || { echo 'expected one ndk sysroot' >&2; exit 1; }
resources=("${prebuilt[0]}"/lib/clang/*)
[[ ${#resources[@]} == 1 && -d ${resources[0]} ]] || { echo 'expected one ndk clang resource directory' >&2; exit 1; }
cd "$root"
[[ -f build/android/arm64-v8a/libBrightonCore.so ]] || { echo 'run make android first' >&2; exit 1; }
# resolve the driver so clang can find the linker beside its real executable
compiler=$(command -v "$BRIGHTON_CC")
compiler=$(readlink -f "$compiler")
"$compiler" --target="aarch64-linux-android$BRIGHTON_ANDROID_API" \
    --sysroot="${prebuilt[0]}/sysroot" -resource-dir="${resources[0]}" \
    -std=c99 -Wall -Wextra -Werror -O2 -fPIC -shared -fuse-ld=lld \
    -Iapp/native -Icore/session -Icore/display -Icore/jit/include app/native/android/brighton_jni.c app/native/android/brighton_performance.c app/native/android/brighton_gpu.c app/native/brighton_egl.c app/native/brighton_stats.c \
    app/native/brighton_ios_gl.c app/native/brighton_ios_gl_transfer.c app/native/brighton_ios_gl_extra.c app/native/brighton_ios_gl_format.c app/native/brighton_pvrtc.c app/native/brighton_ios_gl_fixed.c app/native/brighton_ios_gl_fixed_program.c core/display/brighton_frame.c \
    -Lbuild/android/arm64-v8a -lBrightonCore -landroid -lEGL -lGLESv2 -lGLESv3 -llog -lm \
    -Wl,-z,defs -Wl,-z,max-page-size=16384 -Wl,-z,noexecstack \
    -Wl,-soname,libBrightonAndroid.so '-Wl,-rpath,$ORIGIN' \
    -o build/android/arm64-v8a/libBrightonAndroid.so
python3 -B - "$BRIGHTON_ANDROID_API" <<'PY'
import importlib.util
import hashlib
import json
import sys
from pathlib import Path
spec = importlib.util.spec_from_file_location('artifact', 'scripts/stage_android_core.py')
artifact = importlib.util.module_from_spec(spec)
spec.loader.exec_module(artifact)
path = Path('build/android/arm64-v8a/libBrightonAndroid.so')
artifact.check_elf(path)
path.chmod(0o644)
manifest = Path('build/android/native-manifest.json')
data = json.loads(manifest.read_text())
if data['android_api'] != int(sys.argv[1]):
    raise ValueError('jni and core android api levels differ, rebuild with make android')
data['libraries'][path.name] = hashlib.sha256(path.read_bytes()).hexdigest()
data['libraries'] = dict(sorted(data['libraries'].items()))
manifest.write_text(json.dumps(data, indent=2) + '\n')
PY
