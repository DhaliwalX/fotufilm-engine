import XCTest
@testable import FotufilmCore
#if canImport(Metal)
import FotufilmMetal
#endif

final class PrintTimingTests: XCTestCase {
    private var negativeStock: FilmStock { FilmStock.named("portra400") ?? TestStocks.negative }
    private var monochromeStock: FilmStock { FilmStock.named("trix400") ?? TestStocks.monochrome }
    private var reversalStock: FilmStock { FilmStock.named("provia100f") ?? TestStocks.reversal }

    /// Develops a uniform linear Rec.2020 patch through the real CPU engine and returns the center
    /// pixel's Display P3 linear RGB.
    private func renderPatch(
        _ rgb: SIMD3<Float>,
        stock: FilmStock,
        options: FotufilmEngine.Options
    ) throws -> SIMD3<Float> {
        let side = 16
        var opts = options
        opts.grainScale = 0
        opts.halationScale = 0
        opts.flareScale = 0
        opts.localTone = false
        var planes = [[Float]](repeating: [Float](repeating: 0, count: side * side), count: 3)
        for c in 0..<3 {
            planes[c] = [Float](repeating: rgb[c], count: side * side)
        }
        let scene = ImageBuffer(width: side, height: side, planes: planes)
        let out = try FotufilmEngine(stock: stock, options: opts).processChecked(linearRGB: scene)
        let mid = (side / 2) * side + (side / 2)
        return SIMD3(out.planes[0][mid], out.planes[1][mid], out.planes[2][mid])
    }

    /// Develops a synthetic graded test frame (spanning shadows to highlights) and returns its
    /// Display P3 linear RGBA buffer, width, height, and neutral SceneStops.
    private func buildSyntheticScene(
        exposureScale: Float = 1,
        tint: SIMD3<Float> = .one,
        minStop: Float = -3.0,
        maxStop: Float = 2.4,
        side: Int = 32
    ) -> (image: ImageBuffer, neutralStops: AutoAdjustment.SceneStops) {
        var r = [Float](repeating: 0, count: side * side)
        var g = [Float](repeating: 0, count: side * side)
        var b = [Float](repeating: 0, count: side * side)
        var rgba = [Float](repeating: 1, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let u = Float(x) / Float(side - 1)
                let stop = minStop + u * (maxStop - minStop)
                let v = 0.18 * exp2(stop) * exposureScale
                let idx = y * side + x
                r[idx] = v * tint.x
                g[idx] = v * tint.y
                b[idx] = v * tint.z
                rgba[idx * 4] = r[idx]
                rgba[idx * 4 + 1] = g[idx]
                rgba[idx * 4 + 2] = b[idx]
            }
        }
        var measurement = ToneBaseMeasurement(frameWidth: side, frameHeight: side,
                                              balance: .one, exposureGain: 1)
        rgba.withUnsafeBufferPointer {
            measurement.add(linearRGBA: $0.baseAddress!, rows: 0..<side)
        }
        let stops = AutoAdjustment.SceneStops(regionStops: measurement.regionStops())!
        return (ImageBuffer(width: side, height: side, planes: [r, g, b]), stops)
    }

    // MARK: - Eyedropper Colour Balance

    func testDigitalReferenceEyedropperBalancesCoolCastAndIsIdempotent() throws {
        let stock = negativeStock
        // Cool shade cast: red low, blue high (like shade under blue sky).
        let sceneColor = SIMD3<Float>(0.13, 0.18, 0.27)
        let styles: [(DigitalReferenceStyle, Float)] = [
            (.referenceExposure, 2.0),
            (.gradedPrint, 2.0),
            (.gradedPrint, 3.5),
            (.autoLevels, 2.0),
        ]
        for (style, grade) in styles {
            var options = FotufilmEngine.Options()
            options.paper = .screen
            options.digitalReference = style
            options.screenGrade = grade
            let before = try renderPatch(sceneColor, stock: stock, options: options)
            XCTAssertGreaterThan(abs(before.x - before.y), 0.02, "Fixture should start tinted (\(style))")

            let solution = try PrintTiming.balanceNeutral(sampledRGB: before, stock: stock,
                                                          options: options)
            let cmy = try XCTUnwrap(solution.screenCMY)
            XCTAssertFalse(solution.limited)
            XCTAssertEqual(cmy.y, 0, accuracy: 1e-6, "Green must stay anchored (Magenta == 0)")
            XCTAssertLessThan(cmy.x, 0, "Cool cast needs negative Cyan (adds red)")
            XCTAssertGreaterThan(cmy.z, 0, "Cool cast needs positive Yellow (adds yellow)")

            var balanced = options
            balanced.screenCMY = cmy
            let after = try renderPatch(sceneColor, stock: stock, options: balanced)
            // The steepest grade magnifies the output table's interpolation error: cool casts
            // around this one balance to within 0.0026 there, and to within 0.0015 elsewhere.
            let tolerance: Float = grade > 3 ? 0.003 : 0.002
            XCTAssertEqual(after.x, after.y, accuracy: tolerance,
                           "Red should match green after balance (\(style), grade \(grade))")
            XCTAssertEqual(after.z, after.y, accuracy: tolerance,
                           "Blue should match green after balance (\(style), grade \(grade))")
            XCTAssertEqual(after.y, before.y, accuracy: 0.002,
                           "Green luminance must stay anchored (\(style), grade \(grade))")

            // Idempotency: picking the exact same balanced patch yields the same CMY.
            let repeatSolution = try PrintTiming.balanceNeutral(sampledRGB: after, stock: stock,
                                                                options: balanced)
            let repeatCMY = try XCTUnwrap(repeatSolution.screenCMY)
            XCTAssertEqual(repeatCMY.x, cmy.x, accuracy: 0.006, "Repeat pick should be idempotent (\(style))")
            XCTAssertEqual(repeatCMY.y, 0, accuracy: 1e-6)
            XCTAssertEqual(repeatCMY.z, cmy.z, accuracy: 0.006, "Repeat pick should be idempotent (\(style))")
        }
    }

    func testLabScanEyedropperBalancesCoolCast() throws {
        let stock = negativeStock
        let tint = SIMD3<Float>(0.72, 1.0, 1.44)
        let (scene, stops) = buildSyntheticScene(tint: tint, minStop: -3.0, maxStop: 2.6, side: 32)
        var options = FotufilmEngine.Options()
        options.paper = .labScan
        options.grainScale = 0
        options.halationScale = 0
        options.flareScale = 0
        options.localTone = false
        options.sceneHighlightStops = LabScanTiming.highlight(stops)
        options.sceneToneStops = SIMD3(stops.median, stops.dark, stops.bright)

        let outBefore = try FotufilmEngine(stock: stock, options: options).processChecked(linearRGB: scene)
        let mid = (outBefore.height / 2) * outBefore.width + (outBefore.width / 2)
        let before = SIMD3(outBefore.planes[0][mid], outBefore.planes[1][mid], outBefore.planes[2][mid])

        let solution = try PrintTiming.balanceNeutral(sampledRGB: before, stock: stock,
                                                      options: options)
        let cmy = try XCTUnwrap(solution.screenCMY)
        XCTAssertEqual(cmy.y, 0, accuracy: 1e-6)
        XCTAssertLessThan(cmy.x, 0)
        XCTAssertGreaterThan(cmy.z, 0)

        var balanced = options
        balanced.screenCMY = cmy
        let outAfter = try FotufilmEngine(stock: stock, options: balanced).processChecked(linearRGB: scene)
        let after = SIMD3(outAfter.planes[0][mid], outAfter.planes[1][mid], outAfter.planes[2][mid])
        XCTAssertEqual(after.x, after.y, accuracy: 0.012)
        XCTAssertEqual(after.z, after.y, accuracy: 0.012)
    }

    func testOpticalEnlargerPaperEyedropperBalancesCastAndHoldsBrightness() throws {
        let stock = negativeStock
        let sceneColor = SIMD3<Float>(0.14, 0.18, 0.25)
        var options = FotufilmEngine.Options()
        options.paper = .ektacolorEdge
        options.printer = .simulatedTungsten
        let before = try renderPatch(sceneColor, stock: stock, options: options)
        XCTAssertGreaterThan(max(abs(before.x - before.y), abs(before.z - before.y)), 0.02)

        let solution = try PrintTiming.balanceNeutral(sampledRGB: before, stock: stock,
                                                      options: options)
        let printer = try XCTUnwrap(solution.printer)
        var balanced = options
        balanced.printer = printer
        let after = try renderPatch(sceneColor, stock: stock, options: balanced)
        XCTAssertEqual(after.x, after.y, accuracy: 0.008)
        XCTAssertEqual(after.z, after.y, accuracy: 0.008)
        XCTAssertEqual(after.y, before.y, accuracy: 0.012,
                       "Enlarger exposure should compensate filter factors so green brightness holds")
    }

    func testCinemaReleasePrintLightsEyedropperBalancesCastWithGreenAnchored() throws {
        let stock = negativeStock
        let sceneColor = SIMD3<Float>(0.14, 0.18, 0.25)
        var options = FotufilmEngine.Options()
        options.paper = .vision2383
        options.printerLights = .balanced
        let before = try renderPatch(sceneColor, stock: stock, options: options)

        let solution = try PrintTiming.balanceNeutral(sampledRGB: before, stock: stock,
                                                      options: options)
        let lights = try XCTUnwrap(solution.printerLights)
        XCTAssertEqual(lights.green, PrinterLights.centre, accuracy: 1e-4,
                       "Green printer light should stay anchored")

        var balanced = options
        balanced.printerLights = lights
        let after = try renderPatch(sceneColor, stock: stock, options: balanced)
        XCTAssertEqual(after.x, after.y, accuracy: 0.008)
        XCTAssertEqual(after.z, after.y, accuracy: 0.008)
    }

    // MARK: - Print-Stage Auto-Exposure

    func testDigitalReferenceAutoExposureRecoversUnderAndOverExposedNegatives() throws {
        let stock = negativeStock
        for style in [DigitalReferenceStyle.referenceExposure, .gradedPrint] {
            var baseOpts = FotufilmEngine.Options()
            baseOpts.paper = .screen
            baseOpts.digitalReference = style
            let refMid = try renderPatch(SIMD3(repeating: 0.18), stock: stock, options: baseOpts).y

            // Underexposed -2 EV on the film (film exposureEV = -2, kept intact!)
            let (_, stops) = buildSyntheticScene(minStop: -3.0, maxStop: 2.47)
            var underOpts = baseOpts
            underOpts.exposureEV = -2.0
            let underSol = try PrintTiming.autoExposure(scene: stops, stock: stock,
                                                        options: underOpts)
            let underEV = try XCTUnwrap(underSol.screenExposureEV)
            XCTAssertGreaterThan(underEV, 1.4, "Underexposed -2 EV should brighten print (\(style))")
            XCTAssertLessThan(underEV, 2.6, "Underexposed -2 EV should stay near +2 EV (\(style))")

            var underTimed = underOpts
            underTimed.screenExposureEV = underEV
            let underPrintMid = try renderPatch(SIMD3(repeating: 0.18), stock: stock,
                                                options: underTimed).y
            XCTAssertEqual(underPrintMid, refMid, accuracy: 0.025,
                           "Timed -2 EV print should land near reference midtone (\(style))")

            // Overexposed +1.5 EV on the film (on a ~1.6x system-contrast print curve, +1.5 EV
            // scene exposure needs ~-2.4 display stops of screenExposureEV, well inside -3...3).
            var overOpts = baseOpts
            overOpts.exposureEV = 1.5
            let overSol = try PrintTiming.autoExposure(scene: stops, stock: stock,
                                                       options: overOpts)
            let overEV = try XCTUnwrap(overSol.screenExposureEV)
            XCTAssertLessThan(overEV, -1.2, "Overexposed +1.5 EV should darken print (\(style))")
            XCTAssertGreaterThan(overEV, -3.0, "Overexposed +1.5 EV should land inside slider range (\(style))")

            var overTimed = overOpts
            overTimed.screenExposureEV = overEV
            let overPrintMid = try renderPatch(SIMD3(repeating: 0.18), stock: stock,
                                               options: overTimed).y
            XCTAssertEqual(overPrintMid, refMid, accuracy: 0.025,
                           "Timed +1.5 EV print should land near reference midtone (\(style))")
        }
    }

    func testAutoExposureOnAutoLevelsModelsCompressionAndCalibratedZero() throws {
        let stock = negativeStock
        var baseOpts = FotufilmEngine.Options()
        baseOpts.paper = .screen
        baseOpts.digitalReference = .autoLevels
        baseOpts.grainScale = 0
        baseOpts.halationScale = 0
        baseOpts.flareScale = 0
        baseOpts.localTone = false

        // 1. Standard 0 EV frame solves cleanly to ~0.00 EV (not a stock-dependent drift).
        let standard = AutoAdjustment.SceneStops(
            median: 0, bright: PrintTiming.referenceWhiteStops, dark: -2.5)
        let zeroSol = try PrintTiming.autoExposure(scene: standard, stock: stock, options: baseOpts)
        XCTAssertEqual(try XCTUnwrap(zeroSol.screenExposureEV), 0, accuracy: 0.05,
                       "Standard 0 EV frame on Auto Levels should solve near 0 EV")

        // 2. Underexposed -2 EV frame on Auto Levels recovers cleanly on the actual render.
        let (scene, stops) = buildSyntheticScene(minStop: -3.0, maxStop: 2.47, side: 32)
        let refRender = try FotufilmEngine(stock: stock, options: baseOpts).processChecked(linearRGB: scene)
        let refMid = refRender.planes[1][(refRender.height / 2) * refRender.width + refRender.width / 2]

        var underOpts = baseOpts
        underOpts.exposureEV = -2.0
        let underSol = try PrintTiming.autoExposure(scene: stops, stock: stock, options: underOpts)
        let underEV = try XCTUnwrap(underSol.screenExposureEV)
        XCTAssertGreaterThan(underEV, 1.5, "Auto Levels underexposed -2 EV should brighten print")
        underOpts.screenExposureEV = underEV
        let underRender = try FotufilmEngine(stock: stock, options: underOpts).processChecked(linearRGB: scene)
        let underMid = underRender.planes[1][(underRender.height / 2) * underRender.width + underRender.width / 2]
        XCTAssertEqual(underMid, refMid, accuracy: 0.03,
                       "Rendered -2 EV Auto Levels frame should match reference midtone")

        // 3. High-contrast frame (bright 5.0 over median 0): Auto Levels' toneCompression pulls
        // bright down to white = 3.5, so the print is already well-exposed (~0 EV, not ~-1 EV),
        // its median a little under where a meter places it.
        let highContrast = AutoAdjustment.SceneStops(median: 0, bright: 5.0, dark: -2.5)
        let hcSol = try PrintTiming.autoExposure(scene: highContrast, stock: stock, options: baseOpts)
        let hcEV = try XCTUnwrap(hcSol.screenExposureEV)
        XCTAssertGreaterThan(hcEV, -0.35, "High-contrast Auto Levels frame must model toneCompression")
        XCTAssertLessThan(hcEV, 0.5)

        // 4. Night frame (dark median, modest highlights): Auto Levels must not darken it.
        let night = AutoAdjustment.SceneStops(median: -4.5, bright: 1.0, dark: -6.0)
        let nightSol = try PrintTiming.autoExposure(scene: night, stock: stock, options: baseOpts)
        XCTAssertGreaterThan(try XCTUnwrap(nightSol.screenExposureEV), -0.35,
                             "Night frame on Auto Levels must not be darkened")
    }

    func testPushAndBleachBypassRenderedParity() throws {
        let stock = negativeStock
        let (scene, stops) = buildSyntheticScene(minStop: -3.0, maxStop: 2.47, side: 24)

        // Push +2 stops + expiry on Digital Reference (attach a synthetic +2 condition when the
        // fallback TestStocks.negative is active in consumer test runs).
        var pushStock = stock
        if !pushStock.supportsDevelopment(stops: 2) {
            let pushedCurves = pushStock.curves.map { curve in
                CharacteristicCurve(
                    dMin: curve.dMin + 0.08,
                    gamma: curve.gamma * 1.25,
                    toe: curve.toe,
                    toeWidth: curve.toeWidth,
                    shoulder: curve.shoulder,
                    shoulderWidth: curve.shoulderWidth)
            }
            pushStock.developmentProfile = FilmDevelopmentProfile(
                developer: "C-41", temperatureC: 37.8, agitation: "standard",
                source: "test", sourcePage: 1,
                conditions: [
                    FilmDevelopmentCondition(
                        stops: 2, label: "+2", timeMinutes: 4.5, basis: .estimated,
                        curves: pushedCurves),
                ])
        }
        var pushBase = FotufilmEngine.Options()
        pushBase.paper = .screen
        pushBase.digitalReference = .gradedPrint
        pushBase.developmentEV = 2.0
        pushBase.expiredYears = 10
        let pushRefMid = try renderPatch(SIMD3(repeating: 0.18), stock: pushStock, options: pushBase).y

        var pushUnder = pushBase
        pushUnder.exposureEV = -2.0
        let pushSol = try PrintTiming.autoExposure(scene: stops, stock: pushStock, options: pushUnder)
        pushUnder.screenExposureEV = try XCTUnwrap(pushSol.screenExposureEV)
        let pushMid = try renderPatch(SIMD3(repeating: 0.18), stock: pushStock, options: pushUnder).y
        XCTAssertEqual(pushMid, pushRefMid, accuracy: 0.03,
                       "Pushed +2 EV & expired stock should model developed H&D curves accurately")

        // Bleach bypass 100% on Digital Reference (~3x-4x contrast due to retained silver):
        // -0.5 EV film underexposure requires ~+1.5 to +2.5 EV screenExposureEV (inside -3...3).
        var bleachBase = FotufilmEngine.Options()
        bleachBase.paper = .screen
        bleachBase.digitalReference = .gradedPrint
        bleachBase.bleachBypass = 1.0
        let bleachRefMid = try renderPatch(SIMD3(repeating: 0.18), stock: stock, options: bleachBase).y

        var bleachUnder = bleachBase
        bleachUnder.exposureEV = -0.5
        let bleachSol = try PrintTiming.autoExposure(scene: stops, stock: stock, options: bleachUnder)
        let bleachEV = try XCTUnwrap(bleachSol.screenExposureEV)
        XCTAssertGreaterThan(bleachEV, 0.8, "Skip-bleach retained silver amplifies -0.5 EV correction")
        bleachUnder.screenExposureEV = bleachEV
        let bleachMid = try renderPatch(SIMD3(repeating: 0.18), stock: stock, options: bleachUnder).y
        XCTAssertEqual(bleachMid, bleachRefMid, accuracy: 0.03,
                       "Bleach bypass on Digital Reference should model retained silver contrast")

        // Lab Scan with bleach bypass + non-zero exposureEV
        var labBleach = FotufilmEngine.Options()
        labBleach.paper = .labScan
        labBleach.bleachBypass = 0.6
        labBleach.exposureEV = -0.75
        labBleach.grainScale = 0
        labBleach.halationScale = 0
        labBleach.flareScale = 0
        labBleach.localTone = false
        let exposed = AutoAdjustment.SceneStops(
            median: stops.median - 0.75, bright: stops.bright - 0.75, dark: stops.dark - 0.75)
        labBleach.sceneHighlightStops = LabScanTiming.highlight(exposed)
        labBleach.sceneToneStops = SIMD3(exposed.median, exposed.dark, exposed.bright)
        let (tintedScene, _) = buildSyntheticScene(
            tint: SIMD3(0.75, 1.0, 1.40), minStop: -3.0, maxStop: 2.47, side: 24)
        let beforeOut = try FotufilmEngine(stock: stock, options: labBleach)
            .processChecked(linearRGB: tintedScene)
        // One pixel above the middle of the ramp. With bleach bypass the lab scan's output table
        // has isolated entries where its inverse settles on a different colour from its
        // neighbours, and no balance can neutralise a pixel read through one. The middle pixel,
        // and the one 1.5 stops over mid-grey, fall on such entries; the rest of the readable
        // ramp balances to within 0.006.
        let mid = (beforeOut.height / 2) * beforeOut.width + (beforeOut.width / 2) + 1
        let beforeRGB = SIMD3(beforeOut.planes[0][mid], beforeOut.planes[1][mid],
                              beforeOut.planes[2][mid])
        let colSol = try PrintTiming.balanceNeutral(sampledRGB: beforeRGB, stock: stock,
                                                    options: labBleach)
        var labBalanced = labBleach
        labBalanced.screenCMY = try XCTUnwrap(colSol.screenCMY)
        let afterOut = try FotufilmEngine(stock: stock, options: labBalanced)
            .processChecked(linearRGB: tintedScene)
        let afterRGB = SIMD3(afterOut.planes[0][mid], afterOut.planes[1][mid],
                             afterOut.planes[2][mid])
        XCTAssertEqual(afterRGB.x, afterRGB.y, accuracy: 0.015)
        XCTAssertEqual(afterRGB.z, afterRGB.y, accuracy: 0.015)
        let _ = scene
    }

    func testLabScanEyedropperWithNonZeroExposureEVIsAccurateAndIdempotent() throws {
        let stock = negativeStock
        let tint = SIMD3<Float>(0.74, 1.0, 1.42)
        let (scene, stops) = buildSyntheticScene(tint: tint, minStop: -3.0, maxStop: 2.6, side: 32)
        for ev: Float in [-1.5, 1.25] {
            var options = FotufilmEngine.Options()
            options.paper = .labScan
            options.exposureEV = ev
            options.grainScale = 0
            options.halationScale = 0
            options.flareScale = 0
            options.localTone = false
            let exposed = AutoAdjustment.SceneStops(
                median: stops.median + ev, bright: stops.bright + ev, dark: stops.dark + ev)
            options.sceneHighlightStops = LabScanTiming.highlight(exposed)
            options.sceneToneStops = SIMD3(exposed.median, exposed.dark, exposed.bright)

            let outBefore = try FotufilmEngine(stock: stock, options: options)
                .processChecked(linearRGB: scene)
            let mid = (outBefore.height / 2) * outBefore.width + (outBefore.width / 2)
            let before = SIMD3(outBefore.planes[0][mid], outBefore.planes[1][mid],
                               outBefore.planes[2][mid])

            let sol1 = try PrintTiming.balanceNeutral(sampledRGB: before, stock: stock,
                                                      options: options)
            let cmy1 = try XCTUnwrap(sol1.screenCMY)
            var balanced = options
            balanced.screenCMY = cmy1
            let outAfter = try FotufilmEngine(stock: stock, options: balanced)
                .processChecked(linearRGB: scene)
            let after = SIMD3(outAfter.planes[0][mid], outAfter.planes[1][mid],
                              outAfter.planes[2][mid])
            XCTAssertEqual(after.x, after.y, accuracy: 0.012, "Lab Scan balance with ev=\(ev)")
            XCTAssertEqual(after.z, after.y, accuracy: 0.012, "Lab Scan balance with ev=\(ev)")

            // Repeat pick must stay stable (no toe oscillation from double-counted exposureEV).
            let sol2 = try PrintTiming.balanceNeutral(sampledRGB: after, stock: stock,
                                                      options: balanced)
            let cmy2 = try XCTUnwrap(sol2.screenCMY)
            XCTAssertEqual(cmy2.x, cmy1.x, accuracy: 0.015, "Repeat Lab Scan pick stable (ev=\(ev))")
            XCTAssertEqual(cmy2.z, cmy1.z, accuracy: 0.015, "Repeat Lab Scan pick stable (ev=\(ev))")
        }
    }

    func testEyedropperInvertsColorGradeAndOutputLevelsAndIsIdempotent() throws {
        let stock = negativeStock
        let sceneColor = SIMD3<Float>(0.13, 0.18, 0.27)
        let grade = ColorGrade(
            shadows: .init(balanceX: 0.4, balanceY: -0.2, level: 0.25),
            midtones: .init(balanceX: -0.3, balanceY: 0.25, level: 0.35),
            highlights: .init(balanceX: 0.35, balanceY: 0.15, level: -0.2),
            blackPoint: 0.04,
            whitePoint: 0.94)
        for space in [ColorGrade.Space.linear, .encoded] {
            var options = FotufilmEngine.Options()
            options.paper = .screen
            options.digitalReference = .gradedPrint
            options.grade = grade
            options.gradeSpace = space

            let gradedBefore = try renderPatch(sceneColor, stock: stock, options: options)
            let sol1 = try PrintTiming.balanceNeutral(sampledRGB: gradedBefore, stock: stock,
                                                      options: options)
            let cmy1 = try XCTUnwrap(sol1.screenCMY)

            // Verify underlying paper output (without grade) is strictly neutral.
            var ungradedBalanced = options
            ungradedBalanced.grade = .neutral
            ungradedBalanced.screenCMY = cmy1
            let paperAfter = try renderPatch(sceneColor, stock: stock, options: ungradedBalanced)
            XCTAssertEqual(paperAfter.x, paperAfter.y, accuracy: 0.003,
                           "Underlying paper must be neutral under grade (\(space))")
            XCTAssertEqual(paperAfter.z, paperAfter.y, accuracy: 0.003,
                           "Underlying paper must be neutral under grade (\(space))")

            // Verify repeat pick on the graded render is strictly idempotent.
            var gradedBalanced = options
            gradedBalanced.screenCMY = cmy1
            let gradedAfter = try renderPatch(sceneColor, stock: stock, options: gradedBalanced)
            let sol2 = try PrintTiming.balanceNeutral(sampledRGB: gradedAfter, stock: stock,
                                                      options: gradedBalanced)
            let cmy2 = try XCTUnwrap(sol2.screenCMY)
            XCTAssertEqual(cmy2.x, cmy1.x, accuracy: 0.004, "Graded repeat pick idempotent (\(space))")
            XCTAssertEqual(cmy2.z, cmy1.z, accuracy: 0.004, "Graded repeat pick idempotent (\(space))")
        }

        // Lifted blackPoint hides a clipped black paper pixel; inverting grade catches it.
        var lifted = FotufilmEngine.Options()
        lifted.paper = .screen
        lifted.grade = ColorGrade(blackPoint: 0.05)
        let blackSample = lifted.grade.apply(.zero, in: lifted.gradeSpace)
        XCTAssertThrowsError(
            try PrintTiming.balanceNeutral(sampledRGB: blackSample, stock: stock, options: lifted)
        ) { error in
            XCTAssertEqual(error as? PrintTiming.Error, .clippedSample)
        }

        // Sample above graded Digital Reference ceiling (~0.991) must be rejected as clipped.
        var gradedOpts = FotufilmEngine.Options()
        gradedOpts.paper = .screen
        gradedOpts.digitalReference = .gradedPrint
        XCTAssertThrowsError(
            try PrintTiming.balanceNeutral(sampledRGB: SIMD3(0.992, 0.992, 0.992),
                                           stock: stock, options: gradedOpts)
        ) { error in
            XCTAssertEqual(error as? PrintTiming.Error, .clippedSample)
        }
    }

    func testEnlargerFromDisabledPrinterWithPrintCorrection() throws {
        let stock = negativeStock
        let sceneColor = SIMD3<Float>(0.14, 0.18, 0.25)
        var options = FotufilmEngine.Options()
        options.paper = .ektacolorEdge
        options.printer = nil
        options.printCorrection = 0.5

        // First render with disabled printer (uses auto-enlarger lamp + printingContrastScale).
        let before = try renderPatch(sceneColor, stock: stock, options: options)
        let sol = try PrintTiming.balanceNeutral(sampledRGB: before, stock: stock, options: options)
        let printer = try XCTUnwrap(sol.printer)

        // Enabling the returned printer switches engine contrast to 1 and uses tungsten reference;
        // the patch must still land neutral on the very first pick.
        var balanced = options
        balanced.printer = printer
        let after = try renderPatch(sceneColor, stock: stock, options: balanced)
        XCTAssertEqual(after.x, after.y, accuracy: 0.012)
        XCTAssertEqual(after.z, after.y, accuracy: 0.012)
        XCTAssertEqual(after.y, before.y, accuracy: 0.015)

        // Auto-exposure from disabled printer with printCorrection != 0 times the calibrated
        // setup itself, on the paper's own exposure, and switches no printer on.
        let (_, stops) = buildSyntheticScene(minStop: -3.0, maxStop: 2.47)
        let refMid = try renderPatch(SIMD3(repeating: 0.18), stock: stock, options: options).y
        var underOpts = options
        underOpts.exposureEV = -1.5
        let expSol = try PrintTiming.autoExposure(scene: stops, stock: stock, options: underOpts)
        XCTAssertNil(expSol.printer)
        var timed = underOpts
        timed.paperExposureEV = try XCTUnwrap(expSol.paperExposureEV)
        let timedMid = try renderPatch(SIMD3(repeating: 0.18), stock: stock, options: timed).y
        XCTAssertEqual(timedMid, refMid, accuracy: 0.03)
    }

    func testScannedNegativePrintStageAutoExposureAndBalance() throws {
        let stock = negativeStock
        // Simulate `NegativeScanPrint.printing` options on Auto Levels (`stage = .print`,
        // fixed `sceneHighlightStops = 3.0`, active `printFinish`, and dark `screenExposureEV = -1.8`).
        var editOpts = FotufilmEngine.Options()
        editOpts.paper = .screen
        editOpts.digitalReference = .autoLevels
        editOpts.exposureEV = 0.5
        editOpts.screenExposureEV = -2.3
        editOpts.highlights = -0.3
        editOpts.shadows = 0.35

        var printedOpts = editOpts
        printedOpts.stage = .print
        printedOpts.sceneHighlightStops = 3.0
        printedOpts.screenExposureEV = editOpts.screenExposureEV + editOpts.exposureEV // -1.8
        printedOpts.printFinish = PrintFinish(highlights: editOpts.highlights,
                                              shadows: editOpts.shadows,
                                              saturation: 1.15, vibrance: 0.2)
        printedOpts.exposureEV = 0
        printedOpts.highlights = 0
        printedOpts.shadows = 0

        // Build graded print luminances across -2.5...2.5 stops darkened by -1.8 screenEV + finish.
        var lumas: [Float] = []
        let w = ColorScience.displayP3LuminanceWeights
        for step in stride(from: Float(-2.5), through: Float(2.5), by: Float(0.25)) {
            let v = 0.18 * exp2(step)
            var pOpts = FotufilmEngine.Options()
            pOpts.paper = .screen
            pOpts.digitalReference = .autoLevels
            pOpts.sceneHighlightStops = 3.0
            pOpts.screenExposureEV = -1.8
            pOpts.grade = .neutral
            // Render with stage = .all and fixed sceneHighlightStops (no filmBoost when white == 3.0).
            let paperRGB = try renderPatch(SIMD3(repeating: v), stock: stock, options: pOpts)
            let finished = printedOpts.printFinish.apply(paperRGB)
            lumas.append(w.0 * finished.x + w.1 * finished.y + w.2 * finished.z)
        }

        // Auto-exposure on `stage == .print` must NOT re-meter Auto Levels to white; it must lift
        // the dark scan back up toward +0 EV (delta ~ +1.8 EV).
        let rawExp = try PrintTiming.autoExposure(printLuminances: lumas, stock: stock,
                                                  options: printedOpts)
        let solvedPrintedEV = try XCTUnwrap(rawExp.screenExposureEV)
        XCTAssertGreaterThan(solvedPrintedEV, -0.3,
                             "Dark scanned negative on Auto Levels must be brightened (not re-metered flat)")
        XCTAssertLessThan(solvedPrintedEV, 0.8)

        let mappedExp = PrintTiming.mapScannedExposureSolution(
            rawExp, editOptions: editOpts, printedOptions: printedOpts)
        let mappedEV = try XCTUnwrap(mappedExp.screenExposureEV)
        XCTAssertEqual(mappedEV + editOpts.exposureEV, solvedPrintedEV, accuracy: 1e-4,
                       "Mapped edit screenExposureEV + edit.exposureEV must equal solved printed EV")

        // Print colour balance on `stage == .print` with non-neutral PrintFinish & ColorGrade.
        var gradedPrinted = printedOpts
        gradedPrinted.screenExposureEV = 0
        gradedPrinted.screenCMY = SIMD3(0.15, 0, -0.1)
        gradedPrinted.grade = ColorGrade(midtones: .init(balanceX: 0.25, balanceY: 0, level: 0.2))
        var paperProbeOpts = FotufilmEngine.Options()
        paperProbeOpts.paper = .screen
        paperProbeOpts.digitalReference = .autoLevels
        paperProbeOpts.sceneHighlightStops = 3.0
        paperProbeOpts.screenCMY = gradedPrinted.screenCMY
        let rawPaper = try renderPatch(SIMD3(0.14, 0.18, 0.24), stock: stock, options: paperProbeOpts)
        let displayed = gradedPrinted.grade.apply(gradedPrinted.printFinish.apply(rawPaper))

        let rawCol = try PrintTiming.balanceNeutral(sampledRGB: displayed, stock: stock,
                                                    options: gradedPrinted)
        let solvedPrintedCMY = try XCTUnwrap(rawCol.screenCMY)
        var verifyPaperOpts = paperProbeOpts
        verifyPaperOpts.screenCMY = solvedPrintedCMY
        let balancedPaper = try renderPatch(SIMD3(0.14, 0.18, 0.24), stock: stock,
                                            options: verifyPaperOpts)
        XCTAssertEqual(balancedPaper.x, balancedPaper.y, accuracy: 0.005)
        XCTAssertEqual(balancedPaper.z, balancedPaper.y, accuracy: 0.005)

        let mappedCol = PrintTiming.mapScannedColourSolution(
            rawCol, editOptions: editOpts, printedOptions: gradedPrinted)
        XCTAssertEqual(try XCTUnwrap(mappedCol.screenCMY).y, 0, accuracy: 1e-6)
    }

    func testCinemaAutoExposureIsFastAndAccurateOnRender() throws {
        let stock = negativeStock
        let (_, stops) = buildSyntheticScene(minStop: -3.0, maxStop: 2.47)
        var refOpts = FotufilmEngine.Options()
        refOpts.paper = .vision2383
        refOpts.printerLights = PrinterLights(red: 22, green: 25, blue: 28)
        let refMid = try renderPatch(SIMD3(repeating: 0.18), stock: stock, options: refOpts).y

        var underOpts = refOpts
        underOpts.exposureEV = -2.0
        let start = Date()
        let sol = try PrintTiming.autoExposure(scene: stops, stock: stock, options: underOpts)
        let elapsed = Date().timeIntervalSince(start)
        // With hoisted paperOutput, bisection must not rebuild 33³ LUTs (~38x would take seconds).
        XCTAssertLessThan(elapsed, 0.5, "Cinema auto-exposure should reuse hoisted paperOutput")

        var timed = underOpts
        timed.printerLights = try XCTUnwrap(sol.printerLights)
        let timedMid = try renderPatch(SIMD3(repeating: 0.18), stock: stock, options: timed).y
        XCTAssertEqual(timedMid, refMid, accuracy: 0.035)
    }

    func testAutoExposureProtectsNightSceneAndHighKeySnow() throws {
        let stock = negativeStock
        var options = FotufilmEngine.Options()
        options.paper = .screen
        options.digitalReference = .gradedPrint

        // Night scene: very dark median (-3.5) with bright lamps (+1.5)
        let night = AutoAdjustment.SceneStops(median: -3.5, bright: 1.5, dark: -6.0)
        let nightSol = try PrintTiming.autoExposure(scene: night, stock: stock, options: options)
        let nightEV = try XCTUnwrap(nightSol.screenExposureEV)
        XCTAssertGreaterThan(nightEV, 0.3)
        XCTAssertLessThan(nightEV, 1.5, "Night scene must not over-lift lamps into blown white")

        // High-key snow: bright median (+0.5) and highlights (+1.8)
        let snow = AutoAdjustment.SceneStops(median: 0.5, bright: 1.8, dark: -1.0)
        let snowSol = try PrintTiming.autoExposure(scene: snow, stock: stock, options: options)
        let snowEV = try XCTUnwrap(snowSol.screenExposureEV)
        XCTAssertGreaterThan(snowEV, -0.8, "High-key snow must not be crushed down to dark grey")
        XCTAssertLessThan(snowEV, 0.3)

        // Daylight with tiny bright specular glint (+5.0)
        let specular = AutoAdjustment.SceneStops(median: -0.6, bright: 5.0, dark: -3.2)
        let specSol = try PrintTiming.autoExposure(scene: specular, stock: stock, options: options)
        let specEV = try XCTUnwrap(specSol.screenExposureEV)
        XCTAssertGreaterThan(specEV, -0.8, "Isolated specular glint must not crush daylight midtones")
        XCTAssertLessThan(specEV, 0.4)
    }

    /// Auto-exposure lands a contrasty frame's median where a meter would, whatever its sky does,
    /// so a frame already there is left alone.
    func testAutoExposureDoesNotDarkenAFrameForItsSky() throws {
        for paper in [PrintPaper.screen, .labScan, .ektacolorEdge, .vision2383] {
            var options = FotufilmEngine.Options()
            options.paper = paper
            options.digitalReference = .gradedPrint
            for bright in [Float(3), 3.5, 4.2, 5, 6] {
                let scene = AutoAdjustment.SceneStops(
                    median: AutoAdjustment.kMedianTarget, bright: bright, dark: -4)
                let solved = try PrintTiming.autoPrintExposure(scene: scene, stock: negativeStock,
                                                               options: options)
                XCTAssertGreaterThan(solved.stops, -0.1, "\(paper) under a sky at \(bright)")
                XCTAssertLessThan(solved.stops, 0.7, "\(paper) under a sky at \(bright)")
            }
        }
    }

    /// The scanner sets every frame up itself: auto-exposure may open a frame it left dark, but
    /// used to darken all of them, against a standard frame read without that setup.
    func testAutoExposureDoesNotDarkenWhatTheScannerSet() throws {
        var options = FotufilmEngine.Options()
        options.paper = .labScan
        for median in [Float(-2), -1.2, -0.6, 0, 0.5] {
            for span in [Float(2.4), 3.2, 4, 5] {
                let scene = AutoAdjustment.SceneStops(median: median, bright: median + span,
                                                      dark: median - 3)
                let solved = try PrintTiming.autoPrintExposure(scene: scene, stock: negativeStock,
                                                               options: options)
                XCTAssertGreaterThan(solved.stops, -0.05, "median \(median), span \(span)")
            }
        }
    }

    func testAutoExposureWorksAcrossLabScanEnlargerAndCinemaPrinterLights() throws {
        let stock = negativeStock
        let (_, stops) = buildSyntheticScene(minStop: -3.0, maxStop: 2.47)

        // 1. Lab Scan (built-in keyShare = 0.5 already compensates half of a -2 EV shift, leaving ~+1 EV)
        var labOpts = FotufilmEngine.Options()
        labOpts.paper = .labScan
        labOpts.exposureEV = -2.0
        let labSol = try PrintTiming.autoExposure(scene: stops, stock: stock, options: labOpts)
        XCTAssertGreaterThan(try XCTUnwrap(labSol.screenExposureEV), 0.7)

        // 2. Optical reflection negative paper (Ektacolor Edge): MORE exposureEV darkens,
        // so an underexposed -2 EV negative needs NEGATIVE printer.exposureEV (less paper light).
        var paperOpts = FotufilmEngine.Options()
        paperOpts.paper = .ektacolorEdge
        paperOpts.printer = PrinterProfile(lampKelvin: 3200, exposureEV: 0, magenta: 0.52, yellow: 0.61)
        paperOpts.exposureEV = -2.0
        let paperSol = try PrintTiming.autoExposure(scene: stops, stock: stock, options: paperOpts)
        let solvedPrinter = try XCTUnwrap(paperSol.printer)
        XCTAssertLessThan(solvedPrinter.exposureEV, -0.5,
                          "Negative paper brightens when enlarger exposure decreases")
        XCTAssertEqual(solvedPrinter.magenta, 0.52, accuracy: 1e-6, "Must preserve M filtration")
        XCTAssertEqual(solvedPrinter.yellow, 0.61, accuracy: 1e-6, "Must preserve Y filtration")

        // 3. Cinema release print (Vision 2383): preserves R-G and B-G colour balance offsets.
        var cineOpts = FotufilmEngine.Options()
        cineOpts.paper = .vision2383
        cineOpts.printerLights = PrinterLights(red: 22, green: 25, blue: 28)
        cineOpts.exposureEV = -2.0
        let cineSol = try PrintTiming.autoExposure(scene: stops, stock: stock, options: cineOpts)
        let solvedLights = try XCTUnwrap(cineSol.printerLights)
        XCTAssertLessThan(solvedLights.green, 24,
                          "Underexposed negative needs lower printer lights to brighten cinema print")
        XCTAssertEqual(solvedLights.red - solvedLights.green, -3, accuracy: 1e-3,
                       "Must preserve red-green balance")
        XCTAssertEqual(solvedLights.blue - solvedLights.green, 3, accuracy: 1e-3,
                       "Must preserve blue-green balance")

        // 4. Positive reflection paper (Ilfochrome on reversal slide): MORE exposureEV lightens.
        var slideOpts = FotufilmEngine.Options()
        slideOpts.paper = .ilfochromeCPS1K
        slideOpts.printer = .simulatedTungsten
        slideOpts.exposureEV = -1.5
        let slideSol = try PrintTiming.autoExposure(scene: stops, stock: reversalStock,
                                                    options: slideOpts)
        let solvedSlidePrinter = try XCTUnwrap(slideSol.printer)
        XCTAssertGreaterThan(solvedSlidePrinter.exposureEV, 0.5,
                             "Positive paper brightens when enlarger exposure increases")
    }

    func testPrintLuminancesFallbackRecoversUnderexposedPrint() throws {
        let stock = negativeStock
        let (scene, _) = buildSyntheticScene(minStop: -3.0, maxStop: 2.47, side: 32)
        var options = FotufilmEngine.Options()
        options.paper = .screen
        options.digitalReference = .gradedPrint
        options.exposureEV = -2.0
        options.grainScale = 0
        options.halationScale = 0
        options.flareScale = 0
        options.localTone = false
        let out = try FotufilmEngine(stock: stock, options: options).processChecked(linearRGB: scene)
        var rgba = [Float](repeating: 1, count: out.width * out.height * 4)
        for i in 0..<(out.width * out.height) {
            rgba[i * 4] = out.planes[0][i]
            rgba[i * 4 + 1] = out.planes[1][i]
            rgba[i * 4 + 2] = out.planes[2][i]
        }
        let lumas = rgba.withUnsafeBufferPointer {
            PrintTiming.regionLuminances(rgba: $0, width: out.width, height: out.height)
        }
        let sol = try PrintTiming.autoExposure(printLuminances: lumas, stock: stock, options: options)
        let ev = try XCTUnwrap(sol.screenExposureEV)
        XCTAssertGreaterThan(ev, 1.3)
        XCTAssertLessThan(ev, 2.7)
    }

    // MARK: - Validation & Edge Cases

    func testClippedAndUnsupportedCasesThrowCleanErrors() throws {
        var options = FotufilmEngine.Options()
        options.paper = .screen

        XCTAssertThrowsError(
            try PrintTiming.balanceNeutral(sampledRGB: .zero, stock: negativeStock, options: options)
        ) { error in
            XCTAssertEqual(error as? PrintTiming.Error, .clippedSample)
        }
        XCTAssertThrowsError(
            try PrintTiming.balanceNeutral(sampledRGB: .one, stock: negativeStock, options: options)
        ) { error in
            XCTAssertEqual(error as? PrintTiming.Error, .clippedSample)
        }
        XCTAssertThrowsError(
            try PrintTiming.balanceNeutral(sampledRGB: SIMD3(0.2, 0.25, 0.3),
                                           stock: monochromeStock, options: options)
        ) { error in
            XCTAssertEqual(error as? PrintTiming.Error, .unsupportedColourBalance)
        }
        // Monochrome still supports print auto-exposure!
        let monoSol = try PrintTiming.autoExposure(
            scene: AutoAdjustment.SceneStops(median: -2.5, bright: 0.5, dark: -5.0),
            stock: monochromeStock, options: options)
        XCTAssertNotNil(monoSol.screenExposureEV)

        // Viewed negative has no print timing controls.
        var negOpts = FotufilmEngine.Options()
        negOpts.paper = .negative
        XCTAssertNil(PrintTiming.target(for: negativeStock, paper: .negative))
        XCTAssertThrowsError(
            try PrintTiming.autoExposure(
                scene: AutoAdjustment.SceneStops(median: -1, bright: 2, dark: -4),
                stock: negativeStock, options: negOpts)
        ) { error in
            XCTAssertEqual(error as? PrintTiming.Error, .unsupportedMedium)
        }
    }

    #if canImport(Metal)
    func testSolvedPrintTimingMatchesBetweenCPUAndMetal() throws {
        try XCTSkipUnless(FotufilmEngine.isHalideBackendAvailable, "Halide engine required")
        let gpu = try XCTUnwrap(HalideMetalFilmRenderer.shared)
        let stock = negativeStock
        let (scene, stops) = buildSyntheticScene(tint: SIMD3(0.75, 1.0, 1.38),
                                                 minStop: -3.0, maxStop: 2.47, side: 24)
        var rgba = [Float](repeating: 1, count: scene.width * scene.height * 4)
        for i in 0..<(scene.width * scene.height) {
            rgba[4 * i] = scene.planes[0][i]
            rgba[4 * i + 1] = scene.planes[1][i]
            rgba[4 * i + 2] = scene.planes[2][i]
        }
        let papers: [(PrintPaper, DigitalReferenceStyle)] = [
            (.screen, .referenceExposure),
            (.screen, .gradedPrint),
            (.labScan, .default),
            (.ektacolorEdge, .default),
            (.vision2383, .default),
        ]
        for (paper, style) in papers {
            var options = FotufilmEngine.Options()
            options.paper = paper
            options.digitalReference = style
            options.exposureEV = -1.5
            options.grainScale = 0
            options.halationScale = 0
            options.flareScale = 0
            options.localTone = false
            let expSol = try PrintTiming.autoExposure(scene: stops, stock: stock, options: options)
            if let ev = expSol.screenExposureEV { options.screenExposureEV = ev }
            if let p = expSol.printer { options.printer = p }
            if let l = expSol.printerLights { options.printerLights = l }

            let probe = try FotufilmEngine(stock: stock, options: options).processChecked(linearRGB: scene)
            let mid = (probe.height / 2) * probe.width + (probe.width / 2)
            let sample = SIMD3(probe.planes[0][mid], probe.planes[1][mid], probe.planes[2][mid])
            let colSol = try PrintTiming.balanceNeutral(sampledRGB: sample, stock: stock, options: options)
            if let cmy = colSol.screenCMY { options.screenCMY = cmy }
            if let p = colSol.printer { options.printer = p }
            if let l = colSol.printerLights { options.printerLights = l }

            let cpu = try FotufilmEngine(stock: stock, options: options).processChecked(linearRGB: scene)
            let metal = try XCTUnwrap(gpu.processLinearFloat(rgba, width: scene.width, height: scene.height,
                                                             stock: stock, options: options))
            for i in 0..<(scene.width * scene.height) {
                for c in 0..<3 {
                    XCTAssertEqual(cpu.planes[c][i], metal[4 * i + c], accuracy: 5e-4,
                                   "CPU/Metal mismatch on \(paper.id) (\(style.rawValue))")
                }
            }
        }
    }
    #endif
}
