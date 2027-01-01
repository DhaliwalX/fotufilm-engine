@testable import FotufilmCore
import XCTest

/// The colour spaces stills are exported in.
final class StillColorSpaceTests: XCTestCase {
    func testGreysStayGreyAndKeepTheirLight() {
        for space in StillColorSpace.allCases {
            for grey: Float in [0, 0.001, 0.02, 0.18, 0.5, 1] {
                let signal = space.signal(displayP3: SIMD3(repeating: grey))
                XCTAssertEqual(signal.max(), signal.min(), accuracy: 1e-4, space.name)
                XCTAssertEqual(space.light(signal.x), grey, accuracy: 1e-4, space.name)
            }
        }
    }

    /// A colour a space cannot hold keeps its luminance, and no channel is left outside it.
    func testColoursOutsideTheSpaceAreBroughtInAtTheirLuminance() {
        let green = SIMD3<Float>(0.05, 0.6, 0.05)
        let lost = ColorScience.linearDisplayP3ToSRGB(green)
        XCTAssertLessThan(lost.min(), 0, "the colour is outside sRGB")
        let signal = StillColorSpace.sRGB.signal(displayP3: green)
        let light = SIMD3(ColorScience.srgbToLinear(signal.x), ColorScience.srgbToLinear(signal.y),
                          ColorScience.srgbToLinear(signal.z))
        let weights = SIMD3<Float>(0.212639, 0.715169, 0.072192)
        XCTAssertEqual((light * weights).sum(), (lost * weights).sum(), accuracy: 1e-4)
        XCTAssertGreaterThanOrEqual(light.min(), 0)
        XCTAssertGreaterThan(light.y, light.x * 5, "it stays green")
    }

    /// Dyes past Display P3, which arrive as negative channels, survive in ProPhoto RGB.
    func testProPhotoHoldsColoursPastDisplayP3() {
        let cyan = SIMD3<Float>(-0.1, 0.5, 0.6)
        let linear = StillColorSpace.proPhotoRGB.linear(displayP3: cyan)
        XCTAssertGreaterThan(linear.min(), 0)
        let signal = StillColorSpace.proPhotoRGB.signal(displayP3: cyan)
        XCTAssertNotEqual(signal.x, StillColorSpace.proPhotoRGB.signal(displayP3: SIMD3(0, 0.5, 0.6)).x, accuracy: 0.01)
    }

    func testProPhotoIsKeptTo16BitFiles() {
        XCTAssertEqual(StillColorSpace.proPhotoRGB.offered(deep: false), .displayP3)
        XCTAssertEqual(StillColorSpace.proPhotoRGB.offered(deep: true), .proPhotoRGB)
        XCTAssertEqual(StillColorSpace.adobeRGB.offered(deep: false), .adobeRGB)
    }
}
