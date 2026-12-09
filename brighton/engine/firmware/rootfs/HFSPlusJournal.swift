import Foundation

// stopped ios can leave committed catalog changes only in the journal, host edits must see those changes
final class HFSPlusJournal: VolumeByteSource {
    private let source: VolumeByteSource
    private var sectors: [UInt64: [UInt8]] = [:]
    private static let limit = 128 << 20

    static func recovered(_ source: VolumeByteSource) throws -> VolumeByteSource {
        let header = HFSPlusVolumeHeader(bytes: try source.readBytes(512, at: 1024))
        guard header.signature == HFSPlusVolumeHeader.signatureHFSPlus || header.signature == HFSPlusVolumeHeader.signatureHFSX,
              header.attributes & HFSPlusVolumeHeader.journaledAttribute != 0 else { return source }
        let blockSize = UInt64(header.blockSize), infoBlock = UInt64(header.bytes.be32(12))
        let volumeSize = blockSize * UInt64(header.totalBlocks)
        guard blockSize >= 512, blockSize <= 1 << 20, blockSize & (blockSize - 1) == 0,
              infoBlock > 0, infoBlock < UInt64(header.totalBlocks) else { throw HFSPlusError.corrupt("journal info block") }
        let info = try source.readBytes(512, at: infoBlock * blockSize)
        let flags = info.be32(0)
        if flags & 4 != 0 { return source }
        guard flags & 3 == 1 else { throw HFSPlusError.unsupported("external HFS+ journal") }
        let offset = info.be64(36), size = info.be64(44)
        guard size >= 512, size <= UInt64(limit), offset <= volumeSize, size <= volumeSize - offset else {
            throw HFSPlusError.corrupt("journal range")
        }
        return try HFSPlusJournal(source: source, bytes: source.readBytes(Int(size), at: offset), volumeSize: volumeSize)
    }

    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var value: UInt32 = 0
        for byte in bytes { value = (value << 8) ^ (value &+ UInt32(byte)) }
        return ~value
    }

    private init(source: VolumeByteSource, bytes: [UInt8], volumeSize: UInt64) throws {
        self.source = source
        let little: Bool
        if bytes.be32(4) == 0x78563412 { little = true }
        else if bytes.be32(4) == 0x12345678 { little = false }
        else { throw HFSPlusError.corrupt("journal byte order") }
        func number(_ data: [UInt8], _ offset: Int, _ count: Int) -> UInt64 {
            var value: UInt64 = 0
            for index in 0..<count { value = value << 8 | UInt64(data[offset + (little ? count - index - 1 : index)]) }
            return value
        }
        var check = Array(bytes.prefix(44))
        check.replaceSubrange(36..<40, with: [0, 0, 0, 0])
        guard number(bytes, 0, 4) == 0x4A4E4C78,
              number(bytes, 24, 8) == UInt64(bytes.count),
              UInt64(Self.checksum(check)) == number(bytes, 36, 4) else { throw HFSPlusError.corrupt("journal header checksum") }
        let sectorSize = number(bytes, 40, 4), listSize = number(bytes, 32, 4)
        let start = number(bytes, 8, 8), end = number(bytes, 16, 8), size = UInt64(bytes.count)
        guard sectorSize >= 512, sectorSize <= 65536, sectorSize < size, sectorSize & (sectorSize - 1) == 0,
              listSize >= 32, listSize <= size - sectorSize, listSize % sectorSize == 0,
              start >= sectorSize, start <= size, end >= sectorSize, end <= size,
              start % sectorSize == 0, end % sectorSize == 0 else { throw HFSPlusError.corrupt("journal layout") }
        let capacity = size - sectorSize
        func advance(_ offset: UInt64, _ count: UInt64) -> UInt64 { sectorSize + (offset - sectorSize + count) % capacity }
        func ring(_ offset: UInt64, _ count: Int) -> [UInt8] {
            let position = Int(advance(offset, 0)), first = min(count, bytes.count - position)
            return Array(bytes[position..<position + first]) + Array(bytes[Int(sectorSize)..<Int(sectorSize) + count - first])
        }
        var cursor = advance(start, 0)
        let finish = advance(end, 0)
        var remaining = finish >= cursor ? finish - cursor : capacity - (cursor - finish)
        var sequence: UInt64?
        while remaining > 0 {
            guard remaining >= listSize else { throw HFSPlusError.corrupt("truncated journal transaction") }
            let list = ring(cursor, Int(listSize))
            var check = Array(list.prefix(32))
            check.replaceSubrange(8..<12, with: [0, 0, 0, 0])
            let maximum = number(list, 0, 2), count = number(list, 2, 2), used = number(list, 4, 4)
            let flags = number(list, 12, 4), nextSequence = number(list, 28, 4)
            guard UInt64(Self.checksum(check)) == number(list, 8, 4),
                  maximum > 0, maximum <= (listSize - 16) / 16, count > 0, count <= maximum,
                  used >= listSize, used <= remaining, used % sectorSize == 0, flags & ~3 == 0 else {
                throw HFSPlusError.corrupt("journal transaction header")
            }
            if let previous = sequence, nextSequence != 0, previous != 0,
               nextSequence != previous, nextSequence != ((previous + 1) & 0xFFFFFFFF) {
                throw HFSPlusError.corrupt("journal transaction sequence")
            }
            sequence = nextSequence
            var consumed = listSize
            for index in 1..<Int(count) {
                let entry = 16 + index * 16
                let block = number(list, entry, 8), length = number(list, entry + 8, 4)
                guard length > 0, length % sectorSize == 0, length <= used - consumed else {
                    throw HFSPlusError.corrupt("journal block length")
                }
                if block != UInt64.max {
                    guard block <= volumeSize / sectorSize, length <= volumeSize - block * sectorSize else {
                        throw HFSPlusError.corrupt("journal block range")
                    }
                    let payload = ring(advance(cursor, consumed), Int(length))
                    let expected = number(list, entry + 12, 4)
                    if flags & 1 != 0, expected != 0, UInt64(Self.checksum(payload)) != expected {
                        throw HFSPlusError.corrupt("journal block checksum")
                    }
                    for part in stride(from: 0, to: payload.count, by: 512) {
                        sectors[(block * sectorSize + UInt64(part)) / 512] = Array(payload[part..<part + 512])
                    }
                }
                consumed += length
            }
            guard consumed == used else { throw HFSPlusError.corrupt("journal transaction size") }
            cursor = advance(cursor, used)
            remaining -= used
        }
    }

    func readBytes(_ count: Int, at offset: UInt64) throws -> [UInt8] {
        guard count >= 0, offset <= UInt64.max - UInt64(count) else { throw HFSPlusError.corrupt("journal read range") }
        var result = try source.readBytes(count, at: offset)
        var done = 0
        while done < count {
            let position = offset + UInt64(done), within = Int(position % 512)
            let length = min(count - done, 512 - within)
            if let sector = sectors[position / 512] { result.replaceSubrange(done..<done + length, with: sector[within..<within + length]) }
            done += length
        }
        return result
    }
}
