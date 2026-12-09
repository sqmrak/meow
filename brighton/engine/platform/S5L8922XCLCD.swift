import Foundation

// m2 scanout registers, also programmed by openiBoot's plat-s5l8920/clcd.c
final class S5L8922XCLCD: MMIODevice {
    static let base: UInt32 = 0x0540_0000
    static let windowLength: UInt32 = 0x3000
    private var registers = [UInt32](repeating: 0, count: Int(windowLength / 4))
    private let setInterruptLine: (Bool) -> Void
    private var pending = false
    var traceWrite: ((String) -> Void)?

    init(setInterruptLine: @escaping (Bool) -> Void) {
        self.setInterruptLine = setInterruptLine
    }

    func readRegister(at offset: UInt32) -> UInt32 {
        let value = registers[Int(offset / 4)]
        switch offset {
        case 0, 0x1B10:
            return value & 1 == 0 ? value | 2 : value & ~2
        case 0xC:
            return pending ? 1 : 0
        default:
            return value
        }
    }

    func writeRegister(_ value: UInt32, at offset: UInt32) {
        traceWrite?(String(format: "m2 W %04x = %08x", offset, value))
        if offset == 0xC {
            if value & 1 != 0 { pending = false }
        } else {
            registers[Int(offset / 4)] = offset == 0 ? value & ~UInt32(0x100) : value
        }
        updateInterruptLine()
    }

    func frameEnded() {
        guard registers[0] & 1 != 0 else { return }
        pending = true
        updateInterruptLine()
    }

    private func updateInterruptLine() {
        setInterruptLine(pending && registers[2] & 1 != 0)
    }
}
