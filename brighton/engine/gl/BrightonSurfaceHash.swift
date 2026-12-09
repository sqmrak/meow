/// Change detector for the bytes of an IOSurface, folded page by page straight from ios memory.
/// Four independent lanes of 8 byte words keep a core's multipliers busy, one dependent chain over
/// a 2.4 MB surface cost the emulation thread a large part of every frame it was checked in. The value
/// depends only on the bytes and their count, never on how they were handed over, so a hash of a
/// fetched array and a hash of the pages in place agree
struct BrightonSurfaceHash {
    private static let prime: UInt64 = 0x100_0000_01B3
    private static let basis: UInt64 = 0xCBF2_9CE4_8422_2325
    private static let spread: UInt64 = 0x9E37_79B9_7F4A_7C15
    private static let block = 32

    private var lanes: (UInt64, UInt64, UInt64, UInt64)
    private var pending: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    private var pendingCount = 0

    /// `length` is the number of bytes the whole surface holds, so equal prefixes of different surfaces differ
    init(length: Int) {
        let start = Self.basis ^ UInt64(length)
        lanes = (start, start &+ Self.spread, start &+ 2 &* Self.spread, start &+ 3 &* Self.spread)
    }

    @inline(__always)
    private static func mix(_ hash: UInt64, _ word: UInt64) -> UInt64 {
        let product = (hash ^ word) &* prime
        return product ^ (product >> 29)
    }

    @inline(__always)
    private mutating func consume(_ bytes: UnsafeRawPointer) {
        lanes.0 = Self.mix(lanes.0, bytes.loadUnaligned(fromByteOffset: 0, as: UInt64.self))
        lanes.1 = Self.mix(lanes.1, bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        lanes.2 = Self.mix(lanes.2, bytes.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
        lanes.3 = Self.mix(lanes.3, bytes.loadUnaligned(fromByteOffset: 24, as: UInt64.self))
    }

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return }
        var offset = 0
        if pendingCount > 0 {
            let take = min(Self.block - pendingCount, bytes.count)
            withUnsafeMutableBytes(of: &pending) { ($0.baseAddress! + pendingCount).copyMemory(from: base, byteCount: take) }
            pendingCount += take
            offset = take
            guard pendingCount == Self.block else { return }
            let full = pending
            withUnsafeBytes(of: full) { consume($0.baseAddress!) }
            pendingCount = 0
        }
        while offset + Self.block <= bytes.count {
            consume(base + offset)
            offset += Self.block
        }
        let rest = bytes.count - offset
        if rest > 0 {
            withUnsafeMutableBytes(of: &pending) { $0.baseAddress!.copyMemory(from: base + offset, byteCount: rest) }
            pendingCount = rest
        }
    }

    /// the hash of everything given to `update`, the hasher can go on afterwards
    var value: UInt64 {
        var tail = lanes.0
        withUnsafeBytes(of: pending) { raw in
            for index in 0..<pendingCount { tail = (tail ^ UInt64(raw[index])) &* Self.prime }
        }
        return Self.mix(Self.mix(Self.mix(tail, lanes.1), lanes.2), lanes.3)
    }
}
