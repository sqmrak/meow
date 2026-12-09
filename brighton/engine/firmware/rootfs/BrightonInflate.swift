import Foundation
#if canImport(BrightonCompression)
import BrightonCompression
#endif

enum BrightonInflate {
    static func raw(_ bytes: [UInt8], expected: Int) throws -> [UInt8] {
        guard expected > 0, expected <= 128 << 20 else { throw HFSPlusError.corrupt("invalid inflated block size") }
        var output = [UInt8](repeating: 0, count: expected)
        let status = bytes.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { out in
                brighton_inflate_raw(input.baseAddress, input.count, out.baseAddress, out.count)
            }
        }
        guard status == 0 else { throw HFSPlusError.corrupt("deflate block is malformed or has the wrong size") }
        return output
    }
}
