import Foundation
#if canImport(BrightonCrypto)
import BrightonCrypto
#endif

enum BrightonHash {
    static func sha1(_ bytes: [UInt8]) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 20)
        let status = bytes.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { out in
                brighton_sha1(input.baseAddress, input.count, out.baseAddress, out.count)
            }
        }
        guard status == 0 else { throw BrightonAESError.backend(status: status) }
        return output
    }
    static func hmacSHA1(_ bytes: [UInt8], key: [UInt8]) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 20)
        let status = bytes.withUnsafeBufferPointer { input in
            key.withUnsafeBufferPointer { secret in
                output.withUnsafeMutableBufferPointer { out in
                    brighton_hmac_sha1(input.baseAddress, input.count, secret.baseAddress, secret.count, out.baseAddress, out.count)
                }
            }
        }
        guard status == 0 else { throw BrightonAESError.backend(status: status) }
        return output
    }
}
