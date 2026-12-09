import XCTest
@testable import BrightonEngine

final class BrightonWiFiBridgeTests: XCTestCase {
    private func message(_ operation: UInt32, id: UInt32 = 0) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: BrightonWiFiBridge.size)
        BrightonWiFiBridge.put(1, in: &bytes, at: 0)
        BrightonWiFiBridge.put(operation, in: &bytes, at: 4)
        BrightonWiFiBridge.put(id, in: &bytes, at: 8)
        return bytes
    }
    func testHostLinkNeedsNoAndroidWiFiAndKeepsRequestsOwned() throws {
        let bridge = BrightonWiFiBridge(hostLink: true)
        let state = try XCTUnwrap(bridge.exchange(message(1), owner: 1))
        XCTAssertEqual(BrightonWiFiBridge.word(state, 16), 3)
        XCTAssertEqual(BrightonWiFiBridge.word(state, 20), 1)
        XCTAssertEqual(String(decoding: state[112..<120], as: UTF8.self), "Brighton")
        XCTAssertFalse(bridge.reply(message(1)))
        let scan = try XCTUnwrap(bridge.exchange(message(2), owner: 1))
        let id = BrightonWiFiBridge.word(scan, 8)
        XCTAssertEqual(BrightonWiFiBridge.word(scan, 12), 1)
        XCTAssertNil(bridge.next())
        XCTAssertNil(bridge.exchange(message(4, id: id), owner: 2))
        let completed = try XCTUnwrap(bridge.exchange(message(4, id: id), owner: 1))
        XCTAssertEqual(BrightonWiFiBridge.word(completed, 12), 0)
        XCTAssertEqual(BrightonWiFiBridge.word(completed, 20), 1)
        XCTAssertNil(bridge.exchange(message(4, id: id), owner: 1))
        let off = try XCTUnwrap(bridge.exchange(message(6), owner: 1))
        _ = bridge.exchange(message(4, id: BrightonWiFiBridge.word(off, 8)), owner: 1)
        XCTAssertEqual(BrightonWiFiBridge.word(try XCTUnwrap(bridge.exchange(message(1), owner: 1)), 16), 0)
        let second = BrightonWiFiBridge(hostLink: true)
        XCTAssertEqual(BrightonWiFiBridge.word(try XCTUnwrap(second.exchange(message(1), owner: 1)), 16), 3)
    }

    func testHostAssociationRejectsForeignNetworksAndCredentials() throws {
        let bridge = BrightonWiFiBridge(hostLink: true)
        func complete(_ request: [UInt8]) throws -> [UInt8] {
            let pending = try XCTUnwrap(bridge.exchange(request, owner: 1))
            return try XCTUnwrap(bridge.exchange(message(4, id: BrightonWiFiBridge.word(pending, 8)), owner: 1))
        }
        var associate = message(3)
        BrightonWiFiBridge.put(1, in: &associate, at: 20)
        BrightonWiFiBridge.put(8, in: &associate, at: 108)
        associate.replaceSubrange(112..<120, with: "Brighton".utf8)
        XCTAssertEqual(BrightonWiFiBridge.word(try complete(associate), 12), 0)
        var foreign = associate
        foreign[112] = 0x41
        XCTAssertEqual(Int32(bitPattern: BrightonWiFiBridge.word(try complete(foreign), 12)), -22)
        BrightonWiFiBridge.put(8, in: &associate, at: 24)
        associate.replaceSubrange(32..<40, with: "password".utf8)
        let refused = try complete(associate)
        XCTAssertEqual(Int32(bitPattern: BrightonWiFiBridge.word(refused, 12)), -22)
        XCTAssertEqual(BrightonWiFiBridge.word(refused, 24), 0)
        XCTAssertEqual(Array(refused[32..<96]), [UInt8](repeating: 0, count: 64))
        _ = try complete(message(6))
        XCTAssertEqual(BrightonWiFiBridge.word(try complete(message(2)), 20), 0)
        var on = message(6)
        BrightonWiFiBridge.put(1, in: &on, at: 16)
        XCTAssertEqual(BrightonWiFiBridge.word(try complete(on), 16), 3)
    }

    func testPendingOwnershipAndOneCompletion() throws {
        let bridge = BrightonWiFiBridge()
        let pending = try XCTUnwrap(bridge.exchange(message(2), owner: 7))
        let id = BrightonWiFiBridge.word(pending, 8)
        XCTAssertNotEqual(id, 0)
        XCTAssertEqual(BrightonWiFiBridge.word(pending, 12), 1)
        XCTAssertNil(bridge.exchange(message(4, id: id), owner: 8))
        var reply = try XCTUnwrap(bridge.next())
        BrightonWiFiBridge.put(0, in: &reply, at: 12)
        XCTAssertTrue(bridge.reply(reply))
        XCTAssertFalse(bridge.reply(reply))
        XCTAssertEqual(bridge.exchange(message(4, id: id), owner: 7), reply)
        XCTAssertNil(bridge.exchange(message(4, id: id), owner: 7))
        XCTAssertNil(bridge.next())
    }
    func testCredentialsOnlyReachTheAssociationRequest() throws {
        let bridge = BrightonWiFiBridge()
        var request = message(3)
        BrightonWiFiBridge.put(1, in: &request, at: 20)
        BrightonWiFiBridge.put(32, in: &request, at: 108)
        BrightonWiFiBridge.put(64, in: &request, at: 24)
        request.replaceSubrange(32..<96, with: repeatElement(0x41, count: 64))
        let pending = try XCTUnwrap(bridge.exchange(request, owner: 1))
        XCTAssertEqual(Array(pending[32..<96]), [UInt8](repeating: 0, count: 64))
        let outgoing = try XCTUnwrap(bridge.next())
        XCTAssertEqual(Array(outgoing[32..<96]), [UInt8](repeating: 0x41, count: 64))
        XCTAssertFalse(bridge.reply(outgoing))
        let id = BrightonWiFiBridge.word(pending, 8)
        XCTAssertNotNil(bridge.exchange(message(5, id: id), owner: 1))
        XCTAssertNil(bridge.exchange(message(4, id: id), owner: 1))
        XCTAssertFalse(bridge.reply(outgoing))
    }
    func testBoundsReservedBitsAndCapacity() throws {
        for (offset, value) in [(0, UInt32(2)), (4, 0), (16, 4), (20, 33), (24, 65), (28, 1)] {
            var bytes = message(2)
            BrightonWiFiBridge.put(value, in: &bytes, at: offset)
            XCTAssertFalse(BrightonWiFiBridge.valid(bytes))
        }
        var network = message(2)
        BrightonWiFiBridge.put(1, in: &network, at: 20)
        BrightonWiFiBridge.put(33, in: &network, at: 108)
        XCTAssertFalse(BrightonWiFiBridge.valid(network))
        BrightonWiFiBridge.put(32, in: &network, at: 108)
        XCTAssertTrue(BrightonWiFiBridge.valid(network))
        network.replaceSubrange(144..<164, with: repeatElement(0x41, count: 20))
        XCTAssertFalse(BrightonWiFiBridge.valid(network))
        XCTAssertFalse(BrightonWiFiBridge.valid(Array(network.dropLast())))
        let bridge = BrightonWiFiBridge()
        for _ in 0..<16 { XCTAssertEqual(BrightonWiFiBridge.word(try XCTUnwrap(bridge.exchange(message(2), owner: 1)), 12), 1) }
        XCTAssertEqual(Int32(bitPattern: BrightonWiFiBridge.word(try XCTUnwrap(bridge.exchange(message(2), owner: 1)), 12)), -16)
    }
    func testStateAndStaleSessionAreIndependent() throws {
        let first = BrightonWiFiBridge(), second = BrightonWiFiBridge()
        var state = message(1)
        BrightonWiFiBridge.put(3, in: &state, at: 16)
        BrightonWiFiBridge.put(1, in: &state, at: 20)
        XCTAssertTrue(first.reply(state))
        XCTAssertEqual(first.exchange(message(1), owner: 5), state)
        XCTAssertEqual(BrightonWiFiBridge.word(try XCTUnwrap(second.exchange(message(1), owner: 5)), 16), 0)
        var reply = try XCTUnwrap(first.exchange(message(2), owner: 1))
        BrightonWiFiBridge.put(0, in: &reply, at: 12)
        XCTAssertFalse(second.reply(reply))
    }
}
