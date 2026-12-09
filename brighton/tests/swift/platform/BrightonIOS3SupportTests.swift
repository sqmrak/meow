import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonIOS3SupportTests: XCTestCase {
    func testPreparedNetworkAndSSH() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let input = environment["BRIGHTON_IOS3_INPUT"], let output = environment["BRIGHTON_IOS3_SUPPORT_OUTPUT"] else {
            throw XCTSkip("set BRIGHTON_IOS3_INPUT and BRIGHTON_IOS3_SUPPORT_OUTPUT")
        }
        let source = URL(fileURLWithPath: input), folder = URL(fileURLWithPath: output)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for name in ["kernel.macho", "tree.bin"] {
            try FileManager.default.copyItem(at: source.appendingPathComponent(name), to: folder.appendingPathComponent(name))
        }
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: source.appendingPathComponent("disk.hfs"))))
        try RootFilesystemRecipe.applyIOS3(to: builder, bootLogo: builder.contents(of: BrightonBootLogo.path),
                                           networkDaemon: Array(BrightonIOS3Resources.netd()))
        try BrightonSSHBootstrap.install(in: builder, firmware: .ios3)
        try BrightonCtlBootstrap.install(in: builder, firmware: .ios3)
        let cydiaStage = environment["BRIGHTON_CYDIA_STAGE"]
        if let cydiaStage {
            try BrightonCydiaBootstrap.install(from: URL(fileURLWithPath: cydiaStage), into: builder, firmware: .ios3)
            let info = try PropertyListSerialization.data(fromPropertyList: [
                "CFBundleIdentifier": "dev.brighton.ios3-install", "CFBundleExecutable": "run",
                "CFBundleDisplayName": "Install probe", "CFBundlePackageType": "APPL", "MinimumOSVersion": "3.1"], format: .binary, options: 0)
            let ipa = BrightonDiskEditorTests.zip([("Payload/InstallProbe.app/Info.plist", info),
                ("Payload/InstallProbe.app/run", try BrightonIOS3Resources.ctl())])
            try builder.installFile("/usr/libexec/brighton-install-probe.ipa", contents: Array(ipa), owner: 0, group: 0, mode: 0o644)
        }
        if cydiaStage != nil {
            let before = try builder.contents(of: "/private/var/lib/dpkg/diversions")
            try BrightonCydiaBootstrap.preventIOS3PackageStashing(in: builder)
            XCTAssertEqual(try builder.contents(of: "/private/var/lib/dpkg/diversions"), before)
        }
        let disk = folder.appendingPathComponent("disk.hfs")
        try builder.write(to: disk, freeSpace: 64 << 20, maximumVolumeBytes: 1 << 30)
        let session = try EmulationSession(kernel: Data(contentsOf: folder.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: folder.appendingPathComponent("tree.bin")), rootFilesystem: disk, persistent: true, network: true)
        let port = try session.openForward(hostPort: 0, iosPort: 22, lan: false)
        print("ios 3 SSH forwarded to \(port)")
        EmulationSession.unpaced = true
        defer { EmulationSession.unpaced = false }
        session.start()
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(45)
        var banner: String?
        while Date() < deadline, banner == nil, session.snapshot().state == .running {
            print(session.newDiagnostics() + session.newKernelMessages())
            #if os(Linux)
            let type = Int32(SOCK_STREAM.rawValue)
            #else
            let type = SOCK_STREAM
            #endif
            let fd = socket(AF_INET, type, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = UInt32(0x7F000001).bigEndian
            address.sin_port = port.bigEndian
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            XCTAssertEqual(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)), 0)
            let result = withUnsafePointer(to: &address) { value in
                value.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if result == 0 {
                var bytes = [UInt8](repeating: 0, count: 256)
                let got = recv(fd, &bytes, bytes.count, 0)
                if got > 0 { banner = String(decoding: bytes.prefix(got), as: UTF8.self) }
            }
            close(fd)
            if banner == nil { Thread.sleep(forTimeInterval: 0.1) }
        }
        if banner != nil, cydiaStage != nil {
            let askpass = folder.appendingPathComponent("askpass.sh")
            try "#!/bin/sh\necho alpine\n".write(to: askpass, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: askpass.path)
            func ssh(_ command: String) throws -> (Int32, String) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/sbin/ssh")
                process.arguments = ["-p", String(port), "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
                    "-o", "PreferredAuthentications=password", "-o", "PubkeyAuthentication=no", "-o", "NumberOfPasswordPrompts=1",
                    "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=2", "root@127.0.0.1", command]
                var environment = ProcessInfo.processInfo.environment
                environment["SSH_ASKPASS"] = askpass.path
                environment["SSH_ASKPASS_REQUIRE"] = "force"
                environment["DISPLAY"] = "none"
                process.environment = environment
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                try process.run()
                let output = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (process.terminationStatus, String(decoding: output, as: UTF8.self))
            }
            let bootstrapDeadline = Date().addingTimeInterval(180)
            var ready = false
            while Date() < bootstrapDeadline, !ready, session.snapshot().state == .running {
                let result = try ssh("test -f /private/var/lib/brighton/cydia-ready")
                ready = result.0 == 0
                print(session.newDiagnostics() + session.newKernelMessages())
                if !ready { Thread.sleep(forTimeInterval: 1) }
            }
            XCTAssertTrue(ready, "Cydia bootstrap did not finish")
            if ready {
                // 7C145 IPMonitor elects netd's service only with its setup entity, otherwise getaddrinfo has no resolver
                let dns = try ssh("printf 'show State:/Network/Global/DNS\\nquit\\n' | scutil")
                XCTAssertTrue(dns.1.contains("10.0.2.3"), dns.1)
                let result = try ssh("uname -s; /usr/libexec/brighton_ctl apps; /usr/libexec/brighton_ctl refresh")
                print("ios 3 authenticated control exit: \(result.0)")
                XCTAssertEqual(result.0, 0, result.1)
                XCTAssertTrue(result.1.contains("Darwin"), result.1)
                XCTAssertTrue(result.1.contains("com.saurik.Cydia"), result.1)
                let install = try ssh("/usr/libexec/brighton_ctl install-ipa /usr/libexec/brighton-install-probe.ipa && /usr/libexec/brighton_ctl apps")
                print("ios 3 IPA install exit: \(install.0)")
                XCTAssertEqual(install.0, 0, install.1)
                XCTAssertTrue(install.1.contains("dev.brighton.ios3-install"), install.1)
                let remove = try ssh("/usr/libexec/brighton_ctl remove-app InstallProbe && /usr/libexec/brighton_ctl apps")
                print("ios 3 IPA removal exit: \(remove.0)")
                XCTAssertEqual(remove.0, 0, remove.1)
                XCTAssertFalse(remove.1.contains("dev.brighton.ios3-install"), remove.1)
            }
        }
        if banner != nil {
            EmulationSession.unpaced = false
            session.send(.homeButton(pressed: true))
            let releaseAt = session.snapshot().virtualTime + 384_000_000 / 3
            let displayDeadline = Date().addingTimeInterval(10)
            while session.snapshot().virtualTime < releaseAt, Date() < displayDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            session.send(.homeButton(pressed: false))
            while (!session.display.isLit || session.display.showsBootScreen), Date() < displayDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTAssertTrue(session.display.isLit)
            XCTAssertFalse(session.display.showsBootScreen)
            var pixels = [UInt32](repeating: 0, count: session.device.panelWidth * session.device.panelHeight)
            pixels.withUnsafeMutableBytes { session.display.copyCurrentFrame(into: $0) }
            var ppm = Data("P6\n320 480\n255\n".utf8)
            for pixel in pixels { ppm.append(contentsOf: [UInt8(truncatingIfNeeded: pixel >> 16), UInt8(truncatingIfNeeded: pixel >> 8), UInt8(truncatingIfNeeded: pixel)]) }
            try ppm.write(to: folder.appendingPathComponent("interface.ppm"))
        }
        XCTAssertTrue(session.stop().storageFlushed)
        let after = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        for name in ["brighton-netd.log", "brighton-dropbear.log", "brighton-cydia-launch.log", "brighton-cydia.log", "brighton-trust.log"] {
            let path = "/private/var/log/" + name
            if after.contains(path) {
                let log = String(decoding: try after.contents(of: path), as: UTF8.self)
                print(name + "\n" + log)
                XCTAssertFalse(log.contains("Symbol not found:"), log)
            }
        }
        XCTAssertTrue(banner?.hasPrefix("SSH-2.0-dropbear") == true, "no SSH banner: \(String(describing: banner)), \(session.snapshot().state)")
        if cydiaStage != nil { XCTAssertTrue(after.contains("/private/var/lib/brighton/cydia-ready")) }
    }
}
