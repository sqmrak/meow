import Foundation

/// guest hardware descriptions, including the kernel map and panel
public struct BrightonDevice: Equatable {
    enum SoC { case a4, s5l8922 }
    public let identifier: String
    let soc: SoC
    let board: String
    let services: BrightonGuestServices
    /// portrait panel size in pixels, which is also the boot framebuffer
    let panelWidth: Int
    let panelHeight: Int
    /// the panel's dots per inch, for `/arm-io/clcd` `dot-pitch`
    let dotsPerInch: UInt32
    /// pixels per point, for `/chosen` `display-scale`
    let displayScale: UInt32
    /// the `uart` node whose `debug` child the ios opens as `/dev/uart.debug`: uart2 on the
    /// iPod touch 4 and uart1 on the iPad, where uart2 is the cellular modem
    let networkUART: Int

    /// whether the kernel may start the ARM7 coprocessor (`iop`), which nothing here runs. The iOS 6.1.6
    /// EmbeddedIOP kext logs a coprocessor that never answers. The iOS 5.1.1 one panics at its
    /// startup ping ("startup ping failed") and again when the coprocessor's watchdog stays quiet
    /// ("watchdog panic"). 7C145 also panics on the missing ARM7 response, so both trees leave it unmatched
    let startsIOP: Bool

    /// whether `spi0` carries a NOR flash. The iPad keeps its effaceable lockers there, which the iOS 5.1.1
    /// keybag needs; the iPod touch 4 has none
    let hasNORFlash: Bool

    var kernelVirtualBase: UInt32 { services.firmware == .ios3 ? 0xC000_0000 : IOSMemoryLayout.kernelVirtualBase }
    var bootArgsVersion: UInt16 { services.firmware == .ios3 ? 2 : 3 }
    var preferredRAMBytes: Int { soc == .s5l8922 ? 256 << 20 : IOSMemoryLayout.ramSize }
    var buttonPins: (menu: Int, hold: Int, up: Int, down: Int) {
        soc == .s5l8922 ? (182, 183, 176, 177) : (0, 1, 2, 3)
    }
    var touchPins: (reset: Int, select: Int, interrupt: Int) {
        soc == .s5l8922 ? (161, 152, 180) : (20, 49, 21)
    }

    func physical(fromKernelVirtual address: UInt32) -> UInt32 {
        address &- kernelVirtualBase &+ IOSMemoryLayout.ramPhysicalBase
    }

    func kernelVirtual(fromPhysical address: UInt32) -> UInt32 {
        address &- IOSMemoryLayout.ramPhysicalBase &+ kernelVirtualBase
    }

    var framebufferRowBytes: UInt32 { UInt32(panelWidth * 4) }
    var framebufferSize: UInt32 { framebufferRowBytes * UInt32(panelHeight) }

    /// the iPod touch 4 panel is 640 x 960. `BRIGHTON_PANEL_HEIGHT=1136` gives it the 4-inch 640 x 1136 of the
    /// iPhone 5 instead, the size iOS 6 lays out its taller screens for
    static let iPodTouch4PanelHeight: Int = {
        ProcessInfo.processInfo.environment["BRIGHTON_PANEL_HEIGHT"] == "1136" ? 1136 : 960
    }()
    public static let iPodTouch4 = BrightonDevice(identifier: "iPod4,1", soc: .a4, board: "N81AP", services: BrightonGuestServices(firmware: .ios6), panelWidth: 640, panelHeight: iPodTouch4PanelHeight,
                                           dotsPerInch: 326, displayScale: 2, networkUART: 2, startsIOP: true, hasNORFlash: false)
    public static let iPad1 = BrightonDevice(identifier: "iPad1,1", soc: .a4, board: "K48AP", services: BrightonGuestServices(firmware: .ios5), panelWidth: 768, panelHeight: 1024,
                                      dotsPerInch: 132, displayScale: 1, networkUART: 1, startsIOP: false, hasNORFlash: true)
    public static let iPodTouch3 = BrightonDevice(identifier: "iPod3,1", soc: .s5l8922, board: "N18AP", services: BrightonGuestServices(firmware: .ios3), panelWidth: 320, panelHeight: 480,
                                           dotsPerInch: 163, displayScale: 1, networkUART: 0, startsIOP: false, hasNORFlash: false)
    public static let all = [iPodTouch4, iPad1, iPodTouch3]

    /// the device a device tree describes, by its root `model` property
    static func identify(deviceTree: Data) -> BrightonDevice? {
        guard let model = DeviceTreePatcher.rootModel(in: deviceTree) else { return nil }
        return all.first { $0.identifier == model }
    }
}
