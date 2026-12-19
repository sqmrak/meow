import XCTest
@testable import BrightonEngine

final class S5L8930XPlatformTests: XCTestCase {
    func testIOS3UARTZeroUsesInterrupt24() {
        let cpu = ARMv7CPU(memory: FlatPhysicalMemory(length: 16))
        let platform = S5L8930XPlatform(cpu: cpu, device: .iPodTouch3)
        platform.networkUART.writeRegister(S5L8930XUART.transmitInterruptEnable, at: S5L8930XUART.control)
        XCTAssertEqual(platform.interruptController.readRegister(at: 8), 1 << 24)
        platform.networkUART.writeRegister(0, at: S5L8930XUART.control)
        XCTAssertEqual(platform.interruptController.readRegister(at: 8), 0)
    }

    func testIOS3CDMAChannelOneStartsAtInterrupt43() throws {
        let memory = FlatPhysicalMemory(length: 0x1000)
        let cpu = ARMv7CPU(memory: memory)
        let platform = S5L8930XPlatform(cpu: cpu, device: .iPodTouch3)
        let cdma = platform.cdma!
        for (chain, command, buffer): (UInt32, UInt32, UInt32) in [(0x100, 0x30103, 0x400), (0x200, 0x103, 0x500)] {
            try memory.writeWord32(chain + 0x20, at: chain)
            try memory.writeWord32(command, at: chain + 4)
            try memory.writeWord32(buffer, at: chain + 8)
            try memory.writeWord32(16, at: chain + 12)
        }
        cdma.aes.writeRegister(1 << 8 | 1 << 16 | 1 << 17, at: 0x1000)
        cdma.writeRegister(6, at: 0)
        for (channel, csr, chain): (UInt32, UInt32, UInt32) in [(1, 0x188, 0x100), (2, 0x88, 0x200)] {
            cdma.writeRegister(2, at: channel << 12)
            cdma.writeRegister(chain, at: channel << 12 | 0x14)
            cdma.writeRegister(csr, at: channel << 12)
            cdma.writeRegister(16, at: channel << 12 | 0xC)
        }
        for channel: UInt32 in [1, 2] { cdma.writeRegister(cdma.readRegister(at: channel << 12) | 1, at: channel << 12) }
        XCTAssertEqual(platform.interruptController.readRegister(at: 0x10008), 3 << 11)
        for channel: UInt32 in [1, 2] { cdma.writeRegister(cdma.readRegister(at: channel << 12), at: channel << 12) }
        XCTAssertEqual(platform.interruptController.readRegister(at: 0x10008), 0)
    }

    func testIOS3TimerUsesDirectFIQAndItsOwnControlRegister() throws {
        let cpu = ARMv7CPU(memory: FlatPhysicalMemory(length: 16))
        let platform = S5L8930XPlatform(cpu: cpu, device: .iPodTouch3)
        let bus = SegmentedMemoryBus(regions: platform.regions)
        try bus.writeWord32(1, at: 0xBF10_0220)
        try bus.writeWord32(2, at: 0x3F10_0208)
        platform.deviceEventDue(at: 32)
        XCTAssertTrue(cpu.fiqAsserted)
        XCTAssertFalse(cpu.irqAsserted)
        platform.interruptController.setLine(1, asserted: true)
        platform.interruptController.setLine(1, asserted: false)
        XCTAssertTrue(cpu.fiqAsserted)
        try bus.writeWord32(3, at: 0xBF10_0220)
        XCTAssertFalse(cpu.fiqAsserted)
        XCTAssertEqual(try bus.readWord32(at: 0x3F10_0220) & 3, 1)
    }

    func testIPadExpanderInterruptFollowsInputChanges() {
        for device in BrightonDevice.all {
            let cpu = ARMv7CPU(memory: FlatPhysicalMemory(length: 16))
            let platform = S5L8930XPlatform(cpu: cpu, device: device)
            guard let expander = platform.gpioExpander else {
                XCTAssertNotEqual(device, .iPad1)
                continue
            }
            let pin = TCA6408GPIO.interruptPin
            XCTAssertTrue(platform.gpio.level(ofPin: pin))
            expander.setInputs(0xFE)
            XCTAssertFalse(platform.gpio.level(ofPin: pin))
            XCTAssertEqual(expander.read(register: 0, count: 1), [0xFE])
            XCTAssertTrue(platform.gpio.level(ofPin: pin))
        }
    }

    func testDisplayRatesKeepTouchDeadlinesAndAudioClock() {
        for rate in [15, 30, 60] {
            let cpu = ARMv7CPU(memory: FlatPhysicalMemory(length: 16))
            let platform = S5L8930XPlatform(cpu: cpu)
            platform.setFrameRate(rate)
            platform.i2s0.setSampleRate(48000)
            var received = [Float]()
            platform.i2s0.output = { samples, hz in received += samples; XCTAssertEqual(hz, 48000) }
            platform.i2s0.writeRegister(4, at: 8)
            platform.i2s0.writeRegister(0x8000, at: 0x10)
            platform.i2s0.writeRegister(0x7FFF, at: 0x10)
            platform.deviceEventDue(at: 500 * S5L8930XPlatform.instructionsPerTimebaseTick)
            XCTAssertEqual(received, [-1, 32767.0 / 32768])
            platform.i2s0.writeRegister(0, at: 8)
            XCTAssertEqual(cpu.nextDeviceEventAt, 400_000 * S5L8930XPlatform.instructionsPerTimebaseTick)
            let frameTick = UInt64(24_000_000 / rate)
            for tick in stride(from: UInt64(400_000), through: frameTick * 2, by: 400_000) {
                platform.deviceEventDue(at: tick * S5L8930XPlatform.instructionsPerTimebaseTick)
                let status = platform.displayPipe.readRegister(at: S5L8930XDisplayPipe.interruptStatus)
                XCTAssertEqual(status & S5L8930XDisplayPipe.vblank, tick % frameTick == 0 ? 1 : 0)
                platform.displayPipe.writeRegister(.max, at: S5L8930XDisplayPipe.interruptStatus)
                XCTAssertEqual(cpu.nextDeviceEventAt, (tick + 400_000) * S5L8930XPlatform.instructionsPerTimebaseTick)
            }
        }
    }

    /// the event deadlines are the timebase ticks times the fixed instructions per tick
    func testEventDeadlinesFollowTheTimebase() {
        let instructions = S5L8930XPlatform.instructionsPerTimebaseTick
        let cpu = ARMv7CPU(memory: FlatPhysicalMemory(length: 16))
        let platform = S5L8930XPlatform(cpu: cpu)
        platform.i2s0.writeRegister(0, at: 8)
        platform.deviceEventDue(at: 500 * instructions)
        XCTAssertEqual(cpu.nextDeviceEventAt, 400_000 * instructions)
        platform.deviceEventDue(at: 400_000 * instructions)
        XCTAssertEqual(cpu.nextDeviceEventAt, 800_000 * instructions)
        #if os(Windows) && arch(x86_64)
        XCTAssertEqual(instructions, 12)
        #else
        XCTAssertEqual(instructions, 16)
        #endif
    }

    /// every modeled device answers at its physical base and at the
    /// `| 0x80000000` alias the kernel actually maps (child address +
    /// `arm-io`'s `0x80000000` range), here the SWI, whose alias is
    /// where `AppleSamsungSWI` polls
    func testDevicesAnswerAtBothAliases() throws {
        let cpu = ARMv7CPU(memory: FlatPhysicalMemory(length: 16))
        let platform = S5L8930XPlatform(cpu: cpu)
        let bus = SegmentedMemoryBus(regions: platform.regions)

        try bus.writeWord32(1, at: 0xBF60_0014)
        XCTAssertEqual(try bus.readWord32(at: 0x3F60_0014) & 1, 0)

        try bus.writeWord32(1 << 4, at: 0x8630_0100)
        XCTAssertEqual(try bus.readWord32(at: 0x0630_0100) & (1 << 1), 1 << 1)
    }
}
