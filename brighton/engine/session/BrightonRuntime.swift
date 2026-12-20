import Foundation

@_cdecl("brighton_ios_prepare")
public func brighton_ios_prepare(_ directory: UnsafePointer<CChar>?, _ length: Int,
    _ error: UnsafeMutablePointer<CChar>?, _ capacity: Int) -> Int32 {
    prepareIOS(directory, length, error, capacity, options: nil)
}

@_cdecl("brighton_ios_prepare_with_options")
public func brighton_ios_prepare_with_options(_ directory: UnsafePointer<CChar>?, _ length: Int,
    _ bytes: UInt64, _ flags: UInt32, _ timeZone: UnsafePointer<CChar>?, _ timeZoneLength: Int, _ utcOffset: Int32,
    _ error: UnsafeMutablePointer<CChar>?, _ capacity: Int) -> Int32 {
    brighton_ios_prepare_for_device(directory, length, 0, bytes, flags, timeZone, timeZoneLength, utcOffset, error, capacity)
}

@_cdecl("brighton_ios_prepare_for_device")
public func brighton_ios_prepare_for_device(_ directory: UnsafePointer<CChar>?, _ length: Int, _ deviceIndex: Int32,
    _ bytes: UInt64, _ flags: UInt32, _ timeZone: UnsafePointer<CChar>?, _ timeZoneLength: Int, _ utcOffset: Int32,
    _ error: UnsafeMutablePointer<CChar>?, _ capacity: Int) -> Int32 {
    guard BrightonRuntime.message("", to: error, capacity: capacity) == 0 else { return -1 }
    do {
        guard deviceIndex >= 0, Int(deviceIndex) < BrightonDevice.all.count else {
            throw HFSPlusError.unsupported("unknown ios device")
        }
        guard timeZoneLength >= 0, timeZoneLength <= 64, timeZoneLength == 0 || timeZone != nil else {
            throw HFSPlusError.unsupported("disk options, time zone name length")
        }
        let zone = timeZoneLength == 0 ? "" : String(decoding: UnsafeRawBufferPointer(start: timeZone, count: timeZoneLength), as: UTF8.self)
        return prepareIOS(directory, length, error, capacity, options: try BrightonDiskOptions(bytes: bytes, flags: flags, timeZone: zone, utcOffset: zone.isEmpty ? nil : Int(utcOffset)), device: BrightonDevice.all[Int(deviceIndex)])
    }
    catch let failure { _ = BrightonRuntime.message("\(failure)", to: error, capacity: capacity); return -1 }
}

private func prepareIOS(_ directory: UnsafePointer<CChar>?, _ length: Int,
    _ error: UnsafeMutablePointer<CChar>?, _ capacity: Int, options: BrightonDiskOptions?, device: BrightonDevice = .iPodTouch4) -> Int32 {
    guard let error, capacity > 1, capacity <= 4096 else { return -1 }
    error.pointee = 0
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard BrightonRuntime.session == nil else {
        _ = BrightonRuntime.message("stop the ios before preparing firmware", to: error, capacity: capacity)
        return -5
    }
    do {
        let root = try BrightonRuntime.path(directory, length: length)
        try BrightonIOSPreparation.prepare(components: root.appendingPathComponent("components"),
            resources: root.appendingPathComponent("resources"), output: root.appendingPathComponent("output"),
            cydia: root.appendingPathComponent("cydia"), options: options, device: device)
        return 0
    } catch let failure {
        _ = BrightonRuntime.message("\(failure)", to: error, capacity: capacity)
        return -3
    }
}

@_cdecl("brighton_disk_apps")
public func brighton_disk_apps(_ disk: UnsafePointer<CChar>?, _ diskLength: Int,
    _ report: UnsafePointer<CChar>?, _ reportLength: Int,
    _ error: UnsafeMutablePointer<CChar>?, _ errorCapacity: Int) -> Int32 {
    guard BrightonRuntime.message("", to: error, capacity: errorCapacity) == 0 else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard BrightonRuntime.session == nil else {
        _ = BrightonRuntime.message("stop the ios before editing its disk", to: error, capacity: errorCapacity)
        return -5
    }
    do {
        let directory = try BrightonRuntime.path(report, length: reportLength)
        let json = try BrightonDiskCommands.apps(disk: try BrightonRuntime.path(disk, length: diskLength), icons: directory)
        try Data(json.utf8).write(to: directory.appendingPathComponent("apps.json"), options: .atomic)
        return 0
    } catch let failure {
        _ = BrightonRuntime.message("\(failure)", to: error, capacity: errorCapacity)
        return -3
    }
}

@_cdecl("brighton_disk_apply")
public func brighton_disk_apply(_ disk: UnsafePointer<CChar>?, _ diskLength: Int,
    _ job: UnsafePointer<CChar>?, _ jobLength: Int,
    _ error: UnsafeMutablePointer<CChar>?, _ errorCapacity: Int) -> Int32 {
    guard BrightonRuntime.message("", to: error, capacity: errorCapacity) == 0 else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard BrightonRuntime.session == nil else {
        _ = BrightonRuntime.message("stop the ios before editing its disk", to: error, capacity: errorCapacity)
        return -5
    }
    do {
        guard let job, jobLength > 0, jobLength <= brightonDiskJobLimit else { throw CocoaError(.fileReadInvalidFileName) }
        try BrightonDiskCommands.apply(disk: try BrightonRuntime.path(disk, length: diskLength), job: Data(bytes: job, count: jobLength))
        return 0
    } catch let failure {
        _ = BrightonRuntime.message("\(failure)", to: error, capacity: errorCapacity)
        return -3
    }
}

@_cdecl("brighton_ios_resize")
public func brighton_ios_resize(_ directory: UnsafePointer<CChar>?, _ length: Int,
    _ bytes: UInt64, _ error: UnsafeMutablePointer<CChar>?, _ capacity: Int) -> Int32 {
    guard BrightonRuntime.message("", to: error, capacity: capacity) == 0 else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard BrightonRuntime.session == nil else {
        _ = BrightonRuntime.message("stop the ios before resizing its disk", to: error, capacity: capacity); return -5
    }
    do {
        let root = try BrightonRuntime.path(directory, length: length)
        guard BrightonBlockDisk.supports(try BrightonRuntime.read(root.appendingPathComponent("kernel.macho"), limit: 64 << 20)) else {
            throw HFSPlusError.unsupported("disk resizing requires the 10B500, 9B206 or 7C145 kernel")
        }
        try BrightonDiskResize.resize(root.appendingPathComponent("disk.hfs"), bytes: bytes)
        return 0
    } catch let failure {
        _ = BrightonRuntime.message("\(failure)", to: error, capacity: capacity); return -3
    }
}

// one session owns JITMemory.shared, a second would overwrite its translated code
private enum BrightonRuntime {
    static let lock = NSLock()
    static var session: EmulationSession?
    static var glBackend: BrightonGLBackend?
    static var token: UInt64 = 0
    static var generation: UInt64 = 0
    static var started = false
    static var sealed = false
    /// a power press on a lit panel blanks the host view at once, the ios needs seconds to reach its
    /// backlight off and its lock screen animation would play out on screen first. any dark panel ends it,
    /// and so does the deadline when the ios never sleeps
    static var blankDeadline: UInt64 = 0
    static let blankNanoseconds: UInt64 = 2_500_000_000
    static var messages: [UInt8] = []
    static var messageOffset = 0
    static var launches: [UInt8] = []
    static var launchOffset = 0
    static var touchDiagnostics = ""
    /// BRIGHTON_FORWARD_LAN in core/session/brighton_session.h
    static let forwardLAN: UInt32 = 1

    static func isAbsolute(_ path: String) -> Bool {
        if path.hasPrefix("/") { return true }
        #if os(Windows)
        let u = Array(path.utf8)
        if u.count >= 3, (u[0] | 0x20) >= 0x61, (u[0] | 0x20) <= 0x7a, u[1] == 0x3a, u[2] == 0x5c || u[2] == 0x2f { return true }
        if path.hasPrefix("\\\\") { return true }
        #endif
        return false
    }

    static func path(_ bytes: UnsafePointer<CChar>?, length: Int) throws -> URL {
        guard let bytes, length > 0, length <= 4096 else { throw CocoaError(.fileReadInvalidFileName) }
        let raw = UnsafeBufferPointer(start: UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self), count: length)
        guard !raw.contains(0), let path = String(bytes: raw, encoding: .utf8), BrightonRuntime.isAbsolute(path) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return URL(fileURLWithPath: path)
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { file.closeFile() }
        var data = Data()
        while data.count <= limit {
            guard let chunk = try file.read(upToCount: min(65536, limit + 1 - data.count)), !chunk.isEmpty else { break }
            data.append(chunk)
        }
        guard !data.isEmpty, data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        return data
    }

    static func message(_ value: String, to buffer: UnsafeMutablePointer<CChar>?, capacity: Int) -> Int32 {
        guard let buffer, capacity > 0, capacity <= 4096 else { return -1 }
        let bytes = Array(value.utf8)
        let count = min(bytes.count, capacity - 1)
        for index in 0..<count { buffer[index] = CChar(bitPattern: bytes[index]) }
        buffer[count] = 0
        return bytes.count < capacity ? 0 : -4
    }

    static func state(_ value: EmulationSession.State) -> Int32 {
        switch value {
        case .running: return 0
        case .stopped: return 1
        case .shutDown: return 2
        case .restarting: return 3
        case .panicked: return 4
        case .halted: return 5
        }
    }
}

@_cdecl("brighton_session_create")
public func brighton_session_create(_ kernel: UnsafePointer<CChar>?, _ kernelLength: Int,
    _ tree: UnsafePointer<CChar>?, _ treeLength: Int, _ disk: UnsafePointer<CChar>?, _ diskLength: Int,
    _ persistent: Int32, _ error: UnsafeMutablePointer<CChar>?, _ errorCapacity: Int) -> UInt64 {
    brightonCreateSession(kernel, kernelLength, tree, treeLength, disk, diskLength,
        persistent, nil, error, errorCapacity)
}

@_cdecl("brighton_session_create_with_memory")
public func brighton_session_create_with_memory(_ kernel: UnsafePointer<CChar>?, _ kernelLength: Int,
    _ tree: UnsafePointer<CChar>?, _ treeLength: Int, _ disk: UnsafePointer<CChar>?, _ diskLength: Int,
    _ persistent: Int32, _ memoryMiB: UInt32, _ error: UnsafeMutablePointer<CChar>?, _ errorCapacity: Int) -> UInt64 {
    brightonCreateSession(kernel, kernelLength, tree, treeLength, disk, diskLength,
        persistent, memoryMiB, error, errorCapacity)
}

private func brightonCreateSession(_ kernel: UnsafePointer<CChar>?, _ kernelLength: Int,
    _ tree: UnsafePointer<CChar>?, _ treeLength: Int, _ disk: UnsafePointer<CChar>?, _ diskLength: Int,
    _ persistent: Int32, _ memoryMiB: UInt32?, _ error: UnsafeMutablePointer<CChar>?, _ errorCapacity: Int) -> UInt64 {
    guard BrightonRuntime.message("", to: error, capacity: errorCapacity) == 0 else { return 0 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard BrightonRuntime.session == nil else {
        _ = BrightonRuntime.message("a ios session already owns the dbt cache", to: error, capacity: errorCapacity)
        return 0
    }
    do {
        let ramBytes = memoryMiB.map { Int($0) << 20 }
        if let ramBytes { try IOSMemoryLayout.validateRAMSize(ramBytes) }
        guard persistent == 0 || persistent == 1, BrightonRuntime.generation < UInt64.max else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let kernelURL = try BrightonRuntime.path(kernel, length: kernelLength)
        let treeURL = try BrightonRuntime.path(tree, length: treeLength)
        let diskURL = try BrightonRuntime.path(disk, length: diskLength)
        let treeData = try BrightonRuntime.read(treeURL, limit: 4 << 20)
        let kernelData = try BrightonRuntime.read(kernelURL, limit: 64 << 20)
        let helper = try ProcessInfo.processInfo.environment["BRIGHTON_DESKTOP_NETD"].map {
            try BrightonRuntime.read(URL(fileURLWithPath: $0), limit: 1 << 20)
        }
        let device = BrightonDevice.identify(deviceTree: treeData)
        if helper != nil {
            guard persistent == 1, device == .iPodTouch4, BrightonDesktopLink.supports(kernel: kernelData) else {
                throw HFSPlusError.unsupported("the desktop link needs the persistent 10B500 iPod touch 4 guest")
            }
        }
        if persistent == 1, let device {
            if device.hasNORFlash, !FileManager.default.fileExists(atPath: diskURL.appendingPathExtension("nor").path) {
                do {
                    let disk = try BrightonDiskEditor(disk: diskURL)
                    guard !disk.exists("/private/var/keybags/systembag.kb") else {
                        _ = BrightonRuntime.message("iOS 5 keybag needs the matching disk.hfs.nor backup", to: error, capacity: errorCapacity)
                        return 0
                    }
                } catch BrightonDiskEditor.Failure.notHFSPlus {
                    // raw disk fixtures have no keybag
                }
            }
            _ = try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: diskURL, device: device)
            if device == .iPodTouch4 {
                do {
                    let editor = try BrightonDiskEditor(disk: diskURL)
                    try editor.configureDesktopLink(helper: helper)
                    _ = try editor.commit()
                } catch BrightonDiskEditor.Failure.notHFSPlus where helper == nil {
                    // raw block images have no launch daemon to restore
                }
            }
        }
        let session = try EmulationSession(kernel: kernelData,
            deviceTree: treeData, rootFilesystem: diskURL, persistent: persistent == 1,
            network: true, desktopLink: helper != nil, ramBytes: ramBytes, glBackend: BrightonRuntime.glBackend)
        BrightonRuntime.generation += 1
        BrightonRuntime.token = BrightonRuntime.generation
        BrightonRuntime.session = session
        BrightonRuntime.messages = []
        BrightonRuntime.messageOffset = 0
        BrightonRuntime.launches = []
        BrightonRuntime.launchOffset = 0
        BrightonRuntime.touchDiagnostics = ""
        BrightonRuntime.started = false
        BrightonRuntime.sealed = false
        return BrightonRuntime.token
    } catch let failure {
        _ = BrightonRuntime.message(failure.localizedDescription, to: error, capacity: errorCapacity)
        return 0
    }
}

@_cdecl("brighton_set_gl_backend")
public func brighton_set_gl_backend(_ create: BrightonGLCreateFunction?, _ destroy: BrightonGLContextFunction?,
    _ error: BrightonGLErrorFunction?, _ arity: BrightonGLContextFunction?, _ string: BrightonGLStringFunction?,
    _ execute: BrightonGLExecuteFunction?, _ imageBind: BrightonGLImageBindFunction?,
    _ imageUpload: BrightonGLImageUploadFunction?, _ imagePresent: BrightonGLImagePresentFunction?,
    _ drawable: BrightonGLDrawableFunction?, _ imageRead: BrightonGLImageReadFunction?) -> Int32 {
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard BrightonRuntime.session == nil else { return -5 }
    if create == nil, destroy == nil, error == nil, arity == nil, string == nil, execute == nil,
       imageBind == nil, imageUpload == nil, imagePresent == nil, drawable == nil, imageRead == nil {
        BrightonRuntime.glBackend = nil
        return 0
    }
    guard let create, let destroy, let error, let arity, let string, let execute, let imageBind, let imageUpload, let imagePresent, let drawable,
          let imageRead else { return -1 }
    BrightonRuntime.glBackend = BrightonGLBackend(create: create, destroy: destroy, error: error, arity: arity, string: string,
        execute: execute, imageBind: imageBind, imageUpload: imageUpload, imagePresent: imagePresent, drawable: drawable, imageRead: imageRead)
    return 0
}

/// the developer option "collect data", install before creation. the engine then times translation and in place
/// interpretation (a few percent of its speed), reports the processes the ios starts and keeps
/// `brighton_session_statistics` current
@_cdecl("brighton_set_diagnostics")
public func brighton_set_diagnostics(_ enabled: Int32) -> Int32 {
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard BrightonRuntime.session == nil else { return -5 }
    EmulationSession.collectingData = enabled != 0
    DBTEngine.measureTranslation = enabled != 0
    DBTEngine.timeInterpreted = enabled != 0
    return 0
}

@_cdecl("brighton_session_start")
public func brighton_session_start(_ token: UInt64) -> Int32 {
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    guard !BrightonRuntime.started, !BrightonRuntime.sealed else { return -5 }
    session.start()
    BrightonRuntime.started = true
    return 0
}

@_cdecl("brighton_session_forward")
public func brighton_session_forward(_ token: UInt64, _ flags: UInt32, _ hostPort: UInt16, _ iosPort: UInt16,
    _ boundPort: UnsafeMutablePointer<UInt16>?, _ error: UnsafeMutablePointer<CChar>?, _ capacity: Int) -> Int32 {
    boundPort?.pointee = 0
    guard BrightonRuntime.message("", to: error, capacity: capacity) == 0, let boundPort,
          flags & ~BrightonRuntime.forwardLAN == 0, iosPort != 0 else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    guard !BrightonRuntime.sealed else { return -5 }
    do {
        boundPort.pointee = try session.openForward(hostPort: hostPort, iosPort: iosPort,
                                                    lan: flags & BrightonRuntime.forwardLAN != 0)
        return 0
    } catch let failure {
        _ = BrightonRuntime.message("\(failure)", to: error, capacity: capacity)
        return -6
    }
}

@_cdecl("brighton_session_orientation")
public func brighton_session_orientation(_ token: UInt64, _ turns: Int32) -> Int32 {
    guard turns >= 0, turns <= 3 else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    session.setOrientation(turns: Int(turns))
    return 0
}

@_cdecl("brighton_session_acceleration")
public func brighton_session_acceleration(_ token: UInt64, _ x: Int32, _ y: Int32, _ z: Int32) -> Int32 {
    let limit: Int32 = 8000
    guard abs(x) <= limit, abs(y) <= limit, abs(z) <= limit else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    session.setAcceleration(x: Double(x) / 1000, y: Double(y) / 1000, z: Double(z) / 1000)
    return 0
}

@_cdecl("brighton_session_set_frame_rate")
public func brighton_session_set_frame_rate(_ token: UInt64, _ rate: Int32) -> Int32 {
    guard rate == 15 || rate == 30 || rate == 60 else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    session.setFrameRate(Int(rate))
    return 0
}

@_cdecl("brighton_session_stop")
public func brighton_session_stop(_ token: UInt64) -> Int32 {
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    BrightonRuntime.sealed = true
    return session.stop().storageFlushed ? 0 : -3
}

@_cdecl("brighton_session_destroy")
public func brighton_session_destroy(_ token: UInt64) -> Int32 {
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    BrightonRuntime.sealed = true
    guard session.stop().storageFlushed else { return -3 }
    BrightonRuntime.session = nil
    BrightonRuntime.token = 0
    return 0
}

@_cdecl("brighton_session_snapshot")
public func brighton_session_snapshot(_ token: UInt64, _ state: UnsafeMutablePointer<Int32>?,
    _ retired: UnsafeMutablePointer<UInt64>?, _ virtualTime: UnsafeMutablePointer<UInt64>?,
    _ jit: UnsafeMutablePointer<Int32>?) -> Int32 {
    state?.pointee = 1
    retired?.pointee = 0
    virtualTime?.pointee = 0
    jit?.pointee = 0
    guard let state, let retired, let virtualTime, let jit else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    let snapshot = session.snapshot()
    state.pointee = BrightonRuntime.started || BrightonRuntime.sealed ? BrightonRuntime.state(snapshot.state) : 1
    retired.pointee = snapshot.retiredInstructions
    virtualTime.pointee = snapshot.virtualTime
    jit.pointee = snapshot.jitAvailable ? 1 : 0
    return 0
}

@_cdecl("brighton_session_frame")
public func brighton_session_frame(_ token: UInt64, _ pixels: UnsafeMutablePointer<UInt8>?, _ capacity: Int) -> Int32 {
    guard let pixels else { return -1 }
    guard capacity >= Int(BrightonDevice.all.map(\.framebufferSize).min() ?? 0) else { return -4 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    guard capacity >= Int(session.device.framebufferSize) else { return -4 }
    session.display.copyCurrentFrame(into: UnsafeMutableRawBufferPointer(start: pixels, count: Int(session.device.framebufferSize)))
    return 0
}

@_cdecl("brighton_session_display_size")
public func brighton_session_display_size(_ token: UInt64, _ width: UnsafeMutablePointer<Int32>?, _ height: UnsafeMutablePointer<Int32>?) -> Int32 {
    width?.pointee = 0
    height?.pointee = 0
    guard let width, let height else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    width.pointee = Int32(session.device.panelWidth)
    height.pointee = Int32(session.device.panelHeight)
    return 0
}

@_cdecl("brighton_session_boot_screen")
public func brighton_session_boot_screen(_ token: UInt64, _ showing: UnsafeMutablePointer<Int32>?) -> Int32 {
    guard let showing else { return -1 }
    showing.pointee = 0
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    showing.pointee = session.display.showsBootScreen ? 1 : 0
    return 0
}

@_cdecl("brighton_session_panel_lit")
public func brighton_session_panel_lit(_ token: UInt64, _ lit: UnsafeMutablePointer<Int32>?) -> Int32 {
    guard let lit else { return -1 }
    lit.pointee = 1
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    let panel = session.display.isLit
    if !panel { BrightonRuntime.blankDeadline = 0 }
    lit.pointee = panel && DispatchTime.now().uptimeNanoseconds >= BrightonRuntime.blankDeadline ? 1 : 0
    return 0
}

@_cdecl("brighton_session_input")
public func brighton_session_input(_ token: UInt64, _ kind: Int32, _ touchID: Int32,
    _ x: Double, _ y: Double, _ pressed: Int32) -> Int32 {
    guard pressed == 0 || pressed == 1 else { return -1 }
    let event: InputEvent
    var touched: TouchPoint?
    switch kind {
    case 0...2:
        guard touchID >= 0, touchID < 16, x.isFinite, y.isFinite, x >= 0, y >= 0 else { return -1 }
        let point = TouchPoint(x: x, y: y, touchID: Int(touchID))
        touched = point
        event = kind == 0 ? .touchBegan(point) : kind == 1 ? .touchMoved(point) : .touchEnded(point)
    case 3: event = .homeButton(pressed: pressed != 0)
    case 4: event = .powerButton(pressed: pressed != 0)
    case 5: event = .volumeUp(pressed: pressed != 0)
    case 6: event = .volumeDown(pressed: pressed != 0)
    default: return -1
    }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    if let touched, touched.x >= Double(session.device.panelWidth) || touched.y >= Double(session.device.panelHeight) { return -1 }
    guard BrightonRuntime.started, !BrightonRuntime.sealed, session.snapshot().state == .running else { return -5 }
    if case .powerButton(let down) = event, down {
        let now = DispatchTime.now().uptimeNanoseconds
        BrightonRuntime.blankDeadline = session.display.isLit && BrightonRuntime.blankDeadline <= now ? now + BrightonRuntime.blankNanoseconds : 0
    }
    session.send(event)
    return 0
}

@_cdecl("brighton_session_error")
public func brighton_session_error(_ token: UInt64, _ error: UnsafeMutablePointer<CChar>?, _ capacity: Int) -> Int32 {
    guard BrightonRuntime.message("", to: error, capacity: capacity) == 0 else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    let message: String
    if let failure = session.storageFlushFailureDescription { message = failure }
    else {
        switch session.snapshot().state {
        case .panicked(let reason), .halted(let reason): message = reason
        default: message = ""
        }
    }
    return BrightonRuntime.message(message, to: error, capacity: capacity)
}

@_cdecl("brighton_session_messages")
public func brighton_session_messages(_ token: UInt64, _ buffer: UnsafeMutablePointer<CChar>?, _ capacity: Int) -> Int32 {
    guard let buffer, capacity >= 2, capacity <= 4096 else { return -1 }
    buffer[0] = 0
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    if BrightonRuntime.messageOffset == BrightonRuntime.messages.count {
        var messages = session.newDiagnostics() + session.newKernelMessages()
        let touch = session.snapshot().touchDiagnostics
        if touch != BrightonRuntime.touchDiagnostics {
            messages += "\n[brighton] " + touch + "\n"
            BrightonRuntime.touchDiagnostics = touch
        }
        BrightonRuntime.messages = Array(messages.utf8)
        BrightonRuntime.messageOffset = 0
    }
    let count = min(capacity - 1, BrightonRuntime.messages.count - BrightonRuntime.messageOffset)
    for index in 0..<count { buffer[index] = CChar(bitPattern: BrightonRuntime.messages[BrightonRuntime.messageOffset + index]) }
    buffer[count] = 0
    BrightonRuntime.messageOffset += count
    return 0
}

/// the counters of the engine and its gl hooks as of the last publication, zeros and an empty list unless
/// brighton_set_diagnostics was on at creation. `values` gets at most `capacity` of them in the order of
/// brighton_session_statistic_names, `count` how many exist
@_cdecl("brighton_session_statistics")
public func brighton_session_statistics(_ token: UInt64, _ values: UnsafeMutablePointer<UInt64>?, _ capacity: Int,
    _ count: UnsafeMutablePointer<Int>?) -> Int32 {
    count?.pointee = 0
    guard let values, let count, capacity > 0, capacity <= 1024 else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    let current = session.statistics()
    for index in 0..<min(capacity, current.count) { values[index] = current[index].value }
    count.pointee = current.count
    return 0
}

/// one `name<TAB>1 for a level, 0 for a total` line per counter, in the order of brighton_session_statistics,
/// nul terminated; -4 when `capacity` is too small, the needed length is then in `length`
@_cdecl("brighton_session_statistic_names")
public func brighton_session_statistic_names(_ token: UInt64, _ buffer: UnsafeMutablePointer<CChar>?, _ capacity: Int,
    _ length: UnsafeMutablePointer<Int>?) -> Int32 {
    length?.pointee = 0
    guard let buffer, let length, capacity >= 1, capacity <= 65536 else { return -1 }
    buffer[0] = 0
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    let bytes = Array(session.statistics().map { "\($0.name)\t\($0.level ? 1 : 0)\n" }.joined().utf8)
    length.pointee = bytes.count
    guard bytes.count < capacity else { return -4 }
    for index in 0..<bytes.count { buffer[index] = CChar(bitPattern: bytes[index]) }
    buffer[bytes.count] = 0
    return 0
}

/// the engine's text tables, `## title` and its rows, nul terminated; -4 when `capacity` is too small, the needed length
/// is then in `length`
@_cdecl("brighton_session_tables")
public func brighton_session_tables(_ token: UInt64, _ buffer: UnsafeMutablePointer<CChar>?, _ capacity: Int,
    _ length: UnsafeMutablePointer<Int>?) -> Int32 {
    length?.pointee = 0
    guard let buffer, let length, capacity >= 1, capacity <= 65536 else { return -1 }
    buffer[0] = 0
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    let bytes = Array(session.tables().utf8)
    length.pointee = bytes.count
    guard bytes.count < capacity else { return -4 }
    for index in 0..<bytes.count { buffer[index] = CChar(bitPattern: bytes[index]) }
    buffer[bytes.count] = 0
    return 0
}

/// process launches in bounded nul-terminated chunks, like brighton_session_messages: lines of
/// `ios seconds<TAB>exec or spawn<TAB>path`, empty means no new data
@_cdecl("brighton_session_launches")
public func brighton_session_launches(_ token: UInt64, _ buffer: UnsafeMutablePointer<CChar>?, _ capacity: Int) -> Int32 {
    guard let buffer, capacity >= 2, capacity <= 4096 else { return -1 }
    buffer[0] = 0
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    if BrightonRuntime.launchOffset == BrightonRuntime.launches.count {
        BrightonRuntime.launches = Array(session.newLaunches().utf8)
        BrightonRuntime.launchOffset = 0
    }
    let count = min(capacity - 1, BrightonRuntime.launches.count - BrightonRuntime.launchOffset)
    for index in 0..<count { buffer[index] = CChar(bitPattern: BrightonRuntime.launches[BrightonRuntime.launchOffset + index]) }
    buffer[count] = 0
    BrightonRuntime.launchOffset += count
    return 0
}

@_cdecl("brighton_session_vibration")
public func brighton_session_vibration(_ token: UInt64, _ durations: UnsafeMutablePointer<UInt32>?,
    _ amplitudes: UnsafeMutablePointer<UInt32>?, _ capacity: Int, _ count: UnsafeMutablePointer<Int32>?) -> Int32 {
    count?.pointee = -1
    guard let durations, let amplitudes, let count, capacity == 32 else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    guard let request = session.nextVibration() else { return 0 }
    for index in request.durations.indices {
        durations[index] = request.durations[index]
        amplitudes[index] = request.amplitudes[index]
    }
    count.pointee = Int32(request.durations.count)
    return 0
}

@_cdecl("brighton_session_audio")
public func brighton_session_audio(_ token: UInt64, _ samples: UnsafeMutablePointer<Float>?, _ capacity: Int,
    _ rate: UnsafeMutablePointer<UInt32>?, _ count: UnsafeMutablePointer<Int32>?, _ dropped: UnsafeMutablePointer<UInt64>?) -> Int32 {
    rate?.pointee = 0
    count?.pointee = 0
    dropped?.pointee = 0
    guard let samples, let rate, let count, let dropped, (2...8192).contains(capacity), capacity % 2 == 0 else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    let result = session.audio.read(into: UnsafeMutableBufferPointer(start: samples, count: capacity))
    rate.pointee = result.rate
    count.pointee = Int32(result.count)
    dropped.pointee = result.dropped
    return 0
}

@_cdecl("brighton_session_wait_audio")
public func brighton_session_wait_audio(_ token: UInt64, _ milliseconds: Int32) -> Int32 {
    guard (0...250).contains(milliseconds) else { return -1 }
    BrightonRuntime.lock.lock()
    guard token == BrightonRuntime.token, let audio = BrightonRuntime.session?.audio else {
        BrightonRuntime.lock.unlock()
        return -2
    }
    BrightonRuntime.lock.unlock()
    // audio producers must not wait for the session control lock
    return audio.wait(milliseconds: Int(milliseconds)) ? 1 : 0
}

@_cdecl("brighton_session_wifi_request")
public func brighton_session_wifi_request(_ token: UInt64, _ bytes: UnsafeMutablePointer<UInt8>?, _ capacity: Int) -> Int32 {
    guard let bytes, capacity == BrightonWiFiBridge.size else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    guard let request = session.wifi.next() else { return 0 }
    request.withUnsafeBufferPointer { bytes.update(from: $0.baseAddress!, count: request.count) }
    return Int32(request.count)
}

@_cdecl("brighton_session_wifi_reply")
public func brighton_session_wifi_reply(_ token: UInt64, _ bytes: UnsafePointer<UInt8>?, _ length: Int) -> Int32 {
    guard let bytes, length == BrightonWiFiBridge.size else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard token == BrightonRuntime.token, let session = BrightonRuntime.session else { return -2 }
    return session.wifi.reply(Array(UnsafeBufferPointer(start: bytes, count: length))) ? 0 : -1
}

@_cdecl("brighton_ios_cydia_install")
public func brighton_ios_cydia_install(_ disk: UnsafePointer<CChar>?, _ diskLength: Int, _ stage: UnsafePointer<CChar>?, _ stageLength: Int,
    _ error: UnsafeMutablePointer<CChar>?, _ capacity: Int) -> Int32 {
    guard BrightonRuntime.message("", to: error, capacity: capacity) == 0 else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard BrightonRuntime.session == nil else { return -3 }
    do {
        let editor = try BrightonDiskEditor(disk: BrightonRuntime.path(disk, length: diskLength))
        _ = try editor.installCydia(stage: BrightonRuntime.path(stage, length: stageLength))
        _ = try editor.commit()
        return 0
    } catch let failure {
        _ = BrightonRuntime.message(String(describing: failure), to: error, capacity: capacity)
        return -4
    }
}

@_cdecl("brighton_ios_wifi_install")
public func brighton_ios_wifi_install(_ disk: UnsafePointer<CChar>?, _ diskLength: Int,
    _ daemon: UnsafePointer<UInt8>?, _ daemonLength: Int, _ driver: UnsafePointer<UInt8>?, _ driverLength: Int,
    _ error: UnsafeMutablePointer<CChar>?, _ capacity: Int) -> Int32 {
    guard BrightonRuntime.message("", to: error, capacity: capacity) == 0, let daemon, let driver,
          (128...1048576).contains(daemonLength), (128...1048576).contains(driverLength) else { return -1 }
    BrightonRuntime.lock.lock()
    defer { BrightonRuntime.lock.unlock() }
    guard BrightonRuntime.session == nil else { return -3 }
    do {
        let editor = try BrightonDiskEditor(disk: BrightonRuntime.path(disk, length: diskLength))
        _ = try editor.installIOS5Network(networkDaemon: Array(UnsafeBufferPointer(start: daemon, count: daemonLength)),
                                         wifiDriver: Array(UnsafeBufferPointer(start: driver, count: driverLength)))
        // the same pre-boot edit of an existing ipad disk, committed once
        _ = try editor.skipIOS5Activation()
        _ = try editor.commit()
        return 0
    } catch let failure {
        _ = BrightonRuntime.message(String(describing: failure), to: error, capacity: capacity)
        return -4
    }
}
