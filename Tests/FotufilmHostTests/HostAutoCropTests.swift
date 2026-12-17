import XCTest
@testable import FotufilmCore
@testable import FotufilmHost

final class HostAutoCropTests: XCTestCase {
    private func makeScene(width: Int, height: Int,
                           pixel: (Int, Int) -> SIMD3<Float>) -> [Float] {
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let c = pixel(x, y)
                let o = (y * width + x) * 4
                rgba[o] = c.x
                rgba[o + 1] = c.y
                rgba[o + 2] = c.z
                rgba[o + 3] = 1
            }
        }
        return rgba
    }

    private func pointInsideQuad(_ p: SIMD2<Double>, _ q: [SIMD2<Double>]) -> Bool {
        for i in 0..<4 {
            let a = q[i], b = q[(i + 1) % 4]
            if (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x) < 0 { return false }
        }
        return true
    }

    func testDetectsWhitePrintBorderOnAllFourSides() {
        let w = 240, h = 160
        let rgba = makeScene(width: w, height: h) { x, y in
            if x < 24 || x >= w - 24 || y < 16 || y >= h - 16 {
                return SIMD3(0.95, 0.94, 0.92)
            }
            let fx = Float(x - 24) / Float(w - 48)
            let fy = Float(y - 16) / Float(h - 32)
            let wave = 0.12 * sinf(fx * 18) * cosf(fy * 14)
            return SIMD3(max(0.05, 0.18 + 0.35 * fx + wave),
                         max(0.05, 0.25 + 0.20 * fy - wave),
                         max(0.05, 0.30 - 0.15 * fx + wave))
        }
        let det = HostAutoCrop.detectPhotoBorder(rgba: rgba, width: w, height: h)
        XCTAssertTrue(det.detected)
        XCTAssertFalse(det.alreadyCropped)
        XCTAssertEqual(det.cropShape, "rectangle")
        XCTAssertEqual(det.source, "photoBorder")
        XCTAssertEqual(det.crop[0][0], 0.10, accuracy: 0.015)
        XCTAssertEqual(det.crop[0][1], 0.10, accuracy: 0.015)
        XCTAssertEqual(det.crop[2][0], 0.90, accuracy: 0.015)
        XCTAssertEqual(det.crop[2][1], 0.90, accuracy: 0.015)
    }

    func testDetectsTopAndBottomLetterboxBars() {
        let w = 240, h = 180
        let rgba = makeScene(width: w, height: h) { x, y in
            if y < 27 || y >= h - 27 {
                return SIMD3(0.002, 0.002, 0.002)
            }
            let fx = Float(x) / Float(w)
            let fy = Float(y - 27) / Float(h - 54)
            return SIMD3(0.15 + 0.4 * fx, 0.20 + 0.3 * fy, 0.35 - 0.2 * fx)
        }
        let det = HostAutoCrop.detectPhotoBorder(rgba: rgba, width: w, height: h)
        XCTAssertTrue(det.detected)
        XCTAssertEqual(det.cropShape, "rectangle")
        XCTAssertEqual(det.crop[0][0], 0.0, accuracy: 0.001)
        XCTAssertEqual(det.crop[2][0], 1.0, accuracy: 0.001)
        XCTAssertEqual(det.crop[0][1], 0.15, accuracy: 0.015)
        XCTAssertEqual(det.crop[2][1], 0.85, accuracy: 0.015)
    }

    func testDoesNotCropFullBleedPhotoWithGradientSky() {
        let w = 240, h = 160
        let rgba = makeScene(width: w, height: h) { x, y in
            let fx = Float(x) / Float(w)
            let fy = Float(y) / Float(h)
            if fy < 0.45 {
                return SIMD3(0.10 + 0.08 * fy, 0.22 + 0.14 * fy, 0.55 + 0.12 * (1 - fy) + 0.03 * fx)
            }
            let texture = 0.08 * sinf(fx * 25) * cosf(fy * 20)
            return SIMD3(max(0.04, 0.22 + texture), max(0.04, 0.28 - texture), 0.14)
        }
        let det = HostAutoCrop.detectPhotoBorder(rgba: rgba, width: w, height: h)
        XCTAssertFalse(det.detected)
        XCTAssertTrue(det.alreadyCropped)
        XCTAssertEqual(det.crop, HostAutoCrop.Detection.fullCrop)
    }

    func testDetectsSkewedPerspectivePrintQuadViaVisionAndRansac() {
        let w = 420, h = 320
        // Skewed trapezoidal print photographed on a dark surface (perspective tilt + roll).
        let trueQuad = [
            SIMD2(0.14, 0.11),
            SIMD2(0.84, 0.15),
            SIMD2(0.90, 0.86),
            SIMD2(0.10, 0.82),
        ]
        let rgba = makeScene(width: w, height: h) { x, y in
            let nx = Double(x) / Double(w), ny = Double(y) / Double(h)
            if !self.pointInsideQuad(SIMD2(nx, ny), trueQuad) {
                return SIMD3(0.012, 0.012, 0.015)
            }
            let wave = 0.14 * sinf(Float(nx) * 28) * cosf(Float(ny) * 22)
            return SIMD3(max(0.10, 0.45 + 0.25 * Float(nx) + wave),
                         max(0.10, 0.42 + 0.20 * Float(ny) - wave),
                         max(0.10, 0.50 - 0.15 * Float(nx) + wave))
        }
        let det = HostAutoCrop.detectStandardPhoto(rgba: rgba, width: w, height: h)
        XCTAssertTrue(det.detected, "Expected skewed print quad to be detected")
        XCTAssertEqual(det.cropShape, "corners")
        for i in 0..<4 {
            XCTAssertEqual(det.crop[i][0], trueQuad[i].x, accuracy: 0.025, "corner \(i) x")
            XCTAssertEqual(det.crop[i][1], trueQuad[i].y, accuracy: 0.025, "corner \(i) y")
        }
    }

    func testDetectsAndCorrectsArchitecturalVerticalKeystoneWithExactSign() {
        let w = 360, h = 280
        // Crisp architectural facade with vertical columns and horizontal ledges.
        let clean = makeScene(width: w, height: h) { x, y in
            let col = ((x + 15) % 45) < 5
            let row = ((y + 12) % 56) < 4
            if col || row { return SIMD3(0.82, 0.80, 0.78) }
            return SIMD3(0.10, 0.12, 0.16)
        }
        // Apply +14° vertical perspective tilt using the engine's own `SceneGeometry`!
        var geom = SceneGeometry()
        geom.perspectiveV = 14
        let distorted = geom.apply(clean, width: w, height: h, orientedSize: (w, h), output: (w, h))

        let det = HostAutoCrop.detectStandardPhoto(rgba: distorted, width: w, height: h)
        XCTAssertTrue(det.detected, "Expected architectural keystone to be detected")
        XCTAssertEqual(det.source, "scenePerspective")
        // Applying +14° in SceneGeometry requires negative `perspectiveV` (~ -14°) to restore verticals!
        XCTAssertLessThan(det.perspectiveV, -6.0, "Expected negative perspectiveV to invert +14° distortion, got \(det.perspectiveV)")
        XCTAssertGreaterThan(det.perspectiveV, -22.0)
        XCTAssertEqual(det.straighten, 0, accuracy: 1.0)
    }

    func testDetectsAndCorrectsTiltedHorizonWithExactSign() {
        let w = 360, h = 260
        // Crisp straight horizon & columns rotated by +5° via the engine's own `SceneGeometry`!
        let clean = makeScene(width: w, height: h) { x, y in
            let fy = Double(y) / Double(h)
            if fy < 0.48 {
                return SIMD3(0.45, 0.62, 0.88) // bright sky
            }
            let stripe = ((y - Int(0.48 * Double(h))) % 24) < 3
            return stripe ? SIMD3(0.28, 0.30, 0.24) : SIMD3(0.08, 0.14, 0.10) // dark ground
        }
        var geom = SceneGeometry()
        geom.straighten = 5.0
        let tilted = geom.apply(clean, width: w, height: h, orientedSize: (w, h), output: (w, h))

        let det = HostAutoCrop.detectStandardPhoto(rgba: tilted, width: w, height: h)
        XCTAssertTrue(det.detected, "Expected tilted horizon to be detected")
        // Applying +5° straighten in SceneGeometry rotates CW; leveling requires ~ -5° CCW!
        XCTAssertLessThan(det.straighten, -2.5, "Expected negative straighten to invert +5° tilt, got \(det.straighten)")
        XCTAssertGreaterThan(det.straighten, -7.5)
    }

    func testNegativePerspectiveRefinementCropsTightlyToTrapezoidalImageArea() {
        let w = 420, h = 300
        // Simulate a DSLR negative scan with slight camera keystone: dark holder -> orange clear
        // film rebate -> denser exposed picture gate (trapezoid).
        let filmQuad = [
            SIMD2(0.07, 0.06), SIMD2(0.93, 0.08), SIMD2(0.95, 0.94), SIMD2(0.05, 0.92),
        ]
        let picQuad = [
            SIMD2(0.13, 0.12), SIMD2(0.87, 0.15), SIMD2(0.90, 0.87), SIMD2(0.10, 0.84),
        ]
        let base = SIMD3<Float>(0.72, 0.36, 0.16)
        let rgba = makeScene(width: w, height: h) { x, y in
            let p = SIMD2(Double(x) / Double(w), Double(y) / Double(h))
            if !self.pointInsideQuad(p, filmQuad) {
                return SIMD3(0.004, 0.004, 0.004) // opaque dark holder
            }
            if !self.pointInsideQuad(p, picQuad) {
                return base // clear orange film rebate
            }
            // Exposed picture area (higher optical density = lower transmission than clear base).
            let mod = 0.04 * sinf(Float(p.x) * 30) * cosf(Float(p.y) * 24)
            return SIMD3(max(0.02, 0.16 + mod), max(0.02, 0.08 - mod * 0.5), max(0.01, 0.04 + mod * 0.3))
        }
        // Feed a slightly perturbed initial rigid box (like `NegativeFrameBoundary`'s rigid rect)
        // and verify 4-edge RANSAC refines it tightly to the true trapezoidal picture gate!
        let rigidApprox = NegativeFrameBoundary.Result(
            angleDegrees: 1.5,
            hasDarkHolder: true,
            hasBrightSurround: false,
            isOrangeFilm: true,
            coreRBMedian: 4.5,
            windowQuad: .full,
            filmQuad: .init(
                topLeft: SIMD2(0.07, 0.06), topRight: SIMD2(0.93, 0.08),
                bottomRight: SIMD2(0.95, 0.94), bottomLeft: SIMD2(0.05, 0.92)
            ),
            pictureQuad: .init(
                topLeft: SIMD2(0.12, 0.13), topRight: SIMD2(0.88, 0.14),
                bottomRight: SIMD2(0.89, 0.86), bottomLeft: SIMD2(0.11, 0.85)
            ),
            rebateQuads: [],
            lampTrim: .init(),
            rebateTrim: .init(left: 16, right: 16, top: 14, bottom: 14),
            grooveTrim: .init(),
            alreadyCropped: false,
            workingWidth: w,
            workingHeight: h,
            rebateBase: base,
            cleanFilmBase: base,
            estimatedBase: base,
            baseSource: .rebateStrip
        )

        let det = HostAutoCrop.detectNegative(boundary: rigidApprox, rgba: rgba, width: w, height: h)
        XCTAssertTrue(det.detected)
        XCTAssertEqual(det.cropShape, "corners")
        XCTAssertEqual(det.source, "negativePerspectiveQuad")
        for i in 0..<4 {
            XCTAssertEqual(det.crop[i][0], picQuad[i].x, accuracy: 0.015, "pic corner \(i) x")
            XCTAssertEqual(det.crop[i][1], picQuad[i].y, accuracy: 0.015, "pic corner \(i) y")
        }
    }

    func testNegativeBoundaryMappingPicksRectangleOrCornersAppropriately() {
        let straight = NegativeFrameBoundary.Result(
            angleDegrees: 0.08,
            hasDarkHolder: true,
            hasBrightSurround: false,
            isOrangeFilm: true,
            coreRBMedian: 1.8,
            windowQuad: .full,
            filmQuad: .full,
            pictureQuad: .init(
                topLeft: SIMD2(0.08, 0.10),
                topRight: SIMD2(0.92, 0.10),
                bottomRight: SIMD2(0.92, 0.90),
                bottomLeft: SIMD2(0.08, 0.90)
            ),
            rebateQuads: [],
            lampTrim: .init(),
            rebateTrim: .init(left: 16, right: 16, top: 14, bottom: 14),
            grooveTrim: .init(),
            alreadyCropped: false,
            workingWidth: 320,
            workingHeight: 240,
            rebateBase: nil,
            cleanFilmBase: nil,
            estimatedBase: nil,
            baseSource: .legacy
        )
        let detStraight = HostAutoCrop.fromNegativeBoundary(straight)
        XCTAssertTrue(detStraight.detected)
        XCTAssertEqual(detStraight.cropShape, "rectangle")
        XCTAssertEqual(detStraight.crop[0][0], 0.08, accuracy: 0.001)

        var tilted = straight
        tilted.angleDegrees = 1.75
        tilted.pictureQuad = .init(
            topLeft: SIMD2(0.10, 0.08),
            topRight: SIMD2(0.92, 0.11),
            bottomRight: SIMD2(0.90, 0.92),
            bottomLeft: SIMD2(0.08, 0.89)
        )
        let detTilted = HostAutoCrop.fromNegativeBoundary(tilted)
        XCTAssertTrue(detTilted.detected)
        XCTAssertEqual(detTilted.cropShape, "corners")
        XCTAssertEqual(detTilted.angleDegrees, 1.75, accuracy: 0.01)

        var already = straight
        already.alreadyCropped = true
        let detAlready = HostAutoCrop.fromNegativeBoundary(already)
        XCTAssertFalse(detAlready.detected)
        XCTAssertTrue(detAlready.alreadyCropped)
    }
}
