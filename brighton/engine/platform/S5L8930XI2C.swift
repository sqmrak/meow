import Foundation

/// a device on an I²C bus, addressed by its 7-bit address. Every transfer
/// the A4's controller makes starts with one register-address byte
protocol I2CDevice: AnyObject {
    /// `count` bytes starting at `register`, or nil to NAK
    func read(register: UInt8, count: Int) -> [UInt8]?
    /// Returns false to NAK
    func write(register: UInt8, bytes: [UInt8]) -> Bool
}

/// one S5L8930X I²C controller (device tree `i2c0`, `i2c2`; compatible
/// `i2c,s5l8920x`). Transfers complete the moment they're started
///
/// Register layout from the kernel's AppleS5L8920XI2CController (its
/// transfer routine and interrupt handler) and openiBoot's A4 `i2c.c`:
///
/// - `+0x00` target address (7-bit), `+0x10` register address (the first
///   byte of every transfer), `+0x18` byte count, `+0x20` data FIFO
///   (written before a write transfer, read after a read).
/// - `+0x24` command: bit 2 starts a transfer, bit 0 makes it a write.
/// - `+0x0C` status: bit 4 transfer done, bit 5 not acknowledged; the
///   interrupt handler writes the value it read back to clear it.
/// - `+0x08` and `+0x14` are configuration, kept as written
///
/// without this, the first PMU read (AppleD1815PMU::start) never
/// completed, and everything that waits on the PMU's functions blocked
/// behind it, ApplePinotLCD's `function-lcd_ldo`, so AppleCLCD, so the
/// built-in display
final class S5L8930XI2C: MMIODevice {
    static let windowLength: UInt32 = 0x1000
    static let statusDone: UInt32 = 1 << 4
    static let statusNotAcknowledged: UInt32 = 1 << 5

    private let setInterruptLine: (Bool) -> Void
    private var devices: [UInt8: I2CDevice] = [:]
    private var registers = [UInt32](repeating: 0, count: Int(windowLength / 4))
    private var transmit: [UInt8] = []
    private var receive: [UInt8] = []
    private var status: UInt32 = 0
    /// Diagnostic hook: one line per transfer
    var log: ((String) -> Void)?

    init(setInterruptLine: @escaping (Bool) -> Void) {
        self.setInterruptLine = setInterruptLine
    }

    func attach(_ device: I2CDevice, at address: UInt8) {
        devices[address] = device
    }

    func detach(at address: UInt8) {
        devices[address] = nil
    }

    func readRegister(at offset: UInt32) -> UInt32 {
        switch offset {
        case 0x0C: return status
        case 0x20: return receive.isEmpty ? 0 : UInt32(receive.removeFirst())
        default: return registers[Int(offset / 4)]
        }
    }

    func writeRegister(_ value: UInt32, at offset: UInt32) {
        switch offset {
        case 0x0C:
            status &= ~value
            if status == 0 { setInterruptLine(false) }
        case 0x20:
            transmit.append(UInt8(truncatingIfNeeded: value))
        case 0x24:
            registers[Int(offset / 4)] = value
            if value & 4 != 0 { runTransfer(write: value & 1 != 0) }
        default:
            registers[Int(offset / 4)] = value
        }
    }

    private func runTransfer(write: Bool) {
        let address = UInt8(truncatingIfNeeded: registers[0])
        let register = UInt8(truncatingIfNeeded: registers[0x10 / 4])
        let count = Int(registers[0x18 / 4] & 0xFF)
        let device = devices[address]
        var acknowledged = false
        if write {
            let bytes = Array(transmit.prefix(count))
            acknowledged = device?.write(register: register, bytes: bytes) ?? false
            log?(String(format: "i2c| %02x write reg %02x %@%@", address, register, bytes.map { String(format: "%02x", $0) }.joined(separator: " "), acknowledged ? "" : " NAK"))
        } else {
            let bytes = device?.read(register: register, count: count)
            receive = bytes ?? []
            acknowledged = bytes != nil
            log?(String(format: "i2c| %02x read reg %02x x%d -> %@", address, register, count, bytes.map { $0.map { String(format: "%02x", $0) }.joined(separator: " ") } ?? "NAK"))
        }
        transmit.removeAll()
        status |= acknowledged ? Self.statusDone : Self.statusNotAcknowledged
        setInterruptLine(true)
    }
}

/// a plain I²C register file: reads return what was last written (or
/// the initial contents), and multi-byte transfers walk consecutive
/// registers
class I2CRegisterFile: I2CDevice {
    var registers: [UInt8]

    init(initialContents: [UInt8] = []) {
        registers = [UInt8](repeating: 0, count: 256)
        for (index, value) in initialContents.enumerated() where index < 256 { registers[index] = value }
    }

    func read(register: UInt8, count: Int) -> [UInt8]? {
        (0..<count).map { registers[(Int(register) + $0) & 0xFF] }
    }

    func write(register: UInt8, bytes: [UInt8]) -> Bool {
        for (index, byte) in bytes.enumerated() { registers[(Int(register) + index) & 0xFF] = byte }
        return true
    }
}

/// the Dialog D1815 PMU (device tree `i2c0/pmu`, address 0x74). Only its
/// register file for now: every LDO, buck and GPIO setting the kernel
/// writes reads back, which is all AppleD1815PMU needs to start and to
/// serve the power functions other drivers wait for (`function-lcd_ldo`
/// among them). No events, ADC or charger behavior yet
final class D1815PMU: I2CRegisterFile {
    static let address: UInt8 = 0x74
}

// k48 publishes radio power pins through the gpio expander at i2c0 address 0x20
// register behavior follows TI's TCA6408A datasheet, sections 8.3.3 and 8.6
final class TCA6408GPIO: I2CDevice {
    static let address: UInt8 = 0x20
    static let interruptPin = 17
    private var output: UInt8 = 0xFF
    private var polarity: UInt8 = 0
    private var configuration: UInt8 = 0xFF
    private var inputs: UInt8
    private var sampledInputs: UInt8
    var setInterruptLine: ((Bool) -> Void)?

    init(inputs: UInt8 = 0xFF) {
        self.inputs = inputs
        sampledInputs = inputs
    }

    private var pins: UInt8 { (inputs & configuration) | (output & ~configuration) }
    private func updateInterrupt() { setInterruptLine?((inputs ^ sampledInputs) & configuration != 0) }

    func setInputs(_ value: UInt8) {
        inputs = value
        updateInterrupt()
    }

    func reset() {
        output = 0xFF
        polarity = 0
        configuration = 0xFF
        sampledInputs = inputs
        updateInterrupt()
    }

    func read(register: UInt8, count: Int) -> [UInt8]? {
        guard register < 4, count >= 0, count <= 255 else { return nil }
        let value: UInt8
        switch register {
        case 0:
            value = pins ^ (polarity & configuration)
            sampledInputs = inputs
            updateInterrupt()
        case 1: value = output
        case 2: value = polarity
        default: value = configuration
        }
        return [UInt8](repeating: value, count: count)
    }

    func write(register: UInt8, bytes: [UInt8]) -> Bool {
        guard register < 4, bytes.count <= 255 else { return false }
        for value in bytes {
            switch register {
            case 0: break // the input register is read only
            case 1: output = value
            case 2: polarity = value
            default: configuration = value
            }
        }
        updateInterrupt()
        return true
    }
}

// AppleCD3282Mikey resets register 1, then configures headset detection
// registers 0x0a...0x0e report accessory inputs, an empty jack reads zero
final class CD3282Mikey: I2CDevice {
    static let address: UInt8 = 0x39
    private var configuration = [UInt8](repeating: 0, count: 10)

    func read(register: UInt8, count: Int) -> [UInt8]? {
        let first = Int(register & 0x7F)
        guard first < 15, count >= 0, count <= 15 - first else { return nil }
        return (0..<count).map { index in
            let address = first + index
            return address < configuration.count ? configuration[address] : 0
        }
    }

    func write(register: UInt8, bytes: [UInt8]) -> Bool {
        let first = Int(register & 0x7F)
        guard first < configuration.count, bytes.count <= configuration.count - first else { return false }
        for (index, byte) in bytes.enumerated() {
            let address = first + index
            if address == 1, byte & 0x80 != 0 {
                configuration = [UInt8](repeating: 0, count: 10)
            } else {
                configuration[address] = byte
            }
        }
        return true
    }
}

// k48 uses CS42L61; AppleCS42L61Audio reads the three identification bytes at 0x81
final class CS42L61Codec: I2CDevice {
    static let address: UInt8 = 0x4A
    private var registers = [UInt8](repeating: 0, count: 128)

    private func addresses(register: UInt8, count: Int) -> [Int]? {
        let first = Int(register & 0x7F)
        guard count >= 0, count <= 255 else { return nil }
        if register & 0x80 != 0 {
            guard count <= registers.count - first else { return nil }
            return Array(first..<first + count)
        }
        return [Int](repeating: first, count: count)
    }

    func read(register: UInt8, count: Int) -> [UInt8]? {
        guard let addresses = addresses(register: register, count: count) else { return nil }
        return addresses.map { address in
            switch address {
            case 1: return 0x42
            case 2: return 0xA6
            case 3: return 0x10
            default: return registers[address]
            }
        }
    }

    func write(register: UInt8, bytes: [UInt8]) -> Bool {
        guard let addresses = addresses(register: register, count: bytes.count) else { return false }
        for (address, byte) in zip(addresses, bytes) where !(1...3).contains(address) {
            registers[address] = byte
        }
        return true
    }
}

/// the Cirrus CS42L59 audio codec's control port (device tree
/// `i2c0/audio0`, address 0x4a): its settings read back as written.
/// As on Cirrus parts, bit 7 of the register address asks for
/// auto-increment and isn't part of it
///
/// Register 0x38 is status. AppleCS42L59Audio powers the codec down,
/// at sleep and at shutdown, by setting both power-down bits of
/// register 6, then polls 0x38 every 10 ms until bit 3 says it's down;
/// here it's down at once. (Bits 5 and 6 are accessory detection, and
/// read as nothing attached.)
final class CS42L59Codec: I2CRegisterFile {
    static let address: UInt8 = 0x4A
    private static let powerControl = 0x06
    private static let powerDown: UInt8 = 0b11
    private static let status: UInt8 = 0x38
    private static let poweredDown: UInt8 = 1 << 3

    override func read(register: UInt8, count: Int) -> [UInt8]? {
        let first = register & 0x7F
        return (0..<count).map { index in
            let address = (first &+ UInt8(truncatingIfNeeded: index)) & 0x7F
            var value = registers[Int(address)]
            if address == Self.status, registers[Self.powerControl] & Self.powerDown == Self.powerDown { value |= Self.poweredDown }
            return value
        }
    }

    override func write(register: UInt8, bytes: [UInt8]) -> Bool {
        super.write(register: register & 0x7F, bytes: bytes)
    }
}
