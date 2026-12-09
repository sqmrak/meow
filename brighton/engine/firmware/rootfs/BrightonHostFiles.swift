import Foundation
import BrightonHost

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
