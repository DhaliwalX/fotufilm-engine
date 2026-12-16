import XCTest
@testable import FotufilmCore

final class NegativeFrameBoundaryTests: XCTestCase {
    private let lamp = SIMD3<Float>(0.58, 0.61, 0.74)      // Slightly cool white LED (like real scan rig)
    private let base = SIMD3<Float>(0.34, 0.16, 0.086)     // Kodak Gold 200 clear orange rebate
    private let holder = SIMD3<Float>(0.0002, 0.0002, 0.0002)

    /// Reproduces the `#011` failure mode: black film holder covering most of the rebate, a cut-end
    /// bare-backlight sliver on the left, a thin clear orange rebate strip immediately inside the
    /// cut edge, and a giant uniform dense daylight blue sky filling 70% of the exposed picture.
    func testCutEndBacklightSliverAndDaylightSkyIsolatesRebateAndPicture() throws {
        let w = 300, h = 200
        var buf = ImageBuffer(width: w, height: h)
        let sky = SIMD3<Float>(base.x * pow(10, -0.35),
                               base.y * pow(10, -0.60),
                               base.z * pow(10, -0.85))
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let rgb: SIMD3<Float>
                if x < 34 || x >= 266 || y < 24 || y >= 176 {
                    rgb = holder
                } else if x < 46 {
                    // Bare cool-white LED backlight sliver at cut end of strip
                    rgb = lamp
                } else if x < 54 {
                    // Thin clear orange film rebate strip
                    rgb = base
                } else if y < 140 {
                    // Giant uniform daylight blue sky (dense dark orange on negative)
                    rgb = sky
                } else {
                    // Textured foreground scene
                    let t = Float((x * 7 + y * 13) % 19) / 19
                    rgb = SIMD3(base.x * pow(10, -(0.25 + 0.5 * t)),
                                base.y * pow(10, -(0.30 + 0.5 * t)),
                                base.z * pow(10, -(0.35 + 0.5 * t)))
                }
                buf.planes[0][i] = rgb.x
                buf.planes[1][i] = rgb.y
                buf.planes[2][i] = rgb.z
            }
        }

        let res = try XCTUnwrap(NegativeFrameBoundary.detect(preview: buf))
        XCTAssertTrue(res.hasDarkHolder)
        XCTAssertTrue(res.isOrangeFilm)
        XCTAssertGreaterThan(res.lampTrim.left, 0)
        XCTAssertEqual(res.lampTrim.right, 0)
        XCTAssertGreaterThan(res.rebateTrim.left, 0)
        XCTAssertFalse(res.rebateQuads.isEmpty)
        XCTAssertEqual(res.baseSource, .rebateStrip)

        // Estimated film base must match the true orange rebate, NOT the cool lamp or dense sky.
        let est = try XCTUnwrap(res.estimatedBase)
        for c in 0..<3 {
            XCTAssertEqual(est[c], base[c], accuracy: 0.015, "channel \(c)")
        }

        // Exposed picture bounds must keep the entire daylight sky and exclude lamp + rebate.
        let pb = res.pictureBounds
        XCTAssertEqual(pb.x0, 54.0 / Float(w), accuracy: 0.03)
        XCTAssertEqual(pb.x1, 266.0 / Float(w), accuracy: 0.03)
        XCTAssertEqual(pb.y0, 24.0 / Float(h), accuracy: 0.03)
        XCTAssertEqual(pb.y1, 176.0 / Float(h), accuracy: 0.03)
    }

    /// Dark holder + wide white bare-backlight bar at the cut end of a strip (no clear rebate visible).
    /// on the right with zero visible rebate strip inside the opening.
    func testWideBacklightBarWithoutRebateStripsLampAndUsesCleanFilm() throws {
        let w = 300, h = 200
        var buf = ImageBuffer(width: w, height: h)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let rgb: SIMD3<Float>
                if x < 36 || x >= 264 || y < 24 || y >= 176 {
                    rgb = holder
                } else if x >= 232 {
                    rgb = lamp
                } else {
                    let t = Float((x * 11 + y * 5) % 23) / 23
                    rgb = SIMD3(base.x * pow(10, -(0.04 + 0.65 * t)),
                                base.y * pow(10, -(0.04 + 0.70 * t)),
                                base.z * pow(10, -(0.04 + 0.75 * t)))
                }
                buf.planes[0][i] = rgb.x
                buf.planes[1][i] = rgb.y
                buf.planes[2][i] = rgb.z
            }
        }

        let res = try XCTUnwrap(NegativeFrameBoundary.detect(preview: buf))
        XCTAssertTrue(res.hasDarkHolder)
        XCTAssertGreaterThan(res.lampTrim.right, 20)
        XCTAssertEqual(res.baseSource, .cleanFilm)

        let est = try XCTUnwrap(res.estimatedBase)
        // Must stay near orange film, far below bare white backlight in Blue.
        XCTAssertLessThan(est.z, 0.15)
        XCTAssertGreaterThan(est.x / est.z, 2.5)
        XCTAssertLessThan(res.pictureBounds.x1, 236.0 / Float(w))
    }

    /// Tilted film opening inside a dark holder recovers its rotation angle accurately.
    func testDetectsTiltAngleInsideDarkHolder() throws {
        let w = 320, h = 220
        var buf = ImageBuffer(width: w, height: h)
        let angleDeg: Float = 1.6
        let rad = angleDeg * .pi / 180
        let ca = cos(rad), sa = sin(rad)
        let cx = Float(w) * 0.5, cy = Float(h) * 0.5
        for y in 0..<h {
            for x in 0..<w {
                let dx = Float(x) - cx, dy = Float(y) - cy
                // Inverse rotate by -angleDeg to test membership in CW-tilted box
                let rx = dx * ca + dy * sa
                let ry = -dx * sa + dy * ca
                let inside = abs(rx) < 115 && abs(ry) < 76
                let i = y * w + x
                let rgb: SIMD3<Float>
                if !inside {
                    rgb = holder
                } else {
                    let t = Float((x * 5 + y * 9) % 17) / 17
                    rgb = SIMD3(base.x * pow(10, -(0.2 + 0.5 * t)),
                                base.y * pow(10, -(0.2 + 0.5 * t)),
                                base.z * pow(10, -(0.2 + 0.5 * t)))
                }
                buf.planes[0][i] = rgb.x
                buf.planes[1][i] = rgb.y
                buf.planes[2][i] = rgb.z
            }
        }

        let res = try XCTUnwrap(NegativeFrameBoundary.detect(preview: buf))
        XCTAssertTrue(res.hasDarkHolder)
        XCTAssertEqual(res.angleDegrees, angleDeg, accuracy: 0.35)
    }

    /// Already-cropped full-frame picture has no dark holder, no bright surround, and no false crop.
    func testAlreadyCroppedPictureReturnsFullFrame() throws {
        let w = 240, h = 160
        var buf = ImageBuffer(width: w, height: h)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let t = 0.25 + 0.7 * (0.5 + 0.5 * sin(Float(x) / 9) * cos(Float(y) / 7))
                buf.planes[0][i] = base.x * pow(10, -t * 0.7)
                buf.planes[1][i] = base.y * pow(10, -t * 0.85)
                buf.planes[2][i] = base.z * pow(10, -t * 1.0)
            }
        }
        let res = try XCTUnwrap(NegativeFrameBoundary.detect(preview: buf))
        XCTAssertFalse(res.hasDarkHolder)
        XCTAssertFalse(res.hasBrightSurround)
        XCTAssertTrue(res.alreadyCropped)
        XCTAssertEqual(res.pictureQuad, .full)
    }
}
