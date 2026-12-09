import Foundation

final class S5L8930XI2S: MMIODevice, DMAEndpoint {
    static let windowLength: UInt32 = 0xC00
    static let controlChannelIdle: UInt32 = 1 << 1
    static let transmitData: UInt32 = 0x10
    private static let fifoCapacity = 1024
    private var registers = [UInt32](repeating: 0, count: Int(windowLength / 4))
    private var fifo = [UInt8](repeating: 0, count: fifoCapacity)
    private var head = 0, count = 0
    private let mono: Bool

    init(mono: Bool = false) { self.mono = mono }
    private var lastTick: UInt64 = 0, fractionalFrames: UInt64 = 0
    private(set) var sampleRate: UInt32 = 0
    var currentTick: () -> UInt64 = { 0 }
    var dmaRequest: (() -> Void)?
    var scheduleChanged: (() -> Void)?
    var output: (([Float], UInt32) -> Void)?
    var report: ((String) -> Void)?
    private var running: Bool { registers[2] & 4 != 0 }
    // TXCON bits 3:4 select serial clocks, bits 5:6 select PCM sample width
    private var sampleBytes: Int { registers[1] & 0x60 == 0 ? 2 : 4 }
    var eventDeadlineTick: UInt64? { running && sampleRate != 0 ? lastTick + 24000 : nil }
    var dmaSpace: Int { Self.fifoCapacity - count }
    var dmaAvailable: Int { 0 }
    func dmaPop() -> UInt8 { preconditionFailure("i2s transmit fifo cannot supply capture data") }

    func dmaPush(_ byte: UInt8) {
        guard count < Self.fifoCapacity else { report?("i2s transmit fifo overflow"); return }
        fifo[(head + count) % Self.fifoCapacity] = byte
        count += 1
    }

    func setSampleRate(_ rate: UInt32) {
        guard (8000...192000).contains(rate) else { report?("i2s unsupported sample rate \(rate)"); return }
        advance(toTick: currentTick())
        sampleRate = rate
        fractionalFrames = 0
        lastTick = currentTick()
        scheduleChanged?()
        report?("i2s sample rate \(rate) Hz")
    }

    func readRegister(at offset: UInt32) -> UInt32 {
        let value = registers[Int(offset / 4)]
        // AppleSamsungI2S polls CLKCON bit 1 after stopping both channels
        return offset == 0 && !running && registers[0x34 / 4] & 4 == 0 ? value | Self.controlChannelIdle : value
    }

    func writeRegister(_ value: UInt32, at offset: UInt32) {
        if offset == Self.transmitData {
            let width = sampleBytes
            for byte in 0..<width { dmaPush(UInt8(truncatingIfNeeded: value >> (byte * 8))) }
            return
        }
        if offset == 4 || offset == 8 { advance(toTick: currentTick()) }
        registers[Int(offset / 4)] = value
        if offset == 8 {
            if !running { head = 0; count = 0 }
            fractionalFrames = 0
            lastTick = currentTick()
            report?(String(format: "i2s TXCOM=%08x TXCON=%08x", value, registers[1]))
            dmaRequest?()
            scheduleChanged?()
        }
    }

    func advance(toTick tick: UInt64) {
        guard tick >= lastTick else { lastTick = tick; fractionalFrames = 0; return }
        let elapsed = tick - lastTick
        lastTick = tick
        guard running, sampleRate != 0 else { return }
        let numerator = min(elapsed, 24_000_000) * UInt64(sampleRate) + fractionalFrames
        var frames = Int(numerator / 24_000_000)
        fractionalFrames = numerator % 24_000_000
        let width = sampleBytes, channels = mono ? 1 : 2
        var samples: [Float] = []
        samples.reserveCapacity(min(frames, 1024) * 2)
        while frames > 0 {
            if count < width * channels { dmaRequest?() }
            guard count >= width * channels else { break }
            for _ in 0..<channels {
                var word: UInt32 = 0
                for byte in 0..<width {
                    word |= UInt32(fifo[head]) << (byte * 8)
                    head = (head + 1) % Self.fifoCapacity
                    count -= 1
                }
                // 20/24-bit DMA samples occupy high-aligned 32-bit words
                let sample = width == 2 ? Float(Int16(bitPattern: UInt16(word))) / 32768
                    : Float(Int32(bitPattern: word)) / 2147483648
                samples.append(sample)
                if mono { samples.append(sample) }
            }
            frames -= 1
            if samples.count == 2048 { output?(samples, sampleRate); samples.removeAll(keepingCapacity: true) }
        }
        if !samples.isEmpty { output?(samples, sampleRate) }
        dmaRequest?()
    }
}
