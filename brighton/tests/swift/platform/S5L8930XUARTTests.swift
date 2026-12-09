import XCTest
@testable import BrightonEngine

private final class BufferLink: SerialLink {
    var transmitted: [UInt8] = []
    var accepting = Int.max
    var waiting: [UInt8] = []

    func transmit(_ bytes: UnsafeRawBufferPointer) -> Int {
        let count = min(accepting, bytes.count)
        transmitted += bytes.prefix(count)
        accepting -= count
        return count
    }

    func receive(into buffer: UnsafeMutableRawBufferPointer) -> Int {
        let count = min(buffer.count, waiting.count)
        for index in 0..<count { buffer[index] = waiting[index] }
        waiting.removeFirst(count)
        return count
    }
}

final class S5L8930XUARTTests: XCTestCase {
    /// the values AppleSamsungSerial writes when it opens the port with
    /// receive interrupts and flow control on (0x405 mode bits, 0x1880
    /// receive enables, rts plus automatic flow control)
    private func open(_ uart: S5L8930XUART, transmitInterrupt: Bool = false) {
        uart.writeRegister(0x405 | 0x1880 | (transmitInterrupt ? 0x2000 : 0), at: S5L8930XUART.control)
        uart.writeRegister(0x11, at: S5L8930XUART.modemControl)
    }

    func testReceiverWaitsForModeAndRequestToSend() {
        var line = false
        let uart = S5L8930XUART { line = $0 }
        let link = BufferLink()
        link.waiting = Array(0..<20)
        uart.link = link
        uart.writeRegister(0x405 | 0x1880, at: S5L8930XUART.control)
        XCTAssertEqual(link.waiting.count, 20, "rts is down")
        XCTAssertFalse(line)
        uart.writeRegister(0x1, at: S5L8930XUART.modemControl)
        XCTAssertEqual(link.waiting.count, 4)
        XCTAssertTrue(line)
        XCTAssertEqual(uart.readRegister(at: S5L8930XUART.fifoStatus) & 0x10F, 0x100, "a full fifo reads as bit 8")
        XCTAssertEqual(uart.readRegister(at: S5L8930XUART.status) & 0x11, 0x11)
    }

    /// the driver reads the status, acknowledges what it handles, then
    /// reads as many bytes as the fifo status reports
    func testReceiveTimeoutInterruptDeliversEveryByte() {
        var line = false
        let uart = S5L8930XUART { line = $0 }
        let link = BufferLink()
        link.waiting = Array(0..<20)
        uart.link = link
        open(uart)
        var received: [UInt8] = []
        var interrupts = 0
        while line {
            interrupts += 1
            let pending = uart.readRegister(at: S5L8930XUART.status) & 0x178
            XCTAssertEqual(pending & 0x18, 0x10, "never the threshold interrupt")
            uart.writeRegister(pending, at: S5L8930XUART.status)
            let status = uart.readRegister(at: S5L8930XUART.fifoStatus)
            let count = (status & 0xF) | ((status >> 4) & 0x10)
            for _ in 0..<count { received.append(UInt8(uart.readRegister(at: S5L8930XUART.receiveBuffer))) }
        }
        XCTAssertEqual(received, Array(0..<20))
        XCTAssertEqual(interrupts, 2, "one per delivery, none spurious")
        XCTAssertEqual(uart.readRegister(at: S5L8930XUART.status) & 0x1, 0)
    }

    func testDroppedRequestToSendHoldsBytesInTheLink() {
        let uart = S5L8930XUART { _ in }
        let link = BufferLink()
        uart.link = link
        open(uart)
        uart.writeRegister(0, at: S5L8930XUART.modemControl)
        link.waiting = [1, 2, 3]
        uart.service()
        XCTAssertEqual(link.waiting, [1, 2, 3])
        uart.writeRegister(0x10, at: S5L8930XUART.modemControl)
        XCTAssertEqual(link.waiting, [])
    }

    func testTransmitPulsesWhenTheFifoDrains() {
        var line = false
        let uart = S5L8930XUART { line = $0 }
        let link = BufferLink()
        uart.link = link
        open(uart)
        uart.writeRegister(0x20, at: S5L8930XUART.status)
        XCTAssertFalse(line)
        for byte in [0xC0, 0x45, 0xC0] as [UInt32] { uart.writeRegister(byte, at: S5L8930XUART.transmitHolding) }
        XCTAssertEqual(link.transmitted, [0xC0, 0x45, 0xC0])
        XCTAssertFalse(line, "transmit interrupt not enabled")
        uart.writeRegister(0x405 | 0x1880 | 0x2000, at: S5L8930XUART.control)
        XCTAssertTrue(line, "the drain was latched")
        uart.writeRegister(0x20, at: S5L8930XUART.status)
        XCTAssertFalse(line, "pulse mode: acknowledged and nothing new drained")
    }

    func testFullLinkBacksUpTheTransmitFifo() {
        var line = false
        let uart = S5L8930XUART { line = $0 }
        let link = BufferLink()
        link.accepting = 0
        uart.link = link
        open(uart, transmitInterrupt: true)
        uart.writeRegister(0x20, at: S5L8930XUART.status)
        for byte in 0..<20 as Range<UInt32> { uart.writeRegister(byte, at: S5L8930XUART.transmitHolding) }
        XCTAssertEqual(uart.readRegister(at: S5L8930XUART.fifoStatus) & 0x2F0, 0x200, "a full fifo reads as bit 9")
        XCTAssertEqual(uart.readRegister(at: S5L8930XUART.status) & 0x6, 0)
        XCTAssertFalse(line)
        link.accepting = 10
        uart.service()
        XCTAssertEqual(uart.readRegister(at: S5L8930XUART.fifoStatus) & 0xF0, 6 << 4)
        XCTAssertFalse(line)
        link.accepting = .max
        uart.service()
        XCTAssertEqual(link.transmitted, Array(0..<16), "bytes past a full fifo are lost, as on hardware")
        XCTAssertTrue(line)
    }

    func testFifoResetsAndUnconnectedLine() {
        let uart = S5L8930XUART { _ in }
        uart.writeRegister(0x55, at: S5L8930XUART.transmitHolding)
        XCTAssertEqual(uart.readRegister(at: S5L8930XUART.status) & 0x6, 0x6, "an unconnected line still sends")
        let link = BufferLink()
        link.waiting = [9, 9]
        uart.link = link
        open(uart)
        XCTAssertEqual(uart.readRegister(at: S5L8930XUART.status) & 0x1, 1)
        uart.writeRegister(0x1 | 0x2, at: S5L8930XUART.fifoControl)
        XCTAssertEqual(uart.readRegister(at: S5L8930XUART.status) & 0x1, 0)
        XCTAssertEqual(uart.readRegister(at: S5L8930XUART.fifoControl), 0x1, "reset bits clear themselves")
    }
}
