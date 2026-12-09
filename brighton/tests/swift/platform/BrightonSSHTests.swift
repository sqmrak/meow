import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonSSHTests: XCTestCase {
    func testBundledServerIsAnArmv7MachO() throws {
        for (name, image) in [("dropbear", try BrightonSSHResources.dropbear()), ("scp", try BrightonSSHResources.scp())] {
            XCTAssertEqual(image.readUInt32LE(at: 0), 0xFEEDFACE, name)
            XCTAssertEqual(image.readUInt32LE(at: 4), 12, name)
            XCTAssertEqual(image.readUInt32LE(at: 8) & 0xFF, 9, "\(name) must be armv7, not armv7s")
            XCTAssertNotNil(image.range(of: Data([0xFA, 0xDE, 0x0C, 0xC0])), "\(name) lacks a code signature")
        }
    }

    func testJobRunsDropbearInTheForegroundOnPort22() throws {
        let plist = try PropertyListSerialization.propertyList(from: Data(BrightonSSHBootstrap.job()), format: nil) as? [String: Any]
        let arguments = plist?["ProgramArguments"] as? [String]
        XCTAssertEqual(arguments?.first, "/usr/sbin/dropbear")
        XCTAssertEqual(arguments.map { Array($0.suffix(2)) }, ["-p", "22"])
        XCTAssertTrue(arguments?.contains("-F") == true)
        XCTAssertTrue(arguments?.contains("-E") == false, "this build has no -E, dropbear logs to stderr")
        XCTAssertEqual(plist?["KeepAlive"] as? Bool, true)
    }

    /// needs a disposable prepared ios. the repair installs dropbear into an
    /// older disk, the ios boots, and a real ssh client logs in through the
    /// forwarded host port
    func testSSHLoginThroughForwardInDisposableIOS() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_SSH_IOS"] else {
            throw XCTSkip("set BRIGHTON_SSH_IOS to a disposable prepared ios directory")
        }
        let directory = URL(fileURLWithPath: path), disk = directory.appendingPathComponent("disk.hfs")
        XCTAssertTrue(try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: disk))
        XCTAssertFalse(try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: disk), "the repair must be idempotent")
        let session = try EmulationSession(kernel: Data(contentsOf: directory.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin")), rootFilesystem: disk, persistent: true, network: true)
        let network = session.platform.networkUART.link as? BrightonNetworkLink
        let port = try session.openForward(hostPort: 0, iosPort: 22, lan: false)
        XCTAssertNotEqual(port, 0)
        session.start()
        defer { session.stop() }

        func banner() -> String? {
            #if os(Linux)
            let stream = Int32(SOCK_STREAM.rawValue)
            #else
            let stream = SOCK_STREAM
            #endif
            let fd = socket(AF_INET, stream, 0)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = UInt32(0x7F000001).bigEndian
            address.sin_port = port.bigEndian
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard connected == 0 else { return nil }
            var bytes = [UInt8](repeating: 0, count: 64)
            let count = recv(fd, &bytes, bytes.count, 0)
            return count > 0 ? String(decoding: bytes.prefix(count), as: UTF8.self) : nil
        }

        let deadline = Date().addingTimeInterval(Double(ProcessInfo.processInfo.environment["BRIGHTON_SSH_BOOT_SECONDS"] ?? "") ?? 300)
        var nextReport = Date()
        var greeting: String?
        while Date() < deadline, greeting == nil {
            if Date() >= nextReport {
                print(session.newDiagnostics())
                if let stats = network?.statistics {
                    print("network packets=\(stats.packets_from_ios)/\(stats.packets_to_ios) forward=\(stats.forward_opened)/\(stats.forward_refused) active=\(stats.tcp_active) drops=\(stats.dropped_from_ios)/\(stats.dropped_to_ios)")
                }
                nextReport = Date().addingTimeInterval(10)
            }
            greeting = banner()
            if greeting == nil { Thread.sleep(forTimeInterval: 2) }
        }
        guard let greeting else {
            session.stop()
            let log = (try? RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk))))
                .flatMap { try? $0.contents(of: "/private/var/log/brighton-dropbear.log") }
                .map { String(decoding: $0, as: UTF8.self) } ?? "no dropbear log"
            return XCTFail("no ssh banner through the forward: \(log)")
        }
        XCTAssertTrue(greeting.hasPrefix("SSH-2.0-dropbear"), greeting)

        let askpass = directory.appendingPathComponent("askpass.sh")
        try "#!/bin/sh\necho alpine\n".write(to: askpass, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: askpass.path)
        func ssh(_ command: String) throws -> (status: Int32, output: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/ssh")
            process.arguments = ["-p", String(port), "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
                                 "-o", "PreferredAuthentications=password", "-o", "PubkeyAuthentication=no",
                                 "-o", "NumberOfPasswordPrompts=1", "-o", "ConnectTimeout=60", "root@127.0.0.1", command]
            var environment = ProcessInfo.processInfo.environment
            environment["SSH_ASKPASS"] = askpass.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["DISPLAY"] = environment["DISPLAY"] ?? "none"
            process.environment = environment
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        // the first connection makes the host key while the host time sync steps the ios clock
        // from 1969, and dropbear's auth timeout then fires: the first attempt may be closed
        var login = try ssh("echo brighton-ssh-ok; uname -s")
        for _ in 0..<2 where login.status == 255 { login = try ssh("echo brighton-ssh-ok; uname -s") }
        print(login.output)
        XCTAssertEqual(login.status, 0, login.output)
        XCTAssertTrue(login.output.contains("brighton-ssh-ok"), login.output)
        XCTAssertTrue(login.output.contains("Darwin"), login.output)
        // a second connection proves the daemon survives a session and reuses its host key
        let again = try ssh("echo second")
        XCTAssertEqual(again.status, 0, again.output)
        XCTAssertTrue(again.output.contains("second"), again.output)
        // lets another client, such as the app's java shell, use the same ios: the port goes to the
        // file and the test waits for FILE.done
        if let hold = ProcessInfo.processInfo.environment["BRIGHTON_SSH_HOLD_FILE"] {
            try String(port).write(toFile: hold, atomically: true, encoding: .utf8)
            let release = Date().addingTimeInterval(900)
            while Date() < release, !FileManager.default.fileExists(atPath: hold + ".done") { Thread.sleep(forTimeInterval: 1) }
        }
        XCTAssertTrue(session.stop().storageFlushed)
        let after = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        XCTAssertTrue(after.contains(BrightonSSHBootstrap.hostKeyPath), "the host key is not kept on the disk")
    }
}
