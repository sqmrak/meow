import XCTest
@testable import BrightonEngine

#if os(Windows) && arch(x86_64)
final class BrightonIOSVideoToolboxTests: XCTestCase {
    func testAnnexBPacketSplitsSpsPpsAndSlices() {
        let packet: [UInt8] = [0, 0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0xCE, 0, 0, 1, 0x65, 0x88, 0, 0]
        XCTAssertEqual(BrightonIOSVideoToolbox.annexBUnits(packet),
                       [[0x67, 0x42], [0x68, 0xCE], [0x65, 0x88]])
    }

    func testAVCFrameUsesFourByteNALLengths() {
        XCTAssertEqual(BrightonIOSVideoToolbox.avccSample(nals: [[0x41, 0x11], [0x65]]),
                       [0, 0, 0, 2, 0x41, 0x11, 0, 0, 0, 1, 0x65])
    }

    func testAVCDecoderConfigurationUsesSPSAndPPS() {
        let sps: [UInt8] = [0x67, 0x42, 0xC0, 0x1F, 0xAA]
        let pps: [UInt8] = [0x68, 0xCE, 0x3C]
        XCTAssertEqual(BrightonIOSVideoToolbox.makeAVCC(sps: sps, pps: pps),
                       [1, 0x42, 0xC0, 0x1F, 0xFF, 0xE1, 0, 5, 0x67, 0x42, 0xC0, 0x1F, 0xAA,
                        1, 0, 3, 0x68, 0xCE, 0x3C])
        XCTAssertEqual(BrightonIOSVideoToolbox.makeAVCC(sps: [0x67], pps: pps), [])
    }
}
#endif
