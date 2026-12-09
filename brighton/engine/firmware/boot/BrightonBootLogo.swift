import Foundation

enum BrightonBootLogoError: Error {
    case notIBootImage
    case unsupported(String)
    case checksumMismatch
}

/// the logo iBoot draws before the kernel starts. brighton runs no iBoot,
/// so ios preparation copies the firmware's encrypted
/// `applelogo@2x.s5l8930x.img3` into the root filesystem unchanged, and
/// each boot decodes it and draws it into the boot framebuffer the way
/// iBoot leaves it: centered, on black
enum BrightonBootLogo {
    static let path = "/usr/standalone/firmware/applelogo@2x.s5l8930x.img3"

    /// grey and inverted alpha per pixel, as the iBootIm `grey` format
    /// stores them: 0 alpha byte is opaque
    struct Image: Equatable {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    private static let headerSize = 0x40
    private static let maximumSide = 960

    /// the img3 as the ipsw ships it
    static func decode(img3: Data, key: ReferenceFirmwareKeys.ComponentKey) throws -> Image {
        let container = try IMG3Container(data: img3)
        let plain = container.isEncrypted
            ? try FirmwareDecryption.aes256CBCDecrypt(container.payload, key: key.key, iv: key.iv)
            : container.payload
        let length = Int(container.declaredDataLength)
        guard length <= plain.count else { throw BrightonBootLogoError.notIBootImage }
        return try decode(iBootImage: [UInt8](plain.prefix(length)))
    }

    /// iBootIm: magic, adler-32 of everything after it, compression and
    /// format tags stored byte reversed, width and height, then lzss data
    /// at 0x40
    static func decode(iBootImage bytes: [UInt8]) throws -> Image {
        guard bytes.count > headerSize, bytes.starts(with: Array("iBootIm\0".utf8)) else {
            throw BrightonBootLogoError.notIBootImage
        }
        func word(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
        }
        func tag(_ offset: Int) -> String { String(decoding: bytes[offset..<offset + 4].reversed(), as: UTF8.self) }
        guard Adler32.checksum(of: Array(bytes[12...])) == word(8) else { throw BrightonBootLogoError.checksumMismatch }
        guard tag(12) == "lzss" else { throw BrightonBootLogoError.unsupported("compression " + tag(12)) }
        guard tag(16) == "grey" else { throw BrightonBootLogoError.unsupported("format " + tag(16)) }
        let width = Int(bytes[20]) | Int(bytes[21]) << 8
        let height = Int(bytes[22]) | Int(bytes[23]) << 8
        guard width > 0, height > 0, width <= maximumSide, height <= maximumSide else {
            throw BrightonBootLogoError.unsupported("size \(width)x\(height)")
        }
        let pixels = AppleLZSS.decode(Array(bytes[headerSize...]), expectedOutputLength: width * height * 2)
        guard pixels.count == width * height * 2 else { throw BrightonBootLogoError.notIBootImage }
        return Image(width: width, height: height, pixels: pixels)
    }

    /// the logo on a prepared ios disk. disks prepared before recipe 15
    /// have none, and boot with a black screen as before
    static func load(rootFilesystem: URL, key: ReferenceFirmwareKeys.ComponentKey) throws -> Image? {
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: rootFilesystem)))
        guard builder.index(of: path) != nil else { return nil }
        return try decode(img3: Data(builder.contents(of: path)), key: key)
    }

    /// bgra8 pixels of a black screen with the logo centered
    static func screen(_ image: Image, width: Int, height: Int) -> [UInt32] {
        var output = [UInt32](repeating: 0xFF00_0000, count: width * height)
        let left = (width - image.width) / 2, top = (height - image.height) / 2
        for y in 0..<image.height where top + y >= 0 && top + y < height {
            for x in 0..<image.width where left + x >= 0 && left + x < width {
                let grey = UInt32(image.pixels[(y * image.width + x) * 2])
                let alpha = 255 - UInt32(image.pixels[(y * image.width + x) * 2 + 1])
                let value = grey * alpha / 255
                output[(top + y) * width + left + x] = 0xFF00_0000 | value << 16 | value << 8 | value
            }
        }
        return output
    }
}
