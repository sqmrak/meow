import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonApplicationRegistrationTests: XCTestCase {
    func testIOS5MapAddsAndRemovesSystemAppsAndPreservesUserData() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IPAD"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IPAD to a prepared 9B206 directory")
        }
        let disk = URL(fileURLWithPath: path).appendingPathComponent("disk.hfs")
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        let original = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(builder.contents(of:
            BrightonApplicationRegistration.path)), format: nil) as? [String: Any])
        var initial = original
        initial["User"] = ["dev.brighton.user": ["Path": "/var/mobile/Applications/saved/App.app"]]
        let bytes = try PropertyListSerialization.data(fromPropertyList: initial, format: .binary, options: 0)
        try builder.installFile(BrightonApplicationRegistration.path, contents: Array(bytes), owner: 501, group: 501, mode: 0o644)
        try builder.addFolder("/Applications/BrightonTest.app", owner: 0, group: 0, mode: 0o755)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.brighton.registration",
            "CFBundleExecutable": "run", "CFBundleDisplayName": "Test"], format: .binary, options: 0)
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent("brighton-info-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staged) }
        try info.write(to: staged)
        try builder.installFile("/Applications/BrightonTest.app/Info.plist", from: staged, length: UInt64(info.count), owner: 0, group: 0, mode: 0o644)
        XCTAssertEqual(try builder.contents(of: "/Applications/BrightonTest.app/Info.plist"), Array(info))
        XCTAssertThrowsError(try builder.contents(of: "/Applications/BrightonTest.app/Info.plist", maximumBytes: info.count - 1))
        XCTAssertTrue(try BrightonApplicationRegistration.update(in: builder))
        func cache() throws -> [String: Any] {
            try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(builder.contents(of:
                BrightonApplicationRegistration.path)), format: nil) as? [String: Any])
        }
        let added = try cache()
        XCTAssertEqual(added["User"] as? NSDictionary, initial["User"] as? NSDictionary)
        XCTAssertEqual(added["Metadata"] as? NSDictionary, original["Metadata"] as? NSDictionary)
        let system = try XCTUnwrap(added["System"] as? [String: [String: Any]])
        XCTAssertEqual(system["dev.brighton.registration"]?["Path"] as? String, "/Applications/BrightonTest.app")
        XCTAssertEqual(system["dev.brighton.registration"]?["ApplicationType"] as? String, "System")
        XCTAssertNotNil(system["com.apple.Preferences"])
        XCTAssertFalse(try BrightonApplicationRegistration.update(in: builder))
        try builder.replaceContents(of: "/Applications/BrightonTest.app/Info.plist", with: Array(info) + [0])
        XCTAssertEqual(try builder.contents(of: "/Applications/BrightonTest.app/Info.plist"), Array(info) + [0])
        try builder.remove("/Applications/BrightonTest.app")
        XCTAssertTrue(try BrightonApplicationRegistration.update(in: builder))
        XCTAssertNil((try cache()["System"] as? [String: Any])?["dev.brighton.registration"])
        XCTAssertEqual(try cache()["User"] as? NSDictionary, initial["User"] as? NSDictionary)
    }

    func testIOS5RecipeKeepsNativeArtworkAndDiskKeys() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IPAD"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IPAD to a prepared 9B206 directory")
        }
        let disk = URL(fileURLWithPath: path).appendingPathComponent("disk.hfs")
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        let artwork = "/System/Library/Frameworks/UIKit.framework/Shared~ipad.artwork"
        let originalArtwork = try builder.contents(of: artwork)
        let keybagPath = "/private/var/keybags/systembag.kb"
        let keybag = builder.contains(keybagPath) ? try builder.contents(of: keybagPath) : nil
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ios-tools/prebuilt")
        try RootFilesystemRecipe.applyIOS5(to: builder,
            keybagBootstrap: Array(Data(contentsOf: resources.appendingPathComponent("keybag_bootstrap_ios5.bin"))),
            diagnostics: nil, bootReadFiles: ["/sbin/launchd", "/Applications/Calculator.app/Calculator"],
            interfaceArtwork: true, statusBarName: true)
        XCTAssertEqual(try builder.contents(of: artwork), originalArtwork)
        if let keybag { XCTAssertEqual(try builder.contents(of: keybagPath), keybag) }
        let binary = try builder.contents(of: RootFilesystemRecipe.springBoardPath)
        XCTAssertEqual(RootFilesystemRecipe.statusBarName(in: binary), true)
        let text = RootFilesystemRecipe.springBoardOperatorStringIOS5
        XCTAssertEqual(Array(binary[text.offset..<text.offset + text.patched.count]), Array("Brighton\0".utf8))
        XCTAssertFalse(try RootFilesystemRecipe.applyStatusBarName(to: builder))
        XCTAssertTrue(try RootFilesystemRecipe.revertStatusBarName(in: builder))
        XCTAssertEqual(RootFilesystemRecipe.statusBarName(in: try builder.contents(of: RootFilesystemRecipe.springBoardPath)), false)
        XCTAssertFalse(try BrightonApplicationRegistration.update(in: builder))
    }

    func testDesktopStatusNameInstructionsResolveTheStringAndCFStub() throws {
        let code = RootFilesystemRecipe.springBoardDesktopOperatorName
        let text = RootFilesystemRecipe.springBoardDesktopOperatorString
        let ram = FlatPhysicalMemory(length: 0x220000, baseAddress: 0x1000)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0x1000, physicalBase: 0x1000, length: 0x220000)
        try ram.writeBytes(Data(code.patched), at: UInt32(code.offset + 0x1000))
        try ram.writeBytes(Data(text.patched), at: UInt32(text.offset + 0x1000))
        cpu.cpsr.thumbState = true
        cpu.registers.pc = UInt32(code.offset + 0x1000)
        cpu.breakpoints = [0x213FB4]
        _ = cpu.run(maxUnits: 20)
        XCTAssertEqual(cpu.hitBreakpoint, 0x213FB4)
        XCTAssertFalse(cpu.cpsr.thumbState)
        XCTAssertEqual(cpu.registers[0], 0)
        XCTAssertEqual(cpu.registers[1], UInt32(text.offset + 0x1000))
        XCTAssertEqual(cpu.registers[2], 0)
        XCTAssertEqual(try ram.readBytes(9, at: cpu.registers[1]), Data("Brighton\0".utf8))
    }

    func testIOS5StatusNameInstructionsResolveTheStringAndCFStub() throws {
        let code = RootFilesystemRecipe.springBoardOperatorNameIOS5
        let text = RootFilesystemRecipe.springBoardOperatorStringIOS5
        let ram = FlatPhysicalMemory(length: 0x220000, baseAddress: 0x1000)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0x1000, physicalBase: 0x1000, length: 0x220000)
        try ram.writeBytes(Data(code.patched), at: UInt32(code.offset + 0x1000))
        try ram.writeBytes(Data(text.patched), at: UInt32(text.offset + 0x1000))
        cpu.cpsr.thumbState = true
        cpu.registers.pc = UInt32(code.offset + 0x1000)
        cpu.breakpoints = [0x20C500]
        _ = cpu.run(maxUnits: 20)
        XCTAssertEqual(cpu.hitBreakpoint, 0x20C500)
        XCTAssertFalse(cpu.cpsr.thumbState)
        XCTAssertEqual(cpu.registers[0], 0)
        XCTAssertEqual(cpu.registers[1], UInt32(text.offset + 0x1000))
        XCTAssertEqual(cpu.registers[2], 0)
        XCTAssertEqual(try ram.readBytes(9, at: cpu.registers[1]), Data("Brighton\0".utf8))
    }
}
