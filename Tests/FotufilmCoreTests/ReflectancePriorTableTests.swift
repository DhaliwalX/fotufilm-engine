import XCTest
@testable import FotufilmCore

final class ReflectancePriorTableTests: XCTestCase {
    /// A table whose every coefficient is `coefficient` and every ceiling `ceiling`, with one
    /// black and a fundamental that is a ramp per component.
    private func table(coefficient: Float, ceiling: Float, warpPower: Float = 1) -> Data {
        let bands = SpectralGrid.count, face = 33, slices = 11, rank = 1
        var data = Data("RPR2".utf8)
        func append(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append(_ value: Float) { append(value.bitPattern) }
        for value: UInt32 in [1, UInt32(face), UInt32(slices), UInt32(bands), UInt32(rank), 0, 0, 7] {
            append(value)
        }
        for value: Float in [0.18, 0.97, warpPower, 2.5e-4, 0, 25, 8, 1, 4] { append(value) }
        for component in 0..<3 {
            for band in 0..<bands { append(Float(component + 1) * Float(band) / Float(bands) * 0.01) }
        }
        for band in 0..<bands { append(band % 2 == 0 ? Float(0.5) : Float(-0.5)) }
        for _ in 0..<(3 * face * face) { append(ceiling) }
        let half: UInt16 = coefficient == 0 ? 0 : 0x3c00   // 0 or 1
        for _ in 0..<(3 * slices * face * face * rank) {
            withUnsafeBytes(of: half.littleEndian) { data.append(contentsOf: $0) }
        }
        for _ in 0..<bands { append(Float(0)) }             // the expert block of a table with none
        return data
    }

    func testHalfFloatsDecode() {
        XCTAssertEqual(ReflectancePriorTable.float(half: 0x0000), 0)
        XCTAssertEqual(ReflectancePriorTable.float(half: 0x3c00), 1)
        XCTAssertEqual(ReflectancePriorTable.float(half: 0xc000), -2)
        XCTAssertEqual(ReflectancePriorTable.float(half: 0x3555), 0.33325195, accuracy: 1e-8)
        XCTAssertEqual(ReflectancePriorTable.float(half: 0x0001), 5.9604645e-8, accuracy: 1e-14)
        XCTAssertEqual(ReflectancePriorTable.float(half: 0x7bff), 65504)
    }

    func testRejectsAnotherFormatAndATruncatedFile() {
        var data = table(coefficient: 0, ceiling: 1)
        XCTAssertNotNil(ReflectancePriorTable(data: data))
        XCTAssertNil(ReflectancePriorTable(data: data.dropLast(4)))
        data.replaceSubrange(0..<4, with: Data("RPR1".utf8))
        XCTAssertNil(ReflectancePriorTable(data: data))
    }

    func testNeutralIsFlatAtItsOwnLevel() throws {
        let table = try XCTUnwrap(ReflectancePriorTable(data: table(coefficient: 0, ceiling: 0.97)))
        for grey: Float in [0.02, 0.18, 0.5, 0.9] {
            let recovery = try XCTUnwrap(table.recover(linearRec2020: SIMD3(repeating: grey)))
            XCTAssertEqual(recovery.excessLuminance, 0)
            for value in recovery.reflectance { XCTAssertEqual(value, grey, accuracy: 2e-6) }
        }
    }

    func testAColourBrighterThanItsCeilingReturnsTheRemainder() throws {
        let table = try XCTUnwrap(ReflectancePriorTable(data: table(coefficient: 0, ceiling: 0.5)))
        let recovery = try XCTUnwrap(table.recover(linearRec2020: SIMD3(repeating: 0.8)))
        XCTAssertEqual(recovery.excessLuminance, 0.3, accuracy: 1e-5)
        for value in recovery.reflectance { XCTAssertEqual(value, 0.5, accuracy: 1e-5) }
    }

    func testCoefficientsRideOnTheColoursOwnFundamental() throws {
        let table = try XCTUnwrap(ReflectancePriorTable(data: table(coefficient: 1, ceiling: 0.97)))
        let rgb = SIMD3<Float>(0.30, 0.20, 0.10)
        let luminance = (rgb * ReflectancePriorTable.luminanceWeights).sum()
        let recovery = try XCTUnwrap(table.recover(linearRec2020: rgb))
        let bands = SpectralGrid.count
        for band in [0, 1, 40, 80] {
            let ramp = Float(band) / Float(bands) * 0.01
            let colour = rgb / luminance - 1
            let expected = luminance * (1 + ramp * (colour.x + 2 * colour.y + 3 * colour.z)
                                        + (band % 2 == 0 ? 0.5 : -0.5))
            XCTAssertEqual(recovery.reflectance[band], expected, accuracy: 1e-5)
        }
    }

    func testAColourOutsideTheDomainIsNotRecovered() throws {
        let table = try XCTUnwrap(ReflectancePriorTable(data: table(coefficient: 0, ceiling: 0.97)))
        XCTAssertNil(table.recover(linearRec2020: SIMD3(-0.5, 0.2, 0.1)))
    }

    /// The generator's own reader is the reference. With a generated table and the fixture
    /// `tools/spectral/rpr2.py --fixture` writes for it, this reader must return the same spectra.
    func testMatchesTheReferenceReader() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let tablePath = environment["FOTUFILM_RPR2_TABLE"],
              let fixturePath = environment["FOTUFILM_RPR2_FIXTURE"] else {
            throw XCTSkip("set FOTUFILM_RPR2_TABLE and FOTUFILM_RPR2_FIXTURE to compare with the reference reader")
        }
        struct Fixture: Decodable {
            struct Colour: Decodable { var rgb: [Float]; var excess: Float; var spectrum: [Float] }
            var colours: [Colour]
        }
        let table = try XCTUnwrap(ReflectancePriorTable(data: Data(contentsOf: URL(fileURLWithPath: tablePath))))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: fixturePath)))
        XCTAssertGreaterThanOrEqual(fixture.colours.count, 40)
        var worst: Float = 0
        for colour in fixture.colours {
            let rgb = SIMD3(colour.rgb[0], colour.rgb[1], colour.rgb[2])
            let recovery = try XCTUnwrap(table.recover(linearRec2020: rgb), "\(rgb)")
            let peak = max(colour.spectrum.map(abs).max() ?? 0, 1e-6)
            XCTAssertEqual(recovery.excessLuminance, colour.excess, accuracy: 2e-5 * max(1, colour.excess), "\(rgb)")
            for band in colour.spectrum.indices {
                worst = max(worst, abs(recovery.reflectance[band] - colour.spectrum[band]) / peak)
            }
        }
        XCTAssertLessThan(worst, 2e-4, "largest difference from the reference, as a share of a spectrum's peak")
    }
}
