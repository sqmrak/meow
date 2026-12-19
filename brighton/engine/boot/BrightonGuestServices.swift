import Foundation

// firmware adapters own guest ABIs, devices own hardware descriptions
struct BrightonGuestServices: Equatable {
    enum Firmware { case ios3, ios5, ios6 }
    let firmware: Firmware

    /// the EAGL gli entry points are served by the host driver
    var hooksEAGL: Bool { true }
    var ios5: Bool { firmware == .ios5 }
    var supportedOptions: UInt32 { BrightonDiskOptions.all }
    var defaultOptions: UInt32 { supportedOptions }
    var maximumDiskBytes: UInt64 { BrightonBlockDisk.maximumBytes }

    func validate(_ flags: UInt32) throws {
        guard flags & ~supportedOptions == 0 else {
            throw HFSPlusError.unsupported("guest firmware does not support preparation flags \(flags & ~supportedOptions)")
        }
    }

    func installHooks(on cpu: ARMv7CPU, slide: UInt32, call: BrightonIOSCall, network: BrightonWiFiBridge,
                      vibrate: @escaping (BrightonVibration) -> Void,
                      screen: @escaping (Int, Int) -> [UInt8]? = { _, _ in nil },
                      report: @escaping (String) -> Void) {
        switch firmware {
        case .ios3:
            report("iPhone OS 3.1.1 uses host GLES, USB, TV-out and vibration are unavailable")
        case .ios5:
            BrightonIOS5WiFi.install(on: cpu, slide: slide, iosCall: call, bridge: network, report: report)
        case .ios6:
            BrightonIOSHaptics.install(on: cpu, slide: slide, emit: vibrate, report: report)
            BrightonIOSWiFi.install(on: cpu, slide: slide, report: report)
            BrightonIOSSymbols.install(on: cpu, slide: slide, iosCall: call, report: report)
            #if os(Windows) && arch(x86_64)
            BrightonIOSVideoToolbox.install(on: cpu, slide: slide, iosCall: call, screen: screen, report: report)
            #endif
        }
    }

    func installAdditions(in builder: RootFilesystemBuilder, cydia: URL, options: BrightonDiskOptions?) throws {
        let flags = options?.flags ?? defaultOptions
        try validate(flags)
        let network = flags & BrightonDiskOptions.network != 0
        let packages = flags & BrightonDiskOptions.cydia != 0
        if packages {
            if ios5 { try RootFilesystemRecipe.makeRoomForCydiaIOS5(in: builder, capacity: options?.bytes ?? builder.volumeBytes) }
            try BrightonCydiaBootstrap.install(from: cydia, into: builder,
                certificates: flags & BrightonDiskOptions.certificates != 0, firmware: firmware)
        } else if flags & BrightonDiskOptions.certificates != 0 {
            try BrightonCydiaBootstrap.installTrust(in: builder, firmware: firmware)
        }
        if network { try BrightonSSHBootstrap.install(in: builder, firmware: firmware) }
        // package scripts also use the control program locally to register applications
        if packages { try BrightonCtlBootstrap.install(in: builder, firmware: firmware) }
    }
}
