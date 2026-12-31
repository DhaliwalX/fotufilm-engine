import XCTest
@testable import FotufilmCore

final class NegativeFilmSuggestionsTests: XCTestCase {
    private let suggestions = NegativeFilmSuggestions(stocks: FilmStock.presets)

    /// A clear base as a typical camera records it: the predicted colour at the typical saturation.
    private func captured(_ base: SIMD3<Float>, lamp: SIMD3<Float> = .one) -> SIMD3<Float> {
        let mean = base.sum() / 3
        let d = mean + NegativeFilmSuggestions.saturation.typical * (base - mean)
        return lamp * SIMD3(pow(10, -d.x), pow(10, -d.y), pow(10, -d.z))
    }

    func testEveryColourNegativeIsSuggestedFromItsOwnBase() throws {
        let colour = suggestions.films.filter { $0.base.z - $0.base.x > 0.2 }
        XCTAssertFalse(colour.isEmpty)
        for film in colour {
            let ranked = suggestions.suggest(.init(border: captured(film.base)), limit: 3)
            XCTAssertTrue(ranked.contains { $0.films.contains(film) }, film.id)
            XCTAssertEqual(ranked.map(\.likelihood), ranked.map(\.likelihood).sorted(by: >))
            XCTAssertLessThanOrEqual(ranked.map(\.likelihood).reduce(0, +), 1.0001)
        }
    }

    func testBlackAndWhiteBasesAreOneSuggestionUntilALightFrameMeasuresDensity() throws {
        let mono = suggestions.films.filter { $0.base.max() - $0.base.min() < 0.001 }
        XCTAssertGreaterThanOrEqual(mono.count, 2, "needs two black-and-white films")
        let thin = try XCTUnwrap(mono.min(by: { $0.base.x < $1.base.x }))
        let dense = try XCTUnwrap(mono.max(by: { $0.base.x < $1.base.x }))
        let border = SIMD3<Float>(repeating: pow(10, -dense.base.x))
        let colourOnly = try XCTUnwrap(suggestions.suggest(.init(border: border)).first)
        XCTAssertTrue(colourOnly.films.contains(thin) && colourOnly.films.contains(dense))
        let measured = try XCTUnwrap(suggestions.suggest(
            .init(border: border, lamp: .one, measuresDensity: true)).first)
        XCTAssertEqual(measured.films.first, dense)
    }

    func testTheLampPastTheFilmEdgeIsFoundAndTheBaseReadUnderIt() throws {
        let gold = try XCTUnwrap(suggestions.films.first { $0.id == "gold200" })
        // A band of the light the scan was balanced on beside the film, a blurred edge between
        // them, and a scan exposed below the light's full level.
        let lamp = SIMD3<Float>(repeating: 0.7), base = captured(gold.base, lamp: lamp)
        let width = 100, height = 50
        var preview = ImageBuffer(width: width, height: height)
        for y in 0..<height { for x in 0..<width {
            let t = min(max(Float(x - 18) / 4, 0), 1)
            let pixel = lamp + (base - lamp) * t
            for c in 0..<3 { preview.planes[c][y * width + x] = pixel[c] }
        } }
        let reading = try XCTUnwrap(NegativeFilmSuggestions.read(preview: preview))
        let seen = try XCTUnwrap(reading.lamp)
        for c in 0..<3 {
            XCTAssertEqual(seen[c], lamp[c], accuracy: 0.02)
            XCTAssertEqual(reading.border[c], base[c], accuracy: 0.01)
        }
        XCTAssertFalse(reading.measuresDensity)
        let ranked = suggestions.suggest(reading, limit: 3)
        XCTAssertTrue(ranked.contains { $0.films.contains(gold) })
    }

    /// A frame balanced on its own clear film, `base`, over a picture of rising density whose
    /// channels part by `colour`.
    private func balanced(base: SIMD3<Float>, colour: Float) -> ImageBuffer {
        var preview = ImageBuffer(width: 100, height: 10)
        for y in 0..<10 { for x in 0..<100 {
            let level = x < 20 ? 0 : Float(x - 20) / 80
            let part = x < 20 ? 0 : colour * (y % 2 == 0 ? 1 : -1)
            for c in 0..<3 {
                let d = -log10(base[c]) + level + (c == 0 ? part : c == 2 ? -part : 0)
                preview.planes[c][y * 100 + x] = pow(10, -d)
            }
        } }
        return preview
    }

    /// Such a base can read as Phoenix 200's own colour.
    func testColourFilmBalancedOnItsOwnBaseIsNotNamed() throws {
        let bases: [SIMD3<Float>] = [SIMD3(0.175, 0.140, 0.234), SIMD3(repeating: 0.6)]
        for base in bases {
            let reading = try XCTUnwrap(NegativeFilmSuggestions.read(
                preview: balanced(base: base, colour: 0.2)))
            if reading.border.max() / reading.border.min() < pow(10, 0.2) {
                XCTAssertTrue(reading.showsColour)
            }
            XCTAssertTrue(suggestions.suggest(reading).isEmpty)
        }
    }

    func testAPictureWithoutColourIsBlackAndWhiteFilm() throws {
        let reading = try XCTUnwrap(NegativeFilmSuggestions.read(
            preview: balanced(base: SIMD3(0.55, 0.52, 0.5), colour: 0.01)))
        XCTAssertFalse(reading.showsColour)
        let ranked = suggestions.suggest(reading)
        XCTAssertFalse(ranked.isEmpty)
        XCTAssertTrue(ranked.allSatisfy { $0.films.allSatisfy(\.isMonochrome) })
    }

    func testPhoenixIsStillNamedAgainstItsLight() throws {
        let phoenix = try XCTUnwrap(suggestions.films.first { $0.id == "phoenix200" })
        let ranked = suggestions.suggest(.init(border: captured(phoenix.base), lamp: .one,
                                               measuresDensity: true))
        XCTAssertEqual(ranked.first?.films.first, phoenix)
    }

    func testABlackAndWhiteBaseIsNotTakenForTheLamp() throws {
        var preview = ImageBuffer(width: 100, height: 1)
        for x in 0..<100 {
            let value: Float = x < 20 ? 0.9 : 0.5
            for c in 0..<3 { preview.planes[c][x] = value }
        }
        let reading = try XCTUnwrap(NegativeFilmSuggestions.read(preview: preview))
        XCTAssertNil(reading.lamp)
        XCTAssertEqual(reading.border.x, 0.9, accuracy: 0.01)
    }

    func testAScanWithNoLightReadsNothing() {
        XCTAssertNil(NegativeFilmSuggestions.read(preview: ImageBuffer(width: 8, height: 8)))
    }

    func testSetupAwareSuggestionsPredictBasesThroughCameraAndDecoderMatrix() throws {
        let setup = NegativeScanSetup(
            light: .white, camera: .profile("sony-ilce-7cm2"), kelvin: 5200,
            matrix: [SIMD3(1.35, -0.2, -0.15), SIMD3(-0.05, 1.55, -0.5), SIMD3(0.02, -0.32, 1.3)])
        let aware = NegativeFilmSuggestions(stocks: FilmStock.presets, setup: setup)
        let colour = aware.films.filter { $0.base.z - $0.base.x > 0.2 }
        XCTAssertFalse(colour.isEmpty)
        for film in colour {
            let stock = try XCTUnwrap(FilmStock.presets[film.id])
            let clear = NegativeScanModel(stock: stock, setup: setup).clear
            let ranked = aware.suggest(.init(border: clear), limit: 3)
            XCTAssertTrue(ranked.contains { $0.films.contains(film) }, film.id)
        }
    }
}
