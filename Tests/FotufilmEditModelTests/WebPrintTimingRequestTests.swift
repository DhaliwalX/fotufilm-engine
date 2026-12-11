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
        // Every medium answers the print's own colour, in the same sense: a blue print takes
        // yellow and gives up cyan, green held.
        func assertCoolCorrected(_ result: WebPrintBalanceRequest.Result, _ medium: String) {
            XCTAssertLessThan(result.printCyan, 0, medium)
            XCTAssertEqual(result.printMagenta, 0, accuracy: 1e-4, medium)
            XCTAssertGreaterThan(result.printYellow, 0, medium)
        }
        assertCoolCorrected(screenRes, "screen")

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
        assertCoolCorrected(labRes, "lab-scan")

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
        assertCoolCorrected(paperRes, "ektacolor-edge")
        // Nothing about the medium's own controls comes back: no printer to switch on.
        let paperKeys = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try WebRenderRequest.prepare(paperReq)) as? [String: Any])
        XCTAssertEqual(Set(paperKeys.keys), ["printCyan", "printMagenta", "printYellow", "limited"])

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
        assertCoolCorrected(cineRes, "vision-2383")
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
        XCTAssertGreaterThan(screenRes.printExposure, 1.4)

        // Asked again with the print exposure it answered, it answers the same print.
        let settledReq = try JSONSerialization.data(withJSONObject: [
            "kind": "print-auto-exposure",
            "stock": stock,
            "medium": "screen",
            "digitalReference": "graded-print",
            "exposureEV": -2.0,
            "controls": ["printExposure": screenRes.printExposure],
            "regionStops": stops,
        ] as [String: Any])
        let settledRes = try JSONDecoder().decode(
            WebPrintAutoExposureRequest.Result.self,
            from: try WebRenderRequest.prepare(settledReq))
        XCTAssertEqual(settledRes.printExposure, screenRes.printExposure, accuracy: 0.03)

        // An enlarged paper answers the same control, in the same sense: a thin negative prints
        // lighter. Nothing about a simulated printer comes back to be switched on.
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
        XCTAssertGreaterThan(paperRes.printExposure, 0.5)
        let paperKeys = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try WebRenderRequest.prepare(paperReq)) as? [String: Any])
        XCTAssertEqual(Set(paperKeys.keys), ["printExposure", "limited"])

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
        XCTAssertGreaterThan(monoRes.printExposure, 1.0)
    }

    func testPrintTimingRequestsHandleGradeLabScanRegionStopsAndScannedNegative() throws {
        let stock = try stockJSON("example-negative-400")
        let stops: [Float] = (0..<64).map { -3.0 + Float($0) * (5.47 / 63.0) }

        // 1. Lab Scan balance accepts neutral regionStops to populate per-frame metering.
        let labReq = try JSONSerialization.data(withJSONObject: [
            "kind": "print-balance",
            "stock": stock,
            "medium": "lab-scan",
            "exposureEV": -1.0,
            "regionStops": stops,
            "sampledRGB": [0.14, 0.20, 0.29],
        ] as [String: Any])
        let labRes = try JSONDecoder().decode(
            WebPrintBalanceRequest.Result.self,
            from: try WebRenderRequest.prepare(labReq))
        XCTAssertLessThan(labRes.printCyan, 0)
        XCTAssertEqual(labRes.printMagenta, 0, accuracy: 1e-4)
        XCTAssertGreaterThan(labRes.printYellow, 0)

        // 2. Balance with active grade in params/gradeSpace inverts the grade cleanly.
        let grade = ColorGrade(
            midtones: .init(balanceX: 0.3, balanceY: -0.2, level: 0.25),
            blackPoint: 0.04,
            whitePoint: 0.94)
        let neutralGraded = grade.apply(SIMD3(0.22, 0.22, 0.22), in: .encoded)
        let gradedReq = try JSONSerialization.data(withJSONObject: [
            "kind": "print-balance",
            "stock": stock,
            "medium": "screen",
            "digitalReference": "graded-print",
            "gradeSpace": true,
            "params": [
                "gradeMidtonesWarmth": 0.3,
                "gradeMidtonesTint": -0.2,
                "gradeMidtonesLevel": 0.25,
                "blackPoint": 0.04,
                "whitePoint": 0.94,
            ],
            "sampledRGB": [neutralGraded.x, neutralGraded.y, neutralGraded.z],
        ] as [String: Any])
        let gradedRes = try JSONDecoder().decode(
            WebPrintBalanceRequest.Result.self,
            from: try WebRenderRequest.prepare(gradedReq))
        // A hundredth of the screen's key, as before, is 0.3 CC.
        XCTAssertEqual(gradedRes.printCyan, 0, accuracy: 0.3)
        XCTAssertEqual(gradedRes.printYellow, 0, accuracy: 0.3)

        // 3. A scanned negative's request prints through NegativeScanPrint.printing and answers
        // the print exposure that, with the scan's own exposure, makes the solved print.
        let darkLumas = (0..<64).map { Float(0.01 + 0.08 * Float($0) / 63.0) }
        func solveScan(ev: Double, printExposure: Double = 0) throws -> Double {
            let scanReq = try JSONSerialization.data(withJSONObject: [
                "kind": "print-auto-exposure",
                "stock": stock,
                "medium": "screen",
                "digitalReference": "auto-levels",
                "params": ["ev": ev, "highlights": -0.2, "shadows": 0.2],
                "controls": ["printExposure": printExposure],
                "negative": [
                    "border": [0.90, 0.55, 0.28],
                    "denseEnd": [0.025, 0.015, 0.008],
                    "light": ["ev": ev, "temperature": 6500, "tint": 0],
                ],
                "printLuminances": darkLumas,
            ] as [String: Any])
            let scanRes = try JSONDecoder().decode(
                WebPrintAutoExposureRequest.Result.self,
                from: try WebRenderRequest.prepare(scanReq))
            return scanRes.printExposure
        }
        let scanEV0 = try solveScan(ev: 0)
        XCTAssertGreaterThan(scanEV0, 0.8,
                             "Dark scanned negative on Auto Levels must lift Print Exposure")
        // The scan's own exposure is not the print's: the same luminances metered with it half
        // a stop up ask for the same step of print exposure.
        let scanEVPlusHalf = try solveScan(ev: 0.5)
        XCTAssertEqual(scanEVPlusHalf, scanEV0, accuracy: 0.05)
        // The answer is the whole print exposure, not a step from the one in force. The same
        // print, half a stop down on the scan's exposure or on the print's own, is timed to
        // the same print: the print's own exposure answers the half stop it already holds less.
        XCTAssertEqual(try solveScan(ev: 0, printExposure: -0.5),
                       try solveScan(ev: -0.5) - 0.5, accuracy: 0.02)
        XCTAssertLessThan(try solveScan(ev: 0, printExposure: -0.5), scanEV0)
    }

    func testScannedNegativeEyedropperWithWarmthAndTintRePrintsStrictlyNeutral() throws {
        // End-to-end verification using real `NegativeScanPrint.printing` with strong warmth and
        // tint set (which folds non-zero luma-normalized magenta into `printedOptions.screenCMY`):
        // solve -> mapScannedColourSolution -> re-run NegativeScanPrint.printing -> render -> verify
        // R == G == B (no green/magenta cast) and repeat-pick idempotency.
        let def = try XCTUnwrap(FilmStock.presetDefinitions["example-negative-400"])
        let stock = try NegativeScanPrint.film(def.stock)
        let border = SIMD3<Float>(0.90, 0.55, 0.28)
        let denseEnd = SIMD3<Float>(0.025, 0.015, 0.008)
        let balance = WebNativeEdit.Negative().balance(
            stock: stock, border: border, denseEnd: denseEnd,
            average: nil, midtone: nil, source: nil, flare: .zero)
        let reading = try NegativeScanPrint.Reading(
            stock: stock, border: border, balance: balance, flare: .zero, holder: nil)

        for paper in [PrintPaper.screen, PrintPaper.labScan] {
            var edit = FotufilmEngine.Options()
            edit.paper = paper
            edit.digitalReference = .autoLevels
            edit.whiteBalance = WhiteBalance(kelvin: 4600, tint: 0.02)
            edit.exposureEV = -0.5
            edit.highlights = -0.2
            edit.shadows = 0.25
            edit.grainScale = 0
            edit.halationScale = 0
            edit.flareScale = 0
            edit.localTone = false

            let printedBefore = reading.printing(edit, stock: stock)
            // Build a uniform tinted scan patch (midtone density with a cool cast).
            let side = 16
            let scanRGB = SIMD3<Float>(0.15, 0.12, 0.075)
            let scanBuf = ImageBuffer(
                width: side, height: side,
                planes: (0..<3).map { [Float](repeating: scanRGB[$0], count: side * side) })
            let mid = (side / 2) * side + (side / 2)

            let outBefore = try FotufilmEngine(stock: stock, options: printedBefore)
                .processChecked(linearRGB: scanBuf)
            let sampledBefore = SIMD3(outBefore.planes[0][mid], outBefore.planes[1][mid],
                                      outBefore.planes[2][mid])

            let rawSol = try PrintTiming.balanceNeutral(
                sampledRGB: sampledBefore, stock: stock, options: printedBefore)
            let mappedSol = PrintTiming.mapScannedColourSolution(
                rawSol, editOptions: edit, printedOptions: printedBefore)
            let mappedCMY = try XCTUnwrap(mappedSol.screenCMY)
            XCTAssertEqual(mappedCMY.y, edit.screenCMY.y, accuracy: 1e-5,
                           "User edit magenta must stay anchored (\(paper.id))")

            var balancedEdit = edit
            balancedEdit.screenCMY = mappedCMY
            let printedAfter = reading.printing(balancedEdit, stock: stock)
            let outAfter = try FotufilmEngine(stock: stock, options: printedAfter)
                .processChecked(linearRGB: scanBuf)
            let after = SIMD3(outAfter.planes[0][mid], outAfter.planes[1][mid],
                              outAfter.planes[2][mid])
            XCTAssertEqual(after.x, after.y, accuracy: 0.008,
                           "Re-printed scan with warmth+tint must be neutral R==G (\(paper.id))")
            XCTAssertEqual(after.z, after.y, accuracy: 0.008,
                           "Re-printed scan with warmth+tint must be neutral B==G (\(paper.id))")

            // Repeat pick on the re-printed scan must stay idempotent.
            let repeatRaw = try PrintTiming.balanceNeutral(
                sampledRGB: after, stock: stock, options: printedAfter)
            let repeatMapped = PrintTiming.mapScannedColourSolution(
                repeatRaw, editOptions: balancedEdit, printedOptions: printedAfter)
            let repeatCMY = try XCTUnwrap(repeatMapped.screenCMY)
            XCTAssertEqual(repeatCMY.x, mappedCMY.x, accuracy: 0.012, "Repeat scan pick idempotent (\(paper.id))")
            XCTAssertEqual(repeatCMY.y, mappedCMY.y, accuracy: 1e-5, "Repeat scan pick idempotent (\(paper.id))")
            XCTAssertEqual(repeatCMY.z, mappedCMY.z, accuracy: 0.012, "Repeat scan pick idempotent (\(paper.id))")
        }
    }
}
