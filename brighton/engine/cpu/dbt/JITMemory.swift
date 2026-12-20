import Foundation
#if canImport(BrightonJIT)
import BrightonJIT
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

/// the memory translated code lives in: one region, allocated the first
/// time it's asked for and kept for the life of the process. On iOS it
/// comes from the attached debugger (StikDebug), each request is a round
/// trip to it, and later ones are unreliable, so there is never a second
/// allocation: the engine reclaims chunks of the same region as it fills
///
/// Code is written at `writable` and runs at `executable`; they're the
/// same memory, at one address or two depending on how it was obtained
final class JITMemory {
    let executable: UnsafeMutableRawPointer
    let writable: UnsafeMutableRawPointer
    let size: Int
    /// macOS keeps `MAP_JIT` memory either writable or executable, per
    /// thread, switched with `pthread_jit_write_protect_np`
    private let switchesWriteProtection: Bool

    /// Linux and Android hold 128 MiB, the most a 26-bit branch reaches from the runtime stubs at
    /// the start. The 64 MiB region flushed 14 times in 200 s of ios time and translated 70
    /// percent of its blocks a second time.
    /// `BRIGHTON_JIT_REGION_MB` picks 16 to 128 MiB for measurements
    #if os(Linux) || os(Android)
    static let regionSize: Int = {
        let megabytes = ProcessInfo.processInfo.environment["BRIGHTON_JIT_REGION_MB"].flatMap { Int($0) } ?? 128
        return min(max(megabytes, 16), 128) << 20
    }()
    #elseif arch(x86_64)
    /// x86-64 code is two to three times the size of the arm64 the 64 MiB were picked for: 64 MiB evicted tens of
    /// thousands of blocks a second while apps started. Its jumps reach 2 GiB, 256 MiB is set aside
    /// `BRIGHTON_JIT_REGION_MB` picks 16 to 1024 MiB for measurements
    static let regionSize: Int = {
        let megabytes = ProcessInfo.processInfo.environment["BRIGHTON_JIT_REGION_MB"].flatMap { Int($0) } ?? 256
        return min(max(megabytes, 16), 1024) << 20
    }()
    #else
    static let regionSize = 64 << 20
    #endif

    /// nil when this process can't run generated code (on iOS, when no
    /// debugger has prepared memory for it)
    static let shared: JITMemory? = allocate()

    /// errno of the refused allocation, for the session to report: stderr of an Android app is discarded
    private(set) static var unavailableErrno: Int32 = 0

    private init(executable: UnsafeMutableRawPointer, writable: UnsafeMutableRawPointer, size: Int, switchesWriteProtection: Bool) {
        self.executable = executable
        self.writable = writable
        self.size = size
        self.switchesWriteProtection = switchesWriteProtection
    }

    private static func allocate() -> JITMemory? {
        #if !arch(arm64) && !arch(x86_64)
        // translated code is arm64 or x86-64
        return nil
        #elseif os(macOS)
        guard let region = mmap(nil, regionSize, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0),
              region != MAP_FAILED else { return nil }
        return JITMemory(executable: region, writable: region, size: regionSize, switchesWriteProtection: true)
        #elseif os(iOS) || os(Linux) || os(Android)
        var writable: UnsafeMutableRawPointer?
        var mode = BrightonJITModeNone
        guard let executable = brighton_jit_allocate(regionSize, &writable, &mode), let writable else {
            unavailableErrno = errno
            return nil
        }
        return JITMemory(executable: executable, writable: writable, size: regionSize, switchesWriteProtection: false)
        #elseif os(Windows)
        // a writable and an executable view of one section
        var writable: UnsafeMutableRawPointer?
        var mode = BrightonJITModeNone
        guard let executable = brighton_jit_allocate(regionSize, &writable, &mode), let writable else { return nil }
        return JITMemory(executable: executable, writable: writable, size: regionSize, switchesWriteProtection: false)
        #else
        return nil
        #endif
    }

    /// Makes the region writable on this thread, for `body`, then
    /// executable again, with the instruction cache made coherent for the
    /// bytes at `offset..<offset + length`
    func write(at offset: Int, length: Int, _ body: (UnsafeMutableRawPointer) -> Void) {
        #if os(macOS)
        if switchesWriteProtection { pthread_jit_write_protect_np(0) }
        #endif
        precondition(offset >= 0 && length >= 0 && offset <= size && length <= size - offset)
        body(writable + offset)
        #if os(macOS)
        if switchesWriteProtection { pthread_jit_write_protect_np(1) }
        #endif
        brighton_jit_invalidate(executable + offset, writable + offset, length)
    }
}
