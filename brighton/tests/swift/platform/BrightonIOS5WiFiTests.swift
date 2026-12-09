import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonIOS5WiFiTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    func testToolsUseTheIOS5LoaderAndRejectMalformedCommands() throws {
        for (name, library) in [("brighton_netd_ios5.bin", false), ("brighton_wifi_ios5.dylib", true)] {
            let bytes = Array(try Data(contentsOf: root.appendingPathComponent("ios-tools/prebuilt/" + name)))
            XCTAssertNoThrow(try BrightonIOS5Network.validate(bytes, library: library))
            XCTAssertThrowsError(try BrightonIOS5Network.validate(Array(bytes.prefix(128)), library: library))
            var malformed = bytes
            BrightonWiFiBridge.put(UInt32.max, in: &malformed, at: 32)
            XCTAssertThrowsError(try BrightonIOS5Network.validate(malformed, library: library))
            malformed = bytes
            BrightonWiFiBridge.put(0x8000_0028, in: &malformed, at: 28)
            XCTAssertThrowsError(try BrightonIOS5Network.validate(malformed, library: library))
        }
    }
    func testPrivateControlWorksAcrossPagesAndLeavesRealIoctlAlone() throws {
        let ram = FlatPhysicalMemory(length: 0x6000)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 0x6000)
        let code: UInt32 = 0x1000, pointer: UInt32 = 0x2F80
        try ram.writeBytes(Data(BrightonIOS5WiFi.ioctlSignature), at: code)
        let bridge = BrightonWiFiBridge(), call = BrightonIOSCall(cpu: cpu)
        BrightonIOS5WiFi.install(on: cpu, slide: code &- BrightonIOS5WiFi.ioctlAddress, iosCall: call, bridge: bridge) { if !$0.contains("shared cache slide") { XCTFail($0) } }
        let hook = try XCTUnwrap(cpu.nativeFunctions[code])
        var bytes = [UInt8](repeating: 0, count: BrightonWiFiBridge.size)
        BrightonWiFiBridge.put(1, in: &bytes, at: 0)
        BrightonWiFiBridge.put(2, in: &bytes, at: 4)
        try ram.writeBytes(Data(bytes), at: pointer)
        cpu.cpsr.thumbState = true
        cpu.registers[0] = UInt32.max
        cpu.registers[1] = BrightonWiFiBridge.control
        cpu.registers[2] = pointer
        XCTAssertTrue(hook(cpu))
        XCTAssertEqual(try ram.readWord32(at: pointer + 12), 1)
        XCTAssertNotNil(bridge.next())
        cpu.registers[0] = 4
        XCTAssertFalse(hook(cpu))
        cpu.registers[0] = UInt32.max
        cpu.registers[1] = 0xC028_6938
        XCTAssertFalse(hook(cpu))
    }

    // opt-in: native MobileWiFi and the guest driver talk to deterministic host fixtures
    func testGuestFrameworkScanAndAssociation() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_WIFI_IPAD"] else {
            throw XCTSkip("set BRIGHTON_WIFI_IPAD to a prepared 9B206 disk and run tests/ios/build_wifi_probe.sh .build/wifi-guest/probe")
        }
        let original = URL(fileURLWithPath: path)
        let directory = root.appendingPathComponent(".build/wifi-guest-run-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let disk = directory.appendingPathComponent("disk.hfs")
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: original.appendingPathComponent("disk.hfs"))))
        let daemon = Array(try Data(contentsOf: root.appendingPathComponent("ios-tools/prebuilt/brighton_netd_ios5.bin")))
        let driver = Array(try Data(contentsOf: root.appendingPathComponent("ios-tools/prebuilt/brighton_wifi_ios5.dylib")))
        try BrightonIOS5Network.install(networkDaemon: daemon, wifiDriver: driver, in: builder)
        XCTAssertTrue(try BrightonIOS5Network.isInstalled(networkDaemon: daemon, wifiDriver: driver, in: builder))
        try builder.installFile("/usr/libexec/brighton_wifi_probe", contents: Array(Data(contentsOf: root.appendingPathComponent(".build/wifi-guest/probe"))), owner: 0, group: 0, mode: 0o755)
        let job = try PropertyListSerialization.data(fromPropertyList: ["Label": "dev.brighton.wifi.probe", "ProgramArguments": ["/usr/libexec/brighton_wifi_probe"], "RunAtLoad": true], format: .binary, options: 0)
        try builder.installFile("/System/Library/LaunchDaemons/dev.brighton.wifi.probe.plist", contents: Array(job), owner: 0, group: 0, mode: 0o644)
        try builder.write(to: disk, freeSpace: 8 << 20, maximumVolumeBytes: 1 << 30)
        try FileManager.default.copyItem(at: original.appendingPathComponent("disk.hfs.nor"), to: directory.appendingPathComponent("disk.hfs.nor"))
        let session = try EmulationSession(kernel: Data(contentsOf: original.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: original.appendingPathComponent("tree.bin")), rootFilesystem: disk, persistent: true, network: true, networkControl: BrightonWiFiBridge())
        let network = try XCTUnwrap(session.platform.networkUART.link as? BrightonNetworkLink)
        let port = try session.openForward(hostPort: 0, iosPort: 48888, lan: false)
        var state = [UInt8](repeating: 0, count: BrightonWiFiBridge.size)
        BrightonWiFiBridge.put(1, in: &state, at: 0)
        BrightonWiFiBridge.put(1, in: &state, at: 4)
        BrightonWiFiBridge.put(1, in: &state, at: 16)
        XCTAssertTrue(session.wifi.reply(state))
        session.start()
        defer { session.stop() }
        var scanned = false, associated = false, diagnostics = ""
        var networkReport: String?

        func completion() -> String? {
            #if os(Linux)
            let type = Int32(SOCK_STREAM.rawValue)
            #else
            let type = SOCK_STREAM
            #endif
            let fd = socket(AF_INET, type, 0)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else { return nil }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = UInt32(0x7F000001).bigEndian
            address.sin_port = port.bigEndian
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard connected == 0 else { return nil }
            let expected = Array("brighton-wifi-network-ok\n".utf8)
            var received = [UInt8]()
            while received.count < 8192 {
                var bytes = [UInt8](repeating: 0, count: min(1024, 8192 - received.count))
                let count = recv(fd, &bytes, bytes.count, 0)
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { return nil }
                if count == 0 {
                    guard received.starts(with: expected) else { return nil }
                    return String(decoding: received.dropFirst(expected.count), as: UTF8.self)
                }
                received.append(contentsOf: bytes.prefix(count))
            }
            return nil
        }

        let deadline = Date().addingTimeInterval(ProcessInfo.processInfo.environment["BRIGHTON_WIFI_SECONDS"].flatMap(Double.init) ?? 180)
        while Date() < deadline && networkReport == nil && session.snapshot().state == .running {
            let messages = session.newDiagnostics()
            diagnostics += messages
            if !messages.isEmpty { FileHandle.standardError.write(Data(messages.utf8)) }
            if var request = session.wifi.next() {
                let operation = BrightonWiFiBridge.word(request, 4)
                if operation == 2 {
                    scanned = true
                    BrightonWiFiBridge.put(1, in: &request, at: 20)
                    BrightonWiFiBridge.put(1, in: &request, at: 96)
                    BrightonWiFiBridge.put(UInt32(bitPattern: -40), in: &request, at: 100)
                    BrightonWiFiBridge.put(2412, in: &request, at: 104)
                    let name = Array("Brighton fixture".utf8)
                    BrightonWiFiBridge.put(UInt32(name.count), in: &request, at: 108)
                    request.replaceSubrange(112..<(112 + name.count), with: name)
                    let mac = Array("12:34:56:78:9a:bc".utf8)
                    request.replaceSubrange(144..<(144 + mac.count), with: mac)
                } else if operation == 3 {
                    associated = true
                    state = request
                    BrightonWiFiBridge.put(1, in: &state, at: 4)
                    BrightonWiFiBridge.put(0, in: &state, at: 8)
                    BrightonWiFiBridge.put(0, in: &state, at: 12)
                    BrightonWiFiBridge.put(3, in: &state, at: 16)
                    BrightonWiFiBridge.put(0, in: &state, at: 24)
                    state.replaceSubrange(32..<96, with: repeatElement(0, count: 64))
                    XCTAssertTrue(session.wifi.reply(state))
                    let count = Int(BrightonWiFiBridge.word(request, 24))
                    XCTAssertEqual(String(bytes: request[32..<(32 + count)], encoding: .utf8), "fixture-password")
                    request.replaceSubrange(32..<96, with: repeatElement(0, count: 64))
                    BrightonWiFiBridge.put(0, in: &request, at: 24)
                }
                BrightonWiFiBridge.put(0, in: &request, at: 12)
                XCTAssertTrue(session.wifi.reply(request))
            }
            if associated { networkReport = completion() }
            else { Thread.sleep(forTimeInterval: 0.05) }
        }
        XCTAssertTrue(session.stop().storageFlushed)
        print("shared region entry=\(String(describing: session.entries.sharedRegion)) slide=\(String(describing: session.sharedCacheSlide))")
        print("wifi diagnostics: \(diagnostics)")
        let result = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        let report = try (networkReport ?? String(decoding: result.contents(of: "/private/var/log/brighton-wifi-probe.txt"), as: UTF8.self))
        try report.write(to: directory.appendingPathComponent("wifi-report.txt"), atomically: true, encoding: .utf8)
        print("wifi guest probe: \(report)")
        let netdLog = String(decoding: try result.contents(of: "/private/var/log/brighton-netd.log"), as: UTF8.self)
        print("wifi netd: \(netdLog)")
        XCTAssertTrue(scanned)
        XCTAssertTrue(associated)
        XCTAssertNotNil(networkReport, "the guest must validate routing and UDP before replying through the TCP forward")
        XCTAssertGreaterThan(network.statistics.packets_from_ios, 0)
        XCTAssertGreaterThan(network.statistics.packets_to_ios, 0)
        XCTAssertTrue(report.contains("scan status=0 context=0x1234 count=1"))
        XCTAssertTrue(report.contains("network ssid=Brighton fixture password=1"))
        XCTAssertTrue(report.contains("associate status=0 context=0x5678"))
        XCTAssertTrue(report.contains("done=1"))
        XCTAssertTrue(report.contains("primary route and dns=1"))
        XCTAssertTrue(report.contains("gateway udp=1"))
        XCTAssertFalse(diagnostics.contains("ios wifi unavailable"))
        XCTAssertFalse(diagnostics.contains("ios wifi hook rejected"))
    }
}
