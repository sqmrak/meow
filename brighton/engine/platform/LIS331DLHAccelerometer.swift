import Foundation

/// the ST LIS331DLH accelerometer (device tree `i2c2/accelerometer`, address
/// 0x19). Its registers read back as written, and the three output
/// registers report the gravity vector the host last set, so the ios
/// orientation follows the host's
///
/// Register map from the part's datasheet: `0x0F` WHO_AM_I reads 0x32,
/// `0x20`-`0x24` configuration, `0x27` status, `0x28`-`0x2D` the X, Y and Z
/// outputs as left-justified 16 bit two's complement. Bit 7 of the register
/// address asks for auto-increment and is not part of the address
final class LIS331DLHAccelerometer: I2CRegisterFile {
    static let address: UInt8 = 0x19
    private static let whoAmI = 0x0F, control2 = 0x21, control4 = 0x23, status = 0x27, outputX = 0x28
    /// CTRL_REG2 bit 7 reboots the part's memory content and clears itself, which the iOS 5 driver polls for
    private static let boot: UInt8 = 1 << 7
    private static let allAxesReady: UInt8 = 0x0F
    private static let bigEndian: UInt8 = 1 << 6

    private let lock = NSLock()
    private var gravity: (x: Double, y: Double, z: Double) = (0, 0, 0)

    private let device: BrightonDevice

    init(device: BrightonDevice = .iPodTouch4) {
        self.device = device
        super.init()
        registers[Self.whoAmI] = 0x32
        registers[0x20] = 0x07
        setOrientation(turns: 0)
    }

    /// the ipod turned `turns` quarter turns counterclockwise from upright,
    /// 1 with its top at the left. UIKit reads the acceleration of the
    /// device's own axes, x right and y up the screen, with gravity
    /// pulling toward the world's down: upright it is (0, -1, 0)
    func setOrientation(turns: Int) {
        let device: [Double]
        switch turns & 3 {
        case 1: device = [-1, 0, 0]
        case 2: device = [0, 1, 0]
        case 3: device = [1, 0, 0]
        default: device = [0, -1, 0]
        }
        setAcceleration(x: device[0], y: device[1], z: device[2])
    }

    /// the reading iOS expects in g along the device's own axes: x right, y up the screen, z out of
    /// it, so an upright, still iPod reads (0, -1, 0) and one lying face up reads (0, 0, -1)
    func setAcceleration(x: Double, y: Double, z: Double) {
        // the k48ap device tree in 9B206 keeps x and z and negates y
        // n81ap swaps and negates the two screen axes
        if device == .iPad1 {
            setGravity(x: x, y: -y, z: z)
        } else {
            setGravity(x: -y, y: -x, z: z)
        }
    }

    /// the acceleration the sensor measures, in g and in the chip's own axes
    func setGravity(x: Double, y: Double, z: Double) {
        lock.lock()
        gravity = (x, y, z)
        lock.unlock()
    }

    private func sample(axis: Int, fullScale: Double) -> Int16 {
        let value = [gravity.x, gravity.y, gravity.z][axis]
        return Int16(max(-1, min(value / fullScale, 32767.0 / 32768.0)) * 32768)
    }

    override func read(register: UInt8, count: Int) -> [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        let control = registers[Self.control4]
        let fullScale: Double = [2, 4, 8, 8][Int(control >> 4) & 3]
        return (0..<count).map { index in
            let address = Int((register & 0x7F) &+ UInt8(truncatingIfNeeded: index)) & 0x7F
            if address == Self.status { return Self.allAxesReady }
            guard address >= Self.outputX, address < Self.outputX + 6 else { return registers[address] }
            let word = UInt16(bitPattern: sample(axis: (address - Self.outputX) / 2, fullScale: fullScale))
            let high = address & 1 == 1
            let bigEndian = control & Self.bigEndian != 0
            return UInt8(truncatingIfNeeded: high != bigEndian ? word >> 8 : word)
        }
    }

    override func write(register: UInt8, bytes: [UInt8]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        for (index, byte) in bytes.enumerated() {
            let address = Int((register & 0x7F) &+ UInt8(truncatingIfNeeded: index))
            // WHO_AM_I and the outputs are read only
            if address == Self.whoAmI || (address >= Self.outputX && address < Self.outputX + 6) || address == Self.status { continue }
            registers[address] = address == Self.control2 ? byte & ~Self.boot : byte
        }
        return true
    }
}
