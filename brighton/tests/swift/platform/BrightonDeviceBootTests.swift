import Foundation
import XCTest
@testable import BrightonEngine

private final class BrightonBootSerial: SerialLink {
    private var line = [UInt8]()
    func transmit(_ bytes: UnsafeRawBufferPointer) -> Int {
        for byte in bytes {
            if byte == 10 || line.count == 4096 {
                print("serial " + String(decoding: line, as: UTF8.self))
                line.removeAll(keepingCapacity: true)
            } else { line.append(byte) }
        }
        return bytes.count
    }
    func receive(into buffer: UnsafeMutableRawBufferPointer) -> Int { 0 }
}

// opt-in: boots a prepared disk directory (kernel.macho, tree.bin, disk.hfs) of any device and prints
// the kernel log and diagnostics. BRIGHTON_BOOT_IOS names the directory, BRIGHTON_BOOT_OUT receives
// frame.ppm, BRIGHTON_BOOT_SECONDS bounds the run
final class BrightonDeviceBootTests: XCTestCase {
    func testBootLog() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["BRIGHTON_BOOT_IOS"] else {
            throw XCTSkip("set BRIGHTON_BOOT_IOS to a prepared ios directory")
        }
        let directory = URL(fileURLWithPath: path)
        let output = environment["BRIGHTON_BOOT_OUT"].map { URL(fileURLWithPath: $0) }
        EmulationSession.unpaced = environment["BRIGHTON_BOOT_UNPACED"] != nil
        defer { EmulationSession.unpaced = false }
        EmulationSession.collectingData = environment["BRIGHTON_BOOT_LAUNCHES"] != nil
        defer { EmulationSession.collectingData = false }
        let seconds = environment["BRIGHTON_BOOT_SECONDS"].flatMap(Double.init) ?? 120
        let session = try EmulationSession(kernel: Data(contentsOf: directory.appendingPathComponent("kernel.macho")),
                                           deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin")),
                                           rootFilesystem: directory.appendingPathComponent("disk.hfs"), persistent: environment["BRIGHTON_BOOT_PERSIST"] != nil,
                                           network: environment["BRIGHTON_BOOT_SSH_PORT"] != nil,
                                           ramBytes: environment["BRIGHTON_BOOT_RAM_MIB"].flatMap(Int.init).map { $0 << 20 },
                                           bootArguments: environment["BRIGHTON_BOOT_ARGS"].map { KernelBootstrap.ramDiskBootArguments + " " + $0 })
        if environment["BRIGHTON_BOOT_SERIAL"] != nil { session.platform.networkUART.link = BrightonBootSerial() }
        if let calls = environment["BRIGHTON_BOOT_CALLS"] {
            let after = environment["BRIGHTON_BOOT_CALLS_AFTER"].flatMap(Double.init) ?? 0
            func strings(_ cpu: ARMv7CPU) -> String {
                guard environment["BRIGHTON_BOOT_CALL_STRINGS"] != nil else { return "" }
                return (0..<4).compactMap { register -> String? in
                    guard let string = BrightonIOSLaunches.path(at: cpu.registers[register], cpu: cpu),
                          string.count > 2, string.unicodeScalars.allSatisfy({ (32...126).contains($0.value) || $0.value == 10 || $0.value == 9 }) else { return nil }
                    return " r\(register)=" + string.debugDescription
                }.joined()
            }
            let fields = (environment["BRIGHTON_BOOT_CALL_FIELDS"] ?? "").split(separator: ",").prefix(8).compactMap { field -> (String, [UInt32])? in
                let parts = field.split(separator: "/")
                let offsets = parts.compactMap { UInt32($0, radix: 16) }
                return !offsets.isEmpty && offsets.count == parts.count && offsets.count <= 4 ? (String(field), offsets) : nil
            }
            let kernel = try Data(contentsOf: directory.appendingPathComponent("kernel.macho"))
            let names = calls.split(separator: ",").map(String.init)
            var functions = KernelEntries.symbols(in: kernel, named: Set(names))
            for name in names {
                if let address = UInt32(name, radix: 16) { functions[name] = address & ~1 }
            }
            for (name, address) in functions {
                var count = 0
                let previous = session.cpu.nativeFunctions[address]
                session.cpu.nativeFunctions[address] = { cpu in
                    guard Double(cpu.virtualTime) / 384_000_000 >= after else { return previous?(cpu) ?? false }
                    count += 1
                    if count <= 8 {
                        let base = cpu.registers[0]
                        func values(_ cpu: ARMv7CPU) -> String {
                            fields.map { name, offsets in
                                let value = offsets.reduce(Optional(base)) { address, offset in
                                    address.flatMap { try? cpu.readData($0 &+ offset, width: 4) }
                                }
                                return name + "=" + (value.map { String(format: "%08x", $0) } ?? "--------")
                            }.joined(separator: " ")
                        }
                        print(name + " " + (0..<4).map { String(format: "%08x", cpu.registers[$0]) }.joined(separator: " ")
                            + String(format: " lr=%08x ", cpu.registers.lr) + values(cpu) + strings(cpu))
                        let returned = cpu.registers.lr & ~1
                        let priorReturn = cpu.nativeFunctions[returned]
                        cpu.nativeFunctions[returned] = { cpu in
                            print(name + String(format: " returned %08x ", cpu.registers[0]) + values(cpu) + strings(cpu))
                            cpu.nativeFunctions[returned] = priorReturn
                            return priorReturn?(cpu) ?? false
                        }
                    }
                    return previous?(cpu) ?? false
                }
            }
        }
        if environment["BRIGHTON_BOOT_TIMEBASE"] != nil {
            let kernel = try Data(contentsOf: directory.appendingPathComponent("kernel.macho"))
            for (name, address) in KernelEntries.symbols(in: kernel, named: ["_ml_init_timebase", "_mdevadd", "_PE_init_platform", "_fleh_irq"]) {
                var seen = 0
                session.cpu.nativeFunctions[address] = { cpu in
                    seen += 1
                    if name == "_fleh_irq" {
                        if seen < 25 {
                            print("irq " + (0..<3).map { String(format: "%08x", session.platform.interruptController.readRegister(at: UInt32($0) * 0x10000)) }.joined(separator: " "))
                        }
                        return false
                    }
                    print(name + " " + (0..<4).map { String(format: "%08x", cpu.registers[$0]) }.joined(separator: " "))
                    if name == "_ml_init_timebase", let physical = try? cpu.translatedAddress(cpu.registers[2], access: .read) {
                        print(String(format: "timer physical %08x", physical))
                    }
                    return false
                }
            }
        }
        if environment["BRIGHTON_BOOT_I2C"] != nil {
            session.platform.i2c0.log = { print("i2c0 " + $0) }
            session.platform.i2c2.log = { print("i2c2 " + $0) }
        }
        if environment["BRIGHTON_BOOT_DISPLAY"] != nil {
            session.platform.displayPipe.traceWrite = { print("pipe " + $0) }
            session.platform.m2CLCD?.traceWrite = { print($0) }
            session.platform.m2Scaler?.traceWrite = { print($0) }
            session.platform.h2pDART?.traceWrite = { print("dart0 " + $0) }
            session.platform.h2pDART1?.traceWrite = { print("dart1 " + $0) }
        }
        if environment["BRIGHTON_BOOT_SPI"] != nil {
            session.platform.spi1.traceWrite = { print("spi " + $0) }
            session.platform.touch.traceTransaction = { print("touch " + $0) }
            session.platform.cdma.traceAccess = { print("cdma " + $0) }
        }
        if environment["BRIGHTON_BOOT_IOP"] != nil { session.platform.iop.log = { print($0) } }
        if environment["BRIGHTON_BOOT_SAMPLE"] != nil, let exec = session.entries.launches.first(where: { $0.kind == "exec" }) {
            // the first time launchd runs /usr/bin/sample it is handling a fatal signal: print its user stack
            var done = false
            let previous = session.cpu.nativeFunctions[exec.address]
            session.cpu.nativeFunctions[exec.address] = { cpu in
                if !done, let path = BrightonIOSLaunches.path(at: (try? cpu.readData(cpu.registers[1], width: 4)) ?? 0, cpu: cpu), path == "/usr/bin/sample" {
                    done = true
                    let sp = cpu.bankedSP[0x10] ?? cpu.bankedSP[0x1F] ?? 0
                    var words: [String] = []
                    for index in 0..<1200 {
                        let address = sp &+ UInt32(index * 4)
                        guard let physical = try? ARMv7MMU.translate(virtualAddress: address, access: .read, ttbcr: cpu.cp15.userTTBCR,
                                ttbr0: cpu.cp15.userTTBR0, ttbr1: cpu.cp15.ttbr1, dacr: cpu.cp15.dacr, memory: cpu.memory, privileged: true),
                              let word = try? cpu.memory.readWord32(at: physical) else { break }
                        words.append(String(format: "%08x", word))
                    }
                    let count = cpu.recentUserAbortCount, aborts = cpu.recentUserAborts
                    print("recent user aborts (newest last): " + (max(0, count - 16)..<count).map {
                        let entry = aborts[$0 % 16]
                        return String(format: "pc=%08x addr=%08x %@", entry.pc, entry.address, entry.write ? "w" : "r")
                    }.joined(separator: ", "))
                    print("launchd crash user sp \(String(sp, radix: 16)): " + words.joined(separator: " "))
                }
                return previous?(cpu) ?? false
            }
        }
        if let text = environment["BRIGHTON_BOOT_USER_HOOK"].flatMap({ UInt32($0, radix: 16) }) {
            // prints r0-r3 and the words r1 and r2 point at, where a user function at this address of the current process starts
            var count = 0
            // the process may be slid by any number of pages, so every page's copy of the address is watched
            for slide in stride(from: UInt32(0), to: 0x80_0000, by: 0x1000) where slide > 0 || text > 0 {
              let address = text &+ slide
              session.cpu.nativeFunctions[address] = { cpu in
                func raw(_ address: UInt32) -> UInt32? {
                    guard let physical = try? ARMv7MMU.translate(virtualAddress: address, access: .read, ttbcr: cpu.cp15.userTTBCR,
                            ttbr0: cpu.cp15.userTTBR0, ttbr1: cpu.cp15.ttbr1, dacr: cpu.cp15.dacr, memory: cpu.memory, privileged: true) else { return nil }
                    return try? cpu.memory.readWord32(at: physical)
                }
                // a signal handler: r0 is the signal and the first word of the siginfo in r1 repeats it
                guard (1...31).contains(cpu.registers[0]), raw(cpu.registers[1]) == cpu.registers[0] else { return false }
                count += 1
                guard count <= 6 else { return false }
                func word(_ address: UInt32) -> String {
                    guard let physical = try? ARMv7MMU.translate(virtualAddress: address, access: .read, ttbcr: cpu.cp15.userTTBCR,
                            ttbr0: cpu.cp15.userTTBR0, ttbr1: cpu.cp15.ttbr1, dacr: cpu.cp15.dacr, memory: cpu.memory, privileged: true),
                          let value = try? cpu.memory.readWord32(at: physical) else { return "--------" }
                    return String(format: "%08x", value)
                }
                print(String(format: "user hook %08x: r0=%08x r1=%08x r2=%08x r3=%08x lr=%08x", address, cpu.registers[0], cpu.registers[1],
                             cpu.registers[2], cpu.registers[3], cpu.registers.lr))
                print("  r1: " + (0..<12).map { word(cpu.registers[1] &+ UInt32($0 * 4)) }.joined(separator: " "))
                print("  r2: " + (0..<24).map { word(cpu.registers[2] &+ UInt32($0 * 4)) }.joined(separator: " "))
                if let context = raw(cpu.registers[2] &+ 28) {
                    // mcontext: exception state (far, esr, exception), then r0-r12, sp, lr, pc, cpsr
                    print("  mcontext \(String(context, radix: 16)): " + (0..<22).map { word(context &+ UInt32($0 * 4)) }.joined(separator: " "))
                    if let sp = raw(context &+ 64) {
                        print("  stack at sp: " + (0..<64).map { word(sp &+ UInt32($0 * 4)) }.joined(separator: " "))
                    }
                }
                return false
              }
            }
        }
        var undefinedReported = 0
        session.cpu.userUndefinedInstructionHandler = { address, word in
            undefinedReported += 1
            if undefinedReported <= 20 { print(String(format: "user undefined instruction %08x at %08x", word, address)) }
        }
        if let port = environment["BRIGHTON_BOOT_SSH_PORT"].flatMap(UInt16.init) {
            print("ios ssh on host port \(try session.openForward(hostPort: port, iosPort: 22, lan: false))")
        }
        print("booting \(session.device.identifier) \(session.device.panelWidth)x\(session.device.panelHeight), kernel panic entries \(session.entries.panic.keys.sorted().map { String($0, radix: 16) }) boot \(session.entries.shutdown.map { String($0, radix: 16) } ?? "none")")
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        var frameNumber = 0
        func writeFrame() throws {
            guard let output else { return }
            let width = session.device.panelWidth, height = session.device.panelHeight
            var pixels = [UInt32](repeating: 0, count: width * height)
            pixels.withUnsafeMutableBytes { session.display.copyCurrentFrame(into: $0) }
            var data = Data("P6\n\(width) \(height)\n255\n".utf8)
            for pixel in pixels {
                data.append(UInt8(truncatingIfNeeded: pixel >> 16))
                data.append(UInt8(truncatingIfNeeded: pixel >> 8))
                data.append(UInt8(truncatingIfNeeded: pixel))
            }
            try data.write(to: output.appendingPathComponent("frame.ppm"), options: .atomic)
            if environment["BRIGHTON_BOOT_FRAMES"] != nil {
                print("frame \(frameNumber) lit \(session.display.isLit) layers \(session.display.activeLayers)")
                try data.write(to: output.appendingPathComponent(String(format: "frame-%03d.ppm", frameNumber)), options: .atomic)
                frameNumber += 1
            }
        }
        session.start()
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(seconds)
        var lastFrame = Date.distantPast
        var homePressed = false
        while Date() < deadline {
            let diagnostics = session.newDiagnostics()
            if !diagnostics.isEmpty { print(diagnostics, terminator: "") }
            let messages = session.newKernelMessages()
            if !messages.isEmpty { print(messages, terminator: "") }
            let launches = session.newLaunches()
            if !launches.isEmpty { print(launches.split(separator: "\n").map { "ios launch " + $0 }.joined(separator: "\n")) }
            let state = session.snapshot().state
            if state != .running {
                print("session ended: \(state)")
                break
            }
            if output != nil, Date().timeIntervalSince(lastFrame) > 5 {
                lastFrame = Date()
                try writeFrame()
            }
            if environment["BRIGHTON_BOOT_HOME"] != nil, !homePressed, deadline.timeIntervalSinceNow < seconds - (environment["BRIGHTON_BOOT_HOME_AT"].flatMap(Double.init) ?? 20) {
                homePressed = true
                session.send(.homeButton(pressed: true))
                Thread.sleep(forTimeInterval: 0.3)
                session.send(.homeButton(pressed: false))
                print("home button pressed, panel lit \(session.display.isLit)")
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        try writeFrame()
        // BRIGHTON_BOOT_PEEK lists kernel virtual addresses (hex) whose words are printed at the end
        for text in (environment["BRIGHTON_BOOT_PEEK"] ?? "").split(separator: ",") {
            guard let address = UInt32(text, radix: 16) else { continue }
            let physical = session.device.physical(fromKernelVirtual: address)
            print(String(format: "peek %08x = %08x", address, (try? session.memoryBus.readWord32(at: physical)) ?? 0xDEAD_DEAD))
        }
        print("panel lit \(session.display.isLit), swaps \(session.platform.displayPipe.swapCount)")
        for index in 0..<2 {
            let layer = session.display.layer(index)
            print(String(format: "layer %d control %08x address %08x stride %d size %dx%d", index, layer.control, layer.address, layer.stride, layer.width, layer.height))
        }
        let layerZero = session.display.layer(0)
        let dart = session.platform.dart2
        if let physical = dart.translate(layerZero.address, stream: DisplayScanout.clcdStream, memory: session.memoryBus) {
            let pixels = (try? session.memoryBus.readBytes(layerZero.stride * layerZero.height, at: physical)) ?? Data()
            print(String(format: "layer 0 maps to %08x, %d of %d bytes nonzero", physical, pixels.filter { $0 != 0 }.count, pixels.count))
        } else {
            print(String(format: "layer 0 address %08x does not translate, dart segments %@", layerZero.address, dart.hasSegments(stream: DisplayScanout.clcdStream) ? "set" : "unset"))
        }
        print(String(format: "cpu pc=%08x lr=%08x cpsr=%08x idle %.1f s", session.cpu.registers.pc, session.cpu.registers.lr,
                     session.cpu.cpsr.rawValue, Double(session.idleNanoseconds) / 1e9))
        let finished = session.snapshot()
        switch finished.state {
        case .panicked, .halted: XCTFail("ios boot failed: \(finished.state)")
        default: break
        }
        print("virtual seconds \(Double(finished.virtualTime) / 384_000_000), retired \(finished.retiredInstructions)")
    }
}
