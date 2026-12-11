import XCTest
@testable import FotufilmCore

final class CameraSourceDecodeTests: XCTestCase {

    // MARK: Forward curves, restated from the papers

    private func appleLogEncode(_ reflectance: Double) -> Double {
        let r0 = -0.05641088, c = 47.28711236
        let beta = 0.00964052, gamma = 0.08550479, delta = 0.69336945
        if reflectance >= 0.01 {
            return gamma * log2(reflectance + beta) + delta
        }
        return c * (reflectance - r0) * (reflectance - r0)
    }

    private func slog3Encode(_ reflectance: Double) -> Double {
        let code: Double
        if reflectance >= 0.01125000 {
            code = 420 + log10((reflectance + 0.01) / 0.19) * 261.5
        } else {
            code = reflectance * (171.2102946929 - 95) / 0.01125 + 95
        }
        return code / 1023
    }

    private func slog2Encode(_ reflectance: Double) -> Double {
        let x = reflectance / (0.9 * 219.0 / 155.0)
        let y: Double
        if x > 0 {
            y = 0.432699 * log10(x + 0.037584) + 0.616596 + 0.03
        } else {
            y = 5 * x + 0.030001222851889303
        }
        return (y * 876 + 64) / 1023
    }

    private func hlgEncode(_ reflectance: Double) -> Double {
        let a = 0.17883277, b = 0.28466892, c = 0.55991073
        let referenceLight = (exp((0.75 - c) / a) + b) / 12
        let sceneLight = reflectance / 0.9 * referenceLight
        let signal = sceneLight <= 1.0 / 12
            ? (3 * sceneLight).squareRoot()
            : a * log(12 * sceneLight - b) + c
        return signal
    }

    private func flogEncode(_ reflectance: Double) -> Double {
        let a = 0.555556, b = 0.009468, c = 0.344676, d = 0.790453
        let e = 8.735631, f = 0.092864, cut = 0.00089
        return reflectance >= cut
            ? c * log10(a * reflectance + b) + d
            : e * reflectance + f
    }

    private func flog2Encode(_ reflectance: Double) -> Double {
        let a = 5.555556, b = 0.064829, c = 0.245281, d = 0.384316
        let e = 8.799461, f = 0.092864, cut = 0.000889
        return reflectance >= cut
            ? c * log10(a * reflectance + b) + d
            : e * reflectance + f
    }

    private func vlogEncode(_ reflectance: Double) -> Double {
        reflectance >= 0.01
            ? 0.241514 * log10(reflectance + 0.00873) + 0.598206
            : 5.6 * reflectance + 0.125
    }

    private func dlogEncode(_ reflectance: Double) -> Double {
        reflectance <= 0.0078
            ? 6.025 * reflectance + 0.0929
            : log10(reflectance * 0.9892 + 0.0108) * 0.256663 + 0.584555
    }

    private func dlog2Encode(_ reflectance: Double) -> Double {
        let h = 475.0, a = 16.285770761945304
        let k1 = 0.059439938321493, b1 = 0.304985337243402
        let k2 = 2.960935245492250, b2 = 0.148314799066323
        let inLimit1 = 0.18, inLimit2 = 0.028961695254132
        if reflectance >= inLimit1 {
            return log2(reflectance * (exp2(a) - 1.0) / h + 1.0) / a
        }
        if reflectance >= inLimit2 {
            return k1 * log2(reflectance / inLimit1) + b1
        }
        return k2 * (reflectance - inLimit2) + b2
    }

    private func nlogEncode(_ reflectance: Double) -> Double {
        let code = reflectance < 0.328
            ? 650.0 * cbrt(reflectance + 0.0075)
            : 150.0 * log(reflectance) + 619.0
        return code / 1023.0
    }

    private func encode(_ curve: CameraLogCurve, _ reflectance: Double) -> Float {
        switch curve {
        case .appleLog: return Float(appleLogEncode(reflectance))
        case .sLog3: return Float(slog3Encode(reflectance))
        case .sLog2: return Float(slog2Encode(reflectance))
        case .hlg: return Float(hlgEncode(reflectance))
        case .fLog: return Float(flogEncode(reflectance))
        case .fLog2: return Float(flog2Encode(reflectance))
        case .vLog: return Float(vlogEncode(reflectance))
        case .dLog: return Float(dlogEncode(reflectance))
        case .dLog2: return Float(dlog2Encode(reflectance))
        case .nLog: return Float(nlogEncode(reflectance))
        }
    }

    private func ceiling(_ curve: CameraLogCurve) -> Double {
        Double(curve.linear(1))
    }

    // MARK: Inverse exactness

    func testRGBDecoderPreservesSceneAnchorsAndPremultipliedAlpha() {
        for encoding in CameraLogEncoding.allCases {
            let decoder = CameraLogDecoder(encoding)
            for reflectance in [0.0, 0.18, 0.9, 2.0] {
                let signal = encode(encoding.curve, reflectance)
                for alpha in [Float(1), 0.25] {
                    var pixels: [Float] = [signal * alpha, signal * alpha, signal * alpha, alpha]
                    let clean = pixels.withUnsafeMutableBufferPointer {
                        decoder.decodeRGBA($0.baseAddress!, into: $0.baseAddress!, count: 1,
                                           premultiplied: true)
                    }
                    XCTAssertTrue(clean)
                    for value in pixels.prefix(3) {
                        XCTAssertEqual(value, Float(reflectance), accuracy: 2e-5,
                                       "\(encoding): no hidden exposure scaling or highlight clipping")
                    }
                    XCTAssertEqual(pixels[3], alpha)
                }
            }
        }
    }

    func testRGBDecoderUsesCameraPrimariesAndRepairsInvalidValues() {
        let signal = encode(.appleLog, 0.18)
        let source: [Float] = [signal, 0.2, 0.7, 0.5, .nan, .infinity, -.infinity, .nan]
        var log1 = [Float](repeating: 0, count: source.count)
        var log2 = log1
        for (encoding, isLog2) in [(CameraLogEncoding.appleLog, false), (.appleLog2, true)] {
            var output = log1
            let clean = source.withUnsafeBufferPointer { input in
                output.withUnsafeMutableBufferPointer {
                    CameraLogDecoder(encoding).decodeRGBA(input.baseAddress!, into: $0.baseAddress!,
                                                          count: 2, premultiplied: false)
                }
            }
            XCTAssertFalse(clean)
            XCTAssertTrue(output.allSatisfy(\.isFinite))
            XCTAssertEqual(output[3], 0.5)
            XCTAssertEqual(output[7], 1)
            if isLog2 { log2 = output } else { log1 = output }
        }
        XCTAssertEqual(log1[0], 0.18, accuracy: 1e-6)
        XCTAssertNotEqual(Array(log1.prefix(3)), Array(log2.prefix(3)),
                          "Apple Log 2 shares the transfer, not the primaries")
    }

    func testSLog3MidGreyAnchor() {
        XCTAssertEqual(CameraLogCurve.slog3ToLinear(420.0 / 1023.0), 0.18,
                       accuracy: 1e-6)
        // Code 95 is S-Log3's zero.
        XCTAssertEqual(CameraLogCurve.slog3ToLinear(95.0 / 1023.0), 0,
                       accuracy: 1e-6)
    }

    /// The anchor table Apple prints in the Apple Log 2 white paper (September 2025), which
    /// states the curve is the Apple Log transfer function unchanged: float signal and 10-bit
    /// full-range code for 0%, 18%, 90%, and 1200% scene reflection.
    func testAppleLogPublishedAnchors() {
        let anchors: [(float: Float, code: Float, reflectance: Float)] = [
            (0.150477, 154, 0), (0.488272, 500, 0.18),
            (0.681686, 697, 0.9), (1.0, 1023, 12),
        ]
        for anchor in anchors {
            XCTAssertEqual(AppleLogCurve.linear(anchor.float), anchor.reflectance,
                           accuracy: 1e-5 + anchor.reflectance * 1e-5,
                           "float \(anchor.float)")
            // The 10-bit column is the float column rounded, so it lands within a code's width.
            XCTAssertEqual(AppleLogCurve.linear(anchor.code / 1023), anchor.reflectance,
                           accuracy: 1e-4 + anchor.reflectance * 5e-3,
                           "code \(anchor.code)")
        }
    }

    func testFujifilmLogPublishedAnchors() {
        XCTAssertEqual(CameraLogCurve.flogToLinear(95.0 / 1023.0), 0,
                       accuracy: 2e-5)
        XCTAssertEqual(CameraLogCurve.flogToLinear(470.0 / 1023.0), 0.18,
                       accuracy: 5e-4)
        XCTAssertEqual(CameraLogCurve.flogToLinear(705.0 / 1023.0), 0.9,
                       accuracy: 3e-3)
        XCTAssertEqual(CameraLogCurve.flog2ToLinear(95.0 / 1023.0), 0,
                       accuracy: 2e-5)
        XCTAssertEqual(CameraLogCurve.flog2ToLinear(400.0 / 1023.0), 0.18,
                       accuracy: 5e-4)
        XCTAssertEqual(CameraLogCurve.flog2ToLinear(570.0 / 1023.0), 0.9,
                       accuracy: 3e-3)
    }

    /// The 10-bit full-range codes Panasonic's V-Log/V-Gamut Reference Manual tabulates for 0%,
    /// 18%, and 90% reflection, and the code where the linear toe meets the log segment.
    func testPanasonicVLogPublishedAnchors() {
        // The table rounds black's 127.875 to 128; half a code through the toe is 8.7e-5.
        XCTAssertEqual(CameraLogCurve.vlogToLinear(128.0 / 1023.0), 0,
                       accuracy: 9e-5)
        XCTAssertEqual(CameraLogCurve.vlogToLinear(433.0 / 1023.0), 0.18,
                       accuracy: 5e-4)
        XCTAssertEqual(CameraLogCurve.vlogToLinear(602.0 / 1023.0), 0.9,
                       accuracy: 3e-3)
        XCTAssertEqual(CameraLogCurve.vlogToLinear(0.181), 0.01, accuracy: 1e-6)
        XCTAssertEqual(CameraLogCurve.vlogToLinear(Float(0.181).nextDown), 0.01, accuracy: 1e-6,
                       "the toe and the log segment meet")
    }

    /// Published DJI D-Log anchors (0% -> code 95, 18% -> code 408, 90% -> code 586, peak 1.0 -> 42.0)
    /// and continuity across the 0.14 junction.
    func testDJIDLogPublishedAnchors() {
        XCTAssertEqual(CameraLogCurve.dlogToLinear(0.0929), 0, accuracy: 1e-6)
        XCTAssertEqual(CameraLogCurve.dlogToLinear(408.0 / 1023.0), 0.18, accuracy: 5e-4)
        XCTAssertEqual(CameraLogCurve.dlogToLinear(586.0 / 1023.0), 0.9, accuracy: 3e-3)
        XCTAssertEqual(CameraLogCurve.dlogToLinear(1.0), 42.0, accuracy: 1e-2)
        XCTAssertEqual(CameraLogCurve.dlogToLinear(0.14),
                       CameraLogCurve.dlogToLinear(Float(0.14).nextUp), accuracy: 1e-6,
                       "the toe and the log segment meet")
    }

    /// Published DJI D-Log 2 anchors (18% at 0.30498534, peak 1.0 -> 475.0 = 47,500%) and
    /// continuity across both piecewise boundaries.
    func testDJIDLog2PublishedAnchors() {
        let b1: Float = 0.304985337243402
        let b2: Float = 0.148314799066323
        XCTAssertEqual(CameraLogCurve.dlog2ToLinear(Float(dlog2Encode(0))), 0, accuracy: 1e-6)
        XCTAssertEqual(CameraLogCurve.dlog2ToLinear(b1), 0.18, accuracy: 1e-6)
        XCTAssertEqual(CameraLogCurve.dlog2ToLinear(b1.nextDown), 0.18, accuracy: 1e-5,
                       "mid and upper segments meet at 18% grey")
        XCTAssertEqual(CameraLogCurve.dlog2ToLinear(b2), 0.028961695, accuracy: 1e-6)
        XCTAssertEqual(CameraLogCurve.dlog2ToLinear(b2.nextDown), 0.028961695, accuracy: 1e-6,
                       "linear toe and mid segment meet")
        XCTAssertEqual(CameraLogCurve.dlog2ToLinear(1.0), 475.0, accuracy: 1e-3)
    }

    /// Published Nikon N-Log anchors (0% -> ~127.2, 18% -> ~372, 90% -> ~603, junction at code 452).
    func testNikonNLogPublishedAnchors() {
        XCTAssertEqual(CameraLogCurve.nlogToLinear(Float(nlogEncode(0))), 0, accuracy: 1e-6)
        XCTAssertEqual(CameraLogCurve.nlogToLinear(372.0 / 1023.0), 0.18, accuracy: 5e-4)
        XCTAssertEqual(CameraLogCurve.nlogToLinear(603.0 / 1023.0), 0.9, accuracy: 3e-3)
        XCTAssertEqual(CameraLogCurve.nlogToLinear(452.0 / 1023.0), 0.328462, accuracy: 1e-4)
        XCTAssertEqual(CameraLogCurve.nlogToLinear(Float(452.0 / 1023.0).nextDown), 0.328760, accuracy: 1e-4)
        // Negative codes stay finite without NaN from fractional powers.
        XCTAssertTrue(CameraLogCurve.nlogToLinear(-0.02).isFinite)
    }

    func testDecodeInvertsPublishedEncode() {
        let reflectances = [0.02, 0.05, 0.09, 0.18, 0.45, 0.9, 1.8, 3.0, 6.0]
        for curve in CameraLogCurve.allCases {
            for reflectance in reflectances
            where reflectance <= ceiling(curve) {
                let decoded = curve.linear(encode(curve, reflectance))
                XCTAssertEqual(Double(decoded), reflectance,
                               accuracy: reflectance * 2e-4,
                               "\(curve) at \(reflectance)")
            }
        }
    }

    /// The decode kernels take a log curve as `exp(v * c1 - c2) - c5` over a linear toe, in
    /// float. Restated that way, each curve that has the shape has to land where its own
    /// decode does, from below black to past full code.
    func testExponentialTransferRestatesTheCurve() {
        var restated = 0
        for curve in CameraLogCurve.allCases {
            guard let c = curve.exponentialTransfer else {
                XCTAssertTrue(curve == .appleLog || curve == .hlg || curve == .dLog2 || curve == .nLog,
                              "\(curve) has the shape")
                continue
            }
            restated += 1
            XCTAssertEqual(c.count, 6)
            for step in -100...1200 {
                let code = Float(step) / 1000
                let kernel = code <= c[4] ? (code - c[3]) * c[0] : exp(code * c[1] - c[2]) - c[5]
                let direct = curve.linear(code)
                XCTAssertEqual(kernel, direct, accuracy: max(2e-7, abs(direct) * 2e-6),
                               "\(curve) at code \(code)")
            }
        }
        XCTAssertEqual(restated, 6, "S-Log3, S-Log2, F-Log, F-Log2, V-Log and D-Log")
    }

    func testHLGAnchorsAndDeclaredHeadroom() {
        XCTAssertEqual(CameraLogCurve.hlgToLinear(0.75),
                       0.9, accuracy: 1e-5)
        XCTAssertEqual(CameraLogCurve.hlgToLinear(1),
                       0.9 * HLGSceneTransfer.headroom, accuracy: 1e-4)
        XCTAssertEqual(HLGSceneTransfer.headroom, 3.7745, accuracy: 1e-3)
        XCTAssertNil(CameraLogEncoding.appleLog.declaredHeadroom)
        XCTAssertNil(CameraLogEncoding.appleLog2.declaredHeadroom)
        XCTAssertNil(CameraLogEncoding.slog3.declaredHeadroom)
        XCTAssertNil(CameraLogEncoding.flog.declaredHeadroom)
        XCTAssertNil(CameraLogEncoding.flog2.declaredHeadroom)
        XCTAssertNil(CameraLogEncoding.flog2C.declaredHeadroom)
        XCTAssertNil(CameraLogEncoding.vlog.declaredHeadroom)
        XCTAssertNil(CameraLogEncoding.dlog.declaredHeadroom)
        XCTAssertNil(CameraLogEncoding.dlog2.declaredHeadroom)
        XCTAssertNil(CameraLogEncoding.nlog.declaredHeadroom)
        XCTAssertEqual(CameraLogEncoding.hlg.declaredHeadroom,
                       HLGSceneTransfer.headroom)
    }

    // MARK: Gamut matrices

    func testGamutMatricesPreserveWhite() {
        let gamuts: [(String, CameraGamut)] = [
            ("Rec.2020", .rec2020), ("S-Gamut3.Cine", .sGamut3Cine),
            ("S-Gamut", .sGamut), ("F-Gamut C", .fGamutC), ("V-Gamut", .vGamut),
            ("D-Gamut", .dGamut), ("D-Gamut 2", .dGamut2),
            ("Display P3", .displayP3),
        ]
        for (name, gamut) in gamuts {
            let m = gamut.toDisplayP3
            for row in 0..<3 {
                let sum = m[row * 3] + m[row * 3 + 1] + m[row * 3 + 2]
                XCTAssertEqual(sum, 1, accuracy: 1e-9, "\(name) row \(row)")
            }
        }
    }

    func testDisplayP3MatrixIsIdentity() {
        let m = CameraGamut.displayP3.toDisplayP3
        let identity: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
        for i in 0..<9 {
            XCTAssertEqual(m[i], identity[i], accuracy: 1e-9, "element \(i)")
        }
    }

    // MARK: The contract types travel

    func testSourceLightRoundTripsThroughJSON() throws {
        let light = SourceLight(
            domain: .sceneLinear(colorSpace: .displayP3Linear),
            transferFunction: .appleLog,
            primaries: CameraGamut.rec2020.primaries,
            camera: CameraIdentity(make: "Apple", model: "iPhone 15 Pro"),
            asShotIlluminant: WhiteBalance(kelvin: 5600, tint: 3),
            exposure: ExposureMetadata(time: 1 / 48, aperture: 1.8, speed: 400),
            normalization: .sceneReflectance)
        let decoded = try JSONDecoder().decode(
            SourceLight.self, from: JSONEncoder().encode(light))
        XCTAssertEqual(decoded, light)
        let layer = SourceLight(domain: .filmLayerExposure(stockID: "k200"),
                                transferFunction: .linear)
        let layerDecoded = try JSONDecoder().decode(
            SourceLight.self, from: JSONEncoder().encode(layer))
        XCTAssertEqual(layerDecoded.domain, .filmLayerExposure(stockID: "k200"))
    }

    func testCameraEncodingDeclaresTheEngineWorkingSpace() {
        for encoding in CameraLogEncoding.allCases {
            XCTAssertEqual(
                encoding.sourceLight.domain,
                .sceneLinear(colorSpace: .rec2020Linear),
                "\(encoding) declared a different space from its converter output")
        }
    }

    func testCameraEncodingTable() {
        XCTAssertEqual(CameraLogEncoding.appleLog.curve, .appleLog)
        XCTAssertEqual(CameraLogEncoding.appleLog.gamut, .rec2020)
        XCTAssertEqual(CameraLogEncoding.appleLog2.curve, .appleLog)
        XCTAssertEqual(CameraLogEncoding.appleLog2.gamut, .appleWideGamut)
        XCTAssertEqual(CameraLogEncoding.appleLog2.transferFunction, .appleLog)
        XCTAssertEqual(CameraLogEncoding.appleLog2.sourceLight.primaries,
                       CameraGamut.appleWideGamut.primaries)
        XCTAssertEqual(CameraLogEncoding.slog3Cine.curve, .sLog3)
        XCTAssertEqual(CameraLogEncoding.slog3Cine.gamut, .sGamut3Cine)
        XCTAssertEqual(CameraLogEncoding.slog3.curve, .sLog3)
        XCTAssertEqual(CameraLogEncoding.slog3.gamut, .sGamut)
        XCTAssertEqual(CameraLogEncoding.slog2.curve, .sLog2)
        XCTAssertEqual(CameraLogEncoding.slog2.gamut, .sGamut)
        XCTAssertEqual(CameraLogEncoding.flog.curve, .fLog)
        XCTAssertEqual(CameraLogEncoding.flog.gamut, .fGamut)
        XCTAssertEqual(CameraLogEncoding.flog2.curve, .fLog2)
        XCTAssertEqual(CameraLogEncoding.flog2.gamut, .fGamut)
        XCTAssertEqual(CameraLogEncoding.flog2C.curve, .fLog2)
        XCTAssertEqual(CameraLogEncoding.flog2C.gamut, .fGamutC)
        XCTAssertEqual(CameraLogEncoding.hlg.curve, .hlg)
        XCTAssertEqual(CameraLogEncoding.hlg.gamut, .rec2020)
        XCTAssertEqual(CameraLogEncoding.vlog.curve, .vLog)
        XCTAssertEqual(CameraLogEncoding.vlog.gamut, .vGamut)
        XCTAssertEqual(CameraLogEncoding.vlog.transferFunction, .vLog)
        XCTAssertEqual(CameraLogEncoding.dlog.curve, .dLog)
        XCTAssertEqual(CameraLogEncoding.dlog.gamut, .dGamut)
        XCTAssertEqual(CameraLogEncoding.dlog.transferFunction, .dLog)
        XCTAssertEqual(CameraLogEncoding.dlog2.curve, .dLog2)
        XCTAssertEqual(CameraLogEncoding.dlog2.gamut, .dGamut2)
        XCTAssertEqual(CameraLogEncoding.dlog2.transferFunction, .dLog2)
        XCTAssertEqual(CameraLogEncoding.nlog.curve, .nLog)
        XCTAssertEqual(CameraLogEncoding.nlog.gamut, .rec2020)
        XCTAssertEqual(CameraLogEncoding.nlog.transferFunction, .nLog)
    }

    func testDJIDGamutAndDGamut2MatchPublishedMatrices() {
        let dGamutExpected: [Double] = [
            1.016654744, 0.064971985, -0.081626729,
            0.025057710, 1.183829200, -0.208886910,
            -0.017871885, -0.109710360, 1.127582244,
        ]
        for (index, value) in dGamutExpected.enumerated() {
            XCTAssertEqual(CameraGamut.dGamut.toRec2020[index], value, accuracy: 1e-8, "D-Gamut element \(index)")
        }
        let dGamut2Expected: [Double] = [
            1.098719915, -0.024047571, -0.074672344,
            -0.057400459, 1.248490745, -0.191090286,
            0.001518764, -0.033033922, 1.031515158,
        ]
        for (index, value) in dGamut2Expected.enumerated() {
            XCTAssertEqual(CameraGamut.dGamut2.toRec2020[index], value, accuracy: 1e-8, "D-Gamut 2 element \(index)")
        }
    }

    /// V-Gamut solved against Rec.2020, D65 on both sides. The expected values come from the
    /// V-Gamut-to-XYZ matrix Panasonic prints in the reference manual, so they also check that the
    /// primaries here reproduce it.
    func testVGamutMatchesThePublishedMatrix() {
        let expected: [Double] = [
            1.076352126, -0.013145437, -0.063208344,
            -0.031860797, 1.151052195, -0.119190776,
            -0.007931857, -0.034802691, 1.042734766,
        ]
        let matrix = CameraGamut.vGamut.toRec2020
        for (index, value) in expected.enumerated() {
            XCTAssertEqual(matrix[index], value, accuracy: 2e-6, "element \(index)")
        }
    }

    /// Apple Wide Gamut as published for Apple Log 2 (and carried into the ACES CSC transforms
    /// and the OCIO studio config), solved against Rec.2020 with D65 on both sides.
    func testAppleWideGamutMatchesThePublishedPrimaries() {
        let primaries = CameraGamut.appleWideGamut.primaries
        XCTAssertEqual(primaries.rx, 0.725); XCTAssertEqual(primaries.ry, 0.301)
        XCTAssertEqual(primaries.gx, 0.221); XCTAssertEqual(primaries.gy, 0.814)
        XCTAssertEqual(primaries.bx, 0.068); XCTAssertEqual(primaries.by, -0.076)

        let expected: [Double] = [
            1.028100938, 0.098978818, -0.127079756,
            0.002520342, 1.170849643, -0.173369985,
            -0.022087573, -0.064050383, 1.086137957,
        ]
        let matrix = CameraGamut.appleWideGamut.toRec2020
        for (index, value) in expected.enumerated() {
            XCTAssertEqual(matrix[index], value, accuracy: 1e-8, "element \(index)")
        }
        // D65 to D65: the recorded white is the working white.
        for row in 0..<3 {
            XCTAssertEqual(matrix[row * 3] + matrix[row * 3 + 1] + matrix[row * 3 + 2],
                           1, accuracy: 1e-12)
        }
        // The recorded blue and red lie outside Rec.2020, which is the point of the gamut.
        XCTAssertLessThan(matrix[2], 0)
        XCTAssertLessThan(matrix[5], 0)
        XCTAssertLessThan(matrix[6], 0)
    }
}
