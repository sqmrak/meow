import Foundation

/// the A4 (S5L8930X) SoC hardware that has real behavior, as opposed to
/// the plain storage `DeviceTreeMemoryMap` backs every other peripheral
/// with: the system timer, the power manager, the interrupt controller, and
/// the IOP's and single-wire interface's handshakes, the CDMA engine's
/// memory-to-memory AES, the I²C buses with the PMU on them, the I²S
/// controller's channel status, the display DART's segment table, and the
/// LCD's display pipe and CLCD interrupts at 60 frames a second, wired to
/// the CPU's IRQ/FIQ pins and to its virtual clock
///
/// Time is virtual: the timebase counter advances one tick per
/// `instructionsPerTimebaseTick` retired instructions (plus whatever WFI
/// skips), never with the host's wall clock. Every run is therefore
/// deterministic, the same instruction always sees the same time, JIT or
/// not, which is what makes JIT-vs-interpreter lockstep checking and
/// reproducible boot traces possible. 16 instructions per 24 MHz tick
/// models a ~384 MIPS CPU, in the range of a real 800 MHz Cortex-A8.
/// Windows x64 uses 12 (288 MIPS) with the translator, or 4 (96 MIPS)
/// when running the slower interpreter for diagnostics. The
/// count is fixed: a host that cannot keep up makes the ios fall behind
/// real time, it does not change what the ios believes its speed is
final class S5L8930XPlatform: DeviceEventHandler {
    #if os(Windows) && arch(x86_64)
    // A fixed ratio for each run, shared by timers, display, audio and host pacing.
    static let instructionsPerTimebaseTick: UInt64 = {
        let env = ProcessInfo.processInfo.environment
        if let value = UInt64(env["BRIGHTON_INSTRUCTIONS_PER_TICK"] ?? ""),
           [1, 2, 4, 8, 12, 16].contains(value) { return value }
        return env["BRIGHTON_NO_X64_BACKEND"] == "1" || env["BRIGHTON_SWIFT_LOOP"] == "1" ? 4 : 12
    }()
    #else
    static let instructionsPerTimebaseTick: UInt64 = 16
    #endif

    /// Physical base addresses, from the device tree's `arm-io` children.
    /// Both the plain address and its `| 0x80000000` alias are mapped,
    /// see `DeviceTreeMemoryMap` on why these SoCs expose both
    static let pmgrBase: UInt32 = 0x3F10_0000
    static let vicBase: UInt32 = 0x3F20_0000
    static let iopBase: UInt32 = 0x0630_0000
    static let swiBase: UInt32 = 0x3F60_0000
    static let i2c0Base: UInt32 = 0x0320_0000
    static let i2c2Base: UInt32 = 0x0340_0000
    static let i2c0InterruptLine = 0x13
    static let i2s0Base: UInt32 = 0x0450_0400
    static let dart2Base: UInt32 = 0x09D0_0000
    static let displayPipeBase: UInt32 = 0x0900_0000
    static let clcdBase: UInt32 = 0x0920_0000
    static let dsimBase: UInt32 = 0x0950_0000
    static let gpioBase: UInt32 = 0x3FA0_0000
    static let gpioInterruptLine = 0x74
    static let spi0Base: UInt32 = 0x0200_0000
    static let spi0InterruptLine = 0x1D
    static let spi1Base: UInt32 = 0x0210_0000
    static let spi1InterruptLine = 0x1E
    /// `function-spi_cs0` of `spi0`: gpio port 5, pin 5, active low
    static let norChipSelectPin = 45
    static let displayPipeInterruptLine = 0x2A
    static let clcdInterruptLine = 0x29
    /// Timebase ticks per frame: 24 MHz / 60 Hz
    static let frameTicks: UInt64 = 400_000
    static let i2c2InterruptLine = 0x15
    /// the uarts sit a megabyte apart from `uart0`, with consecutive interrupt lines
    static func uartBase(_ index: Int) -> UInt32 { 0x0250_0000 + UInt32(index) << 20 }
    static func uartInterruptLine(_ index: Int) -> Int { 0x16 + index }
    private static let aliasBit: UInt32 = 0x8000_0000
    private var timerBase: UInt32 {
        Self.pmgrBase + (device.soc == .s5l8922 ? 0x200 : S5L8930XTimer.windowOffsetInPMGR)
    }

    private unowned(unsafe) let cpu: ARMv7CPU
    let device: BrightonDevice
    private(set) var interruptController: PL192InterruptController!
    private(set) var timer: S5L8930XTimer!
    let powerManager = S5L8930XPowerManager()
    /// Fires when iOS shuts down or restarts
    let watchdog = S5L8930XWatchdog()
    let iop = S5L8930XIOP()
    let swi = S5L8930XSWI()
    private(set) var cdma: S5L8930XCDMA!
    private(set) var i2c0: S5L8930XI2C!
    private(set) var i2c2: S5L8930XI2C!
    let accelerometer: LIS331DLHAccelerometer
    let pmu = D1815PMU()
    let audioCodec: I2CDevice
    let gpioExpander: TCA6408GPIO?
    let headsetController: CD3282Mikey?
    let i2s0: S5L8930XI2S
    /// the display IOMMU (`dart2`), which scanout translates through
    let dart2 = S5L8930XDART()
    private(set) var displayPipe: S5L8930XDisplayPipe!
    private(set) var clcd: S5L8930XCLCD!
    private(set) var m2CLCD: S5L8922XCLCD?
    private(set) var m2Scaler: S5L8922XScaler?
    private(set) var h2pDART: S5L8922XDART?
    private(set) var h2pDART1: S5L8922XDART?
    private(set) var sha1: S5L8922XSHA1?
    /// the MIPI DSI link to the panel
    let dsim = S5L8930XDSIM()
    /// Buttons and the touch controller's interrupt line
    private(set) var gpio: S5L8930XGPIO!
    /// the bus the touchscreen controller is on
    private(set) var spi1: S5L8930XSPI!
    let touch: MultitouchN1
    /// the boot flash and the bus it sits on, on the devices that have one
    private(set) var spi0: S5L8930XSPI?
    let norFlash: SST25VF080BFlash?
    /// the ios network's serial link: the uart with the `debug` child in the device tree
    private(set) var networkUART: S5L8930XUART!
    private var nextFrameTick: UInt64 = frameTicks
    private var framePeriod: UInt64 = frameTicks
    private var nextTouchTick: UInt64 = frameTicks
    private var timerFIQ = false
    private var controllerFIQ = false

    func setFrameRate(_ rate: Int) {
        precondition(rate == 15 || rate == 30 || rate == 60)
        let period = UInt64(24_000_000 / rate)
        guard period != framePeriod else { return }
        framePeriod = period
        let tick = cpu.virtualTime / Self.instructionsPerTimebaseTick
        nextFrameTick = (tick / period + 1) * period
        rescheduleNextEvent()
    }

    /// `norContents`: the flash image a persistent session keeps, erased when nil
    init(cpu: ARMv7CPU, device: BrightonDevice = .iPodTouch4, norContents: [UInt8]? = nil) {
        self.cpu = cpu
        self.device = device
        // 7C145 sends the speaker stream as mono samples through its single CDMA FIFO
        i2s0 = S5L8930XI2S(mono: device.soc == .s5l8922)
        touch = MultitouchN1(device: device)
        accelerometer = LIS331DLHAccelerometer(device: device)
        gpioExpander = device == .iPad1 ? TCA6408GPIO() : nil
        headsetController = device == .iPad1 || device.soc == .s5l8922 ? CD3282Mikey() : nil
        audioCodec = device == .iPad1 ? CS42L61Codec() : CS42L59Codec()
        norFlash = device.hasNORFlash ? SST25VF080BFlash(contents: norContents) : nil
        interruptController = PL192InterruptController { [unowned self] irq, fiq in
            self.cpu.irqAsserted = irq
            self.controllerFIQ = fiq
            self.cpu.fiqAsserted = self.timerFIQ || fiq
        }
        #if os(Windows) && arch(x86_64)
        cpu.interpreterTimebase = (timerBase, UInt32(Self.instructionsPerTimebaseTick))
        #endif
        timer = S5L8930XTimer(
            controlOffset: device.soc == .s5l8922 ? 0x20 : 0x10,
            currentTick: { [unowned(unsafe) cpu] in cpu.virtualTime / Self.instructionsPerTimebaseTick },
            deadlineChanged: { [unowned self] in self.rescheduleNextEvent() },
            setInterruptLine: { [unowned self] asserted in
                if self.device.soc == .s5l8922 {
                    self.timerFIQ = asserted
                    self.cpu.fiqAsserted = asserted || self.controllerFIQ
                } else {
                    self.interruptController.setLine(S5L8930XTimer.interruptLine, asserted: asserted)
                }
            }
        )
        cdma = S5L8930XCDMA(
            memory: { [unowned(unsafe) cpu] in cpu.memory },
            setInterruptLine: { [unowned self] line, asserted in
                self.interruptController.setLine(self.device.soc == .s5l8922 ? line - 6 : line, asserted: asserted)
            }
        )
        i2c0 = S5L8930XI2C { [unowned self] asserted in
            self.interruptController.setLine(Self.i2c0InterruptLine, asserted: asserted)
        }
        i2c2 = S5L8930XI2C { [unowned self] asserted in
            self.interruptController.setLine(self.device.soc == .s5l8922 ? 0x11 : Self.i2c2InterruptLine, asserted: asserted)
        }
        i2c2.attach(accelerometer, at: LIS331DLHAccelerometer.address)
        i2c0.attach(pmu, at: D1815PMU.address)
        i2c0.attach(audioCodec, at: CS42L59Codec.address)
        if let headsetController { i2c0.attach(headsetController, at: device.soc == .s5l8922 ? 0x3A : CD3282Mikey.address) }
        displayPipe = S5L8930XDisplayPipe { [unowned self] asserted in
            self.interruptController.setLine(Self.displayPipeInterruptLine, asserted: asserted)
        }
        clcd = S5L8930XCLCD { [unowned self] asserted in
            self.interruptController.setLine(Self.clcdInterruptLine, asserted: asserted)
        }
        if device.soc == .s5l8922 {
            m2Scaler = S5L8922XScaler()
            h2pDART = S5L8922XDART()
            h2pDART1 = S5L8922XDART()
            sha1 = S5L8922XSHA1()
            m2CLCD = S5L8922XCLCD { [unowned self] asserted in
                self.interruptController.setLine(0x25, asserted: asserted)
            }
        }
        let buttons = device.buttonPins
        gpio = S5L8930XGPIO(inputPins: [buttons.menu, buttons.hold, buttons.up, buttons.down, device.touchPins.interrupt],
                          s5l8922: device.soc == .s5l8922) { [unowned self] asserted in
            self.interruptController.setLine(self.device.soc == .s5l8922 ? 0x5E : Self.gpioInterruptLine, asserted: asserted)
        }
        if let expander = gpioExpander {
            expander.setInterruptLine = { [unowned self] asserted in
                self.gpio.setInputLevel(!asserted, pin: TCA6408GPIO.interruptPin)
            }
            // k48's active-low expander interrupt must idle high before the driver enables it
            gpio.setInputLevel(true, pin: TCA6408GPIO.interruptPin)
            i2c0.attach(expander, at: TCA6408GPIO.address)
        }
        spi1 = S5L8930XSPI { [unowned self] asserted in
            self.interruptController.setLine(self.device.soc == .s5l8922 ? 0x1C : Self.spi1InterruptLine, asserted: asserted)
        }
        spi1.slave = touch
        if let norFlash {
            let bus = S5L8930XSPI { [unowned self] asserted in
                self.interruptController.setLine(Self.spi0InterruptLine, asserted: asserted)
            }
            bus.slave = norFlash
            spi0 = bus
        }
        networkUART = S5L8930XUART { [unowned self] asserted in
            let line = self.device.soc == .s5l8922 ? 0x18 : Self.uartInterruptLine(self.device.networkUART)
            self.interruptController.setLine(line, asserted: asserted)
        }
        cdma.attach(spi1, dataRegister: Self.spi1Base + S5L8930XSPI.transmitData)
        cdma.attach(spi1, dataRegister: Self.spi1Base + S5L8930XSPI.receiveData)
        if let sha1 { cdma.attach(sha1, dataRegister: S5L8922XSHA1.base + S5L8922XSHA1.fifo) }
        spi1.dmaRequest = { [unowned self] in self.cdma.pumpPeripherals() }
        // 7C145 sends I2S samples through the FIFO at the start of the controller window
        cdma.attach(i2s0, dataRegister: device.soc == .s5l8922 ? 0x0450_0000 : Self.i2s0Base + S5L8930XI2S.transmitData)
        i2s0.currentTick = { [unowned(unsafe) cpu] in cpu.virtualTime / Self.instructionsPerTimebaseTick }
        i2s0.dmaRequest = { [unowned self] in self.cdma.pumpPeripherals() }
        i2s0.scheduleChanged = { [unowned self] in self.rescheduleNextEvent() }
        touch.setAttention = { [unowned self] asserted in
            self.gpio.setInputLevel(!asserted, pin: self.device.touchPins.interrupt)
        }
        gpio.onOutputChanged = { [unowned self] pin, level in
            // the touch controller's chip select is active low; its reset
            // line puts it back in its bootloader
            if pin == self.device.touchPins.select { self.touch.chipSelectChanged(!level) }
            if pin == Self.norChipSelectPin { self.norFlash?.chipSelectChanged(!level) }
            if pin == self.device.touchPins.reset { self.touch.reset() }
        }
        gpio.onOutputEnabledChanged = { [unowned self] pin, _ in
            if pin == self.device.touchPins.reset { self.touch.reset() }
        }
        cpu.deviceEventHandler = self
        rescheduleNextEvent()
    }

    /// the MMIO regions to put on the bus, ahead of the generic
    /// peripheral backing for the same addresses (`SegmentedMemoryBus`
    /// hands each access to the first region that accepts it)
    var regions: [MemoryBus] {
        // Order matters: the timer sits inside the PMGR window, so its
        // region must come first to claim its own registers
        var windows: [(MMIODevice, UInt32, UInt32)] = [
            (timer, timerBase, device.soc == .s5l8922 ? 0x24 : S5L8930XTimer.windowLength),
            (watchdog, Self.pmgrBase + S5L8930XWatchdog.windowOffsetInPMGR, S5L8930XWatchdog.windowLength),
            (powerManager, Self.pmgrBase, S5L8930XPowerManager.windowLength),
            (interruptController, Self.vicBase, PL192InterruptController.windowLength),
            (iop, Self.iopBase, S5L8930XIOP.windowLength),
            (swi, device.soc == .s5l8922 ? 0x0910_0000 : Self.swiBase, S5L8930XSWI.windowLength),
            (cdma, S5L8930XCDMA.channelsBase, S5L8930XCDMA.channelsLength),
            (cdma.aes, S5L8930XCDMA.aesBase, S5L8930XCDMA.aesLength),
            (i2c0, Self.i2c0Base, S5L8930XI2C.windowLength),
            (i2c2, Self.i2c2Base, S5L8930XI2C.windowLength),
            (i2s0, Self.i2s0Base, S5L8930XI2S.windowLength),
            (dart2, Self.dart2Base, S5L8930XDART.windowLength),
            (displayPipe, Self.displayPipeBase, S5L8930XDisplayPipe.windowLength),
            (clcd, Self.clcdBase, S5L8930XCLCD.windowLength),
            (dsim, device.soc == .s5l8922 ? 0x0900_0000 : Self.dsimBase, S5L8930XDSIM.windowLength),
            (gpio, device.soc == .s5l8922 ? 0x0300_0000 : Self.gpioBase, S5L8930XGPIO.windowLength),
            (spi1, Self.spi1Base, S5L8930XSPI.windowLength),
            (networkUART, Self.uartBase(device.networkUART), S5L8930XUART.windowLength),
        ]
        if let m2CLCD {
            windows.removeAll { $0.0 === displayPipe || $0.0 === clcd || $0.0 === dart2 }
            windows.append((m2CLCD, S5L8922XCLCD.base, S5L8922XCLCD.windowLength))
        }
        if let sha1 { windows.append((sha1, S5L8922XSHA1.base, S5L8922XSHA1.windowLength)) }
        if let h2pDART { windows.append((h2pDART, S5L8922XDART.base, S5L8922XDART.windowLength)) }
        if let h2pDART1 { windows.append((h2pDART1, S5L8922XDART.base + 0x10_0000, S5L8922XDART.windowLength)) }
        if let m2Scaler { windows.append((m2Scaler, S5L8922XScaler.base, S5L8922XScaler.windowLength)) }
        let flashBus: [(MMIODevice, UInt32, UInt32)] = spi0.map { [($0, Self.spi0Base, S5L8930XSPI.windowLength)] } ?? []
        return (windows + flashBus).flatMap { device, base, length in
            [base, base | Self.aliasBit].map { MMIORegion(device: device, baseAddress: $0, length: length) }
        }
    }

    /// Delivers user input to the hardware it belongs to. The buttons are
    /// active low: pressing one pulls its pin to 0
    func handle(_ event: InputEvent) {
        switch event {
        case .homeButton(let pressed): gpio.setInputLevel(!pressed, pin: device.buttonPins.menu)
        case .powerButton(let pressed): gpio.setInputLevel(!pressed, pin: device.buttonPins.hold)
        case .volumeUp(let pressed): gpio.setInputLevel(!pressed, pin: device.buttonPins.up)
        case .volumeDown(let pressed): gpio.setInputLevel(!pressed, pin: device.buttonPins.down)
        case .touchBegan(let point): touch(.began, point)
        case .touchMoved(let point): touch(.moved, point)
        case .touchEnded(let point): touch(.ended, point)
        }
    }

    /// the ios clock in milliseconds (the timebase runs at 24 MHz)
    private var milliseconds: UInt32 {
        UInt32(truncatingIfNeeded: cpu.virtualTime / Self.instructionsPerTimebaseTick / 24_000)
    }

    private func touch(_ phase: MultitouchN1.Phase, _ point: TouchPoint) {
        touch.touch(phase, x: point.x / Double(device.panelWidth), y: point.y / Double(device.panelHeight),
                    time: milliseconds)
    }

    func deviceEventDue(at virtualTime: UInt64) {
        let tick = virtualTime / Self.instructionsPerTimebaseTick
        timer.advance(toTick: tick)
        i2s0.advance(toTick: tick)
        if tick >= nextFrameTick {
            if let m2CLCD {
                m2CLCD.frameEnded()
            } else {
                displayPipe.frameEnded()
                clcd.frameEnded()
            }
            nextFrameTick = (tick / framePeriod + 1) * framePeriod
        }
        if tick >= nextTouchTick {
            // display power saving must not lower the touch scan rate
            touch.scan(time: milliseconds)
            nextTouchTick = (tick / Self.frameTicks + 1) * Self.frameTicks
        }
        rescheduleNextEvent()
    }

    private func rescheduleNextEvent() {
        cpu.nextDeviceEventAt = min(timer.eventDeadlineTick ?? .max, nextFrameTick, nextTouchTick,
            i2s0.eventDeadlineTick ?? .max) &* Self.instructionsPerTimebaseTick
    }
}
