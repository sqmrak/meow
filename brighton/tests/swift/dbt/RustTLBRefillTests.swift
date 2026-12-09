import XCTest
import BrightonRust
@testable import BrightonEngine

/// the rust table walk and TLB refill against the swift walk (`ARMv7MMU.translate`) and the swift TLB refill rules of
/// `ARMv7CPU.translatedAddress`, over random page tables, domains, permissions, address spaces and access kinds
final class RustTLBRefillTests: XCTestCase {
    private struct Random {
        var state: UInt64
        mutating func next() -> UInt32 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt32(truncatingIfNeeded: state >> 33)
        }
        mutating func below(_ limit: UInt32) -> UInt32 { next() % limit }
    }

    private static let ramBase: UInt32 = 0x4000_0000
    private static let ramLength = 8 << 20
    private static let entries = 64

    func testLayoutMatchesTheHeader() {
        var values = [UInt32](repeating: 0, count: 9)
        brighton_tlb_layout(&values, 9)
        XCTAssertEqual(values, [
            UInt32(MemoryLayout<brighton_tlb>.size), UInt32(MemoryLayout<brighton_tlb>.offset(of: \.ttbr0)!),
            UInt32(MemoryLayout<brighton_tlb>.offset(of: \.entries)!), UInt32(MemoryLayout<brighton_tlb>.offset(of: \.ram)!),
            UInt32(MemoryLayout<brighton_tlb>.offset(of: \.code_pages)!), UInt32(MemoryLayout<brighton_tlb>.offset(of: \.tags)!),
            UInt32(MemoryLayout<brighton_tlb>.offset(of: \.pages)!), UInt32(MemoryLayout<brighton_tlb>.offset(of: \.hosts)!),
            UInt32(MemoryLayout<brighton_tlb>.offset(of: \.refilled)!)])
    }

    /// random first and second level tables inside ram: every descriptor kind, domains 0 to 15, every AP and XN combination,
    /// targets inside ram and outside it
    private func fillTables(_ memory: FlatPhysicalMemory, random: inout Random) throws -> (ttbr0: UInt32, ttbr1: UInt32) {
        let ttbr0 = Self.ramBase + 0x4000, ttbr1 = Self.ramBase + 0x8000, secondLevel = Self.ramBase + 0x10000
        var nextSecond = secondLevel
        func target(_ random: inout Random, alignment: UInt32) -> UInt32 {
            let inside = random.below(5) != 0
            let physical = inside ? Self.ramBase + random.below(UInt32(Self.ramLength)) : random.next()
            return physical & ~(alignment - 1)
        }
        for table in [ttbr0, ttbr1] {
            for index in 0..<UInt32(4096) {
                var descriptor: UInt32 = 0
                switch random.below(8) {
                case 0, 1:
                    descriptor = 0
                case 2, 3, 4:
                    // a section, sometimes a supersection
                    descriptor = target(&random, alignment: 0x10_0000) | 0b10 | random.below(16) << 5 | (random.below(4) << 10) | (random.below(2) << 15) | (random.below(2) << 4)
                    if random.below(6) == 0 { descriptor = (descriptor & ~0xFF_FFFF) | (1 << 18) }
                case 5, 6:
                    // a page table with its 256 second level entries
                    guard nextSecond + 0x400 <= Self.ramBase + UInt32(Self.ramLength) else { descriptor = 0; break }
                    descriptor = nextSecond | 0b01 | random.below(16) << 5
                    for second in 0..<UInt32(256) {
                        var entry: UInt32 = 0
                        switch random.below(5) {
                        case 0: entry = 0
                        case 1: entry = target(&random, alignment: 0x1_0000) | 0b01 | (random.below(4) << 4) | (random.below(2) << 9) | (random.below(2) << 15)
                        default: entry = target(&random, alignment: 0x1000) | 0b10 | (random.below(4) << 4) | (random.below(2) << 9) | random.below(2)
                        }
                        try memory.writeWord32(entry, at: nextSecond + second * 4)
                    }
                    nextSecond += 0x400
                default:
                    descriptor = 0b11
                }
                try memory.writeWord32(descriptor, at: table + index * 4)
            }
        }
        return (ttbr0, ttbr1)
    }

    func testRustWalkAndRefillAgreeWithTheSwiftWalk() throws {
        let memory = FlatPhysicalMemory(length: Self.ramLength, baseAddress: Self.ramBase)
        let region = try XCTUnwrap(memory.fastPathRegion(for: Self.ramBase))
        var random = Random(state: 0x5EED)
        let entries = Self.entries
        let tags = (0..<3).map { _ in UnsafeMutablePointer<UInt32>.allocate(capacity: entries) }
        let pages = (0..<3).map { _ in UnsafeMutablePointer<UInt32>.allocate(capacity: entries) }
        let hosts = (0..<3).map { _ in UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: entries) }
        let bitmapWords = (Self.ramLength >> 12) / 64
        let bitmap = UnsafeMutablePointer<UInt64>.allocate(capacity: bitmapWords)
        defer {
            tags.forEach { $0.deallocate() }
            pages.forEach { $0.deallocate() }
            hosts.forEach { $0.deallocate() }
            bitmap.deallocate()
        }
        var compared = 0, successes = 0, refusedByRamOrCode = 0
        for round in 0..<12 {
            let (ttbr0, ttbr1) = try fillTables(memory, random: &random)
            for index in 0..<bitmapWords { bitmap[index] = random.next() & random.next() == 0 ? UInt64(random.next()) << 32 | UInt64(random.next()) : 0 }
            let dacr = random.next() & (round % 3 == 0 ? 0x5555_5555 : 0xFFFF_FFFF)
            for _ in 0..<20_000 {
                let ttbcr = random.below(8)
                let privileged = random.below(2) == 1
                let asidMix = random.next() >> 20
                let asidTag = (ttbcr & 7) << 9 | (random.below(256)) << 1 | 1
                let kind = Int(random.below(3))
                // addresses mostly where the tables point, so walks reach second level entries
                let address = random.below(3) == 0 ? random.next() : (random.below(4096) << 20 | random.next() & 0xF_FFFF)
                var sentinelTags = [UInt32](), sentinelPages = [UInt32](), sentinelHosts = [UnsafeMutableRawPointer?]()
                for bank in 0..<3 {
                    for slot in 0..<entries {
                        tags[bank][slot] = 0xDEAD_0001 &+ UInt32(bank * 1000 + slot)
                        pages[bank][slot] = 0xBEEF_0000 &+ UInt32(bank * 1000 + slot)
                        hosts[bank][slot] = UnsafeMutableRawPointer(bitPattern: 0x1000 + bank * 100 + slot)
                    }
                }
                sentinelTags = tags.flatMap { Array(UnsafeBufferPointer(start: $0, count: entries)) }
                sentinelPages = pages.flatMap { Array(UnsafeBufferPointer(start: $0, count: entries)) }
                sentinelHosts = hosts.flatMap { Array(UnsafeBufferPointer(start: $0, count: entries)) }

                var tlb = brighton_tlb()
                tlb.ttbr0 = ttbr0; tlb.ttbr1 = ttbr1; tlb.ttbcr = ttbcr; tlb.dacr = dacr
                tlb.asid_mix = asidMix; tlb.asid_tag = asidTag; tlb.entries = UInt32(entries); tlb.privileged = privileged ? 1 : 0
                tlb.ram_base = Self.ramBase; tlb.ram_length = UInt32(Self.ramLength)
                tlb.ram = region.pointer.assumingMemoryBound(to: UInt8.self)
                tlb.code_pages = UnsafePointer(bitmap)
                tlb.tags = (tags[0], tags[1], tags[2])
                tlb.pages = (pages[0], pages[1], pages[2])
                tlb.hosts = (UnsafeMutablePointer(OpaquePointer(hosts[0])), UnsafeMutablePointer(OpaquePointer(hosts[1])), UnsafeMutablePointer(OpaquePointer(hosts[2])))

                let access: ARMv7MMU.Access = kind == 0 ? .read : kind == 1 ? .write : .execute
                let expected = try? ARMv7MMU.translate(virtualAddress: address, access: access, ttbcr: ttbcr, ttbr0: ttbr0, ttbr1: ttbr1,
                                                       dacr: dacr, memory: memory, privileged: privileged)
                let result = brighton_tlb_refill(&tlb, address, UInt32(kind))
                compared += 1
                let slot = Int(((address >> 12) ^ asidMix) & UInt32(entries - 1))
                guard let physical = expected else {
                    XCTAssertEqual(result, 0, "a walk that faults must not refill, address \(String(address, radix: 16)) kind \(kind)")
                    for bank in 0..<3 {
                        for slot in 0..<entries {
                            XCTAssertEqual(tags[bank][slot], sentinelTags[bank * entries + slot])
                        }
                    }
                    continue
                }
                successes += 1
                let page = physical & 0xFFFF_F000
                let inRAM = page &- Self.ramBase <= UInt32(Self.ramLength) - 0x1000
                let pageIndex = Int((physical &- Self.ramBase) >> 12)
                let isCode = inRAM && bitmap[pageIndex >> 6] & (1 << UInt64(pageIndex & 63)) != 0
                let usable = inRAM && !(kind == 1 && isCode)
                XCTAssertEqual(result, (kind == 2 || usable) ? 1 : 0, "usability, kind \(kind) physical \(String(physical, radix: 16))")
                if !(kind == 2 || usable) { refusedByRamOrCode += 1 }
                XCTAssertEqual(tags[kind][slot], (address & 0xFFFF_F000) | asidTag)
                XCTAssertEqual(pages[kind][slot], page)
                let expectedHost: UnsafeMutableRawPointer? = usable ? region.pointer + Int(page &- Self.ramBase) : nil
                XCTAssertEqual(hosts[kind][slot], expectedHost)
                // nothing else changed
                for bank in 0..<3 {
                    for other in 0..<entries where !(bank == kind && other == slot) {
                        XCTAssertEqual(tags[bank][other], sentinelTags[bank * entries + other])
                        XCTAssertEqual(pages[bank][other], sentinelPages[bank * entries + other])
                        XCTAssertEqual(hosts[bank][other], sentinelHosts[bank * entries + other])
                    }
                }
            }
        }
        // the random tables exercise both outcomes
        XCTAssertEqual(compared, 12 * 20_000)
        XCTAssertGreaterThan(successes, 10_000)
        XCTAssertGreaterThan(refusedByRamOrCode, 100)
    }

    func testUnusableBlockIsRefused() {
        var tlb = brighton_tlb()
        XCTAssertEqual(brighton_tlb_refill(&tlb, 0x1000, 3), 0, "an access kind that does not exist")
        XCTAssertEqual(brighton_tlb_refill(&tlb, 0x1000, 0), 0, "no entries")
        tlb.entries = 48
        XCTAssertEqual(brighton_tlb_refill(&tlb, 0x1000, 0), 0, "entries that are not a power of two")
        tlb.entries = 64
        XCTAssertEqual(brighton_tlb_refill(&tlb, 0x1000, 0), 0, "no ram to read tables from")
    }
}
