import Foundation
import XCTest
@testable import BrightonEngine
#if os(Linux)
import Glibc
#endif

/// boots a disposable copy of a prepared 7C145 directory with the EAGL probe of tests/ios/gl_probe as a launch daemon
final class BrightonIOS3GLTests: XCTestCase {
    func testEAGLProbe() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let input = environment["BRIGHTON_IOS3_INPUT"], let probe = environment["BRIGHTON_IOS3_GL_PROBE"],
              let output = environment["BRIGHTON_IOS3_GL_OUTPUT"] else {
            throw XCTSkip("set BRIGHTON_IOS3_INPUT, BRIGHTON_IOS3_GL_PROBE and BRIGHTON_IOS3_GL_OUTPUT (a new directory)")
        }
        let original = URL(fileURLWithPath: input), folder = URL(fileURLWithPath: output)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let disk = folder.appendingPathComponent("disk.hfs")
        if FileManager.default.fileExists(atPath: disk.path) { try FileManager.default.removeItem(at: disk) }
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: original.appendingPathComponent("disk.hfs"))))
        try builder.installFile("/usr/libexec/brighton_gl_probe", contents: Array(Data(contentsOf: URL(fileURLWithPath: probe))), owner: 0, group: 0, mode: 0o755)
        let job: [String: Any] = ["Label": "dev.brighton.glprobe", "RunAtLoad": true, "ProgramArguments": ["/usr/libexec/brighton_gl_probe"],
            "StandardOutPath": "/var/log/brighton-gl-probe.log", "StandardErrorPath": "/var/log/brighton-gl-probe.log"]
        try builder.installFile("/System/Library/LaunchDaemons/dev.brighton.glprobe.plist",
            contents: Array(PropertyListSerialization.data(fromPropertyList: job, format: .binary, options: 0)), owner: 0, group: 0, mode: 0o644)
        try builder.write(to: disk, freeSpace: 64 << 20)
        let glBackend = try Self.hostBackend(environment)
        let session = try EmulationSession(kernel: Data(contentsOf: original.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: original.appendingPathComponent("tree.bin")), rootFilesystem: disk, persistent: true, glBackend: glBackend)
        session.start()
        defer { session.stop() }
        let seconds = Double(environment["BRIGHTON_IOS3_GL_SECONDS"] ?? "") ?? 120
        let deadline = Date().addingTimeInterval(seconds)
        var diagnostics = ""
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 1)
            diagnostics += session.newDiagnostics()
        }
        diagnostics += session.newDiagnostics()
        XCTAssertTrue(session.stop().storageFlushed)
        print(diagnostics)
        let after = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        let log = String(decoding: try after.contents(of: "/private/var/log/brighton-gl-probe.log"), as: UTF8.self)
        print(log)
        let crashes = "/private/var/mobile/Library/Logs/CrashReporter"
        if after.contains(crashes) {
            for entry in try after.children(of: crashes) where !after.isFolder(at: crashes + "/" + entry.name) {
                print(entry.name + "\n" + String(decoding: try after.contents(of: crashes + "/" + entry.name), as: UTF8.self))
            }
        }
        XCTAssertTrue(log.contains("completed=1"), log)
    }

    func testSystemCompositorUsesHostGPU() throws {
#if os(Linux)
        let environment = ProcessInfo.processInfo.environment
        guard let input = environment["BRIGHTON_IOS3_INPUT"], let output = environment["BRIGHTON_IOS3_GL_OUTPUT"],
              let libraryPath = environment["BRIGHTON_GL_HOST_LIBRARY"] else {
            throw XCTSkip("set BRIGHTON_IOS3_INPUT, BRIGHTON_IOS3_GL_OUTPUT and BRIGHTON_GL_HOST_LIBRARY")
        }
        let original = URL(fileURLWithPath: input), folder = URL(fileURLWithPath: output)
        let disk = folder.appendingPathComponent("disk.hfs")
        guard !FileManager.default.fileExists(atPath: disk.path) else { throw CocoaError(.fileWriteFileExists) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: original.appendingPathComponent("disk.hfs"))))
        try RootFilesystemRecipe.setHardwareGraphics(in: builder)
        XCTAssertTrue(try RootFilesystemRecipe.hardwareGraphics(in: builder))
        try builder.write(to: disk, freeSpace: 64 << 20)
        guard let library = dlopen(libraryPath, RTLD_NOW | RTLD_LOCAL), let capture = dlsym(library, "brighton_test_frame") else {
            throw CocoaError(.executableLink)
        }
        defer { dlclose(library) }
        let frame = unsafeBitCast(capture, to: (@convention(c) (UnsafeMutablePointer<UInt8>?, UInt32,
            UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> Int32).self)
        let session = try EmulationSession(kernel: Data(contentsOf: original.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: original.appendingPathComponent("tree.bin")), rootFilesystem: disk,
            persistent: true, glBackend: try Self.hostBackend(environment))
        EmulationSession.unpaced = true
        defer { EmulationSession.unpaced = false }
        session.start()
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(Double(environment["BRIGHTON_IOS3_GL_SECONDS"] ?? "") ?? 60)
        var pixels = [UInt8](repeating: 0, count: 320 * 480 * 4), frames = 0, visible = false, diagnostics = ""
        while Date() < deadline && session.snapshot().state == .running {
            Thread.sleep(forTimeInterval: 0.1)
            var width: UInt32 = 0, height: UInt32 = 0
            let status = pixels.withUnsafeMutableBufferPointer { frame($0.baseAddress, UInt32($0.count), &width, &height) }
            if status == 0 {
                XCTAssertEqual(width, 320)
                XCTAssertEqual(height, 480)
                frames += 1
                visible = visible || pixels.enumerated().contains { $0.offset % 4 != 3 && $0.element > 16 }
                var ppm = Data("P6\n320 480\n255\n".utf8)
                for offset in stride(from: 0, to: pixels.count, by: 4) { ppm.append(contentsOf: pixels[offset..<offset + 3]) }
                try ppm.write(to: folder.appendingPathComponent("gpu-frame.ppm"), options: .atomic)
            } else { XCTAssertEqual(status, 1) }
            let next = session.newDiagnostics() + session.newKernelMessages()
            diagnostics += next
            if !next.isEmpty { print(next, terminator: "") }
            if frames >= 3 && visible { break }
        }
        try diagnostics.write(to: folder.appendingPathComponent("diagnostics.txt"), atomically: true, encoding: .utf8)
        XCTAssertGreaterThanOrEqual(frames, 3, diagnostics)
        XCTAssertTrue(visible)
        XCTAssertFalse(session.display.showsBootScreen)
        guard frames >= 3 else { return }
        func press(_ down: InputEvent, _ up: InputEvent) {
            let started = session.snapshot().virtualTime
            session.send(down)
            let deadline = Date().addingTimeInterval(20)
            while session.snapshot().virtualTime < started + 384_000_000 / 3 && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            session.send(up)
        }
        press(.powerButton(pressed: true), .powerButton(pressed: false))
        let sleepDeadline = Date().addingTimeInterval(20)
        var asleep = false
        while (!asleep || session.display.isLit) && Date() < sleepDeadline {
            let next = session.newDiagnostics()
            diagnostics += next
            asleep = asleep || next.contains("S5L8922 CPU asleep")
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(asleep, diagnostics)
        XCTAssertFalse(session.display.isLit, diagnostics)
        guard asleep, !session.display.isLit, let panel = dlsym(library, "brighton_ios_gl_panel_lit") else { return XCTFail("panel did not sleep") }
        let panelLit = unsafeBitCast(panel, to: (@convention(c) (Int32) -> Void).self)
        panelLit(0)
        EmulationSession.unpaced = false
        press(.homeButton(pressed: true), .homeButton(pressed: false))
        let wakeDeadline = Date().addingTimeInterval(20)
        while !session.display.isLit && Date() < wakeDeadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(session.display.isLit, session.newDiagnostics())
        panelLit(1)
        var woke = false
        while !woke && Date() < wakeDeadline {
            var width: UInt32 = 0, height: UInt32 = 0
            let status = pixels.withUnsafeMutableBufferPointer { frame($0.baseAddress, UInt32($0.count), &width, &height) }
            if status == 0 {
                XCTAssertEqual(width, 320)
                XCTAssertEqual(height, 480)
                woke = pixels.enumerated().contains { $0.offset % 4 != 3 && $0.element > 16 }
            } else { XCTAssertEqual(status, 1) }
            if !woke { Thread.sleep(forTimeInterval: 0.02) }
        }
        XCTAssertTrue(woke, session.newDiagnostics())
        XCTAssertFalse(session.display.showsBootScreen)
        if woke {
            var ppm = Data("P6\n320 480\n255\n".utf8)
            for offset in stride(from: 0, to: pixels.count, by: 4) { ppm.append(contentsOf: pixels[offset..<offset + 3]) }
            try ppm.write(to: folder.appendingPathComponent("gpu-wake.ppm"), options: .atomic)
        }
        XCTAssertTrue(session.stop().storageFlushed)
        guard let hasFrame = dlsym(library, "brighton_ios_gl_has_frame") else { return XCTFail("missing frame query") }
        XCTAssertEqual(unsafeBitCast(hasFrame, to: (@convention(c) () -> Int32).self)(), 0)
        diagnostics += session.newDiagnostics()
        XCTAssertFalse(diagnostics.contains("cleanup failed"), diagnostics)
        try diagnostics.write(to: folder.appendingPathComponent("diagnostics.txt"), atomically: true, encoding: .utf8)
#else
        throw XCTSkip("the host EGL probe requires Linux")
#endif
    }

    static func hostBackend(_ environment: [String: String]) throws -> BrightonGLBackend? {
#if os(Linux)
        // BRIGHTON_GL_HOST_LIBRARY is the host driver of `make ios-gl-host-library`
        guard let libraryPath = environment["BRIGHTON_GL_HOST_LIBRARY"] else { return nil }
        guard let library = dlopen(libraryPath, RTLD_NOW | RTLD_LOCAL) else { throw CocoaError(.executableLink) }
        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let found = dlsym(library, name) else { throw CocoaError(.executableLink) }
            return unsafeBitCast(found, to: type)
        }
        return BrightonGLBackend(
            create: try symbol("brighton_ios_gl_create", as: BrightonGLCreateFunction.self),
            destroy: try symbol("brighton_ios_gl_destroy", as: BrightonGLContextFunction.self),
            error: try symbol("brighton_ios_gl_error", as: BrightonGLErrorFunction.self),
            arity: try symbol("brighton_ios_gl_arity", as: BrightonGLContextFunction.self),
            string: try symbol("brighton_ios_gl_string", as: BrightonGLStringFunction.self),
            execute: try symbol("brighton_test_execute", as: BrightonGLExecuteFunction.self),
            imageBind: try symbol("brighton_test_image_bind", as: BrightonGLImageBindFunction.self),
            imageUpload: try symbol("brighton_test_image_upload", as: BrightonGLImageUploadFunction.self),
            imagePresent: try symbol("brighton_ios_gl_image_present", as: BrightonGLImagePresentFunction.self),
            drawable: try symbol("brighton_ios_gl_drawable", as: BrightonGLDrawableFunction.self),
            imageRead: try symbol("brighton_ios_gl_image_read", as: BrightonGLImageReadFunction.self))
#else
        return nil
#endif
    }

    /// installs tests/ios/gl_app (built into BRIGHTON_IOS3_GL_APP) as a system application and has SpringBoard launch it, then
    /// saves what the software compositor draws as a ppm in BRIGHTON_IOS3_GL_OUTPUT
    func testGLApplicationReachesTheSoftwareCompositor() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let input = environment["BRIGHTON_IOS3_INPUT"], let app = environment["BRIGHTON_IOS3_GL_APP"],
              let output = environment["BRIGHTON_IOS3_GL_OUTPUT"] else {
            throw XCTSkip("set BRIGHTON_IOS3_INPUT, BRIGHTON_IOS3_GL_APP (the output directory of tests/ios/gl_app/build.sh) and BRIGHTON_IOS3_GL_OUTPUT")
        }
        let original = URL(fileURLWithPath: input), folder = URL(fileURLWithPath: output), bundle = URL(fileURLWithPath: app)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let disk = folder.appendingPathComponent("disk.hfs")
        if FileManager.default.fileExists(atPath: disk.path) { try FileManager.default.removeItem(at: disk) }
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: original.appendingPathComponent("disk.hfs"))))
        try builder.addFolder("/Applications/GLApp.app", owner: 0, group: 0, mode: 0o755)
        try builder.installFile("/Applications/GLApp.app/GLApp", contents: Array(Data(contentsOf: bundle.appendingPathComponent("GLApp"))), owner: 0, group: 0, mode: 0o755)
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: bundle.appendingPathComponent("Info.plist")), format: nil)
        try builder.installFile("/Applications/GLApp.app/Info.plist", contents: Array(PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)),
                                owner: 0, group: 0, mode: 0o644)
        // no lock screen and no auto lock: the host has no touch input to slide it away on this device
        try builder.editPropertyList(BrightonDiskEditor.springBoardPreferences) { plist in
            plist["SBDontLockEver"] = true
            plist["SBDontLockAfterCrash"] = true
            plist["SBAutoLockTime"] = -1
        }
        // SpringBoard lists the applications of its installation cache, built here as the disk editor does
        try BrightonApplicationRegistration.update(in: builder)
        let caches = "/private/var/mobile/Library/Caches"
        if builder.isFolder(at: caches) {
            for name in try builder.children(of: caches).map(\.name) where name.hasPrefix("com.apple.LaunchServices-") || name == "com.apple.IconsCache" {
                try builder.remove(caches + "/" + name)
            }
        }
        try builder.installFile("/usr/libexec/brighton_glapp_launcher", contents: Array(Data(contentsOf: bundle.appendingPathComponent("glapp-launcher"))), owner: 0, group: 0, mode: 0o755)
        let job: [String: Any] = ["Label": "dev.brighton.glapplauncher", "RunAtLoad": true,
            "ProgramArguments": ["/usr/libexec/brighton_glapp_launcher", environment["BRIGHTON_IOS3_GL_LAUNCH"] ?? "dev.brighton.glapp", environment["BRIGHTON_IOS3_GL_DELAY"] ?? "75"] + (environment["BRIGHTON_IOS3_GL_CRASH"] != nil ? ["crash"] : []),
            "StandardOutPath": "/var/log/brighton-glapp-launcher.log", "StandardErrorPath": "/var/log/brighton-glapp-launcher.log"]
        try builder.installFile("/System/Library/LaunchDaemons/dev.brighton.glapplauncher.plist",
            contents: Array(PropertyListSerialization.data(fromPropertyList: job, format: .binary, options: 0)), owner: 0, group: 0, mode: 0o644)
        try builder.write(to: disk, freeSpace: 64 << 20)
        let session = try EmulationSession(kernel: Data(contentsOf: original.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: original.appendingPathComponent("tree.bin")), rootFilesystem: disk, persistent: true,
            glBackend: try Self.hostBackend(environment))
        session.start()
        defer { session.stop() }
        let seconds = Double(environment["BRIGHTON_IOS3_GL_SECONDS"] ?? "") ?? 200
        let deadline = Date().addingTimeInterval(seconds)
        var diagnostics = "", shots = 0, nextShot = Date().addingTimeInterval(Double(environment["BRIGHTON_IOS3_GL_FIRST_SHOT"] ?? "") ?? 30)
        let width = session.device.panelWidth, height = session.device.panelHeight
        func capture(_ name: String) throws {
            var pixels = [UInt32](repeating: 0, count: width * height)
            pixels.withUnsafeMutableBytes { session.display.copyCurrentFrame(into: $0) }
            var data = Data("P6\n\(width) \(height)\n255\n".utf8)
            for pixel in pixels { data.append(contentsOf: [UInt8(pixel >> 16 & 255), UInt8(pixel >> 8 & 255), UInt8(pixel & 255)]) }
            try data.write(to: folder.appendingPathComponent(name))
        }
        var wasLit = false, lastShot = Date.distantPast
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            diagnostics += session.newDiagnostics()
            let lit = session.display.isLit
            if lit != wasLit {
                print("display lit=\(lit) layers=\(session.display.activeLayers.count) virtual=\(session.snapshot().virtualTime / 1_000_000)ms")
                wasLit = lit
            }
            if lit, Date().timeIntervalSince(lastShot) >= 2 {
                try capture("shot-\(shots).ppm")
                print("shot \(shots) at virtual \(session.snapshot().virtualTime / 1_000_000)ms")
                shots += 1
                lastShot = Date()
            }
        }
        XCTAssertTrue(session.stop().storageFlushed)
        print(diagnostics)
        let after = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        for path in ["/private/var/log/brighton-glapp-launcher.log", "/private/var/tmp/brighton-glapp.log"] where after.contains(path) {
            print(path + "\n" + String(decoding: try after.contents(of: path), as: UTF8.self))
        }
        let crashes = "/private/var/mobile/Library/Logs/CrashReporter"
        if after.contains(crashes) {
            for entry in try after.children(of: crashes) where !after.isFolder(at: crashes + "/" + entry.name) {
                print(entry.name + "\n" + String(decoding: try after.contents(of: crashes + "/" + entry.name), as: UTF8.self))
            }
        }
    }
}
