import Foundation

/// Does what iBoot does before jumping to the kernel: fills in the device
/// tree properties the kernel can't boot without, backs the SoC's
/// peripheral windows, loads the kernel into DRAM at its physical
/// address, and lays out `boot_args`, the device tree and the `pram`
/// region after it, all per `IOSMemoryLayout`
///
/// Callers register any peripheral with real behavior (see
/// `S5L8930XPlatform.regions`) on `bus` *before* calling this: the plain-
/// storage backing added here for every other device-tree peripheral goes
/// after it, and the bus hands each access to the first region that
/// accepts it
enum KernelBootstrap {
    enum PreparationError: LocalizedError {
        case invalidDeviceTree
        case insufficientRAM
        var errorDescription: String? {
            switch self {
            case .invalidDeviceTree: return "invalid ios device tree"
            case .insufficientRAM: return "kernel, boot data and RAM disk do not fit below the ios framebuffer; select more RAM"
            }
        }
    }
    struct Prepared {
        /// all 16 registers the CPU starts with: the physical entry point
        /// in pc, and r0 pointing at `boot_args` (physical, the MMU is off)
        let initialRegisters: [UInt32]
        let bootArgsAddress: UInt32
        let deviceTreeAddress: UInt32?
        let deviceTreeLength: Int
        let memorySizeGivenToKernel: UInt32
        /// the panic-log region (`/pram`), physical
        let pramAddress: UInt32
        let pramSize: UInt32
        /// Where the caller must put the root filesystem image, if one was
        /// asked for (physical, page-aligned; see `ramDiskSize`)
        let ramDiskAddress: UInt32?
        var entryPoint: UInt32 { initialRegisters[Registers.pcIndex] }
    }

    private static let pramSize: UInt32 = 0x1000
    /// 1 MB: a section boundary for the ios, and a multiple of any host
    /// page size, so the image can be mapped straight from its file
    private static let ramDiskAlignment: UInt32 = 0x10_0000

    /// the boot-args used with a root RAM disk: root on `md0`, and AMFI's
    /// code-signing/entitlement enforcement off (the trimmed root
    /// filesystem isn't the signed original any more, so its binaries'
    /// signatures and entitlement hashes no longer match what's recorded
    /// for them, `amfi_get_out_of_my_way`/`cs_enforcement_disable` alone
    /// still left AMFI killing every exec with "missing or invalid
    /// entitlement hash", which put several daemons into a launchd
    /// respawn loop; `amfi_allow_any_signature` covers that check too).
    /// `fips_mode=0` skips corecrypto's FIPS power-on self-test in user
    /// space (`/usr/libexec/cc_fips_test`: "Bypassing FIPS mode for user
    /// space!"), whose RSA key generation alone was about 1.5 billion
    /// ios instructions of every boot
    static let ramDiskBootArguments = "rd=md0 amfi_get_out_of_my_way=1 amfi_allow_any_signature=1 cs_enforcement_disable=1 fips_mode=0 -v"

    /// - Parameter peripheralBacking: wraps each plain-storage peripheral
    ///   region before it's added (a tracing wrapper, for instance).
    /// - Parameter ramDiskSize: reserves room for a root filesystem image
    ///   of this many bytes, as iBoot does for a restore ramdisk: inside
    ///   the static region below `topOfKernelData`, so the kernel never
    ///   hands its pages out, and recorded in `/chosen/memory-map`. The
    ///   caller loads the image at `Prepared.ramDiskAddress`
    static func prepare(
        kernel machO: Data,
        deviceTree: Data?,
        on bus: SegmentedMemoryBus,
        ramDiskSize: Int? = nil,
        bootArguments: String? = nil,
        bootLogo: BrightonBootLogo.Image? = nil,
        ramBytes: Int = IOSMemoryLayout.ramSize,
        device: BrightonDevice = .iPodTouch4,
        peripheralBacking: (FlatPhysicalMemory) -> MemoryBus = { $0 }
    ) throws -> Prepared {
        try IOSMemoryLayout.validateRAMSize(ramBytes, kernelVirtualBase: device.kernelVirtualBase)
        if let ramDiskSize, ramDiskSize <= 0 || ramDiskSize > ramBytes {
            throw PreparationError.insufficientRAM
        }
        let framebufferAddress = IOSMemoryLayout.framebufferAddress(ramBytes: ramBytes, device: device)
        if let deviceTree, DeviceTreeMemoryMap.nodes(in: deviceTree).isEmpty {
            throw PreparationError.invalidDeviceTree
        }
        var deviceTree = deviceTree
        if deviceTree != nil {
            // before any layout below: the clock patch grows the tree
            DeviceTreePatcher.patchClockPlaceholders(&deviceTree!)
            DeviceTreePatcher.patchNVRAMProxyData(&deviceTree!)
            DeviceTreePatcher.patchClockFrequencies(&deviceTree!)
            if device.soc == .s5l8922 { DeviceTreePatcher.prepareS5L8922Devices(&deviceTree!) }
            if device == .iPad1 { DeviceTreePatcher.populateIPadIdentity(&deviceTree!) }
            DeviceTreePatcher.setLCDPanelID(&deviceTree!)
            DeviceTreePatcher.setDotPitch(&deviceTree!, dotsPerInch: device.dotsPerInch)
            DeviceTreePatcher.setDisplayScale(&deviceTree!, scale: device.displayScale)
            DeviceTreePatcher.setVRAM(&deviceTree!, physicalAddress: framebufferAddress, size: device.framebufferSize)
            DeviceTreePatcher.prepareNetworkUART(&deviceTree!, uart: device.networkUART)
            if !device.startsIOP { DeviceTreePatcher.hideIOP(&deviceTree!) }
            for region in DeviceTreeMemoryMap.peripheralRegions(
                in: deviceTree!,
                excluding: IOSMemoryLayout.ramPhysicalBase..<(IOSMemoryLayout.ramPhysicalBase + UInt32(ramBytes)),
                alsoExcluding: [IOSMemoryLayout.lowSRAMRange]
            ) {
                bus.addRegion(peripheralBacking(FlatPhysicalMemory(length: Int(region.size), baseAddress: region.address)))
            }
        }

        if deviceTree != nil {
            try leaveDisplayControllerRunning(on: bus, framebufferAddress: framebufferAddress, device: device)
        }
        if let bootLogo {
            let pixels = BrightonBootLogo.screen(bootLogo, width: device.panelWidth, height: device.panelHeight)
            try bus.writeBytes(pixels.withUnsafeBytes { Data($0) }, at: framebufferAddress)
        }

        var machO = machO
        KernelcachePatcher.skipBacklightSearch(&machO)
        let image = try MachOLoader.load(machO, into: bus, physicalAddressForVirtual: device.physical(fromKernelVirtual:))

        // each component on its own page after the kernel, as iBoot does;
        // `topOfKernelData` covers them all so the kernel's early allocator
        // never reuses this range. It goes straight into TTBR0 in the
        // kernel's start code, whose low 14 bits are ignored, hence the
        // 16 KB alignment
        let bootArgsAddress = align(image.highestAddressUsed, 0x1000)
        let deviceTreeAddress = align(bootArgsAddress + UInt32(BootArgsBuilder.structSize), 0x1000)
        // the RAM disk entry grows the tree, so it's added before the
        // tree's length is final; its address only depends on where the
        // tree starts, with slack for the entry itself
        let ramDiskAddress: UInt32? = ramDiskSize.map { _ in
            align(deviceTreeAddress + UInt32(deviceTree?.count ?? 0) + 0x1000 + pramSize, ramDiskAlignment)
        }
        if let ramDiskAddress, let ramDiskSize, deviceTree != nil {
            DeviceTreePatcher.addRAMDisk(&deviceTree!, physicalAddress: ramDiskAddress, size: UInt32(ramDiskSize))
            DeviceTreePatcher.disableSecureRootCheck(&deviceTree!)
            DeviceTreePatcher.enableDebugging(&deviceTree!)
            DeviceTreePatcher.markNoEffaceableStorage(&deviceTree!)
        }
        let deviceTreeLength = UInt32(deviceTree?.count ?? 0)
        let pramAddress = align(deviceTreeAddress + deviceTreeLength, 0x1000)
        if deviceTree != nil {
            DeviceTreePatcher.patchPramRegion(&deviceTree!, physicalAddress: pramAddress, size: pramSize)
        }
        var staticEnd = pramAddress + pramSize
        if let ramDiskAddress, let ramDiskSize {
            guard ramDiskAddress >= staticEnd else { throw PreparationError.insufficientRAM }
            staticEnd = ramDiskAddress + UInt32(ramDiskSize)
        }
        let topOfKernelData = align(staticEnd, 0x4000)

        // the framebuffer sits at the top of DRAM; like iBoot's display
        // carve-out, it's left out of the memory given to the kernel so the
        // VM system never hands those pages out as ordinary RAM
        let memorySize = (framebufferAddress - IOSMemoryLayout.ramPhysicalBase) & ~UInt32(0xF_FFFF)
        guard topOfKernelData < IOSMemoryLayout.ramPhysicalBase + memorySize else {
            throw PreparationError.insufficientRAM
        }

        // deviceTreeP is a kernel virtual address; everything else here is
        // physical. v_display 1 is iBoot's convention for the main LCD
        let video = BootVideoInfo(
            baseAddress: framebufferAddress,
            display: 1,
            rowBytes: device.framebufferRowBytes,
            width: UInt32(device.panelWidth),
            height: UInt32(device.panelHeight),
            depth: 32
        )
        let bootArgs = BootArgsBuilder.build(
            virtBase: device.kernelVirtualBase,
            physBase: IOSMemoryLayout.ramPhysicalBase,
            memSize: memorySize,
            topOfKernelData: topOfKernelData,
            deviceTreeP: deviceTree != nil ? device.kernelVirtual(fromPhysical: deviceTreeAddress) : 0,
            deviceTreeLength: deviceTreeLength,
            video: video,
            commandLine: bootArguments ?? (ramDiskSize != nil ? ramDiskBootArguments : ""),
            version: device.bootArgsVersion
        )
        try bus.writeBytes(bootArgs, at: bootArgsAddress)
        if let deviceTree {
            try bus.writeBytes(deviceTree, at: deviceTreeAddress)
        }

        var registers = image.initialRegisters
        registers[0] = bootArgsAddress
        return Prepared(
            initialRegisters: registers,
            bootArgsAddress: bootArgsAddress,
            deviceTreeAddress: deviceTree != nil ? deviceTreeAddress : nil,
            deviceTreeLength: Int(deviceTreeLength),
            memorySizeGivenToKernel: memorySize,
            pramAddress: pramAddress,
            pramSize: pramSize,
            ramDiskAddress: ramDiskAddress
        )
    }

    /// iBoot brings the LCD up to show the boot logo and leaves the CLCD
    /// controller running, and `AppleCLCD` refuses to load otherwise ("CLCD
    /// not initied by iBoot, driver will not load"): in its second register
    /// window (`clcd` `reg` index 1, physical `0x89200000`) it wants the
    /// enable bit, `+0x50` bit 0, and a nonzero panel size at `+0x60`,
    /// width in bits [10:0], height in bits [26:16]. This leaves exactly
    /// that state behind, for the panel's real 640x960
    ///
    /// it also leaves the display pipe showing the boot logo in layer 1,
    /// which is where AppleDisplayPipe learns the panel's size: for
    /// whichever layer `+0x1038` says is on (bit 8 layer 0, bit 9 layer
    /// 1), width and height are the layer's window end (`+0x5060`, x in
    /// bits [26:16], y in [10:0]) minus its start (`+0x5050`). Without it,
    /// every framebuffer reported a 0x0 display, and CoreAnimation,
    /// clipping every frame to that, never drew anything
    static let clcdSecondaryWindow: UInt32 = 0x8920_0000
    static let displayPipe: UInt32 = 0x8900_0000

    private static func leaveDisplayControllerRunning(on bus: SegmentedMemoryBus, framebufferAddress: UInt32, device: BrightonDevice) throws {
        let width = UInt32(device.panelWidth)
        let height = UInt32(device.panelHeight)
        if device.soc == .s5l8922 {
            let base = S5L8922XCLCD.base | 0x8000_0000
            try bus.writeWord32(0x20085, at: base)
            // 7C145 selects its default IOSurface from the globally enabled window
            try bus.writeWord32(1 << 4, at: base + 4)
            try bus.writeWord32(1, at: base + 0x1B10)
            try bus.writeWord32(0x200700, at: base + 0x20)
            try bus.writeWord32(framebufferAddress, at: base + 0x24)
            try bus.writeWord32(width, at: base + 0x28)
            try bus.writeWord32(width << 16 | height, at: base + 0x30)
            return
        }
        try bus.writeWord32(height << 16 | width, at: clcdSecondaryWindow + 0x60)
        try bus.writeWord32(1, at: clcdSecondaryWindow + 0x50)
        // Layer 1, as openiBoot's A4 clcd.c programs a window: enabled,
        // 32-bit pixels, the boot framebuffer, its stride, and the window
        try bus.writeWord32(1, at: displayPipe + 0x5040)
        try bus.writeWord32(framebufferAddress, at: displayPipe + 0x5044)
        try bus.writeWord32((device.framebufferRowBytes & ~0x3F) | 2, at: displayPipe + 0x5048)
        try bus.writeWord32(0, at: displayPipe + 0x5050)
        try bus.writeWord32(width << 16 | height, at: displayPipe + 0x5060)
        try bus.writeWord32(1 << 9, at: displayPipe + 0x1038)
    }

    private static func align(_ value: UInt32, _ alignment: UInt32) -> UInt32 {
        (value + alignment - 1) & ~(alignment - 1)
    }
}
