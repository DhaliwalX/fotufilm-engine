import XCTest
@testable import FotufilmCore

final class AutoToneTests: XCTestCase {
    /// A neutral frame reads the same luma and peak at every percentile, so each fit is one sum.
    private func flat(encoded: Float) -> AutoTone.Estimate {
        let linear = pow((encoded + 0.055) / 1.055, 2.4)
        return AutoTone.estimate(displayLinearP3: ImageBuffer(width: 8, height: 8, fill: linear))
    }

    func testFitsOnAFlatFrame() {
        let estimate = flat(encoded: 0.5)
        XCTAssertEqual(estimate.exposureEV, 2.22 - (2.13 + 1.52) * 0.5, accuracy: 0.011)
        XCTAssertEqual(estimate.highlights, -0.49, accuracy: 0.011)
        XCTAssertEqual(estimate.shadows, 0.34, accuracy: 0.011)
    }

    func testDarkerFramesAskForMore() {
        XCTAssertGreaterThan(flat(encoded: 0.2).exposureEV, flat(encoded: 0.7).exposureEV)
        XCTAssertGreaterThan(flat(encoded: 0.2).shadows, flat(encoded: 0.7).shadows)
        XCTAssertLessThan(flat(encoded: 0.7).highlights, flat(encoded: 0.2).highlights)
    }

    func testFinishingControlsDoNotMoveTheEstimate() throws {
        guard HalideBackend.isAvailable else { throw XCTSkip("Halide not linked") }
        let width = 64, height = 32
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for i in 0..<(width * height) {
            for c in 0..<3 { rgba[i * 4 + c] = 0.002 + Float(i % width) / Float(width) }
        }
        func estimate(_ options: FotufilmEngine.Options) throws -> AutoTone.Estimate {
            try AutoTone.solve(linearRGBA: rgba, width: width, height: height,
                               stock: TestStocks.negative, options: options)
        }
        var finished = FotufilmEngine.Options()
        finished.highlightDetail = 1
        finished.shadowDetail = 1
        finished.grade.blackPoint = 0.2
        finished.grade.whitePoint = 0.7
        finished.screenExposureEV = 1
        finished.saturation = 1.5
        finished.vibrance = 0.5
        XCTAssertEqual(try estimate(finished), try estimate(FotufilmEngine.Options()))
    }

    func testProxyAveragesDownToTheAnalysisEdge() {
        let width = 2048, height = 4
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for i in 0..<(width * height) {
            for c in 0..<3 { rgba[i * 4 + c] = i % 2 == 0 ? 0.2 : 0.4 }
        }
        let proxy = AutoTone.proxy(linearRGBA: rgba, width: width, height: height)
        XCTAssertEqual(proxy.width, AutoTone.analysisEdge)
        XCTAssertEqual(proxy.height, 2)
        XCTAssertEqual(proxy.planes[0][0], 0.3, accuracy: 1e-6)
    }
}
