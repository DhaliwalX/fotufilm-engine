import Foundation
import XCTest
@testable import FotufilmCore

final class SonyLensCorrectionTests: XCTestCase {
    private let table: [Int16] = [11, 629, 613, 553, 449, 300, 114, -100, -326, -543, -743, -927,
                                  0, 0, 0, 0, 0]

    /// A little-endian TIFF whose only directory holds `values` as the SSHORT distortion tag.
    private func tiff(_ values: [Int16]) -> Data {
        var data = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0])
        func put(_ value: UInt32, _ size: Int) {
            for i in 0..<size { data.append(UInt8(truncatingIfNeeded: value >> (8 * i))) }
        }
        put(1, 2)
        put(UInt32(SonyLensCorrection.distortionTag), 2); put(8, 2)
        put(UInt32(values.count), 4); put(26, 4)
        put(0, 4)
        for value in values { put(UInt32(UInt16(bitPattern: value)), 2) }
        return data
    }

    func testFollowsTheRecordedCurve() throws {
        let correction = try XCTUnwrap(SonyLensCorrection.read(tiff(table)))
        let stack = LensCorrectionStack([correction])
        for i in 1...10 {
            let r = Float(i) / 10
            XCTAssertEqual(stack.sample(atRadius: r).green / r,
                           1 + Float(table[i + 1]) / 16384, accuracy: 1e-5)
        }
        // Linear between knots.
        XCTAssertEqual(stack.sample(atRadius: 0.55).green / 0.55,
                       1 + Float(114 - 100) / 2 / 16384, accuracy: 1e-5)
    }

    func testRefusesFilesWithoutAUsableTable() {
        XCTAssertNil(SonyLensCorrection.read(Data()))
        XCTAssertNil(SonyLensCorrection.read(tiff([Int16](repeating: 0, count: 17))))
        XCTAssertNil(SonyLensCorrection.read(tiff([11, 1, 2])))
    }

    func testIsTheFilesEmbeddedCorrection() throws {
        let embedded = try XCTUnwrap(EmbeddedLensCorrection.read(tiff(table)))
        XCTAssertEqual(embedded.correction, SonyLensCorrection.read(tiff(table)))
        XCTAssertTrue(embedded.hasGeometry)
        XCTAssertFalse(embedded.hasVignetting)
        XCTAssertNil(EmbeddedLensCorrection.read(Data()))
    }
}
