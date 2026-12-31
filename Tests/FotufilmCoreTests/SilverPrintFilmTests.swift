import XCTest
@testable import FotufilmCore

/// Black-and-white release print film: one silver record under a fixed printer balance.
final class SilverPrintFilmTests: XCTestCase {
    private static let stockIDs = ["doublex5222", "trix400"]

    private func plain(_ paper: PrintPaper) -> FotufilmEngine.Options {
        var options = FotufilmEngine.Options()
        options.grainScale = 0
        options.halationScale = 0
        options.localTone = false
        options.paper = paper
        return options
    }

    private func printed(_ stock: FilmStock, _ options: FotufilmEngine.Options,
                         scene value: SIMD3<Float>) -> SIMD3<Float> {
        var scene = ImageBuffer(width: 8, height: 8)
        for channel in 0..<3 { scene.planes[channel] = [Float](repeating: value[channel], count: 64) }
        let out = FotufilmEngine(stock: stock, options: options).process(linearRGB: scene)
        return SIMD3(out.planes[0][0], out.planes[1][0], out.planes[2][0])
    }

    func testDoubleXPrintsOntoItAndAColourNegativeCannot() throws {
        let doubleX = try XCTUnwrap(FilmStock.named("doublex5222"))
        XCTAssertEqual(PrintPaper.default(for: doubleX), .kodak2302)
        XCTAssertEqual(PrintPaper.stripChoices(for: doubleX, gauge: .super35).first, .kodak2302)
        let colour = try XCTUnwrap(FilmStock.named("vision500t"))
        XCTAssertFalse(PrintPaper.stripChoices(for: colour, gauge: .super35).contains(.kodak2302))
        XCTAssertNotEqual(PrintPaper.kodak2302.resolved(for: colour), .kodak2302)
    }

    func testMidGreyPrintsAtOneAboveClearFilm() throws {
        for id in Self.stockIDs {
            var stock = try XCTUnwrap(FilmStock.named(id))
            stock.flare = 0
            let grey = printed(stock, plain(.kodak2302), scene: SIMD3(repeating: 0.18))
            XCTAssertEqual(grey.y, 0.1, accuracy: 0.004, id)
        }
    }

    func testEveryColourPrintsNeutral() throws {
        let stock = try XCTUnwrap(FilmStock.named("doublex5222"))
        for colour in [SIMD3<Float>(0.6, 0.05, 0.03), SIMD3(0.05, 0.2, 0.7), SIMD3(1, 1, 1)] {
            let out = printed(stock, plain(.kodak2302), scene: colour)
            XCTAssertEqual(out.x, out.y, accuracy: 1e-5)
            XCTAssertEqual(out.z, out.y, accuracy: 1e-5)
        }
    }

    /// Print exposure through mid-grey Double-X, in log10 from equal beam settings.
    private func exposureShift(_ lights: PrinterLights) throws -> SIMD3<Float> {
        let stock = try XCTUnwrap(FilmStock.named("doublex5222"))
        let density = stock.curves.map { $0.density(logExposure: 0) }
        let timed = SpectralRuntime.printingIllumination(
            stock: stock, paper: .kodak2302, density: density,
            dyes: stock.spectralProfile.imageDyeDensity, lights: lights)
        let energy = SpectralRuntime.paperExposure(density: density, stock: stock, lamp: timed.lamp,
                                                   paperSensitivity: PrintPaper.kodak2302.sensitivity)
        var shift = SIMD3<Float>()
        for channel in 0..<3 { shift[channel] = log10(energy[channel] / timed.referenceEnergy[channel]) }
        return shift
    }

    /// The record sees the blue beam, so that light prints darker and the red one changes nothing.
    func testPrinterLightsReachTheRecordThroughItsOwnSensitivity() throws {
        let red = try exposureShift(PrinterLights(red: 37, green: 25, blue: 25))
        let blue = try exposureShift(PrinterLights(red: 25, green: 25, blue: 31))
        for channel in 0..<3 {
            XCTAssertEqual(red[channel], 0, accuracy: 1e-3)
            XCTAssertGreaterThan(blue[channel], 0.1)
            XCTAssertLessThanOrEqual(blue[channel], 0.151)
        }
    }

    func testAllLightsTogetherAreAPlainExposureChange() throws {
        let all = try exposureShift(PrinterLights(red: 37, green: 37, blue: 37))
        for channel in 0..<3 { XCTAssertEqual(all[channel], 0.3, accuracy: 1e-4) }
    }
}
