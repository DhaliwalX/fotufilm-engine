import XCTest
@testable import FotufilmCore

/// The print's own colour: one control, in CC, carried onto whatever makes a print's colour.
final class PrintColourTests: XCTestCase {
    private var negative: FilmStock { FilmStock.named("portra400") ?? TestStocks.negative }
    private var reversal: FilmStock { FilmStock.named("provia100f") ?? TestStocks.reversal }
    private var monochrome: FilmStock { FilmStock.named("trix400") ?? TestStocks.negative }

    private func options(_ paper: PrintPaper, cc: SIMD3<Float> = .zero) -> FotufilmEngine.Options {
        var options = FotufilmEngine.Options()
        options.paper = paper
        options.digitalReference = .gradedPrint
        options.printColourCC = cc
        return options
    }

    /// A uniform grey patch developed through the CPU engine, in linear Display P3.
    private func printed(_ value: Float = 0.18, stock: FilmStock,
                         options: FotufilmEngine.Options) throws -> SIMD3<Float> {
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
        return SIMD3(out.planes[0][mid], out.planes[1][mid], out.planes[2][mid])
    }

    // MARK: - Carried onto each medium

    func testAScreenConversionTakesItOnItsKeysAtThirtyCCAStep() {
        for paper in [PrintPaper.screen, .labScan] {
            var edit = options(paper, cc: SIMD3(15, 0, -9))
            edit.screenCMY = SIMD3(0.1, 0, 0)
            let timed = edit.printTimed(for: negative)
            XCTAssertEqual(timed.screenCMY.x, 0.6, accuracy: 1e-6, "\(paper)")
            XCTAssertEqual(timed.screenCMY.y, 0, accuracy: 1e-6)
            XCTAssertEqual(timed.screenCMY.z, -0.3, accuracy: 1e-6)
            XCTAssertEqual(timed.printColourCC, .zero)
            XCTAssertNil(timed.printer)
            XCTAssertEqual(timed.printTimed(for: negative).screenCMY, timed.screenCMY,
                           "carrying it twice changes nothing")
        }
    }

    func testAReleasePrintTakesItOnEachLightAtTwoAndAHalfCCAPoint() {
        let timed = options(.vision2383, cc: SIMD3(10, -5, 2.5)).printTimed(for: negative)
        XCTAssertEqual(timed.printerLights.red, 29, accuracy: 1e-4, "more red light prints cyan")
        XCTAssertEqual(timed.printerLights.green, 23, accuracy: 1e-4)
        XCTAssertEqual(timed.printerLights.blue, 26, accuracy: 1e-4)
    }

    func testAnEnlargedPaperTakesItOnThePrintersFiltersAndExposure() {
        var edit = options(.ektacolorEdge, cc: SIMD3(0, 10, 0))
        edit.paperExposureEV = 0.3
        let magenta = edit.printTimed(for: negative)
        let printer = try? XCTUnwrap(magenta.printer, "colour puts the paper under the printer")
        XCTAssertEqual(printer?.magenta ?? .nan, 0.30, accuracy: 1e-5,
                       "a magenta print takes magenta filtration out")
        XCTAssertEqual(printer?.yellow ?? .nan, 0.50, accuracy: 1e-5)
        XCTAssertEqual(printer?.exposureEV ?? .nan, 0.3, accuracy: 1e-5,
                       "the paper's own exposure rides the printer it is now under")
        XCTAssertEqual(magenta.paperExposureEV, 0)

        // Cyan has no filter: the exposure gives red its light, and the filters hold the others.
        let cyan = options(.ektacolorEdge, cc: SIMD3(10, 0, 0)).printTimed(for: negative).printer
        XCTAssertEqual(cyan?.exposureEV ?? .nan, 0.1 / Float(log10(2.0)), accuracy: 1e-4)
        XCTAssertEqual(cyan?.magenta ?? .nan, 0.5, accuracy: 1e-5)
        XCTAssertEqual(cyan?.yellow ?? .nan, 0.6, accuracy: 1e-5)

        // Yellow on a negative paper is more blue light, less yellow filtration; a positive paper
        // makes less dye with more light, so it takes more.
        let yellow = options(.ektacolorEdge, cc: SIMD3(0, 0, 10)).printTimed(for: negative).printer
        XCTAssertEqual(yellow?.yellow ?? .nan, 0.4, accuracy: 1e-5)
        let slide = options(.ilfochromeCPS1K, cc: SIMD3(0, 0, 10)).printTimed(for: reversal).printer
        XCTAssertEqual(slide?.yellow ?? .nan, 0.6, accuracy: 1e-5)
    }

    func testPrintExposureRidesThePrinterColourSwitchedOn() {
        var edit = options(.ektacolorEdge, cc: SIMD3(0, 0, 5))
        edit.printExposureEV = 1
        let timed = edit.printTimed(for: negative)
        XCTAssertLessThan(timed.printer?.exposureEV ?? .nan, -0.1,
                          "Print Exposure goes onto the printer, not the paper's unread own")
        XCTAssertEqual(timed.paperExposureEV, 0)
    }

    func testAPrintWithoutColourDropsIt() {
        XCTAssertEqual(options(.screen, cc: SIMD3(10, 0, 0)).printTimed(for: monochrome).screenCMY,
                       .zero, "black and white")
        XCTAssertEqual(options(.screen, cc: SIMD3(10, 0, 0)).printTimed(for: reversal).screenCMY,
                       .zero, "a slide on Digital Reference")
        let negativeViewed = options(.negative, cc: SIMD3(10, 0, 0)).printTimed(for: negative)
        XCTAssertEqual(negativeViewed.printColourCC, .zero)
        XCTAssertEqual(negativeViewed.screenCMY, .zero)
        XCTAssertNil(negativeViewed.printer)
        XCTAssertEqual(PrintColour.held(SIMD3(45, -.infinity, -31)), SIMD3(30, 0, -30))
    }

    // MARK: - What a print shows

    func testCyanPrintsCyanerAndMagentaMagentaerOnEveryMedium() throws {
        for paper in [PrintPaper.screen, .labScan, .ektacolorEdge, .vision2383] {
            let base = try printed(stock: negative, options: options(paper))
            let cyan = try printed(stock: negative, options: options(paper, cc: SIMD3(10, 0, 0)))
            let magenta = try printed(stock: negative, options: options(paper, cc: SIMD3(0, 10, 0)))
            XCTAssertLessThan(cyan.x / cyan.y, base.x / base.y * 0.97, "\(paper): cyan takes red")
            XCTAssertLessThan(magenta.y / magenta.x, base.y / base.x * 0.97,
                              "\(paper): magenta takes green")
        }
    }

    func testBalanceOnGreyPrintsTheGreyNeutralOnEveryMedium() throws {
        for paper in [PrintPaper.screen, .labScan, .ektacolorEdge, .vision2383] {
            let cast = options(paper, cc: SIMD3(12, 0, -9))
            let sampled = try printed(stock: negative, options: cast)
            let solution = try PrintTiming.balancePrintColour(sampledRGB: sampled, stock: negative,
                                                              printed: cast)
            XCTAssertEqual(solution.cc.y, 0, accuracy: 1e-4, "\(paper): green is held")
            if paper == .labScan {
                // Lab Scan's own solver reaches past neutral from a strong cast; Print Colour is
                // its answer, a key's step at thirty CC.
                let keys = try XCTUnwrap(PrintTiming.balanceNeutral(
                    sampledRGB: sampled, stock: negative, options: cast).screenCMY)
                for channel in 0..<3 {
                    XCTAssertEqual(solution.cc[channel],
                                   PrintColour.held(keys * PrintColour.ccPerScreenStep)[channel],
                                   accuracy: 1e-3)
                }
                continue
            }
            let balanced = try printed(stock: negative, options: options(paper, cc: solution.cc))
            let spread = max(abs(log2(balanced.x / balanced.y)), abs(log2(balanced.z / balanced.y)))
            XCTAssertLessThan(spread, 0.06, "\(paper): \(balanced) from \(solution.cc)")
        }
    }
}
