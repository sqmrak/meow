import Foundation
#if canImport(Android)
import Android
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import BrightonJIT

/// one powered-on run of the emulated iPod touch: its own RAM, CPU and
/// A4 hardware, set up the way iBoot leaves them, with the kernel loaded
/// and the root filesystem mapped in as a RAM disk, then run on a
/// dedicated thread until it's powered off, panics, or halts
///
/// Everything ios-facing happens on that thread. Other threads only
/// queue input (`send`) and read `snapshot()`; the display is read from
/// ios memory as the hardware would scan it out, which tolerates
/// racing the CPU's writes
final class EmulationSession {
    enum State: Equatable {
        case running
        case stopped
        /// iOS shut itself down
        case shutDown
        /// iOS asked to restart
        case restarting
        case panicked(String)
        case halted(String)
    }

    enum SessionError: Error {
        case invalidDiskSize(Int)
        case unknownDevice
        case invalidNORSize(Int)
    }

    struct Snapshot {
        let state: State
        let retiredInstructions: UInt64
        let virtualTime: UInt64
        let touchDiagnostics: String
        let jitAvailable: Bool
    }

    struct StopResult {
        let state: State
        /// False means the mapped ios disk could not be durably committed;
        /// keep the session alive so the caller can retry instead of unmapping it
        let storageFlushed: Bool
    }

    private static let haltFlag: UInt32 = 1 << 3

    let cpu: ARMv7CPU
    let device: BrightonDevice
    let entries: KernelEntries
    let platform: S5L8930XPlatform
    let display: DisplayScanout
    let audio = BrightonAudioBuffer()
    let wifi: BrightonWiFiBridge
    private let bus: SegmentedMemoryBus
    /// the physical address space, for diagnostics
    var memoryBus: MemoryBus { bus }
    private let ram: FlatPhysicalMemory
    private let glBackend: BrightonGLBackend?
    /// the persistent user volume, if this run shares it with the host file
    private let persistentRootFilesystem: Bool
    /// where a persistent run keeps the boot flash image, next to the root disk
    private let norFlashURL: URL
    private let blockDisk: BrightonBlockDisk?
    private let cpuPower: S5L8922XCPUPower?
    /// the root disk of a kernel without block disk support, mapped from its file above the peripherals
    private var externalDisk: FlatPhysicalMemory?
    private var externalDiskSize = 0
    /// Where the RAM disk sits in ios RAM (offsets from its base)
    private var ramDiskRange: Range<Int> = 0..<0
    private var messageBufferOffset: Int?
    private var messagesRead = 0
    private var messageSearchOffset = 0
    private var diagnosticMessages: [String] = []
    /// the developer option "collect data": the engine times what it normally only counts, the launches of ios
    /// processes are reported and `statisticValues` is kept current. set before a session is created
    static var collectingData = false
    private var launchLines: [String] = []
    private var launchesDropped = 0
    private static let launchLimit = 4096
    private var statisticValues: [Statistic] = []
    /// text tables of the engine, `## title` and then one line per row, read like the counters. kept while data is collected
    private var tableText = ""
    private var lastTable: UInt64 = 0
    /// the gl hooks once the ios has mapped its shared cache, nil before that and without a gl backend
    private var iosGL: BrightonIOSGL?
    private var pendingVibrations: [BrightonVibration] = []

    private func vibrate(_ request: BrightonVibration) {
        lock.lock()
        let full = pendingVibrations.count >= 16
        if request == .cancel { pendingVibrations.removeAll() }
        if !full || request == .cancel { pendingVibrations.append(request) }
        lock.unlock()
        if full && request != .cancel { recordDiagnostic("ios vibration queue full, request dropped") }
    }

    func nextVibration() -> BrightonVibration? {
        lock.lock()
        defer { lock.unlock() }
        return pendingVibrations.isEmpty ? nil : pendingVibrations.removeFirst()
    }

    private let lock = NSLock()
    private var pendingInput: [(event: InputEvent, sent: Date)] = []
    /// Buttons down: when the press was sent, and the ios time it
    /// landed at (emulation thread only)
    private var buttonsDown: [Button: (sent: Date, landed: UInt64)] = [:]
    /// Buttons released on the host whose release the ios hasn't seen
    /// yet, and the ios time it lands at (emulation thread only)
    private var releasesDue: [Button: UInt64] = [:]
    private var stopRequested = false
    private var requestedFrameRate = 60

    func setFrameRate(_ rate: Int) {
        lock.lock()
        requestedFrameRate = rate
        lock.unlock()
        inputArrived.signal()
    }
    private var state: State = .running
    private var runLoopHasStarted = false
    private var runLoopHasFinished = false
    private var stateBeforeStorageFlushFailure: State?
    private var storageFlushError: String?
    private let runLoopFinished = DispatchGroup()
    private var retired: UInt64 = 0
    private var virtualTime: UInt64 = 0
    private var touchDiagnostics = ""
    private var thread: Thread?
    /// set in init and cleared by the run loop once the ios ends, under `lock`
    private var network: BrightonNetworkLink?
    private var iosReset = false
    /// Called on the emulation thread once the run ends, for any reason
    var onFinish: ((State) -> Void)?

    /// `persistent`: the ios writes to its root filesystem go to the
    /// image file, and last; otherwise every boot starts from the image.
    /// `network`: the debug uart is connected to the host network (see
    /// BrightonNetworkLink); without it the line is unconnected
    init(kernel: Data, deviceTree: Data, rootFilesystem: URL, persistent: Bool = false, network: Bool = false, desktopLink: Bool = false,
         ramBytes: Int? = nil, bootArguments: String? = nil,
         glBackend: BrightonGLBackend? = nil, networkControl: BrightonWiFiBridge? = nil) throws {
        self.wifi = networkControl ?? BrightonWiFiBridge(hostLink: true)
        self.glBackend = glBackend
        guard !DeviceTreeMemoryMap.nodes(in: deviceTree).isEmpty else { throw KernelBootstrap.PreparationError.invalidDeviceTree }
        guard let device = BrightonDevice.identify(deviceTree: deviceTree) else { throw SessionError.unknownDevice }
        self.device = device
        let ramBytes = ramBytes ?? device.preferredRAMBytes
        entries = KernelEntries(kernel: kernel)
        try IOSMemoryLayout.validateRAMSize(ramBytes, kernelVirtualBase: device.kernelVirtualBase)
        ram = try FlatPhysicalMemory(reserving: ramBytes, baseAddress: IOSMemoryLayout.ramPhysicalBase)
        persistentRootFilesystem = persistent
        norFlashURL = rootFilesystem.appendingPathExtension("nor")
        // a small on-chip SRAM at low physical addresses, separate from
        // DRAM: the kernel's pmap has put early page tables there
        let lowSRAM = FlatPhysicalMemory(length: IOSMemoryLayout.lowSRAMSize, baseAddress: IOSMemoryLayout.lowSRAMBase)
        bus = SegmentedMemoryBus(regions: [ram, lowSRAM])
        // not the old block JIT (its short kernel-only blocks cost more to
        // look up than they saved); DBTEngine, attached below, is what
        // translates ios code now
        cpu = ARMv7CPU(memory: bus)
        cpu.linearMap = (device.kernelVirtualBase, IOSMemoryLayout.ramPhysicalBase, UInt32(ramBytes))
        IOSAccommodations.install(on: cpu)
        // Devices with real behavior go on the bus before the plain
        // storage KernelBootstrap adds for the other peripheral windows.
        // the flash holds the effaceable lockers that wrap the system keybag on the disk, so a keybag that
        // survives a run needs the flash that made its keys
        var norContents: [UInt8]?
        if persistent && device.hasNORFlash {
            do {
                let input = try FileHandle(forReadingFrom: norFlashURL)
                defer { input.closeFile() }
                let size = try input.seekToEnd()
                guard size == UInt64(SST25VF080BFlash.size) else { throw SessionError.invalidNORSize(Int(clamping: size)) }
                try input.seek(toOffset: 0)
                var data = Data()
                while data.count < SST25VF080BFlash.size {
                    guard let chunk = try input.read(upToCount: SST25VF080BFlash.size - data.count), !chunk.isEmpty else {
                        throw SessionError.invalidNORSize(data.count)
                    }
                    data.append(chunk)
                }
                norContents = [UInt8](data)
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                // the first boot starts with erased flash; other read failures must preserve the keybag
            }
        }
        platform = S5L8930XPlatform(cpu: cpu, device: device, norContents: norContents)
        platform.i2s0.output = { [weak audio] in audio?.append($0, rate: $1) }
        for region in platform.regions { bus.addRegion(region) }


        let size = try brightonHostFileInfo(rootFilesystem).size
        guard size > 0, UInt64(size) <= BrightonBlockDisk.maximumBytes else { throw SessionError.invalidDiskSize(size) }
        if let profile = BrightonBlockDisk.profile(for: kernel) {
            blockDisk = try BrightonBlockDisk(url: rootFilesystem, persistent: persistent, profile: profile)
        } else {
            guard device.services.firmware != .ios3 else {
                throw HFSPlusError.unsupported("iPhone OS 3 kernel does not match the file-backed disk profile")
            }
            guard size <= IOSMemoryLayout.externalDiskLimit else { throw SessionError.invalidDiskSize(size) }
            blockDisk = nil
            #if os(Windows)
            let disk = try FlatPhysicalMemory(mappingDisk: rootFilesystem, baseAddress: IOSMemoryLayout.externalDiskBase, shared: persistent)
            #else
            let page = FlatPhysicalMemory.hostPageSize
            let disk = try FlatPhysicalMemory(reserving: (size + page - 1) / page * page, baseAddress: IOSMemoryLayout.externalDiskBase)
            try disk.mapFile(rootFilesystem, at: IOSMemoryLayout.externalDiskBase, shared: persistent)
            #endif
            bus.addRegion(disk)
            externalDisk = disk
            externalDiskSize = size
        }
        // a missing logo leaves the boot screen black; a broken one is reported
        var logoProblem: String?
        var bootLogo: BrightonBootLogo.Image?
        do {
            bootLogo = try BrightonBootLogo.load(rootFilesystem: rootFilesystem, key: ReferenceFirmwareKeys.keys(for: device).appleLogo)
        } catch {
            logoProblem = "boot logo unreadable: \(error)"
        }
        let prepared = try KernelBootstrap.prepare(kernel: kernel, deviceTree: deviceTree, on: bus,
                                                   ramDiskSize: BrightonBlockDisk.scratchBytes,
                                                   bootArguments: bootArguments, bootLogo: bootLogo, ramBytes: ramBytes, device: device)
        cpuPower = S5L8922XCPUPower(kernel: kernel, device: device, memory: bus)
        if device.soc == .s5l8922, cpuPower == nil {
            throw HFSPlusError.unsupported("iPhone OS 3 kernel does not match the CPU sleep profile")
        }
        display = DisplayScanout(memory: bus, dart: platform.dart2, bootFramebuffer: IOSFramebuffer(
            memory: ram,
            baseAddress: IOSMemoryLayout.framebufferAddress(ramBytes: ramBytes, device: device),
            pixelWidth: device.panelWidth,
            pixelHeight: device.panelHeight
        ), device: device, h2pDART: platform.h2pDART)
        if let address = prepared.ramDiskAddress {
            blockDisk?.setScratch(address)
            let start = Int(address - IOSMemoryLayout.ramPhysicalBase)
            ramDiskRange = start..<start + BrightonBlockDisk.scratchBytes
        }
        cpu.reset()
        cpu.loadInitialRegisters(prepared.initialRegisters)
        cpu.breakpoints = entries.breakpoints
        if let cpuPower { cpu.breakpoints.insert(cpuPower.sleepLoop) }
        if let blockDisk { cpu.breakpoints.formUnion(blockDisk.stops) }
        // translated code wherever this process may run generated code (on
        // iOS, once a debugger such as StikDebug has prepared memory for
        // it); the interpreter otherwise
        cpu.dbt = ProcessInfo.processInfo.environment["BRIGHTON_NO_JIT"] == nil ? DBTEngine(cpu: cpu) : nil
        if cpu.dbt == nil {
            #if arch(arm64)
            recordDiagnostic(JITMemory.shared == nil ? "no executable memory (errno \(JITMemory.unavailableErrno)), the interpreter runs the ios"
                                                      : "the translator found no ios ram range, the interpreter runs the ios")
            #else
            recordDiagnostic("no executable memory for the x86-64 translator, the interpreter runs the ios")
            #endif
        }
        KernelAcceleration.install(on: cpu)
        if desktopLink {
            BrightonDesktopLink.install(on: cpu, report: { [weak self] in self?.recordDiagnostic($0) })
        }
        if Self.collectingData {
            BrightonIOSLaunches.install(on: cpu, launches: entries.launches, report: { [weak self] in self?.recordLaunch(kind: $0, path: $1) })
        }
        platform.i2s0.report = { [weak self] in self?.recordDiagnostic($0) }
        platform.cdma.log = { [weak self] message in
            if message.contains("not modeled") || message.contains("failed") { self?.recordDiagnostic(message) }
        }
        BrightonIOSAudio.install(on: cpu, controller: platform.i2s0, device: device, report: { [weak self] in self?.recordDiagnostic($0) })
        BrightonCydiaLifecycle.install(on: cpu, report: { [weak self] in self?.recordDiagnostic($0) })
        if let glBackend, device.services.firmware == .ios3 {
            // the 7C145 kernel has no shared_region_map_and_slide_np to wait for, and it maps its cache at its link address
            iosGL = BrightonIOSGL.install(on: cpu, sharedCacheSlide: 0, device: device, iosCall: BrightonIOSCall(cpu: cpu), backend: glBackend,
                                          didPresent: { [weak display] in display?.iosFramePresented() },
                                          report: { [weak self] in self?.recordDiagnostic($0) })
        }
        // a reset by any other route (the kernel ends a halt with the
        // watchdog, and spins until it lands) ends the run too; the run
        // loop sees it at the end of the chunk
        platform.watchdog.onReset = { [unowned self] in iosReset = true }
        platform.gpio.tracePinWrite = { [weak self] pin, previous, value in
            if pin == MultitouchN1.resetPin {
                self?.recordDiagnostic(String(format: "touch reset gpio %d: %x -> %x", pin, previous, value))
            }
        }
        if let logoProblem { recordDiagnostic(logoProblem) }
        if network {
            // a ios without the network boots the same, so a failure is
            // reported and the line stays unconnected
            do {
                let link = try BrightonNetworkLink { [inputArrived] in inputArrived.signal() }
                self.network = link
                platform.networkUART.link = link
            } catch {
                recordDiagnostic("\(error)")
            }
        }
    }

    /// turns the ios accelerometer: `turns` quarter turns counterclockwise from upright
    func setOrientation(turns: Int) {
        platform.accelerometer.setOrientation(turns: turns)
    }

    /// the host's accelerometer, in g along the iPod's own axes, see `LIS331DLHAccelerometer.setAcceleration`
    func setAcceleration(x: Double, y: Double, z: Double) {
        platform.accelerometer.setAcceleration(x: x, y: y, z: z)
    }

    /// a host tcp port that reaches a ios port, until the ios ends
    func openForward(hostPort: UInt16, iosPort: UInt16, lan: Bool) throws -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        guard let network else {
            throw BrightonNetworkError.unavailable(status: -1, reason: "the ios has no network link")
        }
        return try network.openForward(hostPort: hostPort, iosPort: iosPort, lan: lan)
    }

    func start() {
        let thread = Thread { [weak self] in self?.runLoop() }
        thread.name = "Brighton emulation"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 16 << 20
        lock.lock()
        guard !runLoopHasStarted, !runLoopHasFinished else { lock.unlock(); return }
        self.thread = thread
        runLoopHasStarted = true
        runLoopFinished.enter()
        lock.unlock()
        thread.start()
    }

    /// Stops at the next CPU chunk boundary. Persistent storage is flushed
    /// by the run loop before this returns. If the flush fails, the session
    /// remains available so the caller can retry before unmapping the disk
    @discardableResult
    func stop() -> StopResult {
        lock.lock()
        if runLoopHasFinished {
            if let previousState = stateBeforeStorageFlushFailure {
                do {
                    try flushStorage()
                    storageFlushError = nil
                    stateBeforeStorageFlushFailure = nil
                    state = previousState
                } catch {
                    storageFlushError = "\(error)"
                    state = .halted("couldn't flush persistent ios storage: \(error)")
                }
            }
            let result = StopResult(state: state, storageFlushed: storageFlushError == nil)
            lock.unlock()
            return result
        }
        if runLoopHasStarted, thread == nil {
            // Another stop is performing the pre-start flush
            lock.unlock()
            runLoopFinished.wait()
            lock.lock()
            let result = StopResult(state: state, storageFlushed: storageFlushError == nil)
            lock.unlock()
            return result
        }
        guard runLoopHasStarted else {
            // Seal the session against a concurrent start, and let any other
            // stop caller wait until this synchronous flush is complete
            runLoopHasStarted = true
            runLoopFinished.enter()
            lock.unlock()
            var finalState = State.stopped
            if persistentRootFilesystem {
                do {
                    try flushStorage()
                } catch {
                    finalState = .halted("couldn't flush persistent ios storage: \(error)")
                }
            }
            lock.lock()
            if case .halted(let message) = finalState, message.hasPrefix("couldn't flush persistent ios storage:") {
                stateBeforeStorageFlushFailure = .stopped
                storageFlushError = message
            }
            state = finalState
            runLoopHasFinished = true
            let result = StopResult(state: finalState, storageFlushed: storageFlushError == nil)
            lock.unlock()
            runLoopFinished.leave()
            return result
        }
        stopRequested = true
        lock.unlock()
        inputArrived.signal()
        runLoopFinished.wait()
        lock.lock()
        let result = StopResult(state: state, storageFlushed: storageFlushError == nil)
        lock.unlock()
        return result
    }

    /// a natural ios shutdown with a failed final sync stays recoverable
    /// until Power Off retries the commit
    var hasStorageFlushFailure: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storageFlushError != nil
    }

    var storageFlushFailureDescription: String? {
        lock.lock()
        defer { lock.unlock() }
        return storageFlushError
    }

    func send(_ event: InputEvent) {
        lock.lock()
        pendingInput.append((event, Date()))
        lock.unlock()
        inputArrived.signal()
    }


    /// Wakes the emulation thread from an idle wait
    private let inputArrived = DispatchSemaphore(value: 0)
    /// the host moment ios time was last pinned to, and that time
    private var paceAnchor: (host: UInt64, virtual: UInt64)?

    /// the ios clock, in `virtualTime` units per host second
    private var virtualTimePerHostSecond: Double { 24_000_000 * Double(S5L8930XPlatform.instructionsPerTimebaseTick) }
    /// Lag behind real time forgiven rather than caught up
    private static let forgivenLag = 0.25

    /// How far virtual time may run: no faster than real time, so an idle
    /// ios clock, its timeouts, auto-lock, animations, keeps real
    /// time instead of racing ahead as WFI skips. A busy ios runs
    /// behind real time; that lag is forgiven rather than caught up in a
    /// burst.
    /// bring-up runs let ios time race ahead while the ios idles, instead of keeping to the host clock
    static var unpaced = false

    func paceLimit(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> UInt64 {
        if Self.unpaced { return .max }
        let virtual = cpu.virtualTime
        guard let anchor = paceAnchor else {
            paceAnchor = (now, virtual)
            return virtual
        }
        let allowed = anchor.virtual &+ UInt64(Double(now &- anchor.host) / 1e9 * virtualTimePerHostSecond)
        let lag = allowed > virtual ? Double(allowed &- virtual) / virtualTimePerHostSecond : 0
        if lag > Self.forgivenLag {
            workTiming.forgave(lagNanoseconds: UInt64(lag * 1e9))
            paceAnchor = (now, virtual)
            // the new anchor has no elapsed host time, a grace window here makes animations jump
            return virtual
        }
        return allowed
    }

    /// Sleeps until ios time may reach the next device event (or a bit,
    /// if there's none), or input arrives
    private func waitWhileIdle(until next: UInt64, limit: UInt64) {
        let seconds = next == .max ? 0.05 : min(Double(next &- min(next, limit)) / virtualTimePerHostSecond, 0.05)
        let started = DispatchTime.now().uptimeNanoseconds
        _ = inputArrived.wait(timeout: .now() + max(seconds, 0.001))
        workTiming.waited(DispatchTime.now().uptimeNanoseconds &- started, pacing: next != .max)
    }

    /// host time the emulation thread has spent waiting for ios time to
    /// catch up (the ios idle), for measuring how busy it is
    var idleNanoseconds: UInt64 { workTiming.idleNanoseconds }
    private(set) var workTiming = BrightonWorkTiming(now: 0)

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(state: state, retiredInstructions: retired, virtualTime: virtualTime, touchDiagnostics: touchDiagnostics, jitAvailable: cpu.dbt != nil)
    }


    enum Button { case home, power, volumeUp, volumeDown }

    private static func button(_ event: InputEvent) -> (button: Button, pressed: Bool)? {
        switch event {
        case .homeButton(let pressed): (.home, pressed)
        case .powerButton(let pressed): (.power, pressed)
        case .volumeUp(let pressed): (.volumeUp, pressed)
        case .volumeDown(let pressed): (.volumeDown, pressed)
        case .touchBegan, .touchMoved, .touchEnded: nil
        }
    }

    private static func release(_ button: Button) -> InputEvent {
        switch button {
        case .home: .homeButton(pressed: false)
        case .power: .powerButton(pressed: false)
        case .volumeUp: .volumeUp(pressed: false)
        case .volumeDown: .volumeDown(pressed: false)
        }
    }

    /// the longest hold a release waits for: a little over the two
    /// seconds iOS takes for "slide to power off". Not much more, while
    /// the ios is busy its clock runs behind real time, so a longer wait
    /// keeps iOS thinking the button is down (and ignoring the slider)
    /// for real seconds after it was let go
    private static let longestHold: TimeInterval = 3

    /// a click on a desktop button sends the press and the release together; held for no ios
    /// time at all, the pin is back up before iOS reads it and the press is lost
    private static let shortestHold: TimeInterval = 0.12

    /// Applies input, all at once except button releases. The ios
    /// clock runs several times slower than the host's while it's busy,
    /// and iOS tells a press from a hold by how long it lasts in its own
    /// time, so a button is released only once the ios has seen it
    /// held as long as it really was (up to `longestHold`). Otherwise a
    /// hold long enough to bring up "slide to power off" could land as a
    /// tap, which sleeps the device. Touches never wait
    private func apply(_ input: [(event: InputEvent, sent: Date)]) {
        for (event, sent) in input {
            guard let (button, pressed) = Self.button(event) else {
                platform.handle(event)
                continue
            }
            if pressed {
                if button == .home || button == .power, cpuPower?.sleeping == true {
                    cpuPower?.wake(cpu: cpu)
                    recordDiagnostic("S5L8922 CPU wake through the kernel reset vector")
                }
                if releasesDue.removeValue(forKey: button) != nil { platform.handle(Self.release(button)) }
                platform.handle(event)
                buttonsDown[button] = (sent, cpu.virtualTime)
            } else if let down = buttonsDown.removeValue(forKey: button) {
                let held = min(max(sent.timeIntervalSince(down.sent), Self.shortestHold), Self.longestHold)
                releasesDue[button] = down.landed &+ UInt64(held * virtualTimePerHostSecond)
            } else {
                platform.handle(event)
            }
        }
        for (button, due) in releasesDue where cpu.virtualTime >= due {
            releasesDue[button] = nil
            platform.handle(Self.release(button))
        }
    }


    /// this boot's dyld shared cache slide, once known
    private(set) var sharedCacheSlide: UInt32?

    private func runLoop() {
        var finalState = State.stopped
        var lastStatistics = DispatchTime.now().uptimeNanoseconds
        var lastPublished: UInt64 = 0
        workTiming = BrightonWorkTiming(now: lastStatistics)
        var diagnostic = [CChar](repeating: 0, count: 256)
        let workSession = diagnostic.withUnsafeMutableBufferPointer {
            brighton_thread_begin(1_000_000_000 / 60, $0.baseAddress, $0.count)
        }
        if diagnostic[0] != 0 { recordDiagnostic(String(cString: diagnostic)) }
        while true {
            let workStarted = DispatchTime.now().uptimeNanoseconds
            let waitedBefore = idleNanoseconds
            lock.lock()
            let stopping = stopRequested
            let input = pendingInput
            let frameRate = requestedFrameRate
            pendingInput.removeAll()
            lock.unlock()
            if stopping { break }
            var suspended = false
            let target = UInt64(1_000_000_000 / max(frameRate, 1))
            defer {
                let finished = DispatchTime.now().uptimeNanoseconds
                if let actual = workTiming.finish(elapsed: finished &- workStarted, waited: idleNanoseconds &- waitedBefore,
                                                  now: finished, target: target, suspended: suspended) {
                    brighton_thread_work(workSession, Int64(min(actual, UInt64(Int64.max))), Int64(target))
                }
            }
            apply(input)
            platform.setFrameRate(frameRate)
            platform.networkUART.service()

            if cpuPower?.sleeping == true {
                suspended = true
                brighton_thread_pause(workSession)
                let waiting = DispatchTime.now().uptimeNanoseconds
                _ = inputArrived.wait(timeout: .now() + 0.05)
                workTiming.waited(DispatchTime.now().uptimeNanoseconds &- waiting, pacing: false)
                continue
            }

            let limit = paceLimit()
            let release = releasesDue.values.min() ?? .max
            let deadline = min(limit, release)
            let ran = cpu.run(maxUnits: 1_000_000, until: deadline)
            if persistentRootFilesystem, platform.norFlash?.dirty == true {
                do { try flushNOR() }
                catch { finalState = .halted("couldn't save ios boot flash: \(error)"); break }
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if let cpuPower, cpu.hitBreakpoint == cpuPower.sleepLoop {
                cpuPower.enterSleep()
                recordDiagnostic("S5L8922 CPU asleep")
                lock.lock()
                retired = cpu.retiredInstructionCount
                virtualTime = cpu.virtualTime
                lock.unlock()
                continue
            }
            if Self.collectingData, now - lastPublished >= 100_000_000 {
                lastPublished = now
                publishStatistics(now: now)
            }
            if now - lastStatistics >= 5_000_000_000, let stats = cpu.dbt?.statistics {
                lastStatistics = now
                // read JIT counters only on their owning emulation thread
                recordDiagnostic("jit totals: blocks=\(stats.blocksTranslated) deopts=\(stats.deopts) " +
                    "untranslated-arm=\(stats.notTranslatedARM) thumb=\(stats.notTranslatedThumb) " +
                    "tlb-exits=\(stats.exitReasons[2]) table-exits=\(stats.exitReasons[3]) " +
                    "invalidations=\(stats.pagesInvalidated) flushes=\(stats.flushes) retired=\(cpu.retiredInstructionCount) " +
                    "entries=\(stats.entries) interpreted=\(stats.interpretedInPlace) rust-interpreted=\(stats.rustInterpretedInPlace) " +
                    "leave-exits=\(stats.exitReasons[0]) limit-exits=\(stats.exitReasons[1]) link-exits=\(stats.exitReasons[4]) " +
                    "links=\(stats.links) instructions-translated=\(stats.iosInstructionsTranslated) tlb-refilled=\(stats.tlbRefilled)")
            }
            if let blockDisk, let hit = cpu.hitBreakpoint, blockDisk.stops.contains(hit) {
                do { _ = try blockDisk.handle(hit, cpu: cpu) }
                catch { finalState = .halted("ios disk I/O failed: \(error)"); break }
                continue
            }
            if iosReset {
                // the words on the stack are what is left of the callers, for finding what asked for the reset
                let stack = (0..<256).compactMap { try? cpu.readData(cpu.registers.sp &+ UInt32($0 * 4), width: 4) }
                recordDiagnostic(String(format: "ios watchdog reset at pc=%08x lr=%08x sp=%08x stack", cpu.registers.pc, cpu.registers.lr, cpu.registers.sp)
                    + stack.map { String(format: " %08x", $0) }.joined())
                finalState = .shutDown
                break
            }
            if let add = entries.memoryDeviceAdd, cpu.hitBreakpoint == add {
                cpu.breakpoints.remove(add)
                redirectMemoryDevice()
                continue
            }
            if let sharedRegion = entries.sharedRegion, cpu.hitBreakpoint == sharedRegion {
                cpu.breakpoints.remove(sharedRegion)
                if let arguments = cpu.hostAddress(ofVirtual: cpu.registers[1] &+ 0xC, for: .read) {
                    sharedCacheSlide = arguments.load(as: UInt32.self)
                    // one owner of the ios call return address for every hook that runs ios code
                    let iosCall = BrightonIOSCall(cpu: cpu)
                    if let glBackend, device.services.hooksEAGL {
                        iosGL = BrightonIOSGL.install(on: cpu, sharedCacheSlide: arguments.load(as: UInt32.self), device: device, iosCall: iosCall, backend: glBackend,
                            didPresent: { [weak display] in display?.iosFramePresented() },
                            report: { [weak self] in self?.recordDiagnostic($0) })
                    }
                    device.services.installHooks(on: cpu, slide: arguments.load(as: UInt32.self), call: iosCall, network: wifi,
                        vibrate: { [weak self] in self?.vibrate($0) },
                        report: { [weak self] in self?.recordDiagnostic($0) })
                }
                continue
            }
            if let shutdown = entries.shutdown, cpu.hitBreakpoint == shutdown {
                recordDiagnostic(String(format: "ios boot(): paniced=%u howto=%08x", cpu.registers[0], cpu.registers[1]))
                finalState = cpu.registers[1] & Self.haltFlag != 0 ? .shutDown : .restarting
                break
            }
            if let hit = cpu.hitBreakpoint, let register = entries.panic[hit] {
                let format = cpu.registers[register]
                let message = readCString(atKernelVirtual: format)
                recordDiagnostic("kernel panic: " + message)
                recordDiagnostic(String(format: "panic arguments r0=%08x r1=%08x r2=%08x r3=%08x sp=%08x lr=%08x",
                    cpu.registers[0], cpu.registers[1], cpu.registers[2], cpu.registers[3],
                    cpu.registers.sp, cpu.registers.lr))
                if register == 2 {
                    // panic_context's second argument is the register state of the exception: r0-r12, sp, lr, pc, cpsr, fsr, far
                    let state = (0..<19).compactMap { try? cpu.readData(cpu.registers[1] &+ UInt32($0 * 4), width: 4) }
                    recordDiagnostic("panic context" + state.map { String(format: " %08x", $0) }.joined())
                }
                finalState = .panicked(message)
                break
            }
            if let error = cpu.lastError {
                finalState = .halted("\(error)")
                break
            }
            if ran == 0, !cpu.idleBlocked, cpu.virtualTime < deadline, cpu.hitBreakpoint == nil {
                finalState = .halted("the CPU stopped making progress")
                break
            }
            // deliver the button release before waiting for a later device interrupt
            if release > cpu.virtualTime {
                if cpu.idleBlocked {
                    let next = min(cpu.nextDeviceEventAt, release)
                    suspended = next == .max
                    if suspended { brighton_thread_pause(workSession) }
                    let currentLimit = paceLimit()
                    if next == .max || next > currentLimit {
                        waitWhileIdle(until: next, limit: currentLimit)
                    }
                } else if cpu.virtualTime >= limit, cpu.virtualTime >= paceLimit() {
                    // busy guest code must wait for host time too
                    waitWhileIdle(until: limit, limit: limit)
                }
            }
            lock.lock()
            retired = cpu.retiredInstructionCount
            virtualTime = cpu.virtualTime
            touchDiagnostics = platform.touch.diagnostics
            lock.unlock()
        }
        brighton_thread_end(workSession)
        iosGL?.stop()
        // the ios is gone: its connections close now, not when the
        // session is released
        platform.networkUART.link = nil
        lock.lock()
        network = nil
        lock.unlock()
        let stateBeforeFlush = finalState
        if persistentRootFilesystem {
            do {
                try flushStorage()
            } catch {
                finalState = .halted("couldn't flush persistent ios storage: \(error)")
                lock.lock()
                stateBeforeStorageFlushFailure = stateBeforeFlush
                storageFlushError = "\(error)"
                lock.unlock()
            }
        }
        if Self.collectingData { publishStatistics(now: DispatchTime.now().uptimeNanoseconds, final: true) }
        lock.lock()
        state = finalState
        retired = cpu.retiredInstructionCount
        virtualTime = cpu.virtualTime
        touchDiagnostics = platform.touch.diagnostics
        runLoopHasFinished = true
        lock.unlock()
        runLoopFinished.leave()
        onFinish?(finalState)
    }

    private func recordDiagnostic(_ message: String) {
        lock.lock()
        if diagnosticMessages.count == 64 { diagnosticMessages.removeFirst() }
        diagnosticMessages.append(message)
        lock.unlock()
    }

    /// `mdevadd(devid, base page (64 bit, r1 and r2), pages, phys)` at the kernel's root mount: the
    /// device tree names a one megabyte placeholder inside the kernel's memory (so `ml_static_ptovirt`
    /// accepts it), and the memory device is pointed at the real disk instead, as a physical one,
    /// which its strategy routine reads with `bcopy_phys` from any address
    private func redirectMemoryDevice() {
        guard externalDiskSize > 0 else { return }
        cpu.registers[1] = IOSMemoryLayout.externalDiskBase >> 12
        cpu.registers[2] = 0
        cpu.registers[3] = UInt32((externalDiskSize + 4095) / 4096)
        do { try cpu.writeData(1, cpu.registers.sp, width: 4) }
        catch { recordDiagnostic("memory device redirect failed: \(error)") }
    }

    private func flushStorage() throws {
        try flushNOR()
        try blockDisk?.flush()
        try ram.flushSharedFileMappings()
        try externalDisk?.flushSharedFileMappings()
    }

    private func flushNOR() throws {
        // the ios 5 keybag on the shared disk can outlive an android process killed before stop
        if let flash = platform.norFlash, flash.dirty {
            try Data(flash.storage).write(to: norFlashURL, options: .atomic)
            flash.markClean()
        }
    }

    /// a counter of the developer report: a dotted name, whether it is a level (a value at the moment, like the panel
    /// being lit) and not a total, and its value. The list is self describing: a new counter is one more line in
    /// `statisticList`, the report, the csv and the host tests pick it up by name
    struct Statistic: Equatable {
        let name: String
        let level: Bool
        let value: UInt64
    }

    /// the engine's counters as the developer report reads them. The same names in the same order with or without the
    /// translator (`dbt` nil gives zeros), so the list a reader learns once stays valid
    static func statisticList(retired: UInt64, virtualTime: UInt64, idleNanoseconds: UInt64,
                              pacingNanoseconds: UInt64 = 0, awaitingNanoseconds: UInt64 = 0, busyNanoseconds: UInt64 = 0,
                              forgivenLags: UInt64 = 0, forgivenLagNanoseconds: UInt64 = 0,
                              dbt: DBTEngine.Statistics?,
                              panelLit: Bool, hook: [(name: String, level: Bool, value: UInt64)]) -> [Statistic] {
        let stats = dbt ?? DBTEngine.Statistics()
        func total(_ name: String, _ value: Int) -> Statistic { Statistic(name: name, level: false, value: UInt64(value)) }
        var list = [
            Statistic(name: "engine.retired", level: false, value: retired),
            Statistic(name: "engine.virtual_time", level: false, value: virtualTime),
            Statistic(name: "engine.idle_ns", level: false, value: idleNanoseconds),
            Statistic(name: "engine.pacing_ns", level: false, value: pacingNanoseconds),
            Statistic(name: "engine.wfi_wait_ns", level: false, value: awaitingNanoseconds),
            Statistic(name: "engine.busy_ns", level: false, value: busyNanoseconds),
            Statistic(name: "engine.lag_forgiven", level: false, value: forgivenLags),
            Statistic(name: "engine.lag_forgiven_ns", level: false, value: forgivenLagNanoseconds),
            total("engine.blocks", stats.blocksTranslated),
            total("engine.instructions_translated", stats.iosInstructionsTranslated),
            total("engine.code_bytes", stats.codeBytes),
            Statistic(name: "engine.translate_ns", level: false, value: stats.translateNanoseconds),
            total("engine.rust_blocks", stats.rustBlocksTranslated),
            Statistic(name: "engine.rust_translate_ns", level: false, value: stats.rustTranslateNanoseconds),
            total("engine.retranslated", stats.retranslated),
            total("engine.retranslated_bytes", stats.retranslatedBytes),
            total("engine.flushes", stats.flushes),
            total("engine.cache_evictions", stats.cacheEvictions),
            total("engine.entries", stats.entries),
            total("engine.deopts", stats.deopts),
            total("engine.interpreted", stats.interpretedInPlace),
            total("engine.rust_interpreted", stats.rustInterpretedInPlace),
            Statistic(name: "engine.interpreted_ns", level: false, value: stats.interpretedNanoseconds),
            total("engine.interpreted_exits", stats.interpretedExits),
            total("engine.interpreted_device", stats.interpretedDevice),
            total("engine.interpreted_walks", stats.interpretedWalks),
            total("engine.interpreted_splits", stats.interpretedSplits),
            total("engine.tlb_refilled", stats.tlbRefilled),
            total("engine.tlb_declined", stats.tlbDeclined),
            total("engine.async_requests", stats.asyncRequests),
            total("engine.async_installed", stats.asyncInstalled),
            total("engine.async_dropped", stats.asyncDropped),
            Statistic(name: "engine.async_queue_peak", level: true, value: UInt64(stats.asyncQueuePeak)),
            total("engine.exit.interpreted", stats.exitReasons[0]),
            total("engine.exit.limit", stats.exitReasons[1]),
            total("engine.exit.tlb", stats.exitReasons[2]),
            total("engine.exit.table", stats.exitReasons[3]),
            total("engine.exit.link", stats.exitReasons[4]),
            total("engine.links", stats.links),
            total("engine.snippets", stats.snippetsRun),
            total("engine.pages_invalidated", stats.pagesInvalidated),
            total("engine.evicted_blocks", stats.evictedBlocks),
            total("engine.invalidated_blocks", stats.invalidatedBlocks),
            total("engine.not_translated_arm", stats.notTranslatedARM),
            total("engine.not_translated_thumb", stats.notTranslatedThumb),
            Statistic(name: "engine.panel_lit", level: true, value: panelLit ? 1 : 0),
        ]
        list += hook.map { Statistic(name: $0.name, level: $0.level, value: $0.value) }
        return list
    }

    /// the counters as of the last publication by the emulation thread (every 100 ms while data is collected)
    func statistics() -> [Statistic] {
        lock.lock()
        defer { lock.unlock() }
        return statisticValues
    }

    /// on the emulation thread, the only one that may read the engine's own counters and the hooks'
    private func publishStatistics(now: UInt64, final: Bool = false) {
        let list = Self.statisticList(retired: cpu.retiredInstructionCount, virtualTime: cpu.virtualTime, idleNanoseconds: idleNanoseconds,
                                      pacingNanoseconds: workTiming.pacingNanoseconds, awaitingNanoseconds: workTiming.awaitingNanoseconds,
                                      busyNanoseconds: workTiming.busyNanoseconds,
                                      forgivenLags: workTiming.forgivenLags, forgivenLagNanoseconds: workTiming.forgivenLagNanoseconds,
                                      dbt: cpu.dbt?.statistics, panelLit: display.isLit, hook: iosGL?.counters ?? [])
        // decoding the hot addresses takes a while, so the table is made rarely, and once more when the run ends
        var table: String?
        if DBTEngine.tallyInterpreted, let dbt = cpu.dbt, final || now &- lastTable >= 30_000_000_000 {
            lastTable = now
            table = "## инструкции, которые выполнял интерпретатор: вызовов и вид (самые частые адреса)\n" + dbt.interpretedTable().joined(separator: "\n") + "\n"
        }
        lock.lock()
        statisticValues = list
        if let table { tableText = table }
        lock.unlock()
    }

    /// the tables as of their last publication
    func tables() -> String {
        lock.lock()
        defer { lock.unlock() }
        return tableText
    }

    private func recordLaunch(kind: String, path: String) {
        let seconds = Double(cpu.virtualTime) / virtualTimePerHostSecond
        lock.lock()
        if launchLines.count < Self.launchLimit { launchLines.append(String(format: "%.3f\t%@\t%@", seconds, kind, path)) }
        else { launchesDropped += 1 }
        lock.unlock()
    }

    /// Process launches seen since the last call, one `ios seconds<TAB>kind<TAB>path` line each
    func newLaunches() -> String {
        lock.lock()
        defer { lock.unlock() }
        var text = launchLines.joined(separator: "\n")
        if !text.isEmpty { text += "\n" }
        if launchesDropped > 0 { text += "\t\tlaunches dropped: \(launchesDropped)\n"; launchesDropped = 0 }
        launchLines.removeAll(keepingCapacity: true)
        return text
    }

    func newDiagnostics() -> String {
        lock.lock()
        defer { lock.unlock() }
        let messages = diagnosticMessages.map { "[brighton] " + $0 }.joined(separator: "\n")
        diagnosticMessages.removeAll(keepingCapacity: true)
        return messages.isEmpty ? "" : messages + "\n"
    }

    /// Kernel messages logged since the last call, read straight from the
    /// kernel's message buffer (`msgbuf`, found by its magic) in ios RAM.
    /// Safe from any thread; call from one at a time
    func newKernelMessages() -> String {
        guard let region = ram.fastPathRegion(for: IOSMemoryLayout.ramPhysicalBase) else { return "" }
        let raw = UnsafeRawBufferPointer(start: region.pointer, count: region.regionLength)
        func word(_ offset: Int) -> UInt32 { raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        func ring(at offset: Int) -> (start: Int, size: Int, next: Int)? {
            guard offset + 20 <= raw.count, word(offset) == 0x63061 else { return nil }
            let size = Int(word(offset + 4)), next = Int(word(offset + 8)), buffer = word(offset + 16)
            guard size >= 0x1000, size <= 0x10_0000, next < size, buffer >= device.kernelVirtualBase else { return nil }
            let start = Int(device.physical(fromKernelVirtual: buffer) &- IOSMemoryLayout.ramPhysicalBase)
            guard start >= 0, start + size <= raw.count else { return nil }
            return (start, size, next)
        }
        if messageBufferOffset == nil {
            var offset = messageSearchOffset
            let end = min(raw.count, offset + (1 << 20))
            // scan a bounded part of ios ram so diagnostics cannot stall input
            while offset + 20 <= end {
                if ramDiskRange.contains(offset) { offset = ramDiskRange.upperBound; continue }
                if word(offset) == 0x63061, ring(at: offset) != nil { messageBufferOffset = offset; break }
                offset += 4
            }
            messageSearchOffset = offset + 20 >= raw.count ? 0 : offset
        }
        guard let offset = messageBufferOffset, let buffer = ring(at: offset) else { return "" }
        let last = messagesRead
        messagesRead = buffer.next
        guard buffer.next != last else { return "" }
        let bytes = buffer.next > last
            ? Array(raw[buffer.start + last..<buffer.start + buffer.next])
            : Array(raw[buffer.start + last..<buffer.start + buffer.size]) + Array(raw[buffer.start..<buffer.start + buffer.next])
        return String(decoding: bytes.filter { $0 != 0 }, as: UTF8.self)
    }

    private func readCString(atKernelVirtual address: UInt32) -> String {
        var bytes: [UInt8] = []
        var cursor = device.physical(fromKernelVirtual: address)
        while bytes.count < 512, let byte = try? bus.readByte(at: cursor), byte != 0 {
            bytes.append(byte)
            cursor &+= 1
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
