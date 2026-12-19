import Foundation
import BrightonHost

#if os(Windows) && arch(x86_64)
/// VideoToolbox on iOS 6 selects the H264H2 plugin, which opens the
/// unavailable AppleH2EncoderDriver IOKit service. Keep VideoToolbox's own
/// compression session, sample-buffer and callback machinery and replace the
/// plugin's hardware driver entry points with a Windows Media Foundation
/// encoder. The plugin's offsets are fixed for the iOS 6.1.6 (10B500) image.
final class BrightonIOSVideoToolbox {
    private static let registerAddress: UInt32 = 0x3348_7074
    private static let compressionEncodeAddress: UInt32 = 0x3348_bce0
    private static let createInstanceOffset: UInt32 = 0x25cc
    private static let driverCreateOffset: UInt32 = 0x94e0
    private static let driverStopOffset: UInt32 = 0x9fe4
    private static let driverDeleteOffset: UInt32 = 0xba10
    private static let startSessionOffset: UInt32 = 0x51ac
    private static let encodeFrameOffset: UInt32 = 0x5c20
    private static let completeFramesOffset: UInt32 = 0x6ed8

    private static let pixelBufferLock: UInt32 = 0x317f_eff4
    private static let pixelBufferUnlock: UInt32 = 0x317f_f1a0
    private static let pixelBufferFormat: UInt32 = 0x317f_fb60
    private static let pixelBufferWidth: UInt32 = 0x317f_f17c
    private static let pixelBufferHeight: UInt32 = 0x317f_f0dc
    private static let pixelBufferPlaneCount: UInt32 = 0x3180_1630
    private static let pixelBufferBase: UInt32 = 0x317f_f124
    private static let pixelBufferStride: UInt32 = 0x317f_f0fc
    private static let pixelBufferPlaneBase: UInt32 = 0x3180_1698
    private static let pixelBufferPlaneStride: UInt32 = 0x3180_16bc

    private static let memcpyResolver: UInt32 = 0x3920_2e20
    private static let uiGetScreenImage: UInt32 = 0x3311_3c64
    private static let cgContextDrawImage: UInt32 = 0x3119_d8f0
    private static let cfRetain: UInt32 = 0x3106_8d1c
    private static let screenImageDrawReturnOffset: UInt32 = 0x62be
    private static let captureClientHeader: [UInt8] = [
        0xCE, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00,
    ]
    private static let captureClientDrawSignature: [UInt8] = [
        0x63, 0x6B, 0x00, 0x21, 0xA0, 0x6B, 0x00, 0x22, 0xCD, 0xE9, 0x00, 0x06,
        0x28, 0x46, 0x01, 0xF0, 0x38, 0xEE, 0x42, 0xF6,
    ]
    private static let cfDictionaryCreateMutable: UInt32 = 0x3106_b1d8
    private static let cfDictionarySetValue: UInt32 = 0x3106_b6d0
    private static let cfDataCreate: UInt32 = 0x3106_ffb0
    private static let cfStringCreateWithCString: UInt32 = 0x3107_38dc
    private static let cfArrayGetValueAtIndex: UInt32 = 0x3106_8514
    private static let cfRelease: UInt32 = 0x3106_a2ac
    private static let cmBlockBufferCreateWithMemoryBlock: UInt32 = 0x3166_0ffc
    private static let cmSampleBufferCreate: UInt32 = 0x3166_4cb8
    private static let cmSampleBufferAttachments: UInt32 = 0x3166_75cc
    private static let cmVideoFormatDescriptionCreate: UInt32 = 0x3166_4070
    private static let vtEmitEncodedFrame: UInt32 = 0x3348_c90c

    private static let keyCallBacksAddress: UInt32 = 0x3941_88d8
    private static let valueCallBacksAddress: UInt32 = 0x3941_8908
    private static let kCFTypeDictionaryKeyCallBacks: UInt32 = 0x3941_88d8
    private static let kCFTypeDictionaryValueCallBacks: UInt32 = 0x3941_8908
    private static let kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: UInt32 = 0x3946_6df8
    private static let kCMFormatDescriptionExtension_FormatName: UInt32 = 0x3946_6e04
    private static let kCMSampleAttachmentKey_NotSync: UInt32 = 0x3946_6e60
    private static let kCFBooleanTrue: UInt32 = 0x3941_b13c
    private static let kCFAllocatorMalloc: UInt32 = 0x3941_8114

    private static let scratchSize = 64
    private static let scratchHeaderLength = 0x0c

    private final class Encoder {
        var session: UInt32 = 0
        var scratch: UInt32 = 0
        var formatDescription: UInt32 = 0
        var encoder: OpaquePointer?
        var width = 0
        var height = 0
        var framesPerSecond = 20
        var bitRate = 2_600_000
        var frameIndex: UInt64 = 0
        var avcc: [UInt8] = []
        var pixelScratch: UnsafeMutableRawPointer?
        var pixelScratchBytes = 0
        var faultBuffer: UInt32 = 0
        var faultBufferBytes = 0
        var memcpyFunction: UInt32 = 0
        deinit {
            if let encoder { brighton_h264_destroy(encoder) }
            pixelScratch?.deallocate()
        }
    }

    private struct Frame {
        let pixelBuffer: UInt32
        let frameKey: UInt32
        let presentationValue: Int64
        let presentationScale: Int32
        let presentationFlags: UInt32
        let durationValue: Int64
        let durationScale: Int32
        let durationFlags: UInt32
    }

    private final class Job {
        let key: UInt32
        let frame: Frame
        var step = 0
        var locked = false
        var pixelFormat: UInt32 = 0
        var width = 0
        var height = 0
        var planes = 0
        var base0: UInt32 = 0
        var base1: UInt32 = 0
        var stride0 = 0
        var stride1 = 0
        var avcc: [UInt8] = []
        var config: [UInt8] = []
        var keyframe = false
        var avccKey: UInt32 = 0
        var avccData: UInt32 = 0
        var atoms: UInt32 = 0
        var extensions: UInt32 = 0
        var formatName: UInt32 = 0
        var blockData: UInt32 = 0
        var blockBuffer: UInt32 = 0
        var sampleBuffer: UInt32 = 0
        var attachments: UInt32 = 0
        var sampleStatus: UInt32 = 0
        init(key: UInt32, frame: Frame) { self.key = key; self.frame = frame }
    }

    private let cpu: ARMv7CPU
    private let slide: UInt32
    private let memory: IOSPageCache
    private let iosCall: BrightonIOSCall
    private let report: (String) -> Void
    private let screenSnapshot: (Int, Int) -> [UInt8]?
    private let malloc: UInt32
    private let memset: UInt32
    private let verbose = ProcessInfo.processInfo.environment["BRIGHTON_VIDEO_TRACE"] == "1"
    private var encoders: [UInt32: Encoder] = [:]
    private var reportedFailure = false
    private var hookedEncoder = false
    private var reportedFirstFrame = false
    private var pluginBase: UInt32 = 0
    private var reportedOuterEncode = 0
    private var cachedScreenImages: [UInt8: UInt32] = [:]
    private var forwardingScreenImageProcess: UInt8?
    private var reportedSkippedDraw = false

    private init(cpu: ARMv7CPU, slide: UInt32, iosCall: BrightonIOSCall, screen: @escaping (Int, Int) -> [UInt8]?,
                 report: @escaping (String) -> Void) {
        self.cpu = cpu
        self.slide = slide
        memory = IOSPageCache(cpu: cpu)
        self.iosCall = iosCall
        screenSnapshot = screen
        self.report = report
        let routines = BrightonIOSGL.Routines.sharedCache(slide: slide)
        malloc = routines.malloc | 1
        memset = routines.memset & ~1
    }

    static func install(on cpu: ARMv7CPU, slide: UInt32, iosCall: BrightonIOSCall,
                        screen: @escaping (Int, Int) -> [UInt8]? = { _, _ in nil },
                        report: @escaping (String) -> Void) {
        guard ProcessInfo.processInfo.environment["BRIGHTON_PROBE_ENCODER"] != "1" else { return }
        let bridge = BrightonIOSVideoToolbox(cpu: cpu, slide: slide, iosCall: iosCall, screen: screen, report: report)
        let address = registerAddress &+ slide
        cpu.nativeFunctions[address] = { [bridge] cpu in
            bridge.register(cpu: cpu)
        }
        cpu.nativeFunctions[compressionEncodeAddress &+ slide] = { [bridge] cpu in
            if bridge.reportedOuterEncode < 5 {
                bridge.reportedOuterEncode += 1
                bridge.report(String(format: "ios video: VT encode session=%08x image=%08x", cpu.registers[0], cpu.registers[1]))
            }
            return false
        }
        cpu.nativeFunctions[uiGetScreenImage &+ slide] = { [bridge] cpu in
            bridge.screenImage(cpu: cpu)
        }
        cpu.nativeFunctions[cgContextDrawImage &+ slide] = { [bridge] cpu in
            bridge.contextDrawImage(cpu: cpu)
        }
    }

    /// A screen capture client asks for a fresh screenshot for every frame, but the
    /// host display already has the live frame and the bridge encodes that.
    /// Reuse one image so the tweak only has to balance its reference count.
    private func screenImage(cpu: ARMv7CPU) -> Bool {
        let process = UInt8(cpu.cp15.contextID & 0xFF)
        if forwardingScreenImageProcess == process {
            forwardingScreenImageProcess = nil
            return false
        }
        if let cached = cachedScreenImages[process], cached != 0 {
            return guest(Self.cfRetain, [cached], cpu) { cpu, result in
                cpu.registers[0] = result != 0 ? result : cached
                return true
            }
        }
        forwardingScreenImageProcess = process
        let address = Self.uiGetScreenImage &+ slide
        return iosCall.call(address | 1, arguments: [], on: cpu) { [unowned self] cpu, result in
            guard result != 0 else {
                cpu.registers[0] = 0
                return true
            }
            return self.guest(Self.cfRetain, [result], cpu) { [unowned self] cpu, retained in
                self.cachedScreenImages[process] = retained != 0 ? retained : result
                cpu.registers[0] = result
                return true
            }
        }
    }

    /// The pixel buffer's drawing is dead work while the host snapshot is
    /// used; skip only the exact known capture-client bitmap draw call.
    private func contextDrawImage(cpu: ARMv7CPU) -> Bool {
        let base = (cpu.registers.lr & ~1) &- Self.screenImageDrawReturnOffset
        guard base & 0xFFF == 0 else { return false }
        memory.begin()
        guard let header = memory.bytes(base, count: 16, access: .execute),
              header == Self.captureClientHeader,
              let signature = memory.bytes(base &+ 0x62AC, count: 20, access: .execute),
              signature == Self.captureClientDrawSignature else { return false }
        if !reportedSkippedDraw {
            reportedSkippedDraw = true
            report("ios video: skipping redundant capture bitmap draw")
        }
        cpu.registers[0] = 0
        return true
    }

    private func noteFailure(_ message: String) {
        if reportedFailure { return }
        reportedFailure = true
        report("ios video: \(message)")
    }

    private func register(cpu: ARMv7CPU) -> Bool {
        guard cpu.registers[0] == 0x6176_6331 else { return false } // 'avc1'
        let create = cpu.registers[1]
        guard create & 1 != 0, hookedEncoder == false else { return false }
        let base = (create & ~1) &- Self.createInstanceOffset
        memory.begin()
        let expected: [UInt8] = [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x0D]
        guard let signature = memory.bytes(base &+ Self.createInstanceOffset, count: expected.count, access: .execute),
              Array(signature.prefix(expected.count)) == expected else { return false }
        hookedEncoder = true
        pluginBase = base
        install(at: base &+ Self.driverCreateOffset) { [unowned self] cpu in self.driverCreate(cpu: cpu) }
        install(at: base &+ Self.driverStopOffset) { [unowned self] cpu in self.driverStop(cpu: cpu) }
        install(at: base &+ Self.driverDeleteOffset) { [unowned self] cpu in self.driverDelete(cpu: cpu) }
        install(at: base &+ Self.startSessionOffset) { [unowned self] cpu in self.startSession(cpu: cpu) }
        install(at: base &+ Self.encodeFrameOffset) { [unowned self] cpu in self.encodeFrame(cpu: cpu) }
        install(at: base &+ Self.completeFramesOffset) { [unowned self] cpu in self.completeFrames(cpu: cpu) }
        report("ios video: H.264 encoder bridge ready")
        return false
    }

    private func install(at address: UInt32, _ handler: @escaping (ARMv7CPU) -> Bool) {
        cpu.nativeFunctions[address] = handler
    }

    private func driverCreate(cpu: ARMv7CPU) -> Bool {
        let slot = cpu.registers[0]
        memory.begin()
        guard slot != 0, memory.write32(slot, at: slot) else {
            noteFailure("video encoder storage is not writable")
            cpu.registers[0] = 0xE000_02C2
            return true
        }
        let encoder = Encoder()
        encoders[slot] = encoder
        return guestAddress(malloc, [512], cpu) { [unowned self] cpu, pointer in
            if pointer == 0 { self.noteFailure("video encoder scratch allocation failed") }
            encoder.scratch = pointer
            cpu.registers[0] = 0
            return true
        }
    }

    private func startSession(cpu: ARMv7CPU) -> Bool {
        let key = cpu.registers[0] &+ 0x18
        if let encoder = encoders[key] {
            encoder.session = cpu.registers[1]
        } else {
            let encoder = Encoder()
            encoder.session = cpu.registers[1]
            encoders[key] = encoder
        }
        if !reportedFirstFrame || verbose {
            report(String(format: "ios video: start encoder=%08x session=%08x", cpu.registers[0], cpu.registers[1]))
        }
        // Leave the session's pixel buffer attributes unset. The original
        // H264H2 start advertises a 4:2:0 input format, which makes
        // VTCompressionSession route BGRA screen frames through the hardware
        // pixel transfer/scaler path that does not exist on this device.
        cpu.registers[0] = 0
        return true
    }

    private func encodeFrame(cpu: ARMv7CPU) -> Bool {
        let key = cpu.registers[0] &+ 0x18
        guard let encoder = encoders[key] else {
            noteFailure("video encoder state is missing")
            cpu.registers[0] = 0
            return true
        }
        memory.begin()
        let stack = cpu.registers.sp
        func word(_ index: Int) -> UInt32 { memory.read32(stack &+ UInt32(index * 4)) ?? 0 }
        let ptsValue = Int64(bitPattern: UInt64(cpu.registers[3]) | UInt64(word(0)) << 32)
        let ptsScale = Int32(bitPattern: word(1))
        let ptsFlags = word(2)
        let durationValue = Int64(bitPattern: UInt64(word(5)) | UInt64(word(6)) << 32)
        let durationScale = Int32(bitPattern: word(7))
        let durationFlags = word(8)
        let flagsPointer = word(12)
        if flagsPointer != 0, let old = memory.read32(flagsPointer) {
            _ = memory.write32(old | 1, at: flagsPointer)
        }
        let frame = Frame(pixelBuffer: cpu.registers[2], frameKey: cpu.registers[1],
                          presentationValue: ptsValue, presentationScale: ptsScale, presentationFlags: ptsFlags,
                          durationValue: durationValue, durationScale: durationScale, durationFlags: durationFlags)
        if verbose || !reportedFirstFrame {
            reportedFirstFrame = true
            report(String(format: "ios video: frame key=%08x image=%08x session=%08x pts=%lld/%d dur=%lld/%d",
                          frame.frameKey, frame.pixelBuffer, encoder.session, ptsValue, ptsScale, durationValue, durationScale))
        }
        return advance(Job(key: key, frame: frame), cpu: cpu)
    }

    private func completeFrames(cpu: ARMv7CPU) -> Bool {
        cpu.registers[0] = 0
        return true
    }

    private func driverStop(cpu: ARMv7CPU) -> Bool {
        if let encoder = encoders[cpu.registers[0]] {
            if let native = encoder.encoder { brighton_h264_destroy(native); encoder.encoder = nil }
        }
        cpu.registers[0] = 0
        return true
    }

    private func driverDelete(cpu: ARMv7CPU) -> Bool {
        let key = cpu.registers[0]
        if let encoder = encoders.removeValue(forKey: key) {
            if let native = encoder.encoder { brighton_h264_destroy(native); encoder.encoder = nil }
        }
        cpu.registers[0] = 0
        return true
    }

    // MARK: guest calls and job state machine

    /// Calls a firmware routine whose address is listed without the shared-cache slide.
    @discardableResult
    private func guest(_ function: UInt32, _ arguments: [UInt32], _ cpu: ARMv7CPU,
                       then completion: @escaping (ARMv7CPU, UInt32) -> Bool) -> Bool {
        return guestAddress(function &+ slide, arguments, cpu, then: completion)
    }

    /// Calls a guest address that already includes the slide and optionally the Thumb bit.
    @discardableResult
    private func guestAddress(_ address: UInt32, _ arguments: [UInt32], _ cpu: ARMv7CPU,
                              then completion: @escaping (ARMv7CPU, UInt32) -> Bool) -> Bool {
        iosCall.call(address | 1, arguments: arguments, on: cpu) { [unowned self] cpu, result in
            self.memory.begin()
            return completion(cpu, result)
        }
    }

    @discardableResult
    private func guestARM(_ address: UInt32, _ arguments: [UInt32], _ cpu: ARMv7CPU,
                          then completion: @escaping (ARMv7CPU, UInt32) -> Bool) -> Bool {
        iosCall.call(address & ~1, arguments: arguments, on: cpu) { [unowned self] cpu, result in
            self.memory.begin()
            return completion(cpu, result)
        }
    }

    private func finish(_ job: Job, cpu: ARMv7CPU, status: UInt32) -> Bool {
        cpu.registers[0] = status
        return true
    }

    private func symbol(_ address: UInt32) -> UInt32 {
        memory.read32(address &+ slide) ?? 0
    }

    private func writeCMTime(at address: UInt32, value: Int64, scale: Int32, flags: UInt32) -> Bool {
        let bits = UInt64(bitPattern: value)
        return memory.write32(UInt32(truncatingIfNeeded: bits), at: address)
            && memory.write32(UInt32(truncatingIfNeeded: bits >> 32), at: address &+ 4)
            && memory.write32(UInt32(bitPattern: scale), at: address &+ 8)
            && memory.write32(flags, at: address &+ 12)
            && memory.write32(0, at: address &+ 16)
            && memory.write32(0, at: address &+ 20)
    }

    private func advance(_ job: Job, cpu: ARMv7CPU, result: UInt32 = 0) -> Bool {
        guard let encoder = encoders[job.key] else { return finish(job, cpu: cpu, status: 0) }
        let scratch = encoder.scratch
        switch job.step {
        case 0:
            job.step = 1
            return guest(Self.pixelBufferLock, [job.frame.pixelBuffer, 0], cpu) { [unowned self] cpu, result in
                job.locked = result == 0
                return self.advance(job, cpu: cpu)
            }
        case 1:
            job.step = 2
            return guest(Self.pixelBufferFormat, [job.frame.pixelBuffer], cpu) { [unowned self] cpu, result in
                job.pixelFormat = result
                return self.advance(job, cpu: cpu)
            }
        case 2:
            job.step = 3
            return guest(Self.pixelBufferWidth, [job.frame.pixelBuffer], cpu) { [unowned self] cpu, result in
                job.width = Int(result)
                return self.advance(job, cpu: cpu)
            }
        case 3:
            job.step = 4
            return guest(Self.pixelBufferHeight, [job.frame.pixelBuffer], cpu) { [unowned self] cpu, result in
                job.height = Int(result)
                return self.advance(job, cpu: cpu)
            }
        case 4:
            job.step = 5
            return guest(Self.pixelBufferPlaneCount, [job.frame.pixelBuffer], cpu) { [unowned self] cpu, result in
                job.planes = Int(result)
                return self.advance(job, cpu: cpu)
            }
        case 5:
            guard job.width > 0, job.height > 0, job.width <= 4096, job.height <= 4096 else {
                noteFailure("unsupported video frame dimensions")
                return finish(job, cpu: cpu, status: 0)
            }
            if job.planes == 0 {
                job.step = 10
                return guest(Self.pixelBufferBase, [job.frame.pixelBuffer], cpu) { [unowned self] cpu, result in
                    job.base0 = result
                    return self.advance(job, cpu: cpu)
                }
            } else if job.planes == 2 {
                job.step = 6
                return guest(Self.pixelBufferPlaneBase, [job.frame.pixelBuffer, 0], cpu) { [unowned self] cpu, result in
                    job.base0 = result
                    return self.advance(job, cpu: cpu)
                }
            }
            noteFailure("unsupported pixel buffer plane count \(job.planes)")
            return finish(job, cpu: cpu, status: 0)
        case 6:
            job.step = 7
            return guest(Self.pixelBufferPlaneStride, [job.frame.pixelBuffer, 0], cpu) { [unowned self] cpu, result in
                job.stride0 = Int(result)
                return self.advance(job, cpu: cpu)
            }
        case 7:
            job.step = 8
            return guest(Self.pixelBufferPlaneBase, [job.frame.pixelBuffer, 1], cpu) { [unowned self] cpu, result in
                job.base1 = result
                return self.advance(job, cpu: cpu)
            }
        case 8:
            job.step = 9
            return guest(Self.pixelBufferPlaneStride, [job.frame.pixelBuffer, 1], cpu) { [unowned self] cpu, result in
                job.stride1 = Int(result)
                return self.advance(job, cpu: cpu)
            }
        case 9:
            return afterGetters(job, encoder: encoder, cpu: cpu)
        case 10:
            job.step = 11
            return guest(Self.pixelBufferStride, [job.frame.pixelBuffer], cpu) { [unowned self] cpu, result in
                job.stride0 = Int(result)
                return self.advance(job, cpu: cpu)
            }
        case 11:
            return afterGetters(job, encoder: encoder, cpu: cpu)
        case 12:
            return afterGetters(job, encoder: encoder, cpu: cpu)
        // format description creation
        case 20:
            job.avccKey = result
            job.step = 21
            return guest(Self.cfDataCreate, [0, scratch &+ 96, UInt32(job.config.count)], cpu) { [unowned self] cpu, result in
                return self.advance(job, cpu: cpu, result: result)
            }
        case 21:
            job.avccData = result
            job.step = 22
            return guest(Self.cfDictionaryCreateMutable,
                         [0, 0, Self.kCFTypeDictionaryKeyCallBacks &+ slide, Self.kCFTypeDictionaryValueCallBacks &+ slide], cpu) { [unowned self] cpu, result in
                return self.advance(job, cpu: cpu, result: result)
            }
        case 22:
            job.atoms = result
            job.step = 23
            return guest(Self.cfDictionarySetValue, [job.atoms, job.avccKey, job.avccData], cpu) { [unowned self] cpu, _ in
                return self.advance(job, cpu: cpu)
            }
        case 23:
            job.step = 24
            return guest(Self.cfDictionaryCreateMutable,
                         [0, 0, Self.kCFTypeDictionaryKeyCallBacks &+ slide, Self.kCFTypeDictionaryValueCallBacks &+ slide], cpu) { [unowned self] cpu, result in
                return self.advance(job, cpu: cpu, result: result)
            }
        case 24:
            job.extensions = result
            let key = symbol(Self.kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
            job.step = 25
            return guest(Self.cfDictionarySetValue, [job.extensions, key, job.atoms], cpu) { [unowned self] cpu, _ in
                return self.advance(job, cpu: cpu)
            }
        case 25:
            job.step = 26
            return guest(Self.cfStringCreateWithCString, [0, scratch &+ 80, 0x0600], cpu) { [unowned self] cpu, result in
                return self.advance(job, cpu: cpu, result: result)
            }
        case 26:
            job.formatName = result
            let key = symbol(Self.kCMFormatDescriptionExtension_FormatName)
            job.step = 27
            return guest(Self.cfDictionarySetValue, [job.extensions, key, job.formatName], cpu) { [unowned self] cpu, _ in
                return self.advance(job, cpu: cpu)
            }
        case 27:
            job.step = 28
            _ = memory.write32(0, at: scratch &+ 352)
            return guest(Self.cmVideoFormatDescriptionCreate,
                         [0, 0x6176_6331, UInt32(job.width), UInt32(job.height), job.extensions, scratch &+ 352], cpu) { [unowned self] cpu, _ in
                return self.advance(job, cpu: cpu)
            }
        case 28:
            let description = memory.read32(scratch &+ 352) ?? 0
            guard description != 0 else {
                noteFailure("could not create the H.264 format description")
                return finish(job, cpu: cpu, status: 0)
            }
            encoder.formatDescription = description
            if verbose { report(String(format: "ios video: format description %08x", description)) }
            job.step = 29
            return guest(Self.cfRelease, [job.extensions], cpu) { [unowned self] cpu, _ in
                return self.advance(job, cpu: cpu)
            }
        case 29:
            job.step = 30
            return guest(Self.cfRelease, [job.atoms], cpu) { [unowned self] cpu, _ in
                return self.advance(job, cpu: cpu)
            }
        case 30:
            job.step = 31
            return guest(Self.cfRelease, [job.avccData], cpu) { [unowned self] cpu, _ in
                return self.advance(job, cpu: cpu)
            }
        case 31:
            job.step = 32
            return guest(Self.cfRelease, [job.avccKey], cpu) { [unowned self] cpu, _ in
                return self.advance(job, cpu: cpu)
            }
        case 32:
            if job.formatName != 0 {
                job.step = 33
                return guest(Self.cfRelease, [job.formatName], cpu) { [unowned self] cpu, _ in
                    return self.advance(job, cpu: cpu)
                }
            }
            return beginSample(job, encoder: encoder, cpu: cpu)
        case 33:
            return beginSample(job, encoder: encoder, cpu: cpu)
        // sample buffer creation and callback
        case 40:
            job.blockData = result
            guard job.blockData != 0 else {
                noteFailure("could not allocate the compressed video sample")
                return finish(job, cpu: cpu, status: 0)
            }
            job.step = 39
            return guestAddress(encoder.memcpyFunction, [job.blockData, encoder.faultBuffer, UInt32(job.avcc.count)], cpu) { [unowned self] cpu, _ in
                return self.advance(job, cpu: cpu)
            }
        case 39:
            _ = memory.write32(0, at: scratch &+ 344)
            job.step = 41
            let allocator = symbol(Self.kCFAllocatorMalloc)
            return guest(Self.cmBlockBufferCreateWithMemoryBlock,
                         [0, job.blockData, UInt32(job.avcc.count), allocator, 0, 0, UInt32(job.avcc.count), 1, scratch &+ 344], cpu) { [unowned self] cpu, status in
                job.sampleStatus = status
                return self.advance(job, cpu: cpu)
            }
        case 41:
            guard job.sampleStatus == 0, let buffer = memory.read32(scratch &+ 344), buffer != 0 else {
                if verbose {
                    report("ios video: block buffer status=\(job.sampleStatus) out=\(memory.read32(scratch &+ 344) ?? 0)")
                }
                noteFailure("could not create the H.264 block buffer")
                return finish(job, cpu: cpu, status: 0)
            }
            job.blockBuffer = buffer
            let durationScale = (job.frame.durationFlags & 1 != 0 && job.frame.durationScale > 0) ? job.frame.durationScale : Int32(encoder.framesPerSecond)
            let durationValue: Int64 = (job.frame.durationFlags & 1 != 0 && job.frame.durationScale > 0) ? job.frame.durationValue : 1
            let durationFlags: UInt32 = (job.frame.durationFlags & 1 != 0 && job.frame.durationScale > 0) ? (job.frame.durationFlags & 0x1F) : 1
            _ = writeCMTime(at: scratch &+ 256, value: durationValue, scale: durationScale, flags: durationFlags)
            if job.frame.presentationFlags & 1 != 0 && job.frame.presentationScale > 0 {
                _ = writeCMTime(at: scratch &+ 280, value: job.frame.presentationValue, scale: job.frame.presentationScale, flags: job.frame.presentationFlags & 0x1F)
            } else {
                _ = writeCMTime(at: scratch &+ 280, value: Int64(encoder.frameIndex) * 50, scale: 1000, flags: 1)
            }
            _ = writeCMTime(at: scratch &+ 304, value: 0, scale: 0, flags: 0)
            _ = memory.write32(UInt32(job.avcc.count), at: scratch &+ 336)
            _ = memory.write32(0, at: scratch &+ 348)
            job.step = 42
            return guest(Self.cmSampleBufferCreate,
                         [0, job.blockBuffer, 1, 0, 0, encoder.formatDescription, 1, 1, scratch &+ 256, 1, scratch &+ 336, scratch &+ 348], cpu) { [unowned self] cpu, status in
                job.sampleStatus = status
                return self.advance(job, cpu: cpu)
            }
        case 42:
            guard job.sampleStatus == 0, let sample = memory.read32(scratch &+ 348), sample != 0 else {
                if verbose {
                    report("ios video: sample buffer status=\(job.sampleStatus) out=\(memory.read32(scratch &+ 348) ?? 0)")
                }
                noteFailure("could not create the H.264 sample buffer")
                return finish(job, cpu: cpu, status: 0)
            }
            job.sampleBuffer = sample
            if job.keyframe {
                return emit(job, encoder: encoder, cpu: cpu)
            }
            job.step = 43
            return guest(Self.cmSampleBufferAttachments, [sample, 1], cpu) { [unowned self] cpu, result in
                job.attachments = result
                return self.advance(job, cpu: cpu)
            }
        case 43:
            guard job.attachments != 0 else { return emit(job, encoder: encoder, cpu: cpu) }
            job.step = 44
            return guest(Self.cfArrayGetValueAtIndex, [job.attachments, 0], cpu) { [unowned self] cpu, result in
                job.attachments = result
                return self.advance(job, cpu: cpu)
            }
        case 44:
            guard job.attachments != 0 else { return emit(job, encoder: encoder, cpu: cpu) }
            let key = symbol(Self.kCMSampleAttachmentKey_NotSync)
            let value = symbol(Self.kCFBooleanTrue)
            job.step = 45
            return guest(Self.cfDictionarySetValue, [job.attachments, key, value], cpu) { [unowned self] cpu, _ in
                return self.advance(job, cpu: cpu)
            }
        case 45:
            return emit(job, encoder: encoder, cpu: cpu)
        case 50:
            job.step = 51
            return guest(Self.cfRelease, [job.sampleBuffer], cpu) { [unowned self] cpu, _ in
                return self.advance(job, cpu: cpu)
            }
        case 51:
            job.sampleBuffer = 0
            job.step = 52
            return guest(Self.cfRelease, [job.blockBuffer], cpu) { [unowned self] cpu, _ in
                return self.advance(job, cpu: cpu)
            }
        case 52:
            job.blockBuffer = 0
            encoder.frameIndex &+= 1
            return finish(job, cpu: cpu, status: 0)
        default:
            return finish(job, cpu: cpu, status: 0)
        }
    }

    private func afterGetters(_ job: Job, encoder: Encoder, cpu: ARMv7CPU) -> Bool {
        let width = job.width, height = job.height
        let isBGRA = job.planes == 0 && job.pixelFormat == 0x4247_5241 // 'BGRA'
        let isBiPlanar = job.planes == 2 && (job.pixelFormat == 0x3432_3066 || job.pixelFormat == 0x3432_3076 ||
                                             job.pixelFormat == 0x3432_3061) // 420f, 420v, 420?
        guard (isBGRA || isBiPlanar), job.base0 != 0 else {
            noteFailure(String(format: "unsupported pixel buffer format %08x with %d planes", job.pixelFormat, job.planes))
            return unlockAndFinish(job, cpu: cpu)
        }
        let bytes = isBGRA ? width * height * 4 : width * height * 3 / 2
        if encoder.pixelScratchBytes < bytes {
            encoder.pixelScratch?.deallocate()
            encoder.pixelScratch = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
            encoder.pixelScratchBytes = bytes
        }
        guard let scratch = encoder.pixelScratch else { return unlockAndFinish(job, cpu: cpu) }
        if isBGRA, let screenshot = screenSnapshot(width, height), screenshot.count == width * height * 4 {
            screenshot.withUnsafeBytes { raw in
                if let source = raw.baseAddress {
                    scratch.copyMemory(from: source, byteCount: width * height * 4)
                }
            }
            return completeCopiedPixels(job, encoder: encoder, isBGRA: true, cpu: cpu)
        }
        if copyPixels(job, encoder: encoder, isBGRA: isBGRA, sourceBase: nil) {
            return completeCopiedPixels(job, encoder: encoder, isBGRA: isBGRA, cpu: cpu)
        }
        // mediaserverd maps the shared screen IOSurface lazily, so its pages
        // have no page table entries until guest code touches them. Copying
        // through the guest CPU faults them in; then the buffer is readable
        // from the host page cache like any other process memory.
        guard isBGRA, job.stride0 >= width * 4, job.stride0 >= 0 else {
            noteFailure(String(format: "video pixel buffer is not readable format=%08x planes=%d base=%08x",
                               job.pixelFormat, job.planes, job.base0))
            return unlockAndFinish(job, cpu: cpu)
        }
        let length = (height - 1) * job.stride0 + width * 4
        if encoder.faultBuffer == 0 || encoder.faultBufferBytes < length {
            job.step = 13
            return guestAddress(malloc, [UInt32(length)], cpu) { [unowned self] cpu, pointer in
                guard pointer != 0 else {
                    self.noteFailure("video frame buffer allocation failed")
                    return self.unlockAndFinish(job, cpu: cpu)
                }
                encoder.faultBuffer = pointer
                encoder.faultBufferBytes = length
                return self.beginFaultMemcpy(job, encoder: encoder, width: width, height: height, cpu: cpu)
            }
        }
        return beginFaultMemcpy(job, encoder: encoder, width: width, height: height, cpu: cpu)
    }

    private func copyPixels(_ job: Job, encoder: Encoder, isBGRA: Bool, sourceBase: UInt32?) -> Bool {
        let width = job.width, height = job.height
        guard let scratch = encoder.pixelScratch else { return false }
        memory.begin()
        if isBGRA {
            guard job.stride0 >= width * 4, job.stride0 >= 0 else { return false }
            let base = sourceBase ?? job.base0
            guard base != 0 else { return false }
            for row in 0..<height {
                guard memory.copy(base &+ UInt32(row * job.stride0), count: width * 4, into: scratch + row * width * 4) else {
                    return false
                }
            }
            return true
        }
        let yPlane = scratch
        let uvPlane = scratch + width * height
        guard job.base0 != 0, job.base1 != 0, job.stride0 >= width, job.stride1 >= width else { return false }
        for row in 0..<height {
            guard memory.copy(job.base0 &+ UInt32(row * job.stride0), count: width, into: yPlane + row * width) else { return false }
        }
        for row in 0..<(height / 2) {
            guard memory.copy(job.base1 &+ UInt32(row * job.stride1), count: width, into: uvPlane + row * width) else { return false }
        }
        return true
    }

    private func beginFaultMemcpy(_ job: Job, encoder: Encoder, width: Int, height: Int, cpu: ARMv7CPU) -> Bool {
        if encoder.memcpyFunction == 0 {
            job.step = 14
            return guest(Self.memcpyResolver, [], cpu) { [unowned self] cpu, result in
                guard result != 0 else {
                    self.noteFailure("video copy routine is unavailable")
                    return self.unlockAndFinish(job, cpu: cpu)
                }
                encoder.memcpyFunction = result | 1
                return self.startFaultMemcpy(job, encoder: encoder, width: width, height: height, cpu: cpu)
            }
        }
        return startFaultMemcpy(job, encoder: encoder, width: width, height: height, cpu: cpu)
    }

    private func startFaultMemcpy(_ job: Job, encoder: Encoder, width: Int, height: Int, cpu: ARMv7CPU) -> Bool {
        let length = (height - 1) * job.stride0 + width * 4
        job.step = 15
        return guestAddress(encoder.memcpyFunction, [encoder.faultBuffer, job.base0, UInt32(length)], cpu) { [unowned self] cpu, _ in
            guard self.copyPixels(job, encoder: encoder, isBGRA: true, sourceBase: encoder.faultBuffer) else {
                self.noteFailure("video frame copy failed")
                return self.unlockAndFinish(job, cpu: cpu)
            }
            return self.completeCopiedPixels(job, encoder: encoder, isBGRA: true, cpu: cpu)
        }
    }

    private func completeCopiedPixels(_ job: Job, encoder: Encoder, isBGRA: Bool, cpu: ARMv7CPU) -> Bool {
        if job.locked {
            job.locked = false
            job.step = 12
            return guest(Self.pixelBufferUnlock, [job.frame.pixelBuffer, 0], cpu) { [unowned self] cpu, _ in
                return self.encodePixels(job, encoder: encoder, isBGRA: isBGRA, cpu: cpu)
            }
        }
        return encodePixels(job, encoder: encoder, isBGRA: isBGRA, cpu: cpu)
    }

    private func unlockAndFinish(_ job: Job, cpu: ARMv7CPU) -> Bool {
        guard job.locked else { return finish(job, cpu: cpu, status: 0) }
        job.locked = false
        return guest(Self.pixelBufferUnlock, [job.frame.pixelBuffer, 0], cpu) { [unowned self] cpu, _ in
            return self.finish(job, cpu: cpu, status: 0)
        }
    }

    private func encodePixels(_ job: Job, encoder: Encoder, isBGRA: Bool, cpu: ARMv7CPU) -> Bool {
        let width = job.width, height = job.height
        guard let scratch = encoder.pixelScratch else { return finish(job, cpu: cpu, status: 0) }
        if encoder.encoder == nil {
            encoder.width = width
            encoder.height = height
            encoder.encoder = brighton_h264_create(Int32(width), Int32(height), Int32(encoder.framesPerSecond), Int32(encoder.bitRate))
            if encoder.encoder == nil {
                noteFailure("H.264 encoder creation failed")
                return finish(job, cpu: cpu, status: 0)
            }
        }
        let pts: Int64
        if job.frame.presentationFlags & 1 != 0, job.frame.presentationScale > 0 {
            pts = job.frame.presentationValue * 1_000_000 / Int64(job.frame.presentationScale)
        } else {
            pts = Int64(encoder.frameIndex) * Int64(1_000_000 / encoder.framesPerSecond)
        }
        var packet: UnsafePointer<UInt8>?
        var packetSize = 0
        var keyframe: Int32 = 0
        let plane0 = isBGRA ? scratch.assumingMemoryBound(to: UInt8.self) : scratch.assumingMemoryBound(to: UInt8.self)
        let plane1 = isBGRA ? nil : (scratch + width * height).assumingMemoryBound(to: UInt8.self)
        let status = brighton_h264_encode(encoder.encoder, plane0, plane1, Int32(isBGRA ? width * 4 : width),
                                          Int32(isBGRA ? 0 : width), Int32(isBGRA ? 1 : 2),
                                          Int32(width), Int32(height), pts, 0, &packet, &packetSize, &keyframe)
        if verbose {
            report(String(format: "ios video: pixel format=%08x planes=%d %dx%d encode=%d bytes=%d key=%d",
                          job.pixelFormat, job.planes, width, height, status, packetSize, keyframe))
        }
        guard status == 0, let packet, packetSize > 0 else {
            noteFailure("H.264 encoding failed (\(status))")
            return finish(job, cpu: cpu, status: 0)
        }
        let encoded = Array(UnsafeBufferPointer(start: packet, count: packetSize))
        let units = Self.annexBUnits(encoded)
        var payload: [[UInt8]] = []
        var sps: [UInt8] = []
        var pps: [UInt8] = []
        var isKey = keyframe != 0
        for unit in units {
            guard let first = unit.first else { continue }
            switch first & 0x1F {
            case 7: sps = unit
            case 8: pps = unit
            case 9: break
            default:
                payload.append(unit)
                if first & 0x1F == 5 { isKey = true }
            }
        }
        guard !payload.isEmpty else { return finish(job, cpu: cpu, status: 0) }
        job.keyframe = isKey
        job.avcc = Self.avccSample(nals: payload)
        if !sps.isEmpty && !pps.isEmpty {
            let config = Self.makeAVCC(sps: sps, pps: pps)
            if !config.isEmpty && config != encoder.avcc {
                encoder.avcc = config
            }
        }
        if encoder.formatDescription == 0 {
            guard !encoder.avcc.isEmpty, encoder.avcc.count <= 160 else {
                noteFailure("H.264 parameter sets are unavailable")
                return finish(job, cpu: cpu, status: 0)
            }
            job.config = encoder.avcc
            let scratchAddress = encoder.scratch
            _ = write(Array("avcC\0".utf8), to: scratchAddress &+ 64)
            _ = write(Array("AVC Coding\0".utf8), to: scratchAddress &+ 80)
            _ = write(job.config, to: scratchAddress &+ 96)
            _ = memory.write32(0, at: scratchAddress &+ 352)
            job.step = 20
            return guest(Self.cfStringCreateWithCString, [0, scratchAddress &+ 64, 0x0600], cpu) { [unowned self] cpu, result in
                return self.advance(job, cpu: cpu, result: result)
            }
        }
        return beginSample(job, encoder: encoder, cpu: cpu)
    }

    private func beginSample(_ job: Job, encoder: Encoder, cpu: ARMv7CPU) -> Bool {
        if encoder.memcpyFunction == 0 {
            job.step = 16
            return guest(Self.memcpyResolver, [], cpu) { [unowned self] cpu, result in
                guard result != 0 else {
                    self.noteFailure("video copy routine is unavailable")
                    return self.finish(job, cpu: cpu, status: 0)
                }
                encoder.memcpyFunction = result | 1
                return self.prepareSampleTransfer(job, encoder: encoder, cpu: cpu)
            }
        }
        return prepareSampleTransfer(job, encoder: encoder, cpu: cpu)
    }

    private func prepareSampleTransfer(_ job: Job, encoder: Encoder, cpu: ARMv7CPU) -> Bool {
        let needed = max(job.avcc.count, 1)
        if encoder.faultBuffer == 0 || encoder.faultBufferBytes < needed {
            job.step = 17
            return guestAddress(malloc, [UInt32(needed)], cpu) { [unowned self] cpu, pointer in
                guard pointer != 0 else {
                    self.noteFailure("video sample transfer buffer allocation failed")
                    return self.finish(job, cpu: cpu, status: 0)
                }
                encoder.faultBuffer = pointer
                encoder.faultBufferBytes = needed
                // Make every destination page resident before the host writes it.
                return self.guestARM(self.memset, [pointer, 0, UInt32(needed)], cpu) { [unowned self] cpu, _ in
                    return self.writeSampleTransfer(job, encoder: encoder, cpu: cpu)
                }
            }
        }
        return writeSampleTransfer(job, encoder: encoder, cpu: cpu)
    }

    private func writeSampleTransfer(_ job: Job, encoder: Encoder, cpu: ARMv7CPU) -> Bool {
        guard write(job.avcc, to: encoder.faultBuffer) else {
            noteFailure("could not stage the compressed video sample")
            return finish(job, cpu: cpu, status: 0)
        }
        job.step = 40
        return guestAddress(malloc, [UInt32(job.avcc.count)], cpu) { [unowned self] cpu, result in
            return self.advance(job, cpu: cpu, result: result)
        }
    }

    private func emit(_ job: Job, encoder: Encoder, cpu: ARMv7CPU) -> Bool {
        guard encoder.session != 0 else { return finish(job, cpu: cpu, status: 0) }
        job.step = 50
        return guest(Self.vtEmitEncodedFrame, [encoder.session, job.frame.frameKey, 0, 1, job.sampleBuffer], cpu) { [unowned self] cpu, status in
            if self.verbose {
                self.report(String(format: "ios video: emit status=%08x sample=%08x key=%d", status, job.sampleBuffer, job.keyframe ? 1 : 0))
            }
            return self.advance(job, cpu: cpu)
        }
    }

    // MARK: packet parsing

    static func annexBUnits(_ packet: [UInt8]) -> [[UInt8]] {
        var units: [[UInt8]] = []
        var index = 0
        var starts: [(Int, Int)] = []
        while index + 3 <= packet.count {
            if packet[index] == 0, packet[index + 1] == 0, packet[index + 2] == 1 {
                starts.append((index + 3, 3))
                index += 3
            } else if index + 4 <= packet.count, packet[index] == 0, packet[index + 1] == 0,
                      packet[index + 2] == 0, packet[index + 3] == 1 {
                starts.append((index + 4, 4))
                index += 4
            } else {
                index += 1
            }
        }
        for (position, entry) in starts.enumerated() {
            let start = entry.0
            var end = packet.count
            if position + 1 < starts.count { end = starts[position + 1].0 - starts[position + 1].1 }
            var last = end
            while last > start, packet[last - 1] == 0 { last -= 1 }
            if last > start { units.append(Array(packet[start..<last])) }
        }
        return units
    }

    static func makeAVCC(sps: [UInt8], pps: [UInt8]) -> [UInt8] {
        guard sps.count >= 4, pps.count >= 2, sps.count <= 0xFFFF, pps.count <= 0xFFFF else { return [] }
        var data: [UInt8] = [1, sps[1], sps[2], sps[3], 0xFF, 0xE1]
        data.append(UInt8(sps.count >> 8)); data.append(UInt8(truncatingIfNeeded: sps.count))
        data.append(contentsOf: sps)
        data.append(1)
        data.append(UInt8(pps.count >> 8)); data.append(UInt8(truncatingIfNeeded: pps.count))
        data.append(contentsOf: pps)
        return data
    }

    static func avccSample(nals: [[UInt8]]) -> [UInt8] {
        var data: [UInt8] = []
        for nal in nals {
            let count = nal.count
            data.append(UInt8(truncatingIfNeeded: count >> 24))
            data.append(UInt8(truncatingIfNeeded: count >> 16))
            data.append(UInt8(truncatingIfNeeded: count >> 8))
            data.append(UInt8(truncatingIfNeeded: count))
            data.append(contentsOf: nal)
        }
        return data
    }

    private func write(_ bytes: [UInt8], to address: UInt32) -> Bool {
        guard address != 0 else { return false }
        memory.begin()
        var offset = 0
        while offset < bytes.count {
            let cursor = address &+ UInt32(offset)
            let count = min(bytes.count - offset, 0x1000 - Int(cursor & 0xFFF))
            guard let span = memory.span(cursor, count: count, access: .write) else { return false }
            bytes.withUnsafeBytes { raw in
                span.copyMemory(from: raw.baseAddress!.advanced(by: offset), byteCount: count)
            }
            offset += count
        }
        return true
    }
}
#endif
