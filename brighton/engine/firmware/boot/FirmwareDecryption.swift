import Foundation

enum FirmwareDecryptionError: FriendlyError {
    case invalidKeyOrIVLength
    case cryptoFailed(status: Int32)

    var userMessage: String {
        "Brighton couldn't decrypt this firmware component."
    }

    var developerDetail: String {
        switch self {
        case .invalidKeyOrIVLength: return "Key must be 32 bytes (AES-256) and IV 16 bytes."
        case .cryptoFailed(let status): return "AES backend failed with status \(status)."
        }
    }
}

// img3 encryption uses aes-256-cbc whole blocks, not pkcs7 padding
// the decrypted container supplies its own meaningful length
enum FirmwareDecryption {
    static func aes256CBCDecrypt(_ ciphertext: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == 32, iv.count == 16 else {
            throw FirmwareDecryptionError.invalidKeyOrIVLength
        }
        do {
            return try BrightonAES.crypt(ciphertext, key: Array(key), iv: Array(iv), encrypt: false, cbc: true)
        } catch BrightonAESError.backend(let status) {
            throw FirmwareDecryptionError.cryptoFailed(status: status)
        }
    }
}
