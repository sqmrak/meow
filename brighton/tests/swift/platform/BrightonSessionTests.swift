import XCTest
@testable import BrightonEngine

private final class BrightonCleanupCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    func value() -> Int { lock.lock(); defer { lock.unlock() }; return count }
}
private let cleanupCounter = BrightonCleanupCounter()

final class BrightonSessionTests: XCTestCase {
    private var directory: URL!
    private var disk: URL { directory.appendingPathComponent("disk.hfs") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 4096).write(to: disk)
        try kernel().write(to: directory.appendingPathComponent("kernel.macho"))
        try tree().write(to: directory.appendingPathComponent("tree.bin"))
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func word(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private func tree(_ device: BrightonDevice = .iPodTouch4) -> Data {
        let model = Data((device.identifier + "\0").utf8)
        var name = Data(repeating: 0, count: 32)
        name.replaceSubrange(0..<5, with: "model".utf8)
        return word(1) + word(0) + name + word(UInt32(model.count)) + model + Data(count: (4 - model.count % 4) % 4)
    }

    private func kernel(_ device: BrightonDevice = .iPodTouch4, howto: UInt8 = 8) -> Data {
        let payload = word(0xE3A01000 | UInt32(howto)) + word(0xE51FF004) + word(device.kernelVirtualBase + 0x1DF6E8)
        let threadSize = 8 + 8 + 17 * 4
        let payloadOffset = 28 + 56 + threadSize + 24
        var segment = word(1) + word(56) + Data(repeating: 0, count: 16)
        segment += word(device.kernelVirtualBase + 0x1000) + word(UInt32(payload.count))
        segment += word(UInt32(payloadOffset)) + word(UInt32(payload.count))
        segment += word(7) + word(7) + word(0) + word(0)
        var thread = word(5) + word(UInt32(threadSize)) + word(1) + word(17)
        for _ in 0..<15 { thread += word(0) }
        thread += word(device.kernelVirtualBase + 0x1000) + word(0)
        let symbolsOffset = payloadOffset + payload.count
        let strings = Data("\0_boot\0".utf8)
        let symtab = word(2) + word(24) + word(UInt32(symbolsOffset)) + word(1) + word(UInt32(symbolsOffset + 12)) + word(UInt32(strings.count))
        let symbol = word(1) + Data([0x0F, 1, 0, 0]) + word(device.kernelVirtualBase + 0x1DF6E8)
        let header = word(0xFEEDFACE) + word(12) + word(0) + word(2) + word(3) + word(UInt32(56 + threadSize + 24)) + word(0)
        return header + segment + thread + symtab + payload + symbol + strings
    }

    private func session(persistent: Bool = false) throws -> EmulationSession {
        try EmulationSession(kernel: kernel(), deviceTree: tree(),
            rootFilesystem: disk, persistent: persistent)
    }

    private func create(error: inout [CChar], memoryMiB: UInt32? = nil) -> UInt64 {
        let kernelPath = directory.appendingPathComponent("kernel.macho").path
        let treePath = directory.appendingPathComponent("tree.bin").path
        return kernelPath.withCString { kernel in
            treePath.withCString { tree in
                disk.path.withCString { diskBytes in
                    error.withUnsafeMutableBufferPointer { buffer in
                        if let memoryMiB {
                            return brighton_session_create_with_memory(kernel, kernelPath.utf8.count, tree, treePath.utf8.count,
                                diskBytes, disk.path.utf8.count, 1, memoryMiB, buffer.baseAddress, buffer.count)
                        }
                        return brighton_session_create(kernel, kernelPath.utf8.count, tree, treePath.utf8.count,
                            diskBytes, disk.path.utf8.count, 1, buffer.baseAddress, buffer.count)
                    }
                }
            }
        }
    }

    func testPacingForgivesLagWithoutAnAnimationBurst() throws {
        let session = try session()
        let millisecond = S5L8930XPlatform.instructionsPerTimebaseTick * 24_000
        let start: UInt64 = 1_000_000_000
        XCTAssertEqual(session.paceLimit(now: start), 0)
        session.cpu.retiredInstructionCount = millisecond
        let virtual = session.cpu.virtualTime
        // a slow host pins the clock here, it must not grant 250 ms of WFI skips
        XCTAssertEqual(session.paceLimit(now: start + 1_000_000_000), virtual)
        // the report counts each pin once with the lag it dropped, 1 s of host time less the 1 ms the ios ran
        XCTAssertEqual(session.workTiming.forgivenLags, 1)
        XCTAssertEqual(session.workTiming.forgivenLagNanoseconds, 999_000_000)
        XCTAssertEqual(session.paceLimit(now: start + 1_000_000_000), virtual)
        XCTAssertEqual(session.paceLimit(now: start + 1_010_000_000), virtual + 10 * millisecond)
        XCTAssertEqual(session.workTiming.forgivenLags, 1)
        XCTAssertEqual(session.paceLimit(now: start + 2_000_000_000), virtual)
        XCTAssertEqual(session.workTiming.forgivenLags, 2)
    }

    func testPacingUsesElapsedTimeWithinTheLagBound() throws {
        let session = try session()
        let millisecond = S5L8930XPlatform.instructionsPerTimebaseTick * 24_000
        let start: UInt64 = 1_000_000_000
        XCTAssertEqual(session.paceLimit(now: start), 0)
        session.cpu.retiredInstructionCount = millisecond
        XCTAssertEqual(session.paceLimit(now: start + 100_000_000), 100 * millisecond)
        XCTAssertEqual(session.paceLimit(now: start + 100_000_000), 100 * millisecond)
        XCTAssertEqual(session.paceLimit(now: start + 200_000_000), 200 * millisecond)
        XCTAssertEqual(session.workTiming.forgivenLags, 0)
        XCTAssertEqual(session.workTiming.forgivenLagNanoseconds, 0)
    }

    func testFrameRateAndAudioWaitControlBoundaries() throws {
        var error = [CChar](repeating: 0, count: 512)
        let token = create(error: &error, memoryMiB: 256)
        XCTAssertNotEqual(token, 0, String(cString: error))
        defer { XCTAssertEqual(brighton_session_destroy(token), 0) }
        for rate: Int32 in [15, 30, 60] { XCTAssertEqual(brighton_session_set_frame_rate(token, rate), 0) }
        for rate: Int32 in [-1, 0, 31, .max] { XCTAssertEqual(brighton_session_set_frame_rate(token, rate), -1) }
        XCTAssertEqual(brighton_session_wait_audio(token, 0), 0)
        XCTAssertEqual(brighton_session_wait_audio(token, -1), -1)
        XCTAssertEqual(brighton_session_wait_audio(token, 251), -1)
        XCTAssertEqual(brighton_session_wait_audio(token + 1, 0), -2)
    }

    func testDevicePanelControlsFrameCapacityAndTouchBounds() throws {
        for device in [BrightonDevice.iPodTouch4, .iPad1] {
            try checkPanel(device, kernelData: kernel(device))
        }
        var width: Int32 = 99
        XCTAssertEqual(brighton_session_display_size(0, &width, nil), -1)
        XCTAssertEqual(width, 0)
    }

    func testIOS3PanelControlsFrameCapacityAndTouchBounds() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_KERNEL_7C145"] else {
            throw XCTSkip("set BRIGHTON_KERNEL_7C145 to the prepared kernel.macho")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertEqual(BrightonBlockDisk.profile(for: data)?.name, "7C145")
        try checkPanel(.iPodTouch3, kernelData: data)
    }

    func testIOS3RejectsRAMThatWrapsTheKernelMap() throws {
        XCTAssertEqual(BrightonDevice.iPodTouch3.preferredRAMBytes, 256 << 20)
        XCTAssertThrowsError(try EmulationSession(kernel: kernel(.iPodTouch3), deviceTree: tree(.iPodTouch3),
            rootFilesystem: disk, ramBytes: 1024 << 20)) { error in
            guard case IOSMemoryLayout.ConfigurationError.kernelAddressOverflow = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        for bytes in [256, 512, 768] {
            XCTAssertNoThrow(try IOSMemoryLayout.validateRAMSize(bytes << 20, kernelVirtualBase: 0xC000_0000))
        }
    }

    private func checkPanel(_ device: BrightonDevice, kernelData: Data) throws {
        try kernelData.write(to: directory.appendingPathComponent("kernel.macho"))
        try tree(device).write(to: directory.appendingPathComponent("tree.bin"))
        var error = [CChar](repeating: 0, count: 512)
        let token = create(error: &error, memoryMiB: device == .iPodTouch3 ? nil : 256)
        XCTAssertNotEqual(token, 0, String(cString: error))
        var width: Int32 = -1, height: Int32 = -1
        XCTAssertEqual(brighton_session_display_size(token, &width, &height), 0)
        XCTAssertEqual(Int(width), device.panelWidth)
        XCTAssertEqual(Int(height), device.panelHeight)
        XCTAssertEqual(brighton_session_input(token, 0, 0, Double(width - 1), Double(height - 1), 0), -5)
        XCTAssertEqual(brighton_session_input(token, 0, 0, Double(width), 0, 0), -1)
        XCTAssertEqual(brighton_session_input(token, 0, 0, 0, Double(height), 0), -1)
        var pixels = [UInt8](repeating: 0xAB, count: Int(device.framebufferSize) + 4)
        XCTAssertEqual(pixels.withUnsafeMutableBufferPointer { brighton_session_frame(token, $0.baseAddress, $0.count - 5) }, -4)
        XCTAssertTrue(pixels.allSatisfy { $0 == 0xAB })
        XCTAssertEqual(pixels.withUnsafeMutableBufferPointer { brighton_session_frame(token, $0.baseAddress, $0.count) }, 0)
        XCTAssertEqual(Array(pixels.suffix(4)), [0xAB, 0xAB, 0xAB, 0xAB])
        XCTAssertEqual(brighton_session_destroy(token), 0)
        XCTAssertEqual(brighton_session_display_size(token, &width, &height), -2)
        XCTAssertEqual(width, 0)
        XCTAssertEqual(height, 0)
    }

    func testUnknownDeviceDoesNotDefaultToIPod() throws {
        var unknown = tree(.iPad1)
        unknown.replaceSubrange(try XCTUnwrap(unknown.range(of: Data("iPad1,1".utf8))), with: "iPad2,1".utf8)
        XCTAssertNil(BrightonDevice.identify(deviceTree: unknown))
        XCTAssertThrowsError(try EmulationSession(kernel: kernel(), deviceTree: unknown, rootFilesystem: disk)) { error in
            guard case EmulationSession.SessionError.unknownDevice = error else { return XCTFail("unexpected error: \(error)") }
        }
    }

    func testMemoryCreationABIValidatesSizesAndPreservesDiskOnFailure() throws {
        var error = [CChar](repeating: 0, count: 4096)
        let original = try Data(contentsOf: disk)
        for mib: UInt32 in [0, 255, 257, 2048, .max] {
            XCTAssertEqual(create(error: &error, memoryMiB: mib), 0)
            XCTAssertTrue(String(cString: error).contains("ios RAM"))
            XCTAssertEqual(try Data(contentsOf: disk), original)
        }
        for mib: UInt32 in [256, 512, 768, 1024] {
            let token = create(error: &error, memoryMiB: mib)
            XCTAssertNotEqual(token, 0, String(cString: error))
            XCTAssertEqual(brighton_session_start(token), 0)
            XCTAssertEqual(brighton_session_destroy(token), 0)
        }
    }

    func testIOSThreadRunsMachOAndReportsShutdown() throws {
        let session = try session()
        let finished = expectation(description: "ios shutdown")
        session.onFinish = { state in
            XCTAssertEqual(state, .shutDown)
            finished.fulfill()
        }
        session.start()
        wait(for: [finished], timeout: 10)
        let snapshot = session.snapshot()
        XCTAssertEqual(snapshot.state, .shutDown)
        XCTAssertEqual(snapshot.retiredInstructions, 2)
        XCTAssertTrue(session.stop().storageFlushed)
    }

    func testEmergencyRebootReportsPanicAndNormalRebootReportsRestart() throws {
        for paniced: UInt32 in [0, 1] {
            let session = try EmulationSession(kernel: kernel(howto: 0), deviceTree: tree(), rootFilesystem: disk)
            session.cpu.registers[0] = paniced
            let finished = expectation(description: "ios boot")
            session.onFinish = { _ in finished.fulfill() }
            session.start()
            wait(for: [finished], timeout: 10)
            let result = session.stop()
            XCTAssertTrue(result.storageFlushed)
            if paniced == 0 {
                XCTAssertEqual(result.state, .restarting)
            } else if case .panicked(let reason) = result.state {
                XCTAssertTrue(reason.contains("paniced=1"))
            } else {
                XCTFail("unexpected emergency reboot state: \(result.state)")
            }
        }
    }

    func testStopBeforeStartFlushesMappedDiskAndSealsSession() throws {
        let session = try session(persistent: true)
        try session.memoryBus.writeByte(0x5A, at: IOSMemoryLayout.externalDiskBase)
        XCTAssertEqual(session.stop().state, .stopped)
        XCTAssertEqual(try Data(contentsOf: disk)[0], 0x5A)
        session.start()
        XCTAssertEqual(session.snapshot().state, .stopped)
    }

    func testKernelMessagesAreIncrementalAndValidateRingBounds() throws {
        let session = try session()
        let header: UInt32 = 0x40080000
        let buffer: UInt32 = 0x40090000
        try session.memoryBus.writeWord32(0x63061, at: header)
        try session.memoryBus.writeWord32(4096, at: header + 4)
        try session.memoryBus.writeWord32(3, at: header + 8)
        try session.memoryBus.writeWord32(0x80090000, at: header + 16)
        for (index, byte) in "abc".utf8.enumerated() { try session.memoryBus.writeByte(byte, at: buffer + UInt32(index)) }
        XCTAssertEqual(session.newKernelMessages(), "abc")
        XCTAssertEqual(session.newKernelMessages(), "")
        try session.memoryBus.writeByte(100, at: buffer + 3)
        try session.memoryBus.writeWord32(4, at: header + 8)
        XCTAssertEqual(session.newKernelMessages(), "d")
        try session.memoryBus.writeWord32(4096, at: header + 8)
        XCTAssertEqual(session.newKernelMessages(), "")
        XCTAssertTrue(session.stop().storageFlushed)
    }

    func testKernelMessagesABIRejectsStaleTokensAndInvalidCapacity() throws {
        var output = [CChar](repeating: 42, count: 32)
        XCTAssertEqual(output.withUnsafeMutableBufferPointer { brighton_session_messages(0, $0.baseAddress, $0.count) }, -2)
        XCTAssertEqual(output[0], 0)
        XCTAssertEqual(brighton_session_messages(0, nil, 32), -1)
        XCTAssertEqual(output.withUnsafeMutableBufferPointer { brighton_session_messages(0, $0.baseAddress, 1) }, -1)
    }

    func testZeroLengthDiskIsRejected() throws {
        try Data().write(to: disk)
        XCTAssertThrowsError(try session()) { error in
            guard case EmulationSession.SessionError.invalidDiskSize(0) = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testIPadSavesNORWhileTheGuestIsRunning() throws {
        var loopingKernel = kernel(.iPad1)
        let entry = 28 + 56 + (8 + 8 + 17 * 4) + 24
        loopingKernel.replaceSubrange(entry..<entry + 4, with: word(0xEAFF_FFFE))
        let session = try EmulationSession(kernel: loopingKernel, deviceTree: tree(.iPad1),
                                           rootFilesystem: disk, persistent: true)
        let flash = try XCTUnwrap(session.platform.norFlash)
        func send(_ bytes: [UInt8]) {
            flash.chipSelectChanged(true)
            for byte in bytes { _ = flash.exchange(byte) }
            flash.chipSelectChanged(false)
        }
        send([0x50])
        send([0x01, 0x00])
        send([0x06])
        send([0x02, 0x0F, 0xA0, 0x00, 0x42])
        XCTAssertTrue(flash.dirty)
        session.start()
        defer { session.stop() }

        let nor = disk.appendingPathExtension("nor")
        let stored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: nor.path)
        }, object: nil)
        wait(for: [stored], timeout: 5)
        XCTAssertEqual(session.snapshot().state, .running)
        let contents = try Data(contentsOf: nor)
        XCTAssertEqual(contents.count, SST25VF080BFlash.size)
        XCTAssertEqual(contents[0xFA000], 0x42)
    }

    func testIPadRejectsBrokenPersistentNOR() throws {
        let nor = disk.appendingPathExtension("nor")
        try Data([0]).write(to: nor)
        XCTAssertThrowsError(try EmulationSession(kernel: kernel(), deviceTree: tree(.iPad1), rootFilesystem: disk, persistent: true)) { error in
            guard case EmulationSession.SessionError.invalidNORSize(1) = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: nor), Data([0]))
        let oversized = try FileHandle(forWritingTo: nor)
        try oversized.truncate(atOffset: 2 << 30)
        try oversized.close()
        XCTAssertThrowsError(try EmulationSession(kernel: kernel(), deviceTree: tree(.iPad1), rootFilesystem: disk, persistent: true)) { error in
            guard case EmulationSession.SessionError.invalidNORSize(2 << 30) = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        try FileManager.default.removeItem(at: nor)
        try FileManager.default.createDirectory(at: nor, withIntermediateDirectories: false)
        XCTAssertThrowsError(try EmulationSession(kernel: kernel(), deviceTree: tree(.iPad1), rootFilesystem: disk, persistent: true))
        try FileManager.default.removeItem(at: nor)
        let session = try EmulationSession(kernel: kernel(), deviceTree: tree(.iPad1), rootFilesystem: disk, persistent: true)
        XCTAssertEqual(session.platform.norFlash?.storage, [UInt8](repeating: 0xFF, count: SST25VF080BFlash.size))
    }

    func testMalformedTreeIsRejectedBeforePatching() {
        var malformed = Data(count: 8)
        malformed.writeUInt32LE(1, at: 0)
        XCTAssertThrowsError(try EmulationSession(kernel: kernel(), deviceTree: malformed, rootFilesystem: disk)) { error in
            guard case KernelBootstrap.PreparationError.invalidDeviceTree = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testControlInterfaceRejectsStaleTokensAndDuplicateSessions() throws {
        var error = [CChar](repeating: 0, count: 512)
        let token = create(error: &error)
        XCTAssertNotEqual(token, 0)
        guard token != 0 else { return XCTFail(String(cString: error)) }
        defer { XCTAssertEqual(brighton_session_destroy(token), 0) }
        XCTAssertEqual(create(error: &error), 0)
        XCTAssertTrue(String(cString: error).contains("already owns"))
        XCTAssertEqual(brighton_session_start(token + 1), -2)
        XCTAssertEqual(brighton_session_start(token), 0)
        XCTAssertEqual(brighton_session_start(token), -5)
        XCTAssertEqual(brighton_session_stop(token), 0)
        XCTAssertEqual(brighton_session_start(token), -5)
        var state: Int32 = -1, jit: Int32 = -1
        var retired: UInt64 = 99, time: UInt64 = 99
        XCTAssertEqual(brighton_session_snapshot(token + 1, &state, &retired, &time, &jit), -2)
        XCTAssertEqual(state, 1)
        XCTAssertEqual(retired, 0)
        XCTAssertEqual(time, 0)
        XCTAssertEqual(jit, 0)
    }

    func testDestroyedTokensCannotReachTheNextSession() throws {
        var error = [CChar](repeating: 0, count: 512)
        let first = create(error: &error)
        XCTAssertNotEqual(first, 0)
        XCTAssertEqual(brighton_session_destroy(first), 0)
        let second = create(error: &error)
        XCTAssertNotEqual(second, 0)
        defer { XCTAssertEqual(brighton_session_destroy(second), 0) }
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(brighton_session_stop(first), -2)
    }

    func testControlBuffersAndInputAreValidated() {
        var state: Int32 = -1
        XCTAssertEqual(brighton_session_snapshot(0, &state, nil, nil, nil), -1)
        XCTAssertEqual(state, 1)
        var pixels: [UInt8] = [0xAB, 0xCD]
        XCTAssertEqual(pixels.withUnsafeMutableBufferPointer { brighton_session_frame(0, $0.baseAddress, $0.count) }, -4)
        XCTAssertEqual(pixels, [0xAB, 0xCD])
        XCTAssertEqual(brighton_session_input(0, 0, 0, .nan, 1, 0), -1)
        XCTAssertEqual(brighton_session_input(0, 0, 16, 1, 1, 0), -1)
        XCTAssertEqual(brighton_session_input(0, 99, 0, 1, 1, 0), -1)
        XCTAssertEqual(brighton_session_input(0, 3, 0, 0, 0, 2), -1)
    }

    func testMalformedKernelCreationLeavesNoSession() throws {
        try Data([0, 1, 2]).write(to: directory.appendingPathComponent("kernel.macho"))
        var error = [CChar](repeating: 0, count: 512)
        XCTAssertEqual(create(error: &error), 0)
        XCTAssertFalse(String(cString: error).isEmpty)
        try kernel().write(to: directory.appendingPathComponent("kernel.macho"))
        let token = create(error: &error)
        XCTAssertNotEqual(token, 0)
        XCTAssertEqual(brighton_session_destroy(token), 0)
    }
}
