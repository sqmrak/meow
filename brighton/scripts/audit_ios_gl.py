#!/usr/bin/env python3
"""Read the armv7 cache and report the EAGL dispatch contract without changing it."""
import argparse
import hashlib
import json
import mmap
import struct
import sys
from dataclasses import dataclass
from pathlib import Path


class AuditError(ValueError):
    pass


class Bytes:
    def __init__(self, data):
        self.data = data

    def range(self, offset, count):
        if offset < 0 or count < 0 or offset > len(self.data) - count:
            raise AuditError("read outside cache")
        return self.data[offset:offset + count]

    def unpack(self, fmt, offset):
        return struct.unpack(fmt, self.range(offset, struct.calcsize(fmt)))

    def string(self, offset, end):
        if end < offset or end > len(self.data):
            raise AuditError("string outside table")
        # cache paths and exported names cannot require an unbounded scan
        raw = self.range(offset, min(end - offset, 4096))
        stop = raw.find(b"\0")
        if stop < 0:
            raise AuditError("unterminated cache string")
        try:
            return raw[:stop].decode("utf-8")
        except UnicodeDecodeError as error:
            raise AuditError("invalid cache string") from error


@dataclass(frozen=True)
class Symbol:
    name: str
    address: int
    thumb: bool


class Cache:
    def __init__(self, data):
        self.bytes = Bytes(data)
        if self.bytes.range(0, 16) != b"dyld_v1   armv7\0":
            raise AuditError("expected the single-file armv7 dyld v1 cache")
        mapping_offset, mapping_count, image_offset, image_count = self.bytes.unpack("<4I", 16)
        if not 1 <= mapping_count <= 16 or not 1 <= image_count <= 4096:
            raise AuditError("invalid cache table count")
        self.bytes.range(mapping_offset, mapping_count * 32)
        self.bytes.range(image_offset, image_count * 32)
        self.mappings = []
        for index in range(mapping_count):
            address, size, offset, maximum, initial = self.bytes.unpack("<3Q2I", mapping_offset + index * 32)
            if not size or address + size > 1 << 32 or initial & ~maximum:
                raise AuditError("invalid armv7 cache mapping")
            self.bytes.range(offset, size)
            for other, length, start in self.mappings:
                if address < other + length and other < address + size:
                    raise AuditError("overlapping cache virtual mappings")
                if offset < start + length and start < offset + size:
                    raise AuditError("overlapping cache file mappings")
            self.mappings.append((address, size, offset))
        self.images = {}
        for index in range(image_count):
            address, _, _, path_offset, _ = self.bytes.unpack("<3Q2I", image_offset + index * 32)
            self.offset(address, 28)
            path = self.bytes.string(path_offset, len(data))
            if path in self.images:
                raise AuditError("duplicate image path")
            self.images[path] = address

    def offset(self, address, count):
        if address < 0 or count < 0 or address + count > 1 << 32:
            raise AuditError("invalid armv7 address range")
        for base, size, offset in self.mappings:
            if base <= address < base + size and count <= base + size - address:
                return offset + address - base
        raise AuditError(f"unmapped cache address 0x{address:08x}")

    def code(self, address, count):
        return self.bytes.range(self.offset(address, count), count)

    def image(self, path):
        if path not in self.images:
            raise AuditError(f"missing image: {path}")
        address = self.images[path]
        header = self.bytes.unpack("<7I", self.offset(address, 28))
        if header[:3] != (0xFEEDFACE, 12, 9):
            raise AuditError("expected an armv7 Mach-O image")
        count, size = header[4:6]
        if count > 4096 or size > 1 << 20:
            raise AuditError("oversized Mach-O load commands")
        cursor = self.offset(address + 28, size)
        end = cursor + size
        symbols = None
        uuid = None
        text = None
        for _ in range(count):
            if cursor + 8 > end:
                raise AuditError("truncated Mach-O load command")
            command, length = self.bytes.unpack("<2I", cursor)
            if length < 8 or length & 3 or length > end - cursor:
                raise AuditError("invalid Mach-O load command size")
            if command == 1:
                if length < 56:
                    raise AuditError("short Mach-O segment")
                name = self.bytes.range(cursor + 8, 16).split(b"\0", 1)[0]
                base, span = self.bytes.unpack("<2I", cursor + 24)
                sections, = self.bytes.unpack("<I", cursor + 48)
                if length != 56 + sections * 68:
                    raise AuditError("invalid Mach-O section count")
                if name == b"__TEXT":
                    self.offset(base, span)
                    text = (base, base + span)
            elif command == 2:
                if length != 24 or symbols is not None:
                    raise AuditError("invalid Mach-O symbol command")
                symbols = self.bytes.unpack("<4I", cursor + 8)
            elif command == 0x1B:
                if length != 24 or uuid is not None:
                    raise AuditError("invalid Mach-O uuid command")
                uuid = self.bytes.range(cursor + 8, 16).hex()
            cursor += length
        if cursor != end or symbols is None or uuid is None or text is None:
            raise AuditError("incomplete Mach-O metadata")
        sym_offset, sym_count, str_offset, str_size = symbols
        if sym_count > 1 << 20 or str_size > 64 << 20:
            raise AuditError("oversized Mach-O symbol table")
        self.bytes.range(sym_offset, sym_count * 12)
        self.bytes.range(str_offset, str_size)
        exports = {}
        for index in range(sym_count):
            string, kind, section, flags, value = self.bytes.unpack("<IBBHI", sym_offset + index * 12)
            # N_EXT | N_SECT excludes debug records, undefined imports and private locals
            if kind != 0x0F or not section or not string:
                continue
            if string >= str_size:
                raise AuditError("symbol name outside string table")
            name = self.bytes.string(str_offset + string, str_offset + str_size)
            if name in exports:
                raise AuditError("duplicate Mach-O export")
            exports[name] = Symbol(name, value, bool(flags & 8))
        return {"uuid": uuid, "text": text, "exports": exports}


def dispatch_offset(code):
    """Recognize the loads in Apple's armv7 TLS dispatch wrappers, not host ABI."""
    macro_registers = set()
    candidates = []
    function_register = None
    saw_context = False
    saw_tls = False
    cursor = 0
    while cursor < len(code):
        if cursor + 2 > len(code):
            raise AuditError("truncated Thumb instruction")
        first, = struct.unpack_from("<H", code, cursor)
        length = 4 if first >> 11 >= 0x1D else 2
        if cursor + length > len(code):
            raise AuditError("truncated Thumb-2 instruction")
        load = None
        if length == 4:
            second, = struct.unpack_from("<H", code, cursor + 2)
            # mrc p15, 0, Rt, c13, c0, 3 reads the ios thread pointer
            if first == 0xEE1D and second & 0x0FFF == 0x0F70:
                saw_tls = True
            if first & 0xFFF0 == 0xF8D0:
                load = (first & 15, second >> 12, second & 0xFFF)
        elif first & 0xF800 == 0x6800:
            load = ((first >> 3) & 7, first & 7, ((first >> 6) & 31) * 4)
        if load:
            base, target, offset = load
            if base in macro_registers and offset == 0x10:
                saw_context = True
            if base in macro_registers and offset >= 0x14:
                candidates.append(offset)
                function_register = target
            macro_registers.discard(target)
            if saw_tls and offset == 0x78:
                macro_registers.add(target)
        if length == 2 and first & 0xFF07 == 0x4700 and (first >> 3) & 15 == function_register:
            break
        cursor += length
    else:
        raise AuditError("missing indirect GL dispatch")
    if not saw_context or len(candidates) != 1 or candidates[0] & 3 or candidates[0] >= 0xE5C:
        raise AuditError("unrecognized EAGL dispatch wrapper")
    return candidates[0]


GL_ENGINE = "/System/Library/Frameworks/OpenGLES.framework/GLEngine.bundle/GLEngine"
EAGL = "/System/Library/Frameworks/OpenGLES.framework/OpenGLES"
IO_ACCEL = "/System/Library/PrivateFrameworks/IOAccelerator.framework/IOAccelerator"
REFERENCE_UUIDS = {
    GL_ENGINE: "b3fd8a93778b317fab8630340a2d741b",
    EAGL: "f2ede6b206f336de82cc38619692e762",
    IO_ACCEL: "9655464326203d258d3d0fc7e94651e2",
}


def engine_dispatch(cache, image):
    base = image["text"][0]
    start, end = base + 0x7C8A, base + 0x99CC
    registers = {9: ("front_pointer", 0), 12: ("back_pointer", 0)}
    entries = {}
    cursor = start
    zero = None
    skip = False

    def read(pointer, offset):
        if isinstance(pointer, tuple):
            kind, displacement = pointer
            if displacement + offset == 0 and kind in ("front_pointer", "back_pointer"):
                return (kind.removesuffix("_pointer"), 0)
            if kind == "back" and not (displacement + offset) & 3 and displacement + offset < 914 * 4:
                return 0
            raise AuditError("unsupported GLEngine dispatch read")
        if pointer is None or pointer + offset > 0xFFFFFFFF:
            raise AuditError("invalid GLEngine dispatch pointer")
        return struct.unpack("<I", cache.code(pointer + offset, 4))[0]

    def write(pointer, offset, target):
        if not isinstance(pointer, tuple) or pointer[0] != "front" or not isinstance(target, int):
            raise AuditError("unsupported GLEngine dispatch write")
        offset += pointer[1]
        if offset & 3 or not 0 <= offset < 914 * 4:
            raise AuditError(f"invalid GLEngine dispatch slot {offset // 4} at 0x{cursor:08x}")
        if target & 1 == 0 or not image["text"][0] <= target & ~1 < image["text"][1]:
            raise AuditError("GLEngine dispatch entry is not Thumb text")
        if offset // 4 in entries and entries[offset // 4]["address"] != f"0x{target & ~1:08x}":
            raise AuditError("conflicting GLEngine dispatch entries")
        entries[offset // 4] = {"slot": offset // 4, "address": f"0x{target & ~1:08x}",
                               "signature": cache.code(target & ~1, 32).hex()}

    # execute only the straight-line table stores, with the back table initially zero
    while cursor < end:
        first, = struct.unpack("<H", cache.code(cursor, 2))
        length = 4 if first >> 11 >= 0x1D else 2
        if cursor + length > end:
            raise AuditError("truncated GLEngine dispatch initializer")
        if skip:
            if length != 2 or first & 0xFF00 != 0x4600:
                raise AuditError("unsupported conditional GLEngine dispatch instruction")
            skip = False
        elif length == 4:
            second, = struct.unpack("<H", cache.code(cursor + 2, 2))
            if first & 0xFBF0 in (0xF240, 0xF2C0) and not second & 0x8000:
                target = (second >> 8) & 15
                value = ((first & 15) << 12) | (((first >> 10) & 1) << 11) | (((second >> 12) & 7) << 8) | (second & 255)
                if first & 0xFBF0 == 0xF2C0:
                    previous = registers.get(target)
                    if not isinstance(previous, int):
                        raise AuditError("GLEngine movt without movw")
                    value = (previous & 0xFFFF) | (value << 16)
                registers[target] = value
            elif first & 0xFFF0 == 0xF8D0:
                registers[second >> 12] = read(registers.get(first & 15), second & 0xFFF)
            elif first & 0xFFF0 == 0xF8C0:
                write(registers.get(first & 15), second & 0xFFF, registers.get(second >> 12))
            else:
                raise AuditError(f"unsupported GLEngine instruction at 0x{cursor:08x}")
        elif first & 0xF800 == 0x6800:
            registers[first & 7] = read(registers.get((first >> 3) & 7), ((first >> 6) & 31) * 4)
        elif first & 0xF800 == 0x6000:
            write(registers.get((first >> 3) & 7), ((first >> 6) & 31) * 4, registers.get(first & 7))
        elif first & 0xF800 == 0x2800:
            value = registers.get((first >> 8) & 7)
            if not isinstance(value, int):
                raise AuditError("GLEngine comparison without value")
            zero = value == (first & 255)
        elif first == 0xBF18:
            if zero is None:
                raise AuditError("GLEngine conditional move without comparison")
            skip = zero
        elif first & 0xFF00 in (0x4400, 0x4600):
            target = (first & 7) | ((first >> 4) & 8)
            source = (first >> 3) & 15
            value = cursor + 4 if source == 15 else registers.get(source)
            if first & 0xFF00 == 0x4400:
                previous = registers.get(target)
                if not isinstance(previous, int) or not isinstance(value, int) or previous + value > 0xFFFFFFFF:
                    raise AuditError("invalid GLEngine dispatch address")
                value += previous
            if value is None:
                raise AuditError("GLEngine move without value")
            registers[target] = value
        else:
            raise AuditError(f"unsupported GLEngine instruction at 0x{cursor:08x}")
        cursor += length
    if skip or len(entries) != 221 or cache.code(end, 2) != bytes.fromhex("b0bd"):
        raise AuditError("unsupported GLEngine dispatch return")
    return {"initializer": f"0x{base + 0x614C:08x}", "es2": [entries[slot] for slot in sorted(entries)]}


def audit_ios5(cache, data):
    paths = {
        GL_ENGINE: "6617f2b4ee283469a5595129889ff049",
        EAGL: "e80acc691001301e96101bb89d940033",
        "/System/Library/PrivateFrameworks/IOSurface.framework/IOSurface": "443ac3aab9283da480dd9dcda3c5c88e",
        "/System/Library/PrivateFrameworks/IOMobileFramebuffer.framework/IOMobileFramebuffer": "42dbc26828e934acabb4f3b0a35d8250",
    }
    images = {path: cache.image(path) for path in paths}
    for path, image in images.items():
        if image["uuid"] != paths[path]:
            raise AuditError(f"unsupported 9B206 image UUID: {path}")
    exports = images[EAGL]["exports"]
    for name, offset, code in [("_GLCFrontDispatch", 16, "14307047"),
                               ("_GLCBackDispatch", 16, "00f638607047"),
                               ("_GLCRestoreDispatch", 18, "40f28931")]:
        symbol = exports.get(name)
        if symbol is None or not symbol.thumb or cache.code(symbol.address + offset, len(bytes.fromhex(code))) != bytes.fromhex(code):
            raise AuditError(f"unsupported 9B206 dispatch layout: {name}")
    functions = []
    for name, symbol in sorted(exports.items()):
        if not name.startswith("_gl"):
            continue
        if not symbol.thumb or not images[EAGL]["text"][0] <= symbol.address < images[EAGL]["text"][1]:
            raise AuditError(f"9B206 GL export outside Thumb text: {name}")
        offset = dispatch_offset(cache.code(symbol.address, 128))
        slot = (offset - 0x14) // 4
        if slot >= 905:
            raise AuditError("9B206 GL wrapper exceeds its dispatch table")
        functions.append({"name": name[1:], "address": f"0x{symbol.address:08x}",
                          "signature": cache.code(symbol.address, 32).hex(), "slot": slot})
    if len(functions) != 333 or len({item["slot"] for item in functions}) != 311:
        raise AuditError("expected 333 GL exports and 311 used slots for 9B206")
    return {"format": 1, "ios": "iPad1,1 iOS 5.1.1 9B206", "cache_sha256": hashlib.sha256(data).hexdigest(),
            "images": {path: {"uuid": image["uuid"]} for path, image in images.items()},
            "macro_context": {"thread_pointer_offset": 0x78, "driver_context_offset": 0x10,
                              "front_offset": 0x14, "back_offset": 0xE38, "slot_count": 905, "used_slot_count": 311},
            "gl": sorted(functions, key=lambda item: item["slot"])}


def audit(data):
    cache = Cache(data)
    if cache.image(GL_ENGINE)["uuid"] == "6617f2b4ee283469a5595129889ff049":
        return audit_ios5(cache, data)
    images = {path: cache.image(path) for path in (GL_ENGINE, EAGL, IO_ACCEL)}
    for path, image in images.items():
        if image["uuid"] != REFERENCE_UUIDS[path]:
            raise AuditError(f"unsupported 10B500 image UUID: {path}")
    eagl = images[EAGL]
    exports = eagl["exports"]
    # these instruction sequences establish the front/back table bounds in 10B500
    contracts = {
        "_GLCFrontDispatch": (16, bytes.fromhex("14307047")),
        "_GLCBackDispatch": (16, bytes.fromhex("00f65c607047")),
        "_GLCRestoreDispatch": (18, bytes.fromhex("40f29231")),
    }
    for name, (offset, expected) in contracts.items():
        symbol = exports.get(name)
        if symbol is None or not symbol.thumb or cache.code(symbol.address + offset, len(expected)) != expected:
            raise AuditError(f"unsupported EAGL layout: {name}")

    def entry(path, symbol):
        if not symbol.thumb or not images[path]["text"][0] <= symbol.address < images[path]["text"][1]:
            raise AuditError(f"export is not a Thumb text entry: {symbol.name}")
        return {"name": symbol.name[1:], "address": f"0x{symbol.address:08x}",
                "callable_address": f"0x{symbol.address | 1:08x}",
                "signature": cache.code(symbol.address, 32).hex()}

    functions = []
    ordered = sorted((symbol.address, symbol.name) for symbol in exports.values()
                     if eagl["text"][0] <= symbol.address < eagl["text"][1])
    for index, (address, name) in enumerate(ordered):
        if not name.startswith("_gl"):
            continue
        end = ordered[index + 1][0] if index + 1 < len(ordered) else eagl["text"][1]
        if not 0 < end - address:
            raise AuditError(f"unexpected GL wrapper length: {name}")
        item = entry(EAGL, exports[name])
        offset = dispatch_offset(cache.code(address, min(end - address, 256)))
        item.update(macro_offset=offset, slot=(offset - 0x14) // 4)
        functions.append(item)
    gli = [entry(GL_ENGINE, symbol) for name, symbol in sorted(images[GL_ENGINE]["exports"].items())
           if name.startswith("_gli")]
    if len(functions) != 344 or len(gli) != 20 or len({item["slot"] for item in functions}) != 322:
        raise AuditError("expected 344 GL exports, 322 used slots and 20 gli entries for 10B500")
    io = []
    for name in ("_IOAccelDeviceCreate", "_IOAccelDeviceRelease", "_IOAccelDeviceGetConfig",
                 "_IOAccelDeviceGetConnect", "_IOAccelSharedCreate", "_IOAccelSharedRelease",
                 "_IOAccelSharedGetConnect", "_IOAccelSharedSetWaitForGPUCallback"):
        if name not in images[IO_ACCEL]["exports"]:
            raise AuditError(f"missing IOAccelerator export: {name}")
        io.append(entry(IO_ACCEL, images[IO_ACCEL]["exports"][name]))
    aliases = {}
    for item in functions:
        aliases.setdefault(item["slot"], []).append(item["name"])
    return {"format": 1, "ios": "iPod4,1 iOS 6.1.6 10B500", "cache_sha256": hashlib.sha256(data).hexdigest(),
            "images": {path: {"uuid": image["uuid"]} for path, image in images.items()},
            "macro_context": {"thread_pointer_offset": 0x78, "driver_context_offset": 0x10,
                              "front_offset": 0x14, "back_offset": 0xE5C, "slot_count": 914, "used_slot_count": 322},
            "aliases": [{"slot": slot, "names": names} for slot, names in sorted(aliases.items()) if len(names) > 1],
            "gli": gli, "io_accelerator": io, "engine_dispatch": engine_dispatch(cache, images[GL_ENGINE]),
            "gl": sorted(functions, key=lambda item: item["slot"])}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cache", type=Path)
    parser.add_argument("--output", type=Path, help="new JSON file, existing files are never replaced")
    options = parser.parse_args()
    try:
        with options.cache.open("rb") as source:
            if source.seek(0, 2) < 32:
                raise AuditError("truncated cache header")
            source.seek(0)
            with mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as data:
                report = audit(data)
        result = json.dumps(report, indent=2) + "\n"
        if options.output:
            with options.output.open("x", encoding="utf-8") as output:
                output.write(result)
        else:
            sys.stdout.write(result)
    except (OSError, AuditError) as error:
        parser.exit(1, f"ios GL audit failed: {error}\n")


if __name__ == "__main__":
    main()
