import Foundation

// the device tree supplies peripheral windows and their uncached aliases
// plain storage regions do not model register side effects or interrupts
final class SegmentedMemoryBus: MemoryBus {
    private var regions: [MemoryBus] {
        didSet { rebuildSegments() }
    }

    /// every address range some region declares, flattened into
    /// non-overlapping segments each owned by the highest-priority
    /// (earliest added) region covering it, sorted for binary search
    private var segmentStarts: [UInt64] = []
    private var segmentEnds: [UInt64] = []
    private var segmentRegions: [Int] = []
    private var hasUndeclaredRegions = false

    private func rebuildSegments() {
        hasUndeclaredRegions = regions.contains { $0.window == nil }
        var boundaries = Set<UInt64>()
        for region in regions {
            guard let window = region.window else { continue }
            boundaries.insert(UInt64(window.first))
            boundaries.insert(UInt64(window.first) + window.count)
        }
        let sorted = boundaries.sorted()
        var starts: [UInt64] = [], ends: [UInt64] = [], owners: [Int] = []
        for (low, high) in zip(sorted, sorted.dropFirst()) {
            guard let owner = regions.firstIndex(where: { region in
                guard let window = region.window else { return false }
                return UInt64(window.first) <= low && high <= UInt64(window.first) + window.count
            }) else { continue }
            if let last = owners.last, last == owner, ends.last == low {
                ends[ends.count - 1] = high
            } else {
                starts.append(low); ends.append(high); owners.append(owner)
            }
        }
        segmentStarts = starts
        segmentEnds = ends
        segmentRegions = owners
    }

    // a shared last-region cache races between display and CPU accesses
    @inline(__always)
    private func region(containing address: UInt32) -> MemoryBus? {
        let a = UInt64(address)
        var low = 0, high = segmentStarts.count - 1
        while low <= high {
            let mid = (low + high) / 2
            if a < segmentStarts[mid] { high = mid - 1 }
            else if a >= segmentEnds[mid] { low = mid + 1 }
            else { return regions[segmentRegions[mid]] }
        }
        return nil
    }

    init(regions: [MemoryBus]) {
        precondition(!regions.isEmpty, "SegmentedMemoryBus needs at least one region")
        self.regions = regions
        rebuildSegments()
    }

    /// appends a region discovered after construction, e.g. the real
    /// peripheral map read out of a specific firmware's device tree,
    /// which isn't known yet when the CPU/memory bus is first stood
    /// up (see `EmulatorCore.attemptBoot`)
    func addRegion(_ region: MemoryBus) {
        regions.append(region)
    }

    var length: Int { regions.reduce(0) { $0 + $1.length } }

    func readByte(at address: UInt32) throws -> UInt8 {
        try dispatch(address) { try $0.readByte(at: address) }
    }

    func readWord16(at address: UInt32) throws -> UInt16 {
        try dispatch(address) { try $0.readWord16(at: address) }
    }

    func readWord32(at address: UInt32) throws -> UInt32 {
        try dispatch(address) { try $0.readWord32(at: address) }
    }

    func writeByte(_ value: UInt8, at address: UInt32) throws {
        try dispatch(address) { try $0.writeByte(value, at: address) }
    }

    func writeWord16(_ value: UInt16, at address: UInt32) throws {
        try dispatch(address) { try $0.writeWord16(value, at: address) }
    }

    func writeWord32(_ value: UInt32, at address: UInt32) throws {
        try dispatch(address) { try $0.writeWord32(value, at: address) }
    }

    func writeBytes(_ bytes: Data, at address: UInt32) throws {
        try dispatch(address) { try $0.writeBytes(bytes, at: address) }
    }

    func readBytes(_ count: Int, at address: UInt32) throws -> Data {
        try dispatch(address) { try $0.readBytes(count, at: address) }
    }

    func fastPathRegion(for address: UInt32) -> (pointer: UnsafeMutableRawPointer, regionBaseAddress: UInt32, regionLength: Int)? {
        for region in regions {
            if let found = region.fastPathRegion(for: address) {
                return found
            }
        }
        return nil
    }

    /// Hands the access to the region that owns the address (see
    /// `rebuildSegments`, the order regions were added is the priority,
    /// so a device modeled on top of generic peripheral backing wins).
    /// Regions that don't declare a window are asked in turn after that
    /// and may refuse with `unmappedAddress`
    private func dispatch<T>(_ address: UInt32, _ operation: (MemoryBus) throws -> T) throws -> T {
        if let region = region(containing: address) {
            return try operation(region)
        }
        guard hasUndeclaredRegions else { throw MemoryAccessError.unmappedAddress(address) }
        var lastError: Error?
        for region in regions where region.window == nil {
            do {
                return try operation(region)
            } catch MemoryAccessError.unmappedAddress {
                lastError = MemoryAccessError.unmappedAddress(address)
                continue
            }
        }
        throw lastError ?? MemoryAccessError.unmappedAddress(address)
    }
}
