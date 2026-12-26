import XCTest
@testable import FotufilmCore

/// The scene path's one boundary sits at the edge of the exposure table's domain — a cube whose
/// chromaticity triangle encloses the spectral locus — not at the Rec.2020 working cube. What
/// lies beyond it is colour no light can carry, and it develops as the nearest light that is.
final class GamutProjectionTests: XCTestCase {
    private func requireEngine() throws {
        try XCTSkipUnless(FotufilmEngine.isHalideBackendAvailable,
                          "the Halide engine is the only processing backend")
    }

    private func developedMean(_ scene: SIMD3<Float>) -> SIMD3<Float> {
        var options = FotufilmEngine.Options()
        options.grainScale = 0
        let size = 16
        var frame = ImageBuffer(width: size, height: size)
        for i in 0..<(size * size) {
            for c in 0..<3 { frame.planes[c][i] = scene[c] }
        }
        let print = FotufilmEngine(stock: TestStocks.negative, options: options)
            .process(linearRGB: frame)
        var mean = SIMD3<Float>()
        for i in 0..<(size * size) {
            mean += SIMD3(print.planes[0][i], print.planes[1][i], print.planes[2][i])
        }
        return mean / Float(size * size)
    }

    /// The kernel's walk, in the table's basis: toward the luminance axis until the binding
    /// domain channel reaches zero. Returns the result back in Rec.2020.
    private func nearestRealLight(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let (lr, lg, lb) = ColorScience.luminanceWeights
        let y = lr * c.x + lg * c.y + lb * c.z
        guard y > 0 else { return .zero }
        let d = ColorScience.linearRec2020ToExposureDomain(c)
        guard d.x < 0 || d.y < 0 || d.z < 0 else { return c }
        var s: Float = 1
        if d.x < 0 { s = min(s, y / (y - d.x)) }
        if d.y < 0 { s = min(s, y / (y - d.y)) }
        if d.z < 0 { s = min(s, y / (y - d.z)) }
        return ColorScience.linearExposureDomainToRec2020(
            SIMD3(y + s * (d.x - y), y + s * (d.y - y), y + s * (d.z - y)))
    }

    func testColourBeyondTheLocusDevelopsAsItsNearestRealLight() throws {
        try requireEngine()
        // A green no light can carry: outside the locus-enclosing triangle, positive luminance.
        let imaginary = SIMD3<Float>(-0.60, 1.00, -0.30)
        let domain = ColorScience.linearRec2020ToExposureDomain(imaginary)
        XCTAssertLessThan(domain.min(), -0.1, "the colour must lie beyond the domain cube")
        let projected = nearestRealLight(imaginary)
        XCTAssertGreaterThanOrEqual(
            ColorScience.linearRec2020ToExposureDomain(projected).min(), -1e-5,
            "the projection lands on the domain's face")

        let wide = developedMean(imaginary)
        let real = developedMean(projected)
        for c in 0..<3 {
            XCTAssertEqual(wide[c], real[c], accuracy: 2e-4,
                           "channel \(c): colour beyond the locus must develop as its nearest real light")
        }
    }

    func testColourBeyondRec2020ButInsideTheLocusIsNotProjected() throws {
        try requireEngine()
        // Outside the working cube, inside the domain: a real violet, which the old boundary
        // developed as the cube-face colour of its hue.
        let violet = SIMD3<Float>(0.30, -0.20, 2.00)
        XCTAssertGreaterThanOrEqual(
            ColorScience.linearRec2020ToExposureDomain(violet).min(), 0,
            "the violet must sit inside the domain cube")
        XCTAssertEqual(nearestRealLight(violet), violet, "nothing to project")

        let (lr, lg, lb) = ColorScience.luminanceWeights
        let y = lr * violet.x + lg * violet.y + lb * violet.z
        let cubeFace = SIMD3(y + (y / (y - violet.y)) * (violet.x - y), 0,
                             y + (y / (y - violet.y)) * (violet.z - y))
        let asItself = developedMean(violet)
        let asCubeFace = developedMean(cubeFace)
        let delta = asItself - asCubeFace
        XCTAssertGreaterThan(max(abs(delta.x), abs(delta.y), abs(delta.z)), 0.005,
                             "the violet must develop as itself: \(asItself) vs \(asCubeFace)")
    }

    /// What a camera matrix makes of blue and violet LEDs: luminance falls as the light grows.
    private let leds: [SIMD3<Float>] = [
        SIMD3(-0.03, -0.11, 1.0), SIMD3(-0.01, -0.17, 1.0), SIMD3(0.10, -0.18, 1.0),
    ]

    func testMoreOfABlueLEDNeverPrintsDarker() throws {
        try requireEngine()
        for led in leds {
            var last: Float = 0
            for amount: Float in [0, 0.2, 0.4, 0.6, 0.9, 1.5, 5] {
                let blue = developedMean(SIMD3(repeating: 0.02) + amount * led).z
                XCTAssertGreaterThanOrEqual(blue, last - 1e-3, "\(amount) of \(led)")
                last = blue
            }
            let black = developedMean(.zero)
            XCTAssertGreaterThan(last, black.z + 0.3, "\(led) must not print black")
        }
    }

    func testALightWithNoPositiveComponentDevelopsAsBlack() throws {
        try requireEngine()
        let dark = developedMean(SIMD3<Float>(-0.10, -0.50, -0.60))
        let black = developedMean(.zero)
        for c in 0..<3 {
            XCTAssertEqual(dark[c], black[c], accuracy: 2e-4, "channel \(c)")
        }
    }

    func testSwiftSamplerExposesMoreForMoreOfABlueLED() {
        let table = SpectralRuntime.tables(for: TestStocks.negative).exposure
        let tonePlane = [Float](repeating: 0, count: 1)
        table.values.withUnsafeBufferPointer { values in
            tonePlane.withUnsafeBufferPointer { tone in
                let sampler = ExposureSampler(
                    gain: 1, balance: SIMD3(repeating: 1),
                    highlights: 0, shadows: 0, saturation: 1, vibrance: 0,
                    neutral: true, values: values.baseAddress!,
                    dimension: table.dimension, luma: ColorScience.luminanceWeights,
                    gridWidth: 1, gridHeight: 1, frameWidth: 1, frameHeight: 1,
                    planeA: tone.baseAddress!, planeB: tone.baseAddress!)
                for led in leds {
                    var last = 0.0
                    for step in 0...100 {
                        let scene = SIMD3<Float>(repeating: 0.02) + Float(step) * 0.05 * led
                        let blue = sampler.layerExposure(scene).z
                        XCTAssertGreaterThan(blue, last, "\(Float(step) * 0.05) of \(led)")
                        last = blue
                    }
                }
                XCTAssertEqual(sampler.layerExposure(SIMD3(-0.1, -0.5, -0.6)), .zero)
            }
        }
    }

    func testTheLiftLeavesRec2020AndTheLargestComponentAlone() {
        for step in 0...20 {
            let share = Float(step) / 20
            for colour in [SIMD3<Float>(share, 0, 1), SIMD3(0, share, 1), SIMD3(1, 0, share)] {
                let domain = ColorScience.linearRec2020ToExposureDomain(colour)
                let y = 0.2627002 * colour.x + 0.6779981 * colour.y + 0.0593017 * colour.z
                let same = ColorScience.liftToRealLight(domain, luminance: y)
                XCTAssertEqual(same.domain, domain)
                XCTAssertEqual(same.luminance, y)
            }
        }
        let (lr, lg, lb) = ColorScience.luminanceWeights
        for led in leds {
            let domain = ColorScience.linearRec2020ToExposureDomain(led)
            let lifted = ColorScience.liftToRealLight(
                domain, luminance: lr * led.x + lg * led.y + lb * led.z)
            XCTAssertEqual(lifted.domain.max(), domain.max(), accuracy: 1e-6)
            let back = ColorScience.linearExposureDomainToRec2020(lifted.domain)
            XCTAssertEqual(lr * back.x + lg * back.y + lb * back.z, lifted.luminance, accuracy: 1e-5,
                           "the lifted colour has the luminance it is read at")
        }
    }

    func testInCubeColourIsUntouchedByTheProjection() throws {
        let inCube = SIMD3<Float>(0.42, 0.18, 0.95)
        XCTAssertEqual(nearestRealLight(inCube), inCube)
    }
}
