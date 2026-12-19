import Foundation

// apps built for ios 7 and 8 bind a few libSystem functions that 10B500 lacks, and dyld 212 halts the process
// on the first lazy call ("Symbol not found: ___sincosf_stret"). libdyld's stub entry hands the image and the
// offset of the call in its lazy binding stream to dyld's fastBindLazySymbol. This hook reads the symbol name
// from that stream, and for a name in the table below it jumps to a native function that returns the
// address of the host's version instead of to dyld
final class BrightonIOSSymbols {
    /// the `bx r2` that ends libdyld's `_dyld_fast_stub_entry`, r0 is the image's cache slot (its `__dyld_private`), r1 the
    /// offset in the lazy binding stream and r2 dyld's `fastBindLazySymbol`
    static let stubEntryAddress: UInt32 = 0x391E_0A86
    static let stubEntrySignature: [UInt8] = [0xBD, 0xE8, 0xF0, 0x40, 0x10, 0x47]
    /// Synthetic addresses adjacent to the native call return.
    static let functionBase: UInt32 = BrightonIOSCall.callbackRegion + 0x2100
    /// the native functions that stand in for `fastBindLazySymbol` and answer with the address of a function above
    static let resolverBase: UInt32 = BrightonIOSCall.callbackRegion + 0x2180
    private static let streamLimit = 160
    private static let headerPages = 4096

    private struct Function {
        let name: String
        /// bytes the function writes through r0, a page the ios has not written yet is mapped for it first
        let output: UInt32
        let body: (ARMv7CPU, IOSPageCache) -> Bool
    }

    // the `stret` calls return their struct through r0, the angle follows in r1 (a float) or in r1 and r2 (a double:
    // ios does not align a 64 bit argument to an even register). The result goes through the cpu's own store path,
    // which splits at page ends and tells translated code about a store into its page
    private static let functions: [Function] = [
        Function(name: "___sincosf_stret", output: 8) { cpu, _ in
            let angle = Float(bitPattern: cpu.registers[1])
            return store(cpu, [sinf(angle).bitPattern, cosf(angle).bitPattern], at: cpu.registers[0])
        },
        Function(name: "___sincos_stret", output: 16) { cpu, _ in
            let angle = Double(bitPattern: UInt64(cpu.registers[1]) | UInt64(cpu.registers[2]) << 32)
            let sine = sin(angle).bitPattern, cosine = cos(angle).bitPattern
            return store(cpu, [UInt32(truncatingIfNeeded: sine), UInt32(sine >> 32), UInt32(truncatingIfNeeded: cosine), UInt32(cosine >> 32)], at: cpu.registers[0])
        },
        Function(name: "___exp10f", output: 0) { cpu, _ in
            cpu.registers[0] = Float(pow(10.0, Double(Float(bitPattern: cpu.registers[0])))).bitPattern
            return true
        },
        // metal does not exist on ios 6, a caller that reaches this has no texture to use
        Function(name: "_CVMetalTextureGetTexture", output: 0) { cpu, _ in
            cpu.registers[0] = 0
            return true
        },
    ]

    private static func store(_ cpu: ARMv7CPU, _ words: [UInt32], at address: UInt32) -> Bool {
        for (index, word) in words.enumerated() {
            do { try cpu.writeData(word, address &+ UInt32(index * 4), width: 4) }
            catch { return false }
        }
        return true
    }

    private let cpu: ARMv7CPU
    private let memory: IOSPageCache
    private let report: (String) -> Void
    private let iosCall: BrightonIOSCall
    private let memset: UInt32
    private var reported = false
    private var provided = 0
    private var misses = 0
    /// address space and data page of an image's cache slot to its mach header
    private var headers: [UInt64: UInt32] = [:]

    private init(cpu: ARMv7CPU, iosCall: BrightonIOSCall, memset: UInt32, report: @escaping (String) -> Void) {
        self.cpu = cpu
        self.iosCall = iosCall
        self.memset = memset
        memory = IOSPageCache(cpu: cpu)
        self.report = report
    }

    /// `iosCall` must be the one the other hooks use, it owns the ios return address
    static func install(on cpu: ARMv7CPU, slide: UInt32, iosCall: BrightonIOSCall, report: @escaping (String) -> Void) {
        let symbols = BrightonIOSSymbols(cpu: cpu, iosCall: iosCall,
                                           memset: BrightonIOSGL.Routines.sharedCache(slide: slide).memset, report: report)
        for (index, function) in functions.enumerated() {
            cpu.nativeFunctions[functionBase + UInt32(index) * 4] = { [symbols] cpu in symbols.run(function, on: cpu) }
            // fastBindLazySymbol returns the address to jump to in r0, to the stub binder that called it
            cpu.nativeFunctions[resolverBase + UInt32(index) * 4] = { cpu in
                cpu.registers[0] = functionBase + UInt32(index) * 4
                return true
            }
        }
        let address = stubEntryAddress &+ slide
        var verified = false
        // the table owns the hook, it has no other owner
        cpu.nativeFunctions[address] = { cpu in
            guard cpu.cpsr.thumbState else { return false }
            symbols.memory.begin()
            if !verified {
                let start = address &- UInt32(stubEntrySignature.count - 2)
                // a page that is not resident yet is checked on a later call
                guard let found = symbols.memory.bytes(start, count: stubEntrySignature.count, access: .execute) else { return false }
                guard found == stubEntrySignature else {
                    cpu.nativeFunctions[address] = nil
                    report(String(format: "ios symbol hook rejected at %08x: code differs from 10B500", address))
                    return false
                }
                verified = true
            }
            if let index = symbols.missing(cache: cpu.registers[0], offset: cpu.registers[1]) {
                symbols.note(index)
                cpu.registers[2] = resolverBase + UInt32(index) * 4
            }
            return false
        }
    }

    /// the table entry the lazy binding stream names at `offset` of the image that owns `cache` (its
    /// `__dyld_private` slot, in its data), nil when it names another symbol or cannot be read
    private func missing(cache: UInt32, offset: UInt32) -> Int? {
        func miss(_ why: String) -> Int? {
            if misses < 12 { misses += 1; report(String(format: "ios symbols: trace no stream, %@ (cache %08x offset %u)", why, cache, offset)) }
            return nil
        }
        guard let header = header(owning: cache) else { return miss("no image header") }
        guard let address = lazyStream(header: header, offset: offset) else { return miss(String(format: "no lazy binding info in %08x", header)) }
        guard let stream = memory.bytes(address.start, count: min(Self.streamLimit, address.length)) else {
            return miss(String(format: "stream unreadable at %08x", address.start))
        }
        // opcodes of one bind: dylib ordinal, symbol (flags then the name), segment and offset, then the bind
        var at = 0
        while at < stream.count {
            let opcode = stream[at] & 0xF0
            at += 1
            switch opcode {
            case 0x40:
                guard let end = stream[at...].firstIndex(of: 0) else { return nil }
                let name = String(decoding: stream[at..<end], as: UTF8.self)
                return Self.functions.firstIndex { $0.name == name }
            case 0x20, 0x60, 0x70, 0x80:
                while at < stream.count, stream[at] & 0x80 != 0 { at += 1 }
                at += 1
            case 0x00, 0x90:
                return nil
            default:
                break
            }
        }
        return nil
    }

    /// the mach header below `address`, within sixteen megabytes: the owning image of a pointer into its data.
    /// A page that is not mapped cannot hold it, the header page was read by dyld
    private func header(owning address: UInt32) -> UInt32? {
        let key = UInt64(cpu.cp15.contextID & 0xFF) << 32 | UInt64(address & 0xFFFF_F000)
        if let known = headers[key], memory.read32(known) == 0xFEED_FACE { return known }
        var page = address & 0xFFFF_F000
        for _ in 0..<Self.headerPages {
            if let magic = memory.read32(page), magic == 0xFEED_FACE, let count = memory.read32(page &+ 16), count > 0, count < 256,
               let size = memory.read32(page &+ 20), size < 0x10000, memory.read32(page &+ 12).map({ $0 == 2 || $0 == 6 }) == true {
                headers[key] = page
                return page
            }
            guard page >= 0x1000 else { return nil }
            page -= 0x1000
        }
        return nil
    }

    /// Where the lazy binding stream of the image at `header` is, and how much of it lies from `offset` on
    private func lazyStream(header: UInt32, offset: UInt32) -> (start: UInt32, length: Int)? {
        guard let commands = memory.read32(header &+ 16), commands < 256 else { return nil }
        var at = header &+ 28
        var textAddress: UInt32?, linkEdit: (address: UInt32, offset: UInt32)?, lazy: (offset: UInt32, size: UInt32)?
        for _ in 0..<commands {
            guard let command = memory.read32(at), let size = memory.read32(at &+ 4), size >= 8, size < 0x10000 else { return nil }
            if command == 1, let name = memory.bytes(at &+ 8, count: 16), let address = memory.read32(at &+ 24), let fileOffset = memory.read32(at &+ 32) {
                let segment = String(decoding: name.prefix { $0 != 0 }, as: UTF8.self)
                if segment == "__TEXT" { textAddress = address }
                if segment == "__LINKEDIT" { linkEdit = (address, fileOffset) }
            } else if command == 0x22 || command == 0x8000_0022, let start = memory.read32(at &+ 32), let length = memory.read32(at &+ 36) {
                lazy = (start, length)
            }
            at &+= size
        }
        guard let textAddress, let linkEdit, let lazy, offset < lazy.size else { return nil }
        // the slide is where the header sits against where it was linked, the link edit data follows by file offset
        let slide = header &- textAddress
        let start = slide &+ linkEdit.address &+ (lazy.offset &- linkEdit.offset) &+ offset
        return (start, Int(lazy.size - offset))
    }

    private func note(_ index: Int) {
        if provided < 16 {
            provided += 1
            report("ios symbols: \(Self.functions[index].name) is provided by the host")
        }
    }

    /// a result page that is mapped but not yet writable is made writable by the ios own memset, the
    /// native function cannot take that fault. The call returns to the app either way, a missing result
    /// is reported once and leaves the caller with whatever was in its buffer
    private func run(_ function: Function, on cpu: ARMv7CPU, touched: Bool = false) -> Bool {
        memory.begin()
        if function.body(cpu, memory) { return true }
        guard !touched, function.output != 0 else {
            if !reported {
                reported = true
                let page = cpu.registers[0] & 0xFFFF_F000
                let physical = try? cpu.translatedAddress(page, access: .write)
                report(String(format: "ios symbols: %@ could not write its result at %08x (translated %@, code page %d, touched %d)",
                              function.name, cpu.registers[0], physical.map { String(format: "%08x", $0) } ?? "no",
                              physical.map { cpu.isCodePage($0) ? 1 : 0 } ?? -1, touched ? 1 : 0))
            }
            return true
        }
        return iosCall.call(memset, arguments: [cpu.registers[0], 0, function.output], on: cpu) { [unowned self] cpu, _ in
            self.run(function, on: cpu, touched: true)
        }
    }
}
