import XCTest
import FotufilmCore
@testable import FotufilmEditModel

final class WebNegativeVogelRequestTests: XCTestCase {
    private func definition(_ id: String) throws -> Any {
        try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(XCTUnwrap(FilmStock.presetDefinitions[id]))
        )
    }

    private func plan(stock id: String = "gold200",
                      medium: String = "screen",
                      border: [Float] = [0.4, 0.6, 0.2],
                      denseEnd: [Float]? = [1.1, 1.0, 0.9],
                      average: [Float]? = [0.55, 0.62, 0.48],
                      midtone: [Float]? = [0.52, 0.60, 0.46],
                      reading: Int? = 2,
                      crosstalk: Float? = 1.0,
                      light: [String: Double]? = nil,
                      controls: [String: Any] = [:],
                      extraNegative: [String: Any] = [:],
                      unmixedNeutral: [Float]? = nil) throws -> [String: Any] {
        var negative: [String: Any] = ["border": border]
        if let denseEnd { negative["denseEnd"] = denseEnd }
        if let average { negative["average"] = average }
        if let midtone { negative["midtone"] = midtone }
        if let reading { negative["reading"] = reading }
        if let crosstalk { negative["crosstalk"] = crosstalk }
        if let light { negative["light"] = light }
        for (k, v) in extraNegative { negative[k] = v }
        var body: [String: Any] = [
            "kind": "negative-vogel",
            "stock": try definition(id),
            "width": 64,
            "height": 48,
            "medium": medium,
            "controls": controls,
            "negative": negative,
        ]
        if let unmixedNeutral { body["unmixedNeutral"] = unmixedNeutral }
        let data = try JSONSerialization.data(withJSONObject: body)
        let out = try WebRenderRequest.prepare(data)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: out) as? [String: Any])
    }

    func testColorNegativeReading2ProducesNonlinearPlanAcrossMedia() throws {
        // Screen (Digital Reference)
        let screenPlan = try plan(
            stock: "gold200",
            medium: "screen",
            light: ["ev": 0.25, "temperature": 5800]
        )
        XCTAssertEqual(screenPlan["paper"] as? String, "screen")
        XCTAssertEqual(screenPlan["isMonochrome"] as? Bool, false)
        XCTAssertEqual(screenPlan["isCineonLog"] as? Bool, false)
        XCTAssertEqual(screenPlan["useNonlinearSpectral"] as? Bool, true)
        XCTAssertEqual((screenPlan["customResponse"] as? [Any])?.count, 243)
        // Own-diagonal separation-0 matrix is passed alongside nonlinear response for exact GPU/CPU parity.
        XCTAssertEqual((screenPlan["customUnmix"] as? [Any])?.count, 9)
        XCTAssertEqual((screenPlan["neutral"] as? [Any])?.count, 3)
        XCTAssertEqual((screenPlan["dyePeaks"] as? [Any])?.count, 3)
        XCTAssertEqual(screenPlan["digitalReferenceStyle"] as? Int, 3) // Auto Levels
        XCTAssertEqual(screenPlan["printToneMode"] as? Int, 1)        // Lab-Grade Digital Reference v2
        XCTAssertEqual(screenPlan["deliveryIntent"] as? Int, 1)       // Stage 2 SDRBounded
        XCTAssertEqual(screenPlan["printExposureEV"] as? Double, 0)
        XCTAssertEqual(screenPlan["printUserTrimEV"] as? Double ?? 0, 0.25, accuracy: 1e-4)
        XCTAssertEqual(screenPlan["digitalHasExternalAuto"] as? Bool, false)
        XCTAssertNil(screenPlan["autoCrossoverSlopeStrength"])
        XCTAssertNil(screenPlan["autoCrossoverCastStrength"])
        XCTAssertGreaterThan(screenPlan["digitalBaseRead"] as? Double ?? 0, 0.05)

        // Picked neutral on reading 2 retains PrintTone v2 exposure without print-stage crossover overrides
        let pickedPlan = try plan(
            stock: "gold200",
            medium: "screen",
            extraNegative: ["neutral": [0.18, 0.14, 0.09]]
        )
        XCTAssertEqual(pickedPlan["printToneMode"] as? Int, 1)
        XCTAssertNil(pickedPlan["autoCrossoverCastStrength"])
        XCTAssertNil(pickedPlan["autoCrossoverSlopeStrength"])

        // Lab Scan
        let labPlan = try plan(stock: "gold200", medium: "lab-scan")
        XCTAssertEqual(labPlan["paper"] as? String, "lab-scan")
        XCTAssertEqual((labPlan["labScanScale"] as? [Any])?.count, 3)
        XCTAssertEqual((labPlan["labScanShift"] as? [Any])?.count, 3)
        XCTAssertEqual(labPlan["printExposureEV"] as? Double, 0)

        // Optical RA-4 Paper (enlarger printer profile enabled by NegativeScanPrint)
        let ra4Plan = try plan(stock: "gold200", medium: "ektacolor-edge")
        XCTAssertEqual(ra4Plan["paper"] as? String, "ektacolor-edge")
        XCTAssertEqual(ra4Plan["printerProfileEnabled"] as? Bool, true)
        XCTAssertEqual(ra4Plan["digitalReferenceStyle"] as? Int, 0)

        // Cinema print film
        let cinePlan = try plan(stock: "vision500t", medium: "vision-2383")
        XCTAssertEqual(cinePlan["paper"] as? String, "vision-2383")
        XCTAssertEqual((cinePlan["printerLights"] as? [Any])?.count, 3)

        // Cineon Log
        let logPlan = try plan(stock: "gold200", medium: "cineon-log")
        XCTAssertEqual(logPlan["isCineonLog"] as? Bool, true)
        XCTAssertEqual(logPlan["digitalReferenceStyle"] as? Int, 4)

        // Fallback medium ("negative") routes EV/WB into printFinishGains
        let negPlan = try plan(
            stock: "gold200",
            medium: "negative",
            light: ["ev": 1.0, "temperature": 6504]
        )
        XCTAssertEqual(negPlan["negativeViewingMode"] as? Int, 1)
        let gains = try XCTUnwrap(negPlan["printFinishGains"] as? [Double])
        XCTAssertEqual(gains.count, 3)
        XCTAssertEqual(gains[1], 2.0, accuracy: 0.01)
    }

    func testUnmixedNeutralRefinesBalanceTable() throws {
        let initial = try plan(stock: "gold200", medium: "screen")
        let refined = try plan(
            stock: "gold200",
            medium: "screen",
            unmixedNeutral: [0.65, 0.72, 0.58]
        )
        let lutInitial = try XCTUnwrap(initial["balanceLut"] as? [Double])
        let lutRefined = try XCTUnwrap(refined["balanceLut"] as? [Double])
        XCTAssertEqual(lutInitial.count, 195)
        XCTAssertEqual(lutRefined.count, 195)
        // A shifted nonlinear analytical neutral must produce a distinct balance curve.
        let maxDiff = zip(lutInitial, lutRefined).map { abs($0 - $1) }.max() ?? 0
        XCTAssertGreaterThan(maxDiff, 1e-3)
    }

    func testReading1LinearAndMonochromePlans() throws {
        // Reading 1 uses 3x3 linear GPU unmix rather than 33^3 nonlinear LUT.
        let linearPlan = try plan(
            stock: "gold200",
            medium: "screen",
            average: nil,
            midtone: nil,
            reading: 1,
            crosstalk: 0.5
        )
        XCTAssertEqual(linearPlan["useNonlinearSpectral"] as? Bool, false)
        XCTAssertNil(linearPlan["customResponse"])
        XCTAssertEqual((linearPlan["customUnmix"] as? [Any])?.count, 9)

        // Monochrome negative uses mono unmix and VC filtration on paper.
        let monoPlan = try plan(stock: "hp5plus400", medium: "ektacolor-edge")
        XCTAssertEqual(monoPlan["isMonochrome"] as? Bool, true)
        XCTAssertEqual(monoPlan["useNonlinearSpectral"] as? Bool, false)
        XCTAssertNil(monoPlan["customResponse"])
        XCTAssertNil(monoPlan["customUnmix"])
        XCTAssertEqual(monoPlan["dyePeaks"] as? [Double], [1, 1, 1])
    }
}
