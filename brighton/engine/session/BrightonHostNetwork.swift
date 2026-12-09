import Foundation

// en0 describes the same host IP link on every guest, it does not control host radios
struct BrightonHostNetwork {
    private var powered = true
    private var connected = true

    var state: [UInt8] {
        var bytes = [UInt8](repeating: 0, count: BrightonWiFiBridge.size)
        BrightonWiFiBridge.put(1, in: &bytes, at: 0)
        BrightonWiFiBridge.put(1, in: &bytes, at: 4)
        BrightonWiFiBridge.put((powered ? 1 : 0) | (connected ? 2 : 0), in: &bytes, at: 16)
        if connected {
            BrightonWiFiBridge.put(1, in: &bytes, at: 20)
            bytes.replaceSubrange(96..<164, with: Self.network)
        }
        return bytes
    }

    private static let network: [UInt8] = {
        var bytes = [UInt8](repeating: 0, count: 68)
        BrightonWiFiBridge.put(UInt32(bitPattern: -30), in: &bytes, at: 4)
        BrightonWiFiBridge.put(2412, in: &bytes, at: 8)
        BrightonWiFiBridge.put(8, in: &bytes, at: 12)
        bytes.replaceSubrange(16..<24, with: "Brighton".utf8)
        bytes.replaceSubrange(48..<65, with: "02:00:00:00:00:01".utf8)
        return bytes
    }()

    mutating func complete(_ request: [UInt8]) -> [UInt8] {
        let operation = BrightonWiFiBridge.word(request, 4)
        var status: Int32 = 0
        switch operation {
        case 2: break
        case 3:
            let length = BrightonWiFiBridge.word(request, 108)
            let ssid = Array(request[112..<144].prefix(Int(length)))
            if !powered { status = -100 }
            else if ssid != Array("Brighton".utf8) || BrightonWiFiBridge.word(request, 96) != 0 || BrightonWiFiBridge.word(request, 24) != 0 {
                status = -22
            } else { connected = true }
        case 6:
            powered = BrightonWiFiBridge.word(request, 16) & 1 != 0
            connected = powered
        default: status = -95
        }
        var response = state
        BrightonWiFiBridge.put(operation, in: &response, at: 4)
        BrightonWiFiBridge.put(BrightonWiFiBridge.word(request, 8), in: &response, at: 8)
        BrightonWiFiBridge.put(UInt32(bitPattern: status), in: &response, at: 12)
        if operation == 2 && powered {
            BrightonWiFiBridge.put(1, in: &response, at: 20)
            response.replaceSubrange(96..<164, with: Self.network)
        }
        return response
    }
}
