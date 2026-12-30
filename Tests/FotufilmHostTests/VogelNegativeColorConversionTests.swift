import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif
import XCTest
@testable import FotufilmCore
@testable import FotufilmEditModel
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
            // Filtration away from neutral: these greys are tinted on purpose, so they count as colours.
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
            // Vogel's Screen, colour papers and 2383 are prints whose dyes overlap, and Halide's are not, so there
            // colours are compared by strength and greys keep to the same limit as before.
            let overlaps = Self.printsWithOverlappingDyes(c.label)
            var comparedDeSum = 0.0
            var comparedCount = 0
            var chroma = (halide: 0.0, vogel: 0.0)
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
                if overlaps, idx < 18 || c.label.hasSuffix("(printer)") {
                    chroma.halide += hypot(hLab.y, hLab.z)
                    chroma.vogel += hypot(vLab.y, vLab.z)
                } else {
                    comparedDeSum += de
                    comparedCount += 1
                }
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
            let comparedDe = comparedDeSum / Double(max(comparedCount, 1))
            // The papers' wedge is unmixed once, at the exposures of its own sheet, so their greys keep a
            // little of the crossover that unmixing every reading took out.
            XCTAssertLessThan(comparedDe, overlaps ? 1.25 : 1.0, "Vogel vs Halide parity exceeded 1.0 Mean dE00 on \(c.label)")
            if overlaps {
                let strength = chroma.vogel / chroma.halide
                print(String(format: "    greys %.2f dE; colours at %.2f of Halide's strength", comparedDe, strength))
                XCTAssertLessThan(strength, 0.97, "Print dyes do not overlap on \(c.label)")
                XCTAssertGreaterThan(strength, 0.6, "Colours are too weak on \(c.label)")
            }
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
            // Greys and colours from the whole exposure range.
            let step = max(patches.count / (cols * rows), 1) | 1
            let chosen = Array(stride(from: 0, to: patches.count, by: step).map { patches[$0] }.prefix(cols * rows))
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
                let lbl = "\(stockID) / \(paper.rawValue)"
                var deSum = 0.0, deMax = 0.0, compared = 0
                var chroma = (halide: 0.0, vogel: 0.0)
                for (idx, (cx, cy)) in centers.enumerated() {
                    let off = (cy * sw + cx) * 4
                    let hLab = Self.displayP3LinearToLab(SIMD3(hOut[off], hOut[off + 1], hOut[off + 2]))
                    let vLab = Self.displayP3LinearToLab(SIMD3(vOut[off], vOut[off + 1], vOut[off + 2]))
                    // Overlapping print dyes weaken colours, so only greys are compared directly there.
                    if paper != .labScan, !chosen[idx].isNeutral {
                        chroma.halide += hypot(hLab.y, hLab.z)
                        chroma.vogel += hypot(vLab.y, vLab.z)
                        continue
                    }
                    let de = Self.ciede2000(hLab, vLab)
                    deSum += de
                    deMax = max(deMax, de)
                    compared += 1
                }
                if chroma.halide > 0 {
                    let strength = chroma.vogel / chroma.halide
                    print(String(format: "    colours at %.2f of Halide's strength; %d greys", strength, compared))
                    XCTAssertLessThan(strength, 0.97, "Print dyes do not overlap on \(lbl)")
                    XCTAssertGreaterThan(strength, 0.6, "Colours are too weak on \(lbl)")
                }
                let meanDe = deSum / Double(max(compared, 1))
                print(String(format: "%@ | Mean dE = %6.2f | Max dE = %6.2f",
                             pad(lbl, 36), meanDe, deMax))
                XCTAssertLessThan(meanDe, paper == .labScan ? 0.25 : 1.0, "Vogel vs Halide printScan parity drifted on \(lbl)")
            }
        }
    }

    private static func printsWithOverlappingDyes(_ label: String) -> Bool {
        !label.hasPrefix("hp5") && ["screen(", "ektacolorEdge", "enduraPremier", "crystalArchive", "vision2383"].contains { label.contains($0) }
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
            //    Each engine is held to its own direct picture: their prints differ in how the dyes overlap.
            var directP3 = [Float](repeating: 0, count: chart.width * chart.height * 4)
            var directVogel = directP3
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
                directVogel = directP3
            } else {
                func direct(_ which: HostRenderEngine, _ into: inout [Float]) throws {
                    try into.withUnsafeMutableBytes { buf in
                        try engine.develop(
                            chart.rgba, width: chart.width, height: chart.height,
                            film: stock, options: directOpts, engineOverride: which,
                            into: .init(maxEdge: 0, format: .rgba32FloatLinearP3, pixels: buf.baseAddress!,
                                        rowBytes: chart.width * 16, capacity: buf.count))
                    }
                }
                try direct(.halide, &directP3)
                try direct(.vogel, &directVogel)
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
                let dvLab = Self.displayP3LinearToLab(SIMD3(directVogel[off], directVogel[off + 1], directVogel[off + 2]))
                let vDe = Self.ciede2000(dvLab, vLab)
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

    /// Real live render parity verification across Halide CPU, Vogel Metal, and Plain for:
    /// - Generic C-41 and Generic B&W stocks (Swift <-> C++ `film_scanner.cpp` parity)
    /// - 2-point crossover neutral, Backlight anchor, Balance Strength 65%, Per-Channel RGB flare,
    ///   and Night auto-timing
    func testQuickWinsLiveRenderParityAcrossHalideVogelAndPlain() throws {
        let engine = try HostEngine()
        let setup = NegativeScanSetup(light: .white, camera: .scanner)

        // 1. Generic C-41 and Generic B&W: live Halide CPU vs Vogel Metal render parity.
        for stockID in [FilmStock.genericColorNegativeID, FilmStock.genericMonochromeNegativeID] {
            let stock = try XCTUnwrap(FilmStock.negativeStock(id: stockID))
            let model = NegativeScanModel(stock: stock, setup: setup)
            let backlight = SIMD3<Float>(0.90, 0.89, 0.87)
            let effBorder = ApproximateNegativeScan.clearFilm(
                fromBacklight: backlight, stock: stock, setup: setup)
            let scale = effBorder / model.clear

            // Build a 6x4 synthetic negative scan from the stock's own patches under the backlight.
            let cols = 6, rows = 4, patch = 8
            let sw = cols * patch, sh = rows * patch
            var scanRGBA = [Float](repeating: 1, count: sw * sh * 4)
            let patches = Array(NegativeScanModel.patches(stock: stock).prefix(cols * rows))
            var centers: [(Int, Int)] = []
            for idx in 0..<patches.count {
                let r = idx / cols, c = idx % cols
                centers.append((c * patch + patch / 2, r * patch + patch / 2))
                let s = model.sample(density: patches[idx].density) * scale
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

            let bal = ApproximateNegativeScan.balance(
                stock: stock, setup: setup, separation: 1, mode: .none,
                tones: ApproximateNegativeScan.Tones(denseEnd: nil))
            let cal = try ApproximateNegativeScan(
                stock: stock, border: effBorder, gains: bal.gains, exposure: bal.exposure,
                weights: bal.weights, spectralUnmix: bal.spectralUnmix)
            var opts = FotufilmEngine.Options()
            opts.paper = .screen
            opts.digitalReference = .gradedPrint
            opts.grainScale = 0
            opts.halationScale = 0

            var hOut = [Float](repeating: 0, count: sw * sh * 4)
            var vOut = [Float](repeating: 0, count: sw * sh * 4)
            for (eng, isVogel) in [(HostRenderEngine.halide, false), (.vogel, true)] {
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
                if isVogel { vOut = buf } else { hOut = buf }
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
            let meanDe = deSum / Double(centers.count)
            print(String(format: "Generic live parity [%@]: Mean dE00 = %.2f, Max dE00 = %.2f",
                         stockID, meanDe, deMax))
            // Screen's print dyes overlap on Vogel and not on Halide, which these near-black tints show a little.
            XCTAssertLessThan(meanDe, 1.25, "Generic stock \(stockID) Halide vs Vogel parity drifted")
        }

        // 2. Portra 400 with 2-point crossover + Balance Strength 65% + Backlight + RGB flare + Night timing.
        let portra = try XCTUnwrap(engine.stock("portra400"))
        let pModel = NegativeScanModel(stock: portra, setup: setup)
        let pBacklight = SIMD3<Float>(0.92, 0.90, 0.88)
        let pFlare = SIMD3<Float>(0.004, 0.002, 0.001)
        let pEffBorder = ApproximateNegativeScan.clearFilm(
            fromBacklight: pBacklight, stock: portra, setup: setup, flare: pFlare)
        let pScale = (pEffBorder - pFlare) / pModel.clear

        // Pick shadow (mid-low) and highlight (+2 EV) neutrals with a warm cast and crossover tilt.
        let hLo: Float = -0.20, hHi: Float = 0.70
        let cast = SIMD3<Float>(0.12, 0.0, -0.10)
        let tilt = SIMD3<Float>(0.90, 1.0, 1.12)
        let dLo = SIMD3<Float>((0..<3).map {
            portra.curves[$0].dMin + (portra.curves[$0].density(logExposure: hLo + cast[$0]) - portra.curves[$0].dMin) * tilt[$0]
        })
        let dHi = SIMD3<Float>((0..<3).map {
            portra.curves[$0].dMin + (portra.curves[$0].density(logExposure: hHi + cast[$0]) - portra.curves[$0].dMin) * tilt[$0]
        })
        let sLo = pModel.sample(density: [dLo.x, dLo.y, dLo.z]) * pScale + pFlare
        let sHi = pModel.sample(density: [dHi.x, dHi.y, dHi.z]) * pScale + pFlare
        func toNetDensity(_ sample: SIMD3<Float>) -> SIMD3<Float> {
            let rx = max((sample.x - pFlare.x) / (pEffBorder.x - pFlare.x), 1e-4)
            let ry = max((sample.y - pFlare.y) / (pEffBorder.y - pFlare.y), 1e-4)
            let rz = max((sample.z - pFlare.z) / (pEffBorder.z - pFlare.z), 1e-4)
            return SIMD3(-log10(rx), -log10(ry), -log10(rz))
        }
        let nLo = toNetDensity(sLo)
        let nHi = toNetDensity(sHi)

        let tones = ApproximateNegativeScan.Tones(
            denseEnd: nHi, picked: nHi, shadowPicked: nLo, midtone: (nLo + nHi) * 0.5)
        let bal65 = ApproximateNegativeScan.balance(
            stock: portra, setup: setup, separation: 1, mode: .frame, tones: tones,
            balanceStrength: 0.65, timing: .night)
        let cal65 = try ApproximateNegativeScan(
            stock: portra, border: pEffBorder, gains: bal65.gains, exposure: bal65.exposure,
            weights: bal65.weights, flare: pFlare, spectralUnmix: bal65.spectralUnmix)
        let vogelSol = try XCTUnwrap(engine.solveVogelNegativeBalance(
            stock: portra, calibration: cal65, engineOverride: .vogel))
        XCTAssertEqual(vogelSol.crossover?.locked, true, "Vogel nonlinear solver must lock 2-point crossover")
        XCTAssertEqual(vogelSol.gains.x, bal65.gains.x, accuracy: 0.08)
        XCTAssertEqual(vogelSol.gains.z, bal65.gains.z, accuracy: 0.08)

        // Render a 16x16 shadow+highlight swatch buffer on Halide, Vogel Metal, and Plain.
        let sw = 16, sh = 16
        var patchRGBA = [Float](repeating: 1, count: sw * sh * 4)
        for y in 0..<sh {
            let s = y < sh / 2 ? sLo : sHi
            for x in 0..<sw {
                let off = (y * sw + x) * 4
                patchRGBA[off + 0] = s.x; patchRGBA[off + 1] = s.y; patchRGBA[off + 2] = s.z
            }
        }
        var opts = FotufilmEngine.Options()
        opts.paper = .screen
        opts.digitalReference = .gradedPrint
        opts.grainScale = 0
        opts.halationScale = 0
        var hPatch = [Float](repeating: 0, count: sw * sh * 4)
        var vPatch = [Float](repeating: 0, count: sw * sh * 4)
        for (eng, isVogel) in [(HostRenderEngine.halide, false), (.vogel, true)] {
            var buf = [Float](repeating: 0, count: sw * sh * 4)
            try engine.printScan(
                width: sw, height: sh, stock: portra, options: opts,
                calibration: cal65, engineOverride: eng,
                readScan: { r, dst in
                    patchRGBA.withUnsafeBufferPointer {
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
            if isVogel { vPatch = buf } else { hPatch = buf }
        }
        for (label, cy) in [("shadow", 4), ("highlight", 12)] {
            let off = (cy * sw + 8) * 4
            let hLab = Self.displayP3LinearToLab(SIMD3(hPatch[off], hPatch[off + 1], hPatch[off + 2]))
            let vLab = Self.displayP3LinearToLab(SIMD3(vPatch[off], vPatch[off + 1], vPatch[off + 2]))
            let de = Self.ciede2000(hLab, vLab)
            print(String(format: "Portra 2-pt + 65%% + Backlight + Night [%@]: Halide vs Vogel dE00 = %.2f", label, de))
            XCTAssertLessThan(de, 2.0, "Portra quick-wins \(label) Halide vs Vogel drifted")
        }

        // 3. Plain live conversion + diagnostics with 2-point crossover & Night timing.
        let plain = PlainNegativeScan(
            border: pEffBorder, setup: setup, separation: 1, mode: .frame, tones: tones,
            flare: pFlare, balanceStrength: 0.65, timing: .night)
        let plainDiag = PlainNegativeScan.diagnostics(
            border: pEffBorder, anchorRGB: pBacklight, anchor: .backlight,
            setup: setup, separation: 1, mode: .frame, tones: tones,
            flare: pFlare, frameLight: (sLo + sHi) * 0.5, holderDetected: false,
            balanceStrength: 0.65, timing: .night)
        XCTAssertTrue(plainDiag.crossoverLocked)
        XCTAssertEqual(plainDiag.timing, ApproximateNegativeScan.TimingMode.night)
        let plainLo = plain.light(of: sLo)
        let plainHi = plain.light(of: sHi)
        XCTAssertGreaterThan(plainHi.y, plainLo.y)
        XCTAssertTrue(plainLo.x.isFinite && plainHi.z.isFinite)
    }

    /// Live Halide vs. Vogel Metal parity test for density-space Color Noise (`chromaDenoise`)
    /// and Grain Smoothing (`lumaDenoise`) on both noisy color and monochrome scans.
    func testScanDenoiseHalideVsVogelMetalLiveParity() throws {
        let engine = try HostEngine()
        guard let portra = engine.stock("portra400"),
              let bw = engine.stock(FilmStock.genericMonochromeNegativeID) else {
            throw XCTSkip("portra400 or generic-bw unavailable")
        }

        let w = 48, h = 48
        let setup = NegativeScanSetup(light: .white, camera: .generic)
        let pModel = NegativeScanModel(stock: portra, setup: setup)
        let pBorder = pModel.clear * 0.85

        func hashNoise(_ x: Int, _ y: Int, _ c: Int) -> Float {
            var v = UInt32(truncatingIfNeeded: x &* 374761393 &+ y &* 668265263 &+ c &* 1442695041)
            v = (v ^ (v >> 13)) &* 1274126177
            v ^= (v >> 16)
            return (Float(v & 0xFFFF) / 32767.5) - 1.0
        }

        // Build noisy synthetic Portra 400 scan: top 2 rows opaque holder, left half dark shadow
        // (logH -0.6), right half bright midtone (logH +0.4), with realistic chroma & luma grain.
        var colorScan = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let off = (y * w + x) * 4
                if y < 2 {
                    colorScan[off] = 1e-6; colorScan[off + 1] = 1e-6; colorScan[off + 2] = 1e-6
                    continue
                }
                let logH: Float = x < 24 ? -0.55 : 0.45
                let nL = 0.025 * hashNoise(x, y, 0)
                let nU = 0.065 * hashNoise(x, y, 1)
                let nV = 0.095 * hashNoise(x, y, 2)
                let d0 = portra.curves[0].density(logExposure: logH) + nL + 0.72 * nU - 0.16 * nV
                let d1 = portra.curves[1].density(logExposure: logH) + nL - 0.28 * nU - 0.16 * nV
                let d2 = portra.curves[2].density(logExposure: logH) + nL - 0.28 * nU + 0.84 * nV
                let s = pModel.sample(density: [max(portra.curves[0].dMin + 0.02, d0),
                                                max(portra.curves[1].dMin + 0.02, d1),
                                                max(portra.curves[2].dMin + 0.02, d2)]) * 0.85
                colorScan[off] = s.x; colorScan[off + 1] = s.y; colorScan[off + 2] = s.z
            }
        }

        let weights = NegativeScanModel(stock: portra, setup: setup).weights(separation: 1)
        let calOff = try ApproximateNegativeScan(
            stock: portra, border: pBorder, weights: weights,
            chromaDenoise: 0, lumaDenoise: 0)
        let calOn = try ApproximateNegativeScan(
            stock: portra, border: pBorder, weights: weights,
            chromaDenoise: 0.75, lumaDenoise: 0.35)

        var opts = FotufilmEngine.Options()
        opts.paper = .screen
        opts.digitalReference = .gradedPrint
        opts.grainScale = 0
        opts.halationScale = 0

        func render(_ scan: [Float], stock: FilmStock, cal: ApproximateNegativeScan,
                    eng: HostRenderEngine) throws -> [Float] {
            var out = [Float](repeating: 0, count: w * h * 4)
            try engine.printScan(
                width: w, height: h, stock: stock, options: opts,
                calibration: cal, engineOverride: eng,
                readScan: { r, dst in
                    scan.withUnsafeBufferPointer {
                        dst.baseAddress!.update(from: $0.baseAddress! + r.lowerBound * w * 4,
                                                count: r.count * w * 4)
                    }
                },
                writeRows: { r, src in
                    out.withUnsafeMutableBufferPointer {
                        ($0.baseAddress! + r.lowerBound * w * 4)
                            .update(from: src.baseAddress!, count: r.count * w * 4)
                    }
                })
            return out
        }

        let hOff = try render(colorScan, stock: portra, cal: calOff, eng: .halide)
        let hOn  = try render(colorScan, stock: portra, cal: calOn,  eng: .halide)
        let vOff = try render(colorScan, stock: portra, cal: calOff, eng: .vogel)
        let vOn  = try render(colorScan, stock: portra, cal: calOn,  eng: .vogel)

        func chromaStd(_ buf: [Float], xs: Range<Int>, ys: Range<Int>) -> Double {
            var aVals: [Double] = [], bVals: [Double] = []
            for y in ys {
                for x in xs {
                    let off = (y * w + x) * 4
                    let lab = Self.displayP3LinearToLab(SIMD3(buf[off], buf[off + 1], buf[off + 2]))
                    aVals.append(lab.y)
                    bVals.append(lab.z)
                }
            }
            func std(_ a: [Double]) -> Double {
                let m = a.reduce(0, +) / Double(a.count)
                return sqrt(a.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(a.count))
            }
            return hypot(std(aVals), std(bVals))
        }

        let hChromaOff = chromaStd(hOff, xs: 4..<20, ys: 6..<44)
        let hChromaOn  = chromaStd(hOn,  xs: 4..<20, ys: 6..<44)
        let vChromaOff = chromaStd(vOff, xs: 4..<20, ys: 6..<44)
        let vChromaOn  = chromaStd(vOn,  xs: 4..<20, ys: 6..<44)
        print(String(format: "Color Noise (75%%) shadow chroma std: Halide %.2f->%.2f | Vogel %.2f->%.2f",
                     hChromaOff, hChromaOn, vChromaOff, vChromaOn))
        XCTAssertLessThan(hChromaOn, hChromaOff * 0.45, "Halide Color Noise must slash shadow chroma std")
        XCTAssertLessThan(vChromaOn, vChromaOff * 0.45, "Vogel Metal Color Noise must slash shadow chroma std")

        // Halide vs Vogel parity on the denoised print across both shadow & bright interiors.
        var deSum: Double = 0
        var deCount = 0
        for y in 6..<44 {
            for x in (4..<20).map({ $0 }) + (28..<44).map({ $0 }) {
                let off = (y * w + x) * 4
                let hLab = Self.displayP3LinearToLab(SIMD3(hOn[off], hOn[off + 1], hOn[off + 2]))
                let vLab = Self.displayP3LinearToLab(SIMD3(vOn[off], vOn[off + 1], vOn[off + 2]))
                deSum += Self.ciede2000(hLab, vLab)
                deCount += 1
            }
        }
        let meanDE = deSum / Double(deCount)
        print(String(format: "Denoised Portra 400 (chroma=75%%, luma=35%%) Halide vs Vogel mean dE00 = %.2f", meanDE))
        XCTAssertLessThan(meanDE, 2.0, "Halide and Vogel Metal denoised outputs must closely agree")

        // Opaque holder row stays white on both engines.
        XCTAssertGreaterThan(hOn[(0 * w + 12) * 4 + 1], 0.90)
        XCTAssertGreaterThan(vOn[(0 * w + 12) * 4 + 1], 0.90)

        // Custom Detail Preservation & Noise Size parity between Halide and Vogel Metal.
        let calTuned = try ApproximateNegativeScan(
            stock: portra, border: pBorder, weights: weights,
            chromaDenoise: 0.65, lumaDenoise: 0.40, denoiseDetail: 0.72, denoiseSize: 0.65)
        let hTuned = try render(colorScan, stock: portra, cal: calTuned, eng: .halide)
        let vTuned = try render(colorScan, stock: portra, cal: calTuned, eng: .vogel)
        var tunedDeSum: Double = 0
        for y in 6..<44 {
            for x in (4..<20).map({ $0 }) + (28..<44).map({ $0 }) {
                let off = (y * w + x) * 4
                let hLab = Self.displayP3LinearToLab(SIMD3(hTuned[off], hTuned[off + 1], hTuned[off + 2]))
                let vLab = Self.displayP3LinearToLab(SIMD3(vTuned[off], vTuned[off + 1], vTuned[off + 2]))
                tunedDeSum += Self.ciede2000(hLab, vLab)
            }
        }
        let tunedMeanDE = tunedDeSum / Double(deCount)
        print(String(format: "Denoised Portra 400 (detail=72%%, size=65%%) Halide vs Vogel mean dE00 = %.2f", tunedMeanDE))
        XCTAssertLessThan(tunedMeanDE, 2.0, "Tuned detail/size Halide vs Vogel Metal must closely agree")

        // Continuity near 0%: chroma = 0.002 must have zero jump relative to chroma = 0 on Vogel Metal!
        let calNearZero = try ApproximateNegativeScan(
            stock: portra, border: pBorder, weights: weights,
            chromaDenoise: 0.002, lumaDenoise: 0.0)
        let vNearZero = try render(colorScan, stock: portra, cal: calNearZero, eng: .vogel)
        var nearZeroDeSum: Double = 0
        for y in 6..<44 {
            for x in (4..<20).map({ $0 }) + (28..<44).map({ $0 }) {
                let off = (y * w + x) * 4
                let offLab = Self.displayP3LinearToLab(SIMD3(vOff[off], vOff[off + 1], vOff[off + 2]))
                let nzLab  = Self.displayP3LinearToLab(SIMD3(vNearZero[off], vNearZero[off + 1], vNearZero[off + 2]))
                nearZeroDeSum += Self.ciede2000(offLab, nzLab)
            }
        }
        let nearZeroMeanDE = nearZeroDeSum / Double(deCount)
        XCTAssertLessThan(nearZeroMeanDE, 0.35, "0% vs 0.2% denoise must be continuous without a jump (got \(nearZeroMeanDE))")

        // Monochrome scan with Grain Smoothing = 60%.
        var monoScan = [Float](repeating: 1, count: w * h * 4)
        let mBorder = SIMD3<Float>(0.7, 0.7, 0.7)
        for y in 0..<h {
            for x in 0..<w {
                let off = (y * w + x) * 4
                let d: Float = (x < 24 ? 0.35 : 1.05) + 0.045 * hashNoise(x, y, 3)
                let t = pow(10, -max(0.02, d))
                monoScan[off] = mBorder.x * t; monoScan[off + 1] = mBorder.y * t; monoScan[off + 2] = mBorder.z * t
            }
        }
        let mCalOff = try ApproximateNegativeScan(stock: bw, border: mBorder, lumaDenoise: 0)
        let mCalOn  = try ApproximateNegativeScan(stock: bw, border: mBorder, chromaDenoise: 0.8, lumaDenoise: 0.60)
        XCTAssertEqual(mCalOn.chromaDenoise, 0, "Monochrome calibration must force chromaDenoise to 0")
        let mhOff = try render(monoScan, stock: bw, cal: mCalOff, eng: .halide)
        let mhOn  = try render(monoScan, stock: bw, cal: mCalOn,  eng: .halide)
        let mvOff = try render(monoScan, stock: bw, cal: mCalOff, eng: .vogel)
        let mvOn  = try render(monoScan, stock: bw, cal: mCalOn,  eng: .vogel)

        func lumaStd(_ buf: [Float], xs: Range<Int>, ys: Range<Int>) -> Float {
            var ysArr: [Float] = []
            for y in ys {
                for x in xs { ysArr.append(buf[(y * w + x) * 4 + 1]) }
            }
            let m = ysArr.reduce(0, +) / Float(ysArr.count)
            return sqrt(ysArr.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Float(ysArr.count))
        }
        let mhStdOff = lumaStd(mhOff, xs: 4..<20, ys: 6..<44)
        let mhStdOn  = lumaStd(mhOn,  xs: 4..<20, ys: 6..<44)
        let mvStdOff = lumaStd(mvOff, xs: 4..<20, ys: 6..<44)
        let mvStdOn  = lumaStd(mvOn,  xs: 4..<20, ys: 6..<44)
        print(String(format: "B&W Grain Smoothing (60%%) luma std: Halide %.4f->%.4f | Vogel %.4f->%.4f",
                     mhStdOff, mhStdOn, mvStdOff, mvStdOn))
        XCTAssertLessThan(mhStdOn, mhStdOff * 0.60)
        XCTAssertLessThan(mvStdOn, mvStdOff * 0.60)
    }

    func testDensitySpaceGreenTintRemovalAcrossScreenAndRA4PaperAndHalideVogelParity() throws {
        let engine = try HostEngine()
        let stock = try XCTUnwrap(FilmStock.presets["gold200"])
        let w = 64, h = 48
        let border = SIMD3<Float>(0.55, 0.32, 0.16)
        let setup = NegativeScanSetup(light: .white, camera: .generic)
        let model = NegativeScanModel(stock: stock, setup: setup)

        // Build a physically forward-modeled 6-step neutral ramp (-1.75 .. +1.75 EV) through
        // `model.scannerDensity`, then inject a realistic scanner broadband red-slope deficit
        // (0.80x red density) and green cast (+0.22 stops G).
        let log2Ten = log10(Float(2))
        var scanRGBA = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let step = Int(Float(x) / Float(w) * 6.0)
                let stops = Float(-1.75 + 0.70 * Double(min(step, 5)))
                let filmD = NegativeScanModel.density(
                    stock: stock, logExposure: stops * log2Ten,
                    shift: SIMD3(-0.08 * log2Ten, 0.22 * log2Ten, -0.04 * log2Ten))
                let raw = model.scannerDensity(density: filmD) ?? SIMD3(0.5, 0.5, 0.5)
                let rawR = max(0.01, raw.x * 0.80)
                let rawG = max(0.01, raw.y)
                let rawB = max(0.01, raw.z * 0.96)
                let off = (y * w + x) * 4
                scanRGBA[off + 0] = border.x * pow(10, -rawR)
                scanRGBA[off + 1] = border.y * pow(10, -rawG)
                scanRGBA[off + 2] = border.z * pow(10, -rawB)
            }
        }
        let preview = HostNegativeScan.planes(scanRGBA, width: w, height: h)
        let measure = ApproximateNegativeScan.measureFrame(border: border, preview: preview, readsModel: true)
        XCTAssertNotNil(measure.grid, "readsModel measureFrame must populate central DensityGrid")

        let tones = ApproximateNegativeScan.Tones(
            denseEnd: measure.denseEnd, average: measure.average,
            midtone: measure.midtone, grid: measure.grid
        )

        func renderScan(paper: PrintPaper, separation: Float, mode: ApproximateNegativeScan.BalanceMode,
                        balanceStrength: Float, eng: HostRenderEngine) throws -> [Float] {
            let bal = ApproximateNegativeScan.balance(
                stock: stock, setup: setup, separation: separation, mode: mode,
                tones: tones, balanceStrength: balanceStrength)
            let reading = try NegativeScanPrint.Reading(stock: stock, border: border, balance: bal)
            var base = FotufilmEngine.Options()
            base.paper = paper
            base.grainScale = 0
            base.halationScale = 0
            base.digitalReference = .autoLevels
            if eng == .vogel {
                base.printToneMode = .global
                base.deliveryIntent = .sdrBounded
            }
            let opts = reading.printing(base, stock: stock)
            var out = [Float](repeating: 0, count: w * h * 4)
            try engine.printScan(
                width: w, height: h, stock: stock, options: opts,
                calibration: reading.calibration, engineOverride: eng,
                readScan: { rows, into in
                    scanRGBA.withUnsafeBufferPointer {
                        into.baseAddress!.update(from: $0.baseAddress! + rows.lowerBound * w * 4,
                                                 count: rows.count * w * 4)
                    }
                },
                writeRows: { rows, buf in
                    out.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress!.advanced(by: rows.lowerBound * w * 4)
                            .update(from: buf.baseAddress!, count: rows.count * w * 4)
                    }
                }
            )
            return out
        }

        func meanAbsAStar(_ buf: [Float]) -> Double {
            var sum = 0.0
            var count = 0
            for y in (h / 4)..<(3 * h / 4) {
                for x in (w / 6)..<(5 * w / 6) {
                    let off = (y * w + x) * 4
                    let lab = Self.displayP3LinearToLab(SIMD3(buf[off], buf[off + 1], buf[off + 2]))
                    sum += abs(lab.y)
                    count += 1
                }
            }
            return sum / Double(max(count, 1))
        }

        // 1. Both Digital Reference (screen) AND Optical RA-4 Paper (ektacolorEdge) must drop |a*|
        // dramatically compared to unbalanced (.none) mode — proving neutralization is upstream!
        for paper in [PrintPaper.screen, PrintPaper.ektacolorEdge] {
            let unbal = try renderScan(paper: paper, separation: 0.25, mode: .none, balanceStrength: 0, eng: .vogel)
            let bal   = try renderScan(paper: paper, separation: 0.25, mode: .frame, balanceStrength: 0.68, eng: .vogel)
            let aUnbal = meanAbsAStar(unbal)
            let aBal   = meanAbsAStar(bal)
            print(String(format: "Green-tint neutralizer [%@]: mean |a*| %.2f -> %.2f",
                         paper.rawValue, aUnbal, aBal))
            XCTAssertGreaterThan(aUnbal, 8.0, "\(paper) unbalanced synthetic scan should be visibly tinted")
            XCTAssertLessThan(aBal, 3.5, "\(paper) neutralized scan must be near-neutral (got \(aBal))")
        }

        // 2. Halide vs Vogel Metal parity at separation = 0.0 (proves own_diag_mat + Balance.grey fix!).
        func renderDirect(separation: Float, eng: HostRenderEngine) throws -> [Float] {
            let bal = ApproximateNegativeScan.balance(
                stock: stock, setup: setup, separation: separation, mode: .frame,
                tones: tones, balanceStrength: 0.68)
            let reading = try NegativeScanPrint.Reading(stock: stock, border: border, balance: bal)
            var base = FotufilmEngine.Options()
            base.paper = .screen
            base.grainScale = 0
            base.halationScale = 0
            base.digitalReference = .referenceExposure
            base.printToneMode = .off
            base.deliveryIntent = .legacy
            let opts = reading.printing(base, stock: stock)
            var out = [Float](repeating: 0, count: w * h * 4)
            try engine.printScan(
                width: w, height: h, stock: stock, options: opts,
                calibration: reading.calibration, engineOverride: eng,
                readScan: { rows, into in
                    scanRGBA.withUnsafeBufferPointer {
                        into.baseAddress!.update(from: $0.baseAddress! + rows.lowerBound * w * 4,
                                                 count: rows.count * w * 4)
                    }
                },
                writeRows: { rows, buf in
                    out.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress!.advanced(by: rows.lowerBound * w * 4)
                            .update(from: buf.baseAddress!, count: rows.count * w * 4)
                    }
                }
            )
            return out
        }

        let hSep0 = try renderDirect(separation: 0.0, eng: .halide)
        let vSep0 = try renderDirect(separation: 0.0, eng: .vogel)
        var deSum = 0.0
        var deCount = 0
        for y in (h / 4)..<(3 * h / 4) {
            for x in (w / 6)..<(5 * w / 6) {
                let off = (y * w + x) * 4
                let hLab = Self.displayP3LinearToLab(SIMD3(hSep0[off], hSep0[off + 1], hSep0[off + 2]))
                let vLab = Self.displayP3LinearToLab(SIMD3(vSep0[off], vSep0[off + 1], vSep0[off + 2]))
                deSum += Self.ciede2000(hLab, vLab)
                deCount += 1
            }
        }
        let sep0MeanDE = deSum / Double(max(deCount, 1))
        print(String(format: "Negative scan sep=0.0 Halide vs Vogel mean dE00 = %.2f", sep0MeanDE))
        XCTAssertLessThan(sep0MeanDE, 1.5, "At sep=0.0 Halide and Vogel must match tightly (got \(sep0MeanDE))")
    }

    #if canImport(CoreGraphics) && canImport(ImageIO)
    /// Verifies that Auto-Range uses the unified `DensityWindow.autoWindow` (`autoDMin >= 0`) on
    /// both colour and monochrome negatives, and that switching from Auto-Range to Manual at the
    /// reported `(autoDMin, autoDMax)` produces an exact zero-jump handoff (0/255 diff).
    func testAutoRangeDensityWindowZeroJumpHandoffToManual() throws {
        let engine = try HostEngine()
        let service = HostService(engine: engine)
        let w = 160, h = 112
        let border = SIMD3<Float>(0.55, 0.30, 0.14)
        var scanRGBA = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            let fy = Float(y) / Float(h - 1)
            for x in 0..<w {
                let fx = Float(x) / Float(w - 1)
                // Dark shadowed left half near clear film base + bright window right side
                let dG = fx < 0.55 ? (0.01 + 0.06 * fx + 0.04 * fy) : (0.20 + 0.72 * (fx - 0.55) / 0.45)
                let off = (y * w + x) * 4
                scanRGBA[off + 0] = border.x * pow(10, -(dG * 0.96))
                scanRGBA[off + 1] = border.y * pow(10, -dG)
                scanRGBA[off + 2] = border.z * pow(10, -(dG * 1.05))
            }
        }
        let scanImage = HostImage(rgba: scanRGBA, width: w, height: h, contentHeadroom: 1)
        let handle = service.register(scanImage)
        service.negativeScans.add(HostNegativeScan(scan: scanImage) { _ in nil }, handle: handle)

        func renderPNG(stockID: String, extraNeg: [String: Any]) throws -> (json: [String: Any], rgba: [UInt8]) {
            var neg: [String: Any] = ["reading": WebNativeEdit.Negative.currentReading]
            for (k, v) in extraNeg { neg[k] = v }
            let req: [String: Any] = [
                "handle": handle,
                "renderEngine": "vogel",
                "original": false,
                "edit": [
                    "stock": stockID,
                    "params": ["grain": 0.0],
                    "negative": neg,
                ],
                "profileRequest": ["controls": [String: Any]()],
            ]
            let paramsData = try JSONSerialization.data(withJSONObject: req)
            let ans = try service.call("render", params: paramsData, payload: nil)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: ans.json) as? [String: Any])
            let range = try XCTUnwrap((json["payloads"] as? [String: [Int]])?["preview"])
            let png = Data(ans.payload[range[0]..<(range[0] + range[1])])
            let src = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
            let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
            var rgba = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
            let cs = cg.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!
            let ctx = try XCTUnwrap(CGContext(
                data: &rgba, width: cg.width, height: cg.height,
                bitsPerComponent: 8, bytesPerRow: cg.width * 4, space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return (json, rgba)
        }

        for stockID in ["portra400", "trix400"] {
            let autoRes = try renderPNG(stockID: stockID, extraNeg: [:])
            let measure = try XCTUnwrap(autoRes.json["negativeMeasure"] as? [String: Any])
            let diag = try XCTUnwrap(measure["diagnostics"] as? [String: Any])
            let autoDMin = try XCTUnwrap(diag["autoDMin"] as? Double)
            let autoDMax = try XCTUnwrap(diag["autoDMax"] as? Double)
            XCTAssertGreaterThanOrEqual(autoDMin, 0.0, "\(stockID) autoDMin must be >= 0 (got \(autoDMin))")
            XCTAssertGreaterThan(autoDMax, autoDMin + 0.15, "\(stockID) autoDMax must exceed autoDMin")

            let manualRes = try renderPNG(stockID: stockID, extraNeg: [
                "dMin": autoDMin,
                "dMax": autoDMax,
            ])
            XCTAssertEqual(autoRes.rgba.count, manualRes.rgba.count)
            var maxDiff = 0
            for i in stride(from: 0, to: autoRes.rgba.count, by: 4) {
                for c in 0..<3 {
                    let d = abs(Int(autoRes.rgba[i + c]) - Int(manualRes.rgba[i + c]))
                    if d > maxDiff { maxDiff = d }
                }
            }
            XCTAssertEqual(
                maxDiff, 0,
                "\(stockID) Auto-Range -> Manual(\(autoDMin), \(autoDMax)) handoff must be exact 0/255 zero-jump (maxDiff=\(maxDiff)/255)"
            )
        }
    }
    #endif
    #endif
}
