import XCTest
@testable import FotufilmCore
@testable import FotufilmImaging

final class RawCameraBrightnessTests: XCTestCase {
    /// A scene spanning from shadows to four stops over mid-grey, in arbitrary pixel order.
    private func scene() -> [Float] {
        (0..<4096).map { 0.003 * pow(2, Float(($0 * 2654435761) % 4096) / 4096 * 10) }
    }

    /// Canonical camera OOTF rendering matching `RawDecode.inverseCameraOOTF`:
    /// mid-grey 0.18 maps to 0.18 with system gamma `gamma` and smooth highlight shoulder.
    private func cameraRendering(of scene: [Float], stops: Float, gamma: Float = 1.30) -> [Float] {
        let m: Float = 0.18
        let k = (1 - m) / m
        return scene.map { light in
            let raised = max(light * pow(2, stops), 1e-6)
            let p = pow(raised / m, gamma)
            return p / (p + k)
        }
    }

    func testMeasuresPositiveNegativeAndHighDROStops() throws {
        let linear = scene()
        for stops: Float in [-0.55, 0.5, 0.88, 1.45, 2.1] {
            let camera = Array(cameraRendering(of: linear, stops: stops).reversed().dropFirst(96))
            let measured = try XCTUnwrap(RawDecode.cameraBrightnessEV(linear: linear, camera: camera))
            XCTAssertEqual(measured, stops, accuracy: 0.04, "Failed for \(stops) EV")
        }
    }

    func testMeasuresLowKeyAndHighKeyScenesWhereSinglePointMidGreyFails() throws {
        // Low-key scene: 95% of pixels below mid-grey (like dark night / moody interior).
        let dark = scene().map { $0 * 0.04 }
        let darkCam = cameraRendering(of: dark, stops: 0.90)
        let darkMeasured = try XCTUnwrap(RawDecode.cameraBrightnessEV(linear: dark, camera: darkCam))
        XCTAssertEqual(darkMeasured, 0.90, accuracy: 0.06)

        // High-key scene: bright studio / snow where almost every pixel sits above 0.25 display.
        let bright = scene().map { 0.14 + $0 * 0.6 }
        let brightCam = cameraRendering(of: bright, stops: 0.85)
        let brightMeasured = try XCTUnwrap(RawDecode.cameraBrightnessEV(linear: bright, camera: brightCam))
        XCTAssertEqual(brightMeasured, 0.85, accuracy: 0.06)
    }

    func testDistinguishesAlreadyRenderedLinearDNGFromConverterLinearPreview() throws {
        let linear = scene().map { min($0 * 0.2, 1.0) }
        // Non-Apple Linear DNG whose linear pixels match its embedded preview 1:1 -> 0 EV (do not blow out).
        let linearDNG = try XCTUnwrap(
            RawDecode.cameraBrightnessEV(linear: linear, camera: linear, isLinearDNG: true))
        XCTAssertEqual(linearDNG, 0, accuracy: 1e-5)
        // Bayer CFA RAW whose converter wrote an un-tone-mapped linear preview -> nil (not a camera render).
        XCTAssertNil(RawDecode.cameraBrightnessEV(linear: linear, camera: linear, isLinearDNG: false))
    }

    func testRefusesOutOfRangeOrDegeneratePreviews() {
        let linear = scene()
        XCTAssertNil(RawDecode.cameraBrightnessEV(linear: linear,
                                                  camera: cameraRendering(of: linear, stops: 4.0)))
        XCTAssertNil(RawDecode.cameraBrightnessEV(linear: linear,
                                                  camera: cameraRendering(of: linear, stops: -3.0)))
        XCTAssertNil(RawDecode.cameraBrightnessEV(linear: [0.18], camera: [0.36]))
    }

    func testDarkensOnlyASkyThatWouldPrintPale() {
        XCTAssertEqual(RawDecode.skyDarkening(stops: 0.4), 0)
        XCTAssertEqual(RawDecode.skyDarkening(stops: RawDecode.skyOverGrey), 0)
        XCTAssertEqual(RawDecode.skyDarkening(stops: 2.37), 1.12, accuracy: 1e-5)
        XCTAssertEqual(RawDecode.skyDarkening(stops: 6), RawDecode.skyDarkeningLimit)
        XCTAssertEqual(RawDecode.skyDarkening(stops: .nan), 0)

        // A brighter sky never ends up darker than a dimmer one.
        var last = -Float.infinity
        for step in 0...80 {
            let stops = Float(step) * 0.1
            let printed = stops - RawDecode.skyDarkening(stops: stops)
            XCTAssertGreaterThanOrEqual(printed, last - 1e-5)
            last = printed
        }
    }

    func testReadsTheSkyUnderItsMaskAlone() throws {
        let sky: Float = 0.18 * 4
        let light = [Float](repeating: 0.05, count: 800) + [Float](repeating: sky, count: 200)
        let mask = [Float](repeating: 0.1, count: 800) + [Float](repeating: 1, count: 200)
        XCTAssertEqual(try XCTUnwrap(RawDecode.skyStops(luminance: light, mask: mask)), 2, accuracy: 1e-5)

        // Next to no sky is none.
        let sliver = [Float](repeating: 0, count: 995) + [Float](repeating: 1, count: 5)
        XCTAssertNil(RawDecode.skyStops(luminance: light, mask: sliver))
        XCTAssertNil(RawDecode.skyStops(luminance: light, mask: []))
        XCTAssertNil(RawDecode.skyStops(luminance: [], mask: []))
    }

    func testStripsBlackLetterboxAndPillarboxBorders() {
        let w = 64, h = 64
        var rgba = [Float](repeating: 0, count: w * h * 4)
        // Fill center 48x40 with 0.25 grey, leaving 12-row black letterbox bars top & bottom
        // and 8-col black pillarbox bars left & right.
        for y in 12..<52 {
            for x in 8..<56 {
                let p = (y * w + x) * 4
                rgba[p] = 0.25; rgba[p + 1] = 0.25; rgba[p + 2] = 0.25; rgba[p + 3] = 1
            }
        }
        let stripped = RawDecode.stripBlackBorders(rgba: rgba, width: w, height: h)
        XCTAssertEqual(stripped.count, 48 * 40 * 4)
        XCTAssertEqual(stripped[0], 0.25, accuracy: 1e-6)
    }

    func testAreaAveragedSamplingEliminatesHighISONoiseBias() {
        // Simulate a noisy high-ISO dark shadow field: true linear luminance = 0.02, with strong
        // zero-mean +/-0.03 per-pixel noise (so half the individual pixels are negative).
        // Point-sampling would clamp negative pixels to 1e-6 and drag median luminance far down;
        // area-averaging inside each downsample cell recovers the unbiased true mean ~0.02.
        let w = 256, h = 256
        var rgba = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let sign: Float = ((x + y) & 1) == 0 ? 1 : -1
                let v: Float = 0.02 + sign * 0.03
                let p = (y * w + x) * 4
                rgba[p] = v; rgba[p + 1] = v; rgba[p + 2] = v
            }
        }
        let sampled = RawDecode.sampleLuminances(linearRec2020: rgba, width: w, height: h, maxEdge: 32)
        let sorted = sampled.sorted()
        let median = sorted[sorted.count / 2]
        XCTAssertEqual(median, 0.02, accuracy: 0.002)
    }

    func testCameraHighlightRollOffIsLinearBelowKneeAndSmoothHuePreservingAbove() {
        // Below knee (0.65): strictly untouched.
        let mid = SIMD3<Float>(0.18, 0.35, 0.64)
        XCTAssertEqual(ColorScience.cameraHighlightRollOff(mid), mid)

        // Bright lifted sky above 1.0: smoothly compressed < 1.0 with blue staying dominant (no cyan twist).
        let sky = SIMD3<Float>(0.9, 1.25, 1.9)
        let rolled = ColorScience.cameraHighlightRollOff(sky)
        XCTAssertGreaterThan(rolled.z, rolled.y)
        XCTAssertGreaterThan(rolled.y, rolled.x)
        XCTAssertLessThan(rolled.z, 1.0)
        XCTAssertGreaterThan(rolled.z, 0.85)

        // Extreme highlight stays strictly < 1.0 and converges cleanly toward neutral white.
        let sun = SIMD3<Float>(4.0, 5.0, 8.0)
        let rolledSun = ColorScience.cameraHighlightRollOff(sun)
        XCTAssertLessThan(rolledSun.z, 1.0)
        XCTAssertGreaterThan(rolledSun.x, 0.7)
    }

    #if canImport(CoreImage)
    func testAFileWithNoCameraPictureTakesTheTypicalLevel() {
        XCTAssertEqual(RawDecode.cameraBrightnessEV(data: Data([0, 1, 2, 3])),
                       RawDecode.typicalCameraBrightnessEV)
        XCTAssertEqual(RawDecode.cameraBrightnessEV(url: URL(fileURLWithPath: "/nonexistent.arw")),
                       RawDecode.typicalCameraBrightnessEV)
        XCTAssertEqual(RawDecode.Recipe().exposureEV, 0)
        XCTAssertNil(RawDecode.sky(data: Data([0, 1, 2, 3])))
    }

    /// A phone held upright: the sensor reads the frame on its side, with the sky at the left, and
    /// the file says to turn it a quarter clockwise. The picture comes upright; the mask does not.
    func testTurnsTheMaskAsThePictureIsTurned() throws {
        let row = [UInt8](repeating: 255, count: 16) + [UInt8](repeating: 0, count: 16)
        let stored = CIImage(bitmapData: Data((0..<24).flatMap { _ in row }), bytesPerRow: 32,
                             size: CGSize(width: 32, height: 24), format: .R8, colorSpace: nil)
        let mask = try XCTUnwrap(RawDecode.uprightMask(
            stored, orientation: .right, over: CGSize(width: 48, height: 64)))
        XCTAssertEqual(mask.extent.size, CGSize(width: 24, height: 32))

        let context = CIContext(options: [.workingColorSpace: NSNull()])
        var read = [Float](repeating: 0, count: 24 * 32 * 4)
        context.render(mask, toBitmap: &read, rowBytes: 24 * 16, bounds: mask.extent,
                       format: .RGBAf, colorSpace: nil)
        for column in [1, 12, 22] {
            XCTAssertEqual(read[(2 * 24 + column) * 4], 1, accuracy: 0.01)
            XCTAssertEqual(read[(29 * 24 + column) * 4], 0, accuracy: 0.01)
        }

        // One already upright would be turned onto its side: it is left out.
        XCTAssertNil(RawDecode.uprightMask(mask, orientation: .right,
                                           over: CGSize(width: 48, height: 64)))
        XCTAssertNotNil(RawDecode.uprightMask(stored, orientation: .up,
                                              over: CGSize(width: 64, height: 48)))
    }

    /// The mask is half the picture's size, with its sky over the top half, and the light is well
    /// past white: darkening is a gain on the sky alone and clips nothing.
    func testDarkensTheSkyInPlaceAndNothingElse() throws {
        let linear = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020))
        let context = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAf])
        // Rows of a bitmap run from the top.
        let rows = (0..<32).map { UInt8($0 < 16 ? 255 : 0) }
        let mask = CIImage(bitmapData: Data(rows.flatMap { [UInt8](repeating: $0, count: 16) }),
                           bytesPerRow: 16, size: CGSize(width: 16, height: 32),
                           format: .R8, colorSpace: nil)
        let light: [Float] = [4, 8, 16, 1]
        let pixels = (0..<32 * 64).flatMap { _ in light }
        let picture = CIImage(bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: 32 * 16,
                              size: CGSize(width: 32, height: 64), format: .RGBAf, colorSpace: linear)
        let sky = RawDecode.Sky(mask: mask, stops: 2.25)
        let darkened = sky.darkened(picture, by: 1)
        XCTAssertEqual(darkened.extent, picture.extent)

        var read = [Float](repeating: 0, count: 32 * 64 * 4)
        context.render(darkened, toBitmap: &read, rowBytes: 32 * 16, bounds: picture.extent,
                       format: .RGBAf, colorSpace: linear)
        for (row, share) in [(0, Float(0.5)), (20, 0.5), (44, 1), (63, 1)] {
            for column in [0, 17, 31] {
                for channel in 0..<3 {
                    XCTAssertEqual(read[(row * 32 + column) * 4 + channel], light[channel] * share,
                                   accuracy: 0.02)
                }
            }
        }
        XCTAssertEqual(sky.darkened(picture, by: 0), picture)
    }
    #endif
}
