import Foundation
import XCTest
@testable import FotufilmCore
@testable import FotufilmHost

/// Quantitative colorimetric benchmark comparing Vogel against Halide (and ground-truth film
/// spectra) across negative stocks, output media, and scanned-negative conversions.
final class VogelNegativeColorConversionTests: XCTestCase {
    #if FOTUFILM_VOGEL_ENABLED

    // 24 classic ColorChecker sRGB patches + 6-step grey wedge from -3 EV to +2 EV.
    private static let colorCheckerSRGB: [SIMD3<Float>] = [
        SIMD3(115, 82, 68), SIMD3(194, 150, 130), SIMD3(98, 122, 157),
        SIMD3(87, 108, 67), SIMD3(133, 128, 177), SIMD3(103, 189, 170),
        SIMD3(214, 126, 44), SIMD3(80, 91, 166), SIMD3(193, 90, 99),
        SIMD3(94, 60, 108), SIMD3(157, 188, 64), SIMD3(224, 163, 46),
        SIMD3(56, 61, 150), SIMD3(70, 148, 73), SIMD3(175, 54, 60),
        SIMD3(231, 199, 31), SIMD3(187, 86, 149), SIMD3(8, 133, 161),
        SIMD3(243, 243, 242), SIMD3(200, 200, 200), SIMD3(160, 160, 160),
        SIMD3(122, 122, 122), SIMD3(85, 85, 85), SIMD3(52, 52, 52),
    ]

    /// 6x5 chart of 16x16 flat patches (96x80) in linear Rec.2020:
    /// rows 0..3 = 24 ColorChecker patches, row 4 = 6-step neutral wedge (-3..+2 stops around 0.18).
    private static func makeChartScene() -> (rgba: [Float], width: Int, height: Int, centers: [(Int, Int)]) {
        let cols = 6, rows = 5, patch = 16
        let width = cols * patch, height = rows * patch
        var rgba = [Float](repeating: 1, count: width * height * 4)
        var centers: [(Int, Int)] = []

        var patchColors: [SIMD3<Float>] = colorCheckerSRGB.map { s in
            let linSRGB = SIMD3(
                ColorScience.srgbToLinear(s.x / 255),
                ColorScience.srgbToLinear(s.y / 255),
                ColorScience.srgbToLinear(s.z / 255)
            )
            return ColorScience.linearSRGBToRec2020(linSRGB)
        }
        for step in [-3.0, -2.0, -1.0, 0.0, 1.0, 2.0] as [Float] {
            patchColors.append(SIMD3(repeating: 0.18 * exp2(step)))
        }

        for r in 0..<rows {
            for c in 0..<cols {
                let col = patchColors[r * cols + c]
                centers.append((c * patch + patch / 2, r * patch + patch / 2))
                for py in 0..<patch {
                    for px in 0..<patch {
                        let x = c * patch + px
                        let y = r * patch + py
                        let i = (y * width + x) * 4
                        rgba[i + 0] = col.x
                        rgba[i + 1] = col.y
                        rgba[i + 2] = col.z
                        rgba[i + 3] = 1
                    }
                }
            }
        }
        return (rgba, width, height, centers)
    }

    private static func displayP3LinearToLab(_ p3: SIMD3<Float>) -> SIMD3<Double> {
        let r = Double(max(p3.x, 0)), g = Double(max(p3.y, 0)), b = Double(max(p3.z, 0))
        // Display P3 -> CIE XYZ (D65)
        let x = 0.4865709486 * r + 0.2656676932 * g + 0.1982172852 * b
        let y = 0.2289745641 * r + 0.6917385218 * g + 0.0792869141 * b
        let z = 0.0000000000 * r + 0.0451133819 * g + 1.0439443689 * b
        // D65 reference white
        let xn = 0.9504559270, yn = 1.0, zn = 1.0890577508
        func f(_ t: Double) -> Double {
            t > 216.0 / 24389.0 ? cbrt(t) : (24389.0 / 27.0 * t + 16.0) / 116.0
        }
        let fx = f(x / xn), fy = f(y / yn), fz = f(z / zn)
        return SIMD3(116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz))
    }

    private static func ciede2000(_ lab1: SIMD3<Double>, _ lab2: SIMD3<Double>) -> Double {
        let L1 = lab1.x, a1 = lab1.y, b1 = lab1.z
        let L2 = lab2.x, a2 = lab2.y, b2 = lab2.z
        let C1 = hypot(a1, b1), C2 = hypot(a2, b2)
        let Cbar = 0.5 * (C1 + C2)
        let Cbar7 = pow(Cbar, 7)
        let G = 0.5 * (1.0 - sqrt(Cbar7 / (Cbar7 + pow(25.0, 7))))
        let a1p = (1.0 + G) * a1, a2p = (1.0 + G) * a2
        let C1p = hypot(a1p, b1), C2p = hypot(a2p, b2)
        func hp(_ b: Double, _ ap: Double) -> Double {
            if abs(b) < 1e-12 && abs(ap) < 1e-12 { return 0 }
            let ang = atan2(b, ap) * 180.0 / .pi
            return ang >= 0 ? ang : ang + 360.0
        }
        let h1p = hp(b1, a1p), h2p = hp(b2, a2p)
        let dLp = L2 - L1
        let dCp = C2p - C1p
        var dhp = 0.0
        if C1p * C2p > 1e-12 {
            let diff = h2p - h1p
            if abs(diff) <= 180 { dhp = diff }
            else if diff > 180 { dhp = diff - 360 }
            else { dhp = diff + 360 }
        }
        let dHp = 2.0 * sqrt(C1p * C2p) * sin(dhp * .pi / 360.0)
        let Lbarp = 0.5 * (L1 + L2)
        let Cbarp = 0.5 * (C1p + C2p)
        var hbarp = h1p + h2p
        if C1p * C2p > 1e-12 {
            if abs(h1p - h2p) <= 180 { hbarp = 0.5 * (h1p + h2p) }
            else if h1p + h2p < 360 { hbarp = 0.5 * (h1p + h2p + 360) }
            else { hbarp = 0.5 * (h1p + h2p - 360) }
        }
        let T = 1.0
            - 0.17 * cos((hbarp - 30.0) * .pi / 180.0)
            + 0.24 * cos((2.0 * hbarp) * .pi / 180.0)
            + 0.32 * cos((3.0 * hbarp + 6.0) * .pi / 180.0)
            - 0.20 * cos((4.0 * hbarp - 63.0) * .pi / 180.0)
        let dTheta = 30.0 * exp(-pow((hbarp - 275.0) / 25.0, 2))
        let Cbarp7 = pow(Cbarp, 7)
        let RC = 2.0 * sqrt(Cbarp7 / (Cbarp7 + pow(25.0, 7)))
        let L50 = Lbarp - 50.0
        let SL = 1.0 + (0.015 * L50 * L50) / sqrt(20.0 + L50 * L50)
        let SC = 1.0 + 0.045 * Cbarp
        let SH = 1.0 + 0.015 * Cbarp * T
        let RT = -sin(2.0 * dTheta * .pi / 180.0) * RC
        let tL = dLp / SL, tC = dCp / SC, tH = dHp / SH
        return sqrt(tL * tL + tC * tC + tH * tH + RT * tC * tH)
    }

    private static func srgbDecode(_ u: UInt8) -> Float {
        ColorScience.srgbToLinear(Float(u) / 255.0)
    }

    func testBaselineHalideVsVogelNegativeConversionMatrix() throws {
        let engine = try HostEngine()
        let chart = Self.makeChartScene()

        struct Case {
            let label: String
            let stockID: String
            let configure: (inout FotufilmEngine.Options) -> Void
        }

        let cases: [Case] = [
            Case(label: "portra400 / screen(ref)", stockID: "portra400") {
                $0.paper = .screen; $0.digitalReference = .referenceExposure
            },
            Case(label: "portra400 / screen(graded)", stockID: "portra400") {
                $0.paper = .screen; $0.digitalReference = .gradedPrint
            },
            Case(label: "portra400 / screen(auto)", stockID: "portra400") {
                $0.paper = .screen; $0.digitalReference = .autoLevels
            },
            Case(label: "portra400 / labScan(look=1)", stockID: "portra400") {
                $0.paper = .labScan; $0.labScanLook = 1.0
            },
            Case(label: "portra400 / labScan(look=0)", stockID: "portra400") {
                $0.paper = .labScan; $0.labScanLook = 0.0
            },
            Case(label: "gold200 / labScan(look=1)", stockID: "gold200") {
                $0.paper = .labScan; $0.labScanLook = 1.0
            },
            Case(label: "vision500t / telecine", stockID: "vision500t") {
                $0.paper = .telecine
            },
            Case(label: "portra400 / ektacolorEdge(clean)", stockID: "portra400") {
                $0.paper = .ektacolorEdge; $0.printSurface = .clean
            },
            Case(label: "portra400 / ektacolorEdge(glossy)", stockID: "portra400") {
                $0.paper = .ektacolorEdge; $0.printSurface = .glossy
            },
            Case(label: "portra400 / ektacolorEdge(printer)", stockID: "portra400") {
                $0.paper = .ektacolorEdge
                $0.printer = PrinterProfile(lampKelvin: 3200, exposureEV: 0, magenta: 0.55, yellow: 0.35)
            },
            Case(label: "portra400 / enduraPremier", stockID: "portra400") {
                $0.paper = .enduraPremier
            },
            Case(label: "gold200 / crystalArchive", stockID: "gold200") {
                $0.paper = .crystalArchive
            },
            Case(label: "vision500t / vision2383", stockID: "vision500t") {
                $0.paper = .vision2383
            },
            Case(label: "vision250d / eternaCP", stockID: "vision250d") {
                $0.paper = .eternaCP
            },
            Case(label: "pro400h / ektacolorEdge", stockID: "pro400h") {
                $0.paper = .ektacolorEdge
            },
            Case(label: "portra400 / negative(lightBox)", stockID: "portra400") {
                $0.paper = .negative; $0.negativeViewing = .lightBox
            },
            Case(label: "portra400 / negative(scanner)", stockID: "portra400") {
                $0.paper = .negative; $0.negativeViewing = .scanner
            },
            Case(label: "hp5plus400 / screen(graded)", stockID: "hp5plus400") {
                $0.paper = .screen; $0.digitalReference = .gradedPrint
            },
        ]

        func pad(_ s: String, _ width: Int) -> String {
            s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
        }
        print("\n=== HALIDE vs VOGEL NEGATIVE COLOR CONVERSION BENCHMARK ===")
        print("\(pad("Case", 36)) |  MAE/255 |  Mean dE |   Max dE |  Grey dE")
        print(String(repeating: "-", count: 80))

        for c in cases {
            let stock = try XCTUnwrap(engine.stock(c.stockID))
            var opts = FotufilmEngine.Options()
            opts.grainScale = 0
            opts.halationScale = 0
            c.configure(&opts)

            var hOut = [UInt8](repeating: 0, count: chart.width * chart.height * 4)
            var vOut = [UInt8](repeating: 0, count: chart.width * chart.height * 4)
            try hOut.withUnsafeMutableBytes { buf in
                try engine.develop(
                    chart.rgba, width: chart.width, height: chart.height,
                    film: stock, options: opts, engineOverride: .halide,
                    into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                                rowBytes: chart.width * 4, capacity: buf.count))
            }
            try vOut.withUnsafeMutableBytes { buf in
                try engine.develop(
                    chart.rgba, width: chart.width, height: chart.height,
                    film: stock, options: opts, engineOverride: .vogel,
                    into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                                rowBytes: chart.width * 4, capacity: buf.count))
            }

            var maeSum = 0.0
            var deSum = 0.0
            var deMax = 0.0
            var greyDeSum = 0.0
            var greyCount = 0
            for (idx, (cx, cy)) in chart.centers.enumerated() {
                let off = (cy * chart.width + cx) * 4
                let hr = hOut[off], hg = hOut[off + 1], hb = hOut[off + 2]
                let vr = vOut[off], vg = vOut[off + 1], vb = vOut[off + 2]
                maeSum += (abs(Double(hr) - Double(vr)) + abs(Double(hg) - Double(vg)) + abs(Double(hb) - Double(vb))) / 3.0
                let hLab = Self.displayP3LinearToLab(SIMD3(Self.srgbDecode(hr), Self.srgbDecode(hg), Self.srgbDecode(hb)))
                let vLab = Self.displayP3LinearToLab(SIMD3(Self.srgbDecode(vr), Self.srgbDecode(vg), Self.srgbDecode(vb)))
                let de = Self.ciede2000(hLab, vLab)
                deSum += de
                deMax = max(deMax, de)
                if idx >= 18 { // 6 neutral CC patches + 6 grey wedge patches
                    greyDeSum += de
                    greyCount += 1
                }
            }
            let n = Double(chart.centers.count)
            let meanDe = deSum / n
            print(String(format: "%@ | %8.2f | %8.2f | %8.2f | %8.2f",
                         pad(c.label, 36),
                         maeSum / n, meanDe, deMax, greyDeSum / Double(max(greyCount, 1))))
            XCTAssertLessThan(meanDe, 1.0, "Vogel vs Halide parity exceeded 1.0 Mean dE00 on \(c.label)")
        }

        // Also test scanned negative printScan Halide vs Vogel (linear 3x3 parity mode)!
        print("\n=== SCANNED NEGATIVE printScan BENCHMARK (Sony A7CII + White LED) ===")
        for stockID in ["portra400", "gold200", "vision500t"] {
            let stock = try XCTUnwrap(engine.stock(stockID))
            let setup = NegativeScanSetup(light: .white, camera: .profile("sony-ilce-7cm2"))
            let model = NegativeScanModel(stock: stock, setup: setup)
            let weights = model.weights(separation: 1)
            let cal = try ApproximateNegativeScan(stock: stock, border: model.clear, weights: weights)

            let cols = 6, rows = 4, patch = 8
            let sw = cols * patch, sh = rows * patch
            var scanRGBA = [Float](repeating: 1, count: sw * sh * 4)
            let patches = NegativeScanModel.patches(stock: stock)
            let chosen = Array(patches.prefix(cols * rows))
            var centers: [(Int, Int)] = []
            for idx in 0..<chosen.count {
                let r = idx / cols, c = idx % cols
                centers.append((c * patch + patch / 2, r * patch + patch / 2))
                let s = model.sample(density: chosen[idx].density)
                for py in 0..<patch {
                    for px in 0..<patch {
                        let off = ((r * patch + py) * sw + (c * patch + px)) * 4
                        scanRGBA[off + 0] = s.x
                        scanRGBA[off + 1] = s.y
                        scanRGBA[off + 2] = s.z
                        scanRGBA[off + 3] = 1
                    }
                }
            }

            for paper in [PrintPaper.screen, .ektacolorEdge, .labScan] {
                var opts = FotufilmEngine.Options()
                opts.paper = paper
                opts.digitalReference = .gradedPrint
                var hOut = [Float](repeating: 0, count: sw * sh * 4)
                var vOut = [Float](repeating: 0, count: sw * sh * 4)
                for (eng, target) in [(HostRenderEngine.halide, 0), (.vogel, 1)] {
                    var buf = [Float](repeating: 0, count: sw * sh * 4)
                    try engine.printScan(
                        width: sw, height: sh, stock: stock, options: opts,
                        calibration: cal, engineOverride: eng,
                        readScan: { r, dst in
                            scanRGBA.withUnsafeBufferPointer {
                                dst.baseAddress!.update(from: $0.baseAddress! + r.lowerBound * sw * 4,
                                                        count: r.count * sw * 4)
                            }
                        },
                        writeRows: { r, src in
                            buf.withUnsafeMutableBufferPointer {
                                ($0.baseAddress! + r.lowerBound * sw * 4)
                                    .update(from: src.baseAddress!, count: r.count * sw * 4)
                            }
                        })
                    if target == 0 { hOut = buf } else { vOut = buf }
                }
                var deSum = 0.0, deMax = 0.0
                for (cx, cy) in centers {
                    let off = (cy * sw + cx) * 4
                    let hLab = Self.displayP3LinearToLab(SIMD3(hOut[off], hOut[off + 1], hOut[off + 2]))
                    let vLab = Self.displayP3LinearToLab(SIMD3(vOut[off], vOut[off + 1], vOut[off + 2]))
                    let de = Self.ciede2000(hLab, vLab)
                    deSum += de
                    deMax = max(deMax, de)
                }
                let lbl = "\(stockID) / \(paper.rawValue)"
                let meanDe = deSum / Double(centers.count)
                print(String(format: "%@ | Mean dE = %6.2f | Max dE = %6.2f",
                             pad(lbl, 36), meanDe, deMax))
                XCTAssertLessThan(meanDe, 0.25, "Vogel vs Halide printScan parity exceeded 0.25 Mean dE00 on \(lbl)")
            }
        }
    }

    /// Closed-loop roundtrip verification:
    /// Positive Scene -> Film Negative Densities -> Realistic Physical Camera Negative Scan
    /// (81-band backlight + orange mask + image dyes + Bayer CMOS + signed RAW decoder matrix +
    /// lens stray-light flare + scanner exposure scale) -> Slang GPU 33^3 Nonlinear Unmix -> Positive,
    /// compared directly against Direct (Positive -> Film Sim -> Positive) AND Halide's linear 3x3 roundtrip!
    func testClosedLoopSimulatedNegativeScanRoundtrip() throws {
        let engine = try HostEngine()
        let chart = Self.makeChartScene()
        var sceneBuf = ImageBuffer(width: chart.width, height: chart.height)
        for i in 0..<(chart.width * chart.height) {
            sceneBuf.planes[0][i] = chart.rgba[i * 4 + 0]
            sceneBuf.planes[1][i] = chart.rgba[i * 4 + 1]
            sceneBuf.planes[2][i] = chart.rgba[i * 4 + 2]
        }

        func pad(_ s: String, _ width: Int) -> String {
            s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
        }
        print("\n=== CLOSED-LOOP ROUNDTRIP: Direct Film Sim vs Simulated Real-World Camera Negative Scan ===")
        print("\(pad("Stock / Setup / Medium", 46)) | Vogel NL dE (Max) | Halide Lin dE (Max)")
        print(String(repeating: "-", count: 88))

        let configs: [(stockID: String, setup: NegativeScanSetup, setupName: String, paper: PrintPaper)] = [
            ("portra400",  NegativeScanSetup(light: .white,   camera: .profile("sony-ilce-7cm2")), "A7CII+WhiteLED",   .screen),
            ("portra400",  NegativeScanSetup(light: .white,   camera: .profile("sony-ilce-7cm2")), "A7CII+WhiteLED",   .labScan),
            ("portra400",  NegativeScanSetup(light: .white,   camera: .profile("sony-ilce-7cm2")), "A7CII+WhiteLED",   .ektacolorEdge),
            ("portra400",  NegativeScanSetup(light: .halogen, camera: .generic),                   "GenCMOS+Halogen",  .screen),
            ("gold200",    NegativeScanSetup(light: .white,   camera: .generic),                   "GenCMOS+WhiteLED", .labScan),
            ("vision500t", NegativeScanSetup(light: .white,   camera: .profile("sony-ilce-7cm2")), "A7CII+WhiteLED",   .screen),
            ("vision500t", NegativeScanSetup(light: .halogen, camera: .profile("sony-ilce-7cm2")), "A7CII+Halogen",    .vision2383),
        ]

        for cfg in configs {
            let stock = try XCTUnwrap(engine.stock(cfg.stockID))

            // 2. Develop negative film densities (exact sensitometry + DIR couplers, stage == .negative)
            var directOpts = FotufilmEngine.Options()
            directOpts.paper = cfg.paper
            directOpts.digitalReference = .gradedPrint
            directOpts.grainScale = 0
            directOpts.halationScale = 0
            directOpts.labScanDodging = 0

            var negOpts = directOpts
            negOpts.stage = .negative
            let negDens = FotufilmEngine(stock: stock, options: negOpts).process(linearRGB: sceneBuf)

            // 1. Direct ground truth: Positive -> Film Sim -> Positive (linear Display P3).
            //    For Lab Scan, printScan uses the fixed Lab Scan profile (stage == .print does not
            //    re-meter scene stops), so compare against the exact noiseless negative printed on
            //    Lab Scan (stage == .print) for an apples-to-apples unmixing benchmark!
            var directP3 = [Float](repeating: 0, count: chart.width * chart.height * 4)
            if cfg.paper == .labScan {
                var directLabOpts = directOpts
                directLabOpts.stage = .print
                let directBuf = FotufilmEngine(stock: stock, options: directLabOpts).process(linearRGB: negDens)
                for i in 0..<(chart.width * chart.height) {
                    directP3[i * 4 + 0] = directBuf.planes[0][i]
                    directP3[i * 4 + 1] = directBuf.planes[1][i]
                    directP3[i * 4 + 2] = directBuf.planes[2][i]
                    directP3[i * 4 + 3] = 1
                }
            } else {
                try directP3.withUnsafeMutableBytes { buf in
                    try engine.develop(
                        chart.rgba, width: chart.width, height: chart.height,
                        film: stock, options: directOpts, engineOverride: .halide,
                        into: .init(maxEdge: 0, format: .rgba32FloatLinearP3, pixels: buf.baseAddress!,
                                    rowBytes: chart.width * 16, capacity: buf.count))
                }
            }

            // 3. Simulate realistic physical camera negative scan:
            //    81-band lamp * orange mask * image dyes * camera CMOS * signed decoder matrix
            //    + 0.72x scanner exposure + 0.4% lens/gate stray-light flare!
            let model = NegativeScanModel(stock: stock, setup: cfg.setup)
            let scanExposure: Float = 0.72
            let flare = model.clear * (scanExposure * 0.004)
            let border = model.clear * scanExposure + flare
            var scanRGBA = [Float](repeating: 1, count: chart.width * chart.height * 4)
            for i in 0..<(chart.width * chart.height) {
                let d = [negDens.planes[0][i], negDens.planes[1][i], negDens.planes[2][i]]
                let s = model.sample(density: d) * scanExposure + flare
                scanRGBA[i * 4 + 0] = s.x
                scanRGBA[i * 4 + 1] = s.y
                scanRGBA[i * 4 + 2] = s.z
                scanRGBA[i * 4 + 3] = 1
            }

            // 4. Build calibration via ApproximateNegativeScan.balance (populates both Halide linear
            //    weights AND Vogel spectralUnmix for GPU 33^3 signed-lobe nonlinear unmixing!)
            let bal = ApproximateNegativeScan.balance(
                stock: stock, setup: cfg.setup, separation: 1, mode: .none, tones: .init())
            let cal = try ApproximateNegativeScan(
                stock: stock, border: border, gains: bal.gains, exposure: bal.exposure,
                weights: bal.weights, flare: flare, spectralUnmix: bal.spectralUnmix)

            var printOpts = FotufilmEngine.Options()
            printOpts.paper = cfg.paper
            printOpts.digitalReference = .gradedPrint
            printOpts.grainScale = 0
            printOpts.halationScale = 0
            printOpts.labScanDodging = 0

            var vogelRT = [Float](repeating: 0, count: chart.width * chart.height * 4)
            var halideRT = [Float](repeating: 0, count: chart.width * chart.height * 4)
            for (eng, isVogel) in [(HostRenderEngine.vogel, true), (.halide, false)] {
                var buf = [Float](repeating: 0, count: chart.width * chart.height * 4)
                try engine.printScan(
                    width: chart.width, height: chart.height, stock: stock, options: printOpts,
                    calibration: cal, engineOverride: eng,
                    readScan: { r, dst in
                        scanRGBA.withUnsafeBufferPointer {
                            dst.baseAddress!.update(from: $0.baseAddress! + r.lowerBound * chart.width * 4,
                                                    count: r.count * chart.width * 4)
                        }
                    },
                    writeRows: { r, src in
                        buf.withUnsafeMutableBufferPointer {
                            ($0.baseAddress! + r.lowerBound * chart.width * 4)
                                .update(from: src.baseAddress!, count: r.count * chart.width * 4)
                        }
                    })
                if isVogel { vogelRT = buf } else { halideRT = buf }
            }

            var vSum = 0.0, vMax = 0.0, hSum = 0.0, hMax = 0.0
            for (cx, cy) in chart.centers {
                let off = (cy * chart.width + cx) * 4
                let dLab = Self.displayP3LinearToLab(SIMD3(directP3[off], directP3[off + 1], directP3[off + 2]))
                let vLab = Self.displayP3LinearToLab(SIMD3(vogelRT[off], vogelRT[off + 1], vogelRT[off + 2]))
                let hLab = Self.displayP3LinearToLab(SIMD3(halideRT[off], halideRT[off + 1], halideRT[off + 2]))
                let vDe = Self.ciede2000(dLab, vLab)
                let hDe = Self.ciede2000(dLab, hLab)
                vSum += vDe; vMax = max(vMax, vDe)
                hSum += hDe; hMax = max(hMax, hDe)
            }
            let n = Double(chart.centers.count)
            let vMean = vSum / n, hMean = hSum / n
            let lbl = "\(cfg.stockID) / \(cfg.setupName) / \(cfg.paper.rawValue)"
            print(String(format: "%@ | %6.2f (%6.2f)   | %6.2f (%6.2f)",
                         pad(lbl, 46), vMean, vMax, hMean, hMax))
            XCTAssertLessThan(vMean, 0.80, "Vogel Slang nonlinear roundtrip should match Direct Film Sim (<0.80 dE00) on \(lbl)")
            XCTAssertLessThan(vMean, hMean * 0.50, "Vogel Slang 33^3 nonlinear roundtrip should beat Halide linear 3x3 by >2x on \(lbl)")
        }
    }
    #endif
}
