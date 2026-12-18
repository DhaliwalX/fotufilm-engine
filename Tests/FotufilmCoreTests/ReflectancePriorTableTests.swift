import XCTest
@testable import FotufilmCore

final class ReflectancePriorTableTests: XCTestCase {
    /// A table whose every coefficient is `coefficient` and every ceiling `ceiling`, with one
    /// black, a fundamental that is a ramp per component, and a flat light at every chromaticity.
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
        for _ in 0..<(2 * bands) { append(Float(0.3)) }                      // the locus
        for _ in 0..<(3 * face * face) { append(Float(0)); append(Float(0)); append(Float(0)) }   // light: flat, 1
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
        let domain = ColorScience.linearRec2020ToExposureDomain(rgb)
        let peak = max(domain.x, max(domain.y, domain.z))
        let yFace = luminance / peak
        let tint = rgb / peak - yFace
        let recovery = try XCTUnwrap(table.recover(linearRec2020: rgb))
        let bands = SpectralGrid.count
        for band in [0, 1, 40, 80] {
            let ramp = Float(band) / Float(bands) * 0.01
            let expected = peak * (yFace + ramp * (tint.x + 2 * tint.y + 3 * tint.z)
                                   + (band % 2 == 0 ? 0.5 : -0.5))
            XCTAssertEqual(recovery.reflectance[band], expected, accuracy: 1e-5)
        }
    }

    func testAColourOutsideTheDomainIsNotRecovered() throws {
        let table = try XCTUnwrap(ReflectancePriorTable(data: table(coefficient: 0, ceiling: 0.97)))
        XCTAssertNil(table.recover(linearRec2020: SIMD3(-0.5, 0.2, 0.1)))
    }

    func testNodeCoordinatesInvertTheWarp() throws {
        for power: Float in [0.5, 0.8, 1] {
            let table = try XCTUnwrap(ReflectancePriorTable(data: table(coefficient: 0, ceiling: 0.97,
                                                                         warpPower: power)))
            // The neutral node is the last on both axes of every face.
            for face in 0..<3 {
                let neutral = try XCTUnwrap(table.nodeColour(face: face, v: 32, u: 32))
                for channel in 0..<3 { XCTAssertEqual(neutral[channel], 1, accuracy: 2e-6) }
            }
            let colour = try XCTUnwrap(table.nodeColour(face: 0, v: 20, u: 12))
            let domain = ColorScience.linearRec2020ToExposureDomain(colour)
            let scale = domain.x
            XCTAssertEqual(ReflectancePriorTable.nodeCoordinate(domain.y / scale, warpPower: power) * 32,
                           12, accuracy: 2e-4)
            XCTAssertEqual(ReflectancePriorTable.nodeCoordinate(domain.z / scale, warpPower: power) * 32,
                           20, accuracy: 2e-4)
        }
    }

    /// Camera exposure gain scales photon flux linearly at the film gate without pushing a
    /// passive surface across its MacAdam ceiling into emission light.
    func testCameraExposureGainScalesSaturatedColourLinearly() throws {
        let table = try XCTUnwrap(ReflectancePriorTable(data: table(coefficient: 1, ceiling: 0.45)))
        let bands = SpectralGrid.count
        let record = (0..<bands).map { $0 < 20 ? Float(0.05) : Float(0.001) }
        let exposure = table.exposureTable(records: [record])
        try exposure.values.withUnsafeBufferPointer { buffer in
            let values = try XCTUnwrap(buffer.baseAddress)
            let matte = SIMD3<Float>(0.35, 0.08, 0.05)
            let metered = ReflectancePriorTable.sampleExposure(matte, gain: 1 / 0.18, values: values)
            let plusTwoStops = ReflectancePriorTable.sampleExposure(matte, gain: 4 / 0.18, values: values)
            XCTAssertEqual(plusTwoStops.x, 4 * metered.x, accuracy: 1e-5 * plusTwoStops.x)
        }
    }

    /// With no blacks and a flat light, a neutral record reads its own sum at every node and
    /// brightness, so a grey of any level and any exposure gain reads that sum times its exposed
    /// luminance. Opening up a stop must double it.
    func testExposureTableOfANeutralIsLinearInExposure() throws {
        let table = try XCTUnwrap(ReflectancePriorTable(data: table(coefficient: 0, ceiling: 0.5)))
        let bands = SpectralGrid.count
        let record = (0..<bands).map { Float($0 % 7) * 0.001 + 0.002 }
        let sum = record.reduce(0, +)
        let exposure = table.exposureTable(records: [record])
        XCTAssertEqual(exposure.values.count, 33 * 33 * 33 * 4)
        try exposure.values.withUnsafeBufferPointer { buffer in
            let values = try XCTUnwrap(buffer.baseAddress)
            for (grey, gain): (Float, Float) in [(0.01, 1), (0.18, 1), (0.18, 2), (0.9, 1), (0.9, 8), (4, 1)] {
                let read = ReflectancePriorTable.sampleExposure(
                    SIMD3(repeating: grey), gain: gain, values: values)
                XCTAssertEqual(read.x, sum * grey * gain, accuracy: 2e-5 * max(1, grey * gain),
                               "grey \(grey) at gain \(gain)")
                XCTAssertEqual(read.w, grey * gain, accuracy: 1e-5 * max(1, grey * gain),
                               "a record that was not given reads 1 per unit of exposed peak")
            }
            XCTAssertEqual(ReflectancePriorTable.sampleExposure(
                SIMD3(repeating: 0), gain: 1, values: values), .zero)
            XCTAssertEqual(ReflectancePriorTable.sampleExposure(
                SIMD3(.nan, 0.2, 0.2), gain: 1, values: values), .zero)
            // A gain or a luminance no frame should carry must not trap or read outside the table.
            for gain: Float in [.infinity, .nan, -1] {
                XCTAssertEqual(ReflectancePriorTable.sampleExposure(
                    SIMD3(repeating: 0.18), gain: gain, values: values), .zero, "gain \(gain)")
            }
            let overflowed = ReflectancePriorTable.sampleExposure(
                SIMD3(repeating: 1e38), gain: 22, values: values)
            XCTAssertFalse(overflowed.x.isNaN)
            XCTAssertGreaterThan(overflowed.x, 1e30)
            XCTAssertNil(table.recover(linearRec2020: SIMD3(.infinity, 0.2, 0.2)))
        }
    }

    /// The generator's own reader is the reference. With a generated table and the fixture
    /// `rpr2.py --fixture` writes for it, this reader must return the same spectra, build the
    /// same exposure table, unpack the same expert parameters and read the same exposures from it.
    func testMatchesTheReferenceReader() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let tablePath = environment["FOTUFILM_RPR2_TABLE"],
              let fixturePath = environment["FOTUFILM_RPR2_FIXTURE"] else {
            throw XCTSkip("set FOTUFILM_RPR2_TABLE and FOTUFILM_RPR2_FIXTURE to compare with the reference reader")
        }
        struct Fixture: Decodable {
            struct Colour: Decodable {
                var rgb: [Float]; var excess: Float; var spectrum: [Float]
                var exposure: [Float]; var exposure_two_stops_over: [Float]
            }
            struct Node: Decodable { var node: [Int]; var exposure: [Float] }
            struct Outside: Decodable { var rgb: [Float]; var exposure: [Float] }
            struct ExpertCheck: Decodable {
                var prior_mean_head: [Float]
                var gate_weight_0: Float
                var gate_centre_0: [Float]
                var gate_covariance_0: [Float]
                var expert_mean_0_head: [Float]
                var cholesky_0_head: [Float]
            }
            var colours: [Colour]
            var weights: [[Float]]
            var nodes: [Node]
            var outside_domain: [Outside]
            var expert_check: ExpertCheck?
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

        let exposure = table.exposureTable(records: fixture.weights)
        var worstNode: Float = 0
        for node in fixture.nodes {
            let index = (((node.node[0] * 11 + node.node[1]) * 33 + node.node[2]) * 33 + node.node[3]) * 4
            for record in 0..<3 {
                let expected = node.exposure[record]
                worstNode = max(worstNode, abs(exposure.values[index + record] - expected) / max(abs(expected), 1e-3))
            }
        }
        XCTAssertLessThan(worstNode, 5e-4, "largest relative difference of a node from the reference table")

        var worstRead: Float = 0
        exposure.values.withUnsafeBufferPointer { buffer in
            func compare(_ rgb: [Float], _ gain: Float, _ expected: [Float]) {
                let read = ReflectancePriorTable.sampleExposure(
                    SIMD3(rgb[0], rgb[1], rgb[2]), gain: gain, values: buffer.baseAddress!)
                for record in 0..<3 {
                    worstRead = max(worstRead, abs(read[record] - expected[record]) / max(abs(expected[record]), 1e-4))
                }
            }
            for colour in fixture.colours {
                compare(colour.rgb, 1 / 0.18, colour.exposure)
                compare(colour.rgb, 4 / 0.18, colour.exposure_two_stops_over)
            }
            for colour in fixture.outside_domain { compare(colour.rgb, 1 / 0.18, colour.exposure) }
        }
        XCTAssertLessThan(worstRead, 1e-3, "largest relative difference of a read exposure from the reference")

        if let expected = fixture.expert_check {
            let unpacked = try XCTUnwrap(table.unpackExperts())
            for i in 0..<expected.prior_mean_head.count {
                XCTAssertEqual(unpacked.priorMean[i], expected.prior_mean_head[i], accuracy: 1e-6)
            }
            XCTAssertEqual(unpacked.gateWeights[0], expected.gate_weight_0, accuracy: 1e-6)
            XCTAssertEqual(unpacked.gateCentres[0].x, expected.gate_centre_0[0], accuracy: 1e-6)
            XCTAssertEqual(unpacked.gateCentres[0].y, expected.gate_centre_0[1], accuracy: 1e-6)
            XCTAssertEqual(unpacked.gateCovariances[0].x, expected.gate_covariance_0[0], accuracy: 1e-6)
            XCTAssertEqual(unpacked.gateCovariances[0].y, expected.gate_covariance_0[1], accuracy: 1e-6)
            XCTAssertEqual(unpacked.gateCovariances[0].z, expected.gate_covariance_0[2], accuracy: 1e-6)
            for i in 0..<expected.expert_mean_0_head.count {
                XCTAssertEqual(unpacked.expertMeans[0][i], expected.expert_mean_0_head[i], accuracy: 1e-6)
                XCTAssertEqual(unpacked.expertCholeskyLower[0][i], expected.cholesky_0_head[i], accuracy: 1e-6)
            }
        }
    }

    func testBundledRPR3PriorLoadsUnpacksAndPreservesInvariants() throws {
        let prior = try XCTUnwrap(ReflectancePriorTable.shared)
        XCTAssertTrue(prior.isRPR3)
        XCTAssertEqual(prior.formatVersion, 3)
        XCTAssertEqual(prior.gridDimension, 49)
        XCTAssertEqual(prior.albedoSlices, 10)
        XCTAssertEqual(prior.passiveSlices, 9)
        XCTAssertEqual(prior.nullRank, 14)
        XCTAssertGreaterThanOrEqual(prior.sourceCount, 30_000)

        let unpacked = try XCTUnwrap(prior.unpackRPR3Prior())
        XCTAssertEqual(unpacked.expertCount, 14)
        XCTAssertEqual(unpacked.subspaceRank, 16)
        XCTAssertEqual(unpacked.sharedBasis.count, 16 * SpectralGrid.count)
        XCTAssertEqual(unpacked.residualCovariance.count, SpectralGrid.count * SpectralGrid.count)
        XCTAssertEqual(unpacked.expertMeans.count, 14)
        XCTAssertEqual(unpacked.expertSubspaceCovariances.count, 14)

        // Exact neutral flatness across passive and HDR emission regimes
        for grey: Float in [0.02, 0.18, 0.5, 0.92, 1.0, 2.5] {
            let spec = prior.effectiveReflectance(linearRec2020: SIMD3(repeating: grey))
            XCTAssertEqual(spec.count, SpectralGrid.count)
            for v in spec {
                XCTAssertEqual(v, grey, accuracy: 1e-5 * max(1, grey), "grey \(grey)")
            }
        }

        // Strict passivity on bright sRGB primaries mapped to linear Rec.2020
        let primaries: [SIMD3<Float>] = [
            SIMD3(0.6274, 0.0691, 0.0164),
            SIMD3(0.3293, 0.9195, 0.0880),
            SIMD3(0.0433, 0.0114, 0.8956),
        ]
        for p in primaries {
            let rec = try XCTUnwrap(prior.recover(linearRec2020: p))
            XCTAssertGreaterThanOrEqual(rec.reflectance.min() ?? -1, 0)
            XCTAssertLessThanOrEqual(rec.reflectance.max() ?? 2, 1.0 + 1e-4)
        }

        // Exposure table construction on Swift 33x33x11 SpectralLUT
        let bands = SpectralGrid.count
        let record = [Float](repeating: 1.0 / Float(bands), count: bands)
        let lut = prior.exposureTable(records: [record])
        XCTAssertEqual(lut.values.count, 33 * 33 * 33 * 4)
        try lut.values.withUnsafeBufferPointer { buffer in
            let values = try XCTUnwrap(buffer.baseAddress)
            let read = ReflectancePriorTable.sampleExposure(
                SIMD3(repeating: 0.18), gain: 1 / 0.18, values: values)
            XCTAssertEqual(read.x, 1.0, accuracy: 5e-4)
        }
    }
}
