import XCTest
@testable import BrightonEngine

final class ButtonTimelineTests: XCTestCase {
    func testDoubleClickInOneInputBatch() {
        var pin = ButtonTimeline()
        for pressed in [true, false, true, false] {
            pin.enqueue(pressed: pressed, sent: 0, unitsPerSecond: 1000)
        }
        XCTAssertEqual(pin.takeDue(at: 100), true)
        for (time, pressed) in [(160, false), (220, true), (280, false)] {
            XCTAssertEqual(pin.deadline, UInt64(time))
            XCTAssertNil(pin.takeDue(at: UInt64(time - 1)))
            XCTAssertEqual(pin.takeDue(at: UInt64(time)), pressed)
        }
        XCTAssertEqual(pin.deadline, .max)
    }

    func testSlowGuestDoesNotCollapseReleaseAndPress() {
        var pin = ButtonTimeline()
        pin.enqueue(pressed: true, sent: 0, unitsPerSecond: 1000)
        XCTAssertEqual(pin.takeDue(at: 10), true)
        pin.enqueue(pressed: false, sent: 90_000_000, unitsPerSecond: 1000)
        pin.enqueue(pressed: true, sent: 115_000_000, unitsPerSecond: 1000)
        pin.enqueue(pressed: false, sent: 205_000_000, unitsPerSecond: 1000)
        XCTAssertEqual(pin.deadline, 100)
        XCTAssertEqual(pin.takeDue(at: 150), false)
        XCTAssertNil(pin.takeDue(at: 150))
        XCTAssertEqual(pin.takeDue(at: 210), true)
        XCTAssertEqual(pin.takeDue(at: 300), false)
    }

    func testHoldAndDuplicateInput() {
        var pin = ButtonTimeline()
        pin.enqueue(pressed: false, sent: 0, unitsPerSecond: 1000)
        XCTAssertNil(pin.takeDue(at: 0))
        pin.enqueue(pressed: true, sent: 0, unitsPerSecond: 1000)
        XCTAssertEqual(pin.takeDue(at: 0), true)
        pin.enqueue(pressed: true, sent: 2_000_000_000, unitsPerSecond: 1000)
        pin.enqueue(pressed: false, sent: 7_000_000_000, unitsPerSecond: 1000)
        XCTAssertEqual(pin.deadline, 3000)
        XCTAssertEqual(pin.takeDue(at: 3000), false)
        XCTAssertEqual(pin.deadline, .max)
    }
}
