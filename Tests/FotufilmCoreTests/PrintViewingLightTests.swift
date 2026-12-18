import XCTest
@testable import FotufilmCore

/// The print-viewing illuminant: the finished sheet read under a stated lamp through Bradford
/// chromatic adaptation to the renderer's D65 display white.
final class PrintViewingLightTests: XCTestCase {

    private static var negative: FilmStock {
        FilmStock.presets["example-negative-400"]!
    }

    func testOffPositionKeepsEveryCacheIdentity() {
        for stock in FilmStock.presets.values {
            XCTAssertEqual(
                SpectralRuntime.cacheIdentifier(for: stock),
                SpectralRuntime.cacheIdentifier(for: stock, printViewingKelvin: nil),
                stock.name)
            XCTAssertEqual(
                SpectralRuntime.cacheIdentifier(for: stock),
                SpectralRuntime.cacheIdentifier(for: stock, printViewingKelvin: -1),
                stock.name)
        }
    }

    func testTransparentReversalHonoursViewingLampWhileIntegralPrintIgnoresIt() {
        for stock in FilmStock.presets.values where stock.isReversal {
            let defKey = SpectralRuntime.cacheIdentifier(for: stock)
            let warmKey = SpectralRuntime.cacheIdentifier(for: stock, printViewingKelvin: 3200)
            if stock.isReflectionPrint {
                XCTAssertEqual(defKey, warmKey, stock.name)
            } else {
                XCTAssertNotEqual(defKey, warmKey, stock.name)
            }
        }
        let slide = FilmStock.presets["provia100f"] ?? FilmStock.presets["example-reversal-64"]!
        let d50 = SpectralRuntime.tables(for: slide, paper: .screen,
                                         digitalReference: .referenceExposure)
        let tungsten = SpectralRuntime.tables(for: slide, paper: .screen,
                                              printViewingKelvin: 3200,
                                              digitalReference: .referenceExposure)
        // Neutral mid-grey stays balanced at 0.18 under both D50 light box and 3200 K projector.
        let ranges = slide.curves.map { $0.dMax - $0.dMin }
        let midP = SIMD3<Float>((0..<3).map {
            (slide.developedDensity(layer: $0, logExposure: 0) - slide.curves[$0].dMin)
                / max(ranges[$0], 1e-6)
        })
        let midD50 = d50.filmOutput.sample(midP)
        let midTung = tungsten.filmOutput.sample(midP)
        for c in 0..<3 {
            XCTAssertEqual(midD50[c], 0.18, accuracy: 2e-4)
            XCTAssertEqual(midTung[c], 0.18, accuracy: 2e-4)
        }
        // Chromatic dye combinations shift measurably by metamerism under 3200 K projection.
        let chromatic = SIMD3<Float>(0.65, 0.20, 0.15)
        let a = d50.filmOutput.sample(chromatic)
        let b = tungsten.filmOutput.sample(chromatic)
        let delta = a - b
        XCTAssertGreaterThan((delta * delta).sum().squareRoot(), 0.005)
    }

    /// A measured neutral is not a flat reflectance, so greys move too — but far less than
    /// colours on this synthetic grid. This is model behavior, not measured print accuracy.
    func testGreysMoveFarLessThanColoursUnderTungsten() {
        let stock = Self.negative
        let d50 = SpectralRuntime.tables(for: stock)
        let tungsten = SpectralRuntime.tables(for: stock, printViewingKelvin: 2856)
        var greyWorst: Float = 0
        for level in stride(from: Float(0), through: 1, by: 0.125) {
            let grey = SIMD3<Float>(repeating: level)
            let a = d50.paperOutput!.sample(grey)
            let b = tungsten.paperOutput!.sample(grey)
            for c in 0..<3 where a[c] > 1e-4 {
                greyWorst = max(greyWorst, abs(b[c] - a[c]) / a[c])
            }
        }
        var colourWorst: Float = 0
        for target in [SIMD3<Float>(0.9, 0.2, 0.2), SIMD3(0.2, 0.9, 0.2),
                       SIMD3(0.2, 0.2, 0.9), SIMD3(0.8, 0.8, 0.2),
                       SIMD3(0.8, 0.2, 0.8), SIMD3(0.2, 0.8, 0.8)] {
            let a = d50.paperOutput!.sample(target)
            let b = tungsten.paperOutput!.sample(target)
            for c in 0..<3 where a[c] > 1e-4 {
                colourWorst = max(colourWorst, abs(b[c] - a[c]) / a[c])
            }
        }
        XCTAssertGreaterThan(greyWorst, 1e-3,
                             "a measured neutral must show some metameric shift")
        // The worst grey is paper black, whose E-7020 records end apart (Status A G 2.37, R 2.28,
        // B 2.15): its red reads 13.0% lighter under tungsten, about 0.05 D.
        XCTAssertLessThan(greyWorst, 0.14)
        XCTAssertGreaterThan(colourWorst / greyWorst, 10,
                             "the grey axis must stay far less metameric than colour")
    }

    /// What must move: an unequal density triple — a colour — reads differently once
    /// the lamp changes, because the paper dyes' unwanted absorptions weigh differently
    /// against a red-heavy SPD.
    func testColoursMoveByMetamerism() {
        let stock = Self.negative
        let d50 = SpectralRuntime.tables(for: stock)
        let tungsten = SpectralRuntime.tables(for: stock, printViewingKelvin: 2856)
        // A print cyan patch: heavy cyan-dye activation, light in the others.
        let cyanish = SIMD3<Float>(0.7, 0.3, 0.2)
        let a = d50.paperOutput!.sample(cyanish)
        let b = tungsten.paperOutput!.sample(cyanish)
        let delta = a - b
        let shift = (delta * delta).sum().squareRoot()
        XCTAssertGreaterThan(shift, 0.005)
    }

    func testGateBuckets() {
        XCTAssertNil(SpectralRuntime.printLightKelvin(nil))
        XCTAssertNil(SpectralRuntime.printLightKelvin(0))
        XCTAssertEqual(SpectralRuntime.printLightKelvin(2856), 2856)
        XCTAssertEqual(SpectralRuntime.printLightKelvin(5003), 5003)
        XCTAssertEqual(SpectralRuntime.printLightKelvin(6504), 6504)
        XCTAssertEqual(SpectralRuntime.printLightKelvin(5432), 5400)
    }

    func testTemperatureCanonicalizationIsBoundedAndIdempotent() {
        for kelvin: Float in [.nan, .infinity, -.infinity, -1, 0] {
            XCTAssertNil(SpectralRuntime.printLightKelvin(kelvin))
        }
        XCTAssertEqual(SpectralRuntime.printLightKelvin(1), 1000)
        XCTAssertEqual(SpectralRuntime.printLightKelvin(.greatestFiniteMagnitude), 25000)
        XCTAssertEqual(SpectralRuntime.printLightKelvin(2920), 2856)
        for kelvin in stride(from: Float(1), through: 26000, by: 1) {
            let canonical = SpectralRuntime.printLightKelvin(kelvin)
            XCTAssertEqual(canonical, SpectralRuntime.printLightKelvin(canonical), "\(kelvin)")
        }
    }

    func testNearbyTemperaturesDoNotDependOnRequestOrder() {
        var firstStock = Self.negative
        firstStock.referenceIlluminantKelvin = 5531
        var secondStock = firstStock
        secondStock.referenceIlluminantKelvin = 5532
        let a = SpectralRuntime.tables(for: firstStock, paper: .vision2383, printViewingKelvin: 2920)
        let b = SpectralRuntime.tables(for: firstStock, paper: .vision2383, printViewingKelvin: 2856)
        let c = SpectralRuntime.tables(for: secondStock, paper: .vision2383, printViewingKelvin: 2856)
        let d = SpectralRuntime.tables(for: secondStock, paper: .vision2383, printViewingKelvin: 2920)
        XCTAssertEqual(a.paperOutput?.values, b.paperOutput?.values)
        XCTAssertEqual(c.paperOutput?.values, d.paperOutput?.values)
        XCTAssertEqual(a.paperOutput?.values, c.paperOutput?.values)
        for stock in [firstStock, secondStock] {
            XCTAssertEqual(SpectralRuntime.cacheIdentifier(for: stock, printViewingKelvin: 2920),
                           SpectralRuntime.cacheIdentifier(for: stock, printViewingKelvin: 2856))
        }
    }

    func testExtremeInputCannotPoisonReferenceTables() {
        var stock = Self.negative
        stock.referenceIlluminantKelvin = 5533
        let low = SpectralRuntime.tables(for: stock, paper: .vision2383, printViewingKelvin: 1)
        let reference = SpectralRuntime.tables(for: stock, paper: .vision2383)
        let high = SpectralRuntime.tables(for: stock, paper: .vision2383,
                                          printViewingKelvin: .greatestFiniteMagnitude)
        for tables in [low, reference, high] {
            XCTAssertTrue(tables.paperOutput!.values.allSatisfy(\.isFinite))
        }
        XCTAssertNotEqual(low.paperOutput?.values, reference.paperOutput?.values)
        XCTAssertNotEqual(SpectralRuntime.cacheIdentifier(for: stock, printViewingKelvin: 1),
                          SpectralRuntime.cacheIdentifier(for: stock))
    }

    func testViewingOnlyChangesLightNotDevelopedDyesOrPrinting() {
        let stock = Self.negative
        for paper in PrintPaper.allCases where paper.acceptsViewingIlluminant {
            let reference = SpectralRuntime.tables(for: stock, paper: paper)
            let warm = SpectralRuntime.tables(for: stock, paper: paper, printViewingKelvin: 2856)
            XCTAssertEqual(reference.filmOutput.values, warm.filmOutput.values)
            for light in [Illuminant.a, Illuminant.d50, Illuminant.d65, Illuminant.xenonProjection] {
                let receiver = SpectralRuntime.printReceiver(stock: stock, paper: paper, viewingLight: light)
                for amounts in [SIMD3<Float>(1, 1, 1), SIMD3(0.3, 1.2, 0.5), SIMD3(1.1, 0.4, 0.8)] {
                    let density = Densitometry.statusADensity(amounts: amounts, dyes: paper.analyticalDyes)
                    let actual = receiver.rgb(density: density)
                    // The same dye under this lamp; a release print's adapted white and
                    // display headroom belong to the viewing, not to the development.
                    let expected = SpectralRuntime.transmissionRGB(
                        density: [amounts.x, amounts.y, amounts.z], dyes: paper.analyticalDyes,
                        illuminant: light, adaptedWhite: receiver.adaptedWhite) * receiver.gain
                    for channel in 0..<3 {
                        XCTAssertEqual(actual[channel], expected[channel], accuracy: 2e-5,
                                       "\(paper): a viewing lamp must not retime dye")
                    }
                }
            }
        }
    }

    func testBradfordAdaptationKeepsAFlatReflectorNeutral() {
        let reflectance = [Float](repeating: 0.37, count: SpectralGrid.count)
        for illuminant in [Illuminant.a, Illuminant.d50, Illuminant.d65,
                           Illuminant.xenonProjection] {
            let rgb = SpectralGrid.toLinearDisplayP3(reflectance: reflectance,
                                                     under: illuminant)
            XCTAssertEqual(rgb.x, 0.37, accuracy: 2e-5)
            XCTAssertEqual(rgb.y, 0.37, accuracy: 2e-5)
            XCTAssertEqual(rgb.z, 0.37, accuracy: 2e-5)
        }
    }

    func testScreenAndScansIgnoreAViewingIlluminant() {
        let stock = Self.negative
        for paper: PrintPaper in [.screen, .labScan, .telecine, .negative] {
            XCTAssertEqual(
                SpectralRuntime.cacheIdentifier(for: stock, paper: paper),
                SpectralRuntime.cacheIdentifier(for: stock, paper: paper,
                                                printViewingKelvin: 2856),
                paper.rawValue)
        }
    }
}
