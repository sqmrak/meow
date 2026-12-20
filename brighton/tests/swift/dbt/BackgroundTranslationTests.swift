import Foundation
import XCTest
@testable import BrightonEngine

final class BackgroundTranslationTests: XCTestCase {
    private var previousAsync = false
    private var previousRecording = false
    private var previousMeasuring = false

    override func setUp() {
        super.setUp()
        previousAsync = DBTEngine.asyncTranslation
        previousRecording = DBTEngine.recordBlocks
        previousMeasuring = DBTEngine.measureTranslation
        DBTEngine.asyncTranslation = true
        DBTEngine.recordBlocks = false
        DBTEngine.measureTranslation = true
    }

    override func tearDown() {
        DBTEngine.asyncTranslation = previousAsync
        DBTEngine.recordBlocks = previousRecording
        DBTEngine.measureTranslation = previousMeasuring
        super.tearDown()
    }

    private func settings() -> TranslationSettings {
        TranslationSettings(stopAddresses: [], snippets: [:], dispatchWord: 0x10,
                            dispatchLinkWord: 0x20, exitWord: 0x30, interpretWord: 0x40, refillThunks: [])
    }

    private func request(page: Data, settings: TranslationSettings? = nil) -> TranslationRequest {
        TranslationRequest(key: 0x0000_0001_0000_0000, virtual: 0, thumb: false, page: page,
                           epoch: 0, generation: 0, settings: settings ?? self.settings())
    }

    private func page() -> Data {
        var words = [UInt32](repeating: 0, count: 1024)
        words[0] = UInt32(0xE3A0_0001).littleEndian // mov r0, #1
        words[1] = UInt32(0xEAFF_FFFE).littleEndian // b to itself
        return words.withUnsafeBytes { Data($0) }
    }

    private func compile(_ request: TranslationRequest) -> TranslatedBlock? {
        request.page.withUnsafeBytes {
            DBTEngine.makeBlock(virtual: request.virtual, thumb: request.thumb, page: $0.baseAddress!,
                                settings: request.settings)
        }
    }

    func testSnapshotOutlivesGuestBufferAndIgnoresLaterGuestWrites() throws {
        let bytes = page()
        let guest = UnsafeMutableRawPointer.allocate(byteCount: bytes.count, alignment: 4)
        bytes.withUnsafeBytes { guest.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        let work = request(page: Data(bytes: guest, count: bytes.count))
        let expected = try XCTUnwrap(compile(work))
        let entered = expectation(description: "worker holds the snapshot")
        let release = DispatchSemaphore(value: 0)
        let queue = TranslationQueue { request in
            entered.fulfill()
            guard release.wait(timeout: .now() + 10) == .success else {
                XCTFail("snapshot worker was not released")
                return nil
            }
            return self.compile(request)
        }
        defer { release.signal(); queue.shutdown() }
        queue.submit(work)
        wait(for: [entered], timeout: 5)
        guest.storeBytes(of: UInt32(0xE3A0_0002).littleEndian, as: UInt32.self)
        guest.deallocate()
        release.signal()
        queue.waitUntilIdle()
        let result = try XCTUnwrap(queue.takeResults().first)
        XCTAssertEqual(try XCTUnwrap(result.block).words, expected.words)
        XCTAssertEqual(queue.pending, 0)
        XCTAssertFalse(queue.hasResults)
    }

    func testSpeculationRunsOnTheWorkerAndReadyResultsAreConsumedOnce() throws {
        let caller = Thread.current
        let work = request(page: page())
        var calls = 0
        let queue = TranslationQueue { request in
            XCTAssertFalse(Thread.current === caller)
            calls += 1
            return self.compile(request)
        }
        defer { queue.shutdown() }
        XCTAssertNil(queue.takeReady(matching: work))
        XCTAssertEqual(queue.pending, 0)
        queue.submit(work)
        queue.waitUntilIdle()
        let first = try XCTUnwrap(queue.takeReady(matching: work))
        XCTAssertNotNil(first.block)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(queue.pending, 0)
        queue.submit(work)
        queue.waitUntilIdle()
        XCTAssertTrue(queue.hasResults)
        let reused = try XCTUnwrap(queue.takeReady(matching: work))
        XCTAssertEqual(reused.block?.words, first.block?.words)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(queue.pending, 0)
        XCTAssertFalse(queue.hasResults)
        XCTAssertNil(queue.takeReady(matching: work))
    }

    func testDemandDoesNotWaitForSpeculationBeingCompiled() throws {
        let work = request(page: page())
        let entered = expectation(description: "speculative compilation began")
        let release = DispatchSemaphore(value: 0)
        var calls = 0
        let queue = TranslationQueue { request in
            calls += 1
            entered.fulfill()
            guard release.wait(timeout: .now() + 10) == .success else {
                XCTFail("speculative worker was not released")
                return nil
            }
            return self.compile(request)
        }
        defer { release.signal(); queue.shutdown() }
        queue.submit(work)
        wait(for: [entered], timeout: 5)
        XCTAssertNil(queue.takeReady(matching: work))
        XCTAssertNil(queue.takeReady(matching: work))
        XCTAssertEqual(queue.pending, 1)
        release.signal()
        queue.waitUntilIdle()
        let done = try XCTUnwrap(queue.takeReady(matching: work))
        XCTAssertNotNil(done.block)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(queue.pending, 0)
        XCTAssertTrue(queue.takeResults().isEmpty)
    }

    func testChangedSnapshotEpochGenerationAndSettingsAreSeparateRequests() throws {
        let original = request(page: page())
        var changedPage = original.page
        changedPage[0] = 2
        let changed = [
            request(page: changedPage, settings: original.settings),
            TranslationRequest(key: original.key, virtual: 0, thumb: false, page: original.page,
                               epoch: 1, generation: 0, settings: original.settings),
            TranslationRequest(key: original.key, virtual: 0, thumb: false, page: original.page,
                               epoch: 0, generation: 1, settings: original.settings),
            request(page: original.page)
        ]
        for work in changed {
            var calls = 0
            let queue = TranslationQueue { request in
                calls += 1
                return self.compile(request)
            }
            queue.submit(original)
            queue.waitUntilIdle()
            XCTAssertNil(queue.takeReady(matching: work))
            XCTAssertTrue(queue.hasResults)
            XCTAssertEqual(queue.pending, 1)
            queue.submit(work)
            queue.waitUntilIdle()
            let done = try XCTUnwrap(queue.takeReady(matching: work))
            XCTAssertNotNil(done.block)
            XCTAssertEqual(calls, 2)
            XCTAssertTrue(queue.hasResults)
            XCTAssertEqual(queue.pending, 1)
            let first = try XCTUnwrap(queue.takeReady(matching: original))
            XCTAssertEqual(first.request.epoch, 0)
            XCTAssertEqual(queue.pending, 0)
            XCTAssertFalse(queue.hasResults)
            queue.shutdown()
        }
    }

    func testShutdownWaitsForAnActiveCompilerAndCanBeCalledAgain() throws {
        let entered = expectation(description: "compiler began before shutdown")
        let completed = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let queue = TranslationQueue { request in
            entered.fulfill()
            guard release.wait(timeout: .now() + 10) == .success else {
                XCTFail("shutdown worker was not released")
                return nil
            }
            let block = self.compile(request)
            completed.signal()
            return block
        }
        queue.submit(request(page: page()))
        wait(for: [entered], timeout: 5)
        DispatchQueue.global().async { release.signal() }
        queue.shutdown()
        XCTAssertEqual(completed.wait(timeout: .now()), .success)
        XCTAssertNotNil(queue.takeResults().first?.block)
        queue.shutdown()
    }

    func testQueuedCancellationLeavesActiveCompilationAlone() throws {
        let active = request(page: page())
        let queued = TranslationRequest(key: active.key | 4, virtual: 4, thumb: false, page: active.page,
                                        epoch: 0, generation: 0, settings: active.settings)
        let entered = expectation(description: "active request began")
        let release = DispatchSemaphore(value: 0)
        let queue = TranslationQueue { request in
            XCTAssertEqual(request.key, active.key)
            entered.fulfill()
            guard release.wait(timeout: .now() + 10) == .success else {
                XCTFail("active worker was not released")
                return nil
            }
            return self.compile(request)
        }
        defer { release.signal(); queue.shutdown() }
        queue.submit(active)
        wait(for: [entered], timeout: 5)
        queue.submit(queued)
        XCTAssertEqual(queue.cancelQueued(key: queued.key), 1)
        XCTAssertEqual(queue.cancelQueued(key: queued.key), 0)
        XCTAssertEqual(queue.cancelQueued(key: active.key), 0)
        XCTAssertEqual(queue.pending, 1)
        release.signal()
        queue.waitUntilIdle()
        XCTAssertEqual(queue.takeResults().map { $0.request.key }, [active.key])
        XCTAssertEqual(queue.pending, 0)
    }

    private func engine() throws -> (FlatPhysicalMemory, ARMv7CPU, DBTEngine) {
        let memory = FlatPhysicalMemory(length: 65536)
        try memory.writeWord32(0xEA00_0000, at: 0) // b to 8
        try memory.writeWord32(0xE3A0_0001, at: 8) // mov r0, #1
        try memory.writeWord32(0xEAFF_FFFE, at: 12)
        let cpu = ARMv7CPU(memory: memory)
        cpu.reset()
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
        cpu.cpsr.rawValue = 0xD3
        let dbt = try XCTUnwrap(DBTEngine(cpu: cpu))
        cpu.dbt = dbt
        _ = dbt.run(budget: 1)
        XCTAssertEqual(cpu.registers.pc, 8)
        XCTAssertEqual(dbt.statistics.blocksTranslated, 1)
        XCTAssertEqual(dbt.statistics.asyncRequests, 1)
        return (memory, cpu, dbt)
    }

    func testFinishedSpeculationUsesExecutableMemoryOnlyOnDemand() throws {
        let (_, cpu, dbt) = try engine()
        let translated = dbt.statistics.blocksTranslated
        let nativeBytes = dbt.statistics.codeBytes
        dbt.finishTranslations()
        XCTAssertEqual(dbt.statistics.asyncInstalled, 0)
        XCTAssertEqual(dbt.statistics.asyncDropped, 0)
        XCTAssertEqual(dbt.statistics.blocksTranslated, translated)
        XCTAssertEqual(dbt.statistics.codeBytes, nativeBytes)
        _ = dbt.run(budget: 2)
        XCTAssertEqual(cpu.registers[0], 1)
        XCTAssertEqual(dbt.statistics.blocksTranslated, translated + 1)
        XCTAssertGreaterThan(dbt.statistics.codeBytes, nativeBytes)
        XCTAssertEqual(dbt.statistics.asyncInstalled, 1)
    }

    func testUnusedPreparedBlocksStayBoundedAndDoNotEnterTheExecutableCache() throws {
        let memory = FlatPhysicalMemory(length: 65536)
        for index in 0..<80 {
            let source = UInt32(index * 16)
            try memory.writeWord32(0xEA00_0000, at: source)
            try memory.writeWord32(0xEAFF_FFFE, at: source + 8)
        }
        let cpu = ARMv7CPU(memory: memory)
        cpu.reset()
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
        let dbt = try XCTUnwrap(DBTEngine(cpu: cpu))
        cpu.dbt = dbt
        defer { withExtendedLifetime(cpu) {} }
        for index in 0..<80 {
            cpu.registers.pc = UInt32(index * 16)
            _ = dbt.run(budget: 1)
            dbt.finishTranslations()
        }
        XCTAssertEqual(dbt.statistics.blocksTranslated, 80)
        XCTAssertEqual(dbt.statistics.asyncRequests, 80)
        XCTAssertEqual(dbt.statistics.asyncInstalled, 0)
        XCTAssertGreaterThanOrEqual(dbt.statistics.asyncDropped, 16)
    }

    func testPreparedSnapshotIsCheckedAgainOnDemand() throws {
        let (memory, cpu, dbt) = try engine()
        dbt.finishTranslations()
        XCTAssertEqual(dbt.statistics.asyncDropped, 0)
        try memory.writeWord32(0xE3A0_0002, at: 8)
        _ = dbt.run(budget: 2)
        XCTAssertEqual(cpu.registers[0], 2)
        XCTAssertEqual(dbt.statistics.asyncInstalled, 0)
        XCTAssertEqual(dbt.statistics.asyncDropped, 1)
    }

    func testPreparedResultsAreDiscardedAfterInvalidationSettingsChangeOrFlush() throws {
        for invalidate in [0, 1, 2] {
            let (_, cpu, dbt) = try engine()
            defer { withExtendedLifetime(cpu) {} }
            dbt.finishTranslations()
            switch invalidate {
            case 0: dbt.codeWasWritten(physicalPage: 0)
            case 1: dbt.setStopAddresses([8])
            default: dbt.flush()
            }
            XCTAssertEqual(dbt.statistics.asyncDropped, 1)
            XCTAssertEqual(dbt.statistics.asyncInstalled, 0)
            XCTAssertEqual(dbt.statistics.blocksTranslated, 1)
        }
    }

    func testPageInvalidationDropsFinishedOrInFlightSpeculation() throws {
        let (_, cpu, dbt) = try engine()
        defer { withExtendedLifetime(cpu) {} }
        dbt.codeWasWritten(physicalPage: 0)
        XCTAssertEqual(dbt.statistics.invalidatedBlocks, 1)
        dbt.codeWasWritten(physicalPage: 0)
        XCTAssertEqual(dbt.statistics.invalidatedBlocks, 1)
        dbt.finishTranslations()
        XCTAssertEqual(dbt.statistics.asyncDropped, 1)
        XCTAssertEqual(dbt.statistics.blocksTranslated, 1)
    }

    func testGuestBytesChangedOutsideTheCPURejectTheSnapshot() throws {
        let (memory, cpu, dbt) = try engine()
        try memory.writeWord32(0xE3A0_0002, at: 8)
        dbt.finishTranslations()
        XCTAssertEqual(dbt.statistics.asyncDropped, 1)
        XCTAssertEqual(dbt.statistics.blocksTranslated, 1)
        _ = dbt.run(budget: 2)
        XCTAssertEqual(cpu.registers[0], 2)
    }

    func testChangedStopAddressesRejectOldSettings() throws {
        let (_, cpu, dbt) = try engine()
        defer { withExtendedLifetime(cpu) {} }
        dbt.setStopAddresses([8])
        dbt.finishTranslations()
        XCTAssertEqual(dbt.statistics.asyncDropped, 1)
        XCTAssertEqual(dbt.statistics.blocksTranslated, 1)
    }

    func testFlushRejectsPreviousGeneration() throws {
        let (_, cpu, dbt) = try engine()
        dbt.flush()
        dbt.finishTranslations()
        XCTAssertEqual(dbt.statistics.asyncDropped, 1)
        XCTAssertEqual(dbt.statistics.blocksTranslated, 1)
        _ = dbt.run(budget: 2)
        XCTAssertEqual(cpu.registers[0], 1)
        XCTAssertGreaterThan(dbt.statistics.blocksTranslated, 1)
    }
}
