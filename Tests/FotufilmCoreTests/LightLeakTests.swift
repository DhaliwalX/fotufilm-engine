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
        for (id, format) in FilmFormat.presets where format.isMotionPicture {
            XCTAssertEqual(LightLeak.Packaging(format: format), .motionPictureRoll, id)
        }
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

    // MARK: - Vogel

    func testVogelBlockIsTheCAPILayout() throws {
        let portra = try stock("portra400")
        var options = FotufilmEngine.Options()
        options.format = .still35
        let leak = LightLeak(exposureEV: 2, source: .cassetteLips, distanceMM: 3, frame: 2)
        let block = try XCTUnwrap(leak.vogelBlock(stock: portra, options: options, frameWidth: 360, frameHeight: 240))
        let p = try XCTUnwrap(leak.metalParameters(stock: portra, options: options, frameWidth: 360, frameHeight: 240))
        // ff_light_leak_t: weights, depths, frame, gap, mode, lips (6 x 4), legendre (32), stripes (48), window (4).
        XCTAssertEqual(block.count, 108)
        XCTAssertEqual(block.count, LightLeak.vogelBlockCount)
        XCTAssertEqual(Array(block[0..<LightLeak.MetalParameters.floatCount]), p.bytes)
        XCTAssertEqual(Array(block[104...]), [0, 0, 0, 0], "no window: the input is the whole frame")
        let part = try XCTUnwrap(leak.vogelBlock(stock: portra, options: options, frameWidth: 360, frameHeight: 240,
                                                 window: SIMD4(0.25, 0.5, 0.5, 0.25)))
        XCTAssertEqual(Array(part[0..<104]), Array(block[0..<104]), "the window changes nothing else")
        XCTAssertEqual(Array(part[104...]), [0.25, 0.5, 0.5, 0.25])
        XCTAssertEqual(Array(block[0..<4]), [p.weights.x, p.weights.y, p.weights.z, p.weights.w])
        XCTAssertEqual(Array(block[8..<12]), [p.frame.x, p.frame.y, p.frame.z, p.frame.w])
        XCTAssertEqual(block[8], 36, accuracy: 1e-4)
        XCTAssertEqual(block[9], 24, accuracy: 1e-4)
        XCTAssertEqual(block[16..<20].map(\.bitPattern), [2, 1, p.mode.z, 0])
        XCTAssertGreaterThan(p.mode.z, 0)
        XCTAssertEqual(Array(block[20..<24]), [p.lips.x, p.lips.y, p.lips.z, p.lips.w])
        XCTAssertEqual(block[24..<56].enumerated().filter { $0.offset % 2 == 1 }.map(\.element).reduce(0, +), 2,
                       accuracy: 1e-5, "Gauss-Legendre weights on [-1, 1] sum to 2")
        XCTAssertEqual(Array(block[56..<(56 + Int(p.mode.z))]), p.stripes)
        XCTAssertTrue(block[(56 + Int(p.mode.z))...].allSatisfy { $0 == 0 })
        // The default scene light is the stock's own reference light: a neutral leak.
        XCTAssertEqual(block[1] / block[0], 1, accuracy: 1e-4)
        XCTAssertEqual(block[0], 4 / 0.18, accuracy: 1e-3)
        XCTAssertNil(LightLeak().vogelBlock(stock: portra, options: options, frameWidth: 360, frameHeight: 240))
    }

    /// Cases for Vogel's light-leak check (`film-engine/tests/test_light_leak.cpp`): each a resolved block,
    /// as the C API takes it, and the CPU reference at sample pixels of the frame it was resolved for.
    private func vogelReference(compact: Bool) throws -> String {
        struct Case { var source: LightLeak.Source; var position: Float; var opening: Float; var distance: Float
                      var frame: Int; var ev: Float; var light: String }
        let back: [Case] = [
            Case(source: .cameraBack, position: 0.1, opening: 8, distance: 3, frame: 1, ev: 2, light: "reference"),
            Case(source: .cameraBack, position: 0.3, opening: 20, distance: 1, frame: 1, ev: 0, light: "d65"),
            Case(source: .cameraBack, position: 0.55, opening: 4, distance: 10, frame: 1, ev: 4, light: "reference"),
            Case(source: .cameraBack, position: 0.8, opening: 36, distance: 20, frame: 1, ev: 1, light: "3200"),
        ]
        let front = back.map { c -> Case in var f = c; f.source = .cameraFront; return f }
        let lips: [Case] = [
            Case(source: .cassetteLips, position: 0, opening: 8, distance: 3, frame: 1, ev: 3, light: "reference"),
            Case(source: .cassetteLips, position: 0, opening: 8, distance: 1, frame: 2, ev: 5, light: "d65"),
            Case(source: .cassetteLips, position: 0, opening: 8, distance: 8, frame: 7, ev: 2, light: "3200"),
        ]
        let stocks = compact ? ["portra400", "provia100f", "hp5plus400"]
                             : ["portra400", "provia100f", "hp5plus400", "vision500t"]
        let formats: [(String, FilmFormat, Int, Int)] = compact
            ? [("still35", .still35, 360, 240)]
            : [("still35", .still35, 360, 240), ("120", .mediumFormat120, 240, 240)]
        var out = "# Light-leak reference: LightLeak.exposure (FotufilmCore) at sample pixels of each case's frame.\n"
        out += "# Generated by LightLeakTests.testVogelReferenceFixture; do not edit by hand.\n"
        out += "# case <name> <stock> <width> <height> <exposure_ev>; block <104 values of ff_light_leak_t, mode as integers>;\n"
        out += "# point <x> <y> <R> <G> <B> (record exposure, 1 = metered mid-grey); end\n"
        var index = 0
        for stockID in stocks {
            let film = try stock(stockID)
            for (formatName, format, width, height) in formats {
                var cases = compact ? [back[0], front[1], lips[1]] : back + front + lips
                if compact && stockID == "portra400" { cases.append(back[2]) }
                for c in cases {
                    let light: [Float]
                    switch c.light {
                    case "d65": light = SpectralGrid.d65
                    case "3200": light = Illuminant.atLocus(kelvin: 3200)
                    default: light = SpectralRuntime.filmReferenceIlluminant(for: film)
                    }
                    let leak = LightLeak(exposureEV: c.ev, source: c.source, position: c.position,
                                         openingMM: c.opening, distanceMM: c.distance, frame: c.frame)
                    guard let p = leak.metalParameters(stock: film, illuminant: light, format: format, frameCoverage: 1,
                                                       frameWidth: width, frameHeight: height) else { continue }
                    // One case renders at +1 EV: grey moves, the leak does not.
                    let cameraEV: Float = (index % 5 == 3) ? 1 : 0
                    index += 1
                    out += "case \(stockID)-\(formatName)-\(c.source.rawValue)-p\(c.position)-o\(c.opening)-d\(c.distance)"
                        + "-f\(c.frame)-ev\(c.ev)-\(c.light) \(stockID) \(width) \(height) \(cameraEV)\n"
                    let values = p.bytes.enumerated().map { (i, v) in
                        (16..<20).contains(i) ? String(v.bitPattern) : String(format: "%.9g", v)
                    }
                    out += "block " + values.joined(separator: " ") + "\n"
                    var points: [(Int, Int)] = []
                    let nx = compact ? 7 : 25, ny = compact ? 5 : 17
                    for j in 0..<ny { for i in 0..<nx {
                        points.append((i * (width - 1) / (nx - 1), j * (height - 1) / (ny - 1)))
                    } }
                    // A line through the brightest part: in from the gap's centre, or along the roll.
                    if c.source == .cassetteLips {
                        let step = compact ? 6 : 1
                        for x in stride(from: 0, to: width, by: step) { points.append((x, height / 2)) }
                    } else if let gap = leak.gap(in: LightLeak.Frame(widthMM: p.frame.x, heightMM: p.frame.y),
                                                 packaging: LightLeak.Packaging(format: format)) {
                        let centre = Int(gap.centre / p.frame.z)
                        let depths = compact ? [0, 1, 2, 4, 8, 16, 32, 64, 128]
                                             : Array(0..<64) + Array(stride(from: 64, to: 240, by: 4))
                        for d in depths {
                            for lateral in compact ? [0] : [-40, 0, 40] {
                                let point: (Int, Int)
                                switch gap.side {
                                case .top: point = (centre + lateral, d)
                                case .bottom: point = (centre + lateral, height - 1 - d)
                                case .left: point = (d, centre + lateral)
                                case .right: point = (width - 1 - d, centre + lateral)
                                }
                                if (0..<width).contains(point.0) && (0..<height).contains(point.1) {
                                    points.append(point)
                                }
                            }
                        }
                    }
                    for (x, y) in points {
                        let e = reference(leak, p, stock: film, format: format, x: x, y: y)
                        out += "point \(x) \(y) " + e.map { String(format: "%.9g", $0) }.joined(separator: " ") + "\n"
                    }
                    out += "end\n"
                }
            }
        }
        return out
    }

    /// Keeps Vogel's committed reference in step with the model. FOTUFILM_WRITE_LEAK_REFERENCE=1 rewrites
    /// it; FOTUFILM_LEAK_SWEEP=<path> also writes the full sweep (more stocks, formats, cases and points).
    func testVogelReferenceFixture() throws {
        let environment = ProcessInfo.processInfo.environment
        let url = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("film-engine/tests/light_leak_reference.txt")
        let generated = try vogelReference(compact: true)
        if let sweep = environment["FOTUFILM_LEAK_SWEEP"] {
            try vogelReference(compact: false).write(toFile: sweep, atomically: true, encoding: .utf8)
        }
        if environment["FOTUFILM_WRITE_LEAK_REFERENCE"] == "1" {
            try generated.write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let committed = try String(contentsOf: url, encoding: .utf8)
        let a = committed.split(whereSeparator: \.isWhitespace), b = generated.split(whereSeparator: \.isWhitespace)
        XCTAssertEqual(a.count, b.count, "reference layout changed; rerun with FOTUFILM_WRITE_LEAK_REFERENCE=1")
        for (x, y) in zip(a, b) where x != y {
            guard let u = Double(x), let v = Double(y) else { XCTFail("\(x) != \(y)"); return }
            XCTAssertEqual(u, v, accuracy: 1e-5 * max(1, abs(v)), "reference drifted from the model")
        }
    }
}
