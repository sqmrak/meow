import importlib.util
import json
import os
import re
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("brighton_ios_gl_audit", ROOT / "scripts/audit_ios_gl.py")
AUDIT = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = AUDIT
SPEC.loader.exec_module(AUDIT)


# 10B500 glBindTexture and glGetSyncivAPPLE, including the hidden context load
BIND_TEXTURE = bytes.fromhex(
    "0a4601461dee700f20f00300836f002b08bf704718699b6a184700bf")
GET_SYNC = bytes.fromhex(
    "90b501af82b091460a4601461dee700f20f00300846f44b12069"
    "d7f808e0d4f8504e8de808404b46a04702b090bd")


def small_cache():
    data = bytearray(4096)
    data[:16] = b"dyld_v1   armv7\0"
    struct.pack_into("<4I", data, 16, 0x58, 1, 0x78, 1)
    struct.pack_into("<3Q2I", data, 0x58, 0x30000000, len(data), 0, 5, 5)
    struct.pack_into("<3Q2I", data, 0x78, 0x30000200, 0, 0, 0xA0, 0)
    data[0xA0:0xA8] = b"/image\0\0"
    struct.pack_into("<7I", data, 0x200, 0xFEEDFACE, 12, 9, 6, 3, 104, 0)
    struct.pack_into("<2I16s8I", data, 0x21C, 1, 56, b"__TEXT", 0x30000200, 0x200,
                     0, 0x200, 5, 5, 0, 0)
    struct.pack_into("<6I", data, 0x254, 2, 24, 0x800, 1, 0x900, 16)
    struct.pack_into("<2I16s", data, 0x26C, 0x1B, 24, b"0123456789abcdef")
    struct.pack_into("<IBBHI", data, 0x800, 1, 0x0F, 1, 8, 0x30000300)
    data[0x900:0x908] = b"\0_test\0\0"
    data[0x300:0x302] = b"\x70\x47"
    return data


def engine_fixture():
    base = 0x30000000
    start = base + 0x7C8A
    pointer = base + 0x20000
    target = base + 0x10000
    body = bytearray()
    slots = [1, 5, 7, 10, 12, 15] + list(range(32, 247))
    for slot in slots:
        relative = pointer - (start + len(body) + 20)
        def move(kind, value):
            return struct.pack("<2H", kind | ((value >> 12) & 15) | (((value >> 11) & 1) << 10),
                               (((value >> 8) & 7) << 12) | 0x200 | (value & 255))
        body += bytes.fromhex("dcf80000")
        body += move(0xF240, relative & 0xFFFF) + move(0xF2C0, relative >> 16)
        body += bytes.fromhex("d9f800107a44")
        if slot < 32:
            body += struct.pack("<H", 0x6803 | (slot << 6))
        else:
            body += struct.pack("<2H", 0xF8D0, 0x3000 | slot * 4)
        body += bytes.fromhex("1268002b18bf0146")
        if slot < 32:
            body += struct.pack("<H", 0x600A | (slot << 6))
        else:
            body += struct.pack("<2H", 0xF8C1, 0x2000 | slot * 4)
    assert len(body) == 0x99CC - 0x7C8A
    ranges = {start: body, base + 0x99CC: bytes.fromhex("b0bd"),
              pointer: struct.pack("<I", target | 1), target: bytes.fromhex("7047") * 16}

    class Fixture:
        def code(self, address, count):
            for base, data in ranges.items():
                if base <= address and address + count <= base + len(data):
                    return bytes(data[address - base:address - base + count])
            raise AUDIT.AuditError("unmapped fixture address")

    return Fixture(), {"text": (base, base + 0x100000)}, ranges


class IOSGLAuditTests(unittest.TestCase):
    def test_engine_dispatch_addresses_and_signatures(self):
        cache, image, _ = engine_fixture()
        report = AUDIT.engine_dispatch(cache, image)
        self.assertEqual(report["initializer"], "0x3000614c")
        self.assertEqual(len(report["es2"]), 221)
        self.assertEqual(report["es2"][0], {"slot": 1, "address": "0x30010000", "signature": "7047" * 16})
        self.assertEqual(report["es2"][-1]["slot"], 246)

    def test_engine_dispatch_rejects_unknown_code_and_invalid_targets(self):
        for offset, replacement in [(0, b"\x00\xBF"), (4, b"\x00\xBF"), (14, b"\x00\xBF"),
                                    (16, b"\x00\xBF"), (26, b"\x00\xBF"), (28, b"\x00\xBF")]:
            cache, image, ranges = engine_fixture()
            ranges[0x30007C8A][offset:offset + 2] = replacement
            with self.subTest(offset=offset), self.assertRaises(AUDIT.AuditError):
                AUDIT.engine_dispatch(cache, image)
        for target in [0, 0x30010000, 0x2FFFFFFF, 0x30100001]:
            cache, image, ranges = engine_fixture()
            ranges[0x30020000] = struct.pack("<I", target)
            with self.subTest(target=target), self.assertRaises(AUDIT.AuditError):
                AUDIT.engine_dispatch(cache, image)

    def test_cache_virtual_translation_and_thumb_export(self):
        cache = AUDIT.Cache(small_cache())
        self.assertEqual(cache.offset(0x30000300, 2), 0x300)
        self.assertEqual(cache.code(0x30000300, 2), b"\x70\x47")
        image = cache.image("/image")
        self.assertEqual(image["uuid"], b"0123456789abcdef".hex())
        self.assertEqual(image["exports"]["_test"], AUDIT.Symbol("_test", 0x30000300, True))
        for address, count in [(0x2FFFFFFF, 1), (0x30001000, 1), (0x30000FFF, 2), (0xFFFFFFFF, 2)]:
            with self.subTest(address=address, count=count), self.assertRaises(AUDIT.AuditError):
                cache.offset(address, count)

    def test_ios_wrapper_slots_include_hidden_context(self):
        self.assertEqual(AUDIT.dispatch_offset(BIND_TEXTURE), 0x28)
        self.assertEqual(AUDIT.dispatch_offset(GET_SYNC), 0xE50)
        # bytes from the next private routine must not change a wrapper's slot
        self.assertEqual(AUDIT.dispatch_offset(GET_SYNC + BIND_TEXTURE), 0xE50)
        for invalid in [b"", BIND_TEXTURE[:19], BIND_TEXTURE[:-4],
                        BIND_TEXTURE.replace(b"\x18\x69", b"\x00\xBF"),
                        BIND_TEXTURE.replace(b"\x1D\xEE\x70\x0F", b"\x00\xBF\x00\xBF"),
                        BIND_TEXTURE.replace(b"\x9B\x6A", b"\xD3\xF8\x5C\x3E")]:
            with self.subTest(invalid=invalid.hex()), self.assertRaises(AUDIT.AuditError):
                AUDIT.dispatch_offset(invalid)

    def test_rejects_malformed_cache_tables(self):
        for offset, fmt, values in [
            (16, "<2I", (0x58, 0)), (16, "<2I", (0x58, 17)),
            (24, "<2I", (0x78, 4097)), (16, "<2I", (0xFFFFFFFF, 1)),
            (0x58, "<Q", (0x100000000,)), (0x60, "<Q", (0,)),
            (0x60, "<Q", (4097,)), (0x70, "<2I", (1, 5)),
            (0x78, "<Q", (0x40000000,)), (0x90, "<I", (0xFFFFFFFF,)),
        ]:
            data = small_cache()
            struct.pack_into(fmt, data, offset, *values)
            with self.subTest(offset=offset, values=values), self.assertRaises(AUDIT.AuditError):
                AUDIT.Cache(data)
        with self.assertRaises(AUDIT.AuditError):
            AUDIT.Cache(small_cache()[:32])
        data = small_cache()
        data[10:15] = b"arm64"
        with self.assertRaises(AUDIT.AuditError):
            AUDIT.Cache(data)

    def test_rejects_malformed_macho_symbols_and_commands(self):
        for offset, fmt, values in [
            (0x200, "<I", (0xFEEDFACF,)), (0x214, "<I", (1 << 21,)),
            (0x210, "<I", (4097,)), (0x220, "<I", (0,)),
            (0x220, "<I", (60,)), (0x220, "<I", (108,)),
            (0x25C, "<I", (4090,)), (0x260, "<I", (1 << 21,)),
            (0x800, "<I", (16,)),
        ]:
            data = small_cache()
            struct.pack_into(fmt, data, offset, *values)
            cache = AUDIT.Cache(data)
            with self.subTest(offset=offset, values=values), self.assertRaises(AUDIT.AuditError):
                cache.image("/image")
        data = small_cache()
        data[0x900:0x910] = b"x" * 16
        with self.assertRaises(AUDIT.AuditError):
            AUDIT.Cache(data).image("/image")

    def test_failed_cli_does_not_create_or_replace_report(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "cache"
            output = Path(directory) / "report.json"
            source.write_bytes(small_cache())
            for existing in [False, True]:
                if existing:
                    output.write_text("keep this report")
                result = subprocess.run([sys.executable, "-B", str(ROOT / "scripts/audit_ios_gl.py"),
                                         str(source), "--output", str(output)], capture_output=True, text=True)
                self.assertEqual(result.returncode, 1)
                self.assertIn("missing image", result.stderr)
                self.assertNotIn("Traceback", result.stderr)
                if existing:
                    self.assertEqual(output.read_text(), "keep this report")
                else:
                    self.assertFalse(output.exists())

    @unittest.skipUnless(os.environ.get("BRIGHTON_GL_IOS5_CACHE"), "set BRIGHTON_GL_IOS5_CACHE to a read-only 9B206 cache")
    def test_ios5_dispatch_matches_the_common_host_slots(self):
        import mmap
        with open(os.environ["BRIGHTON_GL_IOS5_CACHE"], "rb") as source, mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as data:
            report = AUDIT.audit(data)
        self.assertEqual(report["macro_context"]["slot_count"], 905)
        names = (ROOT / "app/native/brighton_ios_gl_names.inc").read_text()
        canonical = {int(slot): name for slot, name in re.findall(r'\[(\d+)\] = "(gl\w+)"', names)}
        if os.environ.get("BRIGHTON_GL_CACHE"):
            with open(os.environ["BRIGHTON_GL_CACHE"], "rb") as source, mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as data:
                ios6 = {entry["name"]: entry["slot"] for entry in AUDIT.audit(data)["gl"]}
            for entry in report["gl"]:
                self.assertEqual(entry["slot"], ios6[entry["name"]], entry["name"])
        by_name = {entry["name"]: entry["slot"] for entry in report["gl"]}
        for slot, name in canonical.items():
            if name in by_name:
                self.assertEqual(by_name[name], slot, name)
        self.assertEqual(by_name["glDrawElements"], 67)
        self.assertEqual(by_name["glShaderSource"], 595)
        self.assertEqual(by_name["glDeleteProgram"], by_name["glDeleteShader"])

    @unittest.skipUnless(os.environ.get("BRIGHTON_GL_CACHE"), "set BRIGHTON_GL_CACHE to a read-only 10B500 cache")
    def test_real_cache_dispatch_contract(self):
        path = Path(os.environ["BRIGHTON_GL_CACHE"])
        import mmap
        with path.open("rb") as source, mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as data:
            report = AUDIT.audit(data)
        self.assertEqual(len(report["gli"]), 20)
        self.assertEqual(len(report["gl"]), 344)
        self.assertEqual(len({entry["slot"] for entry in report["gl"]}), 322)
        self.assertEqual(report["macro_context"]["slot_count"], 914)
        self.assertEqual(len(report["engine_dispatch"]["es2"]), 221)
        by_name = {entry["name"]: entry for entry in report["gl"]}
        self.assertEqual(by_name["glDrawElements"]["slot"], 67)
        self.assertEqual(by_name["glShaderSource"]["slot"], 595)
        self.assertEqual(by_name["glDeleteShader"]["slot"], by_name["glDeleteProgram"]["slot"])
        self.assertEqual(by_name["glGenFramebuffers"]["slot"], by_name["glGenFramebuffersOES"]["slot"])
        scalar = (ROOT / "app/native/brighton_ios_gl_scalar.inc").read_text()
        entries = re.findall(r"case (\d+): /\* (gl\w+) \*/", scalar)
        self.assertEqual(len(entries), 80)
        self.assertEqual(len({slot for slot, _ in entries}), len(entries))
        for slot, name in entries:
            with self.subTest(name=name):
                self.assertEqual(int(slot), by_name[name]["slot"])
        transfer = (ROOT / "app/native/brighton_ios_gl_transfer.c").read_text()
        bindings = {}
        for slot, name in re.findall(r"case (\d+):\s*(gl\w+)\(", transfer):
            # later generation cases delete objects when a ios write fails
            bindings.setdefault(int(slot), name)
        for slot, name in bindings.items():
            with self.subTest(pointer_name=name):
                exported = name if name in by_name else name + "EXT"
                self.assertEqual(slot, by_name[exported]["slot"])
        self.assertEqual(json.loads(json.dumps(report)), report)


if __name__ == "__main__":
    unittest.main()
