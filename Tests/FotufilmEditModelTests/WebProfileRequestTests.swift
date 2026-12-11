import XCTest
import FotufilmCore
@testable import FotufilmEditModel

final class WebProfileRequestTests: XCTestCase {
    private func request(_ controls: [String: Any], stock id: String = "gold200",
                         medium: String? = nil, filters: [String]? = nil, metering: String? = nil,
                         definition: FilmStockDefinition? = nil,
                         edge: [String: Int]? = nil, stops: Float? = nil) throws -> WebProfileRequest {
        let stock = try XCTUnwrap(definition ?? FilmStock.presetDefinitions[id])
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(stock))
        var input: [String: Any] = ["stock": encoded, "width": 80, "height": 64, "controls": controls]
        if let medium { input["medium"] = medium }
        if let filters { input["filters"] = filters }
        if let metering { input["filterMetering"] = metering }
        if let edge { input["unexposedEdge"] = edge }
        if let stops { input["sceneHighlightStops"] = stops }
        return try JSONDecoder().decode(WebProfileRequest.self, from: JSONSerialization.data(withJSONObject: input))
    }

    /// A Layered Transport edit is prepared at its render size with any film setting and medium:
    /// a version 4 profile carrying the transport section the sealed packs carry.
    func testLayeredTransportProfileCarriesThePlanAtItsSize() throws {
        let edit = try request(["halationModel": "layered", "halation": 1.5], medium: "ektacolor-edge")
        let (stock, options) = try edit.configured()
        let profile = try edit.prepare()
        XCTAssertEqual(Array(profile[4..<8]), [4, 0, 0, 0])
        let section = try WebFilmProfile.transportSection(stock: stock, options: options,
                                                          width: 80, height: 64, sizes: [(80, 64)])
        XCTAssertNotNil(profile.range(of: section))
        XCTAssertEqual(Array(try request(["halationModel": "legacy"]).prepare()[4..<8]), [2, 0, 0, 0])
        XCTAssertThrowsError(try request(["halationModel": "layered"], stock: "superia400").prepare()) {
            XCTAssertEqual(($0 as? WebFilmProfile.Failure)?.description,
                           WebFilmProfile.Failure.donorTransport.description)
        }
    }

    /// A Film Border's strip is prepared at the strip's size, with the gate at the photograph's
    /// edges and the photograph's own measurement.
    func testFilmBeyondThePhotographCarriesTheGateAndThePhotographsLevels() throws {
        let edge = ["left": 4, "right": 4, "top": 10, "bottom": 10]
        let options = try request([:], edge: edge, stops: 1.5).configured().1
        XCTAssertEqual(options.unexposedEdge?.margins,
                       UnexposedEdge.Margins(left: 4, right: 4, top: 10, bottom: 10))
        XCTAssertEqual(options.unexposedEdge?.sceneHighlightStops, 1.5)
        XCTAssertNoThrow(try request([:], edge: edge).prepare())
        XCTAssertNil(try request([:]).configured().1.unexposedEdge)
        for bad in [["left": -1, "right": 0, "top": 0, "bottom": 0],
                    ["left": 40, "right": 40, "top": 0, "bottom": 0]] {
            XCTAssertThrowsError(try request([:], edge: bad).configured())
        }
    }

    func testCMYProfileReachesReceiverAndFollowsMedium() throws {
        let values: [String: Any] = ["screenCyan": 0.25, "screenMagenta": -0.15, "screenYellow": 0.1]
        XCTAssertEqual(try request(values, medium: "screen").configured().1.screenCMY, SIMD3(0.25, -0.15, 0.1))
        XCTAssertEqual(try request(values, medium: "ektacolor-edge").configured().1.screenCMY, SIMD3(0.25, -0.15, 0.1))
        XCTAssertEqual(try request(values, stock: "example-reversal-64", medium: "screen").configured().1.screenCMY, SIMD3(0.25, -0.15, 0.1))
        XCTAssertThrowsError(try request(["screenCyan": 1.1], medium: "screen").configured())
    }

    func testPrinterLightsReachTheReleasePrinter() throws {
        let values: [String: Any] = ["printerRed": 28, "printerGreen": 25, "printerBlue": 22]
        XCTAssertEqual(try request(values, stock: "vision250d", medium: "vision-2383").configured().1
                           .printerLights, PrinterLights(red: 28, green: 25, blue: 22))
        XCTAssertThrowsError(try request(["printerRed": 51], medium: "vision-2383").configured())
    }

    func testPrinterControlsComposeAndDisablingRestoresDefaultPath() throws {
        var values: [String: Any] = ["printerEnabled": true, "printerLamp": 3400,
            "printerExposure": 1.25, "printerMagenta": 0.6, "printerYellow": 0.7,
            "printerPreflash": 0.05, "enlarger": "condenser", "printSurface": "matte"]
        let options = try request(values).configured().1
        XCTAssertEqual(options.printer, PrinterProfile(lampKelvin: 3400, exposureEV: 1.25, magenta: 0.6, yellow: 0.7))
        XCTAssertEqual(options.printerPreflash, 0.05)
        XCTAssertEqual(options.enlarger, .condenser)
        XCTAssertEqual(options.printSurface, .matte)
        XCTAssertThrowsError(try request(["printSurface": "satin"]).configured())
        values["printerEnabled"] = false
        XCTAssertNil(try request(values).configured().1.printer)
        values["printerLamp"] = 3700
        XCTAssertThrowsError(try request(values).configured())

        // IEEE-754 Float32 -> Double endpoint rounding (Double(Float(1.2)) == 1.2000000476837158)
        // must be accepted and clamped to 1.2 instead of throwing "outside its supported range".
        let floatEdge: [String: Any] = [
            "printerEnabled": true,
            "printerMagenta": Double(PrinterProfile.filterRange.upperBound),
            "printerYellow": Double(PrinterProfile.filterRange.upperBound),
            "printerPreflash": Double(Float(0.1)),
        ]
        let edgeOpts = try request(floatEdge).configured().1
        XCTAssertEqual(edgeOpts.printer?.magenta, Float(1.2))
        XCTAssertEqual(edgeOpts.printer?.yellow, Float(1.2))
        XCTAssertEqual(edgeOpts.printerPreflash, Float(0.1))
        XCTAssertThrowsError(try request(["printerEnabled": true, "printerMagenta": 1.25]).configured())
    }

    /// Each interlayer keeps its own reach, as the Mac app's edit does; a pair left unset follows
    /// Separation.
    func testPairReachesOverrideSeparationOneAtATime() throws {
        XCTAssertEqual(try request(["couplerReach": 2]).configured().1.couplerGapReachScales, [2, 2])
        XCTAssertEqual(try request(["couplerReach": 2, "couplerRedGreen": 0.5])
            .configured().1.couplerGapReachScales, [0.5, 2])
        XCTAssertEqual(try request(["couplerGreenBlue": 3]).configured().1.couplerGapReachScales,
                       [1, 3])
        XCTAssertThrowsError(try request(["couplerRedGreen": 4]).configured())
    }

    func testViewingChoicesUseMediumAndNegativeViewingCannotLeakIntoPaper() throws {
        XCTAssertEqual(try request(["printLight": "tungsten"]).configured().1.printViewingKelvin, 2856)
        XCTAssertThrowsError(try request(["printLight": "tungsten"], medium: "screen").configured())
        XCTAssertEqual(try request(["negativeViewing": "scanner"], medium: "negative").configured().1.negativeViewing, .scanner)
        XCTAssertNil(try request(["negativeViewing": "scanner"], medium: "ektacolor-edge").configured().1.negativeViewing)
    }

    func testHalationCurveAndReturnHaveDistinctNeutralAndOverrideStates() throws {
        XCTAssertNil(try request([:]).configured().1.halationReturnRatio)
        let zero = try request(["halationReturn": 0]).configured().1
        XCTAssertEqual(zero.halationReturnRatio, 0)
        let values: [Double] = [0, 0.2, 0.3, 0, -0.2, 0.5, 1]
        let options = try request(["halationSpectrum": values]).configured().1
        XCTAssertEqual(options.halationReturnGain, HalationSpectrum.resampled(values.map(Float.init)))
        XCTAssertThrowsError(try request(["halationSpectrum": [1, 2]]).configured())
    }

    func testPushAcceptsOnlyListedConditions() throws {
        var definition = try XCTUnwrap(FilmStock.presetDefinitions["example-negative-400"])
        let stock = try definition.validated().stock
        definition.development = .init(FilmDevelopmentProfile(
            developer: "synthetic fixture", temperatureC: 20, agitation: "test",
            source: "synthetic regression", sourcePage: 1,
            conditions: [.init(stops: 1, label: "Push 1", timeMinutes: 10, basis: .measured,
                               curves: stock.curves)]))
        XCTAssertEqual(try request(["push": 1], definition: definition).configured().1.developmentEV, 1)
        XCTAssertThrowsError(try request(["push": 0.5], definition: definition).configured())
        XCTAssertThrowsError(try request(["push": 1], stock: "example-negative-400").configured())
    }

    func testShutterUsesOnlyTheStocksStatedChoices() throws {
        let definition = try XCTUnwrap(FilmStock.presetDefinitions["hp5plus400"])
        let stock = try definition.validated().stock
        let seconds = try XCTUnwrap(EditorControlCatalogue.shutterTimes(for: stock).first)
        XCTAssertEqual(try request(["shutter": String(Int(seconds))], stock: "hp5plus400").configured().1.shutterSeconds, Float(seconds))
        XCTAssertNil(try request(["shutter": "off"], stock: "hp5plus400").configured().1.shutterSeconds)
        XCTAssertThrowsError(try request(["shutter": "123456"], stock: "hp5plus400").configured())
    }
    func testLensStackMatchesNativeResolutionAndMetering() throws {
        let ids = ["w85b", "blackpromist-1/2", "w81a", "fog-1"]
        let options = try request([:], filters: ids, metering: "filmSpeed").configured().1
        let fitted = EditorLensFilters.resolve(ids)
        XCTAssertEqual(options.lensFilters, LensFilterStack(fitted.absorbing, compensation: .filmSpeed))
        XCTAssertEqual(options.diffusionFilter, fitted.diffusion)
        XCTAssertEqual(fitted.unusedDiffusion, ["fog-1"])
        XCTAssertEqual(fitted.absorbing.map(\.id), ["w85b", "w81a"])
        XCTAssertThrowsError(try request([:], filters: ["missing"]).configured())
        XCTAssertThrowsError(try request([:], metering: "missing").configured())
        XCTAssertTrue(try request([:], filters: []).configured().1.lensFilters.isEmpty)
    }

}
