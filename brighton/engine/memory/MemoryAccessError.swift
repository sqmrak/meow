import Foundation

// failures reading or writing ios memory
enum MemoryAccessError: Error, Equatable {
    /// the address is outside any mapped region
    case unmappedAddress(UInt32)
    /// the access would read/write past the end of a mapped region
    case outOfBounds(address: UInt32, length: Int)
    /// the access width isn't naturally aligned for the requested
    /// address (relevant once MMU/strict-alignment modes are modeled)
    case misaligned(address: UInt32, width: Int)
    // data faults enter the ios abort handler; instruction fetch faults halt
    // isWrite supplies DFSR.WnR so the handler can request write access
    case translationFault(virtualAddress: UInt32, reason: TranslationFaultReason, isWrite: Bool)
}

// typed reasons avoid string scans for frequent ios page faults
enum TranslationFaultReason: Equatable {
    /// first-level descriptor is invalid (bits[1:0] == 0b00 or 0b11)
    case sectionTranslation
    /// second-level descriptor is invalid (bits[1:0] == 0b00)
    case pageTranslation
    /// DACR domain field forbids any access. `isPage` distinguishes a
    /// small/large page mapping from a section, the ios DFSR encodes
    /// the two differently
    case domainFault(isPage: Bool)
    /// AP/XN permission check rejected this specific access type
    case permissionFault(isPage: Bool)
}
