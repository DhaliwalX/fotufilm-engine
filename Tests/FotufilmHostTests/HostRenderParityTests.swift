import XCTest
import FotufilmCore
import FotufilmEditModel
#if canImport(ImageIO)
import FotufilmImaging
import ImageIO
import UniformTypeIdentifiers
#endif
@testable import FotufilmHost

final class HostRenderParityTests: XCTestCase {
    private func edit(_ extra: String = "", profile: String = "") throws -> WebNativeEdit {
        try JSONDecoder().decode(WebNativeEdit.self, from: Data("""
        {"edit":{"stock":"gold200","params":{}\(extra)},
         "profileRequest":{"controls":{}\(profile)}}
        """.utf8))
    }

    #if canImport(ImageIO)
    func testSensorMetadataAgreesForNamedFileAndHintedBytes() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sensor-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 30,
            bitsPerComponent: 8, bytesPerRow: 160, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let target = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,
            UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, [kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifFocalLength: 6,
            kCGImagePropertyExifFocalLenIn35mmFilm: 26,
        ]] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        let named = try XCTUnwrap(SensorFrame.read(url: url))
        XCTAssertEqual(SensorFrame.read(data: try Data(contentsOf: url),
                                       identifierHint: UTType.jpeg.identifier), named)
    }
    #endif

    /// A reduced picture is sized as the Mac app's `FilmRender` sizes it: the long edge of the
    /// cropped picture, rounded outward as Core Image rounds, an upright crop cut on whole pixels.
    func testReducedSizesFollowTheMacApp() throws {
        var geometry = SceneGeometry()
        // 2848 x 512/4288 is 340.06 rows; Core Image's extent, and the Mac app's, holds 341.
        XCTAssertTrue(geometry.sizes(width: 4288, height: 2848, maxEdge: 512).output == (512, 341))
        XCTAssertTrue(geometry.sizes(width: 4288, height: 2848, maxEdge: 4288).output == (4288, 2848))
        // A 1800 x 2248 crop at 512 is 410 x 512, not a crop of the frame at 512.
        geometry.crop = [[0.2, 0.25], [0.8, 0.25], [0.8, 0.75], [0.2, 0.75]]
        XCTAssertTrue(geometry.sizes(width: 3000, height: 4496, maxEdge: 512).output == (410, 512))
        geometry.crop = [[0.1001, 0.2], [0.8999, 0.2], [0.8999, 0.8], [0.1001, 0.8]]
        let snapped = geometry.snapped(width: 1000, height: 500)
        XCTAssertEqual(snapped.crop, [[0.1, 0.2], [0.9, 0.2], [0.9, 0.8], [0.1, 0.8]])
        geometry.straighten = 2
        XCTAssertEqual(geometry.snapped(width: 1000, height: 500), geometry)
    }

    #if canImport(CoreImage)
    func testCoreImageResamplerDeliversTheTargetSize() throws {
        let flat = [Float](repeating: 0.25, count: 101 * 67 * 4)
        let reduced = try XCTUnwrap(CoreImageResampler().reduce(flat, width: 101, height: 67,
                                                                to: 50, 34))
        XCTAssertEqual(reduced.count, 50 * 34 * 4)
        XCTAssertEqual(reduced[(17 * 50 + 25) * 4], 0.25, accuracy: 1e-4)
    }

    func testCoreImageResamplerPreservesSharpDetailWithoutGaussianBlurOnGentleRatios() throws {
        // 400x200 high-contrast stripe pattern (pitch 6 px, safely below Nyquist at 0.85x) reduced
        // gently to 340x170 (scale = 0.85): true Lanczos preserves >85% modulation contrast.
        let (w, h) = (400, 200)
        var rgba = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let v: Float = (x % 6) < 3 ? 0.85 : 0.15
                let i = (y * w + x) * 4
                rgba[i] = v; rgba[i + 1] = v; rgba[i + 2] = v
            }
        }
        let reduced = try XCTUnwrap(CoreImageResampler().reduce(rgba, width: w, height: h, to: 340, 170))
        var lo: Float = 1, hi: Float = 0
        for x in 40..<300 {
            let v = reduced[(85 * 340 + x) * 4]
            lo = min(lo, v); hi = max(hi, v)
        }
        XCTAssertGreaterThan(hi - lo, 0.60, "Gentle 0.85x downscale should preserve crisp modulation (got \(hi - lo))")
    }
    #endif

    func testSceneGeometryBicubicIsExactOnIntegerCentersAndSharperThanBilinearOnRotation() {
        let (w, h) = (128, 128)
        var rgba = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let v: Float = ((x / 2) + (y / 2)) % 2 == 0 ? 0.9 : 0.1
                let i = (y * w + x) * 4
                rgba[i] = v; rgba[i + 1] = v; rgba[i + 2] = v
            }
        }
        // Pure 90-degree rotation lands on exact pixel centers -> bit-exact passthrough.
        var rot = SceneGeometry()
        rot.rotation = 1
        let rotated = rot.apply(rgba, width: w, height: h, orientedSize: (h, w), output: (h, w))
        XCTAssertEqual(rotated[0], rgba[((h - 1) * w) * 4], accuracy: 1e-6)

        // Small straighten angle: bicubic retains strictly higher modulation than draft bilinear.
        var tilt = SceneGeometry()
        tilt.straighten = 3.5
        let sharp = tilt.apply(rgba, width: w, height: h, orientedSize: (w, h), output: (w, h), draft: false)
        let soft = tilt.apply(rgba, width: w, height: h, orientedSize: (w, h), output: (w, h), draft: true)
        func stdDev(_ buf: [Float]) -> Double {
            var sum = 0.0, sq = 0.0, n = 0.0
            for y in 24..<(h - 24) {
                for x in 24..<(w - 24) {
                    let v = Double(buf[(y * w + x) * 4])
                    sum += v; sq += v * v; n += 1
                }
            }
            let mean = sum / n
            return (sq / n - mean * mean).squareRoot()
        }
        XCTAssertGreaterThan(stdDev(sharp), stdDev(soft) * 1.10,
                             "Bicubic geometry resample should retain noticeably more contrast than bilinear")
        // Non-negative source must not ring below 0.
        for i in stride(from: 0, to: sharp.count, by: 4) {
            XCTAssertGreaterThanOrEqual(sharp[i], 0)
        }
    }

    func testDraftsReduceFromTheSettledReductionAndNeverStandInForIt() throws {
        let (width, height) = (240, 120)
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                rgba[i] = Float(x % 7) / 6
                rgba[i + 1] = Float(y % 5) / 4
                rgba[i + 2] = Float((x + y) % 3) / 2
            }
        }
        let image = HostImage(rgba: rgba, width: width, height: height, contentHeadroom: 1)
        func reduce(_ source: [Float], _ w: Int, _ h: Int, to tw: Int, _ th: Int) -> [Float] {
            HostPlatform.current.resampler?.reduce(source, width: w, height: h, to: tw, th)
                ?? AreaResample.reduce(source, width: w, height: h, to: tw, th)
        }
        let settled = image.scene(width: 120, height: 60)
        XCTAssertEqual(settled, reduce(rgba, width, height, to: 120, 60))
        let draft = image.scene(width: 50, height: 25, draft: true)
        XCTAssertEqual(draft, AreaResample.reduce(settled, width: 120, height: 60, to: 50, 25))
        // A settled picture at the draft's size is still reduced from the photograph itself.
        XCTAssertEqual(image.scene(width: 50, height: 25), reduce(rgba, width, height, to: 50, 25))
        XCTAssertNotEqual(image.scene(width: 50, height: 25), draft)
    }

    func testUnspecifiedMediumMatchesTheEditorAndExplicitPaperSurvives() throws {
        let stock = try XCTUnwrap(FilmStock.presets["gold200"])
        XCTAssertEqual(try edit().options(for: stock).paper?.id, PrintPaper.editorDefault.id)
        let explicit = try edit(profile: #", "medium":"ektacolor-edge""#)
        XCTAssertEqual(try explicit.options(for: stock).paper?.id, "ektacolor-edge")
        let catalogue = try WebStockCatalogue.entries()
        let entry = try XCTUnwrap(catalogue.first { $0["id"] as? String == "gold200" })
        XCTAssertEqual(entry["defaultMedium"] as? String,
                       PrintPaper.editorDefault.resolved(for: stock).id)
    }

    func testHalationModelReachesTheEngine() throws {
        let stock = try XCTUnwrap(FilmStock.presets["gold200"])
        XCTAssertEqual(try edit(#", "halationModel":"layered""#).options(for: stock).halationModel,
                       .layered)
        XCTAssertEqual(try edit(#", "halationModel":"legacy""#).options(for: stock).halationModel,
                       .legacy)
    }

    func testHDRRangeAndRollOffReachTheEngine() throws {
        let stock = try XCTUnwrap(FilmStock.presets["gold200"])
        let options = try JSONDecoder().decode(WebNativeEdit.self, from: Data("""
        {"edit":{"stock":"gold200","params":{}},
         "profileRequest":{"controls":{"hdrRange":0.25,"hdrRollOff":2}}}
        """.utf8)).options(for: stock)
        XCTAssertEqual(options.hdrRange, 0.25)
        XCTAssertEqual(options.hdrRollOff, 2)
        let plain = try edit().options(for: stock)
        XCTAssertEqual(plain.hdrRange, 1)
        XCTAssertEqual(plain.hdrRollOff, 1)
    }

    func testCropCoverageDoesNotChangeWithPreviewRounding() throws {
        let engine = try HostEngine()
        let service = engine.service
        let image = HostImage(rgba: [Float](repeating: 0.18, count: 301 * 199 * 4),
                              width: 301, height: 199, contentHeadroom: 1)
        let handle = service.register(image)
        func prepared(_ edge: Int, cropMode: Bool = false) throws -> HostService.Prepared {
            try service.prepare(Data("""
            {"handle":\(handle),"maxEdge":\(edge),"cropMode":\(cropMode),
             "edit":{"stock":"gold200","params":{},"crop":[[0.2,0.25],[0.8,0.25],[0.8,0.75],[0.2,0.75]]},
             "profileRequest":{"controls":{}}}
            """.utf8))
        }
        let full = try prepared(0)
        let small = try prepared(37)
        // The crop is cut on whole pixels, as the Mac app cuts it: rows 49 to 150 of 199.
        let coverage: Float = 101 / 199
        XCTAssertEqual(try XCTUnwrap(full.edit.frameCoverage), coverage, accuracy: 1e-6)
        XCTAssertEqual(small.edit.frameCoverage, full.edit.frameCoverage)
        XCTAssertEqual(try prepared(37, cropMode: true).edit.frameCoverage, 1)
        let stock = try XCTUnwrap(engine.stock("gold200"))
        XCTAssertEqual(try small.edit.options(for: stock).frameCoverage, coverage, accuracy: 1e-6)
    }

    func testRAWCorrectionsOffDevelopsTheUncorrectedDecode() throws {
        let engine = try HostEngine()
        let service = engine.service
        let image = HostImage(rgba: [Float](repeating: 0.18, count: 300 * 200 * 4),
                              width: 300, height: 200, contentHeadroom: 1)
        var decodes = 0
        // The uncorrected decode shows more of the sensor than the camera's crop.
        image.decodeUncorrected = {
            decodes += 1
            return HostImage(rgba: [Float](repeating: 0.18, count: 310 * 206 * 4),
                             width: 310, height: 206, contentHeadroom: 1)
        }
        let handle = service.register(image)
        func prepared(_ corrections: Bool?) throws -> HostService.Prepared {
            let flag = corrections.map { #","rawCorrections":\#($0)"# } ?? ""
            return try service.prepare(Data("""
            {"handle":\(handle),"maxEdge":0,
             "edit":{"stock":"gold200","params":{}\(flag)},"profileRequest":{"controls":{}}}
            """.utf8))
        }
        XCTAssertEqual(try prepared(nil).sizes.output.0, 300)
        XCTAssertEqual(try prepared(true).sizes.output.0, 300)
        XCTAssertEqual(decodes, 0)
        let uncorrected = try prepared(false)
        XCTAssertEqual(uncorrected.sizes.output.0, 310)
        XCTAssertEqual(uncorrected.sizes.output.1, 206)
        XCTAssertEqual(try prepared(false).sizes.output.0, 310)
        XCTAssertEqual(decodes, 1) // made once, then kept
        // A photograph with nothing to leave out develops as it is.
        let plain = service.register(HostImage(rgba: [Float](repeating: 0.18, count: 40 * 30 * 4),
                                               width: 40, height: 30, contentHeadroom: 1))
        XCTAssertEqual(try service.prepare(Data("""
            {"handle":\(plain),"maxEdge":0,
             "edit":{"stock":"gold200","params":{},"rawCorrections":false},"profileRequest":{"controls":{}}}
            """.utf8)).sizes.output.0, 40)
    }

    func testCameraBrightnessLiftsWithoutRedecodeAndRollsOffNormalAndOriginal() throws {
        let engine = try HostEngine()
        let service = engine.service
        // Sensor-linear RAW with a bright sky region (0.95) and midtone (0.18).
        var rgba = [Float](repeating: 1, count: 40 * 30 * 4)
        for i in 0..<(40 * 30) {
            let sky = i < 40 * 15
            rgba[i * 4] = sky ? 0.50 : 0.18
            rgba[i * 4 + 1] = sky ? 0.70 : 0.18
            rgba[i * 4 + 2] = sky ? 1.00 : 0.18
            rgba[i * 4 + 3] = 1
        }
        let image = HostImage(rgba: rgba, width: 40, height: 30, contentHeadroom: 1)
        image.isRAW = true
        image.cameraBrightnessEV = 1.0
        var redecodes = 0
        image.decodeUncorrected = {
            redecodes += 1
            return HostImage(rgba: rgba, width: 40, height: 30, contentHeadroom: 1)
        }
        XCTAssertEqual((image.descriptor["cameraBrightness"] as? [String: Double])?["ev"], 1.0)
        let handle = service.register(image)

        func scenePixel(_ edit: String, stock: String = #""gold200""#, pixel: Int = 40 * 20) throws -> Float {
            let prepared = try service.prepare(Data("""
            {"handle":\(handle),"maxEdge":0,
             "edit":{"stock":\(stock),"params":{}\(edit)},"profileRequest":{"controls":{}}}
            """.utf8))
            return try service.framedScene(prepared)[pixel * 4]
        }

        // Camera Brightness ON raises scene by +1 EV (0.18 -> 0.36) with zero RAW re-decode.
        XCTAssertEqual(try scenePixel(#","cameraBrightness":true"#), 0.36, accuracy: 1e-5)
        XCTAssertEqual(redecodes, 0)
        // Works in Normal (stock: null) too, without dropping brightness.
        XCTAssertEqual(try scenePixel(#","cameraBrightness":true"#, stock: "null"), 0.36, accuracy: 1e-5)
        // Camera Brightness OFF or omitted in wire JSON stays at sensor level (0.18).
        XCTAssertEqual(try scenePixel(#","cameraBrightness":false"#), 0.18, accuracy: 1e-5)
        XCTAssertEqual(try scenePixel(""), 0.18, accuracy: 1e-5)
        XCTAssertEqual(redecodes, 0)

        // Normal SDR render with Camera Brightness ON rolls off lifted sky smoothly (< 255)
        // instead of hard-clipping blue sky channels to 255.
        #if canImport(ImageIO)
        func decodePNG(_ bytes: [UInt8]) throws -> [UInt8] {
            let data = Data(bytes) as CFData
            let src = try XCTUnwrap(CGImageSourceCreateWithData(data, nil))
            let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
            var out = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
            let ok = out.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx = CGContext(
                    data: raw.baseAddress, width: cg.width, height: cg.height,
                    bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                    space: cg.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ) else { return false }
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
                return true
            }
            XCTAssertTrue(ok)
            return out
        }

        let normalOn = try service.call("render", params: Data("""
        {"handle":\(handle),"maxEdge":0,"original":true,
         "edit":{"stock":null,"params":{},"cameraBrightness":true},"profileRequest":{"controls":{}}}
        """.utf8), payload: UnsafeRawBufferPointer(start: nil, count: 0))
        let normalJson = try JSONSerialization.jsonObject(with: normalOn.json) as! [String: Any]
        let payloads = normalJson["payloads"] as! [String: [Int]]
        let previewRange = payloads["preview"]!
        let origRange = payloads["original"]!
        let previewBytes = try decodePNG(Array(normalOn.payload[previewRange[0]..<(previewRange[0] + previewRange[1])]))
        let origBytes = try decodePNG(Array(normalOn.payload[origRange[0]..<(origRange[0] + origRange[1])]))
        // Sky pixel (row 0, col 0): blue channel is smoothly rolled below hard clip 255, and R < G < B preserved.
        XCTAssertLessThan(previewBytes[2], 255)
        XCTAssertGreaterThan(previewBytes[2], previewBytes[1])
        XCTAssertGreaterThan(previewBytes[1], previewBytes[0])
        // Compare Original matches the lifted, shouldered sky & midtone level when Camera Brightness is ON.
        let midOffset = (40 * 20) * 4
        XCTAssertEqual(Double(origBytes[midOffset]), Double(previewBytes[midOffset]), accuracy: 2.0)

        // Compare Original when Camera Brightness is OFF shows the darker unlifted sensor level.
        let normalOff = try service.call("render", params: Data("""
        {"handle":\(handle),"maxEdge":0,"original":true,
         "edit":{"stock":null,"params":{},"cameraBrightness":false},"profileRequest":{"controls":{}}}
        """.utf8), payload: UnsafeRawBufferPointer(start: nil, count: 0))
        let offJson = try JSONSerialization.jsonObject(with: normalOff.json) as! [String: Any]
        let offOrigRange = (offJson["payloads"] as! [String: [Int]])["original"]!
        let offOrigBytes = try decodePNG(Array(normalOff.payload[offOrigRange[0]..<(offOrigRange[0] + offOrigRange[1])]))
        XCTAssertLessThan(offOrigBytes[midOffset], origBytes[midOffset] - 30)
        #endif
    }
}
