#!/usr/bin/env python3
"""Fail if the rust code translated code calls through the refill thunks touches a vector or floating point register.

The thunks (`DBTEngine.emitRefillThunk`) save the general registers and the flags and leave the vector registers alone,
which is only right while the compiled code never uses them: a refill can happen in the middle of a vector load or store.
Reads the disassembly of the static library (llvm-objdump, from BRIGHTON_OBJDUMP, on PATH, or in the ndk of
BRIGHTON_NDK) and checks every function reachable from `brighton_tlb_refill`, which may call each other and nothing else.
The interpreter and the block compiler are entered between instructions, where no vector register is live, and are free
to use them.
"""
import os
import re
import shutil
import subprocess
import sys

VECTOR = re.compile(r"(?<![\w#])[vqdsbh]\d{1,2}(?![\w])")
CRATE = "brighton_rs"
ROOT = "brighton_tlb_refill"


def objdump():
    candidates = [os.environ.get("BRIGHTON_OBJDUMP"), shutil.which("llvm-objdump")]
    ndk = os.environ.get("BRIGHTON_NDK")
    if ndk:
        prebuilt = os.path.join(ndk, "toolchains/llvm/prebuilt")
        if os.path.isdir(prebuilt):
            candidates += [os.path.join(prebuilt, host, "bin/llvm-objdump") for host in os.listdir(prebuilt)]
    for candidate in candidates:
        if candidate and os.path.exists(candidate):
            return candidate
    sys.exit("llvm-objdump not found, set BRIGHTON_OBJDUMP")


def owned(name):
    """the crate's own symbols: mangled ones carry its name, exported ones start with brighton_"""
    return CRATE in name or name.startswith("brighton_")


def main():
    library = sys.argv[1] if len(sys.argv) > 1 else "build/rust/android/libbrighton_rs.a"
    listing = subprocess.run([objdump(), "-dr", "--no-show-raw-insn", library], check=True, capture_output=True, text=True).stdout
    calls, vectors, function = {}, {}, None
    for line in listing.splitlines():
        header = re.match(r"^[0-9a-f]+ <(.+)>:$", line)
        if header:
            function = header.group(1) if owned(header.group(1)) else None
            if function:
                calls.setdefault(function, set())
                vectors.setdefault(function, [])
            continue
        if function is None:
            continue
        relocation = re.search(r"R_AARCH64_CALL26\s+(\S+)", line)
        if relocation:
            # a call inside one object file is a relocation against the function's own section, `.text.<symbol>`
            calls[function].add(relocation.group(1).removeprefix(".text."))
        match = re.match(r"^\s+[0-9a-f]+:\s+(\S+)\s*(.*)$", line)
        if match and VECTOR.search(match.group(2).split("//")[0]):
            vectors[function].append(f"{match.group(1)} {match.group(2)}")
    if ROOT not in calls:
        sys.exit(f"{ROOT} not found in {library}")
    reached, pending = set(), [ROOT]
    while pending:
        function = pending.pop()
        if function in reached:
            continue
        reached.add(function)
        for target in sorted(calls[function]):
            if target not in calls:
                sys.exit(f"{function} calls {target}, outside the crate")
            pending.append(target)
        if vectors[function]:
            sys.exit(f"{function} uses a vector register, the refill thunks do not save them: {vectors[function][0]}")
    print(f"{len(reached)} functions of {CRATE} under {ROOT}: no vector registers, no calls outside the crate ({library})")


if __name__ == "__main__":
    main()
