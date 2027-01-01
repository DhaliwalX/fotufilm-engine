import XCTest
@testable import FotufilmCore
#if canImport(Metal)
import FotufilmMetal
#endif

final class DigitalReferenceReceiverTests: XCTestCase {
    private var stock: FilmStock { TestStocks.negative }

    /// Walks only development and the receiver. Independent layer exposure is intentional:
    /// these interventions test whether the output preserves the negative's information.
    private func positive(_ stock: FilmStock, exposure: SIMD3<Float>,
                          style: DigitalReferenceStyle = .default,
                          sceneHighlightStops: Float? = nil,
                          grade: Float = 2, screenExposure: Float = 0,
                          cmy: SIMD3<Float> = .zero,
                          bands: ReceiverBands = .paper) -> SIMD3<Float> {
        let tables = SpectralRuntime.tables(for: stock, paper: .screen, digitalReference: style,
                                            screenGrade: grade, screenExposureEV: screenExposure,
                                            receiverBands: bands)
        let activation = SIMD3<Float>((0..<3).map { c in
            let curve = stock.curves[c]
            let density = stock.developedDensity(layer: c, logExposure: exposure[c])
            return (density - curve.dMin) / (curve.dMax - curve.dMin)
        })
        let relative = tables.filmOutput.sample(activation)
        // A positive's reference exposure is the direct view: no paper stage at all.
        guard let paperOutput = tables.paperOutput else { return relative }
        let curves = PrintPaper.screen.printCurves(for: stock, digitalReference: style)
        let midpoints = PrintPaper.screen.printExposureMidpoints(for: stock,
                                                                 digitalReference: style)
        let levels = DigitalReferenceReceiver.levels(for: stock, style: style,
                                                     sceneHighlightStops: sceneHighlightStops)
        let shift = levels.shift + SpectralRuntime.screenExposureShift(
            screenExposure, stock: stock, paper: .screen, digitalReference: style,
            screenGrade: grade)
        let printed = SIMD3<Float>((0..<3).map { c in
            let curve = curves[c]
            let correction = DigitalReferenceReceiver.colourShift(cmy, stock: stock, paper: .screen)
            let x = midpoints[c] + shift + correction[c] + levels.scale * relative[c]
            return (curve.density(logExposure: x) - curve.dMin) / (curve.dMax - curve.dMin)
        })
        return paperOutput.sample(printed)
    }

    func testCMYDirectionDensityAndNeutralToneScaleAcrossStyles() {
        for style in Self.styles {
            let baseline = positive(stock, exposure: .zero, style: style)
            XCTAssertEqual(baseline, positive(stock, exposure: .zero, style: style, cmy: .zero))
            for channel in 0..<3 {
                var correction = SIMD3<Float>.zero
                correction[channel] = 0.25
                let added = positive(stock, exposure: .zero, style: style, cmy: correction)
                let removed = positive(stock, exposure: .zero, style: style, cmy: -correction)
                XCTAssertLessThan(added[channel], baseline[channel] - 0.01, "\(style) / \(channel)")
                XCTAssertGreaterThan(removed[channel], baseline[channel] + 0.01)
                for other in 0..<3 where other != channel {
                    XCTAssertEqual(added[other], baseline[other], accuracy: 0.002)
                }
            }
            let darkened = positive(stock, exposure: .zero, style: style,
                                    cmy: SIMD3(repeating: 0.25))
            for c in 0..<3 { XCTAssertLessThan(darkened[c], baseline[c]) }
            let corrections: [SIMD3<Float>] = [.zero, SIMD3(0.25, -0.15, 0.1), SIMD3(-1, 1, -1)]
            let stops: [Float] = [-8, -4, -1, 0, 2, 5, 8]
            let weights = ColorScience.displayP3LuminanceWeights
            for cmy in corrections {
                let tone = SpectralRuntime.neutralToneScale(stops: stops, stock: stock,
                    paper: .screen, printCorrection: 0, digitalReference: style, screenCMY: cmy)
                var previous: Float = -1
                for (i, stop) in stops.enumerated() {
                    let rgb = positive(stock, exposure: SIMD3(repeating: stop * log10(2)),
                                       style: style, cmy: cmy)
                    XCTAssertTrue((0..<3).allSatisfy { rgb[$0].isFinite && rgb[$0] >= 0 })
                    let y = weights.0 * rgb.x + weights.1 * rgb.y + weights.2 * rgb.z
                    XCTAssertGreaterThanOrEqual(y + 0.002, previous)
                    XCTAssertEqual(y, tone[i], accuracy: 0.012)
                    previous = y
                }
            }
        }
    }

    func testCMYIsIgnoredOutsideColourNegativeScreenAndClampsFiniteValues() throws {
        for id in ["example-monochrome-100", "example-reversal-64", "instaxmini"] {
            let film = try XCTUnwrap(FilmStock.named(id))
            XCTAssertEqual(DigitalReferenceReceiver.colourShift(SIMD3(repeating: 1),
                stock: film, paper: .screen), .zero)
        }
        // Lab Scan takes its keys on the film's exposure (`LabScanTiming`).
        for paper: PrintPaper in [.ektacolorEdge, .labScan, .negative] {
            XCTAssertEqual(DigitalReferenceReceiver.colourShift(SIMD3(repeating: 1),
                stock: stock, paper: paper), .zero)
        }
        XCTAssertEqual(DigitalReferenceReceiver.colourShift(SIMD3(2, -2, .nan),
            stock: stock, paper: .screen), SIMD3(0.3, -0.3, 0))
    }

    func testCMYSurvivesRepeatedAutoLevelsWithoutRebuildingTables() throws {
        var options = FotufilmEngine.Options()
        options.paper = .screen
        var baseline = try FilmEngineInvocation(validating: stock, options: options, width: 16, height: 16)
        options.screenCMY = SIMD3(0.2, -0.1, 0.3)
        var corrected = try FilmEngineInvocation(validating: stock, options: options, width: 16, height: 16)
        XCTAssertEqual(baseline.spectralCacheID, corrected.spectralCacheID)
        let delta = zip(corrected.configuration, baseline.configuration).map(-)
        XCTAssertEqual(delta.filter { abs($0) > 1e-6 }.count, 3)
        for level: Float in [0.18, 8, 0.02, 8] {
            let pixels = [Float](repeating: level, count: 16 * 16 * 4)
            var measurement = baseline.toneBaseMeasurement()
            pixels.withUnsafeBufferPointer { measurement.add(linearRGBA: $0.baseAddress!, rows: 0..<16) }
            baseline.setToneBase(measurement)
            corrected.setToneBase(measurement)
            for i in delta.indices {
                XCTAssertEqual(corrected.configuration[i] - baseline.configuration[i], delta[i], accuracy: 1e-6)
            }
        }
    }

    private static let styles = DigitalReferenceStyle.allCases

    private func distance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        (a - b).maxMagnitude
    }

    func testNegativeDyeSpectraAffectScreenColors() {
        var changed = stock
        let dyes = stock.spectralProfile.imageDyeDensity
        changed.spectralProfile.imageDyeDensity = [dyes[2], dyes[0], dyes[1]]
        let exposures: [SIMD3<Float>] = [SIMD3(0.4, -0.5, -0.6), SIMD3(-0.6, 0.3, -0.4),
                                        SIMD3(-0.5, -0.3, 0.4)]
        let differences = exposures.map { distance(positive(stock, exposure: $0),
                                                   positive(changed, exposure: $0)) }
        XCTAssertGreaterThan(differences.min()!, 0.025,
                             "a digital positive must respond to the negative's dye spectra")
    }

    func testIndividualLayerCurvesSurviveAnUnchangedMeanCurve() {
        var original = stock
        original.curves = [Float(0.45), 0.65, 0.85].enumerated().map { c, gamma in
            CharacteristicCurve(dMin: [Float(0.2), 0.6, 0.9][c], gamma: gamma,
                                toe: -1.2, toeWidth: 0.2, shoulder: 2.5, shoulderWidth: 0.3)
        }
        var changed = original
        changed.curves = [original.curves[2], original.curves[0], original.curves[1]]
        // Permuting the records leaves their average unchanged. A curve-to-average inverse
        // would erase this difference everywhere, even with identical exposure in all layers.
        for logExposure: Float in [-0.7, 0.6] {
            let exposure = SIMD3<Float>(repeating: logExposure)
            XCTAssertGreaterThan(distance(positive(original, exposure: exposure),
                                          positive(changed, exposure: exposure)), 0.015)
        }
        for film in [original, changed] {
            let gray = positive(film, exposure: .zero)
            XCTAssertLessThan(distance(gray, SIMD3(repeating: 0.18)), 0.004,
                              "single-point reference balance must remain stable")
        }
    }

    func testReceiverIsFixedAcrossColorNegatives() {
        var changed = stock
        changed.paperCurve.gamma *= 1.5
        changed.curves.reverse()
        changed.spectralProfile.layerSensitivity.reverse()
        for style in Self.styles {
            let original = SpectralRuntime.tables(for: stock, paper: .screen,
                                                  digitalReference: style)
            let other = SpectralRuntime.tables(for: changed, paper: .screen,
                                               digitalReference: style)
            XCTAssertEqual(original.paperOutput!.values, other.paperOutput!.values,
                           "\(style): the receiver must not characterize away each film's capture response")
        }
        let original = SpectralRuntime.tables(for: stock, paper: .screen)
        let other = SpectralRuntime.tables(for: changed, paper: .screen)
        let density = SIMD3<Float>(0.2, 0.5, 0.8)
        XCTAssertNotEqual(original.filmOutput.sample(density), other.filmOutput.sample(density))
        XCTAssertEqual(PrintPaper.screen.printCurves(for: stock).map(\.gamma),
                       PrintPaper.screen.printCurves(for: changed).map(\.gamma))
    }

    func testReceiverSeparatesSmallReferenceDyeChangesAndHoldsNeutral() {
        let dyes = DigitalReferenceReceiver.referenceDyes
        for bands in Self.bandSets {
            let unmix = DigitalReferenceReceiver.unmix(bands)
            func energy(_ density: SIMD3<Float>) -> SIMD3<Float> {
                SpectralRuntime.paperExposure(density: [density.x, density.y, density.z],
                    dyes: dyes, lamp: DigitalReferenceReceiver.referenceIlluminant,
                    paperSensitivity: bands.sensitivity)
            }
            let center = SIMD3<Float>(repeating: 1)
            let reference = energy(center)
            for channel in 0..<3 {
                var delta = SIMD3<Float>(repeating: 0)
                delta[channel] = 0.002
                let ratio = energy(center + delta) / reference
                let reading = unmix.read(SIMD3(log10(ratio.x), log10(ratio.y), log10(ratio.z)))
                XCTAssertLessThan(distance(reading, -delta), 2e-6,
                                  "\(bands): band overlap must not create a shared color bias")
            }
            for level: Float in [-3, -0.5, 0, 0.5, 3] {
                let neutral = SIMD3<Float>(repeating: level)
                XCTAssertLessThan(distance(unmix.read(neutral), neutral), 1e-6)
            }
            for delta in [SIMD3<Float>(1.4, -0.3, -1.1),
                          SIMD3<Float>(-1.1, 1.3, -0.2),
                          SIMD3<Float>(0.2, -1.2, 1.0)] {
                let ratio = energy(center + delta) / reference
                let reading = unmix.read(SIMD3(log10(ratio.x), log10(ratio.y), log10(ratio.z)))
                XCTAssertLessThan(
                    distance(reading, -delta), 1e-5,
                    "\(bands): nonlinear unmix must recover saturated reference dye excursions")
            }
        }
    }

    /// The paper's bands, a minilab scanner's and a narrowband RGB light's.
    private static let bandSets: [ReceiverBands] = [
        .paper, ReceiverBands(red: 630, green: 545, blue: 465),
        ReceiverBands(red: 665, green: 525, blue: 455),
    ]

    func testReceiverBandsDefaultToThePaperAndMoveOnlyColourScreenTables() throws {
        XCTAssertEqual(ReceiverBands.paper, ReceiverBands(red: 700, green: 545, blue: 470))
        XCTAssertEqual(ReceiverBands.paper.sensitivity, SpectralGrid.paperSensitivity)
        XCTAssertEqual(PrintPaper.screen.sensitivity, SpectralGrid.paperSensitivity)
        // A moved band keeps the measured shape: its peak lands where it was placed.
        let minilab = Self.bandSets[1]
        for band in 0..<3 {
            let sensitivity = minilab.sensitivity[band]
            let peak = sensitivity.indices.max { sensitivity[$0] < sensitivity[$1] }!
            XCTAssertEqual(SpectralGrid.wavelengths[peak], minilab[band], accuracy: 2.5)
        }
        XCTAssertEqual(ReceiverBands(red: 900, green: .nan, blue: 300).clamped,
                       ReceiverBands(red: 740, green: 545, blue: 400))

        let rest = SpectralRuntime.cacheIdentifier(for: stock, paper: .screen)
        XCTAssertEqual(rest, SpectralRuntime.cacheIdentifier(for: stock, paper: .screen,
                                                             receiverBands: .paper))
        XCTAssertNotEqual(rest, SpectralRuntime.cacheIdentifier(for: stock, paper: .screen,
                                                                receiverBands: minilab))
        for id in ["example-monochrome-100", "instaxmini"] {
            let film = try XCTUnwrap(FilmStock.named(id))
            XCTAssertEqual(SpectralRuntime.cacheIdentifier(for: film, paper: .screen),
                           SpectralRuntime.cacheIdentifier(for: film, paper: .screen,
                                                           receiverBands: minilab), id)
        }
        let slide = try XCTUnwrap(FilmStock.named("example-reversal-64"))
        XCTAssertNotEqual(SpectralRuntime.cacheIdentifier(for: slide, paper: .screen),
                          SpectralRuntime.cacheIdentifier(for: slide, paper: .screen,
                                                          receiverBands: minilab))
        for paper: PrintPaper in [.ektacolorEdge, .labScan, .negative] {
            XCTAssertEqual(SpectralRuntime.cacheIdentifier(for: stock, paper: paper),
                           SpectralRuntime.cacheIdentifier(for: stock, paper: paper,
                                                           receiverBands: minilab), "\(paper)")
        }
    }

    func testMovedReceiverBandsHoldTheGreysAndChangeColour() {
        let red = SIMD3<Float>(0.3, -0.2, -0.2)
        for style in Self.styles {
            let paperRed = positive(stock, exposure: red, style: style)
            for bands in Self.bandSets.dropFirst() {
                for stops: Float in [-6, -3, -1, 0, 1, 3, 5] {
                    let exposure = SIMD3<Float>(repeating: stops * log10(2))
                    let grey = positive(stock, exposure: exposure, style: style, bands: bands)
                    XCTAssertLessThan(distance(grey, positive(stock, exposure: exposure, style: style)),
                                      0.004, "\(style) \(bands) \(stops): greys print as on the paper's bands")
                }
                XCTAssertGreaterThan(distance(positive(stock, exposure: red, style: style,
                                                       bands: bands), paperRed), 0.002,
                                     "\(style) \(bands): moved bands read colour differently")
                let tone = SpectralRuntime.neutralToneScale(stops: [-2, 0, 2], stock: stock,
                    paper: .screen, printCorrection: 0, digitalReference: style,
                    receiverBands: bands)
                let weights = ColorScience.displayP3LuminanceWeights
                for (i, stop) in [Float(-2), 0, 2].enumerated() {
                    let rgb = positive(stock, exposure: SIMD3(repeating: stop * log10(2)),
                                       style: style, bands: bands)
                    let y = weights.0 * rgb.x + weights.1 * rgb.y + weights.2 * rgb.z
                    XCTAssertEqual(y, tone[i], accuracy: 0.012, "\(style) \(bands) \(stop)")
                }
            }
        }
    }

    /// A slide read through moved bands: greys develop as through the paper's bands at every
    /// level and in every style, and saturated colours separate differently.
    func testSlidesReadThroughMovedBandsHoldTheirGreysAndChangeColour() throws {
        let greys: [Float] = [0.01, 0.05, 0.18, 0.45, 1.2]
        // Two nearly equal saturated yellows: a scan reads them nearly equal too, where an
        // unstable inversion would speckle.
        let colours: [SIMD3<Float>] = [SIMD3(0.5, 0.04, 0.04), SIMD3(0.04, 0.35, 0.06),
                                       SIMD3(0.03, 0.06, 0.45), SIMD3(0.7, 0.6, 0.02),
                                       SIMD3(0.7, 0.6, 0.024)]
        let patches = greys.map { SIMD3<Float>(repeating: $0) } + colours
        let side = 8
        var scene = ImageBuffer(width: side * patches.count, height: side)
        for (index, patch) in patches.enumerated() {
            for y in 0..<side { for x in (index * side)..<((index + 1) * side) {
                for c in 0..<3 { scene.planes[c][y * scene.width + x] = patch[c] }
            }}
        }
        for id in ["example-reversal-64", "velvia50"] {
            var film = try XCTUnwrap(FilmStock.named(id), id)
            film.emulsionDiffusionMM = [0, 0, 0]
            film.emulsionDiffusionSecondaryMM = [0, 0, 0]
            film.adjacencyStrength = 0
            for style in Self.styles {
                func render(_ bands: ReceiverBands) throws -> [SIMD3<Float>] {
                    var options = FotufilmEngine.Options()
                    options.paper = .screen; options.grainScale = 0; options.halationScale = 0
                    options.flareScale = 0; options.localTone = false
                    options.digitalReference = style; options.sceneHighlightStops = 3
                    options.receiverBands = bands
                    let output = try FotufilmEngine(stock: film, options: options)
                        .processChecked(linearRGB: scene)
                    return patches.indices.map { index in
                        let pixel = side / 2 * scene.width + index * side + side / 2
                        return SIMD3((0..<3).map { output.planes[$0][pixel] })
                    }
                }
                let paper = try render(.paper)
                for bands in Self.bandSets.dropFirst() {
                    let moved = try render(bands)
                    for index in greys.indices {
                        XCTAssertLessThan(distance(moved[index], paper[index]), 0.004,
                                          "\(id) \(style) \(bands) grey \(greys[index])")
                    }
                    let change = colours.indices.map {
                        distance(moved[greys.count + $0], paper[greys.count + $0])
                    }
                    XCTAssertGreaterThan(change.max()!, 0.01, "\(id) \(style) \(bands)")
                    let yellows = patches.count - 2
                    XCTAssertLessThan(distance(moved[yellows], moved[yellows + 1]),
                                      distance(paper[yellows], paper[yellows + 1]) * 2 + 0.01,
                                      "\(id) \(style) \(bands) yellows stay together")
                }
            }
        }
    }

    func testYellowStaysDistinctFromOrangeAcrossNegativeFamilies() throws {
        func hue(_ color: SIMD3<Float>) -> Float {
            let linear = ColorScience.linearDisplayP3ToSRGB(color)
            let rgb = SIMD3<Float>((0..<3).map {
                ColorScience.linearToSrgb(min(max(linear[$0], 0), 1))
            })
            let low = min(rgb.x, rgb.y, rgb.z), high = max(rgb.x, rgb.y, rgb.z)
            let span = max(high - low, 1e-6)
            let sector: Float = high == rgb.x ? (rgb.y - rgb.z) / span
                : high == rgb.y ? 2 + (rgb.z - rgb.x) / span
                : 4 + (rgb.x - rgb.y) / span
            return sector < 0 ? (sector + 6) * 60 : sector * 60
        }
        let colors: [SIMD3<Float>] = [SIMD3(0.8, 0.75, 0.12), SIMD3(0.85, 0.48, 0.12)]
        var scene = ImageBuffer(width: 32, height: 16)
        for (patch, color) in colors.enumerated() {
            let linear = SIMD3<Float>((0..<3).map { ColorScience.srgbToLinear(color[$0]) })
            let rgb = ColorScience.linearSRGBToRec2020(linear)
            for y in 0..<16 { for x in (patch * 16)..<((patch + 1) * 16) {
                for c in 0..<3 { scene.planes[c][y * 32 + x] = rgb[c] }
            }}
        }
        for id in ["portra400", "gold200", "superia400", "vision500t"] {
            var film = try XCTUnwrap(FilmStock.named(id), id)
            film.emulsionDiffusionMM = [0, 0, 0]
            film.emulsionDiffusionSecondaryMM = [0, 0, 0]
            film.adjacencyStrength = 0
            for couplers: Float in [0, 1] {
                var options = FotufilmEngine.Options()
                options.paper = .screen; options.grainScale = 0; options.halationScale = 0
                options.flareScale = 0; options.couplerScale = couplers; options.localTone = false
                let output = try FotufilmEngine(stock: film, options: options)
                    .processChecked(linearRGB: scene)
                let yellow = hue(SIMD3((0..<3).map { output.planes[$0][8 * 32 + 8] }))
                let orange = hue(SIMD3((0..<3).map { output.planes[$0][8 * 32 + 24] }))
                XCTAssertGreaterThan(yellow, 49, "\(id), couplers \(couplers)")
                XCTAssertLessThan(yellow, 72, "\(id), couplers \(couplers)")
                XCTAssertGreaterThan(yellow - orange, 9, id)
            }
        }
    }

    func testUnmaskedAndMotionStocksRecoverYellowHueOnReferenceExposure() throws {
        try XCTSkipUnless(FotufilmEngine.isHalideBackendAvailable, "Halide engine required")
        func hue(_ rgb: SIMD3<Float>) -> Float {
            let high = max(rgb.x, rgb.y, rgb.z), low = min(rgb.x, rgb.y, rgb.z)
            let chroma = high - low
            guard chroma > 1e-6 else { return 0 }
            let sector: Float = high == rgb.x ? (rgb.y - rgb.z) / chroma
                : high == rgb.y ? 2 + (rgb.z - rgb.x) / chroma
                : 4 + (rgb.x - rgb.y) / chroma
            let degrees = sector * 60
            return degrees >= 0 ? degrees : degrees + 360
        }
        let yellow = SIMD3<Float>(218.0 / 255, 178.0 / 255, 0)
        let expectedHue = hue(yellow)
        let linearP3 = SIMD3(ColorScience.srgbToLinear(yellow.x),
                             ColorScience.srgbToLinear(yellow.y),
                             ColorScience.srgbToLinear(yellow.z))
        let patch = ColorScience.linearDisplayP3ToRec2020(linearP3)
        var image = ImageBuffer(width: 8, height: 8)
        for index in 0..<image.pixelCount {
            image.planes[0][index] = patch.x
            image.planes[1][index] = patch.y
            image.planes[2][index] = patch.z
        }
        for id in ["aerocolor2460", "cinestill400d", "cinestill800t"] {
            let stock = try XCTUnwrap(FilmStock.named(id), id)
            let knee = FilmSDRDelivery.shoulderKnee(
                carriesHeadroom: PrintPaper.screen.supportsHDRDelivery(for: stock))
            for couplers: Float in [0, 2] {
                var options = FotufilmEngine.Options()
                options.paper = .screen
                options.digitalReference = .referenceExposure
                options.couplerScale = couplers
                options.grainScale = 0
                options.halationScale = 0
                options.sceneIlluminantKelvin = stock.referenceIlluminantKelvin
                let out = try FotufilmEngine(stock: stock, options: options).processChecked(linearRGB: image)
                let encoded = SIMD3(
                    ColorScience.linearToSrgb(ColorScience.displayShoulder(out.planes[0][0], knee: knee)),
                    ColorScience.linearToSrgb(ColorScience.displayShoulder(out.planes[1][0], knee: knee)),
                    ColorScience.linearToSrgb(ColorScience.displayShoulder(out.planes[2][0], knee: knee)))
                if couplers == 0 {
                    // CineStill 400D is the furthest of the three, at 3.6 degrees.
                    XCTAssertEqual(hue(encoded), expectedHue, accuracy: 4, id)
                } else {
                    // CineStill 400D is the closest of the three: red leads green by 3.6 codes.
                    XCTAssertGreaterThanOrEqual(encoded.x * 255, encoded.y * 255 + 3, id)
                }
            }
        }
    }

    func testEveryStyleHoldsMidGreyAndReachesDisplayBlack() throws {
        // One 8-bit sRGB code is 3.0e-4 of display white. The darkest receiver exposure any
        // negative can deliver is its own base, and the green record must land within two codes
        // of zero there on every style, while mid-grey stays on the 18% anchor.
        let oneCode: Float = 1 / (255 * 12.92)
        for style in Self.styles {
            for id in ["portra400", "gold200", "superia200", "vision500t", "eterna500"] {
                let film = try XCTUnwrap(FilmStock.named(id), id)
                let base = positive(film, exposure: SIMD3(repeating: -8), style: style)
                XCTAssertLessThan(base.y, 2 * oneCode, "\(id) \(style)")
                XCTAssertGreaterThanOrEqual(min(base.x, base.y, base.z), 0, "\(id) \(style)")
                let grey = positive(film, exposure: .zero, style: style)
                XCTAssertLessThan(distance(grey, SIMD3(repeating: 0.18)), 0.006,
                                  "\(id) \(style): the anchor must stay on mid-grey")
            }
        }
    }

    func testAutoLevelsPlacesTheMeteredHighlightAtWhite() throws {
        let film = try XCTUnwrap(FilmStock.named("gold200"))
        let weights = ColorScience.displayP3LuminanceWeights
        func luminance(_ rgb: SIMD3<Float>) -> Float {
            weights.0 * rgb.x + weights.1 * rgb.y + weights.2 * rgb.z
        }
        // Without a meter the frame shares the graded print's mid-grey, the toe joining it there.
        // Above it Auto Levels has no roll-off, so it prints lighter; under it the shadows fall
        // along the log toe, lighter than the graded print's, to the same black.
        XCTAssertLessThan(distance(positive(film, exposure: .zero, style: .autoLevels),
                                   positive(film, exposure: .zero, style: .gradedPrint)), 0.006)
        let light = SIMD3<Float>(repeating: 2 * log10(2))
        XCTAssertGreaterThan(positive(film, exposure: light, style: .autoLevels).y,
                             positive(film, exposure: light, style: .gradedPrint).y)
        let shade = SIMD3<Float>(repeating: -2 * log10(2))
        XCTAssertGreaterThan(positive(film, exposure: shade, style: .autoLevels).y,
                             positive(film, exposure: shade, style: .gradedPrint).y)
        // A frame whose brightest content sits eight stops up lands that content near white and
        // moves its mid-grey down; one whose brightest content is two stops up brightens it.
        let bright = SIMD3<Float>(repeating: 8 * log10(2))
        let high = luminance(positive(film, exposure: bright, style: .autoLevels,
                                      sceneHighlightStops: 8))
        XCTAssertGreaterThan(high, 0.85)
        XCTAssertLessThan(luminance(positive(film, exposure: .zero, style: .autoLevels,
                                             sceneHighlightStops: 8)), 0.12)
        XCTAssertGreaterThan(luminance(positive(film, exposure: .zero, style: .autoLevels,
                                                sceneHighlightStops: 2)), 0.25)
        // A re-time, not a stretch: the same scene exposed k stops over or under, metered k stops
        // over or under, prints its mid-grey where the normal frame does — exactly while the
        // negative stays on its straight line, which is within a stop either side for Gold 200.
        let normal = positive(film, exposure: .zero, style: .autoLevels, sceneHighlightStops: 2.5)
        for k: Float in [-1, 1] {
            let retimed = positive(film, exposure: SIMD3(repeating: k * log10(2)),
                                   style: .autoLevels, sceneHighlightStops: 2.5 + k)
            XCTAssertLessThan(distance(retimed, normal), 0.02, "\(k) stops")
        }
        // A frame placed as Auto Levels places every negative, white three stops over the film's
        // grey, keeps its base black, and its toe near neutral down to it: each record's deep toe
        // is balanced onto green's, while the mid-shadows keep the stock's own layer balance.
        XCTAssertLessThan(positive(film, exposure: SIMD3(repeating: -8), style: .autoLevels,
                                   sceneHighlightStops: 3).y, 1.5 / (255 * 12.92))
        for id in ["portra400", "gold200"] {
            let stock = try XCTUnwrap(FilmStock.named(id))
            for stops: Float in [-1.5, -2.5] {
                let toe = positive(stock, exposure: SIMD3(repeating: stops * log10(2)),
                                   style: .autoLevels, sceneHighlightStops: 3)
                XCTAssertLessThan(toe.max() / toe.min(), 1.3, "\(id) \(stops)")
            }
        }
    }

    func testAutoLevelsTimesAFrameItself() throws {
        let film = try XCTUnwrap(FilmStock.named("gold200"))

        // White sits at the frame's own highlight, held two and a half to three and a half stops
        // over its median: a lamp clips, and a flat frame is not stretched until it is white. A frame
        // exposed for its lights is lifted two and a half stops at most. The film is given what
        // puts the print's grey on its own: more for a dark frame, less for a bright one.
        func highlight(_ bright: Float, median: Float = 0, ev: Float = 0) -> Float {
            DigitalReferenceReceiver.retimeHighlight(
                AutoAdjustment.SceneStops(median: median, bright: median + bright, dark: median - 4),
                exposureEV: ev)
        }
        XCTAssertEqual(highlight(6), 3.5)
        XCTAssertEqual(highlight(2.8), 2.8)
        XCTAssertEqual(highlight(1), 2.5)
        XCTAssertEqual(highlight(6, median: -6.7), 0.5, "a candle-lit frame stays dark")
        XCTAssertEqual(highlight(6, median: -6.7, ev: 1), 1.5)
        XCTAssertEqual(DigitalReferenceReceiver.filmBoost(for: film, white: highlight(6, median: -2)), 1.5)
        XCTAssertEqual(DigitalReferenceReceiver.filmBoost(for: film, white: highlight(6, median: -6.7)), 2.5)
        XCTAssertEqual(DigitalReferenceReceiver.filmBoost(for: film, white: highlight(6, median: 1)), -1.5)

        // Each end that reaches past the print is pulled in by the stops it reaches, by the same
        // rule at both ends, the shadows by three quarters of them; a frame that fits is left
        // alone, and so is a slide.
        func compression(dark: Float, bright: Float) -> (hold: Float, lift: Float) {
            let scene = AutoAdjustment.SceneStops(median: 0, bright: bright, dark: dark)
            return DigitalReferenceReceiver.toneCompression(
                for: film, scene, white: DigitalReferenceReceiver.retimeHighlight(scene))
        }
        XCTAssertTrue(compression(dark: -2.3, bright: 3) == (0, 0))
        let wide = compression(dark: -5.7, bright: 5)
        XCTAssertGreaterThan(wide.hold, 0.5)
        XCTAssertGreaterThan(wide.lift, 0.5)
        // Pulled in by its own overflow, the end lands on the print: 3 * amount * smoothstep.
        func landed(_ amount: Float, reach: Float) -> Float {
            let t = min(reach / 6, 1)
            return reach - 3 * amount * t * t * (3 - 2 * t)
        }
        XCTAssertEqual(landed(wide.hold, reach: 5 - 0.5), DigitalReferenceReceiver.printWhiteOverGrey,
                       accuracy: 1e-4)
        let room = DigitalReferenceReceiver.printRange - DigitalReferenceReceiver.printWhiteOverGrey
        XCTAssertEqual(landed(wide.lift / DigitalReferenceReceiver.shadowLiftShare,
                              reach: 5.7 + 0.5), room, accuracy: 1e-3)
        XCTAssertEqual(compression(dark: -2.5, bright: 5).lift, 0)
        XCTAssertEqual(compression(dark: -9, bright: 3).hold, 0)
        XCTAssertEqual(compression(dark: -12, bright: 12).hold, 1, "a sun clips past the reach")
        XCTAssertTrue(DigitalReferenceReceiver.toneCompression(
            for: try XCTUnwrap(FilmStock.named("provia100f")),
            AutoAdjustment.SceneStops(median: 0, bright: 6, dark: -9), white: 3) == (0, 0))

        // Colour: nothing on a neutral frame; a warm frame's red is printed denser and its blue
        // lighter, half the way, green untouched. A slide and black-and-white keep their own.
        let warm = SIMD3<Float>(0.8, 0, -0.9)
        XCTAssertEqual(DigitalReferenceReceiver.autoColourShift(
            for: film, channelMedians: .zero), .zero)
        let shift = DigitalReferenceReceiver.autoColourShift(for: film, channelMedians: warm)
        XCTAssertGreaterThan(shift.x, 0)
        XCTAssertLessThan(shift.z, 0)
        XCTAssertEqual(shift.y, 0)
        let readRed = { DigitalReferenceStyle.autoLevelsColourRead(for: film, channel: 0, stops: $0)! }
        let readBlue = { DigitalReferenceStyle.autoLevelsColourRead(for: film, channel: 2, stops: $0)! }
        XCTAssertEqual(shift.x, 0.5 * (readRed(0) - readRed(0.8)), accuracy: 1e-6)
        XCTAssertEqual(shift.z, 0.5 * (readBlue(0) - readBlue(-0.9)), accuracy: 1e-6)
        // Each record uses its own curve rather than green's: on Portra 400 (steeper blue than
        // green, especially in the underexposed toe), a cool cast balances blue more strongly than
        // green's curve alone would predict.
        let portra = try XCTUnwrap(FilmStock.named("portra400"))
        let coolUnder = SIMD3<Float>(-2.5, -2.0, -1.5)
        let portraShift = DigitalReferenceReceiver.autoColourShift(for: portra, channelMedians: coolUnder)
        let portraGreen = { DigitalReferenceStyle.autoLevelsColourRead(for: portra, stops: $0)! }
        let greenOnlyBlue = 0.5 * (portraGreen(-2.0) - portraGreen(-1.5))
        XCTAssertGreaterThan(portraShift.z, greenOnlyBlue * 1.15)
        for id in ["provia100f", "hp5plus400"] {
            let stock = try XCTUnwrap(FilmStock.named(id))
            XCTAssertEqual(DigitalReferenceReceiver.autoColourShift(
                for: stock, channelMedians: warm), .zero, id)
        }
    }

    func testStylesDifferOnlyWhereTheyShould() throws {
        let film = try XCTUnwrap(FilmStock.named("gold200"))
        // The graded print rolls highlights into paper white where the reference exposure lets
        // them run on toward display white; both share the film-base black.
        let high = SIMD3<Float>(repeating: 3 * log10(2))
        XCTAssertLessThan(positive(film, exposure: high, style: .gradedPrint).y,
                          positive(film, exposure: high, style: .referenceExposure).y)
        let mid = SIMD3<Float>(repeating: -1 * log10(2))
        XCTAssertEqual(positive(film, exposure: mid, style: .gradedPrint).y,
                       positive(film, exposure: mid, style: .referenceExposure).y, accuracy: 0.02)
    }

    func testMonochromeTakesEveryStyle() throws {
        // A monochrome negative is read on its own neutral curve, and the styles place that read
        // exactly as they place the colour receiver's: mid-grey on the anchor, the film base at
        // display black, the graded shoulder over the reference curve's highlights, and the
        // metered highlight near white.
        let oneCode: Float = 1 / (255 * 12.92)
        for id in ["acros100", "hp5plus400", "trix400"] {
            let film = try XCTUnwrap(FilmStock.named(id), id)
            for style in Self.styles {
                let base = positive(film, exposure: SIMD3(repeating: -8), style: style)
                XCTAssertLessThan(base.y, 1.5 * oneCode, "\(id) \(style)")
                let grey = positive(film, exposure: .zero, style: style)
                XCTAssertEqual(grey.y, 0.18, accuracy: 0.01, "\(id) \(style)")
                XCTAssertEqual(grey.x, grey.y, accuracy: 1e-4, "\(id) \(style): neutral")
            }
            // The graded shoulder rolls into paper white; the reference curve runs on to it.
            let high = SIMD3<Float>(repeating: 6 * log10(2))
            XCTAssertLessThan(positive(film, exposure: high, style: .gradedPrint).y, 1, id)
            XCTAssertLessThan(positive(film, exposure: high, style: .gradedPrint).y,
                              positive(film, exposure: high, style: .referenceExposure).y + 0.05, id)
            XCTAssertGreaterThan(positive(film, exposure: SIMD3(repeating: 8 * log10(2)),
                                          style: .autoLevels, sceneHighlightStops: 8).y, 0.85, id)
            XCTAssertLessThan(positive(film, exposure: .zero, style: .autoLevels,
                                       sceneHighlightStops: 8).y, 0.12, id)
        }
    }

    func testPositiveStylesNormaliseTheSlideToSDR() throws {
        // A slide's reference exposure is the direct view: 18% at mid-grey, its clear base above
        // display white. Graded Print brings that base to white and nothing brighter survives;
        // Auto Levels brings the frame's brightest content there instead, never darker than the
        // base-white print, and the slide's own maximum density stays black throughout.
        let weights = ColorScience.displayP3LuminanceWeights
        func luminance(_ rgb: SIMD3<Float>) -> Float {
            weights.0 * rgb.x + weights.1 * rgb.y + weights.2 * rgb.z
        }
        for id in ["velvia50", "provia100f", "ektachromee100"] {
            let film = try XCTUnwrap(FilmStock.named(id), id)
            let base = SIMD3<Float>(repeating: 12 * log10(2))
            let reference = direct(film, exposure: base)
            XCTAssertGreaterThan(max(reference.x, reference.y, reference.z), 1, id)
            XCTAssertEqual(luminance(direct(film, exposure: .zero)), 0.18, accuracy: 0.01, id)
            let gradedBase = positive(film, exposure: base, style: .gradedPrint)
            XCTAssertEqual(max(gradedBase.x, gradedBase.y, gradedBase.z), 1, accuracy: 0.05, id)
            XCTAssertLessThan(luminance(positive(film, exposure: .zero, style: .gradedPrint)),
                              0.18, id)
            // Without a meter the frame renders as the graded print.
            XCTAssertLessThan(distance(positive(film, exposure: .zero, style: .autoLevels),
                                       positive(film, exposure: .zero, style: .gradedPrint)), 1e-5)
            // A dull frame whose brightest content is two stops up is lifted so that content is
            // white; one that reaches the base is the graded print again.
            let two = SIMD3<Float>(repeating: 2 * log10(2))
            XCTAssertGreaterThan(luminance(positive(film, exposure: two, style: .autoLevels,
                                                    sceneHighlightStops: 2)), 0.9, id)
            XCTAssertGreaterThan(luminance(positive(film, exposure: .zero, style: .autoLevels,
                                                    sceneHighlightStops: 2)), 0.18, id)
            XCTAssertLessThan(distance(positive(film, exposure: .zero, style: .autoLevels,
                                                sceneHighlightStops: 12),
                                       positive(film, exposure: .zero, style: .gradedPrint)), 0.03)
            // The slide's maximum density stays black in the base-white print, and a two-stop
            // scanner lift raises it by no more than that lift.
            let black = SIMD3<Float>(repeating: -6)
            XCTAssertLessThan(luminance(positive(film, exposure: black, style: .gradedPrint)),
                              2 / (255 * 12.92), id)
            XCTAssertLessThan(luminance(positive(film, exposure: black, style: .autoLevels,
                                                 sceneHighlightStops: 2)),
                              8 / (255 * 12.92), id)
        }
    }

    func testPaperGradeChangesContrastOnBothSidesOfMidGrey() throws {
        // A softer grade rolls highlights off earlier and holds shadows open, a harder one the
        // reverse, while mid-grey and the film-base black hold at every grade. Reference
        // Exposure and positives ignore it.
        let weights = ColorScience.displayP3LuminanceWeights
        func luminance(_ rgb: SIMD3<Float>) -> Float {
            weights.0 * rgb.x + weights.1 * rgb.y + weights.2 * rgb.z
        }
        let high = SIMD3<Float>(repeating: 2 * log10(2))
        let low = SIMD3<Float>(repeating: -2 * log10(2))
        for id in ["gold200", "acros100"] {
            let film = try XCTUnwrap(FilmStock.named(id), id)
            for style in [DigitalReferenceStyle.gradedPrint, .autoLevels] {
                var previous: Float = 0
                var previousShadow: Float = 1
                for grade: Float in [0, 1, 2, 3, 5] {
                    let shadow = luminance(positive(film, exposure: low, style: style, grade: grade))
                    XCTAssertLessThan(shadow, previousShadow - 0.002, "\(id) \(style) grade \(grade)")
                    previousShadow = shadow
                    let grey = positive(film, exposure: .zero, style: style, grade: grade)
                    XCTAssertEqual(grey.y, 0.18, accuracy: 0.006, "\(id) \(style) grade \(grade)")
                    XCTAssertLessThan(positive(film, exposure: SIMD3(repeating: -8), style: style,
                                               grade: grade).y, 1.5 / (255 * 12.92),
                                      "\(id) \(style) grade \(grade)")
                    let bright = luminance(positive(film, exposure: high, style: style, grade: grade))
                    XCTAssertGreaterThan(bright, previous, "\(id) \(style) grade \(grade)")
                    previous = bright
                }
            }
            XCTAssertEqual(positive(film, exposure: high, style: .referenceExposure, grade: 5).y,
                           positive(film, exposure: high, style: .referenceExposure).y, accuracy: 1e-6)
        }
        let slide = try XCTUnwrap(FilmStock.named("velvia50"))
        XCTAssertEqual(positive(slide, exposure: .zero, style: .gradedPrint, grade: 5).y,
                       positive(slide, exposure: .zero, style: .gradedPrint).y, accuracy: 1e-6)
    }

    func testScreenExposureMovesMidGreyByTheStatedStops() throws {
        // A stop of screen exposure is a stop at mid-grey on every path: a negative's read moves
        // by a stop over its curve's gain, a levelled positive's density by a stop, and a
        // positive's direct view carries the doubling in its own table.
        let weights = ColorScience.displayP3LuminanceWeights
        func luminance(_ rgb: SIMD3<Float>) -> Float {
            weights.0 * rgb.x + weights.1 * rgb.y + weights.2 * rgb.z
        }
        for id in ["gold200", "acros100", "velvia50"] {
            let film = try XCTUnwrap(FilmStock.named(id), id)
            for style in Self.styles {
                for stops: Float in [-1, 1] {
                    let moved = luminance(positive(film, exposure: .zero, style: style,
                                                   screenExposure: stops))
                    let rest = luminance(positive(film, exposure: .zero, style: style))
                    XCTAssertEqual(log2(moved / rest), stops, accuracy: 0.2,
                                   "\(id) \(style) \(stops) stops")
                }
            }
        }
        // The direct view's table changes identity only away from rest.
        let slide = try XCTUnwrap(FilmStock.named("velvia50"))
        let rest = SpectralRuntime.cacheIdentifier(for: slide, paper: .screen,
                                                   digitalReference: .referenceExposure)
        XCTAssertEqual(rest, SpectralRuntime.cacheIdentifier(
            for: slide, paper: .screen, digitalReference: .referenceExposure, screenExposureEV: 0))
        XCTAssertNotEqual(rest, SpectralRuntime.cacheIdentifier(
            for: slide, paper: .screen, digitalReference: .referenceExposure, screenExposureEV: 1))
        // A negative's tables do not carry the exposure at all: it rides the paper slots.
        let negative = try XCTUnwrap(FilmStock.named("gold200"))
        XCTAssertEqual(
            SpectralRuntime.cacheIdentifier(for: negative, paper: .screen, screenExposureEV: 1),
            SpectralRuntime.cacheIdentifier(for: negative, paper: .screen))
    }

    func testScreenExposureStaysMonotonicAndDoesNotCollapsePastTwoStops() throws {
        let weights = ColorScience.displayP3LuminanceWeights
        func luminance(_ rgb: SIMD3<Float>) -> Float {
            weights.0 * rgb.x + weights.1 * rgb.y + weights.2 * rgb.z
        }
        let steps: [Float] = [-3, -2, -1, 0, 1, 2, 2.5, 3]
        for id in ["portra400", "gold200", "acros100"] {
            let film = try XCTUnwrap(FilmStock.named(id), id)
            for style in Self.styles {
                let grades: [Float] = style.usesGradedCurve ? [0, 2, 5] : [2]
                for grade in grades {
                    var previous: Float = -1
                    for stops in steps {
                        let shift = DigitalReferenceReceiver.exposureShift(
                            stops: stops, stock: film, style: style, grade: grade)
                        XCTAssertTrue(shift.isFinite, "\(id) \(style) g\(grade) \(stops)")
                        XCTAssertGreaterThan(shift, -1.5, "\(id) \(style) g\(grade) \(stops): must not collapse")
                        let y = luminance(positive(film, exposure: .zero, style: style,
                                                   grade: grade, screenExposure: stops))
                        XCTAssertGreaterThan(y, previous, "\(id) \(style) g\(grade) \(stops)")
                        previous = y
                    }
                    // Pure film-base black must stay well below paper white even at +3 stops lift.
                    let liftedBase = luminance(positive(film, exposure: SIMD3(repeating: -8),
                                                        style: style, grade: grade,
                                                        screenExposure: 3))
                    XCTAssertLessThan(liftedBase, 0.25, "\(id) \(style) g\(grade): base collapsed to white")
                }
            }
            // Re-timing a -2 EV underexposed negative on Reference Exposure must not leave its
            // midtones crushed by a pre-exposure shadow stretch: a +2.5 display-stop lift puts
            // -2 EV right back near 18% mid-grey (since negative gamma * print gamma ~ 1.25) and
            // holds the -3 EV shadow close to a normal frame's -1 EV shadow.
            let normalShadow = luminance(positive(
                film, exposure: SIMD3(repeating: -1 * log10(2)),
                style: .referenceExposure))
            let underRetimed = luminance(positive(
                film, exposure: SIMD3(repeating: -2 * log10(2)),
                style: .referenceExposure, screenExposure: 2.5))
            let shadowRetimed = luminance(positive(
                film, exposure: SIMD3(repeating: -3 * log10(2)),
                style: .referenceExposure, screenExposure: 2.5))
            XCTAssertEqual(underRetimed, 0.18, accuracy: 0.04, "\(id) -2 EV retimed +2.5")
            XCTAssertEqual(shadowRetimed, normalShadow, accuracy: 0.03,
                           "\(id) -3 EV shadow retimed +2.5 must track normal -1 EV shadow")
        }
    }

    func testShadowStretchIsSmoothAcrossMidGrey() throws {
        let film = try XCTUnwrap(FilmStock.named("portra400"))
        for style in [DigitalReferenceStyle.gradedPrint, .referenceExposure] {
            let curve = DigitalReferenceReceiver.curve(for: style, stock: film)
            let xMid = curve.logExposure(density: curve.dMin + DigitalReferenceReceiver.anchorDensity)
            func logY(_ rel: Float) -> Float {
                let d = curve.density(logExposure: xMid + rel) - curve.dMin
                let y = DigitalReferenceReceiver.rgb(
                    density: SIMD3(repeating: d), style: style, stock: film, grade: 2).y
                return log10(max(y, 1e-12))
            }
            let eps: Float = 0.01
            let highlightSlope = -(logY(-0.05 + eps) - logY(-0.05 - eps)) / (2 * eps)
            let shadowSlope = -(logY(0.05 + eps) - logY(0.05 - eps)) / (2 * eps)
            XCTAssertLessThan(shadowSlope / highlightSlope, 1.35,
                              "\(style): shadow slope jumped abruptly across mid-grey (\(highlightSlope) -> \(shadowSlope))")
        }
    }

    /// Graded Print draws its highlights in under white: mid-grey and darker stay where the graded
    /// curve puts them, brighter greys print darker but never reverse, and a bright blue keeps the
    /// spacing of its records, so it darkens in its own colour.
    func testGradedPrintRollsHighlightsOffUnderWhite() throws {
        let film = try XCTUnwrap(FilmStock.named("portra400"))
        let anchor = DigitalReferenceReceiver.anchorDensity
        func output(_ read: SIMD3<Float>, rollsOff: Bool = true) -> SIMD3<Float> {
            DigitalReferenceReceiver.rgb(density: read + anchor, style: .gradedPrint, stock: film,
                                         rollsOff: rollsOff)
        }
        for read: Float in [0, 0.05, 0.2, 0.5, 0.73] {
            XCTAssertEqual(output(SIMD3(repeating: read)).y,
                           output(SIMD3(repeating: read), rollsOff: false).y, accuracy: 1e-6)
        }
        var previous = output(.zero).y
        for step in 1...80 {
            let read = SIMD3<Float>(repeating: -0.01 * Float(step))
            let y = output(read).y
            XCTAssertGreaterThan(y, previous, "read \(read.x)")
            XCTAssertLessThan(y, output(read, rollsOff: false).y, "read \(read.x)")
            previous = y
        }
        let sky = SIMD3<Float>(-0.40, -0.52, -0.66)
        let rolled = DigitalReferenceReceiver.gradedRollOff(sky)
        XCTAssertEqual(rolled.y - rolled.x, sky.y - sky.x, accuracy: 1e-6)
        XCTAssertEqual(rolled.z - rolled.y, sky.z - sky.y, accuracy: 1e-6)
        let shown = output(sky), plain = output(sky, rollsOff: false)
        XCTAssertLessThan(shown.y, plain.y)
        XCTAssertGreaterThan(shown.z / shown.x, plain.z / plain.x)
    }

    func testPipelineWalkStraightLinePreservesDualPopulationAndSampledCurves() throws {
        // Single-population analytic curves keep their exact straight-line parameters.
        let single = CharacteristicCurve(dMin: 0.2, gamma: 0.6, toe: -1.2, toeWidth: 0.2,
                                         shoulder: 2.4, shoulderWidth: 0.3)
        let straightSingle = PipelineWalk.straightLine(single)
        XCTAssertEqual(straightSingle.dMin, single.dMin)
        XCTAssertEqual(straightSingle.gamma, single.gamma)
        XCTAssertEqual(straightSingle.toe, single.toe)
        XCTAssertEqual(straightSingle.shoulder, single.shoulder)

        // Dual-population / sampled stocks (like Portra 400's green record) must preserve their
        // working range, mid-grey anchor, and effective gamma rather than dropping secondary/sampled.
        let portra = try XCTUnwrap(FilmStock.named("portra400"))
        for (layer, curve) in portra.curves.enumerated() {
            let straight = PipelineWalk.straightLine(curve)
            XCTAssertEqual(straight.dMin, curve.dMin, accuracy: 1e-5, "layer \(layer)")
            XCTAssertEqual(straight.dMax, curve.dMax, accuracy: 1e-3, "layer \(layer)")
            XCTAssertEqual(straight.density(logExposure: 0), curve.density(logExposure: 0),
                           accuracy: 1e-3, "layer \(layer) mid-grey anchor")
            XCTAssertGreaterThan(straight.gamma, 0.4, "layer \(layer) effective gamma")
        }
    }

    /// The direct view a positive's reference exposure is.
    private func direct(_ stock: FilmStock, exposure: SIMD3<Float>) -> SIMD3<Float> {
        let tables = SpectralRuntime.tables(for: stock, paper: .screen,
                                            digitalReference: .referenceExposure)
        XCTAssertNil(tables.paperOutput)
        let activation = SIMD3<Float>((0..<3).map { c in
            let curve = stock.curves[c]
            let density = stock.developedDensity(layer: c, logExposure: exposure[c])
            return (density - curve.dMin) / (curve.dMax - curve.dMin)
        })
        return tables.filmOutput.sample(activation)
    }

    func testScreenNeutralRampIsFiniteMonotonicAndMatchesToneAnalysis() {
        let stops = stride(from: Float(-6), through: 4, by: 0.125).map { $0 }
        let weights = ColorScience.displayP3LuminanceWeights
        for (film, style) in [(stock, DigitalReferenceStyle.referenceExposure),
                              (stock, .gradedPrint), (stock, .autoLevels),
                              (TestStocks.monochrome, .referenceExposure),
                              (TestStocks.monochrome, .gradedPrint),
                              (TestStocks.reversal, .referenceExposure),
                              (TestStocks.reversal, .gradedPrint),
                              (TestStocks.reversal, .autoLevels)] {
            let analytic = SpectralRuntime.neutralToneScale(stops: stops, stock: film,
                                                           paper: .screen, printCorrection: 0,
                                                           digitalReference: style)
            var previous: Float = -1
            for (index, stop) in stops.enumerated() {
                let rgb = positive(film, exposure: SIMD3(repeating: stop * log10(Float(2))),
                                   style: style)
                XCTAssertTrue((0..<3).allSatisfy { rgb[$0].isFinite && rgb[$0] >= 0 })
                let y = weights.0 * rgb.x + weights.1 * rgb.y + weights.2 * rgb.z
                XCTAssertGreaterThanOrEqual(y + 2e-4, previous)
                // A positive's reference exposure runs above display white, where the direct
                // view's table interpolates its spectral integral to within a percent.
                XCTAssertEqual(y, analytic[index], accuracy: 0.006 + 0.01 * max(y - 0.5, 0),
                               "\(style): auto exposure must use the same tone scale as the receiver")
                previous = y
            }
        }
    }

    func testMeterOnlyChangesAutoLevelsAndPreservesTables() throws {
        let film = try XCTUnwrap(FilmStock.named("gold200"))
        for style in Self.styles {
            var options = FotufilmEngine.Options()
            options.paper = .screen; options.digitalReference = style
            options.localTone = false
            var invocation = try FilmEngineInvocation(validating: film, options: options,
                                                       width: 16, height: 16)
            let original = invocation.configuration
            let cache = invocation.spectralCacheID
            let pixels = [Float](repeating: 8, count: 16 * 16 * 4)
            var measurement = invocation.toneBaseMeasurement()
            pixels.withUnsafeBufferPointer { measurement.add(linearRGBA: $0.baseAddress!, rows: 0..<16) }
            invocation.setToneBase(measurement)
            let metered = invocation.configuration
            invocation.setToneBase(measurement)
            XCTAssertEqual(invocation.configuration, metered, "Repeated measurements must not accumulate")
            XCTAssertEqual(invocation.spectralCacheID, cache, "Metering must not rebuild spectral tables")
            let midpoint = FilmEngineInvocation.paperMidpointRedOffset
            if style == .autoLevels {
                XCTAssertNotEqual(original[midpoint], metered[midpoint])
            } else {
                XCTAssertEqual(original[midpoint], metered[midpoint])
            }
        }
    }

    #if canImport(Metal)
    func testScreenColorAndGrayRampMatchesCPUOnMetal() throws {
        try XCTSkipUnless(FotufilmEngine.isHalideBackendAvailable, "Halide engine required")
        let gpu = try XCTUnwrap(HalideMetalFilmRenderer.shared)
        let width = 32, height = 24
        var scene = ImageBuffer(width: width, height: height)
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let level = 0.18 * pow(Float(2), Float(x) / Float(width - 1) * 9 - 6)
            let color: [Float] = y < 4 ? [1, 1, 1] : y < 8 ? [1, 0.2, 0.1]
                : y < 12 ? [0.2, 1, 0.1] : y < 16 ? [0.15, 0.25, 1]
                : y < 20 ? [1, 0.87, 0.02] : [1, 0.32, 0.02]
            let i = y * width + x
            for c in 0..<3 { scene.planes[c][i] = level * color[c]; rgba[4 * i + c] = level * color[c] }
        }}
        var options = FotufilmEngine.Options()
        options.paper = .screen; options.grainScale = 0; options.halationScale = 0
        options.screenCMY = SIMD3(0.25, -0.15, 0.1)
        options.localTone = false
        for style in Self.styles {
            options.digitalReference = style
            for id in ["portra400", "gold200", "superia400", "vision500t", "acros100", "velvia50"] {
            let film = try XCTUnwrap(FilmStock.named(id), id)
            let cpu = try FotufilmEngine(stock: film, options: options).processChecked(linearRGB: scene)
            let metal = try XCTUnwrap(gpu.processLinearFloat(rgba, width: width, height: height,
                                                            stock: film, options: options))
            for i in 0..<(width * height) { for c in 0..<3 {
                XCTAssertTrue(cpu.planes[c][i].isFinite && metal[4 * i + c].isFinite)
                XCTAssertEqual(cpu.planes[c][i], metal[4 * i + c], accuracy: 2e-4, id)
            }}
            }
        }
    }
    #endif
}

private extension SIMD3 where Scalar == Float {
    var maxMagnitude: Float { Swift.max(abs(x), Swift.max(abs(y), abs(z))) }
}
