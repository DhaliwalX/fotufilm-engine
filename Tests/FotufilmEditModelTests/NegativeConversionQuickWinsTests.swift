import XCTest
@testable import FotufilmCore
@testable import FotufilmEditModel

final class NegativeConversionQuickWinsTests: XCTestCase {
    private func sampleColorStock() throws -> FilmStock {
        try XCTUnwrap(FilmStock.negativeStock(id: FilmStock.genericColorNegativeID))
    }

    private func sampleMonoStock() throws -> FilmStock {
        try XCTUnwrap(FilmStock.negativeStock(id: FilmStock.genericMonochromeNegativeID))
    }

    func testGenericNegativeStocksStayOutsidePositiveCatalogueAndUnlockAllMedia() throws {
        // Must not pollute positive film presetIDs.
        XCTAssertFalse(FilmStock.presetIDs.contains(FilmStock.genericColorNegativeID))
        XCTAssertFalse(FilmStock.presetIDs.contains(FilmStock.genericMonochromeNegativeID))

        let color = try NegativeScanPrint.film(FilmStock.genericColorNegativeID)
        let bw = try NegativeScanPrint.film(FilmStock.genericMonochromeNegativeID)
        XCTAssertFalse(color.isMonochrome)
        XCTAssertFalse(color.isReversal)
        XCTAssertTrue(bw.isMonochrome)
        XCTAssertFalse(bw.isReversal)

        // Verify generic-bw matches film_scanner.cpp's 0.15 flat base + sloped silver dye (1.0 -> 0.85 total across 3 equal rows).
        let bwDef = try XCTUnwrap(FilmStock.genericNegativeDefinitions[FilmStock.genericMonochromeNegativeID])
        if case let .separatedBase(_, dyes, minD) = bwDef.spectral {
            XCTAssertEqual(minD[0], 0.15, accuracy: 1e-4)
            XCTAssertEqual(minD[80], 0.15, accuracy: 1e-4)
            XCTAssertEqual(dyes[0][0] + dyes[1][0] + dyes[2][0], 1.0, accuracy: 1e-4)
            XCTAssertEqual(dyes[0][80] + dyes[1][80] + dyes[2][80], 0.85, accuracy: 1e-4)
        } else {
            XCTFail("generic-bw must use separatedBase spectral representation")
        }

        let colorMedia = Set(PrintPaper.choices(for: color))
        XCTAssertTrue(colorMedia.contains(.screen))
        XCTAssertTrue(colorMedia.contains(.labScan))
        XCTAssertTrue(colorMedia.contains(.crystalArchive))
        XCTAssertTrue(colorMedia.contains(.enduraPremier))
        XCTAssertTrue(colorMedia.contains(.vision2383))
        XCTAssertTrue(colorMedia.contains(.telecine))
        XCTAssertTrue(colorMedia.contains(.cineonLog))

        let bwMedia = Set(PrintPaper.choices(for: bw))
        XCTAssertTrue(bwMedia.contains(.screen))
        XCTAssertTrue(bwMedia.contains(.labScan))
        XCTAssertTrue(bwMedia.contains(.cineonLog))

        // Generic stocks in WebStockCatalogue must declare layeredTransport: false.
        let entries = try WebStockCatalogue.entries()
        for id in [FilmStock.genericColorNegativeID, FilmStock.genericMonochromeNegativeID] {
            let entry = try XCTUnwrap(entries.first { ($0["id"] as? String) == id }, "Missing \(id) in WebStockCatalogue")
            XCTAssertEqual(entry["layeredTransport"] as? Bool, false)
        }
    }

    func testTwoPointCrossoverSolvesShadowAndHighlightNeutralsRegardlessOfPickOrder() throws {
        let stock = try sampleColorStock()

        // Simulate two true greys at -1.0 stops (shadow) and +2.0 stops (highlight) whose scan
        // suffered red flattening (x0.85) and blue steepening (x1.18) plus color cast.
        let hLo: Float = -1.0 * log10(2)
        let hHi: Float = 2.0 * log10(2)

        let cast = SIMD3<Float>(0.18, 0.0, -0.15)
        let trueLo = SIMD3<Float>((0..<3).map {
            stock.curves[$0].density(logExposure: hLo + cast[$0]) - stock.curves[$0].dMin
        })
        let trueHi = SIMD3<Float>((0..<3).map {
            stock.curves[$0].density(logExposure: hHi + cast[$0]) - stock.curves[$0].dMin
        })
        let distort = SIMD3<Float>(0.85, 1.0, 1.18)
        let scannedLo = trueLo * distort
        let scannedHi = trueHi * distort

        let solved = ApproximateNegativeScan.crossoverSolve(stock: stock, first: scannedLo, second: scannedHi)
        XCTAssertTrue(solved.locked)
        XCTAssertFalse(solved.clamped)
        XCTAssertNil(solved.rejected)

        let solvedReversed = try XCTUnwrap(ApproximateNegativeScan.crossoverGains(
            stock: stock, first: scannedHi, second: scannedLo))
        XCTAssertEqual(solved.gains.x, solvedReversed.x, accuracy: 1e-4)
        XCTAssertEqual(solved.gains.z, solvedReversed.z, accuracy: 1e-4)

        // Recovered gains should approximately invert `distort` (`1/0.85 ≈ 1.176`, `1/1.18 ≈ 0.847`).
        XCTAssertEqual(solved.gains.x, 1 / distort.x, accuracy: 0.03)
        XCTAssertEqual(solved.gains.y, 1.0, accuracy: 1e-5)
        XCTAssertEqual(solved.gains.z, 1 / distort.z, accuracy: 0.03)

        // With balanceTable applied, both points land on the film's neutral grey curve!
        let expShift = ApproximateNegativeScan.exposure(stock: stock, read: scannedHi * solved.gains)
        let cal = try ApproximateNegativeScan(stock: stock, border: .one, gains: solved.gains,
                                              exposure: expShift, weights: nil)
        let loBalanced = SIMD3<Float>((0..<3).map { c in
            stock.curves[c].dMin + solved.gains[c] * scannedLo[c] + cal.balance(record: c, read: scannedLo[c])
        })
        let hiBalanced = SIMD3<Float>((0..<3).map { c in
            stock.curves[c].dMin + solved.gains[c] * scannedHi[c] + cal.balance(record: c, read: scannedHi[c])
        })
        let expectedLo = SIMD3<Float>((0..<3).map { stock.curves[$0].density(logExposure: hLo) })
        let expectedHi = SIMD3<Float>((0..<3).map { stock.curves[$0].density(logExposure: hHi) })
        for c in 0..<3 {
            XCTAssertEqual(loBalanced[c], expectedLo[c], accuracy: 0.015, "Shadow channel \(c)")
            XCTAssertEqual(hiBalanced[c], expectedHi[c], accuracy: 0.015, "Highlight channel \(c)")
        }
    }

    func testTwoPointCrossoverThresholdsShrinkageClampingAndRollParity() throws {
        let stock = try sampleColorStock()
        // Shadow too thin (< 0.08 D) must reject with "tooThin".
        let thin = ApproximateNegativeScan.crossoverSolve(
            stock: stock, first: SIMD3(0.04, 0.04, 0.04), second: SIMD3(0.8, 0.8, 0.8))
        XCTAssertFalse(thin.locked)
        XCTAssertEqual(thin.rejected, "tooThin")

        // Separation too narrow (< 0.20 D) must reject with "tooClose".
        let close = ApproximateNegativeScan.crossoverSolve(
            stock: stock, first: SIMD3(0.40, 0.40, 0.40), second: SIMD3(0.55, 0.55, 0.55))
        XCTAssertFalse(close.locked)
        XCTAssertEqual(close.rejected, "tooClose")

        // Narrow valid separation (0.24 D in 0.20...0.35 D) applies smooth shrinkage toward 1.0.
        let narrow = ApproximateNegativeScan.crossoverSolve(
            stock: stock, first: SIMD3(0.30, 0.30, 0.30), second: SIMD3(0.48, 0.54, 0.60))
        let wide = ApproximateNegativeScan.crossoverSolve(
            stock: stock, first: SIMD3(0.30, 0.30, 0.30), second: SIMD3(0.75, 0.90, 1.05))
        XCTAssertTrue(narrow.locked)
        XCTAssertTrue(wide.locked)
        XCTAssertLessThan(abs(narrow.gains.x - 1), abs(wide.gains.x - 1) + 0.05)

        // Extreme distortion hits contrastRange clamp and reports clamped == true.
        let extreme = ApproximateNegativeScan.crossoverSolve(
            stock: stock, first: SIMD3(0.20, 0.20, 0.20), second: SIMD3(0.38, 1.00, 1.70))
        XCTAssertTrue(extreme.locked)
        XCTAssertTrue(extreme.clamped)

        // Roll mode with a valid roll neutral must NOT override roll calibration with 2-point frame picks.
        let setup = NegativeScanSetup(light: .white, camera: .generic)
        let roll = ApproximateNegativeScan.RollBalance(
            colour: [1.0, 1.0], frames: 8, level: 1.0,
            slopes: [0.95, 1.05], average: [0.6, 0.6, 0.6])
        let tones = ApproximateNegativeScan.Tones(
            denseEnd: SIMD3(1.1, 1.0, 0.9),
            picked: SIMD3(0.90, 0.85, 0.70),
            shadowPicked: SIMD3(0.25, 0.30, 0.35),
            midtone: SIMD3(0.55, 0.50, 0.45)
        )
        let rollBal = ApproximateNegativeScan.balance(
            stock: stock, setup: setup, separation: 1, mode: .roll, tones: tones, roll: roll)
        let rollNoPicks = ApproximateNegativeScan.balance(
            stock: stock, setup: setup, separation: 1, mode: .roll,
            tones: ApproximateNegativeScan.Tones(denseEnd: tones.denseEnd, midtone: tones.midtone),
            roll: roll)
        XCTAssertEqual(rollBal.gains.x, rollNoPicks.gains.x, accuracy: 1e-5)
        XCTAssertEqual(rollBal.gains.z, rollNoPicks.gains.z, accuracy: 1e-5)
    }

    func testBalanceStrengthScalesOnlyExposureLeavingCalibrationGainsIntact() throws {
        let stock = try sampleColorStock()
        let setup = NegativeScanSetup(light: .white, camera: .generic)
        // Use 2-point crossover so autoGains != 1.0 and verify Balance Strength preserves gains!
        let tones = ApproximateNegativeScan.Tones(
            denseEnd: SIMD3(1.1, 1.0, 0.9),
            picked: SIMD3(0.92, 0.82, 0.70),
            shadowPicked: SIMD3(0.32, 0.25, 0.24),
            midtone: SIMD3(0.55, 0.50, 0.45)
        )

        let full = ApproximateNegativeScan.balance(
            stock: stock, setup: setup, separation: 1, mode: .frame, tones: tones, balanceStrength: 1)
        let half = ApproximateNegativeScan.balance(
            stock: stock, setup: setup, separation: 1, mode: .frame, tones: tones, balanceStrength: 0.5)
        let zero = ApproximateNegativeScan.balance(
            stock: stock, setup: setup, separation: 1, mode: .frame, tones: tones, balanceStrength: 0)

        // Exposure scales linearly with balanceStrength.
        XCTAssertEqual(zero.exposure, .zero)
        XCTAssertEqual(half.exposure.x, full.exposure.x * 0.5, accuracy: 1e-5)
        XCTAssertEqual(half.exposure.z, full.exposure.z * 0.5, accuracy: 1e-5)

        // Calibration crossover gains MUST stay strictly intact regardless of Balance Strength!
        XCTAssertNotEqual(full.gains.x, 1.0, accuracy: 0.01)
        XCTAssertEqual(half.gains.x, full.gains.x, accuracy: 1e-5)
        XCTAssertEqual(half.gains.z, full.gains.z, accuracy: 1e-5)
        XCTAssertEqual(zero.gains.x, full.gains.x, accuracy: 1e-5)
        XCTAssertEqual(zero.gains.z, full.gains.z, accuracy: 1e-5)

        // Manual R/B slopes apply even in `.none` mode.
        let trimmed = ApproximateNegativeScan.balance(
            stock: stock, setup: setup, separation: 1, mode: .none, tones: tones,
            slopes: SIMD2(1.12, 0.88))
        XCTAssertEqual(trimmed.gains.x, 1.12, accuracy: 1e-5)
        XCTAssertEqual(trimmed.gains.y, 1.0, accuracy: 1e-5)
        XCTAssertEqual(trimmed.gains.z, 0.88, accuracy: 1e-5)
    }

    func testAutoTimingModesBehaveDistinctlyForNightBrightAndFixedFrames() throws {
        let dw = ApproximateNegativeScan.diffuseWhiteStops
        // Night frame: densest highlight sits at +0.6 stops, midtone at -2.2 stops.
        XCTAssertEqual(ApproximateNegativeScan.meteredHighlight(0.6, midtone: -2.2, mode: .standard), 0.6, accuracy: 1e-4)
        XCTAssertEqual(ApproximateNegativeScan.meteredHighlight(0.6, midtone: -2.2, mode: .night), dw, accuracy: 1e-4)
        XCTAssertEqual(ApproximateNegativeScan.meteredHighlight(0.6, midtone: -2.2, mode: .fixed), dw, accuracy: 1e-4)

        // High-contrast sunlit scene: dense highlight at +6.0 stops, midtone at 0.0 stops.
        XCTAssertEqual(ApproximateNegativeScan.meteredHighlight(6.0, midtone: 0.0, mode: .standard), 4.0, accuracy: 1e-4)
        XCTAssertEqual(ApproximateNegativeScan.meteredHighlight(6.0, midtone: 0.0, mode: .highlights), 6.0, accuracy: 1e-4)
        XCTAssertEqual(ApproximateNegativeScan.meteredHighlight(6.0, midtone: 0.0, mode: .fixed), dw, accuracy: 1e-4)
    }

    func testBacklightAnchorAvoidsDoubleMaskOnEstimatedBaseAndFlagsClipping() throws {
        let stock = try sampleColorStock()
        let setup = NegativeScanSetup(light: .white, camera: .generic)
        let backlight = SIMD3<Float>(0.92, 0.90, 0.88)
        let expectedTrans = NegativeScanModel(stock: stock, setup: setup).clear
        let eff = ApproximateNegativeScan.clearFilm(fromBacklight: backlight, stock: stock, setup: setup)
        for c in 0..<3 {
            XCTAssertEqual(eff[c], backlight[c] * expectedTrans[c], accuracy: 1e-5)
        }
        // Orange mask must attenuate blue most and red least.
        XCTAssertGreaterThan(eff.x / backlight.x, eff.y / backlight.y)
        XCTAssertGreaterThan(eff.y / backlight.y, eff.z / backlight.z)

        // Estimated border MUST NOT have the orange mask subtracted a second time!
        let neg = WebNativeEdit.Negative(reading: 2, borderAnchor: .backlight)
        let estimatedBase = SIMD3<Float>(0.72, 0.36, 0.19)
        let kept = neg.effectiveBorder(estimatedBase, stock: stock, fromEstimated: true)
        XCTAssertEqual(kept.x, estimatedBase.x, accuracy: 1e-6)
        XCTAssertEqual(kept.y, estimatedBase.y, accuracy: 1e-6)
        XCTAssertEqual(kept.z, estimatedBase.z, accuracy: 1e-6)

        // Clipping detector catches lamp channels >= 0.995.
        XCTAssertFalse(ApproximateNegativeScan.isClippedBacklight(backlight))
        XCTAssertTrue(ApproximateNegativeScan.isClippedBacklight(SIMD3(0.997, 0.92, 0.88)))
    }

    func testDiagnosticsResidualsPlainDiagnosticsAndRoundTrip() throws {
        let stock = try sampleColorStock()
        var neg = WebNativeEdit.Negative(
            border: [0.996, 0.94, 0.92],
            reading: 2,
            balance: .frame,
            neutral: [0.06, 0.03, 0.02],
            shadowNeutral: [0.32, 0.13, 0.075],
            borderAnchor: .backlight,
            balanceStrength: 1.0,
            timing: .night,
            flareRGB: [0.012, 0.006, 0.002]
        )
        let encoded = try JSONEncoder().encode(neg)
        let decoded = try JSONDecoder().decode(WebNativeEdit.Negative.self, from: encoded)
        XCTAssertEqual(decoded, neg)
        XCTAssertFalse(decoded.measuresFlare)

        let frameLight = SIMD3<Float>(0.4, 0.2, 0.1)
        let rawAnchor = SIMD3<Float>(0.996, 0.94, 0.92)
        let effBorder = decoded.effectiveBorder(rawAnchor, stock: stock, fromEstimated: false)
        let stray = decoded.strayLight(border: effBorder, frameLight: frameLight, holder: nil)
        XCTAssertEqual(stray.x, 0.4 * 0.012, accuracy: 1e-5)
        XCTAssertEqual(stray.y, 0.2 * 0.006, accuracy: 1e-5)
        XCTAssertEqual(stray.z, 0.1 * 0.002, accuracy: 1e-5)

        let diag = decoded.diagnostics(
            stock: stock, border: effBorder, anchorRGB: rawAnchor,
            denseEnd: SIMD3(0.95, 0.90, 0.85), average: SIMD3(0.55, 0.52, 0.48),
            midtone: SIMD3(0.45, 0.42, 0.40), flare: stray, frameLight: frameLight,
            holderDetected: true)
        XCTAssertTrue(diag.anchorClipped)
        XCTAssertEqual(diag.baseDensities.count, 3)
        XCTAssertGreaterThan(diag.baseDensities[2], diag.baseDensities[0])
        XCTAssertEqual(diag.rawResiduals.count, 2)
        XCTAssertEqual(diag.correctedResiduals.count, 2)
        XCTAssertEqual(diag.correctedResiduals[0].count, 17)
        // At 100% balanceStrength with no manual slope trims, straight-line residuals above the toe collapse near 0!
        for c in 0..<2 {
            let maxCorr = diag.correctedResiduals[c].dropFirst(4).map { abs($0) }.max() ?? 1
            XCTAssertLessThan(maxCorr, 0.02, "Residual channel \(c) should collapse near 0")
        }
        XCTAssertTrue(diag.holderDetected)
        XCTAssertEqual(diag.timing, .night)
        XCTAssertTrue(diag.crossoverLocked)

        // Plain mode diagnostics also populate completely!
        let plainDiag = decoded.plainDiagnostics(
            border: effBorder, anchorRGB: rawAnchor,
            denseEnd: SIMD3(0.95, 0.90, 0.85), average: SIMD3(0.55, 0.52, 0.48),
            midtone: SIMD3(0.45, 0.42, 0.40), flare: stray, frameLight: frameLight,
            holderDetected: true)
        XCTAssertTrue(plainDiag.anchorClipped)
        XCTAssertEqual(plainDiag.rawResiduals.count, 2)
        XCTAssertEqual(plainDiag.correctedResiduals.count, 2)
        XCTAssertEqual(plainDiag.timing, .night)

        // Legacy negative JSON without any new fields must decode cleanly with defaults.
        let legacyJSON = #"{"border":[0.8,0.4,0.2],"reading":2,"scanLight":"white"}"#
        let legacy = try JSONDecoder().decode(WebNativeEdit.Negative.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(legacy.measuresFlare)
        XCTAssertEqual(legacy.resolvedBorderAnchor, .filmBase)
        XCTAssertEqual(legacy.resolvedTiming, .standard)
        XCTAssertEqual(legacy.resolvedBalanceStrength, 1.0)
        XCTAssertEqual(legacy.resolvedSlopes, .one)
        XCTAssertEqual(legacy.resolvedChromaDenoise, 0.0)
        XCTAssertEqual(legacy.resolvedLumaDenoise, 0.0)
        neg.flareRGB = nil
        XCTAssertTrue(neg.measuresFlare)
    }

    func testScanDenoiseMathEdgeAndHolderPreservation() throws {
        // 1. JSON round-trip & validation for chromaDenoise / lumaDenoise / denoiseDetail / denoiseSize.
        XCTAssertEqual(NegativeScanDenoise.defaultChroma, 0.5, accuracy: 1e-6)
        let neg = WebNativeEdit.Negative(reading: 2, chromaDenoise: 0.65, lumaDenoise: 0.30,
                                         denoiseDetail: 0.72, denoiseSize: 0.35)
        let decoded = try JSONDecoder().decode(WebNativeEdit.Negative.self,
                                               from: JSONEncoder().encode(neg))
        XCTAssertEqual(decoded.resolvedChromaDenoise, 0.65, accuracy: 1e-6)
        XCTAssertEqual(decoded.resolvedLumaDenoise, 0.30, accuracy: 1e-6)
        XCTAssertEqual(decoded.resolvedDenoiseDetail, 0.72, accuracy: 1e-6)
        XCTAssertEqual(decoded.resolvedDenoiseSize, 0.35, accuracy: 1e-6)
        XCTAssertTrue(neg.readingKey.contains("0.65"))
        XCTAssertTrue(neg.readingKey.contains("0.72"))
        XCTAssertTrue(neg.readingKey.contains("0.35"))
        XCTAssertThrowsError(try JSONDecoder().decode(
            WebNativeEdit.Negative.self,
            from: Data(#"{"chromaDenoise":1.5}"#.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(
            WebNativeEdit.Negative.self,
            from: Data(#"{"lumaDenoise":-0.1}"#.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(
            WebNativeEdit.Negative.self,
            from: Data(#"{"denoiseDetail":1.2}"#.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(
            WebNativeEdit.Negative.self,
            from: Data(#"{"denoiseSize":-0.05}"#.utf8)))

        // 2. Deterministic noisy color density field with a sharp luminance step at x = 24 and
        //    an opaque holder strip on y = 0..1 (D = 4.0).
        let w = 48, h = 48, count = w * h
        func hashNoise(_ x: Int, _ y: Int, _ c: Int) -> Float {
            var v = UInt32(truncatingIfNeeded: x &* 374761393 &+ y &* 668265263 &+ c &* 1442695041)
            v = (v ^ (v >> 13)) &* 1274126177
            v ^= (v >> 16)
            return (Float(v & 0xFFFF) / 32767.5) - 1.0 // [-1, 1]
        }
        var basePlanes = [[Float]](repeating: [Float](repeating: 0, count: count), count: 3)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                if y < 2 {
                    // Opaque holder strip
                    basePlanes[0][i] = 4.0; basePlanes[1][i] = 4.0; basePlanes[2][i] = 4.0
                } else {
                    let baseY: Float = x < 24 ? 0.30 : 1.05
                    let nL = 0.035 * hashNoise(x, y, 0)
                    let nU = 0.085 * hashNoise(x, y, 1)
                    let nV = 0.110 * hashNoise(x, y, 2)
                    let m = (baseY + nL) - 0.28 * nU - 0.16 * nV
                    basePlanes[0][i] = m + nU
                    basePlanes[1][i] = m
                    basePlanes[2][i] = m + nV
                }
            }
        }

        // Zero denoise is exact bit-for-bit identity.
        var zero = basePlanes
        NegativeScanDenoise.filterNetDensities(&zero, width: w, height: h,
                                               isMonochrome: false, chroma: 0, luma: 0)
        XCTAssertEqual(zero, basePlanes)

        func stats(_ p: [[Float]], xs: Range<Int>, ys: Range<Int>) -> (meanY: Float, stdY: Float, stdU: Float, stdV: Float) {
            var yVals: [Float] = [], uVals: [Float] = [], vVals: [Float] = []
            for y in ys {
                for x in xs {
                    let i = y * w + x
                    let c = p[0][i], m = p[1][i], yv = p[2][i]
                    yVals.append(0.28 * c + 0.56 * m + 0.16 * yv)
                    uVals.append(c - m)
                    vVals.append(yv - m)
                }
            }
            func std(_ a: [Float]) -> (Float, Float) {
                let mean = a.reduce(0, +) / Float(a.count)
                let varSum = a.reduce(0) { $0 + ($1 - mean) * ($1 - mean) }
                return (mean, sqrt(varSum / Float(a.count)))
            }
            let (my, sy) = std(yVals)
            let (_, su) = std(uVals)
            let (_, sv) = std(vVals)
            return (my, sy, su, sv)
        }

        let beforeLeft = stats(basePlanes, xs: 4..<20, ys: 6..<44)
        let beforeRight = stats(basePlanes, xs: 28..<44, ys: 6..<44)

        // Chroma-only denoise: cuts opponent chroma noise > 65%, preserves luminance Y exactly,
        // preserves step-edge & holder isolation!
        var chromaOnly = basePlanes
        NegativeScanDenoise.filterNetDensities(&chromaOnly, width: w, height: h,
                                               isMonochrome: false, chroma: 0.85, luma: 0)
        let afterChromaLeft = stats(chromaOnly, xs: 4..<20, ys: 6..<44)
        XCTAssertLessThan(afterChromaLeft.stdU, beforeLeft.stdU * 0.35, "u chroma noise must drop > 65%")
        XCTAssertLessThan(afterChromaLeft.stdV, beforeLeft.stdV * 0.35, "v chroma noise must drop > 65%")
        XCTAssertEqual(afterChromaLeft.stdY, beforeLeft.stdY, accuracy: 1e-4, "chroma-only must preserve luminance grain")
        // Holder row untouched and row y=2 next to holder never pulled toward D=4.0!
        XCTAssertEqual(chromaOnly[0][w / 2], 4.0)
        XCTAssertLessThan(chromaOnly[0][2 * w + 10], 0.8, "holder must not bleed into adjacent film")

        // Luma-only denoise on monochrome: cuts grain variance while keeping sharp edge jump intact.
        var monoPlanes = [[Float](repeating: 0, count: count)]
        for i in 0..<count { monoPlanes[0][i] = 0.28 * basePlanes[0][i] + 0.56 * basePlanes[1][i] + 0.16 * basePlanes[2][i] }
        var monoOut = monoPlanes
        NegativeScanDenoise.filterNetDensities(&monoOut, width: w, height: h,
                                               isMonochrome: true, chroma: 0.9, luma: 0.70)
        let afterMonoLeft = stats([monoOut[0], monoOut[0], monoOut[0]], xs: 4..<20, ys: 6..<44)
        let afterMonoRight = stats([monoOut[0], monoOut[0], monoOut[0]], xs: 28..<44, ys: 6..<44)
        XCTAssertLessThan(afterMonoLeft.stdY, beforeLeft.stdY * 0.55, "mono luma denoise must reduce grain std")
        let edgeBefore = beforeRight.meanY - beforeLeft.meanY
        let edgeAfter = afterMonoRight.meanY - afterMonoLeft.meanY
        XCTAssertGreaterThan(edgeAfter, edgeBefore * 0.95, "luma denoise must preserve hard edge contrast")
        // Verify edge pixel itself (x=23 vs x=24) stayed sharp!
        let jumpAtEdge = monoOut[0][24 * w + 24] - monoOut[0][24 * w + 23]
        XCTAssertGreaterThan(jumpAtEdge, 0.60, "edge-preserving bilateral filter must not blur sharp step")
    }

    func testScanDenoiseV2InvariantsSpeckleBandingAndOctaves() throws {
        // 1. Single-pixel +0.20 D chroma speckle crushed > 50% even at 30% chroma strength.
        let w = 48, h = 48, count = w * h
        var speckle = [[Float]](repeating: [Float](repeating: 0.50, count: count), count: 3)
        let mid = 24 * w + 24
        speckle[0][mid] = 0.50 + 0.72 * 0.20 // +0.20 D in u = C - M at constant Y
        speckle[1][mid] = 0.50 - 0.28 * 0.20
        speckle[2][mid] = 0.50 - 0.28 * 0.20
        var speckle30 = speckle
        NegativeScanDenoise.filterNetDensities(&speckle30, width: w, height: h,
                                               isMonochrome: false, chroma: 0.30, luma: 0)
        let uAfter30 = abs(speckle30[0][mid] - speckle30[1][mid])
        XCTAssertLessThan(uAfter30, 0.10, "5-tap median chroma guide must crush single-pixel speckle at 30% (got \(uAfter30))")

        // 2. Isoluminant 0.35 D chroma step edge stays sharp (> 80% of its step kept between
        // neighbouring pixels at 50%; the wide first octave costs a pixel-sharp edge a little).
        var iso = [[Float]](repeating: [Float](repeating: 0.50, count: count), count: 3)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let u: Float = x < 24 ? 0.0 : 0.35
                let m = 0.50 - 0.28 * u
                iso[0][i] = m + u; iso[1][i] = m; iso[2][i] = m
            }
        }
        var isoOut = iso
        NegativeScanDenoise.filterNetDensities(&isoOut, width: w, height: h,
                                               isMonochrome: false, chroma: 0.50, luma: 0)
        let uLeft = isoOut[0][24 * w + 23] - isoOut[1][24 * w + 23]
        let uRight = isoOut[0][24 * w + 24] - isoOut[1][24 * w + 24]
        XCTAssertGreaterThan(uRight - uLeft, 0.28, "isoluminant chroma edge must stay sharp (got \(uRight - uLeft))")

        // 2b. A small coloured detail (5 px disc, no brightness change) keeps its colour in a large
        // export, where the wide octaves reach far outside it.
        let dw = 160, dcount = dw * dw
        var disc = [[Float]](repeating: [Float](repeating: 0.50, count: dcount), count: 3)
        for y in 0..<dw {
            for x in 0..<dw where (x - 80) * (x - 80) + (y - 80) * (y - 80) <= 6 {
                let i = y * dw + x
                let m: Float = 0.50 - 0.28 * 0.45
                disc[0][i] = m + 0.45; disc[1][i] = m; disc[2][i] = m
            }
        }
        NegativeScanDenoise.filterNetDensities(&disc, width: dw, height: dw,
                                               fullWidth: 6000, fullHeight: 4000,
                                               isMonochrome: false, chroma: 0.50, luma: 0)
        let discU = disc[0][80 * dw + 80] - disc[1][80 * dw + 80]
        XCTAssertGreaterThan(discU, 0.36, "small coloured detail must keep its colour (got \(discU))")

        // 3. 4000 px export consecutive-octave check: ZERO 4 px frequency pass-band hole!
        var wave = [[Float]](repeating: [Float](repeating: 0.60, count: count), count: 3)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let u: Float = 0.10 * sin(Float(x) * .pi * 0.5) // 1/4 cycle/px (period 4 px)
                let m = 0.60 - 0.28 * u
                wave[0][i] = m + u; wave[1][i] = m; wave[2][i] = m
            }
        }
        NegativeScanDenoise.filterNetDensities(&wave, width: w, height: h,
                                               fullWidth: 4000, fullHeight: 4000,
                                               isMonochrome: false, chroma: 0.85, luma: 0)
        var peakWave: Float = 0
        for y in 16..<32 {
            for x in 16..<32 {
                let i = y * w + x
                peakWave = max(peakWave, abs(wave[0][i] - wave[1][i]))
            }
        }
        XCTAssertLessThan(peakWave, 0.025, "4000 px export must have no 4 px octave hole (got \(peakWave))")

        // 4. Physical scaling & Noise Size monotonicity.
        let halo1600 = NegativeScanDenoise.haloRadius(fullWidth: 1600, fullHeight: 1200, size: 0.5,
                                                      chroma: 0.5, luma: 0, isMonochrome: false)
        let halo3200 = NegativeScanDenoise.haloRadius(fullWidth: 3200, fullHeight: 2400, size: 0.5,
                                                      chroma: 0.5, luma: 0, isMonochrome: false)
        let haloSmall = NegativeScanDenoise.haloRadius(fullWidth: 2000, fullHeight: 1500, size: 0.0,
                                                       chroma: 0.5, luma: 0, isMonochrome: false)
        let haloLarge = NegativeScanDenoise.haloRadius(fullWidth: 2000, fullHeight: 1500, size: 1.0,
                                                       chroma: 0.5, luma: 0, isMonochrome: false)
        XCTAssertGreaterThan(halo3200, halo1600)
        XCTAssertGreaterThan(haloLarge, haloSmall)

        // 5. Detail Preservation monotonic behavior (lower detail cleans heavier moderate noise).
        var noisy = [[Float]](repeating: [Float](repeating: 0.45, count: count), count: 3)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                var v = UInt32(truncatingIfNeeded: x &* 374761393 &+ y &* 668265263 &+ 17)
                v = (v ^ (v >> 13)) &* 1274126177; v ^= (v >> 16)
                let n = (Float(v & 0xFFFF) / 32767.5) - 1.0
                let dL = 0.055 * n
                noisy[0][i] = 0.45 + dL; noisy[1][i] = 0.45 + dL; noisy[2][i] = 0.45 + dL
            }
        }
        var dLow = noisy, dHigh = noisy
        NegativeScanDenoise.filterNetDensities(&dLow, width: w, height: h,
                                               isMonochrome: false, chroma: 0, luma: 0.65, detail: 0.15)
        NegativeScanDenoise.filterNetDensities(&dHigh, width: w, height: h,
                                               isMonochrome: false, chroma: 0, luma: 0.65, detail: 0.85)
        func stdPlane(_ p: [Float]) -> Float {
            var vals: [Float] = []
            for y in 6..<42 { for x in 6..<42 { vals.append(p[y * w + x]) } }
            let mean = vals.reduce(0, +) / Float(vals.count)
            return sqrt(vals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(vals.count))
        }
        XCTAssertLessThan(stdPlane(dLow[1]), stdPlane(dHigh[1]),
                          "Lower Detail Preservation must smooth more aggressively than higher Detail Preservation")

        // 6. Banded-with-halo == Whole-frame bit-exact equivalence (both gross band and 300-row linear RGBA).
        let stock = try sampleColorStock()
        let border = SIMD3<Float>(0.80, 0.42, 0.22)
        let cal = try ApproximateNegativeScan(stock: stock, border: border,
                                              chromaDenoise: 0.70, lumaDenoise: 0.35,
                                              denoiseDetail: 0.55, denoiseSize: 0.60)
        var scanRGBA = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let off = (y * w + x) * 4
                var v = UInt32(truncatingIfNeeded: x &* 2246822519 &+ y &* 3266489917)
                v = (v ^ (v >> 15)) &* 668265263; v ^= (v >> 13)
                let n = (Float(v & 0xFFFF) / 32767.5) - 1.0
                let d: SIMD3<Float> = SIMD3(0.45 + 0.06 * n, 0.45 - 0.03 * n, 0.45 + 0.08 * n)
                scanRGBA[off] = border.x * pow(10, -d.x)
                scanRGBA[off + 1] = border.y * pow(10, -d.y)
                scanRGBA[off + 2] = border.z * pow(10, -d.z)
            }
        }
        let wholeGross = NegativeScanDenoise.filterScanToGrossDensities(
            rgba: scanRGBA, width: w, height: h, stock: stock, calibration: cal)
        let halo = NegativeScanDenoise.haloRadius(fullWidth: w, fullHeight: h,
                                                  size: cal.denoiseSize, chroma: cal.chromaDenoise,
                                                  luma: cal.lumaDenoise, isMonochrome: false)
        var bandedGross = [Float](repeating: 0, count: w * h * 4)
        let bandStep = 16
        for y0 in stride(from: 0, to: h, by: bandStep) {
            let y1 = min(h, y0 + bandStep)
            let srcY0 = max(0, y0 - halo)
            let srcY1 = min(h, y1 + halo)
            let slice = Array(scanRGBA[(srcY0 * w * 4)..<(srcY1 * w * 4)])
            var outBand = [Float](repeating: 0, count: w * (y1 - y0) * 4)
            slice.withUnsafeBufferPointer { sBuf in
                outBand.withUnsafeMutableBufferPointer { dBuf in
                    NegativeScanDenoise.filterScanBandToGrossDensities(
                        rgba: sBuf, width: w, bandHeight: srcY1 - srcY0,
                        fullWidth: w, fullHeight: h,
                        cropRows: (y0 - srcY0)..<(y1 - srcY0),
                        stock: stock, calibration: cal, into: dBuf)
                }
            }
            bandedGross.replaceSubrange((y0 * w * 4)..<(y1 * w * 4), with: outBand)
        }
        var maxBandDiff: Float = 0
        for i in 0..<wholeGross.grossRGBA.count {
            maxBandDiff = max(maxBandDiff, abs(wholeGross.grossRGBA[i] - bandedGross[i]))
        }
        XCTAssertLessThan(maxBandDiff, 1e-6, "Banded-with-halo gross density must match whole frame exactly (got \(maxBandDiff))")

        // 7. Rolling-halo filterLinearScanRGBA across the 256-row band seam (300-row scan) has zero seam!
        let rw = 32, rh = 300
        var linRGBA = [Float](repeating: 1, count: rw * rh * 4)
        for y in 0..<rh {
            for x in 0..<rw {
                let off = (y * rw + x) * 4
                let n: Float = ((x * 7 + y * 13) % 2 == 0) ? 0.06 : -0.06
                let baseD: Float = 0.50 + 0.001 * Float(y)
                linRGBA[off] = border.x * pow(10, -(baseD + n))
                linRGBA[off + 1] = border.y * pow(10, -(baseD - 0.5 * n))
                linRGBA[off + 2] = border.z * pow(10, -(baseD + 1.2 * n))
            }
        }
        // Reference: single whole-frame filterNetDensities on all 300 rows.
        var refPlanes = [[Float]](repeating: [Float](repeating: 0, count: rw * rh), count: 3)
        for i in 0..<(rw * rh) {
            refPlanes[0][i] = -log10(linRGBA[i * 4] / border.x)
            refPlanes[1][i] = -log10(linRGBA[i * 4 + 1] / border.y)
            refPlanes[2][i] = -log10(linRGBA[i * 4 + 2] / border.z)
        }
        NegativeScanDenoise.filterNetDensities(&refPlanes, width: rw, height: rh,
                                               isMonochrome: false, chroma: 0.75, luma: 0.35,
                                               detail: 0.5, size: 0.5)
        var bandedRGBA = linRGBA
        bandedRGBA.withUnsafeMutableBufferPointer { buf in
            NegativeScanDenoise.filterLinearScanRGBA(buf, width: rw, height: rh,
                                                     border: border, chroma: 0.75, luma: 0.35,
                                                     detail: 0.5, size: 0.5)
        }
        var maxSeamDiff: Float = 0
        for y in 240..<272 {
            for x in 0..<rw {
                let i = y * rw + x
                let rRef = border.x * pow(10, -refPlanes[0][i])
                let gRef = border.y * pow(10, -refPlanes[1][i])
                let bRef = border.z * pow(10, -refPlanes[2][i])
                maxSeamDiff = max(maxSeamDiff, abs(bandedRGBA[i * 4] - rRef))
                maxSeamDiff = max(maxSeamDiff, abs(bandedRGBA[i * 4 + 1] - gRef))
                maxSeamDiff = max(maxSeamDiff, abs(bandedRGBA[i * 4 + 2] - bRef))
            }
        }
        XCTAssertLessThan(maxSeamDiff, 1e-5, "Rolling-halo filterLinearScanRGBA must match whole frame across row 256 seam (got \(maxSeamDiff))")
    }
}
