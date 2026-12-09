import Foundation
import BrightonHost
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

/// a contiguous, bounds-checked block of ios physical memory
///
/// Backed by an anonymous memory reservation rather than a Swift array:
/// pages the ios never touches cost the host nothing, the base pointer
/// is stable for the object's lifetime (the JIT's fast path holds it), and
/// `mapFile(_:at:shared:)` can map file-backed pages into ios DRAM without
/// reading the whole file into host memory up front
final class FlatPhysicalMemory: MemoryBus {
    static var hostPageSize: Int { brighton_host_page_size() }
    var window: (first: UInt32, count: UInt64)? { (baseAddress, UInt64(length)) }
    let baseAddress: UInt32
    let length: Int
    private let pointer: UnsafeMutableRawPointer
    #if os(Windows)
    private var disk: BrightonHostDisk?
    #else
    private struct SharedFileMapping {
        let url: URL
        let descriptor: Int32
        let offset: Int
        let length: Int
    }
    private let mappingsLock = NSLock()
    private var sharedFileMappings: [SharedFileMapping] = []
    #endif

    convenience init(length: Int, baseAddress: UInt32 = 0) {
        do { try self.init(reserving: length, baseAddress: baseAddress) }
        catch { preconditionFailure("\(error)") }
    }

    struct ReservationError: LocalizedError {
        let bytes: Int
        let code: UInt32
        var errorDescription: String? { "couldn't reserve \(bytes) bytes of ios memory: \(brightonHostError(code))" }
    }

    init(reserving length: Int, baseAddress: UInt32 = 0) throws {
        precondition(length > 0, "Memory region must have a nonzero length")
        self.baseAddress = baseAddress
        self.length = length
        var error: UInt32 = 0
        guard let mapped = brighton_host_memory_allocate(length, &error) else {
            throw ReservationError(bytes: length, code: error)
        }
        self.pointer = mapped
    }

    deinit {
        #if os(Windows)
        if var disk { brighton_host_disk_close(&disk) }
        else { brighton_host_memory_release(pointer, length) }
        #else
        brighton_host_memory_release(pointer, length)
        for mapping in sharedFileMappings { close(mapping.descriptor) }
        #endif
    }

    #if os(Windows)
    init(mappingDisk url: URL, baseAddress: UInt32, shared: Bool) throws {
        var disk = BrightonHostDisk()
        var error: UInt32 = 0
        let result = url.path.withCString { brighton_host_disk_open($0, shared, &disk, &error) }
        if result == BRIGHTON_HOST_DISK_INVALID {
            throw HFSPlusError.unsupported("mapped disk must be a sector-aligned regular file")
        }
        guard result == BRIGHTON_HOST_DISK_OK else { throw brightonHostError(error) }
        self.baseAddress = baseAddress
        let page = Self.hostPageSize
        self.length = (disk.size + page - 1) / page * page
        self.pointer = disk.bytes
        self.disk = disk
    }

    func flushSharedFileMappings() throws {
        guard var disk else { return }
        var error: UInt32 = 0
        if brighton_host_disk_flush(&disk, &error) != BRIGHTON_HOST_DISK_OK {
            throw brightonHostError(error)
        }
    }
    #else
    enum MapFileError: Error {
        case misaligned(address: UInt32)
        case outOfRange(address: UInt32, length: Int)
        case cannotOpen(path: String, errno: Int32)
        case mapFailed(errno: Int32)
        case flushFailed(path: String, errno: Int32)
    }

    /// Maps `url` over ios memory at `address`, private by default.
    /// Private mappings keep ios writes in memory; shared mappings write
    /// them to the backing file so they can survive process exit. `address`
    /// must sit on a host page boundary within this region. Returns the
    /// number of bytes mapped (the file's size)
    @discardableResult
    func mapFile(_ url: URL, at address: UInt32, shared: Bool = false) throws -> Int {
        let pageSize = Self.hostPageSize
        guard address >= baseAddress, Int(address - baseAddress) % pageSize == 0 else {
            throw MapFileError.misaligned(address: address)
        }
        let fd = open(url.path, shared ? O_RDWR : O_RDONLY)
        guard fd >= 0 else { throw MapFileError.cannotOpen(path: url.path, errno: errno) }
        var retainDescriptor = false
        defer { if !retainDescriptor { close(fd) } }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw MapFileError.cannotOpen(path: url.path, errno: errno) }
        let size = Int(info.st_size)
        let offset = Int(address - baseAddress)
        guard size > 0, offset + size <= length else { throw MapFileError.outOfRange(address: address, length: size) }
        let target = pointer + offset
        let mapped: UnsafeMutableRawPointer? = mmap(target, size, PROT_READ | PROT_WRITE, (shared ? MAP_SHARED : MAP_PRIVATE) | MAP_FIXED, fd, 0)
        guard mapped == target else {
            throw MapFileError.mapFailed(errno: errno)
        }
        if shared {
            mappingsLock.lock()
            sharedFileMappings.append(SharedFileMapping(url: url, descriptor: fd, offset: offset, length: size))
            retainDescriptor = true
            mappingsLock.unlock()
        }
        return size
    }

    /// Synchronously commits ios writes in every shared file mapping to
    /// its backing file. Call after the emulation thread has stopped so a
    /// normal power-off cannot leave dirty ios-disk pages pending in the
    /// host's page cache
    func flushSharedFileMappings() throws {
        mappingsLock.lock()
        let mappings = sharedFileMappings
        mappingsLock.unlock()

        for mapping in mappings {
            let address = pointer + mapping.offset
            guard msync(address, mapping.length, MS_SYNC) == 0 else {
                let flushError = errno
                throw MapFileError.flushFailed(path: mapping.url.path, errno: flushError)
            }
            let result = fsync(mapping.descriptor)
            let syncError = errno
            guard result == 0 else {
                throw MapFileError.flushFailed(path: mapping.url.path, errno: syncError)
            }
        }
    }
    #endif

    func fastPathRegion(for address: UInt32) -> (pointer: UnsafeMutableRawPointer, regionBaseAddress: UInt32, regionLength: Int)? {
        guard address >= baseAddress, UInt64(address - baseAddress) < UInt64(length) else {
            return nil
        }
        return (pointer, baseAddress, length)
    }

    func readByte(at address: UInt32) throws -> UInt8 {
        pointer.load(fromByteOffset: try offset(for: address, width: 1), as: UInt8.self)
    }

    func readWord16(at address: UInt32) throws -> UInt16 {
        UInt16(littleEndian: pointer.loadUnaligned(fromByteOffset: try offset(for: address, width: 2), as: UInt16.self))
    }

    func readWord32(at address: UInt32) throws -> UInt32 {
        UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: try offset(for: address, width: 4), as: UInt32.self))
    }

    func writeByte(_ value: UInt8, at address: UInt32) throws {
        pointer.storeBytes(of: value, toByteOffset: try offset(for: address, width: 1), as: UInt8.self)
    }

    func writeWord16(_ value: UInt16, at address: UInt32) throws {
        pointer.storeBytes(of: value.littleEndian, toByteOffset: try offset(for: address, width: 2), as: UInt16.self)
    }

    func writeWord32(_ value: UInt32, at address: UInt32) throws {
        pointer.storeBytes(of: value.littleEndian, toByteOffset: try offset(for: address, width: 4), as: UInt32.self)
    }

    func writeBytes(_ bytes: Data, at address: UInt32) throws {
        guard !bytes.isEmpty else { return }
        let index = try offset(for: address, width: bytes.count)
        bytes.withUnsafeBytes { source in
            (pointer + index).copyMemory(from: source.baseAddress!, byteCount: bytes.count)
        }
    }

    func readBytes(_ count: Int, at address: UInt32) throws -> Data {
        guard count > 0 else { return Data() }
        let index = try offset(for: address, width: count)
        return Data(bytes: pointer + index, count: count)
    }

    /// Translates a ios address to a byte offset, or throws. Uses
    /// 64-bit arithmetic throughout so an address/width near `UInt32.max`
    /// can't wrap around and defeat the bounds check
    private func offset(for address: UInt32, width: Int) throws -> Int {
        guard address >= baseAddress else {
            throw MemoryAccessError.unmappedAddress(address)
        }
        let relative = UInt64(address - baseAddress)
        guard relative < UInt64(length) else {
            throw MemoryAccessError.unmappedAddress(address)
        }
        guard relative + UInt64(width) <= UInt64(length) else {
            throw MemoryAccessError.outOfBounds(address: address, length: width)
        }
        return Int(relative)
    }
}
