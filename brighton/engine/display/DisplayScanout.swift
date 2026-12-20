import Foundation

/// What the A4's display pipe is actually showing: the layers the kernel's
/// AppleCLCD/AppleDisplayPipe programmed, read through the display DART
/// the way the hardware fetches them, composited into one BGRA8 frame
///
/// Until a layer is enabled this falls back to `bootFramebuffer`, the
/// static framebuffer `boot_args.Video` points at; until the kernel sets
/// up the DART, layer addresses (iBoot's boot logo layer) are physical
///
/// Layer registers, from openiBoot's A4 `clcd.c` (which programs the same
/// pipe) and the kernel's own writes: layer `n` at pipe `+0x4040 + n *
/// 0x1000`, control `+0x0` (bit 0 enable, bits 11:8 format: 0 32-bit
/// BGRA, 4 RGB565), buffer device address `+0x4`, stride `+0x8` (bytes,
/// low bits flags), size `+0x20` (`width << 16 | height`)
///
/// while the CLCD itself is disabled (`+0x50` bit 0 clear, AppleCLCD
/// powers the panel down that way when the device sleeps) the screen is
/// dark, whatever the layers still hold
final class DisplayScanout: FramebufferSource {
    static let pipeBase: UInt32 = 0x8900_0000
    static let clcdControl: UInt32 = 0x8920_0050
    static let layerOffsets: [UInt32] = [0x4040, 0x5040]
    /// `mapper-clcd` is DART stream 0
    static let clcdStream = 0

    struct Layer: Equatable {
        let control: UInt32
        let address: UInt32
        let stride: Int
        let width: Int
        let height: Int
        var enabled: Bool { control & 1 != 0 && address != 0 && width > 0 && height > 0 }
        var bytesPerPixel: Int { (control >> 8) & 0xF == 4 ? 2 : 4 }
    }

    private let memory: MemoryBus
    private let dart: S5L8930XDART
    private let h2pDART: S5L8922XDART?
    private let bootFramebuffer: FramebufferSource
    private let m2: Bool
    private var bootPixels: Data?
    private var bootFinished = false
    private let bootLock = NSLock()
    let pixelWidth: Int
    let pixelHeight: Int

    init(memory: MemoryBus, dart: S5L8930XDART, bootFramebuffer: FramebufferSource, device: BrightonDevice = .iPodTouch4, h2pDART: S5L8922XDART? = nil) {
        self.memory = memory
        self.dart = dart
        self.h2pDART = h2pDART
        self.bootFramebuffer = bootFramebuffer
        m2 = device.soc == .s5l8922
        pixelWidth = bootFramebuffer.pixelWidth
        pixelHeight = bootFramebuffer.pixelHeight
        if let boot = bootFramebuffer as? IOSFramebuffer {
            bootPixels = try? memory.readBytes(pixelWidth * pixelHeight * 4, at: boot.baseAddress)
        }
    }

    func layer(_ index: Int) -> Layer {
        if m2 {
            guard (0..<2).contains(index) else { return Layer(control: 0, address: 0, stride: 0, width: 0, height: 0) }
            let controller = S5L8922XCLCD.base | 0x8000_0000
            let enabled = ((try? memory.readWord32(at: controller + 4)) ?? 0) & (1 << (4 + index)) != 0
            let base = controller + 0x20 + UInt32(index) * 0x20
            let word = { (offset: UInt32) in (try? self.memory.readWord32(at: base + offset)) ?? 0 }
            let control = word(0), size = word(0x10)
            let bytesPerPixel = (control >> 8) & 0xF == 4 ? 2 : 4
            return Layer(control: enabled ? control | 1 : control & ~1, address: word(4), stride: Int(word(8)) * bytesPerPixel,
                         width: Int(size >> 16), height: Int(size & 0xFFFF))
        }
        let base = Self.pipeBase + Self.layerOffsets[index]
        let word = { (offset: UInt32) in (try? self.memory.readWord32(at: base + offset)) ?? 0 }
        let size = word(0x20)
        return Layer(control: word(0), address: word(4), stride: Int(word(8) & ~0x3F), width: Int(size >> 16), height: Int(size & 0xFFFF))
    }

    var activeLayers: [Layer] { Self.layerOffsets.indices.map(layer).filter(\.enabled) }

    /// ios can reuse the boot framebuffer for its normal interface
    /// once replaced, the boot console must stay hidden through sleep and wake
    var showsBootScreen: Bool {
        bootLock.lock()
        defer { bootLock.unlock() }
        guard !bootFinished, isLit, let boot = (bootFramebuffer as? IOSFramebuffer)?.baseAddress else { return false }
        let translated = dart.hasSegments(stream: Self.clcdStream)
        let bootLayers = activeLayers.allSatisfy { layer in
            physicalAddress(layer.address, translated: translated) == boot
        }
        let unchanged = bootPixels.map { original in
            if let region = memory.fastPathRegion(for: boot), boot >= region.regionBaseAddress {
                let offset = Int(boot - region.regionBaseAddress)
                if offset <= region.regionLength, original.count <= region.regionLength - offset {
                    return original.withUnsafeBytes { bytes in
                        guard let expected = bytes.baseAddress else { return false }
                        return memcmp(region.pointer + offset, expected, bytes.count) == 0
                    }
                }
            }
            return (try? memory.readBytes(original.count, at: boot)) == original
        } ?? false
        if !bootLayers || !unchanged {
            bootFinished = true
            bootPixels = nil
            return false
        }
        return true
    }

    func iosFramePresented() {
        bootLock.lock()
        bootFinished = true
        bootPixels = nil
        bootLock.unlock()
    }

    /// the panel is on: the CLCD is enabled
    var isLit: Bool { ((try? memory.readWord32(at: m2 ? S5L8922XCLCD.base | 0x8000_0000 : Self.clcdControl)) ?? 1) & 1 != 0 }

    func copyCurrentFrame(into buffer: UnsafeMutableRawBufferPointer) {
        let byteCount = pixelWidth * pixelHeight * 4
        guard buffer.count >= byteCount else { return }
        let output = buffer.bindMemory(to: UInt32.self)
        guard isLit else {
            for index in 0..<(pixelWidth * pixelHeight) { output[index] = 0xFF00_0000 }
            return
        }
        let layers = activeLayers
        guard let first = layers.first else { return bootFramebuffer.copyCurrentFrame(into: buffer) }
        // an aligned base layer writes every covered pixel, including unmapped pages
        if first.width < pixelWidth || first.height < pixelHeight || first.address % UInt32(first.bytesPerPixel) != 0 {
            for index in 0..<(pixelWidth * pixelHeight) { output[index] = 0xFF00_0000 }
        }
        for (index, layer) in layers.enumerated() {
            draw(layer, into: output, blend: index > 0)
        }
    }

    /// Fetches one layer row by row through the DART. Rows can straddle
    /// device pages that map to scattered physical pages, so each page's
    /// run is translated on its own, and read straight from host memory
    private func draw(_ layer: Layer, into output: UnsafeMutableBufferPointer<UInt32>, blend: Bool) {
        let width = min(layer.width, pixelWidth)
        let height = min(layer.height, pixelHeight)
        let bytesPerPixel = layer.bytesPerPixel
        let stride = layer.stride > 0 ? layer.stride : layer.width * bytesPerPixel
        let rowBytes = width * bytesPerPixel
        let translated = dart.hasSegments(stream: Self.clcdStream)
        guard let base = output.baseAddress else { return }
        for y in 0..<height {
            let rowOffset = UInt64(y) * UInt64(stride)
            guard rowOffset <= UInt64(UInt32.max) - UInt64(layer.address) else {
                if !blend {
                    for x in 0..<width { base[y * pixelWidth + x] = 0xFF00_0000 }
                }
                continue
            }
            let rowAddress = layer.address + UInt32(rowOffset)
            let rowOutput = base + y * pixelWidth
            var filled = 0
            while filled < rowBytes {
                let deviceAddress = rowAddress &+ UInt32(filled)
                let run = min(rowBytes - filled, 0x1000 - Int(deviceAddress & 0xFFF))
                let pixels = run / bytesPerPixel
                let target = rowOutput + filled / bytesPerPixel
                if let source = hostAddress(ofDevice: deviceAddress, translated: translated) {
                    if bytesPerPixel == 2 {
                        let from = source.assumingMemoryBound(to: UInt16.self)
                        for x in 0..<pixels { target[x] = Self.bgra(fromRGB565: from[x]) }
                    } else if blend {
                        let from = source.assumingMemoryBound(to: UInt32.self)
                        for x in 0..<pixels { target[x] = Self.over(from[x], target[x]) }
                    } else {
                        let from = source.assumingMemoryBound(to: UInt32.self)
                        for x in 0..<pixels { target[x] = from[x] | 0xFF00_0000 }
                    }
                } else if !blend {
                    for x in 0..<pixels { target[x] = 0xFF00_0000 }
                }
                filled += run
            }
        }
    }

    /// Where the display fetches device address `address` from, in host
    /// memory: through the DART once the kernel has set it up
    private func hostAddress(ofDevice address: UInt32, translated: Bool) -> UnsafeRawPointer? {
        guard let physical = physicalAddress(address, translated: translated),
              let region = memory.fastPathRegion(for: physical) else { return nil }
        return UnsafeRawPointer(region.pointer + Int(physical &- region.regionBaseAddress))
    }

    private func physicalAddress(_ address: UInt32, translated: Bool) -> UInt32? {
        if let h2pDART { return h2pDART.translateDisplay(address, memory: memory) }
        return translated ? dart.translate(address, stream: Self.clcdStream, memory: memory) : address
    }

    private static func bgra(fromRGB565 pixel: UInt16) -> UInt32 {
        let r = UInt32(pixel >> 11) * 255 / 31
        let g = UInt32((pixel >> 5) & 0x3F) * 255 / 63
        let b = UInt32(pixel & 0x1F) * 255 / 31
        return 0xFF00_0000 | r << 16 | g << 8 | b
    }

    /// Premultiplied source-over
    private static func over(_ source: UInt32, _ destination: UInt32) -> UInt32 {
        let alpha = source >> 24
        guard alpha != 0xFF else { return source }
        guard alpha != 0 else { return destination }
        var result: UInt32 = 0xFF00_0000
        for shift: UInt32 in [0, 8, 16] {
            let s = (source >> shift) & 0xFF
            let d = (destination >> shift) & 0xFF
            result |= min(255, s + d * (255 - alpha) / 255) << shift
        }
        return result
    }
}
