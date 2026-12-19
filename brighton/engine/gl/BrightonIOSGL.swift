import Foundation

/// the ios OpenGL ES driver, run on the host
///
/// iOS has no SGX GPU to talk to, so GLEngine's `gli*` entry points and the
/// dispatch table EAGL hands them are replaced here. Contexts, textures and
/// draws live in `brighton_ios_gl`; this file is the ios side of that
/// boundary: it reads arguments the way the ios ABI passes them, keeps
/// the ios-visible pieces (context tokens, the dispatch tables, the
/// `glGetString` pool) and ties a ios IOSurface to a host image so that
/// what CoreAnimation renders reaches the display
///
/// firmware entry points come from the matching dyld shared cache, slid
/// by this boot's amount. Before a function is first replaced, its first 16
/// bytes are compared with the code it is meant to be
final class BrightonIOSGL {
    private typealias Function = BrightonIOSGLFirmware.Function

    /// iOS library routines the host cannot replace. Context strings must live in ios memory
    /// of the process that made the context, and ios pages the host cannot read are mapped
    /// only when ios code touches them, so `memcmp` over a range makes the ios fault it in
    struct Routines {
        /// `memset` is the address to call, with the Thumb bit for Thumb code: the 10B500 export is an ARM stub that jumps
        /// through the implementation dyld bound for this cpu
        let malloc: UInt32, memset: UInt32, free: UInt32, memcmp: UInt32
        /// code to compare before the first call, empty for a caller that supplies its own routines
        let signatures: [(address: UInt32, bytes: [UInt8])]

        static func sharedCache(slide: UInt32, device: BrightonDevice = .iPodTouch4) -> Routines {
            if device.services.firmware == .ios3 {
                // 7C145 keeps memset as plain ARM code, there is no resolver in front of it
                return Routines(malloc: 0x31E8_45D8 &+ slide, memset: 0x31E8_39B0 &+ slide, free: 0x31E8_4A94 &+ slide, memcmp: 0x31E8_6AA8 &+ slide, signatures: [
                    (0x31E8_45D8 &+ slide, [0x90, 0xB5, 0x01, 0xAF, 0x0B, 0x4B, 0x04, 0x46, 0x7B, 0x44, 0x1B, 0x68, 0x01, 0x2B, 0x01, 0xDC]),
                    (0x31E8_39B0 &+ slide, [0x02, 0x30, 0xA0, 0xE1, 0xFF, 0x10, 0x01, 0xE2, 0x01, 0x14, 0x81, 0xE1, 0x01, 0x28, 0x81, 0xE1]),
                    (0x31E8_4A94 &+ slide, [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x05, 0x06, 0x46, 0xF8, 0xB1, 0x11, 0x4B, 0x7B, 0x44]),
                    (0x31E8_6AA8 &+ slide, [0x7A, 0xB1, 0x10, 0xF8, 0x01, 0xCB, 0x11, 0xF8, 0x01, 0x3B, 0x9C, 0x45, 0x06, 0xD0, 0x10, 0xF8]),
                ])
            }
            if device.services.ios5 {
                // the exported iOS 5 memset is a resolver, Cortex-A8 is the emulated A4 implementation
                return Routines(malloc: 0x3473_DBB4 &+ slide, memset: (0x347A_B908 &+ slide) | 1, free: 0x3473_8204 &+ slide, memcmp: 0x3473_C824 &+ slide, signatures: [
                    (0x3473DBB4 &+ slide, [0x90, 0xB5, 0x04, 0x46, 0x01, 0xAF, 0x4A, 0xF2, 0xCE, 0x60, 0xC0, 0xF6, 0x70, 0x20, 0x78, 0x44]),
                    (0x347AB908 &+ slide, [0x84, 0x46, 0x08, 0x3A, 0x01, 0xF0, 0xFF, 0x01, 0x32, 0xDB, 0x1C, 0xF0, 0x07, 0x0F, 0x08, 0xD0]),
                    (0x34738204 &+ slide, [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x0D, 0x83, 0xB0, 0x04, 0x46, 0x00, 0x2C, 0x00, 0xF0]),
                    (0x3473C824 &+ slide, [0x80, 0xB5, 0x6F, 0x46, 0x40, 0xEA, 0x01, 0x0C, 0x1C, 0xF0, 0x03, 0x0F, 0x13, 0xD1, 0x04, 0x3A]),
                ])
            }
            return Routines(malloc: 0x391F_585C &+ slide, memset: 0x3926_839C &+ slide, free: 0x391F_3234 &+ slide, memcmp: 0x391F_514C &+ slide, signatures: [
                (0x391F_585C &+ slide, [0x90, 0xB5, 0x04, 0x46, 0x42, 0xF6, 0x3E, 0x50, 0xC0, 0xF2, 0xB6, 0x10, 0x01, 0xAF, 0x78, 0x44]),
                // 0x3920220C, called before, is memset's resolver: it returns the implementation's address and fills nothing
                (0x3926_839C &+ slide, [0x04, 0xC0, 0x9F, 0xE5, 0x0C, 0xC0, 0x8F, 0xE0, 0x00, 0xF0, 0x9C, 0xE5, 0xBC, 0xB3, 0xAE, 0x01]),
                (0x391F_3234 &+ slide, [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x0D, 0x83, 0xB0, 0x80, 0x46, 0xB8, 0xF1, 0x00, 0x0F]),
                (0x391F_514C &+ slide, [0x80, 0xB5, 0x6F, 0x46, 0x40, 0xEA, 0x01, 0x0C, 0x1C, 0xF0, 0x03, 0x0F, 0x13, 0xD1, 0x04, 0x3A]),
            ])
        }
    }

    /// EAGL tests gli results against zero only, the value is for diagnostics
    private static let failure: UInt32 = 10002
    private static let tokenBase: UInt32 = 0xB160_0000
    /// unmapped ios page, only the native function table ever sees these
    static let slotBase: UInt32 = BrightonIOSCall.callbackRegion + 0x1000
    /// ios 3 executables are linked at 0x1000, so the low pages belong to the guest. The top of its user space (the kernel
    /// starts at 0xC0000000) is where no process maps anything
    private static let ios3SlotBase: UInt32 = 0xBFF0_0000
    private var slotBase: UInt32 { firmware.engine == nil ? Self.ios3SlotBase : Self.slotBase }
    static let slotCount = 914

    private static let glInvalidEnum: UInt32 = 0x500
    private static let glInvalidOperation: UInt32 = 0x502
    private static let glOutOfMemory: UInt32 = 0x505
    private static let glTexture2D: UInt32 = 0xDE1
    private static let glWriteOnlyOES: UInt32 = 0x88B9
    private static let glInvalidValue: UInt32 = 0x501
    private static let bufferMapPointer: UInt32 = 0x88BD
    /// EXT_map_buffer_range access bits
    private static let mapRead: UInt32 = 1, mapWrite: UInt32 = 2, mapInvalidateRange: UInt32 = 4, mapInvalidateBuffer: UInt32 = 8
    private static let mapFlushExplicit: UInt32 = 0x10, mapUnsynchronized: UInt32 = 0x20
    private static let mapAccessMask: UInt32 = 0x3F
    private static let setIOSurfaceTexture: UInt32 = 0x38E
    private static let finishIOSurfaceTexture: UInt32 = 0x399
    private static let setUnknown608: UInt32 = 0x260
    private static let pixelFormatBGRA: UInt32 = 0x4247_5241
    private static let pixelFormat555: UInt32 = 0x4C35_3535

    /// glGetString results, copied into ios memory once per context
    private static let strings: [(name: UInt32, offset: UInt32, capacity: UInt32)] = [
        (0x1F00, 0, 64), (0x1F01, 64, 192), (0x1F02, 256, 64), (0x8B8C, 320, 64), (0x1F03, 384, 1024), (0x8A1E, 1408, 16),
    ]
    /// CoreAnimation reads this second extension list next to GL_EXTENSIONS, the host has no
    /// private extensions to name, so it stays empty rather than NULL
    private static let privateExtensions: UInt32 = 0x8A1E
    private static let extensionsName: UInt32 = 0x1F03
    private static let versionName: UInt32 = 0x1F02, shadingLanguageName: UInt32 = 0x8B8C
    private static let pageInChunk = 128 << 10
    /// the strings, then the four words QuartzCore's native window keeps as the driver's callbacks
    private static let recordOffset: UInt32 = 1424
    private static let poolSize: UInt32 = 1440
    /// unmapped ios page next to the gl slots, the callbacks QuartzCore calls while it owns an EAGL buffer
    private static let callbackBase: UInt32 = BrightonIOSCall.callbackRegion + 0x2200
    private static let glRenderbufferRGBA8: UInt32 = 0x8058
    private static let glRenderbufferRGB565: UInt32 = 0x8D62
    private static let drawableAttach: UInt32 = 0, drawablePresent: UInt32 = 1, drawableDetach: UInt32 = 2
    private static let drawableAttachRGB565: UInt32 = 3
    /// vtable words of a native window (`_EAGLNativeWindowObject`): version, attach, detach, begin, swap, ?, properties
    private static let windowAttach = 1, windowDetach = 2, windowBegin = 3, windowSwap = 4, windowProperties = 6

    private unowned(unsafe) let cpu: ARMv7CPU
    private let memory: IOSPageCache
    private let arguments: BrightonIOSGLMemory
    private let iosCall: BrightonIOSCall
    private var didPresent: (() -> Void)?
    private let backend: BrightonGLBackend
    private let report: (String) -> Void
    private let firmware: BrightonIOSGLFirmware
    /// the entry points of the ios 5 and 6 hooks, which only run when `install` made them
    private var engine: BrightonIOSGLFirmware.Engine { firmware.engine! }
    private var surfaceLock: Function { firmware.engine?.surfaceLock ?? BrightonIOSGLFirmware.IOS3Compositor.surfaceLock }
    private var surfaceUnlock: Function { firmware.engine?.surfaceUnlock ?? BrightonIOSGLFirmware.IOS3Compositor.surfaceUnlock }
    private let slide: UInt32
    private let routines: Routines
    private let pixelWidth: Int
    private let pixelHeight: Int
    private var lastPresented: (context: UInt32, key: UInt32)?
    private var routinesVerified = false

    /// host context id to the ios pool that holds its strings
    private var pools: [UInt32: UInt32] = [:]
    /// (address space, EAGL sharegroup) to the first context created in it
    private var sharegroups: [UInt64: UInt32] = [:]
    /// what the host image of each IOSurface id holds. ios reuses ids across processes, and a new surface starts
    /// with a seed another one had, so the seed alone cannot tell stale pixels from current ones
    private struct Uploaded {
        var context: UInt32
        var seed: UInt32?
        var process: UInt32 = 0
        var fingerprint: UInt64 = 0
        var gpuTarget = false
        /// an EAGL drawable the app renders into, the ios bytes behind it are never the picture
        var rendered = false
        /// the context whose framebuffer draws into the surface: a cpu read of it is answered from there, after that
        /// context's own work
        var renderer: UInt32?
        /// the gpu drew into it since the last read back. only the first cpu lock after a draw reads back, the cpu may
        /// then draw over parts of it (Safari's band under a tab thumbnail) and a later lock must keep that
        var gpuNewer = false
    }
    private struct Drawable {
        var window: UInt32
        var surface: UInt32
        var key: UInt32
        var width: UInt32
        var height: UInt32
        var flags: UInt32
    }
    /// the EAGL drawable bound to each context
    private var drawables: [UInt32: Drawable] = [:]
    private var images: [UInt64: Uploaded] = [:]
    /// ios binds an IOSurface to a texture once and the gpu reads the surface's memory at every draw, so
    /// the app can draw into the surface again without telling the render server. a texture of the host
    /// holds a copy, and this is what keeps it current: (context << 32 | texture) to the surface it shows
    private struct Alias {
        var info: SurfaceInfo
        var process: UInt32
        var checkedAt = -1
    }
    private var aliases: [UInt64: Alias] = [:]
    /// (context << 32 | texture) to the surface it was last bound to, gpu targets included, which aliases leave out: an
    /// attachment to a framebuffer marks the surface drawn into
    private var boundSurfaces: [UInt64: UInt64] = [:]
    private var framebufferSurfaces: [UInt64: UInt64] = [:]
    private var drawFramebuffer: [UInt32: UInt32] = [:]
    private var readFramebuffer: [UInt32: UInt32] = [:]
    private var activeUnit: [UInt32: UInt32] = [:]
    /// es2 on the host cannot map a buffer. glMapBufferOES hands the ios a malloc block and the unmap
    /// uploads it: (context << 32 | target) to the block
    private struct Mapping {
        var pointer: UInt32
        var offset: UInt32
        var length: UInt32
        var access: UInt32
    }
    private var mappedBuffers: [UInt64: Mapping] = [:]
    private var boundTextures: [UInt64: UInt32] = [:]
    /// the IOSurface object of the texImageIOSurface call in progress, per address space
    private var surfaces: [UInt32: UInt32] = [:]
    private var reported = Set<String>()
    /// reported every five seconds while the ios presents, a stalled ios shows as counters that stop moving
    private var nextReport: UInt64 = 0
    private var statistics = (slots: 0, presents: 0, shown: 0, binds: 0, uploads: 0, refreshes: 0, failures: 0, gamePresents: 0, windowFailures: 0,
                              readbacks: 0, hashedBytes: 0)
    /// the address space and client of the lock a read back runs itself, which its hook lets through to the ios code
    private var resumingLock: (process: UInt32, client: UInt32)?

    /// What the hooks have done, for the developer report: (name, is a level, value). `presents` counts the frames
    /// the app presents through EAGL and the ones the compositor swaps onto the display together; the report wants
    /// them apart. Read on the emulation thread, the only one that runs the hooks
    var counters: [(name: String, level: Bool, value: UInt64)] {
        [("hook.slots", false, UInt64(statistics.slots)), ("hook.game_presents", false, UInt64(statistics.gamePresents)),
         ("hook.compositor_presents", false, UInt64(statistics.presents - statistics.gamePresents)), ("hook.compositor_shown", false, UInt64(statistics.shown)),
         ("hook.binds", false, UInt64(statistics.binds)), ("hook.uploads", false, UInt64(statistics.uploads)),
         ("hook.refreshes", false, UInt64(statistics.refreshes)), ("hook.failures", false, UInt64(statistics.failures)),
         ("hook.window_failures", false, UInt64(statistics.windowFailures)), ("hook.readbacks", false, UInt64(statistics.readbacks)), ("hook.execute_ns", false, spent.execute),
         ("hook.upload_ns", false, spent.upload), ("hook.fetch_ns", false, spent.fetch),
         ("hook.hash_ns", false, spent.hash), ("hook.hashed_bytes", false, UInt64(statistics.hashedBytes))]
    }
    /// host time spent in the native executor, the surface upload, the ios page-in copies and the change check of surfaces
    private var spent = (execute: UInt64(0), upload: UInt64(0), fetch: UInt64(0), hash: UInt64(0), since: DispatchTime.now().uptimeNanoseconds)

    private init(cpu: ARMv7CPU, firmware: BrightonIOSGLFirmware, slide: UInt32, routines: Routines, iosCall: BrightonIOSCall?, backend: BrightonGLBackend,
                 pixelWidth: Int, pixelHeight: Int, report: @escaping (String) -> Void) {
        self.cpu = cpu
        self.firmware = firmware
        self.slide = slide
        self.routines = routines
        self.backend = backend
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.report = report
        memory = IOSPageCache(cpu: cpu)
        arguments = BrightonIOSGLMemory(cpu: cpu)
        self.iosCall = iosCall ?? BrightonIOSCall(cpu: cpu)
    }

    /// the driver for one boot, once the shared cache's slide is known. It
    /// is kept alive by the hooks it installs
    @discardableResult
    static func install(on cpu: ARMv7CPU, sharedCacheSlide slide: UInt32, device: BrightonDevice = .iPodTouch4, routines: Routines? = nil, iosCall: BrightonIOSCall? = nil,
                        backend: BrightonGLBackend, didPresent: (() -> Void)? = nil, report: @escaping (String) -> Void) -> BrightonIOSGL {
        let firmware: BrightonIOSGLFirmware = device.services.firmware == .ios3 ? .ios3 : device.services.ios5 ? .ios5 : .ios6
        let driver = BrightonIOSGL(cpu: cpu, firmware: firmware, slide: slide, routines: routines ?? .sharedCache(slide: slide, device: device), iosCall: iosCall,
                                     backend: backend, pixelWidth: device.panelWidth, pixelHeight: device.panelHeight, report: report)
        driver.didPresent = didPresent
        guard let engine = firmware.engine else {
            driver.installIOS3()
            return driver
        }
        driver.hook(engine.createContext) { $0.create() }
        driver.hook(engine.destroyContext) { $0.destroy() }
        driver.hook(engine.setInteger) { $0.set() }
        driver.hook(engine.bindViewES) { $0.bindView() }
        driver.hook(engine.presentViewES) { $0.presentView() }
        driver.hook(engine.copyAttributes) { $0.copyAttributes() }
        for function in [engine.getInteger, engine.attachDrawable, engine.attachDrawableWithOptions] {
            let name = String(format: "gli function %08x", function.unslidAddress)
            // the ios versions read SGX driver state that no longer exists
            driver.hook(function) { $0.unsupported(name) }
        }
        driver.hook(engine.texImageIOSurface) { driver in
            driver.surfaces[driver.cpu.cp15.contextID & 0xFF] = driver.cpu.registers[2]
            return false
        }
        // create_buffer accepts every buffer, destroy_buffer and the integer query have nothing to give back
        for (index, result) in [UInt32(1), 0, 0].enumerated() {
            cpu.nativeFunctions[callbackBase + UInt32(index) * 4] = { cpu in
                cpu.registers[0] = result
                return true
            }
        }
        driver.hook(engine.swapSetLayer) { $0.present() }
        driver.hook(engine.surfaceLock) { $0.readBack() }
        driver.hook(engine.swapNotification) { $0.signalSwap() }
        for slot in 0..<firmware.slotCount {
            cpu.nativeFunctions[slotBase + UInt32(slot) * 4] = { [driver] _ in driver.dispatch(slot: UInt32(slot)) }
        }
        return driver
    }

    private func hook(_ function: Function, _ body: @escaping (BrightonIOSGL) -> Bool) {
        let address = function.unslidAddress &+ slide
        var verified: Bool?
        // the table owns the driver, it has no other owner
        cpu.nativeFunctions[address] = { cpu in
            guard cpu.cpsr.thumbState else { return false }
            self.memory.begin()
            if verified == nil {
                // the page may not be resident yet, the hook runs before the ios fetches the entry
                guard let found = self.memory.bytes(address, count: function.signature.count, access: .execute) else { return false }
                verified = found == function.signature
                if verified == false {
                    self.report(String(format: "ios gl hook rejected at %08x: code differs from \(self.firmware.build)", address))
                    cpu.nativeFunctions[address] = nil
                }
            }
            return verified == true ? body(self) : false
        }
    }


    /// EAGL of 7C145 `dlopen`s GLEngine.bundle and takes its 15 gli calls (and `gliInitializeLibrary`) with `dlsym`, in the
    /// address space of each process. Both calls are answered here: no SGX code is loaded, and the "bundle" is these stubs
    private static let ios3Handle: UInt32 = 0x474C_4531
    private static let ios3StubBase: UInt32 = 0xBFF0_4000
    private static let ios3Names = [
        "gliInitializeLibrary", "gliChoosePixelFormat", "gliDestroyPixelFormat", "gliQueryRendererInfo", "gliDestroyRendererInfo",
        "gliCreateContext", "gliDestroyContext", "gliAttachDrawable", "gliAttachDrawableWithOptions", "gliSwapBuffers",
        "gliSetInteger", "gliGetInteger", "gliGetAttribute", "gliSetAttribute", "gliCopyAttributes", "gliGetVersion",
    ]
    /// OpenGLES.framework in the 7C145 cache, the only image allowed to reach the hooked loader calls
    private static let ios3EAGLRange: ClosedRange<UInt32> = 0x31B1_4000...0x31B2_A000
    private static let ios3Dlopen = BrightonIOSGLFirmware.Function(unslidAddress: 0x31E8_6970,
        signature: [0xB0, 0xB5, 0x02, 0xAF, 0x0D, 0x46, 0x08, 0x49, 0x04, 0x46, 0x79, 0x44, 0x0B, 0x68, 0x1B, 0xB9])
    private static let ios3Dlsym = BrightonIOSGLFirmware.Function(unslidAddress: 0x31E8_6BB0,
        signature: [0xB0, 0xB5, 0x02, 0xAF, 0x81, 0xB0, 0x04, 0x46, 0x0D, 0xF1, 0x03, 0x00, 0x0D, 0x46, 0xFF, 0xF7])

    private func installIOS3() {
        hook(BrightonIOSGLFirmware.IOS3Compositor.softwareRenderer) { $0.ios3CreateRenderer() }
        hook(BrightonIOSGLFirmware.IOS3Compositor.destroyRenderer) { $0.ios3DestroyRenderer() }
        hook(BrightonIOSGLFirmware.IOS3Compositor.swapSetLayer) { $0.present() }
        hook(BrightonIOSGLFirmware.IOS3Compositor.surfaceLock) { $0.readBack() }
        hook(Self.ios3Dlopen) { $0.ios3LoadBundle() }
        hook(Self.ios3Dlsym) { $0.ios3Symbol() }
        for index in Self.ios3Names.indices {
            cpu.nativeFunctions[Self.ios3StubBase + UInt32(index) * 4] = { [unowned self] _ in self.ios3Stub(index) }
        }
        for slot in 0..<firmware.slotCount {
            let executor = BrightonIOS3GLSlots.executor[slot]
            cpu.nativeFunctions[slotBase + UInt32(slot) * 4] = { [unowned self] _ in self.dispatch(slot: UInt32(truncatingIfNeeded: Int32(executor))) }
        }
    }

    private var ios3RendererContexts: [UInt64: UInt32] = [:]
    private var ios3RendererVerified = false

    private func ios3CreateRenderer(attempt: Int = 0) -> Bool {
        let profile = BrightonIOSGLFirmware.IOS3Compositor.self
        if !ios3RendererVerified {
            var missing: [(address: UInt32, count: UInt32)] = []
            for function in [profile.message, profile.selector, profile.createRenderer, profile.releaseObject] {
                let address = function.unslidAddress &+ slide
                guard let found = memory.bytes(address, count: function.signature.count, access: .execute) else {
                    missing.append((address, UInt32(function.signature.count)))
                    continue
                }
                guard found == function.signature else {
                    note(String(format: "ios 3 renderer helper differs at %08x: ", address) + found.map { String(format: "%02x", $0) }.joined())
                    return finish(0)
                }
            }
            if !missing.isEmpty {
                guard attempt == 0, routinesMatches() else { note("ios 3 renderer helpers are not mapped"); return finish(0) }
                return touch(missing) { [unowned self] in self.ios3CreateRenderer(attempt: 1) }
            }
            ios3RendererVerified = true
        }
        guard routinesMatches() else { return finish(0) }
        return ios3CreateEAGL { [unowned self] eagl in
            guard eagl != 0 else { self.note("ios 3 compositor EAGL context creation failed"); return self.finish(0) }
            return self.iosCall.call(self.routines.malloc | 1, arguments: [8], on: self.cpu) { [unowned self] _, config in
                guard config != 0 else {
                    self.note("ios 3 renderer configuration allocation failed")
                    return self.iosCall.call(profile.releaseObject.unslidAddress &+ self.slide | 1, arguments: [eagl], on: self.cpu) { [unowned self] _, _ in self.finish(0) }
                }
                return self.write([(config, Self.littleEndian(2) + Self.littleEndian(eagl))]) { [unowned self] written in
                    let complete: (UInt32) -> Bool = { renderer in
                        if renderer != 0 {
                            let key = UInt64(self.cpu.cp15.contextID & 0xFF) << 32 | UInt64(renderer)
                            self.ios3RendererContexts[key] = eagl
                        }
                        return self.iosCall.call(self.routines.free | 1, arguments: [config], on: self.cpu) { [unowned self] _, _ in
                            if renderer != 0 { return self.finish(renderer) }
                            self.note("ios 3 native GLES renderer creation failed")
                            return self.iosCall.call(profile.releaseObject.unslidAddress &+ self.slide | 1, arguments: [eagl], on: self.cpu) { [unowned self] _, _ in self.finish(0) }
                        }
                    }
                    guard written else { return complete(0) }
                    return self.iosCall.call(profile.createRenderer.unslidAddress &+ self.slide | 1, arguments: [config, 0], on: self.cpu) { _, renderer in complete(renderer) }
                }
            }
        }
    }

    private func ios3CreateEAGL(then: @escaping (UInt32) -> Bool) -> Bool {
        let profile = BrightonIOSGLFirmware.IOS3Compositor.self
        // the accelerated property of 7C145 requires a physical SGX service before loading GLEngine
        // default EAGL creation reaches the host driver, which supplies the accelerated implementation
        return iosCall.call(profile.selector.unslidAddress &+ slide | 1, arguments: [profile.allocName &+ slide], on: cpu) { [unowned self] _, allocate in
            guard allocate != 0 else { return then(0) }
            return self.iosCall.call(profile.message.unslidAddress &+ self.slide | 1,
                arguments: [profile.eaglClass &+ self.slide, allocate], on: self.cpu) { [unowned self] _, object in
                guard object != 0 else { return then(0) }
                return self.iosCall.call(profile.selector.unslidAddress &+ self.slide | 1, arguments: [profile.initName &+ self.slide], on: self.cpu) { [unowned self] _, initialize in
                    guard initialize != 0 else {
                        return self.iosCall.call(profile.releaseObject.unslidAddress &+ self.slide | 1,
                            arguments: [object], on: self.cpu) { _, _ in then(0) }
                    }
                    return self.iosCall.call(profile.message.unslidAddress &+ self.slide | 1,
                        arguments: [object, initialize, 2], on: self.cpu) { _, eagl in then(eagl) }
                }
            }
        }
    }

    private func ios3DestroyRenderer() -> Bool {
        let key = UInt64(cpu.cp15.contextID & 0xFF) << 32 | UInt64(cpu.registers[0])
        guard let eagl = ios3RendererContexts.removeValue(forKey: key) else { return false }
        let profile = BrightonIOSGLFirmware.IOS3Compositor.self
        return iosCall.call(profile.destroyRenderer.unslidAddress &+ slide | 1, arguments: [cpu.registers[0]], on: cpu) { [unowned self] _, result in
            self.iosCall.call(profile.releaseObject.unslidAddress &+ self.slide | 1, arguments: [eagl], on: self.cpu) { [unowned self] _, _ in self.finish(result) }
        }
    }

    private func ios3CalledByEAGL() -> Bool {
        Self.ios3EAGLRange.contains(cpu.registers.lr &- slide)
    }

    private func cString(at address: UInt32, limit: Int) -> String? {
        var bytes: [UInt8] = []
        var cursor = address
        while bytes.count < limit {
            let run = min(limit - bytes.count, 0x1000 - Int(cursor & 0xFFF))
            guard let chunk = memory.bytes(cursor, count: run) else { return nil }
            if let end = chunk.firstIndex(of: 0) { return String(decoding: bytes + chunk[..<end], as: UTF8.self) }
            bytes += chunk
            cursor &+= UInt32(run)
        }
        return nil
    }

    private func ios3LoadBundle() -> Bool {
        guard ios3CalledByEAGL(), let path = cString(at: cpu.registers[0], limit: 512), path.contains("GLEngine") else { return false }
        cpu.registers[0] = Self.ios3Handle
        return true
    }

    private func ios3Symbol() -> Bool {
        guard ios3CalledByEAGL(), cpu.registers[0] == Self.ios3Handle else { return false }
        guard let name = cString(at: cpu.registers[1], limit: 64), let index = Self.ios3Names.firstIndex(of: name) else {
            cpu.registers[0] = 0
            return true
        }
        cpu.registers[0] = (Self.ios3StubBase + UInt32(index) * 4) | 1
        return true
    }

    /// 0 is success for every gli call but `gliGetVersion`, which answers whether the engine can run
    private func ios3Stub(_ index: Int) -> Bool {
        let name = Self.ios3Names[index]
        let registers = (0..<4).map { cpu.registers[$0] }
        switch name {
        case "gliInitializeLibrary":
            return finish(0)
        case "gliGetVersion":
            // major, minor and capability words of GLEngine.bundle
            let items: [(address: UInt32, bytes: [UInt8])] = [(registers[0], Self.littleEndian(2)), (registers[1], Self.littleEndian(3)), (registers[2], Self.littleEndian(0x20000))]
            return write(items) { [unowned self] written in self.finish(written ? 1 : 0) }
        case "gliChoosePixelFormat":
            return ios3ChoosePixelFormat(out: registers[0])
        case "gliDestroyPixelFormat", "gliDestroyRendererInfo":
            return finish(0)
        case "gliCreateContext":
            return create()
        case "gliDestroyContext":
            return ios3Destroy()
        case "gliSetInteger":
            return ios3SetInteger()
        case "gliGetInteger":
            return ios3GetInteger()
        default:
            return unsupported(name)
        }
    }

    // EAGL of 7C145 keeps its window record under selector 920, the other selectors bind and present shared GPU images
    private static let ios3Record: UInt32 = 920, ios3Invert: UInt32 = 921, ios3Retarget: UInt32 = 922
    private static let ios3Release: UInt32 = 923, ios3Present: UInt32 = 924, ios3Attach: UInt32 = 910
    private static let glRenderbuffer: UInt32 = 0x8D41
    private static let surfaceFormat565: UInt32 = 0x4C35_3635
    private static let ios3Lookup: UInt32 = 0x313C_1EF8

    private struct IOS3Drawable {
        var key: UInt32, width: UInt32, height: UInt32
    }
    private struct IOS3Surface {
        let reference: UInt32, client: UInt32
    }
    private var ios3Drawables: [UInt32: IOS3Drawable] = [:]
    /// the drawable record of selector 920 and the function that releases it, per host context
    private var ios3Records: [UInt32: (record: UInt32, release: UInt32)] = [:]
    /// (address space << 32 | IOSurface id) to the pixel memory of the surface
    private var ios3Surfaces: [UInt64: IOS3Surface] = [:]

    /// EAGL hands the driver a function that detaches the native window and frees the record, which the driver runs when the
    /// context goes
    private func ios3Destroy() -> Bool {
        guard let id = context(cpu.registers[0]) else { return destroy() }
        ios3Drawables[id] = nil
        guard let held = ios3Records.removeValue(forKey: id), held.record != 0, held.release != 0 else { return destroy() }
        return iosCall.call(held.release, arguments: [held.record], on: cpu) { [unowned self] _, _ in self.destroy() }
    }

    private func ios3GetInteger() -> Bool {
        let selector = cpu.registers[1], out = cpu.registers[2]
        guard let id = context(cpu.registers[0]), selector == Self.ios3Record else { return unsupported("gliGetInteger selector \(selector)") }
        return write([(out, Self.littleEndian(ios3Records[id]?.record ?? 0))]) { [unowned self] written in self.finish(written ? 0 : Self.failure) }
    }

    private func ios3SetInteger() -> Bool {
        let selector = cpu.registers[1], values = cpu.registers[2]
        guard let id = context(cpu.registers[0]), let items = words(at: values, count: 8) else {
            return unsupported("gliSetInteger selector \(selector) without a context or readable values")
        }
        switch selector {
        case Self.ios3Record:
            ios3Records[id] = items[0] == 0 ? nil : (items[0], items[1])
            if items[0] == 0 { ios3Drawables[id] = nil }
            return finish(0)
        case Self.ios3Invert:
            return finish(0)
        case Self.ios3Release:
            let key = UInt64(cpu.cp15.contextID & 0xFF) << 32 | UInt64(items[0])
            guard let surface = ios3Surfaces.removeValue(forKey: key) else { return finish(0) }
            return iosCall.call(BrightonIOSGLFirmware.IOS3Compositor.releaseObject.unslidAddress &+ slide | 1,
                arguments: [surface.reference], on: cpu) { [unowned self] _, _ in self.finish(0) }
        case Self.ios3Attach:
            if items[1] == Self.glTexture2D {
                return ios3Resolve(key: items[0]) { [unowned self] surface in
                    guard let surface else { return self.finish(Self.failure) }
                    self.surfaces[self.cpu.cp15.contextID & 0xFF] = surface.reference
                    return self.bindSurface(id, values, attempt: 0)
                }
            }
            guard items[1] == Self.glRenderbuffer else { return unsupported("gliSetInteger 910 for target \(String(items[1], radix: 16))") }
            return ios3Attach(id: id, key: items[0], width: items[3], height: items[4], rgb565: items[2] == Self.glRenderbufferRGB565)
        case Self.ios3Retarget:
            guard var drawable = ios3Drawables[id] else { return unsupported("gliSetInteger 922 without a drawable") }
            drawable.key = items[0]
            ios3Drawables[id] = drawable
            return ios3Resolve(key: items[0]) { [unowned self] surface in self.finish(surface == nil ? Self.failure : 0) }
        case Self.ios3Present:
            return ios3PresentFrame(id: id)
        default:
            return unsupported("gliSetInteger selector \(selector)")
        }
    }

    private func ios3Attach(id: UInt32, key: UInt32, width: UInt32, height: UInt32, rgb565: Bool) -> Bool {
        let status = backend.drawable(id, rgb565 ? Self.drawableAttachRGB565 : Self.drawableAttach, key, width, height)
        guard status == 0 else {
            note("ios 3 drawable attach failed with \(status)")
            return finish(Self.failure)
        }
        ios3Drawables[id] = IOS3Drawable(key: key, width: width, height: height)
        return ios3Resolve(key: key) { [unowned self] surface in self.finish(surface == nil ? Self.failure : 0) }
    }

    /// an owned IOSurface lookup in this address space, shared by its texture and drawable binds
    private func ios3Resolve(key: UInt32, then: @escaping (IOS3Surface?) -> Bool) -> Bool {
        let process = UInt64(cpu.cp15.contextID & 0xFF) << 32 | UInt64(key)
        if let known = ios3Surfaces[process] {
            // an address space number comes back for a later process: the record must still name this surface
            memory.begin()
            if words(at: known.client + 12, count: 1)?[0] == key { return then(known) }
            ios3Surfaces[process] = nil
        }
        return iosCall.call((Self.ios3Lookup &+ slide) | 1, arguments: [key], on: cpu) { [unowned self] cpu, reference in
            self.memory.begin()
            guard reference != 0 else {
                self.note("ios 3 IOSurface \(key) cannot be looked up")
                return then(nil)
            }
            let reject: () -> Bool = {
                self.note("ios 3 IOSurface \(key) has an unreadable or unsupported layout")
                return self.iosCall.call(BrightonIOSGLFirmware.IOS3Compositor.releaseObject.unslidAddress &+ self.slide | 1,
                    arguments: [reference], on: self.cpu) { _, _ in then(nil) }
            }
            guard let handle = self.words(at: reference + 8, count: 1), let client = self.words(at: handle[0], count: 10),
                  client[3] == key,
                  let layout = Self.surfaceLayouts.first(where: { $0.fourcc == client[9] }),
                  (1...4096).contains(client[5]), (1...4096).contains(client[6]),
                  UInt64(client[7]) >= UInt64(client[5]) * UInt64(layout.bytes),
                  UInt64(client[7]) * UInt64(client[6]) <= 64 << 20,
                  UInt64(client[8]) + UInt64(client[2]) + UInt64(client[7]) * UInt64(client[6]) <= 1 << 32 else { return reject() }
            let surface = IOS3Surface(reference: reference, client: handle[0])
            self.ios3Surfaces[process] = surface
            return then(surface)
        }
    }

    private func ios3PresentFrame(id: UInt32) -> Bool {
        guard let drawable = ios3Drawables[id] else { return unsupported("gliSetInteger 924 without a drawable") }
        let status = backend.drawable(id, Self.drawablePresent, drawable.key, drawable.width, drawable.height)
        guard status == 0 else {
            note("ios 3 drawable present failed with \(status)")
            return finish(Self.failure)
        }
        statistics.presents += 1
        statistics.gamePresents += 1
        images[UInt64(drawable.key)] = Uploaded(context: id, seed: nil, gpuTarget: true, rendered: true, renderer: id, gpuNewer: true)
        return finish(0)
    }

    /// EAGL keeps the pixel format and later copies 36 bytes of it, so it has to be readable ios memory
    private func ios3ChoosePixelFormat(out: UInt32) -> Bool {
        guard out != 0, routinesMatches() else { return finish(Self.failure) }
        return iosCall.call(routines.malloc | 1, arguments: [64], on: cpu) { [unowned self] cpu, pointer in
            guard pointer != 0 else { return self.finish(Self.failure) }
            return self.iosCall.call(self.routines.memset, arguments: [pointer, 0, 64], on: cpu) { [unowned self] _, _ in
                self.write([(out, Self.littleEndian(pointer))]) { [unowned self] written in self.finish(written ? 0 : Self.failure) }
            }
        }
    }

    /// What the SGX of 3.1 lists. The host string is cut down to the names iPhone OS 3 knows, because its 822 slots have no
    /// vertex array objects, map ranges, queries, syncs or multisample calls, then the names the host driver always handles
    /// are added. ES3 on the host has non power of two textures, mirrored repeat and the blend calls in core
    private static let ios3HostExtensions: [(host: String, ios: String)] = [
        ("GL_OES_depth24", "GL_OES_depth24"), ("GL_OES_packed_depth_stencil", "GL_OES_packed_depth_stencil"),
        ("GL_OES_rgb8_rgba8", "GL_OES_rgb8_rgba8"), ("GL_OES_standard_derivatives", "GL_OES_standard_derivatives"),
        ("GL_OES_mapbuffer", "GL_OES_mapbuffer"), ("GL_OES_draw_texture", "GL_OES_draw_texture"),
        ("GL_OES_matrix_palette", "GL_OES_matrix_palette"), ("GL_IMG_texture_compression_pvrtc", "GL_IMG_texture_compression_pvrtc"),
        ("GL_OES_compressed_paletted_texture", "GL_OES_compressed_paletted_texture"),
        ("GL_EXT_texture_format_BGRA8888", "GL_IMG_texture_format_BGRA8888"),
        ("GL_EXT_texture_filter_anisotropic", "GL_EXT_texture_filter_anisotropic"),
    ]
    private static let ios3CoreExtensions = [
        "GL_OES_blend_equation_separate", "GL_OES_blend_func_separate", "GL_OES_blend_subtract", "GL_OES_framebuffer_object",
        "GL_OES_stencil8", "GL_OES_fbo_render_mipmap", "GL_OES_point_sprite", "GL_OES_point_size_array", "GL_OES_texture_mirrored_repeat",
        "GL_OES_read_format", "GL_IMG_read_format", "GL_APPLE_texture_2D_limited_npot",
    ]

    private static func ios3Extensions(host: String) -> String {
        let listed = Set(host.split(separator: " ").map(String.init))
        return (ios3HostExtensions.filter { listed.contains($0.host) }.map(\.ios) + ios3CoreExtensions).joined(separator: " ")
    }


    private func words(at address: UInt32, count: Int) -> [UInt32]? {
        guard let bytes = memory.bytes(address, count: count * 4) else { return nil }
        return (0..<count).map { index in
            UInt32(bytes[index * 4]) | UInt32(bytes[index * 4 + 1]) << 8 | UInt32(bytes[index * 4 + 2]) << 16 | UInt32(bytes[index * 4 + 3]) << 24
        }
    }

    private func write(_ bytes: [UInt8], at address: UInt32) -> Bool {
        var done = 0
        while done < bytes.count {
            let cursor = address &+ UInt32(done)
            let run = min(bytes.count - done, 0x1000 - Int(cursor & 0xFFF))
            guard let host = memory.span(cursor, count: run, access: .write) else { return false }
            bytes.withUnsafeBytes { host.copyMemory(from: $0.baseAddress! + done, byteCount: run) }
            done += run
        }
        return true
    }

    private func note(_ message: String) {
        // the same failure repeats every frame, and the set must not grow without bound
        if reported.count < 256, reported.insert(message).inserted { report("ios gl: " + message) }
    }

    private func context(_ token: UInt32) -> UInt32? {
        token & 0xFFFF_0000 == Self.tokenBase && pools[token & 0xFFFF] != nil ? token & 0xFFFF : nil
    }


    private func create() -> Bool {
        let cpu = self.cpu
        let out = cpu.registers[0], share = cpu.registers[2], front = cpu.registers[3]
        guard out != 0, front != 0, let stack = words(at: cpu.registers.sp, count: 2) else {
            note("context creation called with a null output or table")
            cpu.registers[0] = Self.failure
            return true
        }
        let back = stack[0]
        // the flags word: 4 asks for an ES 1 context, 8 for ES 2 (EAGL of 7C145; the other firmwares ask for the API through the pixel format)
        let es1 = firmware.engine == nil && stack[1] == 4
        guard routinesMatches() else {
            cpu.registers[0] = Self.failure
            return true
        }
        return iosCall.call(routines.malloc | 1, arguments: [Self.poolSize], on: cpu) { [unowned self] cpu, pool in
            guard pool != 0 else {
                self.note("ios malloc failed for the context strings")
                cpu.registers[0] = Self.failure
                return true
            }
            // touching the pages first lets the ios kernel map them before the host writes
            return self.iosCall.call(self.routines.memset, arguments: [pool, 0, Self.poolSize], on: cpu) { [unowned self] cpu, _ in
                // malloc leaves table pages lazy or copy-on-write until the ios writes them
                let ranges: [(UInt32, UInt32)] = [(out, 4), (front, UInt32(self.firmware.slotCount * 4))] +
                    (back == 0 ? [] : [(back, UInt32(self.firmware.slotCount * 4))])
                return self.clearCreateOutputs(ranges) { [unowned self] in
                    self.finishCreate(out: out, share: share, front: front, back: back, pool: pool, es1: es1) { [unowned self] status in
                        guard status != 0 else { return self.finish(0) }
                        return self.iosCall.call(self.routines.free | 1, arguments: [pool], on: self.cpu) { cpu, _ in
                            cpu.registers[0] = status
                            return true
                        }
                    }
                }
            }
        }
    }

    private func clearCreateOutputs(_ ranges: [(UInt32, UInt32)], then: @escaping () -> Bool) -> Bool {
        guard let range = ranges.first else { return then() }
        return iosCall.call(routines.memset, arguments: [range.0, 0, range.1], on: cpu) { [unowned self] _, _ in
            self.clearCreateOutputs(Array(ranges.dropFirst()), then: then)
        }
    }

    private func routinesMatches() -> Bool {
        if routinesVerified { return true }
        for (address, bytes) in routines.signatures {
            // a page that is not resident yet is the same cache file that matched the hooked entry points
            guard let found = memory.bytes(address, count: bytes.count, access: .execute) else { return true }
            guard found == bytes else {
                note(String(format: "ios routines at %08x differs from \(firmware.build)", address))
                return false
            }
        }
        routinesVerified = true
        return true
    }

    /// host context first, then everything the ios must see. `done` gets zero or a failure code, and the
    /// host context is gone again when it is not zero
    private func finishCreate(out: UInt32, share: UInt32, front: UInt32, back: UInt32, pool: UInt32, es1: Bool,
                              done: @escaping (UInt32) -> Bool) -> Bool {
        memory.begin()
        let key = UInt64(cpu.cp15.contextID & 0xFF) << 32 | UInt64(share)
        var id: UInt32 = 0
        // an ios 3 sharegroup is a context EAGL made first, whose token the others pass as `share`
        let hostShare = firmware.engine == nil ? context(share) ?? 0 : sharegroups[key] ?? 0
        let status = backend.create(share != 0 ? hostShare : 0, &id)
        guard status == 0 else {
            note("host context creation failed with \(status)")
            return done(Self.failure)
        }
        let callbacks = [Self.tokenBase | id] + (0..<3).map { (Self.callbackBase + UInt32($0) * 4) | 1 }
        var items = tableWrites(front: front, back: back)
        guard let strings = stringWrites(id: id, pool: pool, es1: es1) else {
            _ = backend.destroy(id)
            return done(Self.failure)
        }
        items += strings
        items.append((pool + Self.recordOffset, callbacks.flatMap(Self.littleEndian)))
        items.append((out, Self.littleEndian(Self.tokenBase | id)))
        return write(items) { [unowned self] written in
            guard written else {
                self.note("ios memory for a new context is not writable")
                let destroyed = self.backend.destroy(id)
                if destroyed != 0 { self.note("cleanup of failed host context \(id) failed with \(destroyed)") }
                return done(Self.failure)
            }
            self.pools[id] = pool
            if share != 0, self.firmware.engine != nil, self.sharegroups[key] == nil { self.sharegroups[key] = id }
            return done(0)
        }
    }

    /// writes ios memory that the host overwrites in full. A page the ios kernel has not made writable
    /// yet refuses the write, the ios memset maps it and the write is tried again, twice at most
    private func write(_ items: [(address: UInt32, bytes: [UInt8])], attempt: Int = 0, then: @escaping (Bool) -> Bool) -> Bool {
        memory.begin()
        for item in items where !write(item.bytes, at: item.address) {
            guard attempt < 2, !item.bytes.isEmpty else { return then(false) }
            return iosCall.call(routines.memset, arguments: [item.address, 0, UInt32(item.bytes.count)], on: cpu) { [unowned self] _, _ in
                self.write(items, attempt: attempt + 1, then: then)
            }
        }
        return then(true)
    }

    private static func littleEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 24)]
    }

    /// every slot points at a native function, EAGL later switches between the two tables
    private func tableWrites(front: UInt32, back: UInt32) -> [(address: UInt32, bytes: [UInt8])] {
        var table: [UInt8] = []
        table.reserveCapacity(firmware.slotCount * 4)
        for slot in 0..<firmware.slotCount { table += Self.littleEndian((slotBase + UInt32(slot) * 4) | 1) }
        return [(front, table)] + (back == 0 ? [] : [(back, table)])
    }

    private func stringWrites(id: UInt32, pool: UInt32, es1: Bool) -> [(address: UInt32, bytes: [UInt8])]? {
        var items: [(address: UInt32, bytes: [UInt8])] = []
        for entry in Self.strings where entry.name != Self.privateExtensions {
            var buffer = [CChar](repeating: 0, count: Int(entry.capacity))
            var length: UInt32 = 0
            guard backend.string(id, entry.name, &buffer, entry.capacity, &length) == 0 else {
                note("host string \(entry.name) does not fit \(entry.capacity) bytes")
                return nil
            }
            var text = buffer[0...Int(length)].map { UInt8(bitPattern: $0) }
            // an ES 1 context names its version the way the 1.1 common profile does and has no shading language
            if es1, entry.name == Self.versionName { text = Array("OpenGL ES-CM 1.1 Brighton".utf8) + [0] }
            if es1, entry.name == Self.shadingLanguageName { text = [0] }
            if firmware.engine == nil, entry.name == Self.extensionsName {
                let host = String(decoding: text.dropLast(), as: UTF8.self)
                text = Array(Self.ios3Extensions(host: host).utf8) + [0]
                guard text.count <= Int(entry.capacity) else { note("ios 3 extension list does not fit \(entry.capacity) bytes"); return nil }
            }
            items.append((pool + entry.offset, text))
        }
        return items
    }

    private func copyAttributes() -> Bool {
        guard let source = context(cpu.registers[0]), let destination = context(cpu.registers[1]) else {
            return unsupported("gliCopyAttributes without two live contexts")
        }
        var result: UInt32 = 0
        let status = arguments.execute(context: destination, slot: 0x10003, arguments: [source], using: backend.execute, result: &result)
        guard status == 0 else {
            note("gliCopyAttributes from context \(source) to \(destination) failed with \(status)")
            _ = backend.error(destination, Self.glInvalidOperation)
            return finish(Self.failure)
        }
        if source != destination {
            boundTextures = boundTextures.filter { UInt32($0.key >> 32) != destination }
            for (key, value) in boundTextures where UInt32(key >> 32) == source {
                boundTextures[UInt64(destination) << 32 | UInt64(UInt32(truncatingIfNeeded: key))] = value
            }
            if result != 0 {
                for (key, value) in boundSurfaces where UInt32(key >> 32) == source {
                    boundSurfaces[UInt64(destination) << 32 | UInt64(UInt32(truncatingIfNeeded: key))] = value
                }
                for (key, value) in aliases where UInt32(key >> 32) == source {
                    aliases[UInt64(destination) << 32 | UInt64(UInt32(truncatingIfNeeded: key))] = value
                }
            }
            activeUnit[destination] = activeUnit[source]
        }
        return finish(0)
    }

    private func destroy() -> Bool {
        guard let id = context(cpu.registers[0]), let pool = pools[id] else {
            note("destroy of an unknown context")
            cpu.registers[0] = Self.failure
            return true
        }
        let status = backend.destroy(id)
        guard status == 0 else {
            note("host context \(id) cannot be destroyed: \(status)")
            cpu.registers[0] = Self.failure
            return true
        }
        pools[id] = nil
        drawables[id] = nil
        sharegroups = sharegroups.filter { $0.value != id }
        aliases = aliases.filter { UInt32($0.key >> 32) != id }
        boundSurfaces = boundSurfaces.filter { UInt32($0.key >> 32) != id }
        boundTextures = boundTextures.filter { UInt32($0.key >> 32) != id }
        framebufferSurfaces = framebufferSurfaces.filter { UInt32($0.key >> 32) != id }
        drawFramebuffer[id] = nil
        readFramebuffer[id] = nil
        activeUnit[id] = nil
        mappedBuffers = mappedBuffers.filter { UInt32($0.key >> 32) != id }
        return iosCall.call(routines.free | 1, arguments: [pool], on: cpu) { cpu, _ in
            cpu.registers[0] = 0
            return true
        }
    }

    // the emulation thread owns host contexts, they must go before that thread exits
    func stop() {
        for id in pools.keys.sorted() {
            let status = backend.destroy(id)
            if status != 0 { note("host context \(id) cleanup failed with \(status)") }
            else { pools[id] = nil }
        }
    }

    private func unsupported(_ name: String) -> Bool {
        note("\(name) is not provided by the host driver")
        cpu.registers[0] = Self.failure
        return true
    }


    private func dispatch(slot: UInt32, attempt: Int = 0) -> Bool {
        let cpu = self.cpu
        guard let id = context(cpu.registers[0]) else {
            note("slot \(slot) called without a live context")
            cpu.registers[0] = 0
            return true
        }
        if slot == 117 { return getString(id) }
        switch slot {
        case 649: return mapBuffer(id, range: false)
        case 787: return mapBuffer(id, range: true)
        case 650: return unmapBuffer(id)
        case 788: return flushMapping(id)
        case 652: return bufferPointer(id)
        default: break
        }
        statistics.slots += 1
        let count = Int(backend.arity(slot))
        guard count >= 0 else {
            fail(id, Self.glInvalidOperation, String(format: "slot %u has no OpenGL ES 2 call, r1 %08x r2 %08x", slot, cpu.registers[1], cpu.registers[2]))
            return true
        }
        guard let words = arguments.arguments(count: count) else {
            fail(id, Self.glInvalidOperation, "slot \(slot) arguments are unreadable")
            return true
        }
        var result: UInt32 = 0
        let started = DispatchTime.now().uptimeNanoseconds
        let status = arguments.execute(context: id, slot: slot, arguments: words, using: backend.execute, result: &result)
        spent.execute &+= DispatchTime.now().uptimeNanoseconds &- started
        if status == 0 { trackTextures(id, slot: slot, words: words) }
        if status == 0, slot == 5, words[0] == Self.glTexture2D { refreshSurface(id, texture: words[1]) }
        if status == -9, attempt == 0, let range = arguments.blockedRead, routinesMatches() {
            // native transfers cannot fault ios pages in, and a mapping made before the call is gone by then
            return fetch(range.address, count: Int(range.count)) { [unowned self] bytes in
                if let bytes { self.arguments.stage(address: range.address, bytes: bytes) }
                return self.dispatch(slot: slot, attempt: 1)
            }
        }
        if status != 0 {
            statistics.failures += 1
            fail(id, Self.glInvalidOperation, "slot \(slot) failed with \(status), words " + words.map { String(format: "%08x", $0) }.joined(separator: " "))
        }
        cpu.registers[0] = status == 0 ? result : 0
        return true
    }

    private func textureKey(_ id: UInt32, _ texture: UInt32) -> UInt64 { UInt64(id) << 32 | UInt64(texture) }

    /// `glMapBufferOES(target, access)` and `glMapBufferRangeEXT(target, offset, length, access)`. es2 cannot map
    /// a buffer: the ios gets a block of its own heap that starts as the bytes of the buffer, taken from the
    /// copy the driver keeps, or zeros when the access says the old bytes do not matter or no copy exists. The
    /// unmap, or a flush of a range, uploads what the app wrote
    private func mapBuffer(_ id: UInt32, range: Bool) -> Bool {
        statistics.slots += 1
        guard let words = arguments.arguments(count: range ? 4 : 2), routinesMatches() else {
            fail(id, Self.glInvalidOperation, "buffer map arguments are unreadable")
            return true
        }
        let key = textureKey(id, words[0])
        var size: UInt32 = 0
        let sizeStatus = arguments.execute(context: id, slot: 649, arguments: [words[0], 0], using: backend.execute, result: &size)
        guard sizeStatus == 0 else {
            statistics.failures += 1
            fail(id, sizeStatus == -3 ? Self.glOutOfMemory : Self.glInvalidOperation, "buffer map failed with \(sizeStatus)")
            return true
        }
        // no buffer bound or an empty one: the host already queued the error if there was one
        guard size != 0 else { return finish(0) }
        // OES_mapbuffer keeps the buffer's bytes behind the pointer: an engine that writes part of a buffer, a ring of
        // vertices, must not get zeros uploaded over the rest
        let offset = range ? words[1] : 0, length = range ? words[2] : size, access = range ? words[3] : Self.mapWrite
        if !range, words[1] != Self.glWriteOnlyOES {
            fail(id, Self.glInvalidEnum, String(format: "glMapBufferOES access %x is not write only", words[1]))
            return true
        }
        guard length > 0, UInt64(offset) + UInt64(length) <= UInt64(size), access & ~Self.mapAccessMask == 0, access & (Self.mapRead | Self.mapWrite) != 0 else {
            fail(id, Self.glInvalidValue, "glMapBufferRangeEXT range or access is invalid")
            return true
        }
        guard mappedBuffers[key] == nil else {
            fail(id, Self.glInvalidOperation, "a buffer that is already mapped cannot be mapped")
            return true
        }
        return iosCall.call(routines.malloc | 1, arguments: [length], on: cpu) { [unowned self] cpu, pointer in
            guard pointer != 0 else {
                self.fail(id, Self.glOutOfMemory, "ios malloc failed for a mapped buffer of \(length) bytes")
                return true
            }
            // the ios kernel maps the pages now, the unmap reads them back
            return self.iosCall.call(self.routines.memset, arguments: [pointer, 0, length], on: cpu) { [unowned self] _, _ in
                self.mappedBuffers[key] = Mapping(pointer: pointer, offset: offset, length: length, access: access)
                let preserve = access & (Self.mapInvalidateRange | Self.mapInvalidateBuffer) == 0
                guard preserve else { return self.finish(pointer) }
                var unused: UInt32 = 0
                let read = self.arguments.execute(context: id, slot: 648, arguments: [words[0], offset, length, pointer], using: self.backend.execute, result: &unused)
                if read != 0 { self.note("mapped buffer keeps zeros, reading its bytes failed with \(read)") }
                return self.finish(pointer)
            }
        }
    }

    /// `glUnmapBufferOES(target)`: the block is uploaded with `glBufferSubData` and freed
    private func unmapBuffer(_ id: UInt32) -> Bool {
        statistics.slots += 1
        guard let words = arguments.arguments(count: 1), routinesMatches() else {
            fail(id, Self.glInvalidOperation, "glUnmapBufferOES arguments are unreadable")
            return true
        }
        let key = textureKey(id, words[0])
        guard let mapping = mappedBuffers.removeValue(forKey: key) else {
            fail(id, Self.glInvalidOperation, "glUnmapBufferOES on a buffer that is not mapped")
            return true
        }
        // an explicit flush already uploaded what the app flushed
        guard mapping.access & Self.mapWrite != 0, mapping.access & Self.mapFlushExplicit == 0 else {
            return iosCall.call(routines.free | 1, arguments: [mapping.pointer], on: cpu) { [unowned self] _, _ in self.finish(1) }
        }
        return uploadMapping(id, target: words[0], mapping: mapping, from: 0, length: mapping.length, attempt: 0) { [unowned self] ok in
            self.iosCall.call(self.routines.free | 1, arguments: [mapping.pointer], on: self.cpu) { [unowned self] _, _ in self.finish(ok ? 1 : 0) }
        }
    }

    /// `glFlushMappedBufferRangeEXT(target, offset, length)`, offset from the start of the mapped range
    private func flushMapping(_ id: UInt32) -> Bool {
        statistics.slots += 1
        guard let words = arguments.arguments(count: 3), let mapping = mappedBuffers[textureKey(id, words[0])] else {
            fail(id, Self.glInvalidOperation, "glFlushMappedBufferRangeEXT on a buffer that is not mapped")
            return true
        }
        guard mapping.access & Self.mapFlushExplicit != 0, UInt64(words[1]) + UInt64(words[2]) <= UInt64(mapping.length) else {
            fail(id, mapping.access & Self.mapFlushExplicit == 0 ? Self.glInvalidOperation : Self.glInvalidValue, "glFlushMappedBufferRangeEXT range is not flushable")
            return true
        }
        return uploadMapping(id, target: words[0], mapping: mapping, from: words[1], length: words[2], attempt: 0) { [unowned self] _ in self.finish(0) }
    }

    /// `glGetBufferPointervOES(target, pname, params)` answers the pointer of a mapped buffer
    private func bufferPointer(_ id: UInt32) -> Bool {
        statistics.slots += 1
        guard let words = arguments.arguments(count: 3), words[1] == Self.bufferMapPointer, words[2] != 0 else {
            fail(id, Self.glInvalidEnum, "glGetBufferPointervOES asks for something other than the map pointer")
            return true
        }
        let pointer = mappedBuffers[textureKey(id, words[0])]?.pointer ?? 0
        return write([(words[2], Self.littleEndian(pointer))]) { [unowned self] ok in
            if !ok { self.fail(id, Self.glInvalidOperation, "glGetBufferPointervOES result is not writable") }
            return self.finish(0)
        }
    }

    private func uploadMapping(_ id: UInt32, target: UInt32, mapping: Mapping, from: UInt32, length: UInt32, attempt: Int,
                               then: @escaping (Bool) -> Bool) -> Bool {
        var unused: UInt32 = 0
        let status = arguments.execute(context: id, slot: 647, arguments: [target, mapping.offset + from, length, mapping.pointer + from], using: backend.execute, result: &unused)
        if status == -9, attempt == 0, let range = arguments.blockedRead {
            // the ios dropped pages of the block since the app wrote to them
            return fetch(range.address, count: Int(range.count)) { [unowned self] bytes in
                if let bytes { self.arguments.stage(address: range.address, bytes: bytes) }
                return self.uploadMapping(id, target: target, mapping: mapping, from: from, length: length, attempt: 1, then: then)
            }
        }
        if status != 0 {
            statistics.failures += 1
            note("buffer unmap upload failed with \(status)")
            _ = backend.error(id, Self.glInvalidOperation)
        }
        return then(status == 0)
    }

    /// which texture each unit has bound, and which textures stop showing a surface
    private func trackTextures(_ id: UInt32, slot: UInt32, words: [UInt32]) {
        switch slot {
        case 342: activeUnit[id] = words[0] &- 0x84C0
        case 5 where words[0] == Self.glTexture2D: boundTextures[UInt64(id) << 32 | UInt64(activeUnit[id] ?? 0)] = words[1]
        case 672:
            if words[0] == 0x8D40 || words[0] == 0x8CA9 { drawFramebuffer[id] = words[1] }
            if words[0] == 0x8D40 || words[0] == 0x8CA8 { readFramebuffer[id] = words[1] }
        case 679 where words[1] == 0x8CE0:
            let framebuffer = words[0] == 0x8CA8 ? readFramebuffer[id] ?? 0 : drawFramebuffer[id] ?? 0
            framebufferSurfaces[textureKey(id, framebuffer)] = nil
        case 677 where words[1] == 0x8CE0:
            let bound = words[0] == 0x8CA8 ? readFramebuffer[id] ?? 0 : drawFramebuffer[id] ?? 0
            let framebuffer = textureKey(id, bound)
            framebufferSurfaces[framebuffer] = nil
            if words[2] == Self.glTexture2D, words[4] == 0,
               let key = aliases[textureKey(id, words[3])]?.info.key ?? boundSurfaces[textureKey(id, words[3])] {
                framebufferSurfaces[framebuffer] = key
                images[key]?.gpuTarget = true
                images[key]?.renderer = id
                aliases = aliases.filter { $0.value.info.key != key }
            }
        case 65, 67, 405, 10:
            if slot != 10 || words[0] & 0x4000 != 0,
               let key = framebufferSurfaces[textureKey(id, drawFramebuffer[id] ?? 0)] {
                images[key]?.renderer = id
                images[key]?.gpuNewer = true
            }
        case 673:
            memory.begin()
            if words[0] <= 4096, let names = self.words(at: words[1], count: Int(words[0])) {
                for name in names {
                    framebufferSurfaces[textureKey(id, name)] = nil
                    if drawFramebuffer[id] == name { drawFramebuffer[id] = 0 }
                    if readFramebuffer[id] == name { readFramebuffer[id] = 0 }
                }
            }
        case 301 where words[0] == Self.glTexture2D:
            // new storage replaces the alias of the image
            if let texture = boundTextures[UInt64(id) << 32 | UInt64(activeUnit[id] ?? 0)] {
                aliases[textureKey(id, texture)] = nil
                boundSurfaces[textureKey(id, texture)] = nil
            }
        case 59:
            memory.begin()
            if words[0] <= 4096, let names = self.words(at: words[1], count: Int(words[0])) {
                for name in names {
                    aliases[textureKey(id, name)] = nil
                    boundSurfaces[textureKey(id, name)] = nil
                }
            }
        default: break
        }
    }

    private func recordAlias(_ info: SurfaceInfo, id: UInt32) {
        guard let texture = boundTextures[UInt64(id) << 32 | UInt64(activeUnit[id] ?? 0)] else { return }
        boundSurfaces[textureKey(id, texture)] = info.key
        guard images[info.key]?.gpuTarget != true else { return }
        aliases[textureKey(id, texture)] = Alias(info: info, process: cpu.cp15.contextID & 0xFF)
    }

    /// Uploads the surface of a texture that was just bound again when the app wrote to it since, at most
    /// once per frame. pages the ios has dropped keep the old pixels until the next frame
    private func refreshSurface(_ id: UInt32, texture: UInt32) {
        let key = textureKey(id, texture)
        guard var alias = aliases[key], alias.checkedAt != statistics.presents,
              alias.process == cpu.cp15.contextID & 0xFF, let known = images[alias.info.key], known.process == alias.process,
              known.fingerprint != 0, !known.gpuTarget else { return }
        alias.checkedAt = statistics.presents
        aliases[key] = alias
        let info = alias.info
        memory.begin()
        // the unchanged surface of a frame costs a hash in place, the copy is made only for an upload
        let fingerprint = self.fingerprint(of: info)
        guard fingerprint != 0, fingerprint != known.fingerprint else { return }
        var pixels = [UInt8](repeating: 0, count: info.length)
        guard pixels.withUnsafeMutableBytes({ memory.copy(info.base, count: info.length, into: $0.baseAddress!) }) else { return }
        statistics.refreshes += 1
        let status = uploadImage(info, context: id, pixels: pixels)
        guard status == 0 else { note("refresh of IOSurface \(info.key) failed with \(status)"); return }
        images[info.key] = Uploaded(context: id, seed: known.seed, process: alias.process, fingerprint: fingerprint)
    }

    private func fail(_ id: UInt32, _ error: UInt32, _ message: String) {
        note(message)
        _ = backend.error(id, error)
        cpu.registers[0] = 0
    }

    private func getString(_ id: UInt32) -> Bool {
        guard let name = arguments.arguments(count: 1)?[0], let pool = pools[id],
              let entry = Self.strings.first(where: { $0.name == name }) else {
            fail(id, Self.glInvalidEnum, String(format: "glGetString with unknown name %x", arguments.arguments(count: 1)?[0] ?? 0))
            return true
        }
        cpu.registers[0] = pool + entry.offset
        return true
    }


    /// a ios function pointer from a native window, Thumb only because that is what `BrightonIOSCall` runs
    private func windowFunction(_ window: UInt32, _ index: Int) -> UInt32? {
        guard let word = words(at: window &+ UInt32(index * 4), count: 1)?[0], word & 1 == 1 else { return nil }
        return word
    }

    /// `gliBindViewES(context, window, retained, format)`: the window is QuartzCore's native window of a
    /// CAEAGLLayer. Its first buffer, an IOSurface, becomes the storage of the bound renderbuffer
    private func bindView() -> Bool {
        memory.begin()
        let window = cpu.registers[1], format = cpu.registers[3]
        guard let id = context(cpu.registers[0]), let pool = pools[id], routinesMatches() else {
            note("gliBindViewES without a live context")
            return finish(0)
        }
        guard window != 0 else { return detachView(id) { [unowned self] in self.finish(1) } }
        guard format == Self.glRenderbufferRGBA8 || format == Self.glRenderbufferRGB565 else {
            note(String(format: "gliBindViewES format %x is not provided", format))
            return finish(0)
        }
        guard drawables[id] == nil, let attach = windowFunction(window, Self.windowAttach), let begin = windowFunction(window, Self.windowBegin),
              let detach = windowFunction(window, Self.windowDetach), let version = words(at: window, count: 1)?[0] else {
            note("gliBindViewES window is not usable")
            return finish(0)
        }
        let properties = version >= 2 ? windowFunction(window, Self.windowProperties) : nil
        guard version < 2 || properties != nil else {
            note("gliBindViewES window has no properties function")
            return finish(0)
        }
        let record = pool + Self.recordOffset
        return iosCall.call(attach, arguments: [window, 0x4247_5241, record], on: cpu) { [unowned self] _, accepted in
            guard accepted == 1 else {
                self.note("native window refused the BGRA format")
                return self.finish(0)
            }
            let begun: (UInt32) -> Bool = { flags in
                self.iosCall.call(begin, arguments: [window], on: self.cpu) { [unowned self] _, surface in
                    guard surface != 0 else {
                        self.note("native window has no buffer")
                        return self.iosCall.call(detach, arguments: [window], on: self.cpu) { [unowned self] _, _ in self.finish(0) }
                    }
                    return self.attachDrawable(id, window: window, surface: surface, flags: flags, format: format) ? self.finish(1) : self.failDrawable(window: window, detach: detach)
                }
            }
            guard let properties else { return begun(0) }
            return self.iosCall.call(properties, arguments: [window], on: self.cpu) { _, flags in begun(flags & ~8) }
        }
    }

    private func failDrawable(window: UInt32, detach: UInt32) -> Bool {
        iosCall.call(detach, arguments: [window], on: cpu) { [unowned self] _, _ in self.finish(0) }
    }

    /// Releases the window of a context's drawable, `then` runs when the ios is done with it
    private func detachView(_ id: UInt32, then: @escaping () -> Bool) -> Bool {
        guard let drawable = drawables.removeValue(forKey: id) else { return then() }
        let status = backend.drawable(id, Self.drawableDetach, 0, 0, 0)
        if status != 0 { note("host drawable of context \(id) cannot be dropped: \(status)") }
        guard let detach = windowFunction(drawable.window, Self.windowDetach) else { return then() }
        return iosCall.call(detach, arguments: [drawable.window], on: cpu) { _, _ in then() }
    }

    /// the id and size of a window buffer, an IOSurface object that must be BGRA
    private func drawableSurface(_ surface: UInt32, flags: UInt32) -> (key: UInt32, width: UInt32, height: UInt32)? {
        memory.begin()
        guard let handle = words(at: surface + 8, count: 1), let client = surfaceClient(handle[0]),
              client[12] == Self.pixelFormatBGRA, client[16] & 0xFFFF == 4, client[6] != 0, client[8] > 0, client[9] > 0 else {
            note("EAGL drawable surface is not a BGRA IOSurface")
            return nil
        }
        guard flags & 4 == 0 else {
            note(String(format: "EAGL drawable flags %x ask for a rotated buffer, not provided", flags))
            return nil
        }
        return (client[6], client[8], client[9])
    }

    /// Makes the bound renderbuffer host storage of the size of `surface`, the first buffer of the window
    private func attachDrawable(_ id: UInt32, window: UInt32, surface: UInt32, flags: UInt32, format: UInt32) -> Bool {
        guard let buffer = drawableSurface(surface, flags: flags) else { return false }
        let operation = format == Self.glRenderbufferRGB565 ? Self.drawableAttachRGB565 : Self.drawableAttach
        let status = backend.drawable(id, operation, buffer.key, buffer.width, buffer.height)
        guard status == 0 else {
            note("host drawable for IOSurface \(buffer.key) failed with \(status)")
            return false
        }
        drawables[id] = Drawable(window: window, surface: surface, key: buffer.key, width: buffer.width, height: buffer.height, flags: flags)
        markRendered(id, key: buffer.key)
        return true
    }

    /// the next buffer of the window, the renderbuffer keeps its storage and only the target image changes
    private func advanceDrawable(_ id: UInt32, surface: UInt32) -> Bool {
        guard var drawable = drawables[id], let buffer = drawableSurface(surface, flags: drawable.flags),
              buffer.width == drawable.width, buffer.height == drawable.height else {
            note("the next buffer of the EAGL window changed size")
            return false
        }
        drawable.surface = surface
        drawable.key = buffer.key
        drawables[id] = drawable
        markRendered(id, key: buffer.key)
        return true
    }

    /// the ios bytes of a surface the app renders into are never the picture, see bindSurface
    private func markRendered(_ id: UInt32, key: UInt32) {
        images[UInt64(key)] = Uploaded(context: id, seed: nil, gpuTarget: true, rendered: true)
    }

    /// `gliPresentViewES(context)`: the frame goes into the image of the buffer, the window swaps it
    /// onto the layer and hands out the next buffer
    private func presentView() -> Bool {
        memory.begin()
        guard let id = context(cpu.registers[0]), let drawable = drawables[id], routinesMatches(),
              let swap = windowFunction(drawable.window, Self.windowSwap), let begin = windowFunction(drawable.window, Self.windowBegin) else {
            note("gliPresentViewES without a bound drawable")
            return finish(0)
        }
        statistics.presents += 1
        statistics.gamePresents += 1
        let status = backend.drawable(id, Self.drawablePresent, drawable.key, drawable.width, drawable.height)
        guard status == 0 else {
            statistics.failures += 1
            note("host present of IOSurface \(drawable.key) failed with \(status)")
            return finish(0)
        }
        let window = drawable.window
        return iosCall.call(swap, arguments: [window, 1], on: cpu) { [unowned self] _, swapped in
            guard swapped == 1 else {
                self.statistics.windowFailures += 1
                self.note("native window swap failed with \(swapped)")
                return self.finish(0)
            }
            return self.iosCall.call(begin, arguments: [window], on: self.cpu) { [unowned self] _, surface in
                guard surface != 0, self.advanceDrawable(id, surface: surface) else {
                    self.statistics.windowFailures += 1
                    self.note("native window has no next buffer")
                    return self.finish(0)
                }
                return self.finish(1)
            }
        }
    }


    /// `gliSetInteger(context, selector, values)`
    private func set() -> Bool {
        let cpu = self.cpu
        memory.begin()
        let selector = cpu.registers[1], values = cpu.registers[2]
        guard let id = context(cpu.registers[0]) else { return unsupported("gliSetInteger without a live context") }
        switch selector {
        case Self.setUnknown608:
            // one word from QuartzCore, only SGX's GLEngine read it
            cpu.registers[0] = words(at: values, count: 1) == nil ? Self.failure : 0
        case Self.setIOSurfaceTexture:
            return bindSurface(id, values, attempt: 0)
        case Self.finishIOSurfaceTexture:
            // (target, one word that was 0), sent after the 0x38e call for the same texture
            cpu.registers[0] = words(at: values, count: 2)?[0] == Self.glTexture2D ? 0 : Self.failure
        default:
            note(String(format: "gliSetInteger selector %x is not provided", selector))
            cpu.registers[0] = Self.failure
        }
        return true
    }

    private func surfaceClient(_ address: UInt32) -> [UInt32]? {
        guard let raw = words(at: address, count: 17) else { return nil }
        return firmware.surfaceClient(raw)
    }

    /// the (internal format, format, type) triples CoreAnimation and CoreVideo texture caches bind an IOSurface with,
    /// the IOSurface pixel format fourcc and element size each one may read, and the host image format it becomes
    /// (`BRIGHTON_GL_IMAGE_*`). 9B206 labels have no fourcc and one element word, `elementMask` compares all of it
    private struct SurfaceLayout {
        let internalFormats: [UInt32], format: UInt32, types: [UInt32]
        let fourcc: UInt32, element: UInt32, elementMask: UInt32, bytes: Int, image: Int32
    }

    private static let surfaceLayouts: [SurfaceLayout] = [
        // 'BGRA'
        SurfaceLayout(internalFormats: [0x1908], format: 0x80E1, types: [0x1401, 0x8367], fourcc: pixelFormatBGRA, element: 4, elementMask: 0xFFFF, bytes: 4, image: 1),
        // ios 6 also imports untagged four-channel surfaces with explicit bgra byte order
        SurfaceLayout(internalFormats: [0x1908], format: 0x80E1, types: [0x1401], fourcc: 0, element: 0x0101_0004, elementMask: 0xFFFF_FFFF, bytes: 4, image: 1),
        // 'RGBA'
        SurfaceLayout(internalFormats: [0x1908], format: 0x1908, types: [0x1401], fourcc: 0x5247_4241, element: 4, elementMask: 0xFFFF, bytes: 4, image: 0),
        // core animation's 'A008' shadow mask, sampled as GL_ALPHA
        SurfaceLayout(internalFormats: [0x1906], format: 0x1906, types: [0x1401], fourcc: 0x4130_3038, element: 1, elementMask: 0xFFFF, bytes: 1, image: 10),
        // 'L008' as luminance, then as EXT_texture_rg red
        SurfaceLayout(internalFormats: [0x1909], format: 0x1909, types: [0x1401], fourcc: 0x4C30_3038, element: 1, elementMask: 0xFFFF, bytes: 1, image: 2),
        SurfaceLayout(internalFormats: [0x1903], format: 0x1903, types: [0x1401], fourcc: 0x4C30_3038, element: 1, elementMask: 0xFFFF, bytes: 1, image: 6),
        // '2C08', the chroma plane of a bi-planar buffer, as luminance alpha or EXT_texture_rg red/green
        SurfaceLayout(internalFormats: [0x190A], format: 0x190A, types: [0x1401], fourcc: 0x3243_3038, element: 2, elementMask: 0xFFFF, bytes: 2, image: 4),
        SurfaceLayout(internalFormats: [0x8227], format: 0x8227, types: [0x1401], fourcc: 0x3243_3038, element: 2, elementMask: 0xFFFF, bytes: 2, image: 7),
        // 16LE555 (preview thumbnails in settings) is uploaded as BGRA 5_5_5_1 words with an unused top bit
        SurfaceLayout(internalFormats: [0x1908], format: 0x80E1, types: [0x8034], fourcc: pixelFormat555, element: 2, elementMask: 0xFFFF, bytes: 2, image: 3),
        // 16LE565
        SurfaceLayout(internalFormats: [0x1907], format: 0x1907, types: [0x8363], fourcc: 0x4C35_3635, element: 2, elementMask: 0xFFFF, bytes: 2, image: 5),
        // 9B206 icon labels use both untagged two-byte luminance/alpha element words
        SurfaceLayout(internalFormats: [0x190A], format: 0x190A, types: [0x1401], fourcc: 0, element: 0x0101_0002, elementMask: 0xFFFF_FFFF, bytes: 2, image: 4),
        SurfaceLayout(internalFormats: [0x190A], format: 0x190A, types: [0x1401], fourcc: 0, element: 0x0101_0102, elementMask: 0xFFFF_FFFF, bytes: 2, image: 4),
        // APPLE_rgb_422: '2vuy' (Cb Y0 Cr Y1) and 'yuvs' (Y0 Cb Y1 Cr), the byte order follows the IOSurface format
        SurfaceLayout(internalFormats: [0x8A1F, 0x1907, 0x85B9], format: 0x8A1F, types: [0x85BA, 0x85BB], fourcc: 0x3276_7579, element: 2, elementMask: 0xFFFF, bytes: 2, image: 8),
        SurfaceLayout(internalFormats: [0x8A1F, 0x1907, 0x85B9], format: 0x8A1F, types: [0x85BA, 0x85BB], fourcc: 0x7975_7673, element: 2, elementMask: 0xFFFF, bytes: 2, image: 9),
        SurfaceLayout(internalFormats: [0x8A1F, 0x1907, 0x85B9], format: 0x85B9, types: [0x85BA, 0x85BB], fourcc: 0x3276_7579, element: 2, elementMask: 0xFFFF, bytes: 2, image: 8),
        SurfaceLayout(internalFormats: [0x8A1F, 0x1907, 0x85B9], format: 0x85B9, types: [0x85BA, 0x85BB], fourcc: 0x7975_7673, element: 2, elementMask: 0xFFFF, bytes: 2, image: 9),
    ]

    private struct SurfaceInfo {
        let key: UInt64
        let width: UInt32, height: UInt32, rowBytes: UInt32
        var surfaceID: UInt32 { UInt32(truncatingIfNeeded: key) }
        var plane: UInt32? { key >> 32 == 0 ? nil : UInt32(key >> 32) - 1 }
        let base: UInt32, seedAddress: UInt32, client: UInt32, length: Int, format: Int32, needsMap: Bool
    }

    /// reads the ios IOSurface client structure for the texture description at `values`
    private func describeSurface(_ values: UInt32) -> SurfaceInfo? {
        guard let w = words(at: values, count: 9), w[1] == Self.glTexture2D,
              let object = surfaces[cpu.cp15.contextID & 0xFF], let handle = words(at: object + 8, count: 1),
              let client = surfaceClient(handle[0]),
              client[6] == w[0], w[3] > 0, w[4] > 0 else {
            note("IOSurface texture description does not match its client: \(words(at: values, count: 9) ?? [])")
            return nil
        }
        if client[12] == 0x34323076 || client[12] == 0x34323066 {
            return describePlane(w, client: client, pointer: handle[0])
        }
        guard w[7] == 0, client[8] == w[3], client[9] == w[4], let layout = Self.surfaceLayouts.first(where: {
            $0.internalFormats.contains(w[2]) && $0.format == w[5] && $0.types.contains(w[6]) &&
                $0.fourcc == client[12] && client[16] & $0.elementMask == $0.element
        }), UInt64(w[3]) * UInt64(layout.bytes) <= UInt64(client[10]),
              UInt64(w[3]) * UInt64(w[4]) <= 16 << 20 else {
            note("IOSurface texture format is not supported: \(w), client \(client)")
            return nil
        }
        // a 422 pair shares its chroma, CoreVideo only makes even widths
        let packed422 = layout.format == 0x8A1F || layout.format == 0x85B9
        guard !packed422 || w[3] % 2 == 0 else {
            note("IOSurface 422 texture has an odd width: \(w)")
            return nil
        }
        let format = layout.image
        let pixelBytes = layout.bytes
        let length = Int(client[10]) * Int(w[4] - 1) + Int(w[3]) * pixelBytes
        guard length <= 64 << 20, UInt64(client[2]) + UInt64(client[11]) + UInt64(length) <= 1 << 32,
              client[4] <= UInt32.max - 8 else {
            note("IOSurface \(w[0]) exceeds the host pixel range")
            return nil
        }
        return SurfaceInfo(key: UInt64(w[0]), width: w[3], height: w[4], rowBytes: client[10],
                           base: client[2] + client[11], seedAddress: client[4] + 8, client: handle[0], length: length, format: format, needsMap: client[2] == 0)
    }

    private func describePlane(_ w: [UInt32], client: [UInt32], pointer: UInt32) -> SurfaceInfo? {
        guard let profile = firmware.surfacePlanes, w[7] < 2, w[6] == 0x1401,
              (1...4096).contains(client[8]), (1...4096).contains(client[9]),
              UInt64(pointer) + UInt64(profile.first) + 80 <= 1 << 32,
              words(at: pointer + profile.count, count: 1)?[0] == 2,
              let allocation = words(at: pointer + profile.allocation, count: 1)?[0],
              let plane = words(at: pointer + profile.first + w[7] * 40, count: 10) else {
            note("IOSurface plane table is unreadable or has an invalid plane count")
            return nil
        }
        let chroma = w[7] == 1
        let width = chroma ? (client[8] + 1) / 2 : client[8]
        let height = chroma ? (client[9] + 1) / 2 : client[9]
        let unit: UInt32 = chroma ? 2 : 1
        let image: Int32
        switch (chroma, w[2], w[5]) {
        case (false, 0x1909, 0x1909): image = 2
        case (false, 0x1903, 0x1903), (false, 0x8229, 0x1903): image = 6
        case (true, 0x190A, 0x190A): image = 4
        case (true, 0x8227, 0x8227), (true, 0x822B, 0x8227): image = 7
        default:
            note("IOSurface plane GL format does not match its Y or CbCr channels")
            return nil
        }
        let length = UInt64(plane[4]) * UInt64(height - 1) + UInt64(width) * UInt64(unit)
        guard w[3] == width, w[4] == height, plane[0] == width, plane[1] == height,
              plane[6] == 0x01010000 | unit, UInt64(width) * UInt64(unit) <= UInt64(plane[4]),
              length <= 8 << 20, UInt64(plane[3]) + length <= UInt64(allocation),
              UInt64(client[2]) + UInt64(plane[3]) + length <= 1 << 32, client[4] <= UInt32.max - 8 else {
            note("IOSurface plane dimensions, row pitch or byte range are invalid")
            return nil
        }
        let key = UInt64(w[7] + 1) << 32 | UInt64(client[6])
        return SurfaceInfo(key: key, width: width, height: height, rowBytes: plane[4],
            base: client[2] + plane[3], seedAddress: client[4] + 8, client: pointer, length: Int(length), format: image, needsMap: client[2] == 0)
    }

    private func bindImage(_ info: SurfaceInfo, context: UInt32, created: inout UInt32) -> Int32 {
        guard let plane = info.plane else { return backend.imageBind(context, info.surfaceID, info.width, info.height, &created) }
        return arguments.execute(context: context, slot: 0x10000, arguments: [info.surfaceID, plane, info.width, info.height, UInt32(info.format)], using: backend.execute, result: &created)
    }

    private func uploadImage(_ info: SurfaceInfo, context: UInt32, pixels: [UInt8]) -> Int32 {
        guard let plane = info.plane else {
            return pixels.withUnsafeBufferPointer { backend.imageUpload(context, info.surfaceID, $0.baseAddress, info.rowBytes, info.width, info.height, info.format) }
        }
        arguments.stage(address: info.base, bytes: pixels)
        var result: UInt32 = 0
        return arguments.execute(context: context, slot: 0x10001,
            arguments: [info.surfaceID, plane, info.base, info.rowBytes, info.width, info.height, UInt32(info.format)], using: backend.execute, result: &result)
    }

    private func readable(_ address: UInt32, count: Int) -> Bool {
        var cursor = address & ~0xFFF
        let end = UInt64(address) + UInt64(count)
        while UInt64(cursor) < end {
            if cpu.hostAddress(ofVirtual: cursor, for: .read) == nil { return false }
            guard cursor <= UInt32.max - 0x1000 else { break }
            cursor += 0x1000
        }
        return true
    }

    /// Runs `memcmp(range, range)` in the ios for each range, so its pages get mapped
    private func touch(_ ranges: [(address: UInt32, count: UInt32)], then: @escaping () -> Bool) -> Bool {
        guard let range = ranges.first else { return then() }
        return iosCall.call(routines.memcmp | 1, arguments: [range.address, range.address, range.count], on: cpu) { [unowned self] _, _ in
            self.touch(Array(ranges.dropFirst()), then: then)
        }
    }

    /// host copy of ios bytes that `fetch` fills one chunk at a time
    private final class Fetched {
        var bytes: [UInt8]
        init(count: Int) { bytes = [UInt8](repeating: 0, count: count) }
    }

    /// Copies ios bytes into host memory, with `nil` when a chunk cannot be mapped. The ios
    /// kernel drops page mappings of a process at will, and a surface of a few megabytes loses
    /// its first pages while `memcmp` faults in the last ones. Each chunk is therefore copied
    /// right after the `memcmp` that mapped it, never in a later pass
    private func fetch(_ address: UInt32, count: Int, into target: Fetched? = nil, filled: Int = 0, retried: Bool = false,
                       then: @escaping ([UInt8]?) -> Bool) -> Bool {
        memory.begin()
        let target = target ?? Fetched(count: count)
        guard filled < count else { return then(target.bytes) }
        let start = address &+ UInt32(filled)
        let length = min(count - filled, Self.pageInChunk)
        let copyStarted = DispatchTime.now().uptimeNanoseconds
        let copied = target.bytes.withUnsafeMutableBytes { memory.copy(start, count: length, into: $0.baseAddress! + filled) }
        spent.fetch &+= DispatchTime.now().uptimeNanoseconds &- copyStarted
        if copied { return fetch(address, count: count, into: target, filled: filled + length, then: then) }
        guard !retried else { return then(nil) }
        return iosCall.call(routines.memcmp | 1, arguments: [start, start, UInt32(length)], on: cpu) { [unowned self] _, _ in
            self.fetch(address, count: count, into: target, filled: filled, retried: true, then: then)
        }
    }

    /// IOSurfaceClientLock (r0 the client) of a surface the gpu drew into as a framebuffer: its ios bytes are stale. The
    /// lock runs first, it maps the surface into the process, then the host pixels go there and the lock's result goes
    /// back to the caller. Safari reads tab thumbnails this way, CARenderServerRenderLayer draws them in backboardd.
    /// EAGL drawables are presented by the gpu and never read like this
    private func readBack() -> Bool {
        let client = cpu.registers[0], process = cpu.cp15.contextID & 0xFF
        if let resuming = resumingLock, resuming.process == process, resuming.client == client {
            resumingLock = nil
            return false
        }
        // the driver locks surfaces itself to read them for an upload
        guard cpu.registers.lr & ~1 != BrightonIOSCall.returnAddress, client != 0, let c = surfaceClient(client) else { return false }
        if c[12] == 0x34323076 || c[12] == 0x34323066 {
            guard (0..<2).contains(where: { plane in
                let known = images[UInt64(plane + 1) << 32 | UInt64(c[6])]
                return known?.gpuNewer == true && known?.renderer != nil
            }) else { return false }
            resumingLock = (process, client)
            let values = [cpu.registers[0], cpu.registers[1], cpu.registers[2]]
            return iosCall.call((surfaceLock.unslidAddress &+ slide) | 1, arguments: values, on: cpu) { [unowned self] _, locked in
                self.resumingLock = nil
                guard locked == 0 else { return self.finish(locked) }
                return self.copyBackPlanes(client) { [unowned self] success in self.finish(success ? locked : Self.failure) }
            }
        }
        guard let known = images[UInt64(c[6])], known.gpuTarget, known.gpuNewer, (firmware.build == "7C145" || !known.rendered), known.renderer != nil,
              (c[12] == Self.pixelFormatBGRA && c[16] & 0xFFFF == 4) || (firmware.build == "7C145" && c[12] == Self.surfaceFormat565 && c[16] & 0xFFFF == 2) else { return false }
        resumingLock = (process, client)
        let arguments = [cpu.registers[0], cpu.registers[1], cpu.registers[2]]
        return iosCall.call((surfaceLock.unslidAddress &+ slide) | 1, arguments: arguments, on: cpu) { [unowned self] _, locked in
            self.resumingLock = nil
            guard locked == 0 else { return self.finish(locked) }
            return self.copyBack(client) { [unowned self] in self.finish(locked) }
        }
    }

    private func copyBackPlanes(_ client: UInt32, plane: UInt32 = 0, then: @escaping (Bool) -> Bool) -> Bool {
        guard plane < 2 else { return then(true) }
        memory.begin()
        guard let c = surfaceClient(client), (1...4096).contains(c[8]), (1...4096).contains(c[9]) else { return then(false) }
        let key = UInt64(plane + 1) << 32 | UInt64(c[6])
        guard let known = images[key], known.gpuNewer, let renderer = known.renderer else {
            return copyBackPlanes(client, plane: plane + 1, then: then)
        }
        let width = plane == 0 ? c[8] : (c[8] + 1) / 2
        let height = plane == 0 ? c[9] : (c[9] + 1) / 2
        let format: UInt32 = plane == 0 ? 0x1903 : 0x8227
        guard let info = describePlane([Self.glTexture2D, 0, format, width, height, format, 0x1401, plane], client: c, pointer: client),
              info.base != 0 else { return then(false) }
        let row = Int(width) * (plane == 0 ? 1 : 2)
        let length = Int(info.rowBytes) * Int(height - 1) + row
        let (status, pixels) = arguments.capture(context: renderer, slot: 0x10002,
            arguments: [info.surfaceID, plane, info.base, info.rowBytes, width, height, UInt32(info.format)],
            address: info.base, count: length, using: backend.execute)
        guard status == 0 else {
            note("IOSurface \(info.surfaceID) plane \(plane) read back failed with \(status)")
            return then(false)
        }
        statistics.readbacks += 1
        return storePlaneRows(pixels, at: info.base, stride: Int(info.rowBytes), row: row, height: Int(height)) { [unowned self] stored in
            guard stored else {
                self.note("IOSurface \(info.surfaceID) plane \(plane) has unwritable pages")
                return then(false)
            }
            self.images[key]?.gpuNewer = false
            return self.copyBackPlanes(client, plane: plane + 1, then: then)
        }
    }

    private func storePlaneRows(_ bytes: [UInt8], at address: UInt32, stride: Int, row: Int, height: Int,
                                y: Int = 0, then: @escaping (Bool) -> Bool) -> Bool {
        guard y < height else { return then(true) }
        if stride == row { return store(bytes, at: address, then: then) }
        let offset = y * stride
        return store(Array(bytes[offset..<offset + row]), at: address + UInt32(offset)) { [unowned self] stored in
            guard stored else { return then(false) }
            return self.storePlaneRows(bytes, at: address, stride: stride, row: row, height: height, y: y + 1, then: then)
        }
    }

    /// the host pixels of the locked surface `client` into its ios memory, then `then`
    private func copyBack(_ client: UInt32, then: @escaping () -> Bool) -> Bool {
        memory.begin()
        guard let c = surfaceClient(client), let renderer = images[UInt64(c[6])]?.renderer, c[2] != 0,
              (1...4096).contains(c[8]), (1...4096).contains(c[9]) else { return then() }
        let key = c[6], width = c[8], height = c[9], rowBytes = c[10]
        let rgb565 = firmware.build == "7C145" && c[12] == Self.surfaceFormat565
        let unit: UInt32 = rgb565 ? 2 : 4
        guard rowBytes >= width * unit, rowBytes % unit == 0 else { return then() }
        let length = Int(rowBytes) * Int(height - 1) + Int(width) * Int(unit)
        let capacity = Int(rowBytes) * Int(height)
        guard capacity <= 64 << 20, UInt64(c[2]) + UInt64(c[11]) + UInt64(length) <= 1 << 32 else {
            note("read back of IOSurface \(key) exceeds the host pixel range")
            return then()
        }
        let hostStride = rgb565 ? width * 4 : rowBytes
        var pixels = [UInt8](repeating: 0, count: Int(hostStride) * Int(height))
        let status = pixels.withUnsafeMutableBufferPointer { backend.imageRead(renderer, key, $0.baseAddress, hostStride, width, height, 1) }
        guard status == 0 else {
            note("read back of IOSurface \(key) failed with \(status)")
            return then()
        }
        if rgb565 {
            var converted = [UInt8](repeating: 0, count: capacity)
            for y in 0..<Int(height) {
                for x in 0..<Int(width) {
                    let source = y * Int(hostStride) + x * 4
                    let value = (UInt16(pixels[source + 2]) >> 3) << 11 | (UInt16(pixels[source + 1]) >> 2) << 5 | UInt16(pixels[source]) >> 3
                    let offset = y * Int(rowBytes) + x * 2
                    converted[offset] = UInt8(truncatingIfNeeded: value)
                    converted[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
                }
            }
            pixels = converted
        }
        statistics.readbacks += 1
        pixels.removeLast(pixels.count - length)
        return store(pixels, at: c[2] &+ c[11]) { [unowned self] stored in
            if stored { self.images[UInt64(key)]?.gpuNewer = false }
            else { self.note("IOSurface \(key) has pages the ios could not map for the read back") }
            return then()
        }
    }

    /// writes host bytes into ios memory a chunk at a time. A chunk whose pages are not mapped for writing gets an ios
    /// `memset` first, which faults them in; it is overwritten right after, before the kernel can drop them again
    private func store(_ bytes: [UInt8], at address: UInt32, filled: Int = 0, retried: Bool = false, then: @escaping (Bool) -> Bool) -> Bool {
        memory.begin()
        guard filled < bytes.count else { return then(true) }
        let start = address &+ UInt32(filled)
        let length = min(bytes.count - filled, Self.pageInChunk)
        if write(Array(bytes[filled..<filled + length]), at: start) {
            return store(bytes, at: address, filled: filled + length, then: then)
        }
        guard !retried else { return then(false) }
        return iosCall.call(routines.memset, arguments: [start, 0, UInt32(length)], on: cpu) { [unowned self] _, _ in
            self.store(bytes, at: address, filled: filled, retried: true, then: then)
        }
    }

    private func lockSurface(_ info: SurfaceInfo, id: UInt32, values: UInt32, attempt: Int = 0) -> Bool {
        var missing: [(address: UInt32, count: UInt32)] = []
        for function in [surfaceLock, surfaceUnlock] {
            let address = function.unslidAddress &+ slide
            if let bytes = memory.bytes(address, count: function.signature.count, access: .execute) {
                guard bytes == function.signature else {
                    note("IOSurface lock code differs from \(firmware.build)")
                    return finish(Self.failure)
                }
            } else { missing.append((address, UInt32(function.signature.count))) }
        }
        if !missing.isEmpty {
            guard attempt == 0, routinesMatches() else {
                note("IOSurface lock code is not readable")
                return finish(Self.failure)
            }
            return touch(missing) { [unowned self] in
                self.memory.begin()
                return self.lockSurface(info, id: id, values: values, attempt: 1)
            }
        }
        // imported surfaces need a CPU mapping before the host can copy their pixels
        return iosCall.call((surfaceLock.unslidAddress &+ slide) | 1, arguments: [info.client, 1, 0], on: cpu) { [unowned self] _, result in
            guard result == 0 else {
                self.note(String(format: "IOSurface %u read lock failed with %08x", info.surfaceID, result))
                return self.finish(Self.failure)
            }
            return self.bindSurface(id, values, attempt: 0, lockedClient: info.client)
        }
    }

    private func finishSurface(_ result: UInt32, lockedClient: UInt32?) -> Bool {
        guard let client = lockedClient else { return finish(result) }
        return iosCall.call((surfaceUnlock.unslidAddress &+ slide) | 1, arguments: [client, 1, 0], on: cpu) { [unowned self] _, unlocked in
            if unlocked != 0 { self.note(String(format: "IOSurface read unlock failed with %08x", unlocked)) }
            return self.finish(unlocked == 0 ? result : Self.failure)
        }
    }

    /// Makes the texture bound to GL_TEXTURE_2D an alias of the ios IOSurface, with the
    /// result in r0. The first attempt may hand the call to the ios to map surface pages
    private func bindSurface(_ id: UInt32, _ values: UInt32, attempt: Int, lockedClient: UInt32? = nil) -> Bool {
        memory.begin()
        guard let info = describeSurface(values) else { return finishSurface(Self.failure, lockedClient: lockedClient) }
        if info.needsMap {
            guard lockedClient == nil else {
                note("IOSurface \(info.key) has no CPU mapping after its read lock")
                return finishSurface(Self.failure, lockedClient: lockedClient)
            }
            return lockSurface(info, id: id, values: values)
        }
        var created: UInt32 = 0
        statistics.binds += 1
        let status = bindImage(info, context: id, created: &created)
        guard status == 0 else {
            note("host image for IOSurface \(info.key) failed with \(status)")
            return finishSurface(Self.failure, lockedClient: lockedClient)
        }
        // recreated storage has no uploaded seed, including across a ios page-in call
        if created != 0 { images[info.key] = nil }
        // an app renders into this surface on the gpu, what the ios cpu holds is not the picture
        if created == 0, images[info.key]?.rendered == true {
            recordAlias(info, id: id)
            return finishSurface(0, lockedClient: lockedClient)
        }
        let seed = words(at: info.seedAddress, count: 1)?[0]
        let process = cpu.cp15.contextID & 0xFF
        // GPU writes advance the seed without updating the ios CPU copy of the surface
        if created == 0, let seed, let known = images[info.key], known.fingerprint != 0,
           (known.gpuTarget || (known.seed == seed && known.process == process)),
           fingerprint(of: info) == known.fingerprint {
            recordAlias(info, id: id)
            return finishSurface(0, lockedClient: lockedClient)
        }
        let pixelsReadable = readable(info.base, count: info.length)
        if !pixelsReadable, lockedClient == nil, attempt == 0 {
            return lockSurface(info, id: id, values: values)
        }
        if attempt == 0, seed == nil {
            return touch([(info.seedAddress, 4)]) { [unowned self] in self.bindSurface(id, values, attempt: 1, lockedClient: lockedClient) }
        }
        return fetch(info.base, count: info.length) { [unowned self] pixels in
            guard let pixels else {
                // a surface only the GPU draws into never gets CPU pages
                self.note(String(format: "IOSurface %u (%ux%u, row %u, %u bytes) pixels are not readable at %08x, context %u, locked %d, the host image keeps its contents",
                                 info.surfaceID, info.width, info.height, info.rowBytes, UInt32(info.length), info.base, self.cpu.cp15.contextID & 0xFF, lockedClient == nil ? 0 : 1))
                self.images[info.key] = Uploaded(context: id, seed: nil, gpuTarget: self.images[info.key]?.gpuTarget ?? false)
                self.recordAlias(info, id: id)
                return self.finishSurface(0, lockedClient: lockedClient)
            }
            return self.uploadSurface(info, id: id, seed: seed, pixels: pixels, lockedClient: lockedClient)
        }
    }

    private func uploadSurface(_ info: SurfaceInfo, id: UInt32, seed: UInt32?, pixels: [UInt8], lockedClient: UInt32?) -> Bool {
        let fingerprint = Self.fingerprint(of: pixels)
        // page-in retries must also preserve GPU output when only the seed changed
        if let known = images[info.key], known.gpuTarget, known.fingerprint != 0, known.fingerprint == fingerprint {
            return finishSurface(0, lockedClient: lockedClient)
        }
        statistics.uploads += 1
        let uploadStarted = DispatchTime.now().uptimeNanoseconds
        defer { spent.upload &+= DispatchTime.now().uptimeNanoseconds &- uploadStarted }
        // L008 and 16LE555 keep their ios rows, the host expands them
        let uploadStatus = uploadImage(info, context: id, pixels: pixels)
        guard uploadStatus == 0 else {
            note("upload of IOSurface \(info.key) failed with \(uploadStatus)")
            return finishSurface(Self.failure, lockedClient: lockedClient)
        }
        // gliSetInteger can rebind storage already attached for gpu rendering
        let gpuTarget = images[info.key]?.gpuTarget ?? false
        images[info.key] = Uploaded(context: id, seed: seed, process: cpu.cp15.contextID & 0xFF,
                                    fingerprint: fingerprint, gpuTarget: gpuTarget)
        recordAlias(info, id: id)
        return finishSurface(0, lockedClient: lockedClient)
    }

    // sparse changes in large CPU surfaces must invalidate the host image too
    static func fingerprint(of pixels: [UInt8]) -> UInt64 {
        var hasher = BrightonSurfaceHash(length: pixels.count)
        pixels.withUnsafeBytes { hasher.update($0) }
        return hasher.value
    }

    /// the same hash over mapped ios pages, 0 when any part needs paging in
    private func fingerprint(of info: SurfaceInfo) -> UInt64 {
        let started = DispatchTime.now().uptimeNanoseconds
        defer { spent.hash &+= DispatchTime.now().uptimeNanoseconds &- started }
        var hasher = BrightonSurfaceHash(length: info.length)
        guard memory.forEachRun(info.base, count: info.length, { hasher.update($0) }) else { return 0 }
        statistics.hashedBytes += info.length
        return hasher.value
    }

    private func finish(_ result: UInt32) -> Bool {
        cpu.registers[0] = result
        return true
    }

    private func signalSwap(attempt: Int = 0) -> Bool {
        let object = cpu.registers[0], framebuffer = cpu.registers[2], transaction = cpu.registers[3]
        guard let layer = words(at: cpu.registers.sp, count: 1)?[0] else { return false }
        guard let offset = words(at: engine.privateOffset &+ slide, count: 1)?[0], (4...64).contains(offset), offset & 3 == 0,
              object != 0, object <= UInt32.max - offset,
              let storage = words(at: object + offset, count: 1)?[0], storage != 0, storage <= UInt32.max - 0x10,
              let token = words(at: storage &+ 0x10, count: 1)?[0], let id = context(token) else { return false }
        let address = engine.swapSignal.unslidAddress &+ slide
        guard let signature = memory.bytes(address, count: engine.swapSignal.signature.count, access: .execute) else {
            guard attempt == 0, routinesMatches() else {
                note("framebuffer swap signal code is not readable")
                return finish(Self.failure)
            }
            // the hardware path has never fetched the software swap entry's page
            return touch([(address, UInt32(engine.swapSignal.signature.count))]) { [unowned self] in
                self.memory.begin()
                return self.signalSwap(attempt: 1)
            }
        }
        guard signature == engine.swapSignal.signature else {
            note("framebuffer swap signal differs from \(firmware.build)")
            return finish(Self.failure)
        }
        // SGX's 0x2c1 command signals the framebuffer transaction after rendering finishes
        // without it backboardd waits for the first swap and stops processing UI changes
        var result: UInt32 = 0
        let status = arguments.execute(context: id, slot: 89, arguments: [], using: backend.execute, result: &result)
        guard status == 0 else {
            note("finishing framebuffer transaction \(transaction) failed with \(status)")
            return finish(Self.failure)
        }
        return iosCall.call(address | 1, arguments: [framebuffer, transaction, layer], on: cpu) { [unowned self] cpu, result in
            if result != 0 { self.note(String(format: "framebuffer transaction %u signal failed with %08x", transaction, result)) }
            cpu.registers[0] = result
            return true
        }
    }

    /// BGRA pixels of the last composited frame shown on the display, top row first.
    func snapshotScreen(width: Int, height: Int) -> [UInt8]? {
        guard width == pixelWidth, height == pixelHeight, let last = lastPresented else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let status = pixels.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return backend.imageRead(last.context, last.key, base, UInt32(width * 4), UInt32(width), UInt32(height), 1)
        }
        return status == 0 ? pixels : nil
    }

    /// `IOMobileFramebufferSwapSetLayer(framebuffer, layer, surface, ...)` shows a frame
    private func present() -> Bool {
        memory.begin()
        let object = cpu.registers[2]
        guard object != 0, let handle = words(at: object + 8, count: 1), let client = surfaceClient(handle[0]) else { return false }
        let key = client[6]
        statistics.presents += 1
        // surfaces drawn on the CPU never became GL images and take the existing scanout path
        guard let image = images[UInt64(key)] else { return false }
        let context = pools[image.context] != nil ? image.context : pools.keys.min() ?? 0
        let status = backend.imagePresent(context, key)
        if status != 0 {
            statistics.failures += 1
            note("presenting IOSurface \(key) failed with \(status)")
        } else {
            statistics.shown += 1
            lastPresented = (context, key)
            didPresent?()
        }
        let now = DispatchTime.now().uptimeNanoseconds
        if now >= nextReport {
            nextReport = now &+ 5_000_000_000
            report("ios gl: \(statistics.slots) calls, \(statistics.presents) swaps, \(statistics.shown) shown, \(statistics.binds) binds, \(statistics.uploads) uploads, \(statistics.refreshes) refreshes, \(statistics.failures) failures, surface \(key), host ms: execute \(spent.execute / 1_000_000) upload \(spent.upload / 1_000_000) copy \(spent.fetch / 1_000_000) of \((now &- spent.since) / 1_000_000)")
        }
        return false
    }
}
