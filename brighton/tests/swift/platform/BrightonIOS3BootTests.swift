import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonIOS3BootTests: XCTestCase {
    func testSoftwareDisplaySleepsAndWakes() throws {
        guard let input = ProcessInfo.processInfo.environment["BRIGHTON_IOS3_INPUT"] else {
            throw XCTSkip("set BRIGHTON_IOS3_INPUT to a prepared 7C145 directory")
        }
        let directory = URL(fileURLWithPath: input)
        let session = try EmulationSession(kernel: Data(contentsOf: directory.appendingPathComponent("kernel.macho")),
                                           deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin")),
                                           rootFilesystem: directory.appendingPathComponent("disk.hfs"), persistent: false)
        XCTAssertEqual(session.device, .iPodTouch3)
        EmulationSession.unpaced = true
        defer { EmulationSession.unpaced = false }
        session.start()
        defer { session.stop() }
        func waitFor(_ name: String, _ condition: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(45)
            while !condition() {
                guard session.snapshot().state == .running, Date() < deadline else {
                    XCTFail(name + " state=\(session.snapshot().state)" + String(format: " pc=%08x lr=%08x cpsr=%08x\n", session.cpu.registers.pc,
                                         session.cpu.registers.lr, session.cpu.cpsr.rawValue)
                            + session.newDiagnostics() + session.newKernelMessages())
                    throw NSError(domain: "BrightonIOS3BootTests", code: 1)
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        func hasInterface() -> Bool {
            guard session.display.isLit, !session.display.showsBootScreen,
                  !session.display.activeLayers.isEmpty else { return false }
            var pixels = [UInt32](repeating: 0, count: session.device.panelWidth * session.device.panelHeight)
            pixels.withUnsafeMutableBytes { session.display.copyCurrentFrame(into: $0) }
            return pixels.contains { $0 & 0x00FF_FFFF != 0 }
        }
        try waitFor("software interface did not appear", hasInterface)
        print("ios 3 software interface visible")
        var sleeping = false
        try waitFor("ios 3 did not enter CPU sleep") {
            sleeping = sleeping || session.newDiagnostics().contains("S5L8922 CPU asleep")
            return sleeping && !session.display.isLit
        }
        print("ios 3 display asleep")
        EmulationSession.unpaced = false
        let pressedAt = session.snapshot().virtualTime
        session.send(.homeButton(pressed: true))
        try waitFor("ios 3 stopped while Home was pressed") {
            session.snapshot().virtualTime >= pressedAt + 384_000_000 / 3
        }
        session.send(.homeButton(pressed: false))
        try waitFor("Home did not wake the software interface", hasInterface)
        XCTAssertFalse(session.display.showsBootScreen)
        print("ios 3 software interface awake")
        XCTAssertTrue(session.stop().storageFlushed)
    }

    func testDiagnosticBoot() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let input = environment["BRIGHTON_IOS3_INPUT"], let probe = environment["BRIGHTON_IOS3_PROBE"],
              let output = environment["BRIGHTON_IOS3_OUTPUT"] else { throw XCTSkip("set ios 3 probe inputs") }
        let original = URL(fileURLWithPath: input), folder = URL(fileURLWithPath: output)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let disk = folder.appendingPathComponent("disk.hfs")
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: original.appendingPathComponent("disk.hfs"))))
        try builder.installFile("/usr/libexec/brighton_diag", contents: Array(Data(contentsOf: URL(fileURLWithPath: probe))), owner: 0, group: 0, mode: 0o755)
        let job = try PropertyListSerialization.data(fromPropertyList: ["Label": "dev.brighton.diag", "ProgramArguments": ["/usr/libexec/brighton_diag"], "RunAtLoad": true, "KeepAlive": true], format: .binary, options: 0)
        try builder.installFile("/System/Library/LaunchDaemons/dev.brighton.diag.plist", contents: Array(job), owner: 0, group: 0, mode: 0o644)
        try builder.write(to: disk, freeSpace: 64 << 20)
        let session = try EmulationSession(kernel: Data(contentsOf: original.appendingPathComponent("kernel.macho")), deviceTree: Data(contentsOf: original.appendingPathComponent("tree.bin")), rootFilesystem: disk, persistent: true)
        EmulationSession.unpaced = true
        defer { EmulationSession.unpaced = false }
        var closing = Set<UInt32>()
        session.cpu.nativeFunctions[0xC0195C80] = { cpu in
            let thread = cpu.cp15.threadIDs.2
            closing.insert(thread)
            print(String(format: "close thread=%08x client=%08x lr=%08x", thread, cpu.registers[0], cpu.registers.lr))
            return false
        }
        var blocks = 0
        session.cpu.nativeFunctions[0xC0023DA4] = { cpu in
            guard closing.contains(cpu.cp15.threadIDs.2), blocks < 24 else { return false }
            blocks += 1
            print(String(format: "close block thread=%08x lr=%08x sp=%08x", cpu.cp15.threadIDs.2, cpu.registers.lr, cpu.registers.sp))
            print((0..<180).compactMap { i -> String? in
                guard let value = try? cpu.readData(cpu.registers.sp &+ UInt32(i * 4), width: 4), value >= 0xC0000000, value < 0xC1000000 else { return nil }
                return String(format: "%08x", value)
            }.joined(separator: " "))
            return false
        }
        session.start()
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 1)
            print(session.newDiagnostics() + session.newKernelMessages())
        }
        XCTAssertTrue(session.stop().storageFlushed)
        let after = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        for path in ["/private/var/log/brighton-diag.txt", "/private/var/log/brighton-diag-lockdown.txt"] where after.contains(path) {
            print(path + "\n" + String(decoding: try after.contents(of: path), as: UTF8.self))
        }
        let crashes = "/private/var/mobile/Library/Logs/CrashReporter"
        if after.contains(crashes) {
            for entry in try after.children(of: crashes) where !after.isFolder(at: crashes + "/" + entry.name) {
                let name = entry.name
                print(name + "\n" + String(decoding: try after.contents(of: crashes + "/" + name), as: UTF8.self))
            }
        }
    }
}
