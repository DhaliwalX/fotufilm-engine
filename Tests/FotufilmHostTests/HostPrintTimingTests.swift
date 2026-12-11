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
        //    and returns a positive Print Exposure, the one control it sets on every medium.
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
        let printExposure = try XCTUnwrap(autoProfile["printExposure"] as? Double)
        XCTAssertGreaterThan(printExposure, 1.4)
        XCTAssertLessThan(printExposure, 2.8)
        XCTAssertEqual(Array(autoProfile.keys), ["printExposure"])

        // On an enlarged paper it is the same control in the same sense, and the Simulated
        // Printer is not switched on to carry it.
        let paperAuto = try call(service, "autoPrintExposure", [
            "handle": handle,
            "edit": [
                "stock": "example-negative-400",
                "medium": "ektacolor-edge",
                "params": ["ev": -2.0],
                "profile": [:],
            ] as [String: Any],
        ])
        let paperAutoProfile = try XCTUnwrap(paperAuto["profile"] as? [String: Any])
        XCTAssertGreaterThan(try XCTUnwrap(paperAutoProfile["printExposure"] as? Double), 0.5)
        XCTAssertEqual(Array(paperAutoProfile.keys), ["printExposure"])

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

        // 4. Strong magenta cast pushing enlarger magenta filter to its Float(1.2) ceiling must
        //    serialize strictly within 0...1.2 and render cleanly without "Magenta Filter is outside its supported range."
        let magentaHandle = service.register(HostImage(
            rgba: makeScene(tint: SIMD3(1.20, 0.65, 1.20)), width: 32, height: 32, contentHeadroom: 1))
        let extremePaperRender: [String: Any] = [
            "handle": magentaHandle,
            "maxEdge": 64,
            "edit": [
                "stock": "example-negative-400",
                "medium": "ektacolor-edge",
                "params": [:],
                "profile": [
                    "printerEnabled": true,
                    "printerMagenta": 0.90,
                ] as [String: Any],
            ] as [String: Any],
            "profileRequest": [
                "medium": "ektacolor-edge",
                "controls": [
                    "printerEnabled": true,
                    "printerMagenta": 0.90,
                ] as [String: Any],
            ] as [String: Any],
        ]
        let extremeBal = try call(service, "balancePrintNeutral", [
            "render": extremePaperRender,
            "point": [0.55, 0.5],
        ])
        let extremeProfile = try XCTUnwrap(extremeBal["profile"] as? [String: Any])
        let solvedMagenta = try XCTUnwrap(extremeProfile["printerMagenta"] as? Double)
        let solvedYellow = try XCTUnwrap(extremeProfile["printerYellow"] as? Double)
        XCTAssertLessThanOrEqual(solvedMagenta, 1.2)
        XCTAssertGreaterThanOrEqual(solvedMagenta, 0.0)
        XCTAssertLessThanOrEqual(solvedYellow, 1.2)
        XCTAssertGreaterThanOrEqual(solvedYellow, 0.0)

        // Re-rendering with the returned profile (and after switching to optical paper carrying
        // Digital Reference CMY + enlarger filter values) must succeed with zero range error.
        var mergedProfile = balProfile
        for (k, v) in extremeProfile { mergedProfile[k] = v }
        let switchRender: [String: Any] = [
            "handle": magentaHandle,
            "maxEdge": 64,
            "edit": [
                "stock": "example-negative-400",
                "medium": "ektacolor-edge",
                "params": [:],
                "profile": mergedProfile,
            ] as [String: Any],
            "profileRequest": [
                "medium": "ektacolor-edge",
                "controls": extremeProfile,
            ] as [String: Any],
        ]
        _ = try call(service, "render", switchRender)
    }
}
