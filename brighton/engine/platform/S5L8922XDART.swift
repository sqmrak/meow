import Foundation

final class S5L8922XDART: MMIODevice {
    static let base: UInt32 = 0x3FE0_0000
    static let windowLength: UInt32 = 0x1000
    static let displayBase: UInt32 = 0x3C00_0000
    private var registers = [UInt32](repeating: 0, count: Int(windowLength / 4))
    private var segments = [UInt32](repeating: 0, count: 16)
    var traceWrite: ((String) -> Void)?

    func readRegister(at offset: UInt32) -> UInt32 { registers[Int(offset / 4)] }

    func writeRegister(_ value: UInt32, at offset: UInt32) {
        traceWrite?(String(format: "h2p W %04x = %08x", offset, value))
        registers[Int(offset / 4)] = value
        // 7C145 writes each H2P segment and its selector together, without an A4 TLB command
        if offset == 8 { segments[Int((value >> 8) & 15)] = value }
    }

    func translateDisplay(_ address: UInt32, memory: MemoryBus) -> UInt32? {
        // iBoot uses physical DRAM until the driver allocates the 64 MB display aperture
        guard address >= Self.displayBase, address < Self.displayBase + 0x0400_0000 else { return address }
        let offset = address - Self.displayBase
        let segment = segments[Int(offset >> 22)]
        guard segment & 1 != 0,
              let page = try? memory.readWord32(at: 0x4000_0000 | (segment & 0x0FFF_F000) | ((offset >> 12) & 0x3FF) * 4),
              page & 1 != 0 else { return nil }
        return 0x4000_0000 | (page & 0x0FFF_F000) | (address & 0xFFF)
    }
}
