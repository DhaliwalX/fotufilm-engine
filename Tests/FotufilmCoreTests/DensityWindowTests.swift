import XCTest
@testable import FotufilmCore

final class DensityWindowTests: XCTestCase {
    func testIdentityAtStockUsableSpan() throws {
        for stockID in ["gold200", "c200", "trix400"] {
            guard let stock = FilmStock.presets[stockID] else { continue }
            let targetBlack = ApproximateNegativeScan.DensityWindow.targetBlackDensity(for: stock)
            let targetWhite = ApproximateNegativeScan.DensityWindow.targetWhiteDensity(for: stock)
            let identity = ApproximateNegativeScan.DensityWindow(dMin: targetBlack, dMax: targetWhite)
            for record in 0..<3 {
                for d in stride(from: Float(0.0), through: 3.0, by: 0.15) {
                    let mapped = identity.mapRecordDensity(d, record: record, stock: stock)
                    XCTAssertEqual(mapped, d, accuracy: 2e-3,
                                   "\(stockID) record \(record) at d=\(d)")
                }
            }
        }
    }

    func testNeutralPreservationAcrossWindow() throws {
        let stock = try XCTUnwrap(FilmStock.presets["gold200"])
        let targetBlack = ApproximateNegativeScan.DensityWindow.targetBlackDensity(for: stock)
        let targetWhite = ApproximateNegativeScan.DensityWindow.targetWhiteDensity(for: stock)
        for window in [
            ApproximateNegativeScan.DensityWindow(dMin: 0.12, dMax: 1.45),
            ApproximateNegativeScan.DensityWindow(dMin: -0.35, dMax: 0.85),
        ] {
            // Neutral greys across -1.5…+3.5 EV (and clear film at 0 D when dMin < 0) must stay
            // on the stock's exact neutral grey curve after linked luminance remapping.
            for stops in stride(from: Float(-1.5), through: 3.5, by: 0.5) {
                let h = stops * log10(Float(2))
                let dIn = SIMD3<Float>(
                    max(0, stock.curves[0].density(logExposure: h) - stock.curves[0].dMin),
                    max(0, stock.curves[1].density(logExposure: h) - stock.curves[1].dMin),
                    max(0, stock.curves[2].density(logExposure: h) - stock.curves[2].dMin)
                )
                let dOut = SIMD3<Float>(
                    window.mapRecordDensity(dIn.x, record: 0, stock: stock),
                    window.mapRecordDensity(dIn.y, record: 1, stock: stock),
                    window.mapRecordDensity(dIn.z, record: 2, stock: stock)
                )
                if dOut.y > 0.02 {
                    let hR = stock.curves[0].logExposure(density: stock.curves[0].dMin + dOut.x) / log10(Float(2))
                    let hG = stock.curves[1].logExposure(density: stock.curves[1].dMin + dOut.y) / log10(Float(2))
                    let hB = stock.curves[2].logExposure(density: stock.curves[2].dMin + dOut.z) / log10(Float(2))
                    XCTAssertEqual(hR, hG, accuracy: 0.02, "R/G neutral drift at \(stops) EV")
                    XCTAssertEqual(hB, hG, accuracy: 0.02, "B/G neutral drift at \(stops) EV")
                }
            }
            // dMax maps exactly to targetWhite on green.
            XCTAssertEqual(window.mapRecordDensity(window.dMax, record: 1, stock: stock),
                           targetWhite, accuracy: 1e-4)
            if window.dMin >= 0 {
                // Non-negative dMin maps exactly to targetBlack (-3.35 EV) on green.
                XCTAssertEqual(window.mapRecordDensity(window.dMin, record: 1, stock: stock),
                               targetBlack, accuracy: 1e-4)
            } else {
                // Negative dMin smoothly lifts clear film (0.0 D) above targetBlack while keeping neutrals neutral.
                let liftedR = window.mapRecordDensity(0, record: 0, stock: stock)
                let liftedG = window.mapRecordDensity(0, record: 1, stock: stock)
                let liftedB = window.mapRecordDensity(0, record: 2, stock: stock)
                XCTAssertGreaterThan(liftedG, targetBlack)
                let hR = stock.curves[0].logExposure(density: stock.curves[0].dMin + liftedR) / log10(Float(2))
                let hG = stock.curves[1].logExposure(density: stock.curves[1].dMin + liftedG) / log10(Float(2))
                let hB = stock.curves[2].logExposure(density: stock.curves[2].dMin + liftedB) / log10(Float(2))
                XCTAssertEqual(hR, hG, accuracy: 0.02)
                XCTAssertEqual(hB, hG, accuracy: 0.02)
            }
        }
    }

    func testColorBalanceDecoupledFromDensityWindow() throws {
        let stock = try XCTUnwrap(FilmStock.presets["gold200"])
        let setup = NegativeScanSetup(light: .white, camera: .generic)
        let tones = ApproximateNegativeScan.Tones(
            denseEnd: SIMD3(1.10, 1.15, 1.05),
            picked: SIMD3(0.50, 0.62, 0.56),
            average: SIMD3(0.45, 0.55, 0.50),
            midtone: SIMD3(0.45, 0.55, 0.50)
        )
        let autoBal = ApproximateNegativeScan.balance(
            stock: stock, setup: setup, separation: 1, mode: .frame, tones: tones)
        let winBal = ApproximateNegativeScan.balance(
            stock: stock, setup: setup, separation: 1, mode: .frame, tones: tones,
            dMin: 0.10, dMax: 1.50)
        // Colour balance gains and exposure shifts are untouched by Dmin/Dmax.
        XCTAssertEqual(winBal.gains.x, autoBal.gains.x, accuracy: 1e-5)
        XCTAssertEqual(winBal.gains.y, autoBal.gains.y, accuracy: 1e-5)
        XCTAssertEqual(winBal.gains.z, autoBal.gains.z, accuracy: 1e-5)
        XCTAssertEqual(winBal.exposure.x, autoBal.exposure.x, accuracy: 1e-5)
        XCTAssertEqual(winBal.exposure.y, autoBal.exposure.y, accuracy: 1e-5)
        XCTAssertEqual(winBal.exposure.z, autoBal.exposure.z, accuracy: 1e-5)
        XCTAssertEqual(winBal.densityWindow, ApproximateNegativeScan.DensityWindow(dMin: 0.10, dMax: 1.50))
        XCTAssertEqual(winBal.highlightStops, ApproximateNegativeScan.DensityWindow.targetWhiteStops)
    }

    func testMonochromeAndPlainDensityWindow() throws {
        let bw = try XCTUnwrap(FilmStock.presets["trix400"])
        let window = ApproximateNegativeScan.DensityWindow(dMin: 0.15, dMax: 1.65)
        let table = ApproximateNegativeScan.balanceTable(
            stock: bw, gains: .one, exposure: .zero, densityWindow: window)
        XCTAssertEqual(table.count, 3)
        XCTAssertEqual(table[1].count, ApproximateNegativeScan.balanceSamples)
        // Verify LUT remaps monochrome densities: dMin maps to targetBlack, dMax to targetWhite.
        let targetBlack = ApproximateNegativeScan.DensityWindow.targetBlackDensity(for: bw)
        let targetWhite = ApproximateNegativeScan.DensityWindow.targetWhiteDensity(for: bw)
        let cal = try ApproximateNegativeScan(stock: bw, border: SIMD3(0.5, 0.5, 0.5), densityWindow: window)
        XCTAssertEqual(0.15 + cal.balance(record: 1, read: 0.15), targetBlack, accuracy: 0.02)
        XCTAssertEqual(1.65 + cal.balance(record: 1, read: 1.65), targetWhite, accuracy: 0.02)

        // Verify Auto equivalentWindow fits strictly inside reachable slider bounds even for
        // heavily lifted underexposed frames (+4.5 EV).
        let lifted = ApproximateNegativeScan.DensityWindow.equivalentWindow(
            for: bw, shiftEV: 4.5, shadowSlope: 1.0, p01Stops: -5.2, p995Stops: -1.0)
        XCTAssertTrue(ApproximateNegativeScan.DensityWindow.dMinRange.contains(lifted.dMin))
        XCTAssertTrue(ApproximateNegativeScan.DensityWindow.dMaxRange.contains(lifted.dMax))
        XCTAssertLessThan(lifted.dMin, 0)
        XCTAssertGreaterThanOrEqual(lifted.dMax - lifted.dMin, ApproximateNegativeScan.DensityWindow.minimumSpan)

        // PlainNegativeScan maps dMin -> 0 light (black) and dMax -> highlight (white).
        let border = SIMD3<Float>(0.5, 0.4, 0.3)
        let plain = PlainNegativeScan(
            border: border, setup: NegativeScanSetup(light: .white, camera: .generic),
            separation: 0, mode: .none, tones: .init(), dMin: 0.20, dMax: 1.40)
        XCTAssertEqual(plain.reference, 1.40, accuracy: 1e-5)
        XCTAssertEqual(plain.toe, pow(10, 0.20 / PlainNegativeScan.gamma), accuracy: 1e-4)
        // Evaluate sample at raw density == dMin (with separation 0, weights are own-channel diagonal).
        let w = plain.weights
        let dMinSample = SIMD3<Float>(
            border.x * pow(10, -0.20 / w[0].x),
            border.y * pow(10, -0.20 / w[1].y),
            border.z * pow(10, -0.20 / w[2].z)
        )
        let darkLight = plain.light(of: dMinSample)
        XCTAssertEqual(darkLight.y, 0, accuracy: 1e-4)
        let dMaxSample = SIMD3<Float>(
            border.x * pow(10, -1.40 / w[0].x),
            border.y * pow(10, -1.40 / w[1].y),
            border.z * pow(10, -1.40 / w[2].z)
        )
        let brightLight = plain.light(of: dMaxSample)
        XCTAssertEqual(brightLight.y, PlainNegativeScan.highlight, accuracy: 1e-3)
    }

    func testDiagnosticsEmitsDensityHistogramAndMeasuredBounds() throws {
        let stock = try XCTUnwrap(FilmStock.presets["gold200"])
        let setup = NegativeScanSetup(light: .white, camera: .generic)
        var cells: [SIMD4<Float>] = []
        for i in 0..<64 {
            let d = 0.05 + 1.35 * Float(i) / 63.0
            cells.append(SIMD4(d, d, d, 1.0))
        }
        let grid = ApproximateNegativeScan.DensityGrid(width: 8, height: 8, cells: cells)
        let tones = ApproximateNegativeScan.Tones(
            denseEnd: SIMD3(1.38, 1.38, 1.38),
            average: SIMD3(0.70, 0.70, 0.70),
            midtone: SIMD3(0.70, 0.70, 0.70),
            grid: grid
        )
        let diag = ApproximateNegativeScan.diagnostics(
            stock: stock, setup: setup, separation: 1, mode: .frame, tones: tones,
            dMin: 0.08, dMax: 1.35,
            effectiveBorder: SIMD3(0.4, 0.2, 0.1), anchorRGB: SIMD3(0.4, 0.2, 0.1),
            anchor: .filmBase, flare: .zero, frameLight: SIMD3(0.2, 0.1, 0.05),
            holderDetected: false)
        XCTAssertEqual(diag.densityHistogram?.count, ApproximateNegativeScan.DensityWindow.histogramBins)
        let histMax = try XCTUnwrap(diag.densityHistogramMaxD)
        XCTAssertGreaterThanOrEqual(histMax, 1.5)
        XCTAssertLessThanOrEqual(histMax, ApproximateNegativeScan.DensityWindow.dMaxRange.upperBound)
        XCTAssertGreaterThanOrEqual(histMax, try XCTUnwrap(diag.measuredDMax))
        XCTAssertNotNil(diag.measuredDMin)
        XCTAssertNotNil(diag.measuredDMax)
        XCTAssertLessThan(diag.measuredDMin!, diag.measuredDMax!)
        XCTAssertEqual(diag.activeDMin ?? -1, 0.08, accuracy: 1e-4)
        XCTAssertEqual(diag.activeDMax ?? -1, 1.35, accuracy: 1e-4)
        XCTAssertEqual(diag.activeDGamma ?? -1, 1.0, accuracy: 1e-4)
    }

    func testGammaShapingAndNeutralPreservation() throws {
        // Soft-toe C1 gamma transfer: exact identity at 1.0, exact endpoints at 0 and 1,
        // monotonic brightening (> 1) and darkening (< 1), and smooth continuations outside [0, 1].
        let unitWin = ApproximateNegativeScan.DensityWindow(dMin: 0, dMax: 1, gamma: 1.0)
        for u in stride(from: Float(-0.4), through: 1.4, by: 0.1) {
            XCTAssertEqual(unitWin.shapeGamma(u), u, accuracy: 1e-6)
        }
        for g: Float in [0.4, 0.65, 1.0, 1.5, 2.5] {
            let win = ApproximateNegativeScan.DensityWindow(dMin: 0, dMax: 1, gamma: g)
            XCTAssertEqual(win.shapeGamma(0), 0, accuracy: 1e-5)
            XCTAssertEqual(win.shapeGamma(1), 1, accuracy: 1e-5)
            XCTAssertLessThan(win.shapeGamma(-0.2), 0)
            XCTAssertGreaterThan(win.shapeGamma(1.2), 1)
        }
        let uMid: Float = 0.5
        let brightMid = ApproximateNegativeScan.DensityWindow(dMin: 0, dMax: 1, gamma: 1.6).shapeGamma(uMid)
        let darkMid = ApproximateNegativeScan.DensityWindow(dMin: 0, dMax: 1, gamma: 0.6).shapeGamma(uMid)
        XCTAssertGreaterThan(brightMid, uMid + 0.10)
        XCTAssertLessThan(darkMid, uMid - 0.10)

        // Neutral greys stay neutral across gamma changes on colour film while holding endpoints fixed.
        let stock = try XCTUnwrap(FilmStock.presets["gold200"])
        let targetBlack = ApproximateNegativeScan.DensityWindow.targetBlackDensity(for: stock)
        let targetWhite = ApproximateNegativeScan.DensityWindow.targetWhiteDensity(for: stock)
        let wUnit = ApproximateNegativeScan.DensityWindow(dMin: 0.10, dMax: 1.40, gamma: 1.0)
        let wBright = ApproximateNegativeScan.DensityWindow(dMin: 0.10, dMax: 1.40, gamma: 1.6)
        let wDark = ApproximateNegativeScan.DensityWindow(dMin: 0.10, dMax: 1.40, gamma: 0.6)
        for w in [wBright, wDark] {
            XCTAssertEqual(w.mapRecordDensity(w.dMin, record: 1, stock: stock), targetBlack, accuracy: 1e-4)
            XCTAssertEqual(w.mapRecordDensity(w.dMax, record: 1, stock: stock), targetWhite, accuracy: 1e-4)
            for stops in stride(from: Float(-1.5), through: 3.0, by: 0.5) {
                let h = stops * log10(Float(2))
                let dIn = SIMD3<Float>(
                    max(0, stock.curves[0].density(logExposure: h) - stock.curves[0].dMin),
                    max(0, stock.curves[1].density(logExposure: h) - stock.curves[1].dMin),
                    max(0, stock.curves[2].density(logExposure: h) - stock.curves[2].dMin)
                )
                let dOut = SIMD3<Float>(
                    w.mapRecordDensity(dIn.x, record: 0, stock: stock),
                    w.mapRecordDensity(dIn.y, record: 1, stock: stock),
                    w.mapRecordDensity(dIn.z, record: 2, stock: stock)
                )
                if dOut.y > 0.02 {
                    let hR = stock.curves[0].logExposure(density: stock.curves[0].dMin + dOut.x) / log10(Float(2))
                    let hG = stock.curves[1].logExposure(density: stock.curves[1].dMin + dOut.y) / log10(Float(2))
                    let hB = stock.curves[2].logExposure(density: stock.curves[2].dMin + dOut.z) / log10(Float(2))
                    XCTAssertEqual(hR, hG, accuracy: 0.02)
                    XCTAssertEqual(hB, hG, accuracy: 0.02)
                }
            }
        }
        let dMid: Float = 0.75
        let mDark = wDark.mapRecordDensity(dMid, record: 1, stock: stock)
        let mUnit = wUnit.mapRecordDensity(dMid, record: 1, stock: stock)
        let mBright = wBright.mapRecordDensity(dMid, record: 1, stock: stock)
        XCTAssertLessThan(mDark, mUnit - 0.05)
        XCTAssertGreaterThan(mBright, mUnit + 0.05)

        // PlainNegativeScan gamma holds black/white endpoints and lifts/lowers midtones.
        let border = SIMD3<Float>(0.5, 0.4, 0.3)
        let setup = NegativeScanSetup(light: .white, camera: .generic)
        let pDark = PlainNegativeScan(border: border, setup: setup, separation: 0, mode: .none,
                                      tones: .init(), dMin: 0.20, dMax: 1.40, dGamma: 0.6)
        let pUnit = PlainNegativeScan(border: border, setup: setup, separation: 0, mode: .none,
                                      tones: .init(), dMin: 0.20, dMax: 1.40, dGamma: 1.0)
        let pBright = PlainNegativeScan(border: border, setup: setup, separation: 0, mode: .none,
                                        tones: .init(), dMin: 0.20, dMax: 1.40, dGamma: 1.6)
        let w = pUnit.weights
        func sampleAt(_ d: Float) -> SIMD3<Float> {
            SIMD3(border.x * pow(10, -d / w[0].x),
                  border.y * pow(10, -d / w[1].y),
                  border.z * pow(10, -d / w[2].z))
        }
        for plain in [pDark, pUnit, pBright] {
            XCTAssertEqual(plain.light(of: sampleAt(0.20)).y, 0, accuracy: 1e-4)
            XCTAssertEqual(plain.light(of: sampleAt(1.40)).y, PlainNegativeScan.highlight, accuracy: 1e-3)
        }
        let midSample = sampleAt(0.80)
        XCTAssertLessThan(pDark.light(of: midSample).y, pUnit.light(of: midSample).y * 0.75)
        XCTAssertGreaterThan(pBright.light(of: midSample).y, pUnit.light(of: midSample).y * 1.25)
    }

    func testMonotoneCubicToneCurvesAndPerChannelRGB() throws {
        typealias ToneCurve = ApproximateNegativeScan.DensityWindow.ToneCurve
        typealias Curves = ApproximateNegativeScan.DensityWindow.Curves

        // 1. Identity curve & exact handle interpolation.
        let linear = try XCTUnwrap(ToneCurve(points: [[0, 0], [1, 1]]))
        XCTAssertTrue(linear.isIdentity)
        for u in stride(from: Float(-0.2), through: 1.2, by: 0.1) {
            XCTAssertEqual(linear.evaluate(u), u, accuracy: 1e-5)
        }

        // 2. Fritsch–Carlson monotone cubic S-curve: exact at every knot, strictly monotonic,
        // zero overshoot on flat plateaus.
        let sCurve = try XCTUnwrap(ToneCurve(points: [
            [0.0, 0.0],
            [0.25, 0.16],
            [0.50, 0.50],
            [0.75, 0.84],
            [1.0, 1.0],
        ]))
        XCTAssertFalse(sCurve.isIdentity)
        XCTAssertEqual(sCurve.evaluate(0.0), 0.0, accuracy: 1e-5)
        XCTAssertEqual(sCurve.evaluate(0.25), 0.16, accuracy: 1e-5)
        XCTAssertEqual(sCurve.evaluate(0.50), 0.50, accuracy: 1e-5)
        XCTAssertEqual(sCurve.evaluate(0.75), 0.84, accuracy: 1e-5)
        XCTAssertEqual(sCurve.evaluate(1.0), 1.0, accuracy: 1e-5)
        var prev = sCurve.evaluate(0.0)
        for i in 1...100 {
            let y = sCurve.evaluate(Float(i) / 100.0)
            XCTAssertGreaterThanOrEqual(y, prev - 1e-5, "S-curve must remain monotone")
            prev = y
        }

        // Flat segment guard (no Gibbs ringing / overshoot).
        let flat = try XCTUnwrap(ToneCurve(points: [[0.0, 0.0], [0.3, 0.5], [0.7, 0.5], [1.0, 1.0]]))
        for u in stride(from: Float(0.30), through: 0.70, by: 0.02) {
            XCTAssertEqual(flat.evaluate(u), 0.5, accuracy: 1e-4)
        }

        // Clipped endpoints hold flat outside [x0, xn]; corner endpoints continue smoothly.
        let faded = try XCTUnwrap(ToneCurve(points: [[0.10, 0.12], [0.50, 0.55], [0.90, 0.92]]))
        XCTAssertEqual(faded.evaluate(0.0), 0.12, accuracy: 1e-5)
        XCTAssertEqual(faded.evaluate(1.0), 0.92, accuracy: 1e-5)
        XCTAssertLessThan(sCurve.evaluate(-0.15), 0.0)
        XCTAssertGreaterThan(sCurve.evaluate(1.15), 1.0)

        // Codable round-trip.
        let encoded = try JSONEncoder().encode(sCurve)
        let decoded = try JSONDecoder().decode(ToneCurve.self, from: encoded)
        XCTAssertEqual(decoded, sCurve)

        // 3. Master curve preserves exact neutral greys on colour film while brightening midtones.
        let stock = try XCTUnwrap(FilmStock.presets["gold200"])
        let liftMid = try XCTUnwrap(ToneCurve(points: [[0.0, 0.0], [0.50, 0.66], [1.0, 1.0]]))
        let wBase = ApproximateNegativeScan.DensityWindow(dMin: 0.10, dMax: 1.40)
        let wMaster = ApproximateNegativeScan.DensityWindow(
            dMin: 0.10, dMax: 1.40, curves: Curves(master: liftMid))
        for stops in stride(from: Float(-1.5), through: 3.0, by: 0.5) {
            let h = stops * log10(Float(2))
            let dIn = SIMD3<Float>(
                max(0, stock.curves[0].density(logExposure: h) - stock.curves[0].dMin),
                max(0, stock.curves[1].density(logExposure: h) - stock.curves[1].dMin),
                max(0, stock.curves[2].density(logExposure: h) - stock.curves[2].dMin)
            )
            let dOut = SIMD3<Float>(
                wMaster.mapRecordDensity(dIn.x, record: 0, stock: stock),
                wMaster.mapRecordDensity(dIn.y, record: 1, stock: stock),
                wMaster.mapRecordDensity(dIn.z, record: 2, stock: stock)
            )
            if dOut.y > 0.02 {
                let hR = stock.curves[0].logExposure(density: stock.curves[0].dMin + dOut.x) / log10(Float(2))
                let hG = stock.curves[1].logExposure(density: stock.curves[1].dMin + dOut.y) / log10(Float(2))
                let hB = stock.curves[2].logExposure(density: stock.curves[2].dMin + dOut.z) / log10(Float(2))
                XCTAssertEqual(hR, hG, accuracy: 0.02, "Master curve broke R/G neutral at \(stops) EV")
                XCTAssertEqual(hB, hG, accuracy: 0.02, "Master curve broke B/G neutral at \(stops) EV")
            }
        }
        XCTAssertGreaterThan(
            wMaster.mapRecordDensity(0.75, record: 1, stock: stock),
            wBase.mapRecordDensity(0.75, record: 1, stock: stock) + 0.08
        )

        // 4. Per-channel Red curve shifts only Red on colour stocks, and is ignored on B&W stocks.
        let redBoost = try XCTUnwrap(ToneCurve(points: [[0.0, 0.0], [0.50, 0.72], [1.0, 1.0]]))
        let wRed = ApproximateNegativeScan.DensityWindow(
            dMin: 0.10, dMax: 1.40, curves: Curves(red: redBoost))
        XCTAssertGreaterThan(
            wRed.mapRecordDensity(0.75, record: 0, stock: stock),
            wBase.mapRecordDensity(0.75, record: 0, stock: stock) + 0.10
        )
        XCTAssertEqual(
            wRed.mapRecordDensity(0.75, record: 1, stock: stock),
            wBase.mapRecordDensity(0.75, record: 1, stock: stock),
            accuracy: 1e-5
        )
        XCTAssertEqual(
            wRed.mapRecordDensity(0.75, record: 2, stock: stock),
            wBase.mapRecordDensity(0.75, record: 2, stock: stock),
            accuracy: 1e-5
        )
        let bw = try XCTUnwrap(FilmStock.presets["trix400"])
        XCTAssertEqual(
            wRed.mapRecordDensity(0.75, record: 0, stock: bw),
            wBase.mapRecordDensity(0.75, record: 0, stock: bw),
            accuracy: 1e-5
        )
    }

    func testAutoWindowBoundsDMinAtZeroAndAdaptsToSceneTypes() throws {
        let portra = try XCTUnwrap(FilmStock.presets["portra400"])
        let bw = try XCTUnwrap(FilmStock.presets["trix400"])
        let spanPortra = ApproximateNegativeScan.DensityWindow.targetWhiteDensity(for: portra)
            - ApproximateNegativeScan.DensityWindow.targetBlackDensity(for: portra)

        func makeGrid(_ densities: [Float]) -> ApproximateNegativeScan.DensityGrid {
            let cells = densities.map { SIMD4<Float>($0, $0, $0, 1.0) }
            return ApproximateNegativeScan.DensityGrid(width: cells.count, height: 1, cells: cells)
        }

        // 1. Dark backlit corridor (thin shadows near 0.00 D + sunlit window highlights ~0.78 D):
        //    autoDMin must stay strictly >= 0.00 (no milky grey lifted black) and dMax must hold window.
        var corridor: [Float] = []
        for i in 0..<100 {
            if i < 60 { corridor.append(0.01 + Float(i) * 0.001) }
            else if i < 90 { corridor.append(0.08 + Float(i - 60) * 0.012) }
            else { corridor.append(0.55 + Float(i - 90) * 0.028) }
        }
        let wCorridor = try XCTUnwrap(
            ApproximateNegativeScan.DensityWindow.autoWindow(grid: makeGrid(corridor), stock: portra) { _, raw in raw })
        XCTAssertEqual(wCorridor.dMin, 0.0, accuracy: 1e-5, "Dark shadows must clamp autoDMin at 0.00 D")
        XCTAssertGreaterThan(wCorridor.dMax, 0.72)
        XCTAssertLessThan(wCorridor.dMax, 0.96)

        // 2. Blank unexposed frame (~0.00–0.02 D fog noise): must stay black (dMin == 0, span >= minSpan).
        let blank = (0..<64).map { Float($0) * 0.0003 }
        let wBlank = try XCTUnwrap(
            ApproximateNegativeScan.DensityWindow.autoWindow(grid: makeGrid(blank), stock: portra) { _, raw in raw })
        XCTAssertEqual(wBlank.dMin, 0.0, accuracy: 1e-5)
        XCTAssertGreaterThanOrEqual(wBlank.dMax - wBlank.dMin, 0.68 * spanPortra - 1e-4)

        // 3. Backlit midtone scene (normal foreground ~0.50 D + blazing 1.80 D sun spike):
        //    dMax must be damped below raw d99 + headroom so the foreground stays naturally exposed.
        var backlit: [Float] = []
        for i in 0..<100 {
            if i < 92 { backlit.append(0.08 + Float(i) * 0.009) }
            else { backlit.append(1.55 + Float(i - 92) * 0.035) }
        }
        let wBacklit = try XCTUnwrap(
            ApproximateNegativeScan.DensityWindow.autoWindow(grid: makeGrid(backlit), stock: portra) { _, raw in raw })
        XCTAssertGreaterThanOrEqual(wBacklit.dMin, 0.0)
        XCTAssertLessThan(wBacklit.dMax, 1.50, "Backlit specular spike should be smoothly damped by subject key")

        // 4. High-key bright daylight (d01 ~0.45 D, d99 ~1.00 D): keeps elevated dMin > 0 & airy span.
        let highKey = (0..<100).map { 0.45 + 0.55 * Float($0) / 99.0 }
        let wHighKey = try XCTUnwrap(
            ApproximateNegativeScan.DensityWindow.autoWindow(grid: makeGrid(highKey), stock: portra) { _, raw in raw })
        XCTAssertGreaterThan(wHighKey.dMin, 0.15)
        XCTAssertGreaterThanOrEqual(wHighKey.dMax - wHighKey.dMin, 0.68 * spanPortra - 1e-4)

        // 5. Monochrome negative also solves strictly non-negative autoDMin.
        let wBW = try XCTUnwrap(
            ApproximateNegativeScan.DensityWindow.autoWindow(grid: makeGrid(corridor), stock: bw) { _, raw in raw })
        XCTAssertGreaterThanOrEqual(wBW.dMin, 0.0)
        XCTAssertGreaterThanOrEqual(wBW.dMax - wBW.dMin, ApproximateNegativeScan.DensityWindow.minimumSpan)
    }
}
