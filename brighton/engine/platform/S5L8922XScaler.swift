import Foundation

final class S5L8922XScaler: MMIODevice {
    static let base: UInt32 = 0x0550_0000
    static let windowLength: UInt32 = 0x1000
    private var registers = [UInt32](repeating: 0, count: Int(windowLength / 4))
    var traceWrite: ((String) -> Void)?

    func readRegister(at offset: UInt32) -> UInt32 { registers[Int(offset / 4)] }

    func writeRegister(_ value: UInt32, at offset: UInt32) {
        traceWrite?(String(format: "scaler W %04x = %08x", offset, value))
        // 7C145 polls the scaler's reset request until the controller clears it
        if offset == 4, value & 2 != 0 {
            registers = [UInt32](repeating: 0, count: Int(Self.windowLength / 4))
        } else {
            registers[Int(offset / 4)] = value
        }
    }
}
