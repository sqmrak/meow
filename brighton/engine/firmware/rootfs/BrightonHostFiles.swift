import Foundation
import BrightonHost

/// what the disk checks read of a file. Foundation on Windows stats with a 32-bit size and fails with
/// EOVERFLOW on a disk of 2 GiB or more, so the size comes from the host layer there
struct BrightonHostFileInfo {
    let isRegularFile: Bool
    let isSymbolicLink: Bool
    let size: Int
}

func brightonHostFileInfo(_ url: URL) throws -> BrightonHostFileInfo {
    #if os(Windows)
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
        throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: url.path])
    }
    let isSymbolicLink = (try? manager.destinationOfSymbolicLink(atPath: url.path)) != nil
    if isDirectory.boolValue { return BrightonHostFileInfo(isRegularFile: false, isSymbolicLink: isSymbolicLink, size: 0) }
    var file = 0
    var size: UInt64 = 0
    var error: UInt32 = 0
    let result = url.path.withCString { brighton_host_file_open($0, &file, &size, &error) }
    guard result == 0 else { throw brightonHostError(error) }
    brighton_host_file_close(file)
    return BrightonHostFileInfo(isRegularFile: true, isSymbolicLink: isSymbolicLink, size: Int(clamping: size))
    #else
    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    return BrightonHostFileInfo(isRegularFile: values.isRegularFile == true, isSymbolicLink: values.isSymbolicLink == true,
                                size: values.fileSize ?? 0)
    #endif
}

func brightonHostError(_ code: UInt32) -> Error {
    #if os(Windows)
    return NSError(domain: "NSWin32ErrorDomain", code: Int(code))
    #elseif os(Android)
    // the android swift sdk does not expose POSIXErrorCode
    return NSError(domain: NSPOSIXErrorDomain, code: Int(Int32(bitPattern: code)))
    #else
    return POSIXError(POSIXErrorCode(rawValue: Int32(bitPattern: code)) ?? .EIO)
    #endif
}

func brightonReplaceHostFile(_ source: URL, _ destination: URL) throws {
    var error: UInt32 = 0
    let result = source.path.withCString { from in
        destination.path.withCString { to in
            brighton_host_file_replace(from, to, &error)
        }
    }
    guard result == 0 else { throw brightonHostError(error) }
}

func brightonCreateHostDiskFile(_ url: URL) throws {
    guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
    }
    #if os(Windows)
    var error: UInt32 = 0
    let result = url.path.withCString { brighton_host_file_sparse($0, &error) }
    guard result == 0 else { throw brightonHostError(error) }
    #endif
}
