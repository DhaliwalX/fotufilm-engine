import XCTest
@testable import FotufilmCore

final class NegativeScanNeutralizeTests: XCTestCase {
    private func makeStock(_ id: String = "gold200") throws -> FilmStock {
        try XCTUnwrap(FilmStock.presets[id])
    }

    func testPlanckianBasisIsOrthonormalAndOriented() throws {
        for id in ["gold200", "portra400", "vision500t", "ektar100"] {
            let stock = try makeStock(id)
            let (uWarm, uTint) = ApproximateNegativeScan.planckianBasis(for: stock)
            let lenW = hypot(uWarm.x, uWarm.y)
            let lenT = hypot(uTint.x, uTint.y)
            let dot = uWarm.x * uTint.x + uWarm.y * uTint.y
            XCTAssertEqual(lenW, 1, accuracy: 1e-4, "\(id) uWarm unit length")
            XCTAssertEqual(lenT, 1, accuracy: 1e-4, "\(id) uTint unit length")
            XCTAssertEqual(dot, 0, accuracy: 1e-4, "\(id) basis orthogonality")
            XCTAssertGreaterThan(uWarm.x, 0.2, "\(id) uWarm points +R")
            XCTAssertLessThan(uWarm.y, -0.2, "\(id) uWarm points -B")
            XCTAssertGreaterThan(uTint.x, 0.2, "\(id) uTint points +R")
            XCTAssertGreaterThan(uTint.y, 0.2, "\(id) uTint points +B")
        }
    }

    func testDecoupledExposureNeutralizesGreenCastWhilePreservingWarmth() throws {
        let stock = try makeStock("portra400")
        let (uWarm, uTint) = ApproximateNegativeScan.planckianBasis(for: stock)
        let log2Ten = log10(Float(2))
        let b: Float = 0.68
        let expectedTintScale = 1 - pow(1 - b, 3)

        // Pure Planckian warm shift (golden hour, 0.8 stops along uWarm): scales linearly with b.
        let warmStops: Float = 0.80
        let fullWarm = SIMD3<Float>(warmStops * uWarm.x * log2Ten, 0, warmStops * uWarm.y * log2Ten)
        let outWarm = ApproximateNegativeScan.decoupledExposure(
            full: fullWarm, stock: stock, balanceStrength: b)
        let outWarmProj = (outWarm.x * uWarm.x + outWarm.z * uWarm.y) / log2Ten
        let outWarmLeak = (outWarm.x * uTint.x + outWarm.z * uTint.y) / log2Ten
        XCTAssertEqual(outWarmProj, warmStops * b, accuracy: 1e-3)
        XCTAssertEqual(outWarmLeak, 0, accuracy: 1e-3)

        // Pure non-Planckian green cast (0.5 stops along +uTint): scales by 1 - (1 - b)^3 (~96.7%).
        let tintStops: Float = 0.50
        let fullTint = SIMD3<Float>(tintStops * uTint.x * log2Ten, 0, tintStops * uTint.y * log2Ten)
        let outTint = ApproximateNegativeScan.decoupledExposure(
            full: fullTint, stock: stock, balanceStrength: b)
        let outTintProj = (outTint.x * uTint.x + outTint.z * uTint.y) / log2Ten
        let outTintLeak = (outTint.x * uWarm.x + outTint.z * uWarm.y) / log2Ten
        XCTAssertEqual(outTintProj, tintStops * expectedTintScale, accuracy: 1e-3)
        XCTAssertEqual(outTintLeak, 0, accuracy: 1e-3)
    }

    func testFoliageSafetyGuardPreservesLushGreenSceneWithNeutralHighlights() throws {
        let stock = try makeStock("gold200")
        let (_, uTint) = ApproximateNegativeScan.planckianBasis(for: stock)
        let log2Ten = log10(Float(2))
        let b: Float = 0.68
        let fullTint = SIMD3<Float>(0.50 * uTint.x * log2Ten, 0, 0.50 * uTint.y * log2Ten)

        // Uniform scanner green cast across the whole frame: even q20 is strongly green (+0.35 stops).
        let castOut = ApproximateNegativeScan.decoupledExposure(
            full: fullTint, stock: stock, balanceStrength: b, tintQuantiles: (q20: 0.35, q80: 0.65))
        let castTint = (castOut.x * uTint.x + castOut.z * uTint.y) / log2Ten

        // Lush green foliage + neutral clouds/sky: q20 <= 0 (neutral sky) and wide spread (0.85 stops).
        let foliageOut = ApproximateNegativeScan.decoupledExposure(
            full: fullTint, stock: stock, balanceStrength: b, tintQuantiles: (q20: -0.08, q80: 0.77))
        let foliageTint = (foliageOut.x * uTint.x + foliageOut.z * uTint.y) / log2Ten

        XCTAssertGreaterThan(castTint, 0.47, "Uniform green cast must neutralize ~97%")
        XCTAssertLessThan(foliageTint, 0.36, "Foliage guard must damp excess tint back to ~68%")
        XCTAssertEqual(foliageTint, 0.50 * b, accuracy: 0.02)
    }

    func testAnalyzeGridSolvesRedSlopeDeficitAndNeutralizesGreenCast() throws {
        let stock = try makeStock("gold200")
        let setup = NegativeScanSetup(light: .white, camera: .generic)
        let model = NegativeScanModel(stock: stock, setup: setup)
        let ownW = setup.weights(model.weights(separation: 0), green: model.weights(separation: 0)[1].y)
        let ownGrey = model.greyScale(weights: model.weights(separation: 0), scale: 1)

        // Generate a physically forward-modeled 24x16 neutral ramp from -1.8 to +1.8 stops with
        // a green cast (+0.25 stops G), then inject a broadband scanner red-slope deficit (* 0.78).
        let gw = 24, gh = 16
        let log2Ten = log10(Float(2))
        var cells: [SIMD4<Float>] = []
        cells.reserveCapacity(gw * gh)
        for y in 0..<gh {
            for x in 0..<gw {
                let stops = Float(-1.8 + 3.6 * Double(x) / Double(gw - 1))
                    + Float(-0.25 + 0.5 * Double(y) / Double(gh - 1))
                let h = stops * log2Ten
                let filmD = NegativeScanModel.density(
                    stock: stock, logExposure: h,
                    shift: SIMD3(-0.10 * log2Ten, 0.25 * log2Ten, -0.05 * log2Ten))
                guard var raw = model.scannerDensity(density: filmD) else { continue }
                raw.x *= 0.78
                raw.z *= 0.96
                cells.append(SIMD4(raw.x, raw.y, raw.z, 1.0))
            }
        }
        let grid = ApproximateNegativeScan.DensityGrid(width: gw, height: gh, cells: cells)
        let unmix: (SIMD3<Float>) -> SIMD3<Float> = { raw in
            ApproximateNegativeScan.straightened(NegativeScanCrosstalk.apply(ownW, raw), grey: ownGrey)
        }

        let analysis = try XCTUnwrap(
            ApproximateNegativeScan.analyzeGrid(grid, stock: stock, unmix: unmix, solveSlopes: true)
        )
        // Red slope gain should recover close to 1 / 0.78 ≈ 1.28 (within autoSlopeRange 0.78...1.30).
        XCTAssertGreaterThan(analysis.gains.x, 1.16)
        XCTAssertLessThanOrEqual(analysis.gains.x, ApproximateNegativeScan.autoSlopeRange.upperBound)
        XCTAssertEqual(analysis.gains.y, 1, accuracy: 1e-6)
        // Exposure shift must push both R and B up relative to G to neutralize the green cast.
        XCTAssertGreaterThan(analysis.fullExposure.x, 0.05)
        XCTAssertGreaterThan(analysis.fullExposure.z, 0.05)
    }

    func testRollModePreservesWarmthAndTrimsPerFrameGreenDrift() throws {
        let stock = try makeStock("portra400")
        let (uWarm, uTint) = ApproximateNegativeScan.planckianBasis(for: stock)
        let log2Ten = log10(Float(2))
        let b: Float = 0.68

        // Roll has +0.50 stops warmth and +0.30 stops systematic green cast.
        let rollFull = SIMD3<Float>(
            (0.50 * uWarm.x + 0.30 * uTint.x) * log2Ten, 0,
            (0.50 * uWarm.y + 0.30 * uTint.y) * log2Ten
        )
        // Frame A: indoor fluorescent adds +0.20 stops extra uniform green cast.
        let frameFluorescent = ApproximateNegativeScan.GridAnalysis(
            gains: .one,
            fullExposure: SIMD3<Float>(
                (-0.40 * uWarm.x + 0.50 * uTint.x) * log2Ten, 0,
                (-0.40 * uWarm.y + 0.50 * uTint.y) * log2Ten
            ),
            tintQuantiles: (q20: 0.35, q80: 0.60),
            reliability: 0.8,
            neutralCentroid: nil
        )
        // Frame B: lush green foliage frame with neutral sky (q20 = -0.10, wide spread).
        let frameFoliage = ApproximateNegativeScan.GridAnalysis(
            gains: .one,
            fullExposure: SIMD3<Float>(
                (0.50 * uWarm.x + 0.55 * uTint.x) * log2Ten, 0,
                (0.50 * uWarm.y + 0.55 * uTint.y) * log2Ten
            ),
            tintQuantiles: (q20: -0.10, q80: 0.80),
            reliability: 0.8,
            neutralCentroid: nil
        )

        let expRollOnly = ApproximateNegativeScan.rollDecoupledExposure(
            stock: stock, rollFullExposure: rollFull, frameAnalysis: nil, balanceStrength: b)
        let expFluoro = ApproximateNegativeScan.rollDecoupledExposure(
            stock: stock, rollFullExposure: rollFull, frameAnalysis: frameFluorescent, balanceStrength: b)
        let expFoliage = ApproximateNegativeScan.rollDecoupledExposure(
            stock: stock, rollFullExposure: rollFull, frameAnalysis: frameFoliage, balanceStrength: b)

        // All frames keep identical roll warmth projection!
        let wBase = (expRollOnly.x * uWarm.x + expRollOnly.z * uWarm.y) / log2Ten
        let wFluoro = (expFluoro.x * uWarm.x + expFluoro.z * uWarm.y) / log2Ten
        let wFoliage = (expFoliage.x * uWarm.x + expFoliage.z * uWarm.y) / log2Ten
        XCTAssertEqual(wFluoro, wBase, accuracy: 1e-4)
        XCTAssertEqual(wFoliage, wBase, accuracy: 1e-4)

        // Fluorescent frame gets positive bounded Duv trim; foliage frame is strongly guarded.
        let tBase = (expRollOnly.x * uTint.x + expRollOnly.z * uTint.y) / log2Ten
        let tFluoro = (expFluoro.x * uTint.x + expFluoro.z * uTint.y) / log2Ten
        let tFoliage = (expFoliage.x * uTint.x + expFoliage.z * uTint.y) / log2Ten
        XCTAssertGreaterThan(tFluoro - tBase, 0.05)
        XCTAssertLessThan(tFoliage - tBase, 0.025)
    }

    func testBalanceStrengthRampNearZeroIsContinuous() throws {
        let stock = try makeStock("gold200")
        let setup = NegativeScanSetup(light: .white, camera: .generic)
        var cells: [SIMD4<Float>] = []
        for y in 0..<12 {
            let g = Float(0.25 + 0.85 * Double(y) / 11.0)
            for _ in 0..<12 {
                cells.append(SIMD4(0.80 * g, g, 0.96 * g, 1.0))
            }
        }
        let tones = ApproximateNegativeScan.Tones(
            denseEnd: SIMD3(0.80 * 1.1, 1.1, 0.96 * 1.1),
            average: SIMD3(0.80 * 0.65, 0.65, 0.96 * 0.65),
            midtone: SIMD3(0.80 * 0.65, 0.65, 0.96 * 0.65),
            grid: ApproximateNegativeScan.DensityGrid(width: 12, height: 12, cells: cells)
        )
        let b0 = ApproximateNegativeScan.balance(
            stock: stock, setup: setup, separation: 0, mode: .frame, tones: tones, balanceStrength: 0.0)
        let bTiny = ApproximateNegativeScan.balance(
            stock: stock, setup: setup, separation: 0, mode: .frame, tones: tones, balanceStrength: 0.005)
        XCTAssertEqual(b0.gains.x, 1.0, accuracy: 1e-5)
        XCTAssertLessThan(abs(bTiny.gains.x - b0.gains.x), 0.01,
                          "Auto slope gains must ramp smoothly from 0% without a jump")
    }

    func testAnalyzeGridResistsRedOrangeSubjectFailureWhenNeutralClusterExists() throws {
        let stock = try makeStock("portra400")
        let (uWarm, uTint) = ApproximateNegativeScan.planckianBasis(for: stock)
        let log2Ten = log10(Float(2))
        let gw = 20, gh = 20
        var cells: [SIMD4<Float>] = []
        cells.reserveCapacity(gw * gh)
        // 65% vivid vermilion-orange subject (+1.5 stops R, -0.5 stops B relative to G) +
        // 35% neutral stone/shadow ramp near (0, 0): solver must lock onto the neutral cluster
        // instead of shifting stone/shadows cyan-green.
        for y in 0..<gh {
            for x in 0..<gw {
                let stops = Float(-1.2 + 2.4 * Double(x) / Double(gw - 1))
                let h = stops * log2Ten
                let isVermilion = y < 13 // 65% of frame
                let shift = isVermilion
                    ? SIMD3<Float>(1.50 * log2Ten, 0, -0.50 * log2Ten)
                    : SIMD3<Float>(0.02 * log2Ten, 0, -0.02 * log2Ten)
                let filmD = NegativeScanModel.density(stock: stock, logExposure: h, shift: shift)
                let net = SIMD3(filmD[0] - stock.curves[0].dMin,
                                filmD[1] - stock.curves[1].dMin,
                                filmD[2] - stock.curves[2].dMin)
                cells.append(SIMD4(net.x, net.y, net.z, 1.0))
            }
        }
        let grid = ApproximateNegativeScan.DensityGrid(width: gw, height: gh, cells: cells)
        let analysis = try XCTUnwrap(
            ApproximateNegativeScan.analyzeGrid(grid, stock: stock, unmix: { $0 }, solveSlopes: false)
        )
        let eR = analysis.fullExposure.x / log2Ten
        let eB = analysis.fullExposure.z / log2Ten
        let eWarm = eR * uWarm.x + eB * uWarm.y
        let eTint = eR * uTint.x + eB * uTint.y
        XCTAssertLessThan(abs(eTint), 0.20, "Must not push neutral stone cyan-green on vermilion scenes")
        XCTAssertLessThan(abs(eWarm), 0.25, "Must stay near neutral cluster instead of vermilion subject")
    }

    func testAnalyzeGridStillNeutralizesWholeFrameGreenCast() throws {
        let stock = try makeStock("portra400")
        let (_, uTint) = ApproximateNegativeScan.planckianBasis(for: stock)
        let log2Ten = log10(Float(2))
        let gw = 16, gh = 16
        var cells: [SIMD4<Float>] = []
        cells.reserveCapacity(gw * gh)
        // Uniform +1.0 stop green cast across the whole frame (fluorescent / mercury floodlights).
        let greenShift = SIMD3<Float>(-1.0 * uTint.x * log2Ten, 0, -1.0 * uTint.y * log2Ten)
        for y in 0..<gh {
            for x in 0..<gw {
                let stops = Float(-1.2 + 2.4 * Double(x) / Double(gw - 1))
                    + Float(-0.2 + 0.4 * Double(y) / Double(gh - 1))
                let filmD = NegativeScanModel.density(stock: stock, logExposure: stops * log2Ten, shift: greenShift)
                let net = SIMD3(filmD[0] - stock.curves[0].dMin,
                                filmD[1] - stock.curves[1].dMin,
                                filmD[2] - stock.curves[2].dMin)
                cells.append(SIMD4(net.x, net.y, net.z, 1.0))
            }
        }
        let grid = ApproximateNegativeScan.DensityGrid(width: gw, height: gh, cells: cells)
        let analysis = try XCTUnwrap(
            ApproximateNegativeScan.analyzeGrid(grid, stock: stock, unmix: { $0 }, solveSlopes: false)
        )
        let eR = analysis.fullExposure.x / log2Ten
        let eB = analysis.fullExposure.z / log2Ten
        let eTint = eR * uTint.x + eB * uTint.y
        XCTAssertGreaterThan(eTint, 0.85, "Uniform whole-frame green cast must still neutralize fully")
    }
}
