import Foundation

/// the iPad's boot flash on `spi0` (device tree `nor-flash,spi`), modeled as the SST25VF080B that
/// AppleARMSPIFlashController identifies by its JEDEC id `BF 25 8E`: 1 MiB, 4 KiB erase sectors,
/// 256 byte pages. The iOS 5.1.1 AppleEffaceableNOR keeps the lockers MobileKeyBag and AppleKeyStore
/// need at `0xFA000` and `0xFB000`; without a chip that answers, keybag creation fails with
/// "Can't find EffaceableStorage kext!" and SpringBoard never gets a lock state
///
/// a command is the bytes between the chip select going low and high. Reads answer while the select
/// is low, everything that changes the chip happens when it rises, as on the real part. The status
/// register powers up with every block protect bit set, so the driver has to unlock the chip like it
/// does on hardware. Operations are done at once (`BUSY` always reads clear)
final class SST25VF080BFlash: SPISlave {
    static let size = 1 << 20
    static let sectorSize = 4096
    static let pageSize = 256
    static let jedecID: [UInt8] = [0xBF, 0x25, 0x8E]

    /// the status register: bit 0 busy, bit 1 write enable latch, bits 2 to 5 block protect, bit 6 AAI, bit 7 BPL
    private static let busy: UInt8 = 1 << 0
    private static let writeEnable: UInt8 = 1 << 1
    private static let protectMask: UInt8 = 0x3C
    private static let autoIncrement: UInt8 = 1 << 6
    private static let protectLock: UInt8 = 1 << 7

    private enum Opcode {
        static let writeStatus: UInt8 = 0x01
        static let program: UInt8 = 0x02
        static let read: UInt8 = 0x03
        static let writeDisable: UInt8 = 0x04
        static let readStatus: UInt8 = 0x05
        static let writeEnable: UInt8 = 0x06
        static let fastRead: UInt8 = 0x0B
        static let sectorErase: UInt8 = 0x20
        static let enableWriteStatus: UInt8 = 0x50
        static let blockErase32: UInt8 = 0x52
        static let chipEraseAlternate: UInt8 = 0x60
        static let readID: UInt8 = 0x90
        static let jedec: UInt8 = 0x9F
        static let releasePowerDown: UInt8 = 0xAB
        static let autoIncrementProgram: UInt8 = 0xAD
        static let chipErase: UInt8 = 0xC7
        static let blockErase64: UInt8 = 0xD8
    }

    private(set) var storage: [UInt8]
    /// bytes of `storage` changed since `markClean`
    private(set) var dirty = false
    private var status: UInt8 = SST25VF080BFlash.protectMask
    private var writeStatusEnabled = false
    private var selected = false
    private var command: [UInt8] = []
    private var readAddress = 0
    private var autoIncrementAddress = 0

    /// `contents` is a flash image of exactly `size` bytes, anything else starts erased
    init(contents: [UInt8]? = nil) {
        if let contents, contents.count == Self.size {
            storage = contents
        } else {
            storage = [UInt8](repeating: 0xFF, count: Self.size)
        }
    }

    func markClean() { dirty = false }

    func chipSelectChanged(_ selected: Bool) {
        if self.selected, !selected { finish() }
        if selected, !self.selected {
            command.removeAll()
            readAddress = 0
        }
        self.selected = selected
    }

    func exchange(_ byte: UInt8) -> UInt8 {
        guard selected else { return 0xFF }
        command.append(byte)
        let index = command.count - 1
        guard index > 0 else { return 0xFF }
        switch command[0] {
        case Opcode.readStatus:
            return status
        case Opcode.jedec:
            return index <= Self.jedecID.count ? Self.jedecID[index - 1] : 0xFF
        case Opcode.readID:
            // three address bytes, then manufacturer and device alternating from the address given
            guard index > 3 else { return 0xFF }
            let first = Int(command[3]) & 1
            return [UInt8(0xBF), 0x8E][(first + index - 4) & 1]
        case Opcode.releasePowerDown:
            return index > 3 ? 0x8E : 0xFF
        case Opcode.read:
            return readData(afterAddressBytes: 3, index: index)
        case Opcode.fastRead:
            return readData(afterAddressBytes: 4, index: index)
        default:
            return 0xFF
        }
    }

    private func readData(afterAddressBytes count: Int, index: Int) -> UInt8 {
        if index == 3 { readAddress = address(command[1...3]) }
        guard index > count else { return 0xFF }
        let value = storage[readAddress & (Self.size - 1)]
        readAddress += 1
        return value
    }

    private func address(_ bytes: ArraySlice<UInt8>) -> Int {
        bytes.reduce(0) { $0 << 8 | Int($1) } & (Self.size - 1)
    }

    /// the chip select rose: the command is complete
    private func finish() {
        guard let opcode = command.first else { return }
        switch opcode {
        case Opcode.writeEnable:
            status |= Self.writeEnable
        case Opcode.writeDisable:
            status &= ~(Self.writeEnable | Self.autoIncrement)
        case Opcode.enableWriteStatus:
            writeStatusEnabled = true
            return
        case Opcode.writeStatus:
            writeStatusRegister()
        case Opcode.program:
            if command.count > 4 { program(from: address(command[1...3]), data: command[4...], wrapsInPage: true) }
        case Opcode.autoIncrementProgram:
            autoIncrementProgram()
        case Opcode.sectorErase:
            if command.count == 4 { erase(from: address(command[1...3]), length: Self.sectorSize) }
        case Opcode.blockErase32:
            if command.count == 4 { erase(from: address(command[1...3]), length: 32 << 10) }
        case Opcode.blockErase64:
            if command.count == 4 { erase(from: address(command[1...3]), length: 64 << 10) }
        case Opcode.chipErase, Opcode.chipEraseAlternate:
            if command.count == 1 { erase(from: 0, length: Self.size) }
        default:
            break
        }
        writeStatusEnabled = false
    }

    private func writeStatusRegister() {
        guard command.count == 2, status & Self.protectLock == 0,
              status & Self.writeEnable != 0 || writeStatusEnabled else { return }
        status = status & ~(Self.protectMask | Self.protectLock) | command[1] & (Self.protectMask | Self.protectLock)
        status &= ~Self.writeEnable
    }

    /// the first address that the block protect bits lock, up to the end of the chip
    private var protectedStart: Int {
        switch (status & Self.protectMask) >> 2 {
        case 0: return Self.size
        case 1: return Self.size - Self.size / 16
        case 2: return Self.size - Self.size / 8
        case 3: return Self.size - Self.size / 4
        case 4: return Self.size - Self.size / 2
        default: return 0
        }
    }

    private func erase(from start: Int, length: Int) {
        guard status & Self.writeEnable != 0 else { return }
        status &= ~Self.writeEnable
        let first = start & ~(length - 1)
        // a block with any protected sector is left alone
        guard first + length <= protectedStart else { return }
        for index in first..<first + length { storage[index] = 0xFF }
        dirty = true
    }

    /// programming only clears bits, a byte in a protected block stays as it was. A page program ends the
    /// write enable, the word program of a sequence keeps it until write disable
    private func program(from start: Int, data: ArraySlice<UInt8>, wrapsInPage: Bool) {
        guard status & Self.writeEnable != 0 else { return }
        if wrapsInPage { status &= ~Self.writeEnable }
        let page = start & ~(Self.pageSize - 1)
        for (offset, byte) in data.enumerated() {
            let target = wrapsInPage ? page + ((start & (Self.pageSize - 1)) + offset) % Self.pageSize : (start + offset) & (Self.size - 1)
            guard target < protectedStart else { continue }
            storage[target] &= byte
            dirty = true
        }
    }

    /// word program: the first command sets the address and two bytes, each following command carries two
    /// more, and write disable ends the sequence
    private func autoIncrementProgram() {
        let starting = status & Self.autoIncrement == 0
        let header = starting ? 4 : 1
        guard command.count == header + 2 else { return }
        if starting {
            guard status & Self.writeEnable != 0 else { return }
            autoIncrementAddress = address(command[1...3])
            status |= Self.autoIncrement
        }
        program(from: autoIncrementAddress, data: command[header...], wrapsInPage: false)
        autoIncrementAddress = (autoIncrementAddress + 2) & (Self.size - 1)
    }
}
