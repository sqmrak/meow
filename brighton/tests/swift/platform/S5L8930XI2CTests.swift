import XCTest
@testable import BrightonEngine

final class S5L8930XI2CTests: XCTestCase {
    private var line = false
    private var i2c: S5L8930XI2C!
    private var pmu: D1815PMU!

    override func setUp() {
        line = false
        i2c = S5L8930XI2C { [unowned self] asserted in self.line = asserted }
        pmu = D1815PMU()
        i2c.attach(pmu, at: D1815PMU.address)
    }

    /// the register sequence AppleS5L8920XI2CController's transfer routine
    /// writes: address, register byte, count, (data), then the command
    private func start(address: UInt8, register: UInt8, count: Int, write data: [UInt8]? = nil) {
        i2c.writeRegister(UInt32(address), at: 0x00)
        i2c.writeRegister(UInt32(register), at: 0x10)
        i2c.writeRegister(UInt32(count), at: 0x18)
        for byte in data ?? [] { i2c.writeRegister(UInt32(byte), at: 0x20) }
        i2c.writeRegister(data == nil ? 4 : 5, at: 0x24)
    }

    /// its interrupt handler: read status, write the same value back
    private func acknowledgeInterrupt() -> UInt32 {
        let status = i2c.readRegister(at: 0x0C)
        i2c.writeRegister(status, at: 0x0C)
        return status
    }

    func testWriteThenReadBackThroughThePMURegisterFile() {
        start(address: 0x74, register: 0x50, count: 3, write: [0x11, 0x22, 0x33])
        XCTAssertTrue(line)
        XCTAssertEqual(acknowledgeInterrupt(), S5L8930XI2C.statusDone)
        XCTAssertFalse(line)
        XCTAssertEqual(Array(pmu.registers[0x50...0x52]), [0x11, 0x22, 0x33])

        start(address: 0x74, register: 0x51, count: 2)
        XCTAssertEqual(acknowledgeInterrupt(), S5L8930XI2C.statusDone)
        XCTAssertEqual([i2c.readRegister(at: 0x20), i2c.readRegister(at: 0x20)], [0x22, 0x33])
    }

    /// Nothing at the address: the handler sees the not-acknowledged bit
    /// and fails the transfer instead of waiting forever
    func testTransferToAnAbsentDeviceIsNotAcknowledged() {
        start(address: 0x4A, register: 0, count: 1)
        XCTAssertTrue(line)
        XCTAssertEqual(acknowledgeInterrupt(), S5L8930XI2C.statusNotAcknowledged)
        XCTAssertFalse(line)
    }

    func testIPadGPIOExpanderAcknowledgesDriverStartup() {
        let gpio = TCA6408GPIO()
        i2c.attach(gpio, at: TCA6408GPIO.address)
        start(address: 0x20, register: 3, count: 1)
        XCTAssertEqual(acknowledgeInterrupt(), S5L8930XI2C.statusDone)
        XCTAssertEqual(i2c.readRegister(at: 0x20), 0xFF)
        start(address: 0x20, register: 1, count: 1, write: [0xA5])
        XCTAssertEqual(acknowledgeInterrupt(), S5L8930XI2C.statusDone)
        start(address: 0x20, register: 1, count: 1)
        XCTAssertEqual(acknowledgeInterrupt(), S5L8930XI2C.statusDone)
        XCTAssertEqual(i2c.readRegister(at: 0x20), 0xA5)
    }

    func testIPadMikeyResetAndEmptyJack() {
        let mikey = CD3282Mikey()
        i2c.attach(mikey, at: CD3282Mikey.address)
        start(address: 0x39, register: 1, count: 1, write: [0x80])
        XCTAssertEqual(acknowledgeInterrupt(), S5L8930XI2C.statusDone)
        start(address: 0x39, register: 4, count: 1, write: [0x21])
        XCTAssertEqual(acknowledgeInterrupt(), S5L8930XI2C.statusDone)
        XCTAssertEqual(mikey.read(register: 4, count: 1), [0x21])
        XCTAssertEqual(mikey.read(register: 0x8A, count: 3), [0, 0, 0])
        XCTAssertEqual(mikey.read(register: 1, count: 1), [0])
        XCTAssertTrue(mikey.write(register: 1, bytes: [0x80]))
        XCTAssertEqual(mikey.read(register: 4, count: 1), [0])
        XCTAssertNil(mikey.read(register: 0x8E, count: 2))
        XCTAssertNil(mikey.read(register: 0, count: -1))
        XCTAssertFalse(mikey.write(register: 0x0C, bytes: [1]))
        XCTAssertFalse(mikey.write(register: 9, bytes: [1, 2]))
    }

    func testIPadCodecIdentificationAndRegisterAddressing() {
        let codec = CS42L61Codec()
        XCTAssertEqual(codec.read(register: 0x81, count: 3), [0x42, 0xA6, 0x10])
        XCTAssertTrue(codec.write(register: 0x81, bytes: [0, 0, 0]))
        XCTAssertEqual(codec.read(register: 0x81, count: 3), [0x42, 0xA6, 0x10])
        XCTAssertTrue(codec.write(register: 0xA0, bytes: [0x43, 0x34]))
        XCTAssertEqual(codec.read(register: 0xA0, count: 2), [0x43, 0x34])
        XCTAssertEqual(codec.read(register: 0x20, count: 2), [0x43, 0x43])
        XCTAssertNil(codec.read(register: 0xFF, count: 2))
        XCTAssertFalse(codec.write(register: 0xFF, bytes: [1, 2]))
        XCTAssertNil(codec.read(register: 0, count: -1))
        XCTAssertNil(codec.read(register: 0, count: 256))
    }

    func testGPIOExpanderSeparatesInputOutputAndPolarity() {
        let gpio = TCA6408GPIO(inputs: 0xF0)
        XCTAssertEqual(gpio.read(register: 0, count: 1), [0xF0])
        XCTAssertTrue(gpio.write(register: 1, bytes: [0xA5]))
        XCTAssertEqual(gpio.read(register: 0, count: 1), [0xF0])
        XCTAssertTrue(gpio.write(register: 3, bytes: [0xF0]))
        XCTAssertEqual(gpio.read(register: 0, count: 1), [0xF5])
        XCTAssertTrue(gpio.write(register: 2, bytes: [0xFF]))
        XCTAssertEqual(gpio.read(register: 0, count: 1), [0x05])
        XCTAssertTrue(gpio.write(register: 0, bytes: [0]))
        XCTAssertEqual(gpio.read(register: 0, count: 2), [0x05, 0x05])
        XCTAssertNil(gpio.read(register: 4, count: 1))
        XCTAssertNil(gpio.read(register: 0, count: -1))
        XCTAssertFalse(gpio.write(register: 0xFF, bytes: [1]))
        gpio.reset()
        XCTAssertEqual(gpio.read(register: 1, count: 1), [0xFF])
        XCTAssertEqual(gpio.read(register: 2, count: 1), [0])
        XCTAssertEqual(gpio.read(register: 3, count: 1), [0xFF])
    }

    func testGPIOExpanderInterruptClearsOnInputRead() {
        let gpio = TCA6408GPIO()
        var interrupt = false
        gpio.setInterruptLine = { interrupt = $0 }
        gpio.setInputs(0xFE)
        XCTAssertTrue(interrupt)
        XCTAssertEqual(gpio.read(register: 1, count: 1), [0xFF])
        XCTAssertTrue(interrupt)
        XCTAssertEqual(gpio.read(register: 0, count: 1), [0xFE])
        XCTAssertFalse(interrupt)
        XCTAssertTrue(gpio.write(register: 3, bytes: [0]))
        gpio.setInputs(0)
        XCTAssertFalse(interrupt)
        XCTAssertTrue(gpio.write(register: 3, bytes: [0xFF]))
        XCTAssertTrue(interrupt)
        gpio.setInputs(0xFE)
        XCTAssertFalse(interrupt)
    }
}
