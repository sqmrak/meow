import Foundation

// DRAM starts at 0x40000000, while 0x80000000 contains peripheral windows
// the kernel maps DRAM linearly from virtual 0x80000000
enum IOSMemoryLayout {
    static let lowSRAMBase: UInt32 = 0
    static let lowSRAMSize = 0x0010_0000
    static var lowSRAMRange: Range<UInt32> { lowSRAMBase..<(lowSRAMBase &+ UInt32(lowSRAMSize)) }

    static let ramPhysicalBase: UInt32 = 0x4000_0000
    static let ramSize = 1024 * 1024 * 1024
    static let kernelVirtualBase: UInt32 = 0x8000_0000

    // synthetic kernels use a disk outside DRAM to preserve their page budget
    // the kernel memory device can reach it through bcopy_phys
    static let externalDiskBase: UInt32 = 0xC000_0000
    static let externalDiskLimit = 1 << 30

    enum ConfigurationError: LocalizedError {
        case invalidRAMSize
        case kernelAddressOverflow
        var errorDescription: String? {
            switch self {
            case .invalidRAMSize: return "ios RAM must be 256, 512, 768 or 1024 MiB"
            case .kernelAddressOverflow: return "ios RAM exceeds the kernel virtual address range"
            }
        }
    }

    static func validateRAMSize(_ bytes: Int, kernelVirtualBase: UInt32 = IOSMemoryLayout.kernelVirtualBase) throws {
        // physical 0x80000000 starts the a4 peripheral windows
        guard bytes >= 256 << 20, bytes <= ramSize, bytes % (256 << 20) == 0 else {
            throw ConfigurationError.invalidRAMSize
        }
        // 7C145 starts at 0xc0000000, a 1 GiB linear map wraps its kernel pointers
        guard UInt64(kernelVirtualBase) + UInt64(bytes) <= UInt64(UInt32.max) else {
            throw ConfigurationError.kernelAddressOverflow
        }
    }

    static func framebufferAddress(ramBytes: Int, device: BrightonDevice) -> UInt32 {
        ramPhysicalBase + UInt32(ramBytes) - device.framebufferSize
    }

    static var ramPhysicalRange: Range<UInt32> {
        ramPhysicalBase..<(ramPhysicalBase &+ UInt32(ramSize))
    }

    // translate through the kernel linear map
    static func physical(fromKernelVirtual address: UInt32) -> UInt32 {
        address &- kernelVirtualBase &+ ramPhysicalBase
    }

    // translate through the kernel linear map
    static func kernelVirtual(fromPhysical address: UInt32) -> UInt32 {
        address &- ramPhysicalBase &+ kernelVirtualBase
    }
}
