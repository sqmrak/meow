import BrightonCrypto

// 7C145 codesign hashes use CDMA channel 4 and the SHA1 FIFO, not the A4 AES engine
final class S5L8922XSHA1: MMIODevice, DMAEndpoint {
    static let base: UInt32 = 0x0010_0000
    static let windowLength: UInt32 = 0x1000
    static let fifo: UInt32 = 0xA0
    private static let initial: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
    private var state = initial
    private var registers = [UInt32](repeating: 0, count: Int(windowLength / 4))
    private var block = [UInt8](repeating: 0, count: 64)
    private var count = 0

    func readRegister(at offset: UInt32) -> UInt32 {
        if (0x20..<0x34).contains(offset) { return state[Int((offset - 0x20) / 4)] }
        return registers[Int(offset / 4)]
    }

    func writeRegister(_ value: UInt32, at offset: UInt32) {
        if offset == 4, value & 1 != 0 {
            state = Self.initial
            count = 0
        } else if (0x20..<0x34).contains(offset) {
            state[Int((offset - 0x20) / 4)] = value
        } else if offset == Self.fifo {
            for shift: UInt32 in stride(from: 0, to: 32, by: 8) { dmaPush(UInt8(truncatingIfNeeded: value >> shift)) }
        }
        registers[Int(offset / 4)] = value
    }

    var dmaSpace: Int { 64 - count }
    var dmaAvailable: Int { 0 }
    func dmaPop() -> UInt8 { preconditionFailure("SHA1 FIFO only accepts input") }
    func dmaPush(_ byte: UInt8) {
        block[count] = byte
        count += 1
        if count == 64 {
            let result = state.withUnsafeMutableBufferPointer { output in
                block.withUnsafeBufferPointer { input in brighton_sha1_block(output.baseAddress, output.count, input.baseAddress, input.count) }
            }
            precondition(result == 0, "SHA1 block has fixed state and block sizes")
            count = 0
        }
    }
}
