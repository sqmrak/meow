import XCTest
@testable import BrightonEngine

final class WorkTimingTests: XCTestCase {
    func testWorkReportsExcludePacingAndAwaiting() {
        var timing = BrightonWorkTiming(now: 0)
        timing.waited(6, pacing: true)
        XCTAssertEqual(timing.finish(elapsed: 10, waited: 6, now: 10, target: 10, suspended: false), 4)
        timing.waited(8, pacing: false)
        XCTAssertNil(timing.finish(elapsed: 10, waited: 8, now: 20, target: 10, suspended: true))
        XCTAssertEqual(timing.busyNanoseconds, 6)
        XCTAssertEqual(timing.pacingNanoseconds, 6)
        XCTAssertEqual(timing.awaitingNanoseconds, 8)
        XCTAssertEqual(timing.idleNanoseconds, 14)
        XCTAssertEqual(timing.finish(elapsed: 10, waited: 0, now: 30, target: 10, suspended: false), 10)
    }

    func testShortChunksAccumulateOneReportPerHostPeriod() {
        var timing = BrightonWorkTiming(now: 100)
        XCTAssertNil(timing.finish(elapsed: 3, waited: 0, now: 103, target: 10, suspended: false))
        XCTAssertNil(timing.finish(elapsed: 4, waited: 2, now: 107, target: 10, suspended: false))
        XCTAssertEqual(timing.finish(elapsed: 3, waited: 0, now: 110, target: 10, suspended: false), 8)
        XCTAssertNil(timing.finish(elapsed: 1, waited: 0, now: 111, target: 20, suspended: false))
        XCTAssertEqual(timing.finish(elapsed: 19, waited: 0, now: 130, target: 20, suspended: false), 20)
    }

    func testZeroWorkAndOversizedWaitNeverCreateNegativeReport() {
        var timing = BrightonWorkTiming(now: 0)
        XCTAssertNil(timing.finish(elapsed: 10, waited: 11, now: 10, target: 10, suspended: false))
        XCTAssertEqual(timing.busyNanoseconds, 0)
        XCTAssertNil(timing.finish(elapsed: 0, waited: 0, now: 20, target: 10, suspended: false))
    }
}
