import Foundation
import XCTest
@testable import FotufilmHost
import FotufilmCore
import FotufilmEditModel

final class VogelDeveloperTests: XCTestCase {
    #if FOTUFILM_VOGEL_ENABLED
    private func makeTestScene(width: Int, height: Int) -> [Float] {
        var rgba = [Float](repeating: 1.0, count: width * height * 4)
        for y in 0..<height {
            let fy = Float(y) / Float(max(height - 1, 1))
            for x in 0..<width {
                let fx = Float(x) / Float(max(width - 1, 1))
                let idx = (y * width + x) * 4
                rgba[idx] = 0.05 + 0.60 * fx
                rgba[idx + 1] = 0.08 + 0.45 * fy
                rgba[idx + 2] = 0.12 + 0.35 * (1.0 - fx)
                rgba[idx + 3] = 1.0
            }
        }
        return rgba
    }

    func testCapabilitiesExposeVogelEngine() {
        let caps = HostPlatform.current.capabilities
        let engines = caps["renderEngines"] as? [[String: String]] ?? []
        let ids = engines.compactMap { $0["id"] }
        XCTAssertEqual(ids.contains("halide"), HostPlatform.offersHalide, "renderEngines: \(ids)")
        XCTAssertTrue(ids.contains("vogel"), "Expected vogel in renderEngines: \(ids)")
    }

    func testSwitchEngineAndDevelopStocksOnVogelMetal() throws {
        let engine = try HostEngine()
        XCTAssertEqual(engine.renderEngine, HostPlatform.offersHalide ? .halide : .vogel)

        // Switch via HostService RPC.
        let switchParams = try JSONSerialization.data(withJSONObject: ["engine": "vogel"])
        let switchAns = try engine.service.call("setRenderEngine", params: switchParams, payload: nil)
        let switchJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: switchAns.json) as? [String: Any])
        XCTAssertEqual(switchJSON["renderEngine"] as? String, "vogel")
        XCTAssertEqual(switchJSON["backend"] as? String, "vogel-metal")
        XCTAssertEqual(switchJSON["backendName"] as? String, "Vogel/Metal")
        XCTAssertEqual(engine.renderEngine, .vogel)
        XCTAssertEqual(engine.backend, "vogel-metal")
        XCTAssertEqual(engine.backendName, "Vogel/Metal")

        // Verify describe() reports vogel-metal and renderEngine=vogel.
        let descData = Data(engine.describe().utf8)
        let descJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: descData) as? [String: Any])
        XCTAssertEqual(descJSON["backend"] as? String, "vogel-metal")
        XCTAssertEqual(descJSON["renderEngine"] as? String, "vogel")

        let width = 96, height = 64
        let scene = makeTestScene(width: width, height: height)

        // Exercise Portra 400 (Digital & Ektacolor Edge), Vision3 500T (2383), HP5 Plus 400, Provia 100F.
        let cases: [(stockID: String, paper: PrintPaper)] = [
            ("portra400", .screen),
            ("portra400", .ektacolorEdge),
            ("vision500t", .vision2383),
            ("hp5plus400", .screen),
            ("provia100f", .screen),
        ]

        for testCase in cases {
            let stock = try XCTUnwrap(engine.stock(testCase.stockID), "Missing stock \(testCase.stockID)")
            var opts = FotufilmEngine.Options()
            opts.paper = testCase.paper
            opts.exposureEV = 0.25

            var out8 = [UInt8](repeating: 0, count: width * height * 4)
            try out8.withUnsafeMutableBytes { buf in
                try engine.develop(
                    scene, width: width, height: height, film: stock, options: opts,
                    into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                                rowBytes: width * 4, capacity: buf.count)
                )
            }
            let sum = out8.enumerated().filter { $0.offset % 4 != 3 }.reduce(0) { $0 + Int($1.element) }
            XCTAssertGreaterThan(sum, 1000, "Vogel 8-bit output for \(testCase.stockID)/\(testCase.paper) looks blank")

            var outF = [Float](repeating: 0, count: width * height * 4)
            try outF.withUnsafeMutableBytes { buf in
                try engine.develop(
                    scene, width: width, height: height, film: stock, options: opts,
                    into: .init(maxEdge: 0, format: .rgba32FloatLinearP3, pixels: buf.baseAddress!,
                                rowBytes: width * 16, capacity: buf.count)
                )
            }
            XCTAssertTrue(outF.allSatisfy(\.isFinite), "Non-finite float in Vogel output for \(testCase.stockID)")
            let meanLuma = stride(from: 0, to: outF.count, by: 4).reduce(Float(0)) { $0 + outF[$1 + 1] } / Float(width * height)
            XCTAssertGreaterThan(meanLuma, 0.01, "Linear output for \(testCase.stockID) is near-black")
        }

        // Verify StreamSession path (realtime / video frames) produces deterministic grain for the
        // same frameIndex (W3) and advances grain cleanly across distinct frameIndex values.
        let v500t = try XCTUnwrap(engine.stock("vision500t"))
        var videoOpts = FotufilmEngine.Options()
        videoOpts.paper = .vision2383
        var frame1a = [UInt8](repeating: 0, count: width * height * 4)
        var frame1b = [UInt8](repeating: 0, count: width * height * 4)
        var frame2 = [UInt8](repeating: 0, count: width * height * 4)
        try frame1a.withUnsafeMutableBytes { buf in
            try engine.develop(
                scene, width: width, height: height, film: v500t, options: videoOpts,
                frameIndex: 1, realtime: true,
                into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                            rowBytes: width * 4, capacity: buf.count)
            )
        }
        try frame1b.withUnsafeMutableBytes { buf in
            try engine.develop(
                scene, width: width, height: height, film: v500t, options: videoOpts,
                frameIndex: 1, realtime: true,
                into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                            rowBytes: width * 4, capacity: buf.count)
            )
        }
        try frame2.withUnsafeMutableBytes { buf in
            try engine.develop(
                scene, width: width, height: height, film: v500t, options: videoOpts,
                frameIndex: 2, realtime: true,
                into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                            rowBytes: width * 4, capacity: buf.count)
            )
        }
        XCTAssertEqual(frame1a, frame1b, "W3: Re-rendering the same StreamSession frameIndex must keep frozen grain identical")
        XCTAssertNotEqual(frame1a, frame2, "StreamSession video frames should advance grain seed across distinct frameIndex")

        // Switch back to Halide cleanly, or refuse to in a build without it.
        if HostPlatform.offersHalide {
            try engine.setRenderEngine("halide")
            XCTAssertEqual(engine.renderEngine, .halide)
        } else {
            XCTAssertThrowsError(try engine.setRenderEngine("halide"))
            XCTAssertEqual(engine.renderEngine, .vogel)
        }
    }

    func testVogelStrictNoFallbackForUnsupportedModes() throws {
        let engine = try HostEngine()
        try engine.setRenderEngine("vogel")

        // Unknown engine must fail explicitly and keep current engine untouched.
        XCTAssertThrowsError(try engine.setRenderEngine("does-not-exist"))
        XCTAssertEqual(engine.renderEngine, .vogel)

        let width = 32, height = 32
        let scene = makeTestScene(width: width, height: height)
        let stock = try XCTUnwrap(engine.stock("portra400"))

        // Pipeline walk non-.full stage -> MUST throw (never silently fall back to Halide).
        var stageOpts = FotufilmEngine.Options()
        stageOpts.stage = .negative
        var out = [UInt8](repeating: 0, count: width * height * 4)
        XCTAssertThrowsError(try out.withUnsafeMutableBytes { buf in
            try engine.develop(
                scene, width: width, height: height, film: stock, options: stageOpts,
                into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                            rowBytes: width * 4, capacity: buf.count)
            )
        }) { err in
            XCTAssertTrue(String(describing: err).contains("full-pipeline"))
        }
    }

    func testCineonLogParityWithHalideAndDPXExport() throws {
        let engine = try HostEngine()
        let stops: [Float] = [-10, -4, -2, 0, 2, 4, 6]
        let stepW = 16
        let width = stops.count * stepW
        let height = 16
        var wedge = [Float](repeating: 1.0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let step = x / stepW
                let level: Float = (step == 0) ? 0.0 : 0.18 * pow(2.0, stops[step])
                let i = (y * width + x) * 4
                wedge[i + 0] = level
                wedge[i + 1] = level
                wedge[i + 2] = level
                wedge[i + 3] = 1.0
            }
        }

        func baseOpts() -> FotufilmEngine.Options {
            var o = FotufilmEngine.Options()
            o.paper = .cineonLog
            o.grainScale = 0
            o.halationScale = 0
            o.flareScale = 0
            o.couplerScale = 0
            o.localTone = false
            return o
        }

        func renderFloat(_ stockID: String, options: FotufilmEngine.Options,
                         engineName: String, realtime: Bool = false) throws -> [Float] {
            try engine.setRenderEngine(engineName)
            let stock = try XCTUnwrap(engine.stock(stockID), stockID)
            var out = [Float](repeating: 0, count: width * height * 4)
            try out.withUnsafeMutableBytes { buf in
                try engine.develop(
                    wedge, width: width, height: height, film: stock, options: options,
                    realtime: realtime,
                    into: .init(maxEdge: 0, format: .rgba32FloatLinearP3, pixels: buf.baseAddress!,
                                rowBytes: width * 16, capacity: buf.count)
                )
            }
            return out
        }

        func stepCodes(_ rgba: [Float]) -> [SIMD3<Float>] {
            stops.indices.map { s in
                let i = ((height / 2) * width + s * stepW + stepW / 2) * 4
                return SIMD3<Float>(rgba[i], rgba[i + 1], rgba[i + 2]) * CineonLog.maximumCodeValue
            }
        }

        // 1. Verify LAD=445, monotonic ramp, monochrome neutrality, and parity vs Halide across stocks.
        for id in ["vision250d", "vision500t", "portra400", "gold200", "hp5plus400"] {
            let vogelOut = try renderFloat(id, options: baseOpts(), engineName: "vogel")
            let vCodes = stepCodes(vogelOut)
            for c in 0..<3 {
                XCTAssertEqual(vCodes[3][c], 445.0, accuracy: 2.0, "\(id) ch\(c) mid-grey LAD")
                XCTAssertLessThan(vCodes[0][c], vCodes[1][c], "\(id) ch\(c) base < -4EV")
                XCTAssertEqual(vCodes[0][c], 95.0, accuracy: 90.0, "\(id) ch\(c) base near 95")
                for step in 1..<vCodes.count {
                    XCTAssertGreaterThan(vCodes[step][c], vCodes[step - 1][c],
                                         "\(id) ch\(c) monotonic at step \(stops[step])")
                }
            }
            if id == "hp5plus400" {
                for (s, cv) in vCodes.enumerated() {
                    XCTAssertEqual(cv.x, cv.y, accuracy: 1e-4, "mono neutral R==G at step \(s)")
                    XCTAssertEqual(cv.z, cv.y, accuracy: 1e-4, "mono neutral B==G at step \(s)")
                }
            }

            // Compare against Halide on the same wedge (allowing tiny spectral/curve discretization tolerance).
            guard HostPlatform.offersHalide else { continue }
            let halideOut = try renderFloat(id, options: baseOpts(), engineName: "halide")
            let hCodes = stepCodes(halideOut)
            var maxDeltaCV: Float = 0
            var worstInfo = ""
            for s in stops.indices {
                for c in 0..<3 {
                    let delta = abs(vCodes[s][c] - hCodes[s][c])
                    if delta > maxDeltaCV {
                        maxDeltaCV = delta
                        worstInfo = "step=\(stops[s])EV ch=\(c) vogel=\(vCodes[s][c]) halide=\(hCodes[s][c])"
                    }
                }
            }
            XCTAssertLessThan(maxDeltaCV, 1.0,
                              "\(id) Vogel vs Halide Cineon Log code values diverged (\(worstInfo), max delta = \(maxDeltaCV) CV)")
        }

        // 2. Verify StillSession == StreamSession parity for Cineon Log.
        let still500 = try renderFloat("vision500t", options: baseOpts(), engineName: "vogel", realtime: false)
        let stream500 = try renderFloat("vision500t", options: baseOpts(), engineName: "vogel", realtime: true)
        for i in 0..<still500.count {
            XCTAssertEqual(still500[i], stream500[i], accuracy: 1e-4,
                           "Cineon Log StillSession and StreamSession must match")
        }

        // 3. Verify timing, printCorrection, grade, printFinish, and detail holds CANNOT move Cineon code values.
        var tampered = baseOpts()
        tampered.grade = ColorGrade(shadows: .init(balanceX: 0.5, level: 0.4),
                                    midtones: .init(balanceY: -0.3, level: -0.2),
                                    highlights: .init(balanceX: -0.4, level: 0.5))
        tampered.printFinish = PrintFinish(gains: SIMD3(1.2, 1.0, 0.9), highlights: 0.5,
                                           shadows: -0.5, saturation: 0.3, vibrance: 0.2)
        tampered.printCorrection = 1.0
        tampered.screenCMY = SIMD3(0.5, -0.5, 0.3)
        tampered.screenExposureEV = 1.5
        tampered.shadowDetail = 0.8
        tampered.highlightDetail = 0.8
        let tampered500 = try renderFloat("vision500t", options: tampered, engineName: "vogel")
        XCTAssertEqual(tampered500, still500,
                       "Cineon Log must remain completely immune to timing, printCorrection, grade, finish, and detail")

        // 4. Verify bleach-bypass retains mid-grey at LAD = 445.
        var bleachOpts = baseOpts()
        bleachOpts.bleachBypass = 0.6
        let bleachOut = try renderFloat("vision500t", options: bleachOpts, engineName: "vogel")
        let bleachCodes = stepCodes(bleachOut)
        for c in 0..<3 {
            XCTAssertEqual(bleachCodes[3][c], 445.0, accuracy: 2.0,
                           "Bleach-bypass Cineon Log must stay re-anchored at LAD 445 (ch\(c))")
        }

        // 5. Verify 10-bit DPX encoding from Vogel float signals.
        let dpxData = still500.withUnsafeBufferPointer {
            CineonDPX.encode(signals: $0, width: width, height: height,
                             film: .init(frameRate: 24, format: "Super 35", stock: "Vision3 500T"))
        }
        let bytes = [UInt8](dpxData)
        XCTAssertEqual(bytes.count, 2048 + width * height * 4)
        XCTAssertEqual(Array(bytes[0..<4]), Array("SDPX".utf8))
        XCTAssertEqual(bytes[801], 1, "printing density transfer")
        let midPixel = (height / 2) * width + 3 * stepW + stepW / 2
        let midOffset = 2048 + midPixel * 4
        let word = (UInt32(bytes[midOffset]) << 24)
            | (UInt32(bytes[midOffset + 1]) << 16)
            | (UInt32(bytes[midOffset + 2]) << 8)
            | UInt32(bytes[midOffset + 3])
        XCTAssertEqual(Int(word >> 22), 445, accuracy: 2, "DPX R mid-grey LAD")
        XCTAssertEqual(Int((word >> 12) & 0x3FF), 445, accuracy: 2, "DPX G mid-grey LAD")
        XCTAssertEqual(Int((word >> 2) & 0x3FF), 445, accuracy: 2, "DPX B mid-grey LAD")
    }

    func testAllDigitalReferenceStylesOnColorMonoAndReversal() throws {
        let engine = try HostEngine()
        try engine.setRenderEngine("vogel")

        let width = 64, height = 48
        // Use a slightly underexposed test scene so Auto Levels visibly lifts relative to fixed Graded Print.
        let scene = makeTestScene(width: width, height: height).enumerated().map { idx, v in
            (idx % 4 == 3) ? 1.0 : v * 0.45
        }

        func renderStyle(_ stockID: String, style: DigitalReferenceStyle, grade: Float = 2.0) throws -> [UInt8] {
            let stock = try XCTUnwrap(engine.stock(stockID))
            var opts = FotufilmEngine.Options()
            opts.paper = .screen
            opts.digitalReference = style
            opts.screenGrade = grade
            opts.grainScale = 0
            var out = [UInt8](repeating: 0, count: width * height * 4)
            try out.withUnsafeMutableBytes { buf in
                try engine.develop(
                    scene, width: width, height: height, film: stock, options: opts,
                    into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                                rowBytes: width * 4, capacity: buf.count)
                )
            }
            return out
        }

        func meanRGB(_ px: [UInt8]) -> (r: Double, g: Double, b: Double) {
            var r = 0.0, g = 0.0, b = 0.0
            let n = Double(px.count / 4)
            for i in stride(from: 0, to: px.count, by: 4) {
                r += Double(px[i]) / 255.0
                g += Double(px[i + 1]) / 255.0
                b += Double(px[i + 2]) / 255.0
            }
            return (r / n, g / n, b / n)
        }

        // 1. Color negative (Portra 400): all 3 styles distinct; Auto Levels lifts underexposed frame;
        //    screenGrade alters Graded Print while Reference Exposure ignores screenGrade.
        let ref2 = try renderStyle("portra400", style: .referenceExposure, grade: 2.0)
        let ref4 = try renderStyle("portra400", style: .referenceExposure, grade: 4.5)
        let grd2 = try renderStyle("portra400", style: .gradedPrint, grade: 2.0)
        let grd4 = try renderStyle("portra400", style: .gradedPrint, grade: 4.5)
        let auto2 = try renderStyle("portra400", style: .autoLevels, grade: 2.0)

        XCTAssertEqual(ref2, ref4, "Reference Exposure must stay invariant to paper grade")
        XCTAssertNotEqual(ref2, grd2, "Reference Exposure and Graded Print must produce distinct curves")
        XCTAssertNotEqual(grd2, grd4, "Graded Print must respond to paper grade (0..5)")
        XCTAssertNotEqual(grd2, auto2, "Auto Levels must meter per-frame highlights beyond fixed Graded Print")
        XCTAssertGreaterThan(meanRGB(auto2).g, meanRGB(grd2).g + 0.04,
                             "Auto Levels should lift an underexposed negative compared to fixed Graded Print")

        // 2. Monochrome negative (HP5 Plus 400): all 3 styles neutral grey and distinct.
        let monoRef = try renderStyle("hp5plus400", style: .referenceExposure)
        let monoGrd = try renderStyle("hp5plus400", style: .gradedPrint)
        let monoAuto = try renderStyle("hp5plus400", style: .autoLevels)
        XCTAssertNotEqual(monoRef, monoGrd)
        XCTAssertNotEqual(monoGrd, monoAuto)
        let mAuto = meanRGB(monoAuto)
        XCTAssertLessThan(abs(mAuto.r - mAuto.g), 0.01, "Monochrome Auto Levels must remain neutral")
        XCTAssertGreaterThan(mAuto.g, meanRGB(monoGrd).g + 0.04)

        // 3. Reversal positive (Provia 100F): Reference Exposure un-normalized, Graded Print base-white,
        //    Auto Levels lifts underexposed highlights toward white.
        let posRef = try renderStyle("provia100f", style: .referenceExposure)
        let posGrd = try renderStyle("provia100f", style: .gradedPrint)
        let posAuto = try renderStyle("provia100f", style: .autoLevels)
        XCTAssertNotEqual(posRef, posGrd, "Reversal Reference Exposure vs Graded Print should differ in base normalization")
        XCTAssertGreaterThan(meanRGB(posAuto).g, meanRGB(posGrd).g + 0.04,
                             "Reversal Auto Levels should lift an underexposed slide toward display white")
    }

    func testMonochromeOnCinemaTransmissionPrintsStillAndStream() throws {
        let engine = try HostEngine()
        try engine.setRenderEngine("vogel")

        let width = 64, height = 48
        let scene = makeTestScene(width: width, height: height)

        for stockID in ["doublex5222", "hp5plus400", "acros100"] {
            let stock = try XCTUnwrap(engine.stock(stockID))
            for paper in [PrintPaper.vision2383, PrintPaper.eternaCP] {
                var opts = FotufilmEngine.Options()
                opts.paper = paper
                opts.grainScale = 0

                // StillSession (8-bit Display P3)
                var out8 = [UInt8](repeating: 0, count: width * height * 4)
                try out8.withUnsafeMutableBytes { buf in
                    try engine.develop(
                        scene, width: width, height: height, film: stock, options: opts,
                        into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                                    rowBytes: width * 4, capacity: buf.count)
                    )
                }
                let meanG8 = stride(from: 0, to: out8.count, by: 4).reduce(0.0) { $0 + Double(out8[$1 + 1]) }
                    / Double(width * height * 255)
                XCTAssertGreaterThan(meanG8, 0.05, "Still mono+print output too dark for \(stockID)/\(paper)")
                XCTAssertLessThan(meanG8, 0.95, "Still mono+print output clipped white for \(stockID)/\(paper)")

                // StreamSession (realtime video path, HDR linear float32)
                var outF = [Float](repeating: 0, count: width * height * 4)
                try outF.withUnsafeMutableBytes { buf in
                    try engine.develop(
                        scene, width: width, height: height, film: stock, options: opts,
                        frameIndex: 1, realtime: true,
                        into: .init(maxEdge: 0, format: .rgba32FloatLinearP3, pixels: buf.baseAddress!,
                                    rowBytes: width * 16, capacity: buf.count)
                    )
                }
                XCTAssertTrue(outF.allSatisfy(\.isFinite), "Non-finite stream mono+print output for \(stockID)/\(paper)")
                let meanGF = stride(from: 0, to: outF.count, by: 4).reduce(Float(0)) { $0 + outF[$1 + 1] }
                    / Float(width * height)
                XCTAssertGreaterThan(meanGF, 0.01, "Stream mono+print linear output near-black for \(stockID)/\(paper)")
            }
        }
    }

    func testAllExtendedControlsAffectVogelOutput() throws {
        let engine = try HostEngine()
        try engine.setRenderEngine("vogel")

        let width = 64, height = 48
        let scene = makeTestScene(width: width, height: height)

        func render(_ stockID: String, configure: (inout FotufilmEngine.Options) -> Void) throws -> [Float] {
            let stock = try XCTUnwrap(engine.stock(stockID))
            var opts = FotufilmEngine.Options()
            opts.grainScale = 0
            configure(&opts)
            var outF = [Float](repeating: 0, count: width * height * 4)
            try outF.withUnsafeMutableBytes { buf in
                try engine.develop(
                    scene, width: width, height: height, film: stock, options: opts,
                    into: .init(maxEdge: 0, format: .rgba32FloatLinearP3, pixels: buf.baseAddress!,
                                rowBytes: width * 16, capacity: buf.count)
                )
            }
            XCTAssertTrue(outF.allSatisfy(\.isFinite), "Non-finite float in extended control test for \(stockID)")
            return outF
        }

        func maxAbsDiff(_ a: [Float], _ b: [Float]) -> Float {
            var m: Float = 0
            for i in stride(from: 0, to: min(a.count, b.count), by: 4) {
                m = max(m, abs(a[i] - b[i]), abs(a[i + 1] - b[i + 1]), abs(a[i + 2] - b[i + 2]))
            }
            return m
        }

        let basePortra = try render("portra400") { $0.paper = .ektacolorEdge }

        // 1. Source illuminant (Tungsten 3200K on daylight Portra 400 warms the image).
        let tungstenScene = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.sceneIlluminantKelvin = 3200
        }
        XCTAssertGreaterThan(maxAbsDiff(basePortra, tungstenScene), 0.02, "sceneIlluminantKelvin should shift color balance")

        // 2. Full 12-control ColorGrade + blackPoint/whitePoint + gradeSpace.
        let gradedLinear = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.grade.shadows.balanceX = 0.7
            $0.grade.midtones.balanceY = -0.5
            $0.grade.highlights.level = 0.6
            $0.grade.blackPoint = 0.08
            $0.grade.whitePoint = 0.90
            $0.gradeSpace = .linear
        }
        let gradedEncoded = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.grade.shadows.balanceX = 0.7
            $0.grade.midtones.balanceY = -0.5
            $0.grade.highlights.level = 0.6
            $0.grade.blackPoint = 0.08
            $0.grade.whitePoint = 0.90
            $0.gradeSpace = .encoded
        }
        XCTAssertGreaterThan(maxAbsDiff(basePortra, gradedLinear), 0.03, "ColorGrade should visibly transform output")
        XCTAssertGreaterThan(maxAbsDiff(gradedLinear, gradedEncoded), 0.01, "gradeSpace (.linear vs .encoded) should differ")

        // 3. Shadow Detail & Highlight Detail (PrintDetail).
        let withDetail = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.shadowDetail = 0.9
            $0.highlightDetail = 0.9
        }
        XCTAssertGreaterThan(maxAbsDiff(basePortra, withDetail), 0.01, "shadowDetail/highlightDetail should modulate print tones")

        // 4. Camera Preflash & Printer Preflash.
        let withCamPreflash = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.cameraPreflash = 0.15
        }
        let withPrintPreflash = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.printerPreflash = 0.08
        }
        XCTAssertGreaterThan(maxAbsDiff(basePortra, withCamPreflash), 0.01, "cameraPreflash should lift shadows")
        XCTAssertGreaterThan(maxAbsDiff(basePortra, withPrintPreflash), 0.005, "printerPreflash should soften highlights")

        // 5. Enlarger (Condenser vs Diffuser) & Optical Printer (lamp/M/Y) & Print Viewing Light & Print Surface.
        let baseMonoPaper = try render("hp5plus400") { $0.paper = .ektacolorEdge }
        let condenserMono = try render("hp5plus400") {
            $0.paper = .ektacolorEdge
            $0.enlarger = .condenser
        }
        XCTAssertGreaterThan(maxAbsDiff(baseMonoPaper, condenserMono), 0.01, "enlarger .condenser should raise B&W print contrast")

        let withPrinter = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.printer = PrinterProfile(lampKelvin: 3000, exposureEV: 0.4, magenta: 0.7, yellow: 0.8)
        }
        let withWarmViewLight = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.printViewingKelvin = 2856
        }
        let withMatteSurface = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.printSurface = .matte
        }
        XCTAssertGreaterThan(maxAbsDiff(basePortra, withPrinter), 0.02, "optical printer profile should change paper print")
        XCTAssertGreaterThan(maxAbsDiff(basePortra, withWarmViewLight), 0.005, "printViewingKelvin should affect metamerism")
        XCTAssertGreaterThan(maxAbsDiff(basePortra, withMatteSurface), 0.005, "printSurface .matte should add surface scatter")

        // 6. Negative viewing (Light Box vs Scanner).
        let negLightBox = try render("portra400") {
            $0.paper = .negative
            $0.negativeViewing = .lightBox
        }
        let negScanner = try render("portra400") {
            $0.paper = .negative
            $0.negativeViewing = .scanner
        }
        XCTAssertGreaterThan(maxAbsDiff(negLightBox, negScanner), 0.05, "negativeViewing .lightBox vs .scanner must differ")

        // 7. Lens filters & Diffusion filter.
        let withLensFilter = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.lensFilters = LensFilterStack(.wratten85B, compensation: .throughTheLens)
        }
        let withDiffusion = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.diffusionFilter = DiffusionFilter.preset(.proMist, grade: .two)
            $0.focalLengthMM = 85
        }
        XCTAssertGreaterThan(maxAbsDiff(basePortra, withLensFilter), 0.01, "lensFilters should change filtered exposure")
        XCTAssertGreaterThan(maxAbsDiff(basePortra, withDiffusion), 0.005, "diffusionFilter should bloom highlights")

        // 8. Expired film, Print correction, Coupler self/reach, Halation source colour, Grain mottle & FilmGrain.
        let withExpired = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.expiredYears = 25
        }
        let withPrintCorr = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.printCorrection = 1.0
        }
        let withCouplerSelf = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.couplerSelfScale = 2.0
            $0.couplerGapReachScales = [2.0, 0.2]
        }
        // Test halation controls on a scene with a bright specular highlight next to dark shadows.
        var haloScene = [Float](repeating: 0.01, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let bright = (x >= width / 2 - 4 && x < width / 2 + 4 && y >= height / 2 - 4 && y < height / 2 + 4)
                haloScene[idx] = bright ? 6.0 : 0.01
                haloScene[idx + 1] = bright ? 6.0 : 0.01
                haloScene[idx + 2] = bright ? 6.0 : 0.01
                haloScene[idx + 3] = 1.0
            }
        }
        func renderHalo(_ configure: (inout FotufilmEngine.Options) -> Void) throws -> [Float] {
            let stock = try XCTUnwrap(engine.stock("cinestill800t"))
            var opts = FotufilmEngine.Options()
            opts.paper = .vision2383
            opts.grainScale = 0
            configure(&opts)
            var outF = [Float](repeating: 0, count: width * height * 4)
            try outF.withUnsafeMutableBytes { buf in
                try engine.develop(
                    haloScene, width: width, height: height, film: stock, options: opts,
                    into: .init(maxEdge: 0, format: .rgba32FloatLinearP3, pixels: buf.baseAddress!,
                                rowBytes: width * 16, capacity: buf.count)
                )
            }
            return outF
        }
        let base800t = try renderHalo { _ in }
        let haloColour800t = try renderHalo {
            $0.halationScale = 2.0
            $0.halationSourceColour = 1.0
            $0.antiHalationScale = 0.0
            $0.pressurePlateReflectance = 0.8
        }
        // The emulsion's scatter, a taking lens and the print's blur are a few microns to a few tens of
        // microns wide: far below a pixel of the small frame above, so these are read on a Super 8 frame
        // drawn finely enough for a micron to be a fair part of a pixel.
        let fineWidth = 512, fineHeight = 384
        var fineScene = [Float](repeating: 0.01, count: fineWidth * fineHeight * 4)
        for y in 0..<fineHeight {
            for x in 0..<fineWidth {
                let idx = (y * fineWidth + x) * 4
                let bright = abs(x - fineWidth / 2) < 24 && abs(y - fineHeight / 2) < 24
                fineScene[idx] = bright ? 6.0 : 0.01
                fineScene[idx + 1] = bright ? 6.0 : 0.01
                fineScene[idx + 2] = bright ? 6.0 : 0.01
                fineScene[idx + 3] = 1.0
            }
        }
        func renderFine(_ configure: (inout FotufilmEngine.Options) -> Void) throws -> [Float] {
            let stock = try XCTUnwrap(engine.stock("cinestill800t"))
            var opts = FotufilmEngine.Options()
            opts.paper = .vision2383
            opts.format = .super8
            opts.grainScale = 0
            configure(&opts)
            var outF = [Float](repeating: 0, count: fineWidth * fineHeight * 4)
            try outF.withUnsafeMutableBytes { buf in
                try engine.develop(
                    fineScene, width: fineWidth, height: fineHeight, film: stock, options: opts,
                    into: .init(maxEdge: 0, format: .rgba32FloatLinearP3, pixels: buf.baseAddress!,
                                rowBytes: fineWidth * 16, capacity: buf.count)
                )
            }
            XCTAssertTrue(outF.allSatisfy(\.isFinite), "Non-finite float in the fine glow test")
            return outF
        }
        let baseFine = try renderFine { _ in }
        let glowOffFine = try renderFine { $0.emulsionGlowScale = 0 }
        let glowTwiceFine = try renderFine { $0.emulsionGlowScale = 2 }
        let lensClassicFine = try renderFine { $0.lensSoftness = .classic }
        let outputSharpFine = try renderFine { $0.outputSoftnessScale = 0 }
        let outputSoftFine = try renderFine { $0.outputSoftnessScale = 2 }
        let fringeFine = try renderFine { $0.chromaticFringeAmount = 1 }
        let grainDefault = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.grainScale = 1.5
        }
        let grainMottle = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.grainScale = 1.5
            $0.grainMottleShare = 0.8
            $0.grainMottleSizeRatio = 6.0
        }
        let grainFilmModel = try render("portra400") {
            $0.paper = .ektacolorEdge
            $0.grainScale = 1.5
            $0.grainModel = .film
            $0.filmGrain = FilmGrain.Look(layers: SIMD3(1.5, 0.5, 1.0), colour: 0.1, size: 2.0, softness: 1.5)
        }
        XCTAssertGreaterThan(maxAbsDiff(basePortra, withExpired), 0.02, "expiredYears should age speed and fog")
        XCTAssertGreaterThan(maxAbsDiff(basePortra, withPrintCorr), 0.002, "printCorrection should balance channel slopes")
        XCTAssertGreaterThan(maxAbsDiff(basePortra, withCouplerSelf), 0.002, "couplerSelfScale/gapReach should alter DIR matrix")
        XCTAssertGreaterThan(maxAbsDiff(base800t, haloColour800t), 0.02, "halationSourceColour/antiHalation/pressurePlate should alter halation")
        XCTAssertGreaterThan(maxAbsDiff(baseFine, glowOffFine), 0.002, "emulsionGlowScale 0 should remove the emulsion's scatter")
        XCTAssertGreaterThan(maxAbsDiff(glowOffFine, glowTwiceFine), maxAbsDiff(baseFine, glowOffFine),
                             "emulsionGlowScale 2 should scatter more than the stock's own")
        XCTAssertGreaterThan(maxAbsDiff(baseFine, lensClassicFine), 0.002, "lensSoftness should lay a taking lens in front of the film")
        XCTAssertGreaterThan(maxAbsDiff(baseFine, outputSharpFine), 0.0005, "outputSoftnessScale 0 should remove the print's blur")
        XCTAssertGreaterThan(maxAbsDiff(outputSharpFine, outputSoftFine), maxAbsDiff(baseFine, outputSharpFine),
                             "outputSoftnessScale 2 should blur more than the print's own")
        XCTAssertGreaterThan(maxAbsDiff(baseFine, fringeFine), 0.002,
                             "chromaticFringeAmount alone should spread inhibition to the stock's own fringe radius")
        XCTAssertGreaterThan(maxAbsDiff(grainDefault, grainMottle), 0.01, "grainMottleShare/SizeRatio should alter grain texture")
        XCTAssertGreaterThan(maxAbsDiff(grainDefault, grainFilmModel), 0.01, "filmGrain Look controls should alter grain texture")
    }

    func testUnexposedEdgeFilmBorderGateAndCarrier() throws {
        let engine = try HostEngine()
        try engine.setRenderEngine("vogel")

        // Photo with strongly contrasting coloured edges (bright red top, bright blue bottom,
        // bright yellow left, bright cyan right) so any leaked border-pixel extension is unmistakable.
        let photoW = 90, photoH = 60
        var photo = [Float](repeating: 1, count: photoW * photoH * 4)
        for y in 0..<photoH {
            for x in 0..<photoW {
                let i = (y * photoW + x) * 4
                if y < 8 {
                    photo[i] = 0.9; photo[i + 1] = 0.05; photo[i + 2] = 0.05
                } else if y >= photoH - 8 {
                    photo[i] = 0.05; photo[i + 1] = 0.08; photo[i + 2] = 0.9
                } else if x < 8 {
                    photo[i] = 0.9; photo[i + 1] = 0.85; photo[i + 2] = 0.05
                } else if x >= photoW - 8 {
                    photo[i] = 0.05; photo[i + 1] = 0.85; photo[i + 2] = 0.85
                } else {
                    photo[i] = 0.18; photo[i + 1] = 0.22; photo[i + 2] = 0.18
                }
            }
        }

        let margins = UnexposedEdge.Margins(left: 8, right: 8, top: 24, bottom: 24)
        let stripW = photoW + margins.left + margins.right
        let stripH = photoH + margins.top + margins.bottom
        let extended = UnexposedEdge.extended(photo, width: photoW, height: photoH, margins: margins)

        func pixel(_ buf: [UInt8], w: Int, x: Int, y: Int) -> (Double, Double, Double) {
            let i = (y * w + x) * 4
            return (Double(buf[i]), Double(buf[i + 1]), Double(buf[i + 2]))
        }
        func maxChDiff(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double {
            max(abs(a.0 - b.0), max(abs(a.1 - b.1), abs(a.2 - b.2)))
        }

        let portra = try XCTUnwrap(engine.stock("portra400"))

        // 1. Film Border Positive (negative printed onto Endura paper): all four unexposed border
        // edges must print to dark uniform rebate (~black), NOT extended red/blue/yellow/cyan pixels.
        var posOpts = FotufilmEngine.Options()
        posOpts.paper = .enduraPremier
        posOpts.grainScale = 0
        posOpts.unexposedEdge = UnexposedEdge.Develop(margins: margins)
        var posOut = [UInt8](repeating: 0, count: stripW * stripH * 4)
        try posOut.withUnsafeMutableBytes { buf in
            try engine.develop(
                extended, width: stripW, height: stripH, film: portra, options: posOpts,
                into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                            rowBytes: stripW * 4, capacity: buf.count)
            )
        }
        let pTop = pixel(posOut, w: stripW, x: stripW / 2, y: 2)
        let pBot = pixel(posOut, w: stripW, x: stripW / 2, y: stripH - 3)
        let pLeft = pixel(posOut, w: stripW, x: 1, y: stripH / 2)
        let pRight = pixel(posOut, w: stripW, x: stripW - 2, y: stripH / 2)
        XCTAssertLessThan(maxChDiff(pTop, pBot), 4.0, "Top & bottom positive film borders must match unexposed rebate, not extend red/blue edge pixels (\(pTop) vs \(pBot))")
        XCTAssertLessThan(maxChDiff(pLeft, pRight), 4.0, "Left & right positive film borders must match unexposed rebate, not extend yellow/cyan edge pixels (\(pLeft) vs \(pRight))")
        XCTAssertLessThan(max(pTop.0, max(pTop.1, pTop.2)), 30.0, "Unexposed positive film border should print dark (\(pTop))")

        // 2. Film Border (direct negative light-box): all four border edges must match warm orange base.
        var negOpts = FotufilmEngine.Options()
        negOpts.paper = .negative
        negOpts.negativeViewing = .lightBox
        negOpts.grainScale = 0
        negOpts.unexposedEdge = UnexposedEdge.Develop(margins: margins)
        var negOut = [UInt8](repeating: 0, count: stripW * stripH * 4)
        try negOut.withUnsafeMutableBytes { buf in
            try engine.develop(
                extended, width: stripW, height: stripH, film: portra, options: negOpts,
                into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                            rowBytes: stripW * 4, capacity: buf.count)
            )
        }
        let nTop = pixel(negOut, w: stripW, x: stripW / 2, y: 2)
        let nBot = pixel(negOut, w: stripW, x: stripW / 2, y: stripH - 3)
        XCTAssertLessThan(maxChDiff(nTop, nBot), 4.0, "Top & bottom negative film borders must match uniform orange base (\(nTop) vs \(nBot))")
        XCTAssertGreaterThan(nTop.0, nTop.2 + 40.0, "Negative unexposed border should retain warm orange mask (\(nTop))")

        // 3. Auto Levels on Digital Reference with unexposed border must stay anchored to inner photo.
        var autoBase = FotufilmEngine.Options()
        autoBase.paper = .screen
        autoBase.digitalReference = .autoLevels
        autoBase.grainScale = 0
        var autoNoBorder = [UInt8](repeating: 0, count: photoW * photoH * 4)
        try autoNoBorder.withUnsafeMutableBytes { buf in
            try engine.develop(
                photo, width: photoW, height: photoH, film: portra, options: autoBase,
                into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                            rowBytes: photoW * 4, capacity: buf.count)
            )
        }
        var autoBorderOpts = autoBase
        autoBorderOpts.unexposedEdge = UnexposedEdge.Develop(margins: margins)
        var autoWithBorder = [UInt8](repeating: 0, count: stripW * stripH * 4)
        try autoWithBorder.withUnsafeMutableBytes { buf in
            try engine.develop(
                extended, width: stripW, height: stripH, film: portra, options: autoBorderOpts,
                into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                            rowBytes: stripW * 4, capacity: buf.count)
            )
        }
        let cNoB = pixel(autoNoBorder, w: photoW, x: photoW / 2, y: photoH / 2)
        let cWithB = pixel(autoWithBorder, w: stripW, x: margins.left + photoW / 2, y: margins.top + photoH / 2)
        XCTAssertLessThan(maxChDiff(cNoB, cWithB), 6.0, "Center photo tone under Auto Levels must remain stable with unexposed border (\(cNoB) vs \(cWithB))")

        // 4. Emulsion Border with carrier > 0: outer corner behind enlarger carrier prints paper-white.
        let carrierMargins = UnexposedEdge.Margins(left: 16, right: 16, top: 16, bottom: 16, carrier: 6)
        let cw = photoW + 32, ch = photoH + 32
        let carrierExt = UnexposedEdge.extended(photo, width: photoW, height: photoH, margins: carrierMargins)
        var carrierOpts = FotufilmEngine.Options()
        carrierOpts.paper = .enduraPremier
        carrierOpts.grainScale = 0
        carrierOpts.unexposedEdge = UnexposedEdge.Develop(margins: carrierMargins)
        var carrierOut = [UInt8](repeating: 0, count: cw * ch * 4)
        try carrierOut.withUnsafeMutableBytes { buf in
            try engine.develop(
                carrierExt, width: cw, height: ch, film: portra, options: carrierOpts,
                into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                            rowBytes: cw * 4, capacity: buf.count)
            )
        }
        let rebatePx = pixel(carrierOut, w: cw, x: 10, y: ch / 2)
        let carrierPx = pixel(carrierOut, w: cw, x: 1, y: ch / 2)
        XCTAssertGreaterThan(carrierPx.1, rebatePx.1 + 120.0, "Enlarger carrier outside filing edge should block light and print paper white (\(carrierPx) vs rebate \(rebatePx))")
    }

    /// §4.6 + W9 + W11 + W14: Direct Halide-vs-Vogel parity assertions across stocks, media,
    /// pre-emulsion scene shaping, print surface isolation, and non-mutating engineOverride.
    func testHalideVsVogelParityAndAuditWiringFixes() throws {
        let engine = try HostEngine()
        XCTAssertEqual(engine.renderEngine, .halide)

        let width = 64, height = 48
        let scene = makeTestScene(width: width, height: height)

        func developPair(_ stockID: String, configure: (inout FotufilmEngine.Options) -> Void)
            throws -> (halide: [UInt8], vogel: [UInt8]) {
            let stock = try XCTUnwrap(engine.stock(stockID))
            var opts = FotufilmEngine.Options()
            opts.grainScale = 0
            configure(&opts)

            var hOut = [UInt8](repeating: 0, count: width * height * 4)
            var sOut = [UInt8](repeating: 0, count: width * height * 4)
            try hOut.withUnsafeMutableBytes { buf in
                try engine.develop(
                    scene, width: width, height: height, film: stock, options: opts,
                    engineOverride: .halide,
                    into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                                rowBytes: width * 4, capacity: buf.count)
                )
            }
            try sOut.withUnsafeMutableBytes { buf in
                try engine.develop(
                    scene, width: width, height: height, film: stock, options: opts,
                    engineOverride: .vogel,
                    into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                                rowBytes: width * 4, capacity: buf.count)
                )
            }
            // W9: Per-request engineOverride must never mutate global engine.renderEngine.
            XCTAssertEqual(engine.renderEngine, .halide)
            return (hOut, sOut)
        }

        func mae255(_ a: [UInt8], _ b: [UInt8]) -> Double {
            var sum = 0.0
            let n = a.count / 4
            for i in stride(from: 0, to: a.count, by: 4) {
                sum += abs(Double(a[i]) - Double(b[i]))
                sum += abs(Double(a[i + 1]) - Double(b[i + 1]))
                sum += abs(Double(a[i + 2]) - Double(b[i + 2]))
            }
            return sum / Double(n * 3)
        }

        // 1. Direct Halide-vs-Vogel parity across key stock/medium pairs.
        let parityCases: [(String, PrintPaper, Double)] = [
            ("vision500t", .vision2383, 14.0),
            ("provia100f", .screen, 14.0),
            ("portra400", .ektacolorEdge, 14.0),
            ("portra400", .screen, 18.0),
        ]
        for (stockID, paper, maxMae) in parityCases {
            let (h, s) = try developPair(stockID) { opts in
                opts.paper = paper
                opts.digitalReference = .gradedPrint
            }
            let diff = mae255(h, s)
            XCTAssertLessThan(diff, maxMae, "Halide vs Vogel MAE for \(stockID)/\(paper) = \(diff)/255")
        }

        // 2. W14: Pre-emulsion highlights/shadows/saturation/vibrance match Halide's strong scene response.
        let (hBase, sBase) = try developPair("portra400") { $0.paper = .ektacolorEdge }
        let (hShaped, sShaped) = try developPair("portra400") { opts in
            opts.paper = .ektacolorEdge
            opts.highlights = -0.75
            opts.shadows = 0.75
            opts.saturation = 1.35
            opts.vibrance = 0.5
        }
        let halideDelta = mae255(hBase, hShaped)
        let vogelDelta = mae255(sBase, sShaped)
        XCTAssertGreaterThan(vogelDelta, halideDelta * 0.55,
                             "W14: Vogel pre-emulsion scene shaping (\(vogelDelta)/255) should match Halide strength (\(halideDelta)/255)")
        XCTAssertLessThan(mae255(hShaped, sShaped), 16.0,
                          "W14: Shaped Portra 400 Halide vs Vogel MAE should stay tightly aligned")

        // 3. W11: PrintSurface applies ONLY on reflection papers; clean != glossy on reflection paper.
        let (_, sScreenClean) = try developPair("portra400") { opts in
            opts.paper = .screen
            opts.digitalReference = .gradedPrint
            opts.printSurface = .clean
        }
        let (_, sScreenMatte) = try developPair("portra400") { opts in
            opts.paper = .screen
            opts.digitalReference = .gradedPrint
            opts.printSurface = .matte
        }
        XCTAssertEqual(sScreenClean, sScreenMatte, "W11: printSurface must not alter Digital Reference output")

        let (_, sPrintClean) = try developPair("vision500t") { opts in
            opts.paper = .vision2383
            opts.printSurface = .clean
        }
        let (_, sPrintMatte) = try developPair("vision500t") { opts in
            opts.paper = .vision2383
            opts.printSurface = .matte
        }
        XCTAssertEqual(sPrintClean, sPrintMatte, "W11: printSurface must not alter Cinema Transmission Print output")

        let (_, sPaperClean) = try developPair("portra400") { opts in
            opts.paper = .ektacolorEdge
            opts.printSurface = .clean
        }
        let (_, sPaperGlossy) = try developPair("portra400") { opts in
            opts.paper = .ektacolorEdge
            opts.printSurface = .glossy
        }
        let (_, sPaperMatte) = try developPair("portra400") { opts in
            opts.paper = .ektacolorEdge
            opts.printSurface = .matte
        }
        XCTAssertNotEqual(sPaperClean, sPaperGlossy, "W11: .clean and .glossy must be distinct on reflection paper")
        XCTAssertNotEqual(sPaperGlossy, sPaperMatte, "W11: .glossy and .matte must be distinct on reflection paper")

        // 4. W8: Negative scan printing respects printFinish, calibration gains, and paints NaN black.
        let portra = try XCTUnwrap(engine.stock("portra400"))
        let scanW = 32, scanH = 32
        let border = SIMD3<Float>(0.85, 0.45, 0.25)
        var scanPixels = [Float](repeating: 0, count: scanW * scanH * 4)
        // Fill upper half with thin negative (shadow, border * 0.62) and lower half with dense
        // negative (highlight, border * 0.06) so PrintFinish moves both ends well away from the 0.18 pivot.
        for y in 0..<scanH {
            let trans: Float = y < scanH / 2 ? 0.62 : 0.06
            for x in 0..<scanW {
                let i = y * scanW + x
                scanPixels[i * 4 + 0] = border.x * trans
                scanPixels[i * 4 + 1] = border.y * trans
                scanPixels[i * 4 + 2] = border.z * trans
                scanPixels[i * 4 + 3] = 1.0
            }
        }
        // Place a NaN pixel at (0, 0) — must print BLACK (0, 0, 0), not white!
        scanPixels[0] = .nan

        let cal1 = try ApproximateNegativeScan(stock: portra, border: border, gains: SIMD3(1, 1, 1))
        let cal2 = try ApproximateNegativeScan(stock: portra, border: border, gains: SIMD3(1.4, 1, 0.7))

        func runScan(_ cal: ApproximateNegativeScan, finish: PrintFinish) throws -> [Float] {
            var opts = FotufilmEngine.Options()
            opts.paper = .ektacolorEdge
            opts.printFinish = finish
            var out = [Float](repeating: 0, count: scanW * scanH * 4)
            try engine.printScan(
                width: scanW, height: scanH, stock: portra, options: opts,
                calibration: cal, engineOverride: .vogel,
                readScan: { rows, dst in
                    scanPixels.withUnsafeBufferPointer {
                        dst.baseAddress!.update(from: $0.baseAddress! + rows.lowerBound * scanW * 4,
                                                count: rows.count * scanW * 4)
                    }
                },
                writeRows: { rows, src in
                    out.withUnsafeMutableBufferPointer {
                        ($0.baseAddress! + rows.lowerBound * scanW * 4)
                            .update(from: src.baseAddress!, count: rows.count * scanW * 4)
                    }
                }
            )
            return out
        }

        let finish = PrintFinish(highlights: 0.8, shadows: 0.8, saturation: 1.5, vibrance: 0.5)
        let scanNeutral = try runScan(cal1, finish: .neutral)
        let scanFinished = try runScan(cal1, finish: finish)
        let scanGained = try runScan(cal2, finish: .neutral)

        // NaN pixel at (0, 0) must be black (0, 0, 0).
        XCTAssertEqual(scanNeutral[0], 0, accuracy: 1e-5, "W8: Non-finite scan sample must print black")
        XCTAssertEqual(scanNeutral[1], 0, accuracy: 1e-5)
        XCTAssertEqual(scanNeutral[2], 0, accuracy: 1e-5)
        // Highlight pixel must match exact PrintFinish.apply(neutral) and respond strongly to calibration.gains.
        let hiIdx = (24 * scanW + 16) * 4
        let expectedHi = finish.apply(SIMD3(scanNeutral[hiIdx], scanNeutral[hiIdx + 1], scanNeutral[hiIdx + 2]))
        XCTAssertEqual(scanFinished[hiIdx + 1], expectedHi.y, accuracy: 1e-4,
                       "W8: Negative scan print must apply exact options.printFinish on linear Display P3")
        XCTAssertGreaterThan(abs(scanFinished[hiIdx + 1] - scanNeutral[hiIdx + 1]), 0.05,
                             "W8: PrintFinish highlights should visibly lift highlight pixel")
        XCTAssertGreaterThan(abs(scanGained[hiIdx] - scanNeutral[hiIdx]) + abs(scanGained[hiIdx + 2] - scanNeutral[hiIdx + 2]), 0.02,
                             "W8: Negative scan print must apply calibration.gains")
    }

    func testVogelDigitalRefV2DefaultAndUserMeterRegionEndToEnd() throws {
        let engine = try HostEngine()
        try engine.setRenderEngine("vogel")
        guard engine.stock("gold200") != nil else {
            throw XCTSkip("gold200 stock unavailable")
        }

        // Synthetic backlit scene: bright HDR sky top half, dark warm face patch center, dark shadow bottom
        let w = 160, h = 120
        var scene = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                if x >= 64 && x < 96 && y >= 56 && y < 80 {
                    scene[i] = 0.075; scene[i + 1] = 0.042; scene[i + 2] = 0.024
                } else if y < h / 2 {
                    scene[i] = 6.0; scene[i + 1] = 6.5; scene[i + 2] = 7.5
                } else {
                    let t = 0.008 + 0.035 * Float(x) / Float(w)
                    scene[i] = t; scene[i + 1] = t; scene[i + 2] = t
                }
            }
        }

        func renderEdit(_ meterRegion: [Double]?, engine eng: HostRenderEngine = .vogel) throws -> [UInt8] {
            var editDict: [String: Any] = ["stock": "gold200"]
            if let meterRegion { editDict["meterRegion"] = meterRegion }
            let req: [String: Any] = [
                "edit": editDict,
                "profileRequest": ["medium": "screen"],
            ]
            let decoded = try JSONDecoder().decode(
                WebNativeEdit.self, from: JSONSerialization.data(withJSONObject: req))
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            try rgba.withUnsafeMutableBytes { buf in
                let target = HostEngine.Target(
                    maxEdge: max(w, h), format: .rgba8DisplayP3,
                    pixels: buf.baseAddress!, rowBytes: w * 4, capacity: buf.count)
                try engine.develop(scene, width: w, height: h, contentHeadroom: 1,
                                   edit: decoded, engineOverride: eng, into: target)
            }
            return rgba
        }

        let pxFull = try renderEdit(nil, engine: .vogel)
        let pxSpot = try renderEdit([0.40, 0.4667, 0.20, 0.20], engine: .vogel)

        // Halide must be 100% unaffected by meterRegion (strict Vogel gating).
        if HostPlatform.offersHalide {
            let pxHalideFull = try renderEdit(nil, engine: .halide)
            let pxHalideSpot = try renderEdit([0.40, 0.4667, 0.20, 0.20], engine: .halide)
            XCTAssertEqual(pxHalideFull, pxHalideSpot,
                           "Halide must ignore Vogel-only meterRegion and remain bit-exact unchanged")
        }

        func faceMean(_ buf: [UInt8]) -> (Double, Double, Double) {
            var r = 0.0, g = 0.0, b = 0.0, n = 0.0
            for y in 60..<76 {
                for x in 68..<92 {
                    let i = (y * w + x) * 4
                    r += Double(buf[i]); g += Double(buf[i + 1]); b += Double(buf[i + 2]); n += 1
                }
            }
            return (r / n, g / n, b / n)
        }
        let mFull = faceMean(pxFull)
        let mSpot = faceMean(pxSpot)
        XCTAssertGreaterThan(mSpot.1, mFull.1 + 20.0,
                             "User-selected meterRegion on backlit subject must visibly lift subject exposure")
        XCTAssertGreaterThan(mSpot.0, mSpot.1 + 10.0,
                             "Spot meterRegion must preserve warm skin colour via dual-grid protection")
        XCTAssertGreaterThan(mSpot.1, mSpot.2 + 6.0)
    }

    /// The colour grade is the print's, on display-linear Display P3: a shadows pad lifts the
    /// channels the Halide kernel lifts, by the same amount, and no channel it does not ask for
    /// is carried under black on the way to the display.
    func testShadowsPadLiftsTheChannelsHalideLifts() throws {
        let engine = try HostEngine()
        let width = 64, height = 48
        var scene = [Float](repeating: 0, count: width * height * 4)
        for i in stride(from: 3, to: scene.count, by: 4) { scene[i] = 1 }

        func black(_ stockID: String, _ grade: ColorGrade, on renderer: String) throws
            -> SIMD3<Double> {
            _ = try engine.setRenderEngine(renderer)
            let stock = try XCTUnwrap(engine.stock(stockID))
            var options = FotufilmEngine.Options()
            options.paper = .screen
            // A black frame has no highlight to meter, and the engines' Auto Levels part ways on
            // one before any grade: the fixed print keeps the comparison to the grade.
            options.digitalReference = .gradedPrint
            options.grainScale = 0
            options.grade = grade
            var out = [UInt8](repeating: 0, count: width * height * 4)
            try out.withUnsafeMutableBytes { buffer in
                try engine.develop(
                    scene, width: width, height: height, film: stock, options: options,
                    into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buffer.baseAddress!,
                                rowBytes: width * 4, capacity: buffer.count))
            }
            var sum = SIMD3<Double>(repeating: 0)
            for i in stride(from: 0, to: out.count, by: 4) {
                sum += SIMD3(Double(out[i]), Double(out[i + 1]), Double(out[i + 2]))
            }
            return sum / Double(width * height)
        }

        let pads: [(x: Float, y: Float)] = [(1, 0), (-1, 0), (0, 1), (0, -1), (0.7, 1)]
        for stockID in ["provia100f", "portra400"] {
            let rest = try black(stockID, .neutral, on: "vogel")
            for pad in pads {
                var grade = ColorGrade.neutral
                grade.shadows = .init(balanceX: pad.x, balanceY: pad.y)
                let halide = try black(stockID, grade, on: "halide")
                let vogel = try black(stockID, grade, on: "vogel")
                for channel in 0..<3 {
                    XCTAssertEqual(vogel[channel], halide[channel], accuracy: 3,
                                   "\(stockID), pad \(pad), channel \(channel)")
                    XCTAssertGreaterThanOrEqual(vogel[channel], rest[channel] - 1,
                                                "\(stockID), pad \(pad), channel \(channel)")
                }
            }
        }
    }

    func testVogelTier1BCameraSensorObservationStillAndStream() throws {
        // 1. CameraProfileCorrection.sensorObservation resolves bundled profiles at both
        //    tungsten (2856 K) and the exact 6504 K daylight anchor (where matrix delta is identity).
        let sony = CameraIdentity(make: "SONY", model: "ILCE-7M4")
        let obsTungsten = try XCTUnwrap(
            CameraProfileCorrection.sensorObservation(camera: sony, sceneKelvin: 2856),
            "Expected bundled Sony A7 IV CameraSensorObservation at 2856 K"
        )
        XCTAssertEqual(obsTungsten.captureKelvin, 2856, accuracy: 0.5)
        XCTAssertFalse(obsTungsten.inputIsCameraLinear)
        let mat = try XCTUnwrap(obsTungsten.cameraToRec2020)
        XCTAssertEqual(mat.count, 9)
        // Row sums of white-preserving M_cam(2856K) must equal 1.0.
        for r in 0..<3 {
            XCTAssertEqual(mat[r * 3] + mat[r * 3 + 1] + mat[r * 3 + 2], 1.0, accuracy: 1e-4)
        }

        let obsDaylight = try XCTUnwrap(
            CameraProfileCorrection.sensorObservation(camera: sony, sceneKelvin: DualIlluminantMatrices.daylightKelvin),
            "Expected CameraSensorObservation at 6504 K daylight anchor even when matrix delta is nil"
        )
        XCTAssertEqual(obsDaylight.profileID, obsTungsten.profileID)
        XCTAssertNil(CameraProfileCorrection.resolve(camera: sony, sceneKelvin: DualIlluminantMatrices.daylightKelvin))

        // 2. Build a camera-linear scene (neutral 18% grey + saturated patches) and its exact
        //    M_cam(2856K)-converted linear Rec.2020 scene.
        let width = 64, height = 48
        var sceneCam = [Float](repeating: 1.0, count: width * height * 4)
        var sceneRec = [Float](repeating: 1.0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let q: SIMD3<Float>
                if y < 16 {
                    q = SIMD3(0.18, 0.18, 0.18)
                } else if y < 32 {
                    let t = Float(x) / Float(width - 1)
                    q = SIMD3(0.42 * (1 - t) + 0.04 * t, 0.07 * (1 - t) + 0.30 * t, 0.04 + 0.25 * t)
                } else {
                    let t = Float(x) / Float(width - 1)
                    q = SIMD3(0.05 + 0.35 * t, 0.28 * (1 - t) + 0.12 * t, 0.38 * (1 - t) + 0.03 * t)
                }
                sceneCam[idx + 0] = q.x
                sceneCam[idx + 1] = q.y
                sceneCam[idx + 2] = q.z
                sceneCam[idx + 3] = 1.0

                sceneRec[idx + 0] = mat[0] * q.x + mat[1] * q.y + mat[2] * q.z
                sceneRec[idx + 1] = mat[3] * q.x + mat[4] * q.y + mat[5] * q.z
                sceneRec[idx + 2] = mat[6] * q.x + mat[7] * q.y + mat[8] * q.z
                sceneRec[idx + 3] = 1.0
            }
        }

        let engine = try HostEngine()
        try engine.setRenderEngine("vogel")
        let stock = try XCTUnwrap(engine.stock("vision500t"))

        func developLinear(_ input: [Float], sensor: CameraSensorObservation?, realtime: Bool = false) throws -> [Float] {
            var opts = FotufilmEngine.Options()
            opts.paper = .screen
            opts.digitalReference = .gradedPrint
            opts.grainScale = 0
            opts.halationScale = 0
            opts.couplerScale = 0
            opts.cameraSensor = sensor
            var out = [Float](repeating: 0, count: width * height * 4)
            try out.withUnsafeMutableBytes { buf in
                try engine.develop(
                    input, width: width, height: height, film: stock, options: opts,
                    frameIndex: 1, realtime: realtime,
                    into: .init(maxEdge: 0, format: .rgba32FloatLinearP3, pixels: buf.baseAddress!,
                                rowBytes: width * 16, capacity: buf.count)
                )
            }
            XCTAssertTrue(out.allSatisfy(\.isFinite), "Vogel Tier 1B output must be strictly finite")
            return out
        }

        let outTier1A = try developLinear(sceneRec, sensor: nil)
        let outMode2Still = try developLinear(sceneRec, sensor: obsTungsten)

        var obsMode1 = obsTungsten
        obsMode1.inputIsCameraLinear = true
        obsMode1.cameraToRec2020 = nil
        let outMode1Still = try developLinear(sceneCam, sensor: obsMode1)
        let outMode2Stream = try developLinear(sceneRec, sensor: obsTungsten, realtime: true)

        // Neutral 18% grey row (y = 8, x = 32): Tier 1B Mode 2 must match Tier 1A grey balance.
        let greyIdx = (8 * width + 32) * 4
        for c in 0..<3 {
            XCTAssertEqual(outMode2Still[greyIdx + c], outTier1A[greyIdx + c], accuracy: 2e-3,
                           "Tier 1B Mode 2 must preserve 18% neutral grey balance (ch \(c))")
        }

        // Mode 2 on M_cam*q_cam must match Mode 1 on q_cam tightly across the entire frame.
        var maxMode2VsMode1: Float = 0
        var maxMode2VsTier1A: Float = 0
        var maxStreamVsStill: Float = 0
        for i in 0..<(width * height) {
            for c in 0..<3 {
                let off = i * 4 + c
                maxMode2VsMode1 = max(maxMode2VsMode1, abs(outMode2Still[off] - outMode1Still[off]))
                maxMode2VsTier1A = max(maxMode2VsTier1A, abs(outMode2Still[off] - outTier1A[off]))
                maxStreamVsStill = max(maxStreamVsStill, abs(outMode2Stream[off] - outMode2Still[off]))
            }
        }
        XCTAssertLessThan(maxMode2VsMode1, 2e-3,
                          "Tier 1B Mode 2 (Rec.2020 -> M_cam^-1) must match Mode 1 (camera-linear)")
        XCTAssertGreaterThan(maxMode2VsTier1A, 1e-3,
                             "Tier 1B camera-conditioned exposure must diverge from generic Tier 1A on saturated tungsten patches")
        XCTAssertLessThan(maxStreamVsStill, 0.02,
                          "StreamSession Tier 1B Mode 2 must match StillSession Tier 1B Mode 2")

        // Verify HostImage.cameraSensor threads cleanly through HostEngine.render(_:request:into:).
        let hostImgWithSensor = HostImage(rgba: sceneRec, width: width, height: height, contentHeadroom: 1.0)
        hostImgWithSensor.cameraSensor = obsTungsten
        let hostImgWithoutSensor = HostImage(rgba: sceneRec, width: width, height: height, contentHeadroom: 1.0)
        let reqData = try JSONSerialization.data(withJSONObject: [
            "edit": ["stock": "vision500t", "params": ["grain": 0.0]],
            "profileRequest": ["medium": "screen", "controls": [String: Any]()],
        ])
        var viaRenderSensor = [Float](repeating: 0, count: width * height * 4)
        var viaRenderBaseline = [Float](repeating: 0, count: width * height * 4)
        _ = try viaRenderSensor.withUnsafeMutableBytes { buf in
            try engine.render(
                hostImgWithSensor, request: reqData,
                into: .init(maxEdge: 0, format: .rgba32FloatLinearP3, pixels: buf.baseAddress!,
                            rowBytes: width * 16, capacity: buf.count)
            )
        }
        _ = try viaRenderBaseline.withUnsafeMutableBytes { buf in
            try engine.render(
                hostImgWithoutSensor, request: reqData,
                into: .init(maxEdge: 0, format: .rgba32FloatLinearP3, pixels: buf.baseAddress!,
                            rowBytes: width * 16, capacity: buf.count)
            )
        }
        var maxRenderChromaDelta: Float = 0
        for i in 0..<(width * height) {
            for c in 0..<3 {
                maxRenderChromaDelta = max(maxRenderChromaDelta, abs(viaRenderSensor[i * 4 + c] - viaRenderBaseline[i * 4 + c]))
            }
        }
        XCTAssertGreaterThan(maxRenderChromaDelta, 1e-3,
                             "HostEngine.render must propagate HostImage.cameraSensor to Vogel Tier 1B")
        for c in 0..<3 {
            XCTAssertEqual(viaRenderSensor[greyIdx + c], viaRenderBaseline[greyIdx + c], accuracy: 2e-3,
                           "HostEngine.render with Tier 1B must preserve 18% neutral grey balance (ch \(c))")
        }
    }

    /// Verifies that Vogel optical print papers (Endura Premier, Ektacolor Edge, Vision 2383)
    /// use the smooth optical log roll-off by default in `HostEngine.develop(_:edit:)`,
    /// preserving sculpted Zone I–III shadow separation and unclipped highlights up to +8 EV
    /// while honoring manual Print Exposure trim monotonically.
    func testOpticalPrintPaperSmoothRolloffDefaults() throws {
        let engine = try HostEngine()
        guard engine.stock("portra400") != nil, engine.stock("vision500t") != nil else {
            throw XCTSkip("portra400 or vision500t stock unavailable")
        }

        let steps = 15
        let stepW = 20
        let w = steps * stepW
        let h = 64
        var wedge = [Float](repeating: 1.0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let v: Float = (y >= 8 && y < 44) ? (0.18 * exp2(Float(-6 + x / stepW))) : 0.18
                wedge[i] = v; wedge[i + 1] = v; wedge[i + 2] = v; wedge[i + 3] = 1.0
            }
        }

        func p3ToLstar(_ r8: Double, _ g8: Double, _ b8: Double) -> Double {
            func toLin(_ c: Double) -> Double {
                let x = min(max(c / 255.0, 0.0), 1.0)
                return x <= 0.04045 ? (x / 12.92) : pow((x + 0.055) / 1.055, 2.4)
            }
            let y = 0.22897456 * toLin(r8) + 0.69173852 * toLin(g8) + 0.07928691 * toLin(b8)
            let f = y > 0.008856 ? cbrt(y) : (7.787 * y + 16.0 / 116.0)
            return 116.0 * f - 16.0
        }

        func renderPaper(_ stockID: String, medium: String, printExposure: Double = 0.0) throws -> (L: [Double], maxCode: Int) {
            var profile: [String: Any] = [:]
            if printExposure != 0.0 { profile["printExposure"] = printExposure }
            let req: [String: Any] = [
                "edit": [
                    "stock": stockID,
                    "params": ["grain": 0.0],
                    "profile": profile,
                ] as [String: Any],
                "profileRequest": [
                    "medium": medium,
                    "controls": profile,
                ] as [String: Any],
            ]
            let decoded = try JSONDecoder().decode(
                WebNativeEdit.self, from: JSONSerialization.data(withJSONObject: req))
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            try rgba.withUnsafeMutableBytes { buf in
                let target = HostEngine.Target(
                    maxEdge: max(w, h), format: .rgba8DisplayP3,
                    pixels: buf.baseAddress!, rowBytes: w * 4, capacity: buf.count)
                try engine.develop(wedge, width: w, height: h, contentHeadroom: 1.0,
                                   edit: decoded, engineOverride: .vogel, into: target)
            }
            var ls = [Double](repeating: 0, count: steps)
            var maxCode = 0
            for s in 0..<steps {
                var r = 0.0, g = 0.0, b = 0.0, n = 0.0
                for y in 14..<38 {
                    for x in (s * stepW + 4)..<((s + 1) * stepW - 4) {
                        let i = (y * w + x) * 4
                        let cr = Int(rgba[i]), cg = Int(rgba[i + 1]), cb = Int(rgba[i + 2])
                        maxCode = max(maxCode, max(cr, max(cg, cb)))
                        r += Double(cr); g += Double(cg); b += Double(cb); n += 1
                    }
                }
                ls[s] = p3ToLstar(r / n, g / n, b / n)
            }
            return (ls, maxCode)
        }

        let endura = try renderPaper("portra400", medium: "endura-premier")
        let ekta = try renderPaper("portra400", medium: "ektacolor-edge")
        let v2383 = try renderPaper("vision500t", medium: "vision-2383")

        // Sculpted shadows (no black crush) and unclipped highlights up to +8 EV.
        XCTAssertGreaterThan(endura.L[4] - endura.L[2], 5.5, "Endura Premier shadows must stay sculpted (-4..-2 EV)")
        XCTAssertGreaterThan(endura.L[11] - endura.L[8], 8.5, "Endura Premier highlights must separate smoothly (+2..+5 EV)")
        XCTAssertGreaterThan(endura.L[14], endura.L[12] + 0.4, "Endura Premier highlights must stay unclipped to +8 EV")
        XCTAssertLessThan(endura.maxCode, 255, "Endura Premier must not hard-clip highlights to 255")

        XCTAssertGreaterThan(ekta.L[4] - ekta.L[2], 7.0, "Ektacolor Edge shadows must stay sculpted (-4..-2 EV)")
        XCTAssertLessThan(ekta.maxCode, 255, "Ektacolor Edge must not hard-clip highlights to 255")

        XCTAssertGreaterThan(v2383.L[6], 45.0, "Vision 2383 must center 0 EV at luminous display mid-grey")
        XCTAssertLessThan(v2383.L[6], 54.0, "Vision 2383 must center 0 EV at luminous display mid-grey")
        XCTAssertGreaterThan(v2383.L[4] - v2383.L[2], 9.0, "Vision 2383 shadows must stay sculpted (-4..-2 EV)")
        XCTAssertLessThan(v2383.maxCode, 255, "Vision 2383 must not hard-clip highlights to 255")

        // Manual printExposure trim moves mid-grey brighter monotonically with zero clip.
        let enduraBright = try renderPaper("portra400", medium: "endura-premier", printExposure: 1.0)
        XCTAssertGreaterThan(enduraBright.L[6], endura.L[6] + 12.0,
                             "Manual printExposure +1 EV must brighten midtones cleanly under Fixed print tone")
        XCTAssertLessThan(enduraBright.maxCode, 255, "Brightened +1 EV print must remain unclipped")
    }

    /// A lens filter absorbs by wavelength, and a grey card reflects every wavelength alike. So on a grey card the
    /// filter must cost the film exactly the stops its sensitivity says, and the film's own filter factor must give
    /// them all back. An infrared filter must leave an infrared film its picture and take an ordinary film's away.
    func testLensFiltersActByWavelength() throws {
        let engine = try HostEngine()
        try engine.setRenderEngine("vogel")
        let width = 32, height = 24
        let card = [Float](repeating: 0.18, count: width * height * 4).enumerated().map { $0 % 4 == 3 ? 1 : $1 }

        func print(_ stockID: String, exposureEV: Float = 0, filters: LensFilterStack = .none) throws -> Double {
            var opts = FotufilmEngine.Options()
            opts.paper = .screen
            opts.digitalReference = .referenceExposure
            opts.grainScale = 0
            opts.exposureEV = exposureEV
            opts.lensFilters = filters
            var out = [UInt8](repeating: 0, count: width * height * 4)
            try out.withUnsafeMutableBytes { buf in
                try engine.develop(
                    card, width: width, height: height, film: try XCTUnwrap(engine.stock(stockID)), options: opts,
                    into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                                rowBytes: width * 4, capacity: buf.count))
            }
            return stride(from: 1, to: out.count, by: 4).reduce(0.0) { $0 + Double(out[$1]) } / Double(width * height)
        }

        for (stockID, filter) in [("hp5plus400", LensFilter.wratten25), ("sfx200", .wratten29), ("sfx200", .infrared72)] {
            let stock = try XCTUnwrap(engine.stock(stockID))
            let factor = LensFilterStack(filter).filterFactorStops(stock: stock)
            let bare = try print(stockID)
            let compensated = try print(stockID, filters: LensFilterStack(filter, compensation: .filmSpeed))
            XCTAssertEqual(compensated,
                           try print(stockID, exposureEV: factor, filters: LensFilterStack(filter, compensation: .none)),
                           accuracy: 2, "\(filter.name) on \(stockID): the filter factor is \(factor) stops")
            // A photographed gray reflects a little more in the red and the infrared than a flat one, so it comes
            // back from its factor lighter, by less than two thirds of a stop.
            XCTAssertGreaterThan(compensated, bare - 2, "\(filter.name) on \(stockID)")
            XCTAssertLessThan(compensated, try print(stockID, exposureEV: 2.0 / 3), "\(filter.name) on \(stockID)")
        }
        XCTAssertLessThan(try print("hp5plus400", filters: LensFilterStack(.infrared72)),
                          try print("hp5plus400", exposureEV: -2), "HP5 Plus sees almost nothing through an R72")
    }

    /// Metered through the lens, a neutral density gives back exactly the light it takes, so the
    /// scene meter behind Auto Levels and Lab Scan must read the same frame with it or without it.
    func testMeteredNeutralDensityLeavesMeteredPrintsAlone() throws {
        let engine = try HostEngine()
        try engine.setRenderEngine("vogel")

        let width = 64, height = 48
        let scene = makeTestScene(width: width, height: height)

        func meanGreen(_ stockID: String, paper: PrintPaper, filters: LensFilterStack) throws -> Double {
            var opts = FotufilmEngine.Options()
            opts.paper = paper
            opts.digitalReference = .autoLevels
            opts.grainScale = 0
            opts.lensFilters = filters
            var out = [UInt8](repeating: 0, count: width * height * 4)
            try out.withUnsafeMutableBytes { buf in
                try engine.develop(
                    scene, width: width, height: height, film: try XCTUnwrap(engine.stock(stockID)), options: opts,
                    into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                                rowBytes: width * 4, capacity: buf.count)
                )
            }
            return stride(from: 1, to: out.count, by: 4).reduce(0.0) { $0 + Double(out[$1]) }
                / Double(width * height)
        }

        let threeStops = LensFilter.neutralDensity(0.9)
        for stockID in ["hp5plus400", "portra400"] {
            for paper in [PrintPaper.screen, .labScan] {
                let bare = try meanGreen(stockID, paper: paper, filters: LensFilterStack())
                let metered = try meanGreen(stockID, paper: paper,
                                            filters: LensFilterStack(threeStops, compensation: .throughTheLens))
                let unmetered = try meanGreen(stockID, paper: paper,
                                              filters: LensFilterStack(threeStops, compensation: .none))
                XCTAssertEqual(metered, bare, accuracy: 4,
                               "\(stockID) on \(paper): a metered neutral density must not show")
                XCTAssertLessThan(unmetered, bare - 20,
                                  "\(stockID) on \(paper): an uncompensated one must darken the print")
            }
        }
    }

    /// A camera matrix gives blue and violet LEDs a luminance that falls as the light grows, past
    /// zero for a bright one. No frame may print more of one darker, still or live, whatever Shadows
    /// or the camera's own profile does to it.
    func testMoreOfABlueLEDNeverPrintsDarker() throws {
        let engine = try HostEngine()
        try engine.setRenderEngine("vogel")
        let leds: [SIMD3<Float>] = [SIMD3(-0.03, -0.11, 1), SIMD3(-0.01, -0.17, 1), SIMD3(0.10, -0.18, 1)]
        let amounts: [Float] = [0, 0.2, 0.4, 0.6, 0.9, 1.5, 5, 10]
        let cell = 8, width = amounts.count * cell, height = leds.count * cell
        var scene = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let light = SIMD3<Float>(repeating: 0.02) + amounts[x / cell] * leds[y / cell]
                for c in 0..<3 { scene[(y * width + x) * 4 + c] = light[c] }
            }
        }
        let sensor = try XCTUnwrap(CameraProfileCorrection.sensorObservation(
            camera: CameraIdentity(make: "SONY", model: "ILCE-7M4"), sceneKelvin: 6504))
        let cases: [(name: String, realtime: Bool, shadows: Float, sensor: CameraSensorObservation?)] = [
            ("still", false, 0, nil), ("live", true, 0, nil),
            ("Shadows down", false, -1, nil), ("camera profile", false, 0, sensor),
        ]
        for (name, realtime, shadows, sensor) in cases {
            var options = FotufilmEngine.Options()
            options.paper = .enduraPremier
            options.grainScale = 0
            options.halationScale = 0
            options.shadows = shadows
            options.cameraSensor = sensor
            var out = [UInt8](repeating: 0, count: width * height * 4)
            try out.withUnsafeMutableBytes { buf in
                try engine.develop(
                    scene, width: width, height: height, film: try XCTUnwrap(engine.stock("portra400")),
                    options: options, realtime: realtime,
                    into: .init(maxEdge: 0, format: .rgba8DisplayP3, pixels: buf.baseAddress!,
                                rowBytes: width * 4, capacity: buf.count))
            }
            for (row, led) in leds.enumerated() {
                let blues = amounts.indices.map { column in
                    Int(out[((row * cell + cell / 2) * width + column * cell + cell / 2) * 4 + 2])
                }
                for (less, more) in zip(blues, blues.dropFirst()) {
                    XCTAssertGreaterThanOrEqual(more, less - 2, "\(led), \(name): \(blues)")
                }
                XCTAssertGreaterThan(blues.last!, 150, "\(led), \(name): \(blues)")
            }
        }
    }
    #endif
}
