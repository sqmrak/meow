import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonAudioTests: XCTestCase {
    func testRealIOSPreservesSystemSoundFrequencies() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_AUDIO_QUALITY_IOS"],
              let helper = ProcessInfo.processInfo.environment["BRIGHTON_AUDIO_QUALITY_PROBE"] else {
            throw XCTSkip("set BRIGHTON_AUDIO_QUALITY_IOS and BRIGHTON_AUDIO_QUALITY_PROBE for the signed stereo tone probe")
        }
        let directory = URL(fileURLWithPath: path), disk = directory.appendingPathComponent("disk.hfs")
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        try builder.remove("/System/Library/LaunchDaemons/dev.brighton.audioprobe.plist")
        try builder.installFile("/private/var/log/brighton-audio-quality.log", contents: [], owner: 0, group: 0, mode: 0o644)
        var caf: [UInt8] = Array("caff".utf8) + [0, 1, 0, 0] + Array("desc".utf8) + [0, 0, 0, 0, 0, 0, 0, 32]
        for shift in stride(from: 56, through: 0, by: -8) { caf.append(UInt8(truncatingIfNeeded: Double(44100).bitPattern >> shift)) }
        caf += Array("lpcm".utf8)
        for value: UInt32 in [2, 4, 1, 2, 16] {
            for shift in stride(from: 24, through: 0, by: -8) { caf.append(UInt8(truncatingIfNeeded: value >> shift)) }
        }
        caf += Array("data".utf8)
        for shift in stride(from: 56, through: 0, by: -8) { caf.append(UInt8(truncatingIfNeeded: UInt64(4 + 88200 * 4) >> shift)) }
        caf += [0, 0, 0, 0]
        for frame in 0..<88200 {
            for (frequency, amplitude) in [(1000.0, 12000.0), (500.0, 10000.0)] {
                let sample = UInt16(bitPattern: Int16(sin(2 * .pi * Double(frame) * frequency / 44100) * amplitude))
                caf.append(UInt8(truncatingIfNeeded: sample)); caf.append(UInt8(truncatingIfNeeded: sample >> 8))
            }
        }
        try builder.installFile("/usr/libexec/brighton-audio-quality.caf", contents: caf, owner: 0, group: 0, mode: 0o644)
        try builder.installFile("/usr/libexec/brighton_audio_quality", contents: Array(Data(contentsOf: URL(fileURLWithPath: helper))),
            owner: 0, group: 0, mode: 0o755)
        let job: [String: Any] = ["Label": "dev.brighton.audioquality", "RunAtLoad": true,
            "ProgramArguments": ["/usr/libexec/brighton_audio_quality"],
            "StandardOutPath": "/var/log/brighton-audio-quality.log", "StandardErrorPath": "/var/log/brighton-audio-quality.log"]
        try builder.installFile("/System/Library/LaunchDaemons/dev.brighton.audioquality.plist",
            contents: Array(PropertyListSerialization.data(fromPropertyList: job, format: .binary, options: 0)),
            owner: 0, group: 0, mode: 0o644)
        let staging = directory.appendingPathComponent("audio-quality-staging.hfs")
        try builder.write(to: staging, freeSpace: 8 << 20,
            maximumVolumeBytes: UInt64(try disk.resourceValues(forKeys: [.fileSizeKey]).fileSize!))
        try FileManager.default.removeItem(at: disk)
        try FileManager.default.moveItem(at: staging, to: disk)
        let session = try EmulationSession(kernel: Data(contentsOf: directory.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin")), rootFilesystem: disk, persistent: true, network: true)
        session.start()
        defer { session.stop() }
        var buffer = [Float](repeating: 0, count: 8192), pcm: [Float] = [], diagnostics = ""
        let deadline = Date().addingTimeInterval(100)
        while Date() < deadline {
            let received = buffer.withUnsafeMutableBufferPointer { session.audio.read(into: $0) }
            if received.count > 0 {
                XCTAssertEqual(received.rate, 44100)
                XCTAssertEqual(received.dropped, 0)
                pcm.append(contentsOf: buffer.prefix(received.count))
            }
            diagnostics += session.newDiagnostics()
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(session.stop().storageFlushed)
        try pcm.withUnsafeBytes { try Data($0).write(to: directory.appendingPathComponent("tone.f32")) }
        print(diagnostics)
        let result = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        let log = String(decoding: try result.contents(of: "/private/var/log/brighton-audio-quality.log"), as: UTF8.self)
        print(log)
        XCTAssertTrue(log.contains("start=0"), log)
        XCTAssertTrue(log.contains("completed=1"), log)
        let first = try XCTUnwrap(stride(from: 0, to: pcm.count, by: 2).first { abs(pcm[$0]) > 0.01 })
        let end = min(first + 32768, pcm.count) & ~1
        XCTAssertGreaterThan(end - first, 16000)
        // ios 6 system sounds mix stereo CAF to mono before the speaker I2S stream
        for channel in 0..<2 {
            let samples = stride(from: first + channel, to: end, by: 2).map { Double(pcm[$0]) }
            func amplitude(_ frequency: Double) -> Double {
                var real = 0.0, imaginary = 0.0
                for (index, sample) in samples.enumerated() {
                    let phase = 2 * .pi * frequency * Double(index) / 44100
                    real += sample * cos(phase)
                    imaginary += sample * sin(phase)
                }
                return 2 * hypot(real, imaginary) / Double(samples.count)
            }
            let lower = amplitude(500), upper = amplitude(1000), doubled = amplitude(2000)
            print("ios channel \(channel): 500 Hz=\(lower), 1000 Hz=\(upper), 2000 Hz=\(doubled)")
            XCTAssertGreaterThan(lower, 0.01)
            if session.device == .iPodTouch3 {
                // 7C145 system sounds use the right channel of a stereo CAF on the mono speaker route
                XCTAssertLessThan(upper, lower * 0.05)
            } else {
                XCTAssertGreaterThan(upper, 0.01)
                XCTAssertGreaterThan(lower, upper * 0.5)
            }
            XCTAssertLessThan(doubled, (session.device == .iPodTouch3 ? lower : upper) * 0.05)
        }
    }

    func testWaitRequiresStereoAndWakesOnProducer() {
        let queue = BrightonAudioBuffer()
        XCTAssertFalse(queue.wait(milliseconds: 0))
        queue.append([0.25], rate: 48000)
        XCTAssertFalse(queue.wait(milliseconds: 0))
        let ready = expectation(description: "stereo PCM ready")
        DispatchQueue.global().async {
            XCTAssertTrue(queue.wait(milliseconds: 250))
            ready.fulfill()
        }
        queue.append([-0.25], rate: 48000)
        wait(for: [ready], timeout: 1)
        XCTAssertTrue(queue.wait(milliseconds: 0))
        var output = [Float](repeating: 0, count: 2)
        XCTAssertEqual(output.withUnsafeMutableBufferPointer { queue.read(into: $0) }.count, 2)
        XCTAssertEqual(output, [0.25, -0.25])
        XCTAssertFalse(queue.wait(milliseconds: 1))
    }

    func testRealIOSPlaysCafAndEmitsVibrationPattern() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_AUDIO_IOS"],
              let helper = ProcessInfo.processInfo.environment["BRIGHTON_AUDIO_PROBE"] else {
            throw XCTSkip("set BRIGHTON_AUDIO_IOS to a disposable ios and BRIGHTON_AUDIO_PROBE to its signed armv7 probe")
        }
        let directory = URL(fileURLWithPath: path), disk = directory.appendingPathComponent("disk.hfs")
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        try builder.addFile("/usr/libexec/brighton_audio_probe", contents: Array(Data(contentsOf: URL(fileURLWithPath: helper))),
            owner: 0, group: 0, mode: 0o755, template: "/usr/libexec/brighton_trust")
        let job: [String: Any] = ["Label": "dev.brighton.audioprobe", "RunAtLoad": true,
            "ProgramArguments": ["/usr/libexec/brighton_audio_probe"],
            "StandardOutPath": "/var/log/brighton-audio-probe.log", "StandardErrorPath": "/var/log/brighton-audio-probe.log"]
        try builder.addFile("/System/Library/LaunchDaemons/dev.brighton.audioprobe.plist",
            contents: Array(PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)),
            owner: 0, group: 0, mode: 0o644, template: "/System/Library/LaunchDaemons/dev.brighton.trust.plist")
        let staging = directory.appendingPathComponent("audio-staging.hfs")
        try builder.write(to: staging, freeSpace: 8 << 20, maximumVolumeBytes: UInt64(try disk.resourceValues(forKeys: [.fileSizeKey]).fileSize!))
        try FileManager.default.removeItem(at: disk)
        try FileManager.default.moveItem(at: staging, to: disk)
        let session = try EmulationSession(kernel: Data(contentsOf: directory.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin")), rootFilesystem: disk, persistent: true, network: true)
        session.start()
        defer { session.stop() }
        var output = [Float](repeating: 0, count: 8192), nonzero = 0, vibrations: [BrightonVibration] = []
        var diagnostics = "", peak: Float = 0
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline {
            let received = output.withUnsafeMutableBufferPointer { session.audio.read(into: $0) }
            nonzero += output.prefix(received.count).filter { abs($0) > 0.0001 }.count
            peak = max(peak, output.prefix(received.count).map { abs($0) }.max() ?? 0)
            while let vibration = session.nextVibration() { vibrations.append(vibration) }
            diagnostics += session.newDiagnostics()
            Thread.sleep(forTimeInterval: 0.02)
        }
        let stopped = session.stop()
        XCTAssertTrue(stopped.storageFlushed)
        XCTAssertEqual(stopped.state, .stopped)
        print(diagnostics)
        let result = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        let log = String(decoding: try result.contents(of: "/private/var/log/brighton-audio-probe.log"), as: UTF8.self)
        print(log)
        print("ios nonzero PCM samples: \(nonzero), peak: \(peak), vibrations: \(vibrations)")
        XCTAssertTrue(log.contains("create=0"), log)
        XCTAssertTrue(log.contains("completed=1"), log)
        XCTAssertGreaterThan(nonzero, 100)
        XCTAssertGreaterThan(peak, 0.01)
        XCTAssertLessThanOrEqual(peak, 1)
        XCTAssertTrue(vibrations.contains(.pulse))
        XCTAssertTrue(vibrations.contains(BrightonVibration(durations: [200, 100, 50], amplitudes: [255, 0, 255])))
    }
    func testIOS3AudioClockChecksThe64BitRateAndFirmwareSignature() throws {
        let address = BrightonIOSAudio.ios3ClockAddress
        let ram = FlatPhysicalMemory(length: 4096, baseAddress: address & ~0xFFF)
        try ram.writeBytes(Data(BrightonIOSAudio.ios3Signature), at: address)
        let cpu = ARMv7CPU(memory: ram)
        cpu.cpsr.thumbState = true
        let controller = S5L8930XI2S()
        var diagnostics: [String] = []
        BrightonIOSAudio.install(on: cpu, controller: controller, device: .iPodTouch3, report: { diagnostics.append($0) })
        let hook = try XCTUnwrap(cpu.nativeFunctions[address])
        XCTAssertNil(cpu.nativeFunctions[BrightonIOSAudio.clockAddress])
        cpu.registers[2] = 44100
        cpu.registers[3] = 1
        XCTAssertFalse(hook(cpu))
        XCTAssertEqual(controller.sampleRate, 0)
        cpu.registers[3] = 0
        XCTAssertFalse(hook(cpu))
        XCTAssertEqual(controller.sampleRate, 44100)
        try ram.writeBytes(Data([0]), at: address)
        cpu.registers[2] = 48000
        XCTAssertFalse(hook(cpu))
        XCTAssertNil(cpu.nativeFunctions[address])
        XCTAssertEqual(controller.sampleRate, 44100)
        XCTAssertEqual(diagnostics, ["audio clock rate exceeds 32 bits", "audio clock hook rejected: code differs from 7C145"])
    }

    func testIPadAudioClockSignaturePortAndForceFlag() throws {
        let address = BrightonIOSAudio.ipadClockAddress
        let ram = FlatPhysicalMemory(length: 4096, baseAddress: address & ~0xFFF)
        try ram.writeBytes(Data(BrightonIOSAudio.ipadSignature), at: address)
        let cpu = ARMv7CPU(memory: ram)
        cpu.cpsr.thumbState = true
        let controller = S5L8930XI2S()
        var diagnostics: [String] = []
        BrightonIOSAudio.install(on: cpu, controller: controller, device: .iPad1, report: { diagnostics.append($0) })
        let hook = try XCTUnwrap(cpu.nativeFunctions[address])
        cpu.registers[1] = 1
        cpu.registers[2] = 48000
        XCTAssertFalse(hook(cpu))
        XCTAssertEqual(controller.sampleRate, 0)
        cpu.registers[1] = 0
        cpu.registers[3] = 1
        XCTAssertFalse(hook(cpu))
        XCTAssertEqual(controller.sampleRate, 48000)
        cpu.registers[2] = 0
        XCTAssertFalse(hook(cpu))
        XCTAssertEqual(controller.sampleRate, 48000)
        try ram.writeBytes(Data([0]), at: address)
        cpu.registers[2] = 44100
        XCTAssertFalse(hook(cpu))
        XCTAssertNil(cpu.nativeFunctions[address])
        XCTAssertEqual(controller.sampleRate, 48000)
        XCTAssertEqual(diagnostics, ["audio clock hook rejected: code differs from 9B206"])
    }

    func testFifoPacesStereoAndStopsIdleWithoutLosingPrefill() {
        let controller = S5L8930XI2S()
        var tick: UInt64 = 0
        controller.currentTick = { tick }
        var samples: [Float] = []
        controller.output = { samples += $0; XCTAssertEqual($1, 48000) }
        controller.setSampleRate(48000)
        for byte: UInt8 in [0, 0x80, 0xFF, 0x7F, 0, 0x40, 0, 0xC0] { controller.dmaPush(byte) }
        XCTAssertEqual(controller.dmaSpace, 1016)
        controller.writeRegister(4, at: 8)
        XCTAssertEqual(controller.readRegister(at: 0) & 2, 0)
        tick = 499
        controller.advance(toTick: tick)
        XCTAssertTrue(samples.isEmpty)
        tick = 1000
        controller.advance(toTick: tick)
        XCTAssertEqual(samples, [-1, 32767.0 / 32768, 0.5, -0.5])
        XCTAssertEqual(controller.dmaSpace, 1024)
        controller.writeRegister(0, at: 8)
        XCTAssertEqual(controller.readRegister(at: 0) & 2, 2)
        XCTAssertNil(controller.eventDeadlineTick)
    }

    func testSerialClockWidthDoesNotChangeSixteenBitStereoSamples() {
        for clocks: UInt32 in [0, 8, 16, 24] {
            let controller = S5L8930XI2S()
            var samples: [Float] = []
            controller.output = { samples += $0; XCTAssertEqual($1, 44100) }
            controller.setSampleRate(44100)
            controller.writeRegister(0x03100081 | clocks, at: 4)
            controller.writeRegister(6, at: 8)
            for byte: UInt8 in [0, 0x80, 0xff, 0x7f, 0, 0x40, 0, 0xc0] { controller.dmaPush(byte) }
            controller.advance(toTick: 1089)
            XCTAssertEqual(samples, [-1, 32767.0 / 32768, 0.5, -0.5], "TXCON clock bits \(clocks)")
            XCTAssertEqual(controller.dmaSpace, 1024)
        }
    }

    func testDmaTransfersFinishAfterAudioConsumesFifo() throws {
        for device in BrightonDevice.all {
            let ram = FlatPhysicalMemory(length: 0x10000)
            let cpu = ARMv7CPU(memory: ram)
            let platform = S5L8930XPlatform(cpu: cpu, device: device)
            let channel: UInt32 = device == .iPodTouch3 ? 0x87015000 : 0x8701A000
            let fifo: UInt32 = device == .iPodTouch3 ? 0x84500000 : 0x84500410
            let bus = SegmentedMemoryBus(regions: [ram] + platform.regions)
            try ram.writeBytes(Data(repeating: 0x40, count: 2048), at: 0x2000)
            for (offset, value): (UInt32, UInt32) in [(0, 0), (4, 0x103), (8, 0x2000), (12, 2048)] {
                try ram.writeWord32(value, at: 0x1000 + offset)
            }
            platform.i2s0.setSampleRate(48000)
            try bus.writeWord32(4, at: 0x84500408)
            try bus.writeWord32(fifo, at: channel + 8)
            try bus.writeWord32(2, at: channel + 4)
            try bus.writeWord32(0x1000, at: channel + 0x14)
            try bus.writeWord32(1 | 8, at: channel)
            XCTAssertEqual(try bus.readWord32(at: channel) & (1 << 19), 0)
            var received: [Float] = []
            platform.i2s0.output = { samples, _ in received += samples }
            platform.i2s0.advance(toTick: device == .iPodTouch3 ? 256000 : 128000)
            XCTAssertEqual(try bus.readWord32(at: channel) & (1 << 19), 1 << 19)
            platform.i2s0.advance(toTick: device == .iPodTouch3 ? 512000 : 256000)
            XCTAssertEqual(received.count, device == .iPodTouch3 ? 2048 : 1024)
            XCTAssertTrue(received.allSatisfy { $0 == Float(0x4040) / 32768 })
        }
    }

    func testMonoFifoDuplicatesSamplesWithoutDoublingTheirRate() {
        let controller = S5L8930XI2S(mono: true)
        var samples: [Float] = []
        controller.output = { pcm, rate in samples += pcm; XCTAssertEqual(rate, 48000) }
        controller.setSampleRate(48000)
        controller.writeRegister(4, at: 8)
        for byte: UInt8 in [0, 0x40, 0, 0xc0] { controller.dmaPush(byte) }
        controller.advance(toTick: 500)
        XCTAssertEqual(samples, [0.5, 0.5])
        XCTAssertEqual(controller.dmaSpace, 1022)
        controller.advance(toTick: 1000)
        XCTAssertEqual(samples, [0.5, 0.5, -0.5, -0.5])
        XCTAssertEqual(controller.dmaSpace, 1024)
        controller.writeRegister(0, at: 8)
        controller.advance(toTick: 2000)
        XCTAssertEqual(samples.count, 4)
    }

    func testWidePcmAndBoundedQueueReportDroppedSamples() {
        let controller = S5L8930XI2S()
        var received: [Float] = []
        controller.output = { samples, _ in received += samples }
        controller.setSampleRate(8000)
        controller.writeRegister(0x40, at: 4)
        controller.writeRegister(4, at: 8)
        controller.writeRegister(0x80000000, at: 0x10)
        controller.writeRegister(0x40000000, at: 0x10)
        controller.advance(toTick: 3000)
        XCTAssertEqual(received, [-1, 0.5])
        let queue = BrightonAudioBuffer()
        queue.append((0..<65538).map { Float($0) }, rate: 48000)
        var output = [Float](repeating: -1, count: 8)
        let result = output.withUnsafeMutableBufferPointer { queue.read(into: $0) }
        XCTAssertEqual(output, (2..<10).map { Float($0) })
        XCTAssertEqual(result.dropped, 2)
        XCTAssertEqual(result.count, 8)
        queue.append([0.25, -0.25], rate: 44100)
        let changed = output.withUnsafeMutableBufferPointer { queue.read(into: $0) }
        XCTAssertEqual(changed.rate, 44100)
        XCTAssertEqual(changed.count, 2)
        XCTAssertEqual(Array(output.prefix(2)), [0.25, -0.25])
    }

    func testPausedDmaKeepsCurrentCommandAddressAndResidual() throws {
        let ram = FlatPhysicalMemory(length: 0x10000)
        let controller = S5L8930XI2S()
        let dma = S5L8930XCDMA(memory: { ram }, setInterruptLine: { _, _ in })
        dma.attach(controller, dataRegister: 0x84500410)
        controller.dmaRequest = { dma.pumpPeripherals() }
        controller.setSampleRate(48000)
        controller.writeRegister(4, at: 8)
        for (descriptor, next, buffer, command): (UInt32, UInt32, UInt32, UInt32) in
            [(0x1000, 0x1020, 0x2000, 3), (0x1020, 0x1040, 0x5000, 0x103)] {
            try ram.writeWord32(next, at: descriptor)
            try ram.writeWord32(command, at: descriptor + 4)
            try ram.writeWord32(buffer, at: descriptor + 8)
            try ram.writeWord32(4096, at: descriptor + 12)
        }
        dma.writeRegister(2, at: 0x1A004)
        dma.writeRegister(0x84500410, at: 0x1A008)
        dma.writeRegister(0x1000, at: 0x1A014)
        dma.writeRegister(9, at: 0x1A000)
        XCTAssertEqual(dma.readRegister(at: 0x1A010), 0x2400)
        XCTAssertEqual(dma.readRegister(at: 0x1A00C), 3072)
        controller.advance(toTick: 400000)
        XCTAssertEqual(dma.readRegister(at: 0x1A014), 0x1020)
        let address = dma.readRegister(at: 0x1A010), residual = dma.readRegister(at: 0x1A00C)
        XCTAssertEqual(address, 0x5080)
        dma.writeRegister(dma.readRegister(at: 0x1A000) | 4, at: 0x1A000)
        XCTAssertEqual(dma.readRegister(at: 0x1A010), address)
        XCTAssertEqual(dma.readRegister(at: 0x1A00C), residual)
        dma.writeRegister(2, at: 0x1A000)
        XCTAssertEqual(dma.readRegister(at: 0x1A010), address)
        XCTAssertEqual(dma.readRegister(at: 0x1A014), 0x1020)
    }
}
