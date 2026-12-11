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

        // 2. Eyedropper print colour balance on the cool-tinted center patch answers the print's
        //    own colour: less cyan, green held, more yellow.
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
        XCTAssertLessThan(try XCTUnwrap(balProfile["printCyan"] as? Double), 0)
        XCTAssertEqual(try XCTUnwrap(balProfile["printMagenta"] as? Double), 0, accuracy: 1e-4)
        XCTAssertGreaterThan(try XCTUnwrap(balProfile["printYellow"] as? Double), 0)

        // 3. Optical enlarger paper answers the same control in the same sense, and nothing about
        //    the printer it is carried on.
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
        XCTAssertEqual(Set(paperProfile.keys), ["printCyan", "printMagenta", "printYellow"])
        XCTAssertLessThan(try XCTUnwrap(paperProfile["printCyan"] as? Double), 0)
        XCTAssertGreaterThan(try XCTUnwrap(paperProfile["printYellow"] as? Double), 0)

        // 4. A strong magenta cast on a printer already heavy in magenta answers Print Colour
        //    within its range, and the print renders with it without a range error.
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
        for key in ["printCyan", "printMagenta", "printYellow"] {
            let cc = try XCTUnwrap(extremeProfile[key] as? Double, key)
            XCTAssertLessThanOrEqual(cc, 30, key)
            XCTAssertGreaterThanOrEqual(cc, -30, key)
        }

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
