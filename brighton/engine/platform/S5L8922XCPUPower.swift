import Foundation

final class S5L8922XCPUPower {
    let sleepLoop: UInt32
    private let resetVector: UInt32
    private(set) var sleeping = false

    init?(kernel: Data, device: BrightonDevice, memory: MemoryBus) {
        guard device.soc == .s5l8922 else { return nil }
        let symbols = KernelEntries.symbols(in: kernel, named: ["_ml_arm_sleep", "_ExceptionLowVectorsBase"])
        guard let sleep = symbols["_ml_arm_sleep"], sleep >= device.kernelVirtualBase, sleep <= UInt32.max - 0x24, sleep & 3 == 0,
              let vector = symbols["_ExceptionLowVectorsBase"], vector >= device.kernelVirtualBase, vector & 3 == 0,
              (try? memory.readWord32(at: device.physical(fromKernelVirtual: sleep + 0x20))) == 0xEE07_3F9A,
              (try? memory.readWord32(at: device.physical(fromKernelVirtual: sleep + 0x24))) == 0xEAFF_FFFE,
              (try? memory.readWord32(at: device.physical(fromKernelVirtual: vector))) == 0xE28F_F040 else { return nil }
        sleepLoop = sleep + 0x24
        // cpu_sleep installs the low vectors and resume arguments at the start of DRAM
        resetVector = IOSMemoryLayout.ramPhysicalBase
    }

    func enterSleep() { sleeping = true }

    func wake(cpu: ARMv7CPU) {
        guard sleeping else { return }
        sleeping = false
        // 7C145 powers down with IRQs masked, wake restarts through its saved low reset vector
        cpu.reset()
        cpu.cp15 = CP15State()
        cpu.cpsr.rawValue = 0xD3
        cpu.registers.pc = resetVector
    }
}
