import Foundation
import XCTest
@testable import BrightonEngine
#if os(Linux)
import Glibc
#endif

final class BrightonIPadRestartTests: XCTestCase {
    func testInterruptedBootAndOfflineInstallReachTheSystemScreen() throws {
#if os(Linux)
        let environment = ProcessInfo.processInfo.environment
        guard let input = environment["BRIGHTON_IPAD_RESTART_INPUT"], let output = environment["BRIGHTON_IPAD_RESTART_OUTPUT"],
              let libraryPath = environment["BRIGHTON_GL_HOST_LIBRARY"] else {
            throw XCTSkip("set BRIGHTON_IPAD_RESTART_INPUT, BRIGHTON_IPAD_RESTART_OUTPUT and BRIGHTON_GL_HOST_LIBRARY")
        }
        let original = URL(fileURLWithPath: input), folder = URL(fileURLWithPath: output)
        guard !FileManager.default.fileExists(atPath: folder.path) else { throw CocoaError(.fileWriteFileExists) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let disk = folder.appendingPathComponent("disk.hfs")
        try FileManager.default.copyItem(at: original.appendingPathComponent("disk.hfs"), to: disk)
        let nor = original.appendingPathComponent("disk.hfs.nor")
        if FileManager.default.fileExists(atPath: nor.path) { try FileManager.default.copyItem(at: nor, to: disk.appendingPathExtension("nor")) }
        guard let library = dlopen(libraryPath, RTLD_NOW | RTLD_LOCAL), let symbol = dlsym(library, "brighton_test_frame") else {
            throw CocoaError(.executableLink)
        }
        defer { dlclose(library) }
        let capture = unsafeBitCast(symbol, to: (@convention(c) (UnsafeMutablePointer<UInt8>?, UInt32,
            UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> Int32).self)
        let kernel = try Data(contentsOf: original.appendingPathComponent("kernel.macho"))
        let tree = try Data(contentsOf: original.appendingPathComponent("tree.bin"))
        XCTAssertEqual(BrightonDevice.identify(deviceTree: tree), .iPad1)
        func session() throws -> EmulationSession {
            let editor = try BrightonDiskEditor(disk: disk)
            _ = try editor.skipIOS5Activation()
            _ = try editor.commit()
            _ = try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: disk, device: .iPad1)
            return try EmulationSession(kernel: kernel, deviceTree: tree, rootFilesystem: disk,
                persistent: true, glBackend: BrightonIOS3GLTests.hostBackend(environment))
        }
        let first = try session()
        first.start()
        let interruption = Date().addingTimeInterval(Double(environment["BRIGHTON_IPAD_INTERRUPT_SECONDS"] ?? "") ?? 8)
        while Date() < interruption, first.snapshot().state == .running { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertTrue(first.stop().storageFlushed)
        try first.newDiagnostics().write(to: folder.appendingPathComponent("first.txt"), atomically: true, encoding: .utf8)

        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.brighton.ipad-restart-probe",
            "CFBundleExecutable": "run", "CFBundleDisplayName": "Restart probe", "CFBundlePackageType": "APPL",
            "UIDeviceFamily": [2], "MinimumOSVersion": "5.0"], format: .binary, options: 0)
        let ipa = folder.appendingPathComponent("probe.ipa")
        try BrightonDiskEditorTests.zip([("Payload/RestartProbe.app/Info.plist", info),
            ("Payload/RestartProbe.app/run", try BrightonCtlResourcesIOS5.ctl())]).write(to: ipa)
        let editor = try BrightonDiskEditor(disk: disk)
        XCTAssertEqual(try editor.installIPAs([ipa], staging: folder.appendingPathComponent("stage")), ["RestartProbe.app"])
        XCTAssertTrue(try editor.commit())
        let checked = try BrightonDiskEditor(disk: disk)
        XCTAssertTrue(try checked.apps(icons: false).contains { $0.bundleIdentifier == "dev.brighton.ipad-restart-probe" })
        let map = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(checked.read(BrightonApplicationRegistration.path)), format: nil) as? [String: Any])
        XCTAssertNotNil((map["System"] as? [String: Any])?["dev.brighton.ipad-restart-probe"])

        let second = try session()
        second.start()
        defer { second.stop() }
        var pixels = [UInt8](repeating: 0, count: 768 * 1024 * 4), frames = 0, systemScreen = false
        let deadline = Date().addingTimeInterval(Double(environment["BRIGHTON_IPAD_RESTART_SECONDS"] ?? "") ?? 90)
        while Date() < deadline, second.snapshot().state == .running, !systemScreen {
            Thread.sleep(forTimeInterval: 0.1)
            var width: UInt32 = 0, height: UInt32 = 0
            let status = pixels.withUnsafeMutableBufferPointer { capture($0.baseAddress, UInt32($0.count), &width, &height) }
            guard status == 0 else { continue }
            frames += 1
            XCTAssertEqual(width, 768)
            XCTAssertEqual(height, 1024)
            // the stock lock screen is gray, exclude the centered Apple logo instead of requiring color
            var outsideLogo = 0
            for pixel in stride(from: 0, to: pixels.count, by: 4) {
                let x = (pixel / 4) % 768, y = (pixel / 4) / 768
                if (abs(x - 384) > 128 || abs(y - 512) > 128),
                   max(pixels[pixel], pixels[pixel + 1], pixels[pixel + 2]) > 48 { outsideLogo += 1 }
            }
            systemScreen = frames >= 3 && outsideLogo > 512 && !second.display.showsBootScreen
        }
        XCTAssertTrue(second.stop().storageFlushed)
        try second.newDiagnostics().write(to: folder.appendingPathComponent("second.txt"), atomically: true, encoding: .utf8)
        var ppm = Data("P6\n768 1024\n255\n".utf8)
        for pixel in stride(from: 0, to: pixels.count, by: 4) { ppm.append(contentsOf: [pixels[pixel + 2], pixels[pixel + 1], pixels[pixel]]) }
        try ppm.write(to: folder.appendingPathComponent("frame.ppm"))
        XCTAssertTrue(systemScreen, "second boot only produced \(frames) frames, see second.txt")
#else
        throw XCTSkip("host GL integration requires Linux")
#endif
    }
}
