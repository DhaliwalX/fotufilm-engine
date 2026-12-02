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
            XCTAssertEqual(after.x, after.y, accuracy: 0.002,
                           "Red should match green after balance (\(style), grade \(grade))")
            XCTAssertEqual(after.z, after.y, accuracy: 0.002,
                           "Blue should match green after balance (\(style), grade \(grade))")
            XCTAssertEqual(after.y, before.y, accuracy: 0.002,
                           "Green luminance must stay anchored (\(style), grade \(grade))")

            // Idempotency: picking the exact same balanced patch yields the same CMY.
            let repeatSolution = try PrintTiming.balanceNeutral(sampledRGB: after, stock: stock,
                                                                options: balanced)
            let repeatCMY = try XCTUnwrap(repeatSolution.screenCMY)
            XCTAssertEqual(repeatCMY.x, cmy.x, accuracy: 0.004, "Repeat pick should be idempotent (\(style))")
            XCTAssertEqual(repeatCMY.y, 0, accuracy: 1e-6)
            XCTAssertEqual(repeatCMY.z, cmy.z, accuracy: 0.004, "Repeat pick should be idempotent (\(style))")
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
            XCTAssertEqual(underPrintMid, refMid, accuracy: 0.06,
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
            XCTAssertEqual(overPrintMid, refMid, accuracy: 0.06,
                           "Timed +1.5 EV print should land near reference midtone (\(style))")
        }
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
