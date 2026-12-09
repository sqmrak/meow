import Foundation
#if canImport(BrightonCrypto)
import BrightonCrypto
#endif

enum BrightonAESError: Error {
    case backend(status: Int32)
}

enum BrightonAES {
    static func crypt(_ input: Data, key: [UInt8], iv: [UInt8], encrypt: Bool, cbc: Bool) throws -> Data {
        var output = Data(count: input.count)
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { source in
                key.withUnsafeBufferPointer { keyBuffer in
                    iv.withUnsafeBufferPointer { ivBuffer in
                        brighton_aes_crypt(source.bindMemory(to: UInt8.self).baseAddress, input.count,
                            keyBuffer.baseAddress, keyBuffer.count, ivBuffer.baseAddress, ivBuffer.count,
                            encrypt ? 1 : 0, cbc ? 1 : 0,
                            out.bindMemory(to: UInt8.self).baseAddress, out.count)
                    }
                }
            }
        }
        guard status == BRIGHTON_AES_OK else { throw BrightonAESError.backend(status: Int32(status.rawValue)) }
        return output
    }
}
