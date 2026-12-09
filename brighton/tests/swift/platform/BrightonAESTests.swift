import XCTest
#if canImport(BrightonCrypto)
import BrightonCrypto
#endif
@testable import BrightonEngine

final class BrightonAESTests: XCTestCase {
    private func bytes(_ hex: String) -> [UInt8] {
        let characters = Array(hex)
        return stride(from: 0, to: characters.count, by: 2).map {
            UInt8(String(characters[$0...$0 + 1]), radix: 16)!
        }
    }

    func testNISTVectorsForEveryKeySizeAndMode() throws {
        let input = Data(bytes("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51"))
        let iv = bytes("000102030405060708090a0b0c0d0e0f")
        let vectors = [
            ("2b7e151628aed2a6abf7158809cf4f3c", "3ad77bb40d7a3660a89ecaf32466ef97f5d3d58503b9699de785895a96fdbaaf", "7649abac8119b246cee98e9b12e9197d5086cb9b507219ee95db113a917678b2"),
            ("8e73b0f7da0e6452c810f32b809079e562f8ead2522c6b7b", "bd334f1d6e45f25ff712a214571fa5cc974104846d0ad3ad7734ecb3ecee4eef", "4f021db243bc633d7178183a9fa071e8b4d9ada9ad7dedf4e5e738763f69145a"),
            ("603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4", "f3eed1bdb5d2a03c064b5a7e3db181f8591ccb10d410ed26dc5ba74a31362870", "f58c4c04d6e5f1ba779eabfb5f7bfbd69cfc4e967edb808d679f777bc6702c7d")
        ]
        for (keyHex, ecbHex, cbcHex) in vectors {
            let key = bytes(keyHex)
            for (cbc, expectedHex) in [(false, ecbHex), (true, cbcHex)] {
                let expected = Data(bytes(expectedHex))
                XCTAssertEqual(try BrightonAES.crypt(input, key: key, iv: iv, encrypt: true, cbc: cbc), expected)
                XCTAssertEqual(try BrightonAES.crypt(expected, key: key, iv: iv, encrypt: false, cbc: cbc), input)
            }
        }
    }

    func testInvalidLengthsThrowInsteadOfReturningPlaintext() {
        let key = [UInt8](repeating: 0, count: 16)
        let iv = [UInt8](repeating: 0, count: 16)
        XCTAssertThrowsError(try BrightonAES.crypt(Data(count: 17), key: key, iv: iv, encrypt: true, cbc: true))
        XCTAssertThrowsError(try BrightonAES.crypt(Data(count: 16), key: [0], iv: iv, encrypt: true, cbc: true))
        XCTAssertThrowsError(try BrightonAES.crypt(Data(count: 16), key: key, iv: [0], encrypt: true, cbc: true))
    }

    func testEmptyInputAndDeviceTrailingBytes() throws {
        let key = [UInt8](repeating: 0, count: 16)
        let iv = [UInt8](repeating: 0, count: 16)
        XCTAssertEqual(try BrightonAES.crypt(Data(), key: key, iv: iv, encrypt: true, cbc: true), Data())
        let data = Data(repeating: 0, count: 16) + Data([0xAB, 0xCD])
        let encrypted = try S5L8930XCDMA.aes(data, key: key, iv: iv, encrypt: true, cbc: true)
        XCTAssertEqual(encrypted.suffix(2), Data([0xAB, 0xCD]))
        XCTAssertEqual(try S5L8930XCDMA.aes(encrypted, key: key, iv: iv, encrypt: false, cbc: true), data)
    }

    #if canImport(BrightonCrypto)
    func testCBackendRejectsSmallOutputBeforeWriting() {
        var output = [UInt8](repeating: 0xAB, count: 15)
        let key = [UInt8](repeating: 0, count: 16)
        let status = key.withUnsafeBufferPointer { keyBytes in
            output.withUnsafeMutableBufferPointer { target in
                brighton_aes_crypt(nil, 16, keyBytes.baseAddress, 16, nil, 0, 1, 0,
                    target.baseAddress, target.count)
            }
        }
        XCTAssertEqual(status, BRIGHTON_AES_CAPACITY)
        XCTAssertEqual(output, [UInt8](repeating: 0xAB, count: 15))
    }
    #endif
}
