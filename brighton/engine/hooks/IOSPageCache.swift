import Foundation

/// iOS virtual memory as a native function reads and writes it: each
/// page it touches is translated once (through the CPU's own MMU and TLB,
/// with the current address space and privilege) and then reached
/// directly in host memory
///
/// Valid for one native call only, the ios can't remap anything while
/// it runs, but may between calls, so `begin()` forgets every page. A
/// page the ios would fault on (unmapped, or mapped without the access
/// asked for, like a copy-on-write page not yet written) comes back nil,
/// and the caller hands the call back to the ios own code, which takes
/// the fault properly
final class IOSPageCache {
    private static let entries = 64

    private unowned(unsafe) let cpu: ARMv7CPU
    private let readTags = UnsafeMutablePointer<UInt32>.allocate(capacity: entries)
    private let readHosts = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: entries)
    private let writeTags = UnsafeMutablePointer<UInt32>.allocate(capacity: entries)
    private let writeHosts = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: entries)

    init(cpu: ARMv7CPU) {
        self.cpu = cpu
        readHosts.initialize(repeating: nil, count: Self.entries)
        writeHosts.initialize(repeating: nil, count: Self.entries)
        begin()
    }

    deinit {
        readTags.deallocate()
        readHosts.deallocate()
        writeTags.deallocate()
        writeHosts.deallocate()
    }

    /// Forgets every translation; call at the start of each native call
    func begin() {
        // Tag 1 is never a page's (pages are 4 KB aligned)
        readTags.initialize(repeating: 1, count: Self.entries)
        writeTags.initialize(repeating: 1, count: Self.entries)
    }

    @inline(__always)
    private func page(_ address: UInt32, tags: UnsafeMutablePointer<UInt32>, hosts: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
                      access: ARMv7MMU.Access) -> UnsafeMutableRawPointer? {
        let base = address & 0xFFFF_F000
        let slot = Int((address >> 12) & UInt32(Self.entries - 1))
        if tags[slot] == base { return hosts[slot] }
        // never a page translated code came from: stores to those have to
        // go through the CPU, which throws the translations away
        guard let physical = try? cpu.translatedAddress(base, access: access), access != .write || !cpu.isCodePage(physical),
              let host = cpu.hostAddress(ofPhysicalRAM: physical) else { return nil }
        tags[slot] = base
        hosts[slot] = host
        return host
    }

    /// the aligned word at `address`, or nil if the ios couldn't read it
    @inline(__always)
    func read32(_ address: UInt32) -> UInt32? {
        guard address & 3 == 0, let host = page(address, tags: readTags, hosts: readHosts, access: .read) else { return nil }
        return UInt32(littleEndian: host.load(fromByteOffset: Int(address & 0xFFF), as: UInt32.self))
    }

    /// Stores the aligned word at `address`; false if the ios couldn't
    @inline(__always)
    func write32(_ value: UInt32, at address: UInt32) -> Bool {
        guard address & 3 == 0, let host = page(address, tags: writeTags, hosts: writeHosts, access: .write) else { return false }
        host.storeBytes(of: value.littleEndian, toByteOffset: Int(address & 0xFFF), as: UInt32.self)
        return true
    }

    /// Where the `count` bytes at `address` are in host memory, when they
    /// all lie on one page the ios could access that way
    @inline(__always)
    func span(_ address: UInt32, count: Int, access: ARMv7MMU.Access) -> UnsafeMutableRawPointer? {
        guard count >= 0, count <= 0x1000 - Int(address & 0xFFF) else { return nil }
        let host = access == .write
            ? page(address, tags: writeTags, hosts: writeHosts, access: .write)
            : page(address, tags: readTags, hosts: readHosts, access: access)
        return host.map { $0 + Int(address & 0xFFF) }
    }

    // every page must translate to adjacent host RAM before a vector kernel can span it
    func contiguousSpan(_ address: UInt32, count: Int, access: ARMv7MMU.Access) -> UnsafeMutableRawPointer? {
        guard count > 0, count <= 8 << 20, UInt64(address) + UInt64(count) <= 0x1_0000_0000 else { return nil }
        let firstCount = min(count, 0x1000 - Int(address & 0xFFF))
        guard let first = span(address, count: firstCount, access: access) else { return nil }
        var checked = firstCount
        while checked < count {
            let cursor = address + UInt32(checked)
            let length = min(count - checked, 0x1000)
            guard let next = span(cursor, count: length, access: access), next == first + checked else { return nil }
            checked += length
        }
        return first
    }

    /// Words from `address` (aligned) to the end of its page
    @inline(__always)
    static func wordsLeftOnPage(_ address: UInt32) -> Int { Int(0x1000 - (address & 0xFFF)) >> 2 }

    /// Copies `count` bytes at `address` into `destination`, false if a page is not mapped
    func copy(_ address: UInt32, count: Int, into destination: UnsafeMutableRawPointer) -> Bool {
        var copied = 0
        var cursor = address
        while copied < count {
            guard let host = cpu.hostAddress(ofVirtual: cursor & 0xFFFF_F000, for: .read) else { return false }
            let offset = Int(cursor & 0xFFF)
            let run = min(count - copied, 0x1000 - offset)
            (destination + copied).copyMemory(from: host + offset, byteCount: run)
            copied += run
            cursor &+= UInt32(run)
        }
        return true
    }

    /// Hands the `count` bytes at `address` to `body` one page run at a time, in place, false if a page is not mapped.
    /// `body` has already seen the runs before the unmapped page by then
    func forEachRun(_ address: UInt32, count: Int, _ body: (UnsafeRawBufferPointer) -> Void) -> Bool {
        var done = 0
        var cursor = address
        while done < count {
            guard let host = cpu.hostAddress(ofVirtual: cursor & 0xFFFF_F000, for: .read) else { return false }
            let offset = Int(cursor & 0xFFF)
            let run = min(count - done, 0x1000 - offset)
            body(UnsafeRawBufferPointer(start: host + offset, count: run))
            done += run
            cursor &+= UInt32(run)
        }
        return true
    }

    /// `count` bytes at `address`, if the ios could read them all
    func bytes(_ address: UInt32, count: Int, access: ARMv7MMU.Access = .read) -> [UInt8]? {
        var result: [UInt8] = []
        result.reserveCapacity(count)
        var cursor = address
        while result.count < count {
            guard let host = cpu.hostAddress(ofVirtual: cursor & 0xFFFF_F000, for: access) else { return nil }
            let offset = Int(cursor & 0xFFF)
            let run = min(count - result.count, 0x1000 - offset)
            result.append(contentsOf: UnsafeRawBufferPointer(start: host + offset, count: run))
            cursor &+= UInt32(run)
        }
        return result
    }
}
