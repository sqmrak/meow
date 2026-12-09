import Foundation
import BrightonEngine
#if canImport(Glibc)
import Glibc
#elseif canImport(ucrt)
import ucrt
#endif

guard CommandLine.arguments.count == 5 || CommandLine.arguments.count == 6 else {
    fputs("usage: BrightonIOSPrep components ios-tools output cydia-stage [iPod4,1|iPad1,1|iPod3,1]\n", stderr)
    exit(2)
}
let identifier = CommandLine.arguments.count == 6 ? CommandLine.arguments[5] : BrightonDevice.iPodTouch4.identifier
guard let device = BrightonDevice.all.first(where: { $0.identifier == identifier }) else {
    fputs("unknown device \(identifier)\n", stderr)
    exit(2)
}
do {
    try BrightonIOSPreparation.prepare(
        components: URL(fileURLWithPath: CommandLine.arguments[1]),
        resources: URL(fileURLWithPath: CommandLine.arguments[2]),
        output: URL(fileURLWithPath: CommandLine.arguments[3]),
        cydia: URL(fileURLWithPath: CommandLine.arguments[4]), device: device)
} catch {
    fputs("ios preparation failed: \(error)\n", stderr)
    exit(1)
}
