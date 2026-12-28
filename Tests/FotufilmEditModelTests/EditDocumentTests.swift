import XCTest
import FotufilmCore
@testable import FotufilmEditModel

final class EditDocumentTests: XCTestCase {
    private func stock() throws -> FilmStock {
        try XCTUnwrap(FilmStock.presets["gold200"], "stock gold200 is not installed")
    }

    func testJSONRoundTripKeepsEveryValueKind() throws {
        let document = EditDocument([
            .exposure: .number(0.8), .localTone: .flag(false), .sceneLight: .choice("tungsten3200"),
            .lensFilterStack: .choices(["none"]), .halationSpectrum: .curve([0, 0.2, 0.3, 0, -0.2, 0.5, 1]),
        ])
        let decoded = try JSONDecoder().decode(EditDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(decoded, document)
    }

    func testUnknownFieldIsRefused() {
        XCTAssertThrowsError(try JSONDecoder().decode(EditDocument.self, from: Data(#"{"nope": 1}"#.utf8)))
    }

    func testEmptyDocumentRendersAtRest() throws {
        let options = try EditDocument().options(for: try stock())
        XCTAssertEqual(options.exposureEV, 0)
        XCTAssertNil(options.sceneIlluminantKelvin)
        XCTAssertNil(options.printer)
    }

    func testSourceLightChoiceAndCustomKelvin() throws {
        let stock = try stock()
        XCTAssertEqual(try EditDocument([.sceneLight: .choice("tungsten3200")])
            .options(for: stock).sceneIlluminantKelvin, 3200)
        XCTAssertEqual(try EditDocument([.sceneLight: .choice("custom"), .sceneLightKelvin: .number(4960)])
            .options(for: stock).sceneIlluminantKelvin, 4960)
        // The custom temperature only acts when Custom is chosen.
        XCTAssertNil(try EditDocument([.sceneLightKelvin: .number(4960)])
            .options(for: stock).sceneIlluminantKelvin)
        XCTAssertThrowsError(try EditDocument([.sceneLight: .choice("candle")]).options(for: stock))
    }

    func testGlowAndOutputSoftnessReachTheEngineOptions() throws {
        let stock = try stock()
        let rest = try EditDocument().options(for: stock)
        XCTAssertEqual(rest.emulsionGlowScale, 1)
        XCTAssertEqual(rest.filmSoftnessScale, 1)
        XCTAssertEqual(rest.lensSoftness, .none)
        XCTAssertEqual(rest.outputSoftnessScale, 1)

        let options = try EditDocument([
            .emulsionGlow: .number(0.4), .filmSoftness: .number(0.25), .lensSoftness: .choice("classic"),
            .outputSoftness: .number(1.5),
        ]).options(for: stock)
        XCTAssertEqual(options.emulsionGlowScale, 0.4, accuracy: 1e-6)
        XCTAssertEqual(options.filmSoftnessScale, 0.25, accuracy: 1e-6)
        XCTAssertEqual(options.lensSoftness, .classic)
        XCTAssertEqual(options.outputSoftnessScale, 1.5, accuracy: 1e-6)

        XCTAssertThrowsError(try EditDocument([.lensSoftness: .choice("pinhole")]).options(for: stock))
        XCTAssertThrowsError(try EditDocument([.emulsionGlow: .number(3)]).options(for: stock))
    }

    func testValuesOutsideTheCatalogueRangeAreRefused() throws {
        XCTAssertThrowsError(try EditDocument([.exposure: .number(99)]).options(for: try stock()))
        XCTAssertThrowsError(try EditDocument([.exposure: .flag(true)]).options(for: try stock()))
    }
}
