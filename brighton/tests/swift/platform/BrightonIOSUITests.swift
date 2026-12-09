import Foundation
import XCTest
@testable import BrightonEngine
#if os(Linux)
import Glibc
#endif

// opt-in device input probe, snapshots and crash reports stay in the supplied directory
final class BrightonIOSUITests: XCTestCase {
    func testIOSApplicationProbe() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_UI_IOS"],
              let probePath = ProcessInfo.processInfo.environment["BRIGHTON_UI_PROBE"] else {
            throw XCTSkip("set BRIGHTON_UI_IOS and BRIGHTON_UI_PROBE for an interactive ios application probe")
        }
        let directory = URL(fileURLWithPath: path), probe = URL(fileURLWithPath: probePath)
        let disk = directory.appendingPathComponent("disk.hfs")
        var glBackend: BrightonGLBackend?
        var glLibrary: UnsafeMutableRawPointer?
        var frameProbe: (@convention(c) (UnsafeMutablePointer<UInt8>?, UInt32, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> Int32)?
#if os(Linux)
        // BRIGHTON_GL_HOST_LIBRARY selects the host GL driver, the ios then needs CA_ENABLE_OGL=1
        if let libraryPath = ProcessInfo.processInfo.environment["BRIGHTON_GL_HOST_LIBRARY"] {
            guard let library = dlopen(libraryPath, RTLD_NOW | RTLD_LOCAL) else { throw CocoaError(.executableLink) }
            glLibrary = library
            func symbol<T>(_ name: String, as type: T.Type) throws -> T {
                guard let found = dlsym(library, name) else { throw CocoaError(.executableLink) }
                return unsafeBitCast(found, to: type)
            }
            glBackend = BrightonGLBackend(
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
            frameProbe = try symbol("brighton_test_frame", as: (@convention(c) (UnsafeMutablePointer<UInt8>?, UInt32, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> Int32).self)
        }
#endif
        if glBackend != nil || ProcessInfo.processInfo.environment["BRIGHTON_UI_SSH_PORT"] != nil {
            let device = try XCTUnwrap(BrightonDevice.identify(deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin"))))
            _ = try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: disk, device: device)
        }
        let wifiConnected = ProcessInfo.processInfo.environment["BRIGHTON_UI_WIFI"] == "1"
        let session = try EmulationSession(kernel: Data(contentsOf: directory.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin")),
            rootFilesystem: disk, persistent: true, network: true, glBackend: glBackend, networkControl: wifiConnected ? BrightonWiFiBridge() : nil)
        try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: true)
        // explicit fixtures exercise the external control protocol instead of the default host adapter
        func connected(_ message: [UInt8]) -> [UInt8] {
            var state = message
            BrightonWiFiBridge.put(3, in: &state, at: 16)
            BrightonWiFiBridge.put(1, in: &state, at: 20)
            BrightonWiFiBridge.put(1, in: &state, at: 96)
            BrightonWiFiBridge.put(UInt32(bitPattern: -40), in: &state, at: 100)
            BrightonWiFiBridge.put(2412, in: &state, at: 104)
            let name = Array("Brighton probe".utf8)
            BrightonWiFiBridge.put(UInt32(name.count), in: &state, at: 108)
            state.replaceSubrange(112..<(112 + name.count), with: name)
            let mac = Array("12:34:56:78:9a:bc".utf8)
            state.replaceSubrange(144..<(144 + mac.count), with: mac)
            BrightonWiFiBridge.put(0, in: &state, at: 12)
            return state
        }
        func answerWiFi() {
            guard wifiConnected, var request = session.wifi.next() else { return }
            let operation = BrightonWiFiBridge.word(request, 4)
            if operation == 1 || operation == 4 { request = connected(request) }
            BrightonWiFiBridge.put(0, in: &request, at: 12)
            _ = session.wifi.reply(request)
        }
        if wifiConnected {
            var first = [UInt8](repeating: 0, count: BrightonWiFiBridge.size)
            BrightonWiFiBridge.put(1, in: &first, at: 0)
            BrightonWiFiBridge.put(1, in: &first, at: 4)
            XCTAssertTrue(session.wifi.reply(connected(first)))
        }
        // BRIGHTON_UI_SSH_PORT forwards that host port to the ios sshd, so that a shell can install and start an
        // app in the booted ios while the probe runs
        if let port = ProcessInfo.processInfo.environment["BRIGHTON_UI_SSH_PORT"].flatMap(UInt16.init) {
            print("ios ssh on host port \(try session.openForward(hostPort: port, iosPort: 22, lan: false))")
        }
        if ProcessInfo.processInfo.environment["BRIGHTON_GL_TRACE"] != nil {
            let memory = IOSPageCache(cpu: session.cpu)
            var recorded: [UInt32: Int] = [:]
            for address: UInt32 in [0x34F72AE0, 0x34F72DE4, 0x34F7305C, 0x34F70E44, 0x34F70EC4] {
                session.cpu.nativeFunctions[address] = { cpu in
                    let count = recorded[address, default: 0]
                    recorded[address] = count + 1
                    if count < 128 {
                        memory.begin()
                        let r0 = cpu.registers[0], r1 = cpu.registers[1], r2 = cpu.registers[2]
                        let client = address == 0x34F70E44 || address == 0x34F70EC4 ? r0 : memory.read32(r1 &+ 8) ?? 0
                        let destination = memory.read32(r2 &+ 8) ?? 0
                        let key = memory.read32(client &+ 24) ?? 0, destinationKey = memory.read32(destination &+ 24) ?? 0
                        let line = String(format: "ios IOSurface call %08x r0 %08x r1 %08x r2 %08x key %u dst %u\n", address, r0, r1, r2, key, destinationKey)
                        FileHandle.standardError.write(Data(line.utf8))
                    }
                    return false
                }
            }
        }
        let profiling = ProcessInfo.processInfo.environment["BRIGHTON_PROFILE_IOS"] != nil
        DBTEngine.recordBlocks = profiling
        DBTEngine.profileInterpreted = profiling
        // the developer option "collect data" as the app turns it on, BRIGHTON_COLLECT prints what it gathers
        let collecting = ProcessInfo.processInfo.environment["BRIGHTON_COLLECT"] != nil
        EmulationSession.collectingData = collecting
        DBTEngine.measureTranslation = collecting
        DBTEngine.timeInterpreted = collecting || ProcessInfo.processInfo.environment["BRIGHTON_TIME_INTERPRETED"] != nil
        // the gl driver's own counters, which the app reads through the same functions
        if collecting, let library = glLibrary, let enable = dlsym(library, "brighton_stats_enable") {
            unsafeBitCast(enable, to: (@convention(c) (Int32) -> Void).self)(1)
        }
        session.start()
        defer {
            session.stop(); DBTEngine.recordBlocks = false; DBTEngine.profileInterpreted = false; DBTEngine.timeInterpreted = false
            DBTEngine.measureTranslation = false; EmulationSession.collectingData = false
        }
        let panelWidth = session.device.panelWidth, panelHeight = session.device.panelHeight
        var consumed = 0, frameNumber = 0, gpuFrames = 0
        var gpuHasContent = false
        let frameEvery = ProcessInfo.processInfo.environment["BRIGHTON_UI_FRAME_EVERY"].flatMap(Int.init).map { max($0, 1) } ?? 8
        var audioSamples: UInt64 = 0, audioPeak: Float = 0
        var audioBuffer = [Float](repeating: 0, count: 32768)
        let seconds = ProcessInfo.processInfo.environment["BRIGHTON_UI_SECONDS"].flatMap(Double.init) ?? 150
        let deadline = Date().addingTimeInterval(seconds)
        let stop = probe.appendingPathComponent("stop")
        while Date() < deadline, !FileManager.default.fileExists(atPath: stop.path) {
            answerWiFi()
            let commands = probe.appendingPathComponent("input.json")
            if FileManager.default.fileExists(atPath: commands.path) {
                let data = try Data(contentsOf: commands)
                guard data.count < 65536 else { throw CocoaError(.fileReadTooLarge) }
                let inputs = try JSONDecoder().decode([[Double]].self, from: data)
                for input in inputs.dropFirst(consumed) {
                    guard input.count == 3 else { continue }
                    if input[0] == 3 { session.send(.homeButton(pressed: input[1] != 0)) }
                    else if input[0] == 4 { session.send(.powerButton(pressed: input[1] != 0)) }
                    else if input[0] == 5 { session.send(.volumeUp(pressed: input[1] != 0)) }
                    else if input[0] == 6 { session.send(.volumeDown(pressed: input[1] != 0)) }
                    else {
                        let point = TouchPoint(x: input[1], y: input[2], touchID: 0)
                        switch input[0] {
                        case 0: session.send(.touchBegan(point))
                        case 1: session.send(.touchMoved(point))
                        case 2: session.send(.touchEnded(point))
                        default: break
                        }
                    }
                }
                consumed = inputs.count
            }
            if frameNumber % frameEvery == 0, !session.display.isLit {
                try (Data("P6\n\(panelWidth) \(panelHeight)\n255\n".utf8) + Data(count: panelWidth * panelHeight * 3)).write(to: probe.appendingPathComponent("frame.ppm"), options: .atomic)
            } else if frameNumber % frameEvery == 0, let frameProbe {
                var rgba = [UInt8](repeating: 0, count: panelWidth * panelHeight * 4)
                var width: UInt32 = 0, height: UInt32 = 0
                let status = rgba.withUnsafeMutableBufferPointer { frameProbe($0.baseAddress, UInt32($0.count), &width, &height) }
                if status == 0, width == panelWidth, height == panelHeight {
                    gpuFrames += 1
                    gpuHasContent = gpuHasContent || rgba.enumerated().contains { $0.offset % 4 != 3 && $0.element > 16 }
                    var data = Data("P6\n\(panelWidth) \(panelHeight)\n255\n".utf8)
                    for index in 0..<(panelWidth * panelHeight) { data.append(contentsOf: rgba[index * 4..<index * 4 + 3]) }
                    try data.write(to: probe.appendingPathComponent("frame.ppm"), options: .atomic)
                    try data.write(to: probe.appendingPathComponent("gpu-frame.ppm"), options: .atomic)
                } else if status != 0, status != 1 {
                    throw NSError(domain: "BrightonIOSUIProbe", code: Int(status),
                        userInfo: [NSLocalizedDescriptionKey: "ios GL frame probe failed: \(status)"])
                }
            } else if frameNumber % frameEvery == 0 {
                var pixels = [UInt32](repeating: 0, count: panelWidth * panelHeight)
                pixels.withUnsafeMutableBytes { session.display.copyCurrentFrame(into: $0) }
                var data = Data("P6\n\(panelWidth) \(panelHeight)\n255\n".utf8)
                for pixel in pixels { data.append(UInt8(truncatingIfNeeded: pixel >> 16)); data.append(UInt8(truncatingIfNeeded: pixel >> 8)); data.append(UInt8(truncatingIfNeeded: pixel)) }
                try data.write(to: probe.appendingPathComponent("frame.ppm"), options: .atomic)
            }
            let diagnostics = session.newDiagnostics()
            if !diagnostics.isEmpty { print(diagnostics, terminator: "") }
            let messages = session.newKernelMessages()
            if !messages.isEmpty { print(messages, terminator: "") }
            let launches = session.newLaunches()
            if !launches.isEmpty { print(launches.split(separator: "\n").map { "ios launch " + $0 }.joined(separator: "\n")) }
            let audio = audioBuffer.withUnsafeMutableBufferPointer { session.audio.read(into: $0) }
            audioSamples += UInt64(audio.count)
            for sample in audioBuffer.prefix(audio.count) { audioPeak = max(audioPeak, abs(sample)) }
            if frameNumber % frameEvery == 0 {
                print(session.snapshot().touchDiagnostics)
                var pixels = [UInt32](repeating: 0, count: panelWidth * panelHeight)
                pixels.withUnsafeMutableBytes { session.display.copyCurrentFrame(into: $0) }
                var data = Data("P6\n\(panelWidth) \(panelHeight)\n255\n".utf8)
                for pixel in pixels { data.append(UInt8(truncatingIfNeeded: pixel >> 16)); data.append(UInt8(truncatingIfNeeded: pixel >> 8)); data.append(UInt8(truncatingIfNeeded: pixel)) }
                try data.write(to: probe.appendingPathComponent("cpu-frame.ppm"), options: .atomic)
            }
            frameNumber += 1
            Thread.sleep(forTimeInterval: 0.25)
        }
        XCTAssertTrue(session.stop().storageFlushed)
        if ProcessInfo.processInfo.environment["BRIGHTON_UI_REQUIRE_GL"] == "1" {
            XCTAssertGreaterThan(gpuFrames, 2, "the guest must present successive frames through the host GPU")
            XCTAssertTrue(gpuHasContent, "the guest GPU frames must contain visible content")
        }
        print("ios GPU probe: \(gpuFrames) frames, visible content \(gpuHasContent)")
        let finished = session.snapshot()

        print("ios virtual seconds: \(Double(finished.virtualTime) / 384_000_000), retired \(finished.retiredInstructions), host seconds \(seconds), idle \(Double(session.idleNanoseconds) / 1e9)")
        print("ios audio: \(audioSamples) samples, peak \(audioPeak)")
        if collecting { print("ios statistics: " + session.statistics().map { "\($0.name)=\($0.value)" }.joined(separator: " ")) }
        if collecting, let engine = session.cpu.dbt { print("ios interpreted by the swift fallback:\n" + engine.interpretedTable().joined(separator: "\n")) }
        if collecting, let library = glLibrary, let read = dlsym(library, "brighton_stats_read"),
           let readSlots = dlsym(library, "brighton_stats_read_slots"), let name = dlsym(library, "brighton_stats_slot_name") {
            var values = [UInt64](repeating: 0, count: 64)
            let count = unsafeBitCast(read, to: (@convention(c) (UnsafeMutablePointer<UInt64>?, Int) -> Int).self)(&values, 64)
            print("gl statistics: \(values.prefix(count))")
            var calls = [UInt64](repeating: 0, count: 914), nanoseconds = calls, failed = calls
            var results = [Int32](repeating: 0, count: 914)
            unsafeBitCast(readSlots, to: (@convention(c) (UnsafeMutablePointer<UInt64>?, UnsafeMutablePointer<UInt64>?, UnsafeMutablePointer<UInt64>?, UnsafeMutablePointer<Int32>?) -> Void).self)(&calls, &nanoseconds, &failed, &results)
            let slotName = unsafeBitCast(name, to: (@convention(c) (UInt32) -> UnsafePointer<CChar>?).self)
            for slot in (0..<914).filter({ calls[$0] > 0 }).sorted(by: { nanoseconds[$0] > nanoseconds[$1] }).prefix(8) {
                print("gl slot \(slot) \(slotName(UInt32(slot)).map { String(cString: $0) } ?? "?"): \(calls[slot]) calls, \(nanoseconds[slot] / 1000) us, failed \(failed[slot]) last \(results[slot])")
            }
        }
        if profiling, let engine = session.cpu.dbt {
            let st = engine.statistics
            print("ios translation: blocks=\(st.blocksTranslated) instructions=\(st.iosInstructionsTranslated) code=\(st.codeBytes >> 20)MB flushes=\(st.flushes) retranslated=\(st.retranslated) (\(st.retranslatedBytes >> 20)MB) translate=\(st.translateNanoseconds / 1_000_000)ms")
            print("ios entries=\(engine.statistics.entries) deopts=\(engine.statistics.deopts) interpreted=\(engine.statistics.interpretedInPlace)")
            print("ios in-place time \(engine.statistics.interpretedNanoseconds / 1_000_000)ms, of it leaving the block \(engine.statistics.interpretedExitNanoseconds / 1_000_000)ms in \(engine.statistics.interpretedExits) exits")
            print("ios interpreted kinds: \(engine.interpretedKinds(engine.statistics.interpretedAt).sorted { $0.value > $1.value }.prefix(40))")
            let hot = engine.iosProfile()
            print("ios translations by entries (0, 1, 2-3, 4-15, 16+): \(engine.entryBuckets)")
            print("ios hot blocks: \(hot.sorted { $0.value > $1.value }.prefix(30))")
        }
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        for folder in ["/private/var/mobile/Library/Logs/CrashReporter", "/Library/Logs/CrashReporter"] {
            if builder.isFolder(at: folder) {
                for (name, _) in try builder.children(of: folder) where name.hasSuffix(".plist") || name.hasSuffix(".ips") {
                    let contents = try builder.contents(of: folder + "/" + name)
                    try Data(contents).write(to: probe.appendingPathComponent(name))
                }
            }
        }
    }
}
