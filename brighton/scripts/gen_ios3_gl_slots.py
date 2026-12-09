#!/usr/bin/env python3
"""Map the dispatch slots of the 7C145 OpenGLES framework to the slots of the 10b500 executor.

The 7C145 table has 822 slots. Its first 634 follow the 10b500 order, the rest do not (fixed point ES1 calls, draw texture
and matrix palette sit where 10b500 keeps vertex array objects, buffer mapping and program pipelines), so every slot is
translated by the name of the gl wrapper that uses it. A slot whose name has no 10b500 slot maps to -1.

usage: gen_ios3_gl_slots.py DYLD_SHARED_CACHE_ARMV7 app/native/brighton_ios_gl_names.inc > engine/gl/BrightonIOS3GLSlots.swift
"""
import re
import struct
import subprocess
import sys

OPENGLES = "/System/Library/Frameworks/OpenGLES.framework/OpenGLES"
SLOTS = 822
# the TLS word that holds the macro context, and where its front table starts
CONTEXT_OFFSET = 192
TABLE_OFFSET = 16
GLI_OFFSET = 12


class Cache:
    def __init__(self, path):
        self.data = open(path, "rb").read()
        if self.data[:16] != b"dyld_v1   armv7\0":
            sys.exit("expected the single-file armv7 dyld v1 cache")
        mapping_offset, mapping_count, image_offset, image_count = struct.unpack_from("<4I", self.data, 16)
        self.mappings = [struct.unpack_from("<3Q", self.data, mapping_offset + i * 32) for i in range(mapping_count)]
        self.images = {}
        for i in range(image_count):
            address, _, _, path_offset, _ = struct.unpack_from("<3Q2I", self.data, image_offset + i * 32)
            end = self.data.index(b"\0", path_offset)
            self.images.setdefault(self.data[path_offset:end].decode(), address)

    def offset(self, address):
        for base, size, offset in self.mappings:
            if base <= address < base + size:
                return offset + address - base
        sys.exit(f"unmapped cache address {address:#x}")

    def read(self, address, count):
        offset = self.offset(address)
        return self.data[offset:offset + count]

    def exports(self, image):
        header = struct.unpack("<7I", self.read(image, 28))
        cursor = image + 28
        symbols = None
        for _ in range(header[4]):
            command, length = struct.unpack("<2I", self.read(cursor, 8))
            if command == 2:
                symbols = struct.unpack("<4I", self.read(cursor + 8, 16))
            cursor += length
        if symbols is None:
            sys.exit("image has no symbol table")
        sym_offset, count, str_offset, _ = symbols
        found = {}
        for i in range(count):
            string, kind, section, flags, value = struct.unpack_from("<IBBHI", self.data, sym_offset + i * 12)
            if kind != 0x0F or not section or not string:
                continue
            end = self.data.index(b"\0", str_offset + string)
            found[self.data[str_offset + string:end].decode()] = value
        return found


def dispatch_slot(code):
    """The slot a gl wrapper calls: the last word it loads from the macro context at an offset of the front table or beyond."""
    cursor = 0
    loads = []
    saw_context = False
    while cursor + 2 <= len(code):
        first, = struct.unpack_from("<H", code, cursor)
        if first >> 11 >= 0x1D:
            if cursor + 4 > len(code):
                break
            second, = struct.unpack_from("<H", code, cursor + 2)
            if first & 0xFFF0 == 0xF8D0:
                loads.append(second & 0xFFF)
            cursor += 4
        else:
            if first & 0xF800 == 0x6800:
                loads.append(((first >> 6) & 31) * 4)
            cursor += 2
    saw_context = CONTEXT_OFFSET in loads
    table = [offset for offset in loads if offset >= TABLE_OFFSET and offset != CONTEXT_OFFSET]
    if not saw_context or not table or table[-1] & 3:
        return None
    return (table[-1] - TABLE_OFFSET) // 4


def variants(name):
    """Names the 10b500 table may use for the same call."""
    base = re.sub(r"(OES|EXT|APPLE)$", "", name)
    return [name, base, base + "EXT", base + "OES", base + "APPLE"]


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    cache = Cache(sys.argv[1])
    image = cache.images[OPENGLES]
    exports = cache.exports(image)
    canonical = {}
    for line in open(sys.argv[2]):
        match = re.match(r'\s*\[(\d+)\]\s*=\s*"([^"]+)"', line)
        if match:
            for name in match.group(2).split("/"):
                canonical.setdefault(name, int(match.group(1)))
    wrappers = sorted((address & ~1, name) for name, address in exports.items() if re.match(r"_gl[A-Z]", name))
    slots = {}
    for index, (address, name) in enumerate(wrappers):
        limit = wrappers[index + 1][0] if index + 1 < len(wrappers) else address + 0x30
        slot = dispatch_slot(cache.read(address, min(limit - address, 0x40)))
        if slot is None:
            continue
        if not 0 <= slot < SLOTS:
            sys.exit(f"{name} calls slot {slot} outside the {SLOTS} slot table")
        slots.setdefault(slot, []).append(name[1:])
    table = []
    lost = []
    for slot in range(SLOTS):
        target = -1
        for name in slots.get(slot, []):
            for candidate in variants(name):
                if candidate in canonical:
                    target = canonical[candidate]
                    break
            if target >= 0:
                break
        if slot in slots and target < 0:
            lost.append((slot, slots[slot]))
        table.append(target)
    print("// generated by scripts/gen_ios3_gl_slots.py from the 7C145 OpenGLES framework and brighton_ios_gl_names.inc")
    print("// index: slot of the 7C145 dispatch table, value: slot of the executor (10b500 numbering), -1 for a slot with no call")
    for slot, names in lost:
        print(f"// no executor slot: {slot} {'/'.join(names)}")
    print("enum BrightonIOS3GLSlots {")
    print("    static let executor: [Int16] = [")
    for start in range(0, SLOTS, 16):
        print("        " + ", ".join(str(value) for value in table[start:start + 16]) + ",")
    print("    ]")
    print("}")


if __name__ == "__main__":
    main()
