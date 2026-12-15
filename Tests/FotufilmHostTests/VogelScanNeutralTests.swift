import XCTest
import FotufilmCore
import FotufilmEditModel
@testable import FotufilmHost

final class VogelScanNeutralTests: XCTestCase {
    func testOnlyAutomaticFrameBalance() {
        var scan = WebNativeEdit.Negative(reading: 2)
        func enabled() -> Bool { VogelScanNeutral.applies(to: scan, paper: .ektacolorEdge) }
        XCTAssertTrue(enabled())
        XCTAssertTrue(VogelScanNeutral.applies(to: scan, paper: .screen))
        XCTAssertFalse(VogelScanNeutral.applies(to: scan, paper: .labScan))
        scan.balance = .roll
        XCTAssertFalse(enabled())
        scan.balance = ApproximateNegativeScan.BalanceMode.none
        XCTAssertFalse(enabled())
        scan.balance = .frame
        scan.neutral = [0.2, 0.1, 0.05]
        XCTAssertFalse(enabled())
        scan.shadowNeutral = scan.neutral
        scan.neutral = nil
        XCTAssertFalse(enabled())
        scan.shadowNeutral = nil
        scan.balanceStrength = 0
        XCTAssertFalse(enabled())
        scan.balanceStrength = 1
        scan.reading = 1
        XCTAssertFalse(enabled())
    }

    private func estimate(_ rgb: [UInt8], strength: Float = 1) -> SIMD3<Float> {
        let pixels = Array(repeating: rgb + [255], count: 64 * 64).flatMap { $0 }
        return VogelScanNeutral.estimate(pixels, width: 64, height: 64, strength: strength)
    }

    func testRejectsColoredSubjectsAndSparseEvidence() {
        for patch: [UInt8] in [[32, 32, 32], [92, 92, 92], [220, 220, 220],
                               [82, 92, 55], [13, 156, 36], [255, 100, 40], [141, 170, 230]] {
            XCTAssertEqual(estimate(patch), .zero)
        }
        var pixels = [UInt8](repeating: 0, count: 64 * 64 * 4)
        for y in 0..<8 {
            for x in 0..<32 {
                let p = (y * 64 + x) * 4
                pixels[p...(p + 3)] = [32, 40, 35, 255]
            }
        }
        XCTAssertEqual(VogelScanNeutral.estimate(pixels, width: 64, height: 64, strength: 1), .zero)
    }

    func testCorrectionIsBoundedAndSpecificToTheAffectedBand() {
        for (i, patch) in [[UInt8(32), 40, 35], [87, 94, 90], [146, 154, 150]].enumerated() {
            let result = estimate(patch)
            XCTAssertGreaterThan(result[i], 0)
            XCTAssertLessThanOrEqual(result[i], 6)
            XCTAssertEqual(estimate(patch, strength: 0.375)[i], result[i] / 2, accuracy: 0.0001)
            XCTAssertEqual(result[(i + 1) % 3], 0)
            XCTAssertEqual(result[(i + 2) % 3], 0)
        }
        XCTAssertEqual(VogelScanNeutral.deliveryFlags(.zero), 0)
        XCTAssertEqual(VogelScanNeutral.deliveryFlags(SIMD3(0.1, 1, 6)), 0x3C0A0180)
    }
}
