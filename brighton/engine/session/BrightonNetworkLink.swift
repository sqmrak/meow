import Foundation
#if canImport(BrightonNet)
import BrightonNet
#endif

enum BrightonNetworkError: Error, CustomStringConvertible {
    case unavailable(status: Int32, reason: String)
    case forward(status: Int32, reason: String)

    var description: String {
        switch self {
        case .unavailable(let status, let reason): return "ios network unavailable (\(status)): \(reason)"
        case .forward(let status, let reason): return "ios port forward failed (\(status)): \(reason)"
        }
    }
}

/// the host end of uart2, where ios-tools/brighton_netd sends slip framed
/// ipv4. core/net owns the sockets and its own thread
final class BrightonNetworkLink: SerialLink {
    private final class Waker {
        let wake: () -> Void
        init(_ wake: @escaping () -> Void) { self.wake = wake }
    }

    private let net: OpaquePointer
    private let waker: Unmanaged<Waker>

    /// wake runs on the network thread when bytes for the ios arrive on an
    /// empty link
    init(flags: UInt32 = 0, wake: @escaping () -> Void) throws {
        let waker = Unmanaged.passRetained(Waker(wake))
        var created: OpaquePointer?
        var error = [CChar](repeating: 0, count: 256)
        let status = brighton_net_create(&created, flags, { context in
            guard let context else { return }
            Unmanaged<Waker>.fromOpaque(context).takeUnretainedValue().wake()
        }, waker.toOpaque(), &error, error.count)
        guard Int(status) == Int(BRIGHTON_NET_OK), let created else {
            waker.release()
            throw BrightonNetworkError.unavailable(status: status, reason: String(cString: error))
        }
        net = created
        self.waker = waker
    }

    deinit {
        // joins the network thread, so no wake can follow the release
        brighton_net_destroy(net)
        waker.release()
    }

    func transmit(_ bytes: UnsafeRawBufferPointer) -> Int {
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return 0 }
        return brighton_net_write(net, base.assumingMemoryBound(to: UInt8.self), bytes.count)
    }

    func receive(into buffer: UnsafeMutableRawBufferPointer) -> Int {
        guard let base = buffer.baseAddress, !buffer.isEmpty else { return 0 }
        return brighton_net_read(net, base.assumingMemoryBound(to: UInt8.self), buffer.count)
    }

    /// a tcp port on this host that reaches `iosPort` in the ios. it
    /// listens on loopback unless `lan` is set, and closes with the link
    func openForward(hostPort: UInt16, iosPort: UInt16, lan: Bool) throws -> UInt16 {
        var bound: UInt16 = 0
        var error = [CChar](repeating: 0, count: 256)
        let flags = lan ? UInt32(BRIGHTON_NET_FORWARD_ANY) : 0
        let status = brighton_net_forward_open(net, flags, hostPort, iosPort, &bound, &error, error.count)
        guard Int(status) == Int(BRIGHTON_NET_OK) else {
            throw BrightonNetworkError.forward(status: status, reason: String(cString: error))
        }
        return bound
    }

    var statistics: brighton_net_stats {
        var stats = brighton_net_stats()
        brighton_net_get_stats(net, &stats)
        return stats
    }
}
