import XCTest
import CFotufilmHost
@testable import FotufilmHost
import FotufilmCore

final class HostPrintTimingTests: XCTestCase {
    private func makeService() throws -> (HostService, OpaquePointer) {
        var error: UnsafeMutablePointer<CChar>?
        guard let engine = fotufilm_engine_create(&error) else {
            defer { fotufilm_free(error) }
            throw XCTSkip(error.map { String(cString: $0) } ?? "no engine")
        }
        let service = Unmanaged<HostEngine>.fromOpaque(UnsafeRawPointer(engine))
            .takeUnretainedValue().service
        return (service, engine)
    }

    private func call(_ service: HostService, _ method: String, _ params: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: params)
        let answer = try service.call(method, params: data, payload: nil)
        return try JSONSerialization.jsonObject(with: answer.json) as? [String: Any] ?? [:]
    }

    /// Graded linear Rec.2020 test frame with a cool tint across shadows to highlights.
    private func makeScene(width: Int = 32, height: Int = 32,
                           tint: SIMD3<Float> = SIMD3(0.72, 1.0, 1.44)) -> [Float] {
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let u = Float(x) / Float(width - 1)
                let stop = -3.0 + u * 5.47
                let v = 0.18 * exp2(stop)
                let i = (y * width + x) * 4
                rgba[i] = v * tint.x
                rgba[i + 1] = v * tint.y
                rgba[i + 2] = v * tint.z
            }
        }
        return rgba
    }

    func testAutoPrintExposureAndBalancePrintNeutralRPCs() throws {
        let (service, raw) = try makeService()
        defer { fotufilm_engine_destroy(raw) }
        let handle = service.register(HostImage(rgba: makeScene(), width: 32, height: 32, contentHeadroom: 1))

        // 1. Print auto-exposure on -2 EV underexposed Graded Print leaves film EV untouched
        //    and returns positive screenExposure.
        let autoAnswer = try call(service, "autoPrintExposure", [
            "handle": handle,
            "edit": [
                "stock": "example-negative-400",
                "medium": "screen",
                "digitalReference": "graded-print",
                "params": ["ev": -2.0],
                "profile": [:],
            ] as [String: Any],
        ])
        let autoProfile = try XCTUnwrap(autoAnswer["profile"] as? [String: Any])
        let screenExposure = try XCTUnwrap(autoProfile["screenExposure"] as? Double)
        XCTAssertGreaterThan(screenExposure, 1.4)
        XCTAssertLessThan(screenExposure, 2.8)

        // 2. Eyedropper print colour balance on the cool-tinted center patch solves negative
        //    screenCyan, zero screenMagenta, and positive screenYellow.
        let renderReq: [String: Any] = [
            "handle": handle,
            "maxEdge": 64,
            "edit": [
                "stock": "example-negative-400",
                "medium": "screen",
                "digitalReference": "reference-exposure",
                "params": [:],
                "profile": [:],
            ] as [String: Any],
            "profileRequest": [
                "medium": "screen",
                "controls": ["digitalReference": "reference-exposure"],
            ] as [String: Any],
        ]
        let balAnswer = try call(service, "balancePrintNeutral", [
            "render": renderReq,
            "point": [0.55, 0.5],
        ])
        let balProfile = try XCTUnwrap(balAnswer["profile"] as? [String: Any])
        XCTAssertLessThan(try XCTUnwrap(balProfile["screenCyan"] as? Double), 0)
        XCTAssertEqual(try XCTUnwrap(balProfile["screenMagenta"] as? Double), 0, accuracy: 1e-6)
        XCTAssertGreaterThan(try XCTUnwrap(balProfile["screenYellow"] as? Double), 0)

        // 3. Optical enlarger paper returns printerEnabled + printerExposure + M/Y filtration.
        let paperRender: [String: Any] = [
            "handle": handle,
            "maxEdge": 64,
            "edit": [
                "stock": "example-negative-400",
                "medium": "ektacolor-edge",
                "params": [:],
                "profile": [:],
            ] as [String: Any],
            "profileRequest": [
                "medium": "ektacolor-edge",
                "controls": [:],
            ] as [String: Any],
        ]
        let paperBal = try call(service, "balancePrintNeutral", [
            "render": paperRender,
            "point": [0.55, 0.5],
        ])
        let paperProfile = try XCTUnwrap(paperBal["profile"] as? [String: Any])
        XCTAssertEqual(paperProfile["printerEnabled"] as? Bool, true)
        XCTAssertNotNil(paperProfile["printerExposure"] as? Double)
        XCTAssertNotNil(paperProfile["printerMagenta"] as? Double)
        XCTAssertNotNil(paperProfile["printerYellow"] as? Double)
    }
}
