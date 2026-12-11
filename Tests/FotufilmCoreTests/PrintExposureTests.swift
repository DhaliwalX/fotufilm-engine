import XCTest
@testable import FotufilmCore

/// The print's own exposure: one control carried onto whatever times the print, and the picture
/// area a scanned negative's print is metered inside.
final class PrintExposureTests: XCTestCase {
    private var negative: FilmStock { FilmStock.named("portra400") ?? TestStocks.negative }
    private var reversal: FilmStock { FilmStock.named("provia100f") ?? TestStocks.reversal }

    /// A uniform patch developed through the CPU engine, as Display P3 luminance.
    private func printed(_ value: Float = 0.18, stock: FilmStock,
                         options: FotufilmEngine.Options) throws -> Float {
        let side = 16
        var quiet = options
        quiet.grainScale = 0
        quiet.halationScale = 0
        quiet.flareScale = 0
        quiet.localTone = false
        let plane = [Float](repeating: value, count: side * side)
        let scene = ImageBuffer(width: side, height: side, planes: [plane, plane, plane])
        let out = try FotufilmEngine(stock: stock, options: quiet).processChecked(linearRGB: scene)
        let mid = (side / 2) * side + side / 2
        let w = ColorScience.displayP3LuminanceWeights
        return w.0 * out.planes[0][mid] + w.1 * out.planes[1][mid] + w.2 * out.planes[2][mid]
    }

    private func options(_ paper: PrintPaper, print stops: Float = 0) -> FotufilmEngine.Options {
        var options = FotufilmEngine.Options()
        options.paper = paper
        options.digitalReference = .gradedPrint
        options.printExposureEV = stops
        return options
    }

    // MARK: - Carried onto each medium

    func testAScreenConversionTakesItOnItsOwnExposure() {
        for paper in [PrintPaper.screen, .labScan] {
            var edit = options(paper, print: 0.75)
            edit.screenExposureEV = 0.5
            let timed = edit.printTimed(for: negative)
            XCTAssertEqual(timed.screenExposureEV, 1.25, accuracy: 1e-6, "\(paper)")
            XCTAssertEqual(timed.printExposureEV, 0)
            XCTAssertEqual(timed.paperExposureEV, 0)
            XCTAssertNil(timed.printer)
            XCTAssertEqual(timed.printerLights, .balanced)
            // Carrying it twice changes nothing.
            XCTAssertEqual(timed.printTimed(for: negative).screenExposureEV, 1.25, accuracy: 1e-6)
        }
    }

    func testAnEnlargedPaperTakesItAsLightWithoutSwitchingOnThePrinter() {
        let lighter = options(.ektacolorEdge, print: 1).printTimed(for: negative)
        XCTAssertNil(lighter.printer, "the calibrated setup stays the calibrated setup")
        XCTAssertLessThan(lighter.paperExposureEV, -0.1, "less light prints a negative lighter")
        XCTAssertGreaterThan(lighter.paperExposureEV, -1,
                             "a stop of mid-grey is well under a stop of light on a paper")
        let darker = options(.ektacolorEdge, print: -1).printTimed(for: negative)
        XCTAssertGreaterThan(darker.paperExposureEV, 0.1)
        XCTAssertEqual(lighter.printExposureEV, 0)
        XCTAssertEqual(lighter.screenExposureEV, 0)

        // A positive paper prints lighter with more light.
        let slide = options(.ilfochromeCPS1K, print: 1).printTimed(for: reversal)
        XCTAssertGreaterThan(slide.paperExposureEV, 0.1)
    }

    func testASimulatedPrinterTakesTheSameLightOnItsOwnExposure() {
        var edit = options(.ektacolorEdge, print: 1)
        edit.printer = PrinterProfile(lampKelvin: 3300, exposureEV: 0.25, magenta: 0.52,
                                      yellow: 0.61)
        let timed = edit.printTimed(for: negative)
        let light = options(.ektacolorEdge, print: 1).printTimed(for: negative).paperExposureEV
        let printer = try? XCTUnwrap(timed.printer)
        XCTAssertEqual(printer?.exposureEV ?? .nan, 0.25 + light, accuracy: 1e-5)
        XCTAssertEqual(printer?.magenta ?? .nan, 0.52, accuracy: 1e-6)
        XCTAssertEqual(printer?.yellow ?? .nan, 0.61, accuracy: 1e-6)
        XCTAssertEqual(printer?.lampKelvin ?? .nan, 3300, accuracy: 1e-3)
        XCTAssertEqual(timed.paperExposureEV, 0, "the printer carries it, not the paper's own")
    }

    func testAReleasePrintTakesItOnAllThreeLightsAlike() {
        var edit = options(.vision2383, print: 1)
        edit.printerLights = PrinterLights(red: 22, green: 25, blue: 28)
        let lights = edit.printTimed(for: negative).printerLights
        XCTAssertLessThan(lights.green, 25, "less light prints a negative lighter")
        // Each record's own slope moves its light, so the balance holds to a point or so.
        XCTAssertEqual(lights.red - lights.green, -3, accuracy: 1.5)
        XCTAssertEqual(lights.blue - lights.green, 3, accuracy: 1.5)
    }

    func testAMediumNothingTimesDropsIt() {
        for paper in [PrintPaper.negative, .cineonLog] {
            let timed = options(paper, print: 2).printTimed(for: negative)
            XCTAssertEqual(timed.printExposureEV, 0, "\(paper)")
            XCTAssertEqual(timed.screenExposureEV, 0, "\(paper)")
            XCTAssertEqual(timed.paperExposureEV, 0, "\(paper)")
            XCTAssertFalse(PrintExposure.applies(stock: negative, paper: paper), "\(paper)")
        }
        XCTAssertTrue(PrintExposure.applies(stock: negative, paper: .ektacolorEdge))
        XCTAssertTrue(PrintExposure.applies(stock: negative, paper: .vision2383))
        XCTAssertTrue(PrintExposure.applies(stock: negative, paper: .screen))
        XCTAssertTrue(PrintExposure.applies(stock: reversal, paper: .screen))
    }

    func testWhereSomethingElseTimesThePrintItIsATrimInStops() {
        // Vogel's Stage 1 print tone solves the print's density and takes the edit's exposure
        // as a trim after it, in the stops Print Exposure is in.
        for paper in [PrintPaper.screen, .ektacolorEdge, .vision2383] {
            var edit = options(paper, print: 1.5)
            edit.printUserTrimEV = 0.25
            let trimmed = edit.printTrimmed(for: negative)
            XCTAssertEqual(trimmed.printUserTrimEV, 1.75, accuracy: 1e-6, "\(paper)")
            XCTAssertEqual(trimmed.printExposureEV, 0, "\(paper)")
            XCTAssertEqual(trimmed.screenExposureEV, 0, "\(paper)")
            XCTAssertEqual(trimmed.paperExposureEV, 0, "\(paper)")
            XCTAssertNil(trimmed.printer, "\(paper)")
            XCTAssertEqual(trimmed.printerLights, .balanced, "\(paper)")
        }
        // A medium nothing times takes none.
        XCTAssertEqual(options(.negative, print: 2).printTrimmed(for: negative).printUserTrimEV, 0)
    }

    func testPaperLightAndPictureStopsReadEachOtherBack() {
        for (stock, paper) in [(negative, PrintPaper.ektacolorEdge), (reversal, .ilfochromeCPS1K)] {
            for stops: Float in [-2.5, -1, -0.25, 0.4, 1, 3] {
                let light = PrintExposure.paperLightStops(pictureStops: stops, stock: stock,
                                                          paper: paper)
                XCTAssertEqual(PrintExposure.pictureStops(paperLightStops: light, stock: stock,
                                                          paper: paper),
                               stops, accuracy: 1e-3, "\(paper) at \(stops)")
            }
            XCTAssertEqual(PrintExposure.paperLightStops(pictureStops: 0, stock: stock,
                                                         paper: paper), 0)
        }
    }

    // MARK: - On the print

    func testAStopPrintsMidGreyAStopLighterOrDarkerOnEveryMedium() throws {
        for paper in [PrintPaper.screen, .ektacolorEdge, .vision2383] {
            let rest = try printed(stock: negative, options: options(paper))
            let lighter = try printed(stock: negative, options: options(paper, print: 0.5))
            let darker = try printed(stock: negative, options: options(paper, print: -0.5))
            XCTAssertEqual(log2(lighter / rest), 0.5, accuracy: 0.2, "\(paper) lighter")
            XCTAssertEqual(log2(darker / rest), -0.5, accuracy: 0.2, "\(paper) darker")
        }
    }

    func testThePaperKeepsItsCalibratedSetupAtRestAndUnderExposure() throws {
        // With no print exposure the render is the one it was: nothing is switched on.
        let rest = options(.ektacolorEdge)
        XCTAssertEqual(rest.printTimed(for: negative).paperExposureEV, 0)
        // The paper's own exposure is read only where no printer carries one.
        var both = options(.ektacolorEdge)
        both.paperExposureEV = -0.4
        both.printer = .simulatedTungsten
        XCTAssertEqual(both.resolvedPaperExposureEV(stock: negative, paper: .ektacolorEdge), 0)
        both.printer = nil
        XCTAssertEqual(both.resolvedPaperExposureEV(stock: negative, paper: .ektacolorEdge), -0.4)
        XCTAssertEqual(both.resolvedPaperExposureEV(stock: negative, paper: .screen), 0)
        // And the print it makes is the simulated printer's, to a few percent, for the same light.
        var printer = options(.ektacolorEdge)
        printer.printer = PrinterProfile(exposureEV: -0.4)
        let onPaper = try printed(stock: negative, options: both)
        let onPrinter = try printed(stock: negative, options: printer)
        XCTAssertEqual(log2(onPaper / onPrinter), 0, accuracy: 0.15)
    }

    // MARK: - Auto exposure sets it

    private func scene(shiftedBy stops: Float) -> AutoAdjustment.SceneStops {
        AutoAdjustment.SceneStops(median: stops, bright: 2.47 + stops, dark: -3 + stops)
    }

    func testAutoExposureSetsPrintExposureOnEveryMediumAndSettles() throws {
        var withPrinter = options(.ektacolorEdge)
        withPrinter.printer = .simulatedTungsten
        for (name, base) in [("screen", options(.screen)), ("lab scan", options(.labScan)),
                             ("paper", options(.ektacolorEdge)), ("printer", withPrinter),
                             ("release print", options(.vision2383))] {
            var under = base
            under.exposureEV = -1.5
            let first = try PrintTiming.autoPrintExposure(scene: scene(shiftedBy: 0),
                                                          stock: negative, options: under)
            XCTAssertGreaterThan(first.stops, 0.3, "\(name): a thin negative prints lighter")
            XCTAssertLessThanOrEqual(first.stops, PrintExposure.range.upperBound, "\(name)")

            // Asked again of the print it made, it asks for the same print.
            var timed = under
            timed.printExposureEV = first.stops
            let again = try PrintTiming.autoPrintExposure(scene: scene(shiftedBy: 0),
                                                          stock: negative, options: timed)
            XCTAssertEqual(again.stops, first.stops, accuracy: 0.03, "\(name) settles")

            // The medium's own controls are where the edit left them.
            XCTAssertEqual(under.screenExposureEV, base.screenExposureEV, "\(name)")
            XCTAssertEqual(under.printer, base.printer, "\(name)")

            var over = base
            over.exposureEV = 1.5
            let dense = try PrintTiming.autoPrintExposure(scene: scene(shiftedBy: 0),
                                                          stock: negative, options: over)
            XCTAssertLessThan(dense.stops, -0.3, "\(name): a dense negative prints darker")
        }
    }

    func testAutoExposureOnPaperSolvesTheCalibratedSetupNotAPrinter() throws {
        var under = options(.ektacolorEdge)
        under.exposureEV = -1.5
        let solved = try PrintTiming.autoExposure(scene: scene(shiftedBy: 0), stock: negative,
                                                  options: under)
        XCTAssertNil(solved.printer, "no simulated printer is switched on to time the print")
        XCTAssertLessThan(try XCTUnwrap(solved.paperExposureEV), -0.1)
    }

    func testAutoExposureMeetsTheRenderedPrint() throws {
        // The print auto exposure asks for is the one the engine makes with it: mid-grey of a
        // negative exposed two stops under comes back to where a normal one prints.
        for paper in [PrintPaper.screen, .ektacolorEdge] {
            let normal = try printed(stock: negative, options: options(paper))
            var under = options(paper)
            under.exposureEV = -1.5
            let solved = try PrintTiming.autoPrintExposure(scene: scene(shiftedBy: 0),
                                                           stock: negative, options: under)
            under.printExposureEV = solved.stops
            let timed = try printed(stock: negative, options: under)
            XCTAssertEqual(log2(timed / normal), 0, accuracy: 0.45, "\(paper)")
        }
    }

    func testPickNeutralHandsBackTheMediumControlsWithoutThePrintExposure() throws {
        // A cool patch on a release print lit two points off: the balance moves red and blue
        // and leaves green, the exposure the edit set, where it was.
        var edit = options(.vision2383, print: 1)
        edit.printerLights = PrinterLights(red: 25, green: 27, blue: 25)
        let solution = try PrintTiming.balanceNeutral(
            sampledRGB: SIMD3(0.17, 0.18, 0.21), stock: negative, options: edit)
        let lights = try XCTUnwrap(solution.printerLights)
        XCTAssertEqual(lights.green, 27, accuracy: 1e-3,
                       "green is the edit's own light, without the print exposure folded in")
    }

    // MARK: - The picture area on a print

    func testAnAreaIsCarriedThroughTheCropThatFramesThePrint() throws {
        let area: [SIMD2<Double>] = [SIMD2(0.2, 0.2), SIMD2(0.8, 0.2), SIMD2(0.8, 0.8),
                                     SIMD2(0.2, 0.8)]
        // No crop: the print is the frame.
        let whole: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)]
        let same = try XCTUnwrap(PictureAreaFraming.framed(area, by: whole))
        for (a, b) in zip(same, area) { XCTAssertEqual(((a - b) * (a - b)).sum(), 0, accuracy: 1e-18) }
        // A crop of the frame's middle half shows the area a tenth inside... of twice the size.
        let crop: [SIMD2<Double>] = [SIMD2(0.25, 0.25), SIMD2(0.75, 0.25), SIMD2(0.75, 0.75),
                                     SIMD2(0.25, 0.75)]
        let framed = try XCTUnwrap(PictureAreaFraming.framed(area, by: crop))
        XCTAssertEqual(framed[0].x, -0.1, accuracy: 1e-9)
        XCTAssertEqual(framed[0].y, -0.1, accuracy: 1e-9)
        XCTAssertEqual(framed[2].x, 1.1, accuracy: 1e-9)
        XCTAssertEqual(framed[2].y, 1.1, accuracy: 1e-9)
        // A four-corner crop projects: its own corners land on the print's.
        let quad: [SIMD2<Double>] = [SIMD2(0.1, 0.05), SIMD2(0.9, 0.1), SIMD2(0.95, 0.9),
                                     SIMD2(0.05, 0.95)]
        let corners = try XCTUnwrap(PictureAreaFraming.framed(quad, by: quad))
        for (a, b) in zip(corners, whole) { XCTAssertEqual(((a - b) * (a - b)).sum(), 0, accuracy: 1e-18) }
        // A collapsed crop frames nothing.
        XCTAssertNil(PictureAreaFraming.framed(area, by: [SIMD2(0, 0), SIMD2(1, 1), SIMD2(1, 1),
                                                          SIMD2(0, 0)]))
        XCTAssertTrue(PictureAreaFraming.contains(area, SIMD2(0.5, 0.5)))
        XCTAssertTrue(PictureAreaFraming.contains(area, SIMD2(0.2, 0.5)), "an edge is inside")
        XCTAssertFalse(PictureAreaFraming.contains(area, SIMD2(0.1, 0.5)))
        XCTAssertFalse(PictureAreaFraming.contains(area, SIMD2(0.5, 0.9)))
    }

    func testAPrintIsMeteredInsideItsPictureAreaAlone() throws {
        // A mid-grey picture printed with a white rebate around it.
        let side = 64
        var rgba = [Float](repeating: 1, count: side * side * 4)
        for y in 16..<48 { for x in 16..<48 {
            for c in 0..<3 { rgba[(y * side + x) * 4 + c] = 0.18 }
        } }
        let area: [SIMD2<Double>] = [SIMD2(0.25, 0.25), SIMD2(0.75, 0.25), SIMD2(0.75, 0.75),
                                     SIMD2(0.25, 0.75)]
        let (whole, inside, nowhere) = rgba.withUnsafeBufferPointer { buffer in
            (PrintTiming.regionLuminances(rgba: buffer, width: side, height: side),
             PrintTiming.regionLuminances(rgba: buffer, width: side, height: side, within: area),
             PrintTiming.regionLuminances(
                rgba: buffer, width: side, height: side,
                within: [SIMD2(2, 2), SIMD2(3, 2), SIMD2(3, 3), SIMD2(2, 3)]))
        }
        XCTAssertEqual(whole.count, side * side)
        XCTAssertEqual(whole.max() ?? 0, 1, accuracy: 1e-4, "the whole print reads its rebate")
        XCTAssertEqual(inside.count, 32 * 32)
        XCTAssertEqual(inside.max() ?? 0, 0.18, accuracy: 1e-4, "the area reads the picture alone")
        XCTAssertEqual(inside.min() ?? 0, 0.18, accuracy: 1e-4)
        XCTAssertEqual(nowhere.count, whole.count, "an area off the print reads the whole print")

        // The rebate would have the print timed darker; inside the area it is not.
        var edit = options(.screen)
        edit.stage = .print
        let onRebate = try PrintTiming.autoPrintExposure(
            printLuminances: whole, stock: negative, edit: edit, printed: { $0 })
        let onPicture = try PrintTiming.autoPrintExposure(
            printLuminances: inside, stock: negative, edit: edit, printed: { $0 })
        XCTAssertGreaterThan(onPicture.stops, onRebate.stops + 0.3)
    }
}
