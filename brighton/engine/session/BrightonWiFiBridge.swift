import Foundation

// requests belong to one ios address space and one running session
final class BrightonWiFiBridge {
    static let size = 2272
    static let control: UInt32 = 0xC000_B701
    private struct Request {
        let owner: UInt64
        let operation: UInt32
        let deadline: Double
        var reply: [UInt8]?
    }
    private let lock = NSLock()
    private var nextID: UInt32 = 0
    private var requests: [UInt32: Request] = [:]
    private var outgoing: [[UInt8]] = []
    private var state = [UInt8](repeating: 0, count: size)

    private var host: BrightonHostNetwork?

    init(hostLink: Bool = false) {
        Self.put(1, in: &state, at: 0); Self.put(1, in: &state, at: 4)
        if hostLink {
            let backend = BrightonHostNetwork()
            host = backend
            state = backend.state
        }
    }

    static func word(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 |
            UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }
    static func put(_ value: UInt32, in bytes: inout [UInt8], at offset: Int) {
        for i in 0..<4 { bytes[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
    }
    static func valid(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == size, word(bytes, 0) == 1, (1...6).contains(word(bytes, 4)),
              word(bytes, 16) & ~3 == 0, word(bytes, 20) <= 32, word(bytes, 24) <= 64,
              word(bytes, 28) == 0 else { return false }
        for i in 0..<Int(word(bytes, 20)) {
            let offset = 96 + i * 68
            guard word(bytes, offset) <= 3, word(bytes, offset + 12) <= 32,
                  bytes[(offset + 48)..<(offset + 68)].contains(0) else { return false }
        }
        return true
    }
    func next() -> [UInt8]? {
        lock.lock(); defer { lock.unlock() }
        expire()
        guard !outgoing.isEmpty else { return nil }
        return outgoing.removeFirst()
    }
    func reply(_ bytes: [UInt8]) -> Bool {
        guard Self.valid(bytes) else { return false }
        lock.lock(); defer { lock.unlock() }
        expire()
        guard host == nil else { return false }
        let id = Self.word(bytes, 8), operation = Self.word(bytes, 4)
        if operation == 1 && id == 0 {
            guard Self.word(bytes, 12) == 0, Self.word(bytes, 20) <= 1,
                  Self.word(bytes, 24) == 0 else { return false }
            state = bytes
            return true
        }
        guard var request = requests[id], request.operation == operation,
              request.reply == nil, Self.word(bytes, 12) != 1, Self.word(bytes, 24) == 0 else { return false }
        request.reply = bytes
        requests[id] = request
        return true
    }
    private func expire() {
        let now = ProcessInfo.processInfo.systemUptime
        for (id, request) in requests where request.deadline < now {
            requests[id] = nil
            outgoing.removeAll { Self.word($0, 8) == id }
            if host == nil && outgoing.count < 32 {
                var cancel = [UInt8](repeating: 0, count: Self.size)
                Self.put(1, in: &cancel, at: 0); Self.put(5, in: &cancel, at: 4); Self.put(id, in: &cancel, at: 8)
                outgoing.append(cancel)
            }
        }
    }
    func exchange(_ bytes: [UInt8], owner: UInt64) -> [UInt8]? {
        guard Self.valid(bytes) else { return nil }
        lock.lock(); defer { lock.unlock() }
        expire()
        let operation = Self.word(bytes, 4), id = Self.word(bytes, 8)
        var response = bytes
        Self.put(0, in: &response, at: 12)
        switch operation {
        case 1: return state
        case 2, 3, 6:
            guard id == 0, requests.count < 16, outgoing.count < 32, nextID < UInt32.max else {
                Self.put(UInt32(bitPattern: -16), in: &response, at: 12)
                return response
            }
            if operation == 3 && (Self.word(bytes, 20) != 1 || Self.word(bytes, 108) == 0) { return nil }
            nextID += 1
            Self.put(nextID, in: &response, at: 8)
            Self.put(1, in: &response, at: 12)
            requests[nextID] = Request(owner: owner, operation: operation, deadline: ProcessInfo.processInfo.systemUptime + 110)
            if var backend = host {
                var request = bytes
                Self.put(nextID, in: &request, at: 8)
                let completed = backend.complete(request)
                host = backend
                state = backend.state
                requests[nextID]?.reply = completed
            } else { outgoing.append(response) }
        case 4:
            guard let request = requests[id], request.owner == owner else { return nil }
            if let reply = request.reply { requests[id] = nil; return reply }
            Self.put(1, in: &response, at: 12)
        case 5:
            guard let request = requests[id], request.owner == owner else { return nil }
            requests[id] = nil
            outgoing.removeAll { Self.word($0, 8) == id }
            if host == nil && outgoing.count < 32 { outgoing.append(response) }
        default: return nil
        }
        // credentials leave the guest only with the association request
        response.replaceSubrange(32..<96, with: repeatElement(UInt8(0), count: 64))
        Self.put(0, in: &response, at: 24)
        return response
    }
}
