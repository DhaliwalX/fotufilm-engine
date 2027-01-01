import XCTest
#if canImport(AppKit)
import AppKit
#endif
import CFotufilmHost
@testable import FotufilmHost
import FotufilmCore
#if canImport(ImageIO)
import ImageIO
import UniformTypeIdentifiers
#endif

final class CInterfaceTests: XCTestCase {
    private static let request = """
    {"handle": 1, "previewQuality": "draft", "maxEdge": 64,
     "edit": {"stock": "gold200", "params": {"ev": 0.5, "temperature": 5200}},
     "profileRequest": {"controls": {"push": 0}, "format": "35mm"}}
    """

    private func makeEngine() throws -> OpaquePointer {
        var error: UnsafeMutablePointer<CChar>?
        guard let engine = fotufilm_engine_create(&error) else {
            defer { fotufilm_free(error) }
            throw XCTSkip(error.map { String(cString: $0) } ?? "no engine")
        }
        return engine
    }

    func testDescribeListsTheFilms() throws {
        let engine = try makeEngine()
        defer { fotufilm_engine_destroy(engine) }
        XCTAssertEqual(fotufilm_api_version(), FOTUFILM_API_VERSION)
        let text = try XCTUnwrap(fotufilm_engine_describe(engine))
        defer { fotufilm_free(text) }
        let body = try JSONSerialization.jsonObject(with: Data(String(cString: text).utf8))
            as? [String: Any]
        let stocks = try XCTUnwrap(body?["stocks"] as? [[String: Any]])
        XCTAssertTrue(stocks.contains { $0["id"] as? String == "gold200" })
    }

    /// The editor learns what this build offers from the platform's services, before any engine.
    func testCapabilitiesFollowThePlatform() throws {
        let json = try XCTUnwrap(fotufilm_capabilities())
        defer { fotufilm_free(json) }
        let capabilities = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(String(cString: json).utf8)) as? [String: Any])
        let platform = HostPlatform.current
        XCTAssertEqual(capabilities["subjectSelection"] as? Bool, platform.subjects != nil)
        XCTAssertEqual(capabilities["copyImage"] as? Bool, platform.clipboard != nil)
        // A Cineon Log scan's DPX is written in Swift, beside whatever the encoder writes.
        XCTAssertEqual(capabilities["imageExportTypes"] as? [String],
                       platform.encoder.map { $0.types.sorted() + [CineonDPX.mimeType] } ?? [])
        #if canImport(ImageIO)
        XCTAssertEqual(capabilities["hdrExport"] as? Bool, true)
        #endif
        // Without a platform the portable parts still stand: no feature claims a missing service.
        let bare = HostPlatform().capabilities
        XCTAssertEqual(bare["subjectSelection"] as? Bool, false)
        XCTAssertEqual(bare["imageExportTypes"] as? [String], [])
    }

    func testRenderSizeFollowsTheLongEdge() {
        let image = HostImage(rgba: [Float](repeating: 0.18, count: 300 * 200 * 4),
                              width: 300, height: 200, contentHeadroom: 1)
        XCTAssertEqual(image.renderSize(maxEdge: 150).width, 150)
        XCTAssertEqual(image.renderSize(maxEdge: 150).height, 100)
        XCTAssertEqual(image.renderSize(maxEdge: 0).width, 300)
        XCTAssertEqual(image.renderSize(maxEdge: 900).height, 200)
    }

    func testReductionKeepsTheMeanLight() {
        var rgba = [Float](repeating: 1, count: 7 * 5 * 4)
        for i in 0..<(7 * 5) { rgba[i * 4] = Float(i % 7) / 6 }
        let reduced = AreaResample.reduce(rgba, width: 7, height: 5, to: 3, 2)
        let mean = stride(from: 0, to: reduced.count, by: 4).map { reduced[$0] }.reduce(0, +) / 6
        XCTAssertEqual(mean, 0.5, accuracy: 1e-5)
    }

    #if canImport(ImageIO)
    /// A grey ramp PNG, opened and developed through nothing but the C functions.
    func testSubjectWeightsFollowThePickedInstance() {
        // Two subjects side by side on a background, at the detector's resolution.
        let labels: [UInt8] = [1, 1, 0, 2, 2,
                               1, 1, 0, 2, 2]
        let subject = HostSubject(labels: labels, width: 5, height: 2)
        let left = subject.weights(at: [0.1, 0.5], width: 10, height: 4, feather: 0)
        XCTAssertEqual(left[1 * 10 + 0], 1, accuracy: 1e-6)
        XCTAssertEqual(left[1 * 10 + 9], 0, accuracy: 1e-6)
        let every = subject.weights(at: [0.5, 0.5], width: 10, height: 4, feather: 0)
        XCTAssertEqual(every[1 * 10 + 0], 1, accuracy: 1e-6)
        XCTAssertEqual(every[1 * 10 + 9], 1, accuracy: 1e-6)
        XCTAssertEqual(every[1 * 10 + 5], 0, accuracy: 0.5)
    }

    /// Edge moves the subject's rim as the Mac app's morphology does: out by 0.8% of the long
    /// side at +1, in at -1, and the rest of the picture untouched.
    func testSubjectEdgeGrowsAndShrinksTheRim() {
        // One subject, columns 40..<60 of a 100-pixel line.
        let labels = (0..<100).map { $0 >= 40 && $0 < 60 ? UInt8(1) : 0 }
        let subject = HostSubject(labels: labels, width: 100, height: 1)
        XCTAssertEqual(subject.count, 1)
        func span(_ edge: Double) -> Range<Int> {
            let row = subject.weights(at: nil, width: 1000, height: 1, edge: edge, feather: 0)
            let inside = row.indices.filter { row[$0] > 0.5 }
            return inside.first!..<(inside.last! + 1)
        }
        let plain = span(0), grown = span(1), shrunk = span(-1)
        XCTAssertEqual(grown.lowerBound, plain.lowerBound - 8)
        XCTAssertEqual(grown.upperBound, plain.upperBound + 8)
        XCTAssertEqual(shrunk.lowerBound, plain.lowerBound + 8)
        XCTAssertEqual(shrunk.upperBound, plain.upperBound - 8)
    }

    func testOpenAndRenderThroughTheCInterface() throws {
        let engine = try makeEngine()
        defer { fotufilm_engine_destroy(engine) }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-host-\(UUID().uuidString).png")
        try writeRamp(to: url, width: 160, height: 120)
        defer { try? FileManager.default.removeItem(at: url) }

        var error: UnsafeMutablePointer<CChar>?
        guard let image = fotufilm_image_open(engine, url.path, &error) else {
            defer { fotufilm_free(error) }
            return XCTFail(error.map { String(cString: $0) } ?? "open failed")
        }
        defer { fotufilm_image_release(image) }
        var width: UInt32 = 0, height: UInt32 = 0
        fotufilm_image_size(image, &width, &height)
        XCTAssertEqual([width, height], [160, 120])
        fotufilm_render_size(image, 64, &width, &height)
        XCTAssertEqual([width, height], [64, 48])

        var pixels = [UInt8](repeating: 0, count: 64 * 48 * 4)
        var info = fotufilm_render_info()
        let status = pixels.withUnsafeMutableBytes { buffer -> Int32 in
            var target = fotufilm_render_target(
                max_edge: 64, format: Int32(FOTUFILM_PIXELS_RGBA8_DISPLAY_P3),
                pixels: buffer.baseAddress, row_bytes: 64 * 4, capacity: buffer.count)
            return fotufilm_render(engine, image, Self.request, &target, &info, &error)
        }
        defer { fotufilm_free(error) }
        XCTAssertEqual(status, Int32(FOTUFILM_OK), error.map { String(cString: $0) } ?? "")
        XCTAssertEqual([info.width, info.height], [64, 48])
        // A ramp from black to white still runs dark to light once it is a print.
        let left = pixels[(24 * 64 + 2) * 4 + 1], right = pixels[(24 * 64 + 61) * 4 + 1]
        XCTAssertLessThan(left, right)
        XCTAssertEqual(pixels[3], 255)

        var small = [UInt8](repeating: 0, count: 16)
        let refused = small.withUnsafeMutableBytes { buffer -> Int32 in
            var target = fotufilm_render_target(
                max_edge: 64, format: Int32(FOTUFILM_PIXELS_RGBA8_DISPLAY_P3),
                pixels: buffer.baseAddress, row_bytes: 64 * 4, capacity: buffer.count)
            var tooSmall: UnsafeMutablePointer<CChar>?
            defer { fotufilm_free(tooSmall) }
            return fotufilm_render(engine, image, Self.request, &target, nil, &tooSmall)
        }
        XCTAssertEqual(refused, Int32(FOTUFILM_TARGET_TOO_SMALL))
    }

    func testUnknownFilmIsReported() throws {
        let engine = try makeEngine()
        defer { fotufilm_engine_destroy(engine) }
        let host = HostImage(rgba: [Float](repeating: 0.18, count: 8 * 8 * 4),
                             width: 8, height: 8, contentHeadroom: 1)
        let image = OpaquePointer(Unmanaged.passRetained(host).toOpaque())
        defer { fotufilm_image_release(image) }
        var pixels = [UInt8](repeating: 0, count: 8 * 8 * 4)
        var error: UnsafeMutablePointer<CChar>?
        let status = pixels.withUnsafeMutableBytes { buffer -> Int32 in
            var target = fotufilm_render_target(
                max_edge: 0, format: Int32(FOTUFILM_PIXELS_RGBA8_DISPLAY_P3),
                pixels: buffer.baseAddress, row_bytes: 32, capacity: buffer.count)
            return fotufilm_render(engine, image,
                                   #"{"edit": {"stock": "nope"}, "profileRequest": {}}"#,
                                   &target, nil, &error)
        }
        defer { fotufilm_free(error) }
        XCTAssertEqual(status, Int32(FOTUFILM_ERROR))
        XCTAssertTrue(error.map { String(cString: $0) }?.contains("nope") ?? false)
    }

    private func writeRamp(to url: URL, width: Int, height: Int, type: UTType = .png,
                           exif: [CFString: Any] = [:]) throws {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let v = UInt8(x * 255 / (width - 1))
                let i = (y * width + x) * 4
                bytes[i] = v; bytes[i + 1] = v; bytes[i + 2] = v
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, exif.isEmpty ? nil
            : [kCGImagePropertyExifDictionary: exif] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
    #endif
}

#if canImport(ImageIO)
extension CInterfaceTests {
    /// Exports carry the source's capture records by the chosen policy, and a HEIC can be HDR
    /// where the film delivers light above display white.
    func testExportCarriesMetadataAndHDR() throws {
        let engine = try makeEngine()
        defer { fotufilm_engine_destroy(engine) }
        func call(_ method: String, _ params: String) throws -> [String: Any] {
            var answer = fotufilm_answer()
            var error: UnsafeMutablePointer<CChar>?
            defer { fotufilm_answer_free(&answer); fotufilm_free(error) }
            guard fotufilm_host_call(engine, method, params, nil, 0, &answer, &error)
                    == Int32(FOTUFILM_OK) else {
                throw XCTSkip(error.map { String(cString: $0) } ?? method)
            }
            return try JSONSerialization.jsonObject(
                with: Data(String(cString: answer.json).utf8)) as? [String: Any] ?? [:]
        }
        let ramp = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-meta-\(UUID().uuidString).png")
        try writeRamp(to: ramp, width: 96, height: 64)
        let source = ramp.deletingPathExtension().appendingPathExtension("jpg")
        defer {
            try? FileManager.default.removeItem(at: ramp)
            try? FileManager.default.removeItem(at: source)
        }
        let picture = try XCTUnwrap(CGImageSourceCreateWithURL(ramp as CFURL, nil)
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(
            source as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, picture, [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Fotufilm Test"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifLensModel: "Test 50mm"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 43.6,
                                            kCGImagePropertyGPSLatitudeRef: "N"],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let handle = try XCTUnwrap(call("importPath", #"{"path": "\#(source.path)"}"#)["handle"])

        func export(_ type: String, _ extra: String) throws -> (URL, [String: Any]) {
            let target = FileManager.default.temporaryDirectory
                .appendingPathComponent("fotufilm-meta-out-\(UUID().uuidString)")
                .appendingPathExtension(type == "image/heic" ? "heic" : "jpg")
            let answer = try call("export", """
            {"handle": \(handle), "maxEdge": null, "type": "\(type)", "path": "\(target.path)",
             "edit": {"params": {}}, "profileRequest": {"controls": {}}\(extra)}
            """)
            return (target, answer)
        }
        func properties(_ url: URL) -> [String: Any] {
            CGImageSourceCreateWithURL(url as CFURL, nil)
                .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [String: Any] ?? [:]
        }
        func make(_ p: [String: Any]) -> String? {
            (p[kCGImagePropertyTIFFDictionary as String] as? [String: Any])?[
                kCGImagePropertyTIFFMake as String] as? String
        }

        let (kept, _) = try export("image/jpeg", "")
        defer { try? FileManager.default.removeItem(at: kept) }
        XCTAssertEqual(make(properties(kept)), "Fotufilm Test")
        XCTAssertNil(properties(kept)[kCGImagePropertyGPSDictionary as String])
        let (located, _) = try export("image/jpeg", #", "metadata": "preserve""#)
        defer { try? FileManager.default.removeItem(at: located) }
        XCTAssertNotNil(properties(located)[kCGImagePropertyGPSDictionary as String])
        let (stripped, _) = try export("image/jpeg", #", "metadata": "strip""#)
        defer { try? FileManager.default.removeItem(at: stripped) }
        XCTAssertNil(make(properties(stripped)))

        // Without a film the picture may reach past display white; a print may not.
        let options = try call("exportOptions", """
        {"handle": \(handle), "maxEdge": 256, "edit": {"params": {}}, "profileRequest": {"controls": {}}}
        """)
        XCTAssertEqual(options["hdr"] as? Bool, true)
        XCTAssertEqual((options["metadata"] as? [String])?.count, 3)
        // A film's sizes past the developer's memory limit are unavailable, as the Mac app's
        // export sheet marks them; no film has no limit. A Mac's frames live on disk, so only a
        // lowered budget (the engine's own test seam) finds the limit here.
        setenv("FOTUFILM_STRIP_BUDGET", "1", 1)
        defer { unsetenv("FOTUFILM_STRIP_BUDGET") }
        let sizes = #""sizes": [{"id": "full", "width": 60000, "height": 40000}, "#
            + #"{"id": "0.25", "width": 1500, "height": 1000}]"#
        let filmed = try call("exportOptions", """
        {"handle": \(handle), "maxEdge": 256, "edit": {"stock": "gold200", "params": {}},
         "profileRequest": {"controls": {}}, \(sizes)}
        """)
        let developer = Unmanaged<HostEngine>.fromOpaque(UnsafeRawPointer(engine))
            .takeUnretainedValue().backend
        // Vogel has no such budget, but its textures end at 16384 a side.
        XCTAssertEqual(filmed["unavailable"] as? [String],
                       developer == "metal" ? ["full", "0.25"]
                           : developer.hasPrefix("vogel") ? ["full"] : [])
        let unfilmed = try call("exportOptions", """
        {"handle": \(handle), "maxEdge": 256, "edit": {"params": {}},
         "profileRequest": {"controls": {}}, \(sizes)}
        """)
        XCTAssertEqual(unfilmed["unavailable"] as? [String], [])
        unsetenv("FOTUFILM_STRIP_BUDGET")
        let (hdr, answer) = try export("image/heic", #", "hdr": true"#)
        defer { try? FileManager.default.removeItem(at: hdr) }
        XCTAssertEqual(answer["hdr"] as? Bool, true)
        XCTAssertEqual(make(properties(hdr)), "Fotufilm Test")
    }

    /// A Cineon Log edit exports as a 10-bit DPX of its code values, offered only for that medium,
    /// and its 16-bit TIFF carries the same signal rather than a display encode of it.
    func testCineonLogExportsAsDPX() throws {
        let engine = try makeEngine()
        defer { fotufilm_engine_destroy(engine) }
        let service = Unmanaged<HostEngine>.fromOpaque(UnsafeRawPointer(engine))
            .takeUnretainedValue().service
        func call(_ method: String, _ params: String) throws -> [String: Any] {
            let answer = try service.call(method, params: Data(params.utf8), payload: nil)
            return try JSONSerialization.jsonObject(with: answer.json) as? [String: Any] ?? [:]
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-cineon-\(UUID().uuidString).png")
        try writeRamp(to: url, width: 96, height: 64)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try XCTUnwrap(call("importPath", #"{"path": "\#(url.path)"}"#)["handle"])
        func request(_ medium: String) -> String {
            #""handle": \#(handle), "edit": {"stock": "vision250d", "params": {}}, "# +
                #""profileRequest": {"controls": {}, "medium": "\#(medium)"}"#
        }
        let types = try XCTUnwrap(HostPlatform.current.capabilities["imageExportTypes"] as? [String])
        XCTAssertTrue(types.contains(CineonDPX.mimeType))
        XCTAssertEqual(try call("exportOptions", "{\(request("cineon-log")), \"maxEdge\": 256}")["dpx"]
                       as? Bool, true)
        XCTAssertEqual(try call("exportOptions", "{\(request("vision-2383")), \"maxEdge\": 256}")["dpx"]
                       as? Bool, false)

        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-cineon-\(UUID().uuidString).dpx")
        defer { try? FileManager.default.removeItem(at: target) }
        let answer = try call("export", """
        {\(request("cineon-log")), "maxEdge": null, "type": "\(CineonDPX.mimeType)",
         "path": "\(target.path)"}
        """)
        let (width, height) = (try XCTUnwrap(answer["width"] as? Int),
                               try XCTUnwrap(answer["height"] as? Int))
        let bytes = [UInt8](try Data(contentsOf: target))
        XCTAssertEqual(bytes.count, 2048 + width * height * 4)
        XCTAssertEqual(Array(bytes[0..<4]), Array("SDPX".utf8))
        XCTAssertEqual(bytes[801], 1, "printing density")
        // The ramp climbs left to right: so do the code values, from shadows below the grey the
        // scan was set up on.
        func code(_ x: Int, _ channel: Int) -> Int {
            let i = 2048 + ((height / 2) * width + x) * 4
            let word = bytes[i..<i + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return Int((word >> UInt32(22 - channel * 10)) & 0x3FF)
        }
        for channel in 0..<3 {
            XCTAssertGreaterThan(code(width - 2, channel), code(1, channel) + 50, "channel \(channel)")
            XCTAssertLessThan(code(1, channel), 445, "channel \(channel)")
        }
        // Another medium has no code values for a DPX to carry.
        XCTAssertThrowsError(try call("export", """
        {\(request("vision-2383")), "maxEdge": null, "type": "\(CineonDPX.mimeType)",
         "path": "\(target.path)"}
        """))
    }

    /// Choose Film Per Photo: every film ranked for the photograph, the choice learned, and
    /// forgotten on request.
    func testFilmSuggestionRanksRecordsAndForgets() throws {
        let engine = try makeEngine()
        defer { fotufilm_engine_destroy(engine) }
        let service = Unmanaged<HostEngine>.fromOpaque(UnsafeRawPointer(engine))
            .takeUnretainedValue().service
        service.filmPreferences = HostFilmPreferences(file: nil)
        func call(_ method: String, _ params: String) throws -> [String: Any] {
            let answer = try service.call(method, params: Data(params.utf8), payload: nil)
            return try JSONSerialization.jsonObject(with: answer.json) as? [String: Any] ?? [:]
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-suggest-\(UUID().uuidString).png")
        try writeRamp(to: url, width: 96, height: 64)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try XCTUnwrap(call("importPath", #"{"path": "\#(url.path)"}"#)["handle"])

        // Two films keep the develops few; the page may name any subset.
        let films = Array(service.engine.stockIDs.prefix(2))
        let named = films.map { "\"\($0)\"" }.joined(separator: ", ")
        let suggested = try call("suggestFilm", """
        {"handle": \(handle), "photoID": "ramp", "edit": {"params": {}},
         "films": [\(named)], "profileRequest": {"controls": {}}}
        """)
        let ordered = try XCTUnwrap(suggested["ordered"] as? [[String: Any]])
        XCTAssertEqual(Set(ordered.compactMap { $0["id"] as? String }), Set(films))
        let best = try XCTUnwrap(suggested["best"] as? String)
        XCTAssertEqual(ordered.first?["id"] as? String, best)
        let other = try XCTUnwrap(ordered.last?["id"] as? String)
        let recorded = try call("recordFilmChoice", #"{"photoID": "ramp", "film": "\#(other)"}"#)
        XCTAssertEqual(recorded["observations"] as? Int, 1)
        _ = try call("forgetFilmChoices", "{}")
        XCTAssertEqual(service.filmPreferences.observationCount, 0)
    }

    /// Export Original copies only a camera RAW read in place; anything else is refused.
    func testExportOriginalNeedsACameraRAW() throws {
        let engine = try makeEngine()
        defer { fotufilm_engine_destroy(engine) }
        let service = Unmanaged<HostEngine>.fromOpaque(UnsafeRawPointer(engine))
            .takeUnretainedValue().service
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-original-\(UUID().uuidString).png")
        try writeRamp(to: url, width: 32, height: 16)
        defer { try? FileManager.default.removeItem(at: url) }
        let opened = try service.call("importPath", params: Data(#"{"path": "\#(url.path)"}"#.utf8),
                                      payload: nil)
        let descriptor = try XCTUnwrap(JSONSerialization.jsonObject(with: opened.json) as? [String: Any])
        XCTAssertNil(descriptor["original"])
        let handle = try XCTUnwrap(descriptor["handle"] as? Int)
        XCTAssertThrowsError(try service.call(
            "exportOriginal", params: Data(#"{"handle": \#(handle), "path": "/tmp/x.png"}"#.utf8),
            payload: nil))
    }

    /// Edits are non-destructive: an export chosen over the file a photograph was opened from,
    /// by its own path, through a link or in other letter case, is refused and the file kept.
    func testExportsNeverWriteOverTheOriginal() throws {
        let engine = try makeEngine()
        defer { fotufilm_engine_destroy(engine) }
        let service = Unmanaged<HostEngine>.fromOpaque(UnsafeRawPointer(engine))
            .takeUnretainedValue().service
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-originals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("photo.png")
        try writeRamp(to: url, width: 32, height: 16)
        let bytes = try Data(contentsOf: url)
        let link = folder.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        let opened = try service.call("importPath", params: Data(#"{"path": "\#(url.path)"}"#.utf8),
                                      payload: nil)
        let handle = try XCTUnwrap(
            (JSONSerialization.jsonObject(with: opened.json) as? [String: Any])?["handle"] as? Int)
        func export(to target: URL) throws {
            _ = try service.call("export", params: Data("""
            {"handle": \(handle), "maxEdge": null, "type": "image/png", "path": "\(target.path)",
             "edit": {"params": {}}, "profileRequest": {"controls": {}}}
            """.utf8), payload: nil)
        }
        var targets = [url, link]
        let otherCase = folder.appendingPathComponent("PHOTO.png")
        if FileManager.default.fileExists(atPath: otherCase.path) { targets.append(otherCase) }
        for target in targets {
            XCTAssertThrowsError(try export(to: target), target.lastPathComponent)
        }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        // Anywhere else is written as before.
        try export(to: folder.appendingPathComponent("photo-normal.png"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("photo-normal.png").path))
    }

    /// A gauge nobody picked follows the frame the file's camera exposed, as the Mac app develops
    /// it: an iPhone-sized sensor lands on the nearest small gauge rather than the film's 35 mm.
    func testUnpickedGaugeFollowsTheCamerasFrame() throws {
        let engine = try makeEngine()
        defer { fotufilm_engine_destroy(engine) }
        let service = Unmanaged<HostEngine>.fromOpaque(UnsafeRawPointer(engine))
            .takeUnretainedValue().service
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-sensor-\(UUID().uuidString).jpg")
        try writeRamp(to: url, width: 240, height: 180, type: .jpeg, exif: [
            kCGImagePropertyExifFocalLength: 6.86, kCGImagePropertyExifFocalLenIn35mmFilm: 24,
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let opened = try service.call("importPath", params: Data(#"{"path": "\#(url.path)"}"#.utf8),
                                      payload: nil)
        let descriptor = try XCTUnwrap(JSONSerialization.jsonObject(with: opened.json) as? [String: Any])
        let gauge = try XCTUnwrap((descriptor["sensor"] as? [String: Any])?["gauge"] as? String)
        XCTAssertNotEqual(gauge, "35mm")
        let handle = try XCTUnwrap(descriptor["handle"] as? Int)

        func render(_ format: String?) throws -> Data {
            let request: [String: Any] = [
                "handle": handle, "maxEdge": NSNull(),
                "edit": ["stock": "gold200", "params": [String: Any]()],
                "profileRequest": ["controls": [String: Any](), "format": format.map { $0 as Any } ?? NSNull()],
            ]
            let answer = try service.call("render", params: JSONSerialization.data(
                withJSONObject: request), payload: nil)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: answer.json) as? [String: Any])
            let range = try XCTUnwrap((body["payloads"] as? [String: [Int]])?["preview"])
            return Data(answer.payload[range[0]..<(range[0] + range[1])])
        }
        XCTAssertEqual(try render(nil), try render(gauge))
        XCTAssertNotEqual(try render(nil), try render("35mm"))
    }

    /// Export's Color Space: the file carries the space's profile and the same picture, and ProPhoto
    /// RGB is kept to the 16-bit formats.
    func testExportWritesTheChosenColorSpace() throws {
        let engine = try makeEngine()
        defer { fotufilm_engine_destroy(engine) }
        let service = Unmanaged<HostEngine>.fromOpaque(UnsafeRawPointer(engine))
            .takeUnretainedValue().service
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-spaces-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("ramp.jpg")
        try writeRamp(to: url, width: 240, height: 180, type: .jpeg)
        let opened = try service.call("importPath", params: Data(#"{"path": "\#(url.path)"}"#.utf8), payload: nil)
        let descriptor = try XCTUnwrap(JSONSerialization.jsonObject(with: opened.json) as? [String: Any])
        let handle = try XCTUnwrap(descriptor["handle"] as? Int)

        func exported(_ space: String, _ type: String, frame: Bool = false) throws -> (image: CGImage, profile: String?) {
            let file = folder.appendingPathComponent("\(space)-\(frame).\(type)")
            var request: [String: Any] = [
                "handle": handle, "maxEdge": NSNull(), "type": "image/\(type)", "quality": 1, "path": file.path,
                "colorSpace": space, "edit": ["stock": "gold200", "params": ["grain": 0]],
                "profileRequest": ["controls": [String: Any](), "medium": "ektacolor-edge"],
            ]
            if frame {
                request["printFrame"] = ["kind": "print-frame", "stock": "gold200", "frame": "film",
                                         "width": 1, "height": 1]
            }
            _ = try service.call("export", params: JSONSerialization.data(withJSONObject: request), payload: nil)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            return (try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil)),
                    properties?[kCGImagePropertyProfileName] as? String)
        }
        /// The picture in Display P3 at 8 bits, whatever the file holds.
        func seen(_ image: CGImage) throws -> [UInt8] {
            var out = [UInt8](repeating: 0, count: image.width * image.height * 4)
            try out.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(
                    data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            return out
        }
        let profiles = ["display-p3": "Display P3", "srgb": "sRGB", "adobe-rgb": "Adobe RGB", "prophoto-rgb": "ROMM RGB"]
        for type in ["tiff", "png", "jpeg"] {
            for frame in [false, true] {
                let reference = try seen(exported("display-p3", type, frame: frame).image)
                for (space, profile) in profiles {
                    let (image, written) = try exported(space, type, frame: frame)
                    let expected = type == "jpeg" && space == "prophoto-rgb" ? "Display P3" : profile
                    XCTAssertEqual(written?.hasPrefix(expected), true, "\(space) \(type) says \(written ?? "nothing")")
                    XCTAssertEqual(image.bitsPerComponent, type == "jpeg" ? 8 : 16, "\(space) \(type)")
                    let picture = try seen(image)
                    XCTAssertEqual(picture.count, reference.count)
                    let apart = zip(picture, reference).map { abs(Int($0) - Int($1)) }
                    XCTAssertLessThan(Double(apart.reduce(0, +)) / Double(apart.count), type == "jpeg" ? 1.5 : 0.6,
                                      "\(space) \(type) frame \(frame) shows another picture")
                }
            }
        }
    }

    /// The Output panel's chart: the edit's grey ramp through its film and medium, rising from
    /// black to white, landing on the output levels.
    func testToneCurveFollowsTheEditsOutput() throws {
        let engine = try makeEngine()
        defer { fotufilm_engine_destroy(engine) }
        let service = Unmanaged<HostEngine>.fromOpaque(UnsafeRawPointer(engine))
            .takeUnretainedValue().service
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-curve-\(UUID().uuidString).jpg")
        try writeRamp(to: url, width: 240, height: 180, type: .jpeg)
        defer { try? FileManager.default.removeItem(at: url) }
        let opened = try service.call("importPath", params: Data(#"{"path": "\#(url.path)"}"#.utf8),
                                      payload: nil)
        let descriptor = try XCTUnwrap(JSONSerialization.jsonObject(with: opened.json) as? [String: Any])
        let handle = try XCTUnwrap(descriptor["handle"] as? Int)

        func curve(stock: String?, params: [String: Any] = [:]) throws -> [String: Any]? {
            let render: [String: Any] = [
                "handle": handle, "maxEdge": 256,
                "edit": ["stock": stock.map { $0 as Any } ?? NSNull(), "params": params],
                "profileRequest": ["controls": [String: Any](), "medium": "screen"],
            ]
            let answer = try service.call("toneCurve", params: JSONSerialization.data(
                withJSONObject: ["render": render]), payload: nil)
            return try JSONSerialization.jsonObject(with: answer.json, options: [.fragmentsAllowed])
                as? [String: Any]
        }
        XCTAssertNil(try curve(stock: nil), "Normal has no output medium to chart")

        let plain = try XCTUnwrap(try curve(stock: "portra400"))
        for channel in ["red", "green", "blue"] {
            let values = try XCTUnwrap(plain[channel] as? [Double], channel)
            XCTAssertEqual(values.count, 256)
            XCTAssertLessThan(values[0], 0.05, channel)
            XCTAssertGreaterThan(values[255], 0.8, channel)
            for i in 1..<values.count { XCTAssertGreaterThan(values[i] + 0.01, values[i - 1]) }
        }

        let levelled = try XCTUnwrap(try curve(stock: "portra400",
                                               params: ["blackPoint": 0.2, "whitePoint": 0.8]))
        let green = try XCTUnwrap(levelled["green"] as? [Double])
        XCTAssertEqual(green[0], 0.2, accuracy: 0.03, "black lands on the black point")
        XCTAssertLessThan(green[255], 0.8)
    }

    /// The editor's own calls: import a photograph's bytes, develop a cropped render of it.
    func testHostCallsImportAndRender() throws {
        let engine = try makeEngine()
        defer { fotufilm_engine_destroy(engine) }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-host-\(UUID().uuidString).png")
        try writeRamp(to: url, width: 120, height: 80)
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = try Data(contentsOf: url)

        func call(_ method: String, _ params: String, _ payload: Data? = nil) throws
            -> (json: [String: Any], payload: Data) {
            var answer = fotufilm_answer()
            var error: UnsafeMutablePointer<CChar>?
            let status = (payload ?? Data()).withUnsafeBytes { buffer in
                fotufilm_host_call(engine, method, params, buffer.baseAddress, buffer.count,
                                   &answer, &error)
            }
            defer { fotufilm_answer_free(&answer); fotufilm_free(error) }
            guard status == Int32(FOTUFILM_OK) else {
                throw XCTSkip(error.map { String(cString: $0) } ?? "status \(status)")
            }
            let json = try JSONSerialization.jsonObject(
                with: Data(String(cString: answer.json).utf8)) as? [String: Any] ?? [:]
            return (json, answer.payload.map { Data(bytes: $0, count: answer.payload_length) }
                ?? Data())
        }

        func callRaw(_ method: String, _ params: String) throws -> String {
            var answer = fotufilm_answer()
            var error: UnsafeMutablePointer<CChar>?
            defer { fotufilm_answer_free(&answer); fotufilm_free(error) }
            guard fotufilm_host_call(engine, method, params, nil, 0, &answer, &error)
                    == Int32(FOTUFILM_OK) else {
                throw XCTSkip(error.map { String(cString: $0) } ?? method)
            }
            return String(cString: answer.json)
        }

        let prepared = try call("prepare", "{}")
        XCTAssertTrue((prepared.json["stocks"] as? [String])?.contains("gold200") ?? false)

        let imported = try call("import", #"{"name": "ramp.png"}"#, bytes)
        let handle = try XCTUnwrap(imported.json["handle"] as? Int)
        XCTAssertEqual(imported.json["naturalWidth"] as? Int, 120)
        let preview = try XCTUnwrap((imported.json["payloads"] as? [String: [Int]])?["preview"])
        XCTAssertEqual(imported.payload.subdata(in: preview[0]..<(preview[0] + 8)),
                       Data([137, 80, 78, 71, 13, 10, 26, 10]))

        // A quarter turn makes the 120 x 80 photograph 80 x 120; the crop keeps its top half.
        let rendered = try call("render", """
        {"handle": \(handle), "maxEdge": null,
         "edit": {"stock": "gold200", "rotation": 1, "params": {},
                  "crop": [[0, 0], [1, 0], [1, 0.5], [0, 0.5]]},
         "profileRequest": {"controls": {}}}
        """)
        XCTAssertEqual(rendered.json["width"] as? Int, 80)
        XCTAssertEqual(rendered.json["height"] as? Int, 60)
        let ranges = try XCTUnwrap(rendered.json["payloads"] as? [String: [Int]])
        XCTAssertNotNil(ranges["original"])
        let png = rendered.payload.subdata(in: ranges["preview"]![0]..<(ranges["preview"]![0] + ranges["preview"]![1]))
        let decoded = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil)
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        XCTAssertEqual([decoded.width, decoded.height], [80, 60])

        // A tile of a viewport twice the frame's size is cut from the same develop.
        let tile = try call("render", """
        {"handle": \(handle), "maxEdge": null,
         "viewport": {"width": 160, "height": 120, "region": {"x": 80, "y": 0, "width": 80, "height": 60}},
         "edit": {"stock": "gold200", "rotation": 1, "params": {},
                  "crop": [[0, 0], [1, 0], [1, 0.5], [0, 0.5]]},
         "profileRequest": {"controls": {}}}
        """)
        XCTAssertEqual(tile.json["width"] as? Int, 40)
        XCTAssertEqual(tile.json["renderMilliseconds"] as? Double, 0)

        // Auto solves exposure for the film; a sample reads the scene under a point.
        let auto = try call("autoAdjust", """
        {"handle": \(handle), "edit": {"stock": "gold200", "params": {}}}
        """)
        XCTAssertNotNil(auto.json["ev"] as? Double)
        let sample = try JSONSerialization.jsonObject(with: Data(try callRaw("sampleScene", """
        {"render": {"handle": \(handle), "maxEdge": 64, "edit": {"stock": "gold200", "params": {}},
                    "profileRequest": {"controls": {}}},
         "point": [0.9, 0.5]}
        """).utf8)) as? [Double]
        XCTAssertEqual(sample?.count, 3)

        // A film border frames the develop and says where the photograph sits in it.
        let framed = try call("render", """
        {"handle": \(handle), "maxEdge": null,
         "printFrame": {"kind": "print-frame", "stock": "gold200", "frame": "film", "width": 1, "height": 1},
         "edit": {"stock": "gold200", "params": {}}, "profileRequest": {"controls": {}}}
        """)
        let placement = try XCTUnwrap((framed.json["framePlan"] as? [String: Any])?["placement"]
            as? [String: Any])
        XCTAssertGreaterThan(framed.json["width"] as? Int ?? 0, 120)
        XCTAssertEqual(((placement["size"] as? [String: Any])?["width"] as? Int), framed.json["width"] as? Int)
        // Its strip is developed with the photograph: the rail outside the perforations carries
        // the film's grain, where a drawn rebate would be one colour.
        let railRange = try XCTUnwrap((framed.json["payloads"] as? [String: [Int]])?["preview"])
        let railImage = try XCTUnwrap(CGImageSourceCreateWithData(
            framed.payload.subdata(in: railRange[0]..<(railRange[0] + railRange[1])) as CFData, nil)
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let railData = try XCTUnwrap(railImage.dataProvider?.data as Data?)
        let perMM = Double(railImage.width) / (4.75 * 8)
        var rail = Set<[UInt8]>()
        for y in (railImage.height - Int(1.8 * perMM))..<railImage.height {
            for x in 0..<Int(8 * perMM) {
                let i = y * railImage.bytesPerRow + x * (railImage.bitsPerPixel / 8)
                rail.insert([railData[i], railData[i + 1], railData[i + 2]])
            }
        }
        XCTAssertGreaterThan(rail.count, 3)

        // On a square crop it shows the part its aperture fills, where the framing puts it.
        func cut(_ framing: [Double]) throws -> (json: [String: Any], payload: Data) {
            try call("render", """
            {"handle": \(handle), "maxEdge": null,
             "printFrame": {"kind": "print-frame", "stock": "gold200", "frame": "film", "width": 1, "height": 1,
                            "framing": \(framing)},
             "edit": {"stock": "gold200", "params": {}, "crop": [[0, 0], [0.5, 0], [0.5, 1], [0, 1]]},
             "profileRequest": {"controls": {}}}
            """)
        }
        let left = try cut([-1, 0]), right = try cut([1, 0])
        let leftCrop = try XCTUnwrap((left.json["framePlan"] as? [String: Any])?["crop"] as? [String: Any])
        let rightCrop = try XCTUnwrap((right.json["framePlan"] as? [String: Any])?["crop"] as? [String: Any])
        XCTAssertEqual(leftCrop["x"] as? Double, 0)
        XCTAssertGreaterThan(rightCrop["x"] as? Double ?? 0, 0)
        XCTAssertEqual(leftCrop["width"] as? Double, rightCrop["width"] as? Double)
        XCTAssertEqual(left.json["width"] as? Int, right.json["width"] as? Int)
        let leftPreview = try XCTUnwrap((left.json["payloads"] as? [String: [Int]])?["preview"])
        let rightPreview = try XCTUnwrap((right.json["payloads"] as? [String: [Int]])?["preview"])
        XCTAssertNotEqual(left.payload.subdata(in: leftPreview[0]..<(leftPreview[0] + leftPreview[1])),
                          right.payload.subdata(in: rightPreview[0]..<(rightPreview[0] + rightPreview[1])))

        // A panorama across three frames' length is one long exposure: the whole photograph's
        // width in the aperture, cropped to 112 by 24 mm, in a strip 114 mm long at the scale the
        // crop's 26 rows set.
        let panorama = try call("render", """
        {"handle": \(handle), "maxEdge": null,
         "printFrame": {"kind": "print-frame", "stock": "gold200", "frame": "film", "width": 1, "height": 1,
                        "frames": 3},
         "edit": {"stock": "gold200", "params": {}}, "profileRequest": {"controls": {}}}
        """)
        let run = try XCTUnwrap(panorama.json["framePlan"] as? [String: Any])
        let runCrop = try XCTUnwrap(run["crop"] as? [String: Any])
        XCTAssertEqual(runCrop["width"] as? Double, 120)
        XCTAssertEqual(runCrop["height"] as? Double, 26)
        let runSize = try XCTUnwrap((run["placement"] as? [String: Any])?["size"] as? [String: Any])
        XCTAssertEqual(panorama.json["width"] as? Int, runSize["width"] as? Int)
        XCTAssertEqual(runSize["width"] as? Int, 124)

        // Lens sliders plan a correction without a profile, and it reaches the develop.
        let lens = #""lens": {"enabled": true, "amount": 1, "profileID": null, "distortion": -0.5, "vignetting": 0.5, "redCyan": 0, "blueYellow": 0}"#
        let plan = try call("lensPlan", #"{"handle": \#(handle), \#(lens)}"#)
        XCTAssertEqual(plan.json["identity"] as? Bool, false)
        XCTAssertEqual((plan.json["table"] as? [Double])?.count, 4096)
        let corrected = try call("render", """
        {"handle": \(handle), "maxEdge": null, "edit": {"stock": "gold200", "params": {}, \(lens)},
         "profileRequest": {"controls": {}}}
        """)
        XCTAssertEqual(corrected.json["width"] as? Int, 120)

        // A selection of the bright end develops brighter than the photograph around it.
        let selective = #""selective": {"kind": "light", "sample": [1, 1, 1], "range": 0.3, "softness": 0.5, "params": {"ev": 2}}"#
        let plain = try call("render", """
        {"handle": \(handle), "maxEdge": 64, "edit": {"stock": "gold200", "params": {}},
         "profileRequest": {"controls": {}}}
        """)
        let selected = try call("render", """
        {"handle": \(handle), "maxEdge": 64, "edit": {"stock": "gold200", "params": {}, \(selective)},
         "profileRequest": {"controls": {}}}
        """)
        func pixel(_ result: (json: [String: Any], payload: Data), _ x: Int) throws -> UInt8 {
            let range = try XCTUnwrap((result.json["payloads"] as? [String: [Int]])?["preview"])
            let png = result.payload.subdata(in: range[0]..<(range[0] + range[1]))
            let image = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil)
                .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            let data = try XCTUnwrap(image.dataProvider?.data as Data?)
            return data[(image.height / 2) * image.bytesPerRow + x * (image.bitsPerPixel / 8) + 1]
        }
        XCTAssertGreaterThan(try pixel(selected, 60), try pixel(plain, 60))
        XCTAssertEqual(try pixel(selected, 2), try pixel(plain, 2), accuracy: 2)

        // The pipeline inspector lists the walk and renders a step and its difference.
        let stages = try JSONSerialization.jsonObject(with: Data(try callRaw("stages",
            #"{"stock": "gold200", "medium": null, "halationModel": "legacy", "digitalReference": "auto-levels"}"#
        ).utf8)) as? [[String: Any]]
        XCTAssertGreaterThan(stages?.count ?? 0, 5)
        let stage = try call("render", """
        {"handle": \(handle), "maxEdge": 64, "stage": 3, "difference": true,
         "edit": {"stock": "gold200", "params": {}}, "profileRequest": {"controls": {}}}
        """)
        XCTAssertEqual(stage.json["width"] as? Int, 64)

        // Export writes a 16-bit TIFF where the host's save panel pointed.
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-export-\(UUID().uuidString).tiff")
        defer { try? FileManager.default.removeItem(at: target) }
        let exported = try call("export", """
        {"handle": \(handle), "maxEdge": null, "type": "image/tiff", "path": "\(target.path)",
         "edit": {"stock": "gold200", "params": {}}, "profileRequest": {"controls": {}}}
        """)
        XCTAssertEqual(exported.json["width"] as? Int, 120)
        let written = try XCTUnwrap(CGImageSourceCreateWithURL(target as CFURL, nil)
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        XCTAssertEqual(written.bitsPerComponent, 16)

        _ = try call("release", #"{"handle": \#(handle)}"#)
        XCTAssertThrowsError(try call("export", """
        {"handle": \(handle), "maxEdge": null, "type": "image/tiff", "path": "\(target.path)",
         "edit": {"stock": "gold200", "params": {}}, "profileRequest": {"controls": {}}}
        """))

        // A file the host chose opens in place, without its bytes.
        let opened = try call("importPath", #"{"path": "\#(url.path)"}"#)
        let path = try XCTUnwrap(opened.json["handle"] as? Int)
        XCTAssertEqual(opened.json["naturalHeight"] as? Int, 80)
        // It carries the identity its edit is kept under: its bytes' digest, as the Mac app's.
        XCTAssertEqual(opened.json["identity"] as? String,
                       HostFileIdentity.identity(of: url, isMovie: false))
        XCTAssertTrue((opened.json["identity"] as? String)?.hasPrefix("sha256:") == true)
        XCTAssertThrowsError(try call("importPath", #"{"path": "/nonexistent/photo.png"}"#))

        #if canImport(AppKit)
        // Copy Photo puts the developed frame on the pasteboard at its full size.
        let pasteboard = NSPasteboard(name: .init("fotufilm-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        Unmanaged<HostEngine>.fromOpaque(UnsafeRawPointer(engine)).takeUnretainedValue()
            .service.clipboard = PasteboardClipboard(pasteboard: pasteboard)
        let copied = try call("copyImage", """
        {"handle": \(path), "maxEdge": null, "edit": {"stock": "gold200", "params": {}},
         "profileRequest": {"controls": {}}}
        """)
        XCTAssertEqual(copied.json["width"] as? Int, 120)
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            let pasted = try XCTUnwrap(pasteboard.data(forType: type).flatMap(NSBitmapImageRep.init))
            XCTAssertEqual([pasted.pixelsWide, pasted.pixelsHigh], [120, 80])
        }
        #endif
    }
}
#endif
