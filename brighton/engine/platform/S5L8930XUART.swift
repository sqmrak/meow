import Foundation

/// the other end of a uart's wires, used on the emulation thread only
protocol SerialLink: AnyObject {
    /// returns how many transmitted bytes the link accepted
    func transmit(_ bytes: UnsafeRawBufferPointer) -> Int
    /// returns how many bytes it put in the buffer for the receiver
    func receive(into buffer: UnsafeMutableRawBufferPointer) -> Int
}

/// the s5l8930x uart (device tree `uart-1,samsung`, `uart-version` 1) as
/// AppleSamsungSerial drives it in programmed i/o, traced from the 10B500
/// kext:
///
/// - `+0x04` control: bits 1:0 and 3:2 receive and transmit mode, 1 is
///   interrupt or polling. interrupt enables are 0x1880 receive, 0x2000
///   transmit and 0x14000 errors. bits 9:8 stay clear, so both directions
///   interrupt in pulse mode
/// - `+0x08` fifo control: bits 1 and 2 reset the receive and transmit fifos
/// - `+0x0C` modem control: bit 0 rts, bit 4 automatic flow control. without
///   `no-flow-control` in the node the driver drives them from its receive
///   queue
/// - `+0x10` status: bit 0 receive data, bits 1 and 2 transmitter empty, and
///   the pending interrupts, written back to acknowledge: 0x10 receive
///   timeout, 0x20 transmit, 0x40 error
/// - `+0x18` fifo status: receive count in bits 3:0 with bit 8 for a full 16,
///   transmit count in bits 7:4 with bit 9 for full
/// - `+0x1C` modem status: bit 0 cts. `+0x20` transmit, `+0x24` receive
///
/// the receive handler reads as many bytes as the fifo status reports.
/// deliveries raise the receive timeout interrupt, because the threshold
/// interrupt with a full fifo is reported as an overrun. bytes move at once,
/// no line time passes
final class S5L8930XUART: MMIODevice {
    static let windowLength: UInt32 = 0x1000
    static let fifoDepth = 16

    static let control: UInt32 = 0x04
    static let fifoControl: UInt32 = 0x08
    static let modemControl: UInt32 = 0x0C
    static let status: UInt32 = 0x10
    static let errorStatus: UInt32 = 0x14
    static let fifoStatus: UInt32 = 0x18
    static let modemStatus: UInt32 = 0x1C
    static let transmitHolding: UInt32 = 0x20
    static let receiveBuffer: UInt32 = 0x24

    static let receiveReady: UInt32 = 1 << 0
    static let transmitterEmpty: UInt32 = 0x6
    static let receiveTimeoutPending: UInt32 = 1 << 4
    static let transmitPending: UInt32 = 1 << 5
    static let pendingBits: UInt32 = 0x178

    static let receiveInterruptEnables: UInt32 = 0x1880
    static let transmitInterruptEnable: UInt32 = 0x2000
    static let errorInterruptEnables: UInt32 = 0x14000
    static let resetReceiveFIFO: UInt32 = 1 << 1
    static let resetTransmitFIFO: UInt32 = 1 << 2
    static let requestToSend: UInt32 = 1 << 0
    static let autoFlowControl: UInt32 = 1 << 4

    private var registers = [UInt32](repeating: 0, count: Int(windowLength / 4))
    private var receiveFIFO: [UInt8] = []
    private var transmitFIFO: [UInt8] = []
    private var incoming = [UInt8](repeating: 0, count: fifoDepth)
    /// reset leaves the transmitter empty, the event a pulse transmit
    /// interrupt reports
    private var pending = transmitPending
    private let setInterruptLine: (Bool) -> Void
    /// bytes on an unconnected line go nowhere, as on hardware
    var link: SerialLink?

    init(setInterruptLine: @escaping (Bool) -> Void) {
        self.setInterruptLine = setInterruptLine
    }

    private func register(_ offset: UInt32) -> UInt32 { registers[Int(offset / 4)] }

    /// the receiver takes bytes once the driver set interrupt or polling
    /// mode and asks for them through rts or automatic flow control
    private var receiving: Bool {
        register(Self.control) & 0x3 == 1 && register(Self.modemControl) & (Self.requestToSend | Self.autoFlowControl) != 0
    }

    func readRegister(at offset: UInt32) -> UInt32 {
        switch offset {
        case Self.status:
            var value = pending
            if !receiveFIFO.isEmpty { value |= Self.receiveReady }
            if transmitFIFO.isEmpty { value |= Self.transmitterEmpty }
            return value
        case Self.errorStatus:
            return 0
        case Self.fifoStatus:
            return Self.count(receiveFIFO.count, shift: 0, full: 8) | Self.count(transmitFIFO.count, shift: 4, full: 9)
        case Self.modemStatus:
            return 1
        case Self.receiveBuffer:
            guard !receiveFIFO.isEmpty else { return 0 }
            let byte = receiveFIFO.removeFirst()
            if receiveFIFO.isEmpty { service() }
            return UInt32(byte)
        default:
            return register(offset)
        }
    }

    private static func count(_ count: Int, shift: UInt32, full: UInt32) -> UInt32 {
        count >= fifoDepth ? 1 << full : UInt32(count) << shift
    }

    func writeRegister(_ value: UInt32, at offset: UInt32) {
        switch offset {
        case Self.status:
            // the handler acknowledges before it reads the fifo, and every
            // delivery raises the interrupt again
            pending &= ~(value & Self.pendingBits)
        case Self.fifoControl:
            if value & Self.resetReceiveFIFO != 0 { receiveFIFO.removeAll() }
            if value & Self.resetTransmitFIFO != 0 {
                transmitFIFO.removeAll()
                pending |= Self.transmitPending
            }
            registers[Int(offset / 4)] = value & ~(Self.resetReceiveFIFO | Self.resetTransmitFIFO)
        case Self.transmitHolding:
            if transmitFIFO.count < Self.fifoDepth { transmitFIFO.append(UInt8(truncatingIfNeeded: value)) }
        case Self.errorStatus, Self.fifoStatus, Self.modemStatus, Self.receiveBuffer:
            break
        default:
            registers[Int(offset / 4)] = value
        }
        service()
    }

    /// moves bytes between the fifos and the link and updates the interrupt
    /// line. runs on every access, and from the run loop when the link has
    /// bytes for the ios
    func service() {
        if !transmitFIFO.isEmpty {
            let sent = link.map { link in transmitFIFO.withUnsafeBytes { link.transmit($0) } } ?? transmitFIFO.count
            transmitFIFO.removeFirst(min(sent, transmitFIFO.count))
            if transmitFIFO.isEmpty { pending |= Self.transmitPending }
        }
        if receiving, let link, receiveFIFO.count < Self.fifoDepth {
            let room = Self.fifoDepth - receiveFIFO.count
            let received = incoming.withUnsafeMutableBytes { link.receive(into: UnsafeMutableRawBufferPointer(rebasing: $0[0..<room])) }
            if received > 0 {
                receiveFIFO.append(contentsOf: incoming[0..<received])
                pending |= Self.receiveTimeoutPending
            }
        }
        var enabled: UInt32 = 0
        let control = register(Self.control)
        if control & Self.receiveInterruptEnables != 0 { enabled |= 0x18 }
        if control & Self.transmitInterruptEnable != 0 { enabled |= Self.transmitPending }
        if control & Self.errorInterruptEnables != 0 { enabled |= 0x140 }
        setInterruptLine(pending & enabled != 0)
    }
}
