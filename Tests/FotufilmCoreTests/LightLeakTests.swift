import XCTest
@testable import FotufilmCore

final class LightLeakTests: XCTestCase {
    private func stock(_ id: String) throws -> FilmStock {
        try XCTUnwrap(FilmStock.named(id), "\(id) not loaded; set FOTUFILM_STOCKS")
    }

    /// A 120 × 80 frame on 135: 36 × 24 mm.
    private func parameters(_ leak: LightLeak, stock: FilmStock, format: FilmFormat = .still35,
                            illuminant: [Float] = SpectralGrid.d65,
                            width: Int = 120, height: Int = 80) -> LightLeak.MetalParameters? {
        leak.metalParameters(stock: stock, illuminant: illuminant, format: format,
                             frameCoverage: 1, frameWidth: width, frameHeight: height)
    }

    /// The CPU field at a whole-frame pixel, R, G, B, for the leak `parameters` resolved.
    private func reference(_ leak: LightLeak, _ p: LightLeak.MetalParameters, stock: FilmStock,
                           format: FilmFormat = .still35, x: Int, y: Int) -> [Float] {
        let frame = LightLeak.Frame(widthMM: p.frame.x, heightMM: p.frame.y)
        return LightLeak.exposure(
            x: (Float(x) + 0.5) * p.frame.z, y: (Float(y) + 0.5) * p.frame.z, in: frame,
            leak: leak, packaging: LightLeak.Packaging(format: format), index: p.frame.w,
            weights: [p.weights.x, p.weights.y, p.weights.z],
            depths: LightLeak.backOpticalDepths(stock: stock, base: format.base))
    }

    // MARK: - Optics

    func testJuddsDiffuseInternalReflectance() {
        // Judd's integral at n = 1.5 (Evans et al., Fig. 9·23): about 0.6, tied to the external
        // diffuse reflectance by r_i = 1 − (1 − r_e) / n².
        let n: Float = 1.5
        let inside = LightLeak.diffuseReturn(opticalDepth: 0, index: n)
        XCTAssertEqual(inside, 0.596, accuracy: 0.004)
        var external: Float = 0
        let steps = 4096
        let step = Float.pi / 2 / Float(steps)
        for i in 0..<steps {
            let theta = (Float(i) + 0.5) * step
            external += LightLeak.fresnelReflectance(cosIncidence: cos(theta), from: 1, to: n)
                * 2 * sin(theta) * cos(theta) * step
        }
        XCTAssertEqual(inside, 1 - (1 - external) / (n * n), accuracy: 2e-3)
    }

    func testOpticalDepthReproducesTheHalationReturn() {
        for ratio: Float in [0.0008, 0.0055, 0.03, 0.2] {
            let depth = LightLeak.opticalDepth(forReturn: ratio, index: 1.48)
            XCTAssertEqual(LightLeak.diffuseReturn(opticalDepth: depth, index: 1.48) / ratio, 1,
                           accuracy: 1e-3, "\(ratio)")
        }
        XCTAssertEqual(LightLeak.opticalDepth(forReturn: 0, index: 1.48), .infinity)
        XCTAssertEqual(LightLeak.opticalDepth(forReturn: 0.9, index: 1.48), 0)
    }

    func testBackLeakFollowsTheEmulsionStack() throws {
        let depths = { (id: String) in
            LightLeak.backOpticalDepths(stock: try self.stock(id), base: FilmFormat.still35.base)
        }
        let portra = try depths("portra400")
        // Red-sensitive layer first; the yellow filter keeps the blue record dark.
        XCTAssertLessThan(portra[0], portra[1])
        XCTAssertEqual(portra[2], .infinity)
        // The antihalation layer sets how much gets through: rem-jet least, none most.
        XCTAssertGreaterThan(try depths("vision250d")[0], portra[0])
        XCTAssertGreaterThan(portra[0], try depths("cinestill400d")[0])

        // Position 0.1 walks 12 mm along the top edge.
        let leak = LightLeak(exposureEV: 0, source: .cameraBack, position: 0.1)
        let p = try XCTUnwrap(parameters(leak, stock: try stock("portra400")))
        let edge = reference(leak, p, stock: try stock("portra400"), x: 40, y: 0)
        XCTAssertGreaterThan(edge[0], 3 * edge[1])
        XCTAssertEqual(edge[2], 0)
    }

    func testGrazingBackLightIsDimmerAndRedder() throws {
        let depths = LightLeak.backOpticalDepths(stock: try stock("portra400"),
                                                 base: FilmFormat.still35.base)
        let reach = { (cos: Float, record: Int) in
            LightLeak.backReach(cosIncidence: cos, depth: depths[record], index: 1.48)
        }
        let red = reach(0.2, 0) / reach(1, 0), green = reach(0.2, 1) / reach(1, 1)
        XCTAssertLessThan(red, 1)
        XCTAssertLessThan(green, red)
    }

    func testTheLightAroundTheCameraColoursTheLeak() throws {
        let portra = try stock("portra400")
        let front = LightLeak(exposureEV: 1, source: .cameraFront)
        let reference = SpectralRuntime.filmReferenceIlluminant(for: portra)
        let neutral = try XCTUnwrap(parameters(front, stock: portra, illuminant: reference))
        XCTAssertEqual(neutral.weights.y / neutral.weights.x, 1, accuracy: 1e-4)
        XCTAssertEqual(neutral.weights.z / neutral.weights.x, 1, accuracy: 1e-4)
        XCTAssertEqual(neutral.weights.x, 2 / 0.18, accuracy: 1e-3)
        let tungsten = try XCTUnwrap(parameters(front, stock: portra,
                                                illuminant: Illuminant.atLocus(kelvin: 3200)))
        XCTAssertGreaterThan(tungsten.weights.x, tungsten.weights.y)
        XCTAssertGreaterThan(tungsten.weights.y, tungsten.weights.z)
    }

    // MARK: - Geometry

    func testQuadratureReproducesTheBareSlit() {
        for (depth, lateral, half, distance): (Float, Float, Float, Float) in
            [(0, 0, 4, 3), (5, 3, 4, 3), (0.2, 9, 12, 1), (30, -2, 0.5, 8)] {
            let rho2 = depth * depth + distance * distance
            let near = half - lateral, far = half + lateral
            let closed = distance / rho2 * (near / (rho2 + near * near).squareRoot()
                                            + far / (rho2 + far * far).squareRoot())
                / (2 * half / (distance * (distance * distance + half * half).squareRoot()))
            XCTAssertEqual(LightLeak.irradiance(depth: depth, lateral: lateral, halfOpening: half,
                                                distance: distance) / closed, 1, accuracy: 1e-4)
        }
    }

    func testLipStripesCloseUpAlongTheRoll() {
        let stripes = LightLeak.lipStripes(within: 36 * 38)
        XCTAssertEqual(stripes.first, 0)
        let gaps = zip(stripes.dropFirst(), stripes).map { $0 - $1 }
        XCTAssertGreaterThan(gaps.count, 20)
        for (outer, inner) in zip(gaps, gaps.dropFirst()) {
            XCTAssertEqual(outer - inner, 2 * .pi * LightLeak.rollFilmThicknessMM, accuracy: 1e-3)
        }
        // The outer turn of a wound 36-exposure roll is about a frame and a half around.
        XCTAssertEqual(gaps[0], 60.7, accuracy: 0.5)
    }

    func testLipFogWeakensDownTheRoll() throws {
        let portra = try stock("portra400")
        let brightest = { (frame: Int) -> Float in
            let leak = LightLeak(exposureEV: 4, source: .cassetteLips, frame: frame)
            guard let p = self.parameters(leak, stock: portra) else { return 0 }
            return (0..<120).map { self.reference(leak, p, stock: portra, x: $0, y: 40)[0] }.max() ?? 0
        }
        // Frame 1 starts on the outer turn's stripe; frame 2 holds the next turn's, filtered by
        // the turn wound over it.
        XCTAssertLessThan(brightest(2), 0.9 * brightest(1))
        XCTAssertGreaterThan(brightest(2), 1e-3)
    }

    func testPackagingDecidesWhatTheLeakCanReach() throws {
        let portra = try stock("portra400")
        XCTAssertEqual(LightLeak.Packaging(format: .still35), .cassette135)
        XCTAssertEqual(LightLeak.Packaging(format: .mediumFormat120), .backingPaperRoll)
        XCTAssertEqual(LightLeak.Packaging(format: .instaxMini), .integral)
        XCTAssertEqual(LightLeak.Packaging(format: .super35), .motionPictureRoll)
        XCTAssertEqual(LightLeak.Packaging(format: .largeFormat4x5), .sheet)

        let back = LightLeak(exposureEV: 2, source: .cameraBack, position: 0.1)
        XCTAssertNil(parameters(back, stock: portra, format: .instaxMini), "an instant pack's back is opaque")
        XCTAssertNotNil(parameters(LightLeak(exposureEV: 2, source: .cameraFront), stock: portra,
                                   format: .instaxMini))
        XCTAssertNil(parameters(LightLeak(exposureEV: 2, source: .cassetteLips), stock: portra,
                                format: .mediumFormat120), "roll film has no cassette lips")
        XCTAssertNil(parameters(LightLeak(), stock: portra), "a light-tight camera")

        // Behind backing paper a gap by a cross edge leaks in at the nearest film-edge corner.
        let frame = LightLeak.Frame(widthMM: 56, heightMM: 56)
        var left = LightLeak(exposureEV: 2, source: .cameraBack, position: 0.95)
        let gap = left.gap(in: frame, packaging: .backingPaperRoll)
        XCTAssertEqual(gap?.side, .top)
        XCTAssertEqual(gap?.centre, 0)
        XCTAssertEqual(left.gap(in: frame, packaging: .sheet)?.side, .left)
        left.source = .cameraFront
        XCTAssertEqual(left.gap(in: frame, packaging: .backingPaperRoll)?.side, .left)
    }
}
