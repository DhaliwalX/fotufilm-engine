import XCTest
import FotufilmCore
@testable import FotufilmEditModel

final class WebPrintTimingRequestTests: XCTestCase {
    private func stockJSON(_ id: String) throws -> Any {
        let definition = try XCTUnwrap(FilmStock.presetDefinitions[id])
        return try JSONSerialization.jsonObject(with: JSONEncoder().encode(definition))
    }

    func testPrintBalanceRequestSolvesAllFourMedia() throws {
        let stock = try stockJSON("example-negative-400")
        let coolSample: [Float] = [0.14, 0.20, 0.29]

        // 1. Digital Reference
        let screenReq = try JSONSerialization.data(withJSONObject: [
            "kind": "print-balance",
            "stock": stock,
            "medium": "screen",
            "digitalReference": "reference-exposure",
            "sampledRGB": coolSample,
        ] as [String: Any])
        let screenRes = try JSONDecoder().decode(
            WebPrintBalanceRequest.Result.self,
            from: try WebRenderRequest.prepare(screenReq))
        XCTAssertLessThan(try XCTUnwrap(screenRes.screenCyan), 0)
        XCTAssertEqual(try XCTUnwrap(screenRes.screenMagenta), 0, accuracy: 1e-6)
        XCTAssertGreaterThan(try XCTUnwrap(screenRes.screenYellow), 0)

        // 2. Lab Scan
        let labReq = try JSONSerialization.data(withJSONObject: [
            "kind": "print-balance",
            "stock": stock,
            "medium": "lab-scan",
            "sampledRGB": coolSample,
        ] as [String: Any])
        let labRes = try JSONDecoder().decode(
            WebPrintBalanceRequest.Result.self,
            from: try WebRenderRequest.prepare(labReq))
        XCTAssertLessThan(try XCTUnwrap(labRes.screenCyan), 0)
        XCTAssertEqual(try XCTUnwrap(labRes.screenMagenta), 0, accuracy: 1e-6)
        XCTAssertGreaterThan(try XCTUnwrap(labRes.screenYellow), 0)

        // 3. Optical enlarger paper
        let paperReq = try JSONSerialization.data(withJSONObject: [
            "kind": "print-balance",
            "stock": stock,
            "medium": "ektacolor-edge",
            "sampledRGB": coolSample,
        ] as [String: Any])
        let paperRes = try JSONDecoder().decode(
            WebPrintBalanceRequest.Result.self,
            from: try WebRenderRequest.prepare(paperReq))
        XCTAssertEqual(paperRes.printerEnabled, true)
        XCTAssertNotNil(paperRes.printerExposure)
        XCTAssertNotNil(paperRes.printerMagenta)
        XCTAssertNotNil(paperRes.printerYellow)

        // 4. Cinema release print
        let cineReq = try JSONSerialization.data(withJSONObject: [
            "kind": "print-balance",
            "stock": stock,
            "medium": "vision-2383",
            "sampledRGB": coolSample,
        ] as [String: Any])
        let cineRes = try JSONDecoder().decode(
            WebPrintBalanceRequest.Result.self,
            from: try WebRenderRequest.prepare(cineReq))
        XCTAssertEqual(try XCTUnwrap(cineRes.printerGreen), 25, accuracy: 1e-4)
        XCTAssertNotNil(cineRes.printerRed)
        XCTAssertNotNil(cineRes.printerBlue)
    }

    func testPrintAutoExposureRequestRecoversUnderexposedPrintWithoutChangingFilmEV() throws {
        let stock = try stockJSON("example-negative-400")
        let stops: [Float] = (0..<64).map { -3.0 + Float($0) * (5.47 / 63.0) }

        let screenReq = try JSONSerialization.data(withJSONObject: [
            "kind": "print-auto-exposure",
            "stock": stock,
            "medium": "screen",
            "digitalReference": "graded-print",
            "exposureEV": -2.0,
            "regionStops": stops,
        ] as [String: Any])
        let screenRes = try JSONDecoder().decode(
            WebPrintAutoExposureRequest.Result.self,
            from: try WebRenderRequest.prepare(screenReq))
        XCTAssertGreaterThan(try XCTUnwrap(screenRes.screenExposure), 1.4)

        // Enlarger paper
        let paperReq = try JSONSerialization.data(withJSONObject: [
            "kind": "print-auto-exposure",
            "stock": stock,
            "medium": "ektacolor-edge",
            "exposureEV": -2.0,
            "regionStops": stops,
        ] as [String: Any])
        let paperRes = try JSONDecoder().decode(
            WebPrintAutoExposureRequest.Result.self,
            from: try WebRenderRequest.prepare(paperReq))
        XCTAssertEqual(paperRes.printerEnabled, true)
        XCTAssertLessThan(try XCTUnwrap(paperRes.printerExposure), -0.5)

        // Monochrome rejects colour balance but allows print auto-exposure
        let mono = try stockJSON("example-monochrome-100")
        let monoBalance = try JSONSerialization.data(withJSONObject: [
            "kind": "print-balance",
            "stock": mono,
            "medium": "screen",
            "sampledRGB": [0.2, 0.25, 0.3],
        ] as [String: Any])
        XCTAssertThrowsError(try WebRenderRequest.prepare(monoBalance))

        let monoAuto = try JSONSerialization.data(withJSONObject: [
            "kind": "print-auto-exposure",
            "stock": mono,
            "medium": "screen",
            "digitalReference": "graded-print",
            "exposureEV": -2.0,
            "regionStops": stops,
        ] as [String: Any])
        let monoRes = try JSONDecoder().decode(
            WebPrintAutoExposureRequest.Result.self,
            from: try WebRenderRequest.prepare(monoAuto))
        XCTAssertGreaterThan(try XCTUnwrap(monoRes.screenExposure), 1.0)
    }
}
