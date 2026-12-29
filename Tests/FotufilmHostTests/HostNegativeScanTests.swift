import XCTest
import CFotufilmHost
@testable import FotufilmHost
import FotufilmCore
import FotufilmEditModel
import FotufilmImaging
#if canImport(CoreImage) && canImport(ImageIO)
import CoreImage
import ImageIO
import UniformTypeIdentifiers
#endif

final class HostNegativeScanTests: XCTestCase {
    private let border = SIMD3<Float>(0.8, 0.45, 0.2)

    /// A 135 frame as linear Rec. 2020 RGBA: clear rebate above and below, a dense holder at the
    /// left, and a picture whose density rises left to right, with a light spot in the middle.
    private func strip(width: Int, height: Int) -> [Float] {
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let u = Double(x) / Double(width), v = Double(y) / Double(height)
            var density: [Float] = [0.02, 0.02, 0.02]
            if u < 0.04 {
                density = [4, 4, 4]
            } else if u > 0.97 {
                // An open holder: more light than any film passes.
                density = [-1, -1, -1]
            } else if u > 0.1, u < 0.9, v > 0.15, v < 0.85 {
                let scene = Float((u - 0.1) / 0.8)
                density = (0..<3).map { 0.2 + scene * (1.2 + 0.1 * Float($0)) }
                if abs(u - 0.5) < 0.05, abs(v - 0.5) < 0.05 { density = [0.4, 0.9, 1.3] }
            }
            for c in 0..<3 { rgba[(y * width + x) * 4 + c] = border[c] * pow(10, -density[c]) }
        } }
        return rgba
    }

    private func service(lights: URL? = nil) throws -> (HostService, OpaquePointer) {
        var error: UnsafeMutablePointer<CChar>?
        guard let engine = fotufilm_engine_create(&error) else {
            defer { fotufilm_free(error) }
            throw XCTSkip(error.map { String(cString: $0) } ?? "no engine")
        }
        let service = Unmanaged<HostEngine>.fromOpaque(UnsafeRawPointer(engine))
            .takeUnretainedValue().service
        service.negativeScans = HostNegativeScans(lights: HostNegativeLightFrames(
            directory: lights ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("fotufilm-lights-\(UUID().uuidString)")))
        return (service, engine)
    }

    private func call(_ service: HostService, _ method: String, _ params: [String: Any],
                      payload: [UInt8]? = nil) throws -> (json: [String: Any], payload: [UInt8]) {
        let data = try JSONSerialization.data(withJSONObject: params)
        let answer = try payload.map { bytes in
            try bytes.withUnsafeBytes { try service.call(method, params: data, payload: $0) }
        } ?? service.call(method, params: data, payload: nil)
        return (try JSONSerialization.jsonObject(with: answer.json) as? [String: Any] ?? [:],
                answer.payload)
    }

    /// Opens a strip held in memory as a negative document.
    private func open(_ service: HostService, width: Int, height: Int) -> Int {
        let image = HostImage(rgba: strip(width: width, height: height), width: width,
                              height: height, contentHeadroom: 1)
        let handle = service.register(image)
        let lights = service.negativeScans.lights
        service.negativeScans.add(HostNegativeScan(scan: image) { lights.frame($0)?.measured },
                                  handle: handle)
        return handle
    }

    /// A render request for a negative document read as `stock`, with the print's own controls.
    private func request(_ handle: Int, stock: String? = "gold200", maxEdge: Int? = nil,
                         negative: [String: Any] = [:], medium: String? = nil,
                         controls: [String: Any] = [:]) -> [String: Any] {
        var settings: [String: Any] = ["controls": controls]
        if let medium { settings["medium"] = medium }
        return ["handle": handle, "maxEdge": maxEdge ?? NSNull(),
                "edit": ["stock": stock.map { $0 as Any } ?? NSNull(), "params": [:], "negative": negative],
                "profileRequest": settings]
    }

    /// The editor's develop of a request: display-linear Display P3 RGBA.
    private func develop(_ service: HostService, _ body: [String: Any]) throws
        -> (rgba: [Float], width: Int, height: Int) {
        let prepared = try service.prepare(JSONSerialization.data(withJSONObject: body))
        let scene = try service.framedScene(prepared)
        let (width, height) = prepared.sizes.output
        var rgba = [Float](repeating: 0, count: width * height * 4)
        try rgba.withUnsafeMutableBytes { buffer in
            try service.engine.develop(scene, width: width, height: height, contentHeadroom: 1,
                                       edit: prepared.edit,
                                       into: .init(maxEdge: 0, format: .rgba32FloatLinearP3,
                                                   pixels: buffer.baseAddress!,
                                                   rowBytes: width * 16, capacity: buffer.count))
        }
        return (rgba, width, height)
    }

    // MARK: - A negative document

    #if canImport(CoreImage)
    /// A light frame measured without Core Image evens a scan out as the apps' measurement does.
    func testPortableLightMeasurementMatchesCoreImage() throws {
        let width = 320, height = 200
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let dx = Float(x) / Float(width) - 0.5, dy = Float(y) / Float(height) - 0.5
            for c in 0..<3 {
                rgba[(y * width + x) * 4 + c] = (1 - 0.9 * (dx * dx + dy * dy)) * (0.6 + 0.1 * Float(c))
            }
        } }
        let photo = CIImage(bitmapData: rgba.withUnsafeBufferPointer { Data(buffer: $0) },
                            bytesPerRow: width * 16, size: CGSize(width: width, height: height),
                            format: .RGBAf, colorSpace: NegativeScanImport.linearSpace)
        let apps = try NegativeLightFrame(photo: photo)
        let ours = try NegativeLightFrame(linearSRGB: rgba, width: width, height: height)
        XCTAssertEqual([ours.width, ours.height], [apps.width, apps.height])
        for (u, v) in [(0.5, 0.5), (0.1, 0.1), (0.9, 0.3), (0.3, 0.95)] as [(Float, Float)] {
            let a = apps.gain(x: u, y: v), b = ours.gain(x: u, y: v)
            for c in 0..<3 { XCTAssertEqual(a[c], b[c], accuracy: 0.03, "at \(u), \(v)") }
        }
    }
    #endif

    /// A negative develops through the editor's own print: the scan read as the edit's film
    /// against its film base, then whatever the Print panel sets.
    func testNegativeDocumentPrintsThroughTheEditorsPrint() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let handle = open(service, width: 300, height: 200)

        // The rebate in the picture's top rows, picked as the Film panel picks it.
        let sampled = try JSONSerialization.jsonObject(with: service.call(
            "negativeSampleFilmBase",
            params: JSONSerialization.data(withJSONObject: [
                "render": request(handle, maxEdge: 150), "point": [0.5, 0.05]]),
            payload: nil).json) as? [Double]
        let measured = try XCTUnwrap(sampled)
        for c in 0..<3 {
            XCTAssertEqual(Float(measured[c]), border[c] * pow(10, -0.02), accuracy: 1e-3)
        }

        // A rectangle drawn across the rebate and into the picture gives the clearest film in
        // it, the rebate's, where its middle is picture.
        func clearest(_ area: [Double]) throws -> [Double]? {
            try JSONSerialization.jsonObject(with: service.call(
                "negativeSampleFilmBase",
                params: JSONSerialization.data(withJSONObject: [
                    "render": request(handle, maxEdge: 150), "area": area]),
                payload: nil).json) as? [Double]
        }
        let drawn = try XCTUnwrap(try clearest([0.2, 0.02, 0.8, 0.5]))
        for c in 0..<3 {
            XCTAssertEqual(Float(drawn[c]), border[c] * pow(10, -0.02), accuracy: 1e-3)
        }
        // Inside the picture it is the thinnest of the picture, which is no clear film.
        let pictured = try XCTUnwrap(try clearest([0.5, 0.3, 0.8, 0.7]))
        XCTAssertLessThan(Float(pictured[1]), border.y * 0.5)
        // A rectangle with no size, or one past the frame, points nowhere; and a neutral is
        // picked at a point, never over an area.
        for bad in [[0.5, 0.2, 0.5, 0.6], [0.2, 0.6, 0.8, 0.3], [0.2, 0.1, 1.4, 0.3], [0.2, 0.1, 0.8]] {
            XCTAssertThrowsError(try clearest(bad), "\(bad)") { error in
                XCTAssertEqual((error as? HostEngine.Failure)?.description,
                               HostService.pointAtFilmBase.description)
            }
        }
        XCTAssertThrowsError(try service.call(
            "negativeSampleNeutral",
            params: JSONSerialization.data(withJSONObject: [
                "render": request(handle, maxEdge: 150), "area": [0.2, 0.02, 0.8, 0.5]]),
            payload: nil))

        // Something in the picture picked as neutral reads the same way: the scan's own samples
        // there, which the edit keeps beside the clear film.
        let picked = try XCTUnwrap(JSONSerialization.jsonObject(with: service.call(
            "negativeSampleNeutral",
            params: JSONSerialization.data(withJSONObject: [
                "render": request(handle, maxEdge: 150), "point": [0.5, 0.5]]),
            payload: nil).json) as? [Double])
        for (c, density) in [Float(0.4), 0.9, 1.3].enumerated() {
            XCTAssertEqual(Float(picked[c]), border[c] * pow(10, -density), accuracy: 1e-3)
        }
        XCTAssertThrowsError(try service.call(
            "negativeSampleNeutral",
            params: JSONSerialization.data(withJSONObject: [
                "render": request(handle, maxEdge: 150), "point": [1.5, 0.5]]),
            payload: nil)) { error in
            XCTAssertEqual((error as? HostEngine.Failure)?.description,
                           HostService.pointAtNeutral.description)
        }

        // Read as Gold 200 on Digital Reference: the denser negative prints brighter, and the open
        // holder, outside the film's densities, prints black.
        let reading = ["border": measured]
        let film = try develop(service, request(handle, maxEdge: 150, negative: reading))
        XCTAssertEqual([film.width, film.height], [150, 100])
        func green(_ print: (rgba: [Float], width: Int, height: Int), _ x: Int, _ y: Int) -> Float {
            print.rgba[(y * print.width + x) * 4 + 1]
        }
        XCTAssertGreaterThan(green(film, 120, 50), green(film, 30, 50))
        XCTAssertEqual(green(film, 149, 50), 0)
        // The dense holder at the left passes no light, and prints as white as the picture's
        // densest end or whiter.
        XCTAssertGreaterThanOrEqual(green(film, 2, 50), green(film, 130, 50))

        // Until clear film is picked the base is estimated from the thinnest film of the scan
        // (here the open holder, which a pick then corrects).
        let estimated = try develop(service, request(handle, maxEdge: 150))
        XCTAssertNotEqual(green(estimated, 60, 50), green(film, 60, 50), accuracy: 1e-3)

        // The Print panel's own controls act on it: screen exposure, and an RA-4 paper.
        let brighter = try develop(service, request(handle, maxEdge: 150, negative: reading,
                                                    controls: ["screenExposure": 1]))
        XCTAssertGreaterThan(green(brighter, 60, 50), green(film, 60, 50))
        let paper = try develop(service, request(handle, maxEdge: 150, negative: reading,
                                                 medium: PrintPaper.crystalArchive.rawValue))
        XCTAssertNotEqual(green(paper, 60, 50), green(film, 60, 50), accuracy: 1e-3)

        // The editor's crop frames it like any photograph.
        var cropped = request(handle, maxEdge: 150, negative: reading)
        cropped["edit"] = (cropped["edit"] as! [String: Any]).merging([
            "crop": [[0.1, 0.15], [0.9, 0.15], [0.9, 0.85], [0.1, 0.85]],
        ]) { $1 }
        let framed = try develop(service, cropped)
        XCTAssertEqual(framed.width, 150)
        XCTAssertLessThan(framed.height, 100)

        // A slide has no negative to read; no film at all asks for one.
        let slide = try XCTUnwrap(FilmStock.presetIDs.first { FilmStock.presets[$0]!.isReversal })
        XCTAssertThrowsError(try develop(service, request(handle, stock: slide)))
        _ = try call(service, "release", ["handle": handle])
        XCTAssertNil(service.negativeScans.scan(handle))
    }

    /// With no film chosen (Normal) a negative develops as a plain positive, like any photograph
    /// without film: no print, and the photograph's own controls act on it.
    func testANegativeWithoutAFilmDevelopsAsAPlainPositive() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let handle = open(service, width: 300, height: 200)
        let reading: [String: Any] = ["border": border.indices.map { Double(border[$0]) }]
        let plain = try develop(service, request(handle, stock: nil, maxEdge: 150, negative: reading))
        XCTAssertEqual([plain.width, plain.height], [150, 100])
        func green(_ print: (rgba: [Float], width: Int, height: Int), _ x: Int, _ y: Int) -> Float {
            print.rgba[(y * print.width + x) * 4 + 1]
        }
        // The denser negative is the brighter scene, and clear film is near black.
        XCTAssertGreaterThan(green(plain, 120, 50), green(plain, 30, 50))
        XCTAssertLessThan(green(plain, 75, 5), green(plain, 30, 50))
        // It is no print: the film's own reading of the same scan differs.
        let film = try develop(service, request(handle, maxEdge: 150, negative: reading))
        XCTAssertNotEqual(green(plain, 60, 50), green(film, 60, 50), accuracy: 1e-3)
        // Exposure brightens it, as it does a photograph.
        var exposed = request(handle, stock: nil, maxEdge: 150, negative: reading)
        exposed["edit"] = (exposed["edit"] as! [String: Any]).merging(["params": ["ev": 1]]) { $1 }
        XCTAssertGreaterThan(green(try develop(service, exposed), 60, 50), green(plain, 60, 50))
    }

    /// `scan` as a lens with this correction would have photographed it: each pixel is the one the
    /// correction takes there, less the light it puts back.
    private func photographed(_ scan: [Float], width: Int, height: Int, table: [Float]) -> [Float] {
        let rows = table.count / 4
        let halfW = Double(width) / 2, halfH = Double(height) / 2, half = hypot(halfW, halfH)
        var out = scan
        scan.withUnsafeBufferPointer { source in
            for y in 0..<height { for x in 0..<width {
                let dx = Double(x) + 0.5 - halfW, dy = Double(y) + 0.5 - halfH
                let landed = hypot(dx, dy) / half
                var from = landed, row = 0.0
                for _ in 0..<40 {
                    row = min(from, 1) * Double(rows - 1)
                    from = landed / Double(table[Int(row) * 4 + 1])
                }
                let gain = table[Int(row) * 4 + 3], scale = landed > 0 ? from / landed : 1
                for c in 0..<3 {
                    out[(y * width + x) * 4 + c] = SceneGeometry.bilinear(
                        source, width, height, c, halfW + dx * scale - 0.5, halfH + dy * scale - 0.5)
                        / gain
                }
            } }
        }
        return out
    }

    /// A scan photographed through a lens that bends lines and dims corners, with the correction
    /// for it set, measures and develops as the scan a perfect lens would have made: read as a
    /// film or not, its clear film estimated from the corrected scan.
    func testALensIsCorrectedBeforeTheScanIsRead() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let width = 600, height = 400
        // A rebate all round: a holder at an edge would be cut by the bent picture's own edge.
        var clean = strip(width: width, height: height)
        for y in 0..<height { for x in 0..<width where x < width / 10 || x >= width * 9 / 10 {
            for c in 0..<3 { clean[(y * width + x) * 4 + c] = border[c] * pow(10, -0.02) }
        } }
        let lens: [String: Any] = ["enabled": true, "amount": 1, "profileID": NSNull(),
                                   "distortion": -0.5, "vignetting": -0.6,
                                   "redCyan": 0, "blueYellow": 0]
        let blank = HostImage(rgba: clean, width: width, height: height, contentHeadroom: 1)
        let setting = try JSONDecoder().decode(SceneGeometry.Lens.self,
                                               from: JSONSerialization.data(withJSONObject: lens))
        let table = try XCTUnwrap(service.lensTable(blank, setting))
        func document(_ rgba: [Float]) -> Int {
            let image = HostImage(rgba: rgba, width: width, height: height, contentHeadroom: 1)
            let handle = service.register(image)
            service.negativeScans.add(HostNegativeScan(scan: image) { _ in nil }, handle: handle)
            return handle
        }
        let perfect = document(clean)
        let bent = document(photographed(clean, width: width, height: height, table: table))
        func body(_ handle: Int, stock: String?, corrected: Bool) throws -> [String: Any] {
            var body = request(handle, stock: stock, maxEdge: 300, negative: ["reading": 2])
            var edit = try XCTUnwrap(body["edit"] as? [String: Any])
            if corrected { edit["lens"] = lens }
            body["edit"] = edit
            return body
        }
        func measured(_ handle: Int, corrected: Bool) throws -> [Double] {
            let prepared = try service.prepare(JSONSerialization.data(
                withJSONObject: body(handle, stock: "gold200", corrected: corrected)))
            let measure = try XCTUnwrap(prepared.negativeMeasure)
            return try ["border", "midtone", "denseEnd"].flatMap {
                try XCTUnwrap(measure[$0] as? [Double])
            }
        }
        func largest(_ a: [Double], _ b: [Double]) -> Double {
            zip(a, b).map { abs($0 - $1) }.max() ?? 0
        }
        let aim = try measured(perfect, corrected: false)
        XCTAssertLessThan(largest(try measured(bent, corrected: true), aim), 0.02)
        XCTAssertGreaterThan(largest(try measured(bent, corrected: false), aim), 0.04)

        for stock in ["gold200", nil] as [String?] {
            let aim = try develop(service, body(perfect, stock: stock, corrected: false))
            /// The mean difference in green over the picture, inside its edges.
            func difference(corrected: Bool) throws -> Float {
                let print = try develop(service, body(bent, stock: stock, corrected: corrected))
                var sum: Float = 0, count: Float = 0
                for y in 40..<160 { for x in 40..<260 {
                    let i = (y * print.width + x) * 4 + 1
                    sum += abs(print.rgba[i] - aim.rgba[i])
                    count += 1
                } }
                return sum / count
            }
            let left = try difference(corrected: true), before = try difference(corrected: false)
            // What is left is the clear film read a hundredth bright, where the correction
            // reaches past the scan's edge and repeats its last pixels.
            XCTAssertLessThan(left, before / 4, "\(stock ?? "Normal"): \(left) of \(before)")
        }

        // Auto Crop lays its crop on the corrected scan too.
        func cropped(_ handle: Int, corrected: Bool) throws -> [Double] {
            let found = try call(service, "autoCrop",
                                 corrected ? ["handle": handle, "lens": lens] : ["handle": handle])
            return try XCTUnwrap(found.json["crop"] as? [[Double]]).flatMap { $0 }
        }
        let frame = try cropped(perfect, corrected: false)
        XCTAssertLessThan(largest(try cropped(bent, corrected: true), frame), 0.006)
        XCTAssertGreaterThan(largest(try cropped(bent, corrected: false), frame), 0.012)
    }

    /// A light frame was photographed through the scan's own lens, so it has the lens's falloff
    /// already; a scan read without a film has its light corrected before it is read.
    func testALensIsNotCorrectedTwice() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let handle = open(service, width: 300, height: 200)
        let light = try service.negativeScans.lights.add(NegativeLightFrame(
            linearSRGB: [Float](repeating: 1, count: 96 * 64 * 4), width: 96, height: 64))
        defer { service.negativeScans.lights.remove(light.id) }
        func geometry(stock: String?, light: String?) throws -> SceneGeometry.Lens? {
            var body = request(handle, stock: stock, maxEdge: 150,
                               negative: ["reading": 2, "lightFrame": light.map { $0 as Any } ?? NSNull()])
            var edit = try XCTUnwrap(body["edit"] as? [String: Any])
            edit["lens"] = ["enabled": true, "distortion": 0, "vignetting": -0.5, "redCyan": 0,
                            "blueYellow": 0]
            body["edit"] = edit
            return try service.prepare(JSONSerialization.data(withJSONObject: body)).geometry.lens
        }
        XCTAssertEqual(try geometry(stock: "gold200", light: nil)?.evened, false)
        XCTAssertEqual(try geometry(stock: "gold200", light: light.id)?.evened, true)
        XCTAssertEqual(try geometry(stock: "gold200", light: nil)?.movesOnly, false)
        let plain = try XCTUnwrap(geometry(stock: nil, light: nil))
        XCTAssertTrue(plain.movesOnly)
        // Only the vignetting was set, so nothing is left for the positive.
        let table = try service.lensTable(HostImage(rgba: [1, 1, 1, 1], width: 1, height: 1,
                                                    contentHeadroom: 1), plain)
        XCTAssertTrue((table ?? []).allSatisfy { abs($0 - 1) < 1e-6 })
    }

    /// The picture's corners on `strip`'s frame, as an edit's Picture Area.
    private let pictureArea = [[0.1, 0.15], [0.9, 0.15], [0.9, 0.85], [0.1, 0.85]]

    /// A film exposed through a lens that bends lines and dims corners, corrected for it, prints as
    /// the film a perfect lens would have exposed, read as a film or not.
    func testTheFilmCamerasLensIsCorrectedOnThePicture() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let width = 600, height = 400
        let setting = WebNativeEdit.Negative.FilmLens(distortion: -0.5, vignetting: -0.6)
        let table = try XCTUnwrap(service.filmLensTable(setting))
        let size = SIMD2(Double(width), Double(height))
        let corners = pictureArea.map { SIMD2($0[0], $0[1]) * size }
        let placed = try XCTUnwrap(SceneGeometry.FilmLens(corners: corners, size: size, table: table,
                                                          light: .none))
        // Bars across the picture, in decades over the film's toe, from its middle outwards.
        func exposure(_ q: SIMD2<Double>) -> Float {
            pow(10, 0.9 + 0.5 * Float(sin(q.x * 14) * cos(q.y * 11)) + 0.2 * Float(q.x))
        }
        let gamma = HostService.contrast(of: service.engine.stock("gold200"))
        /// The scan of a film exposed so: `bent` through the lens, else through a perfect one that
        /// covers what the correction shows.
        func film(bent: Bool) -> Int {
            var rgba = [Float](repeating: 1, count: width * height * 4)
            for y in 0..<height { for x in 0..<width {
                let point = SIMD2(Double(x) + 0.5, Double(y) + 0.5)
                var light: Float = 0
                if placed.holds(point) {
                    let landed = (point - placed.center) / placed.half
                    if bent {
                        let radius = hypot(landed.x, landed.y)
                        var from = radius
                        for _ in 0..<40 { from = radius / SceneGeometry.lensRow(table, at: from)[1] }
                        light = exposure(landed * (radius > 0 ? from / radius : 1))
                            / Float(SceneGeometry.lensRow(table, at: from)[3])
                    } else {
                        light = exposure(landed * placed.scale)
                    }
                }
                for c in 0..<3 {
                    rgba[(y * width + x) * 4 + c] = border[c] * pow(1 + light, -gamma[c])
                }
            } }
            let image = HostImage(rgba: rgba, width: width, height: height, contentHeadroom: 1)
            let handle = service.register(image)
            service.negativeScans.add(HostNegativeScan(scan: image) { _ in nil }, handle: handle)
            return handle
        }
        let perfect = film(bent: false), bent = film(bent: true)
        for stock in ["gold200", nil] as [String?] {
            func print(_ handle: Int, lens: Bool) throws -> [Float] {
                try develop(service, request(handle, stock: stock, maxEdge: 300, negative: [
                    "reading": 2, "area": pictureArea,
                    "filmLens": ["enabled": lens, "distortion": -0.5, "vignetting": -0.6],
                ])).rgba
            }
            let aim = try print(perfect, lens: false)
            func difference(_ print: [Float]) -> Float {
                var sum: Float = 0, count: Float = 0
                for y in 34..<166 { for x in 34..<266 {
                    sum += abs(print[(y * 300 + x) * 4 + 1] - aim[(y * 300 + x) * 4 + 1])
                    count += 1
                } }
                return sum / count
            }
            let left = difference(try print(bent, lens: true))
            let before = difference(try print(bent, lens: false))
            XCTAssertLessThan(left, before / 8, "\(stock ?? "Normal"): \(left) of \(before)")
        }
    }

    /// The film camera's lens is off until it is turned on, and then leaves the film around the
    /// picture and the holder as they are, whether the picture is picked or found.
    func testTheFilmCamerasLensChangesThePictureAlone() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        // A frame in a holder, with its rebate all round.
        let width = 480, height = 320, holder = 14, rebate = 34
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let edge = min(x, y, width - 1 - x, height - 1 - y)
            let scene = 0.7 + 0.4 * sin(Float(x) / 17) * cos(Float(y) / 13)
            for c in 0..<3 {
                let density = edge < holder ? 4 : edge < rebate ? 0.02 : scene * (1 + 0.1 * Float(c))
                rgba[(y * width + x) * 4 + c] = border[c] * pow(10, -density)
            }
        } }
        let image = HostImage(rgba: rgba, width: width, height: height, contentHeadroom: 1)
        let handle = service.register(image)
        service.negativeScans.add(HostNegativeScan(scan: image) { _ in nil }, handle: handle)
        let lens: [String: Any] = ["distortion": -0.8, "vignetting": -0.6, "redCyan": 0.5]
        func scene(_ negative: [String: Any], stock: String? = "gold200") throws
            -> (rgba: [Float], lens: SceneGeometry.FilmLens?) {
            var negative = negative
            negative["reading"] = 2
            let prepared = try service.prepare(JSONSerialization.data(
                withJSONObject: request(handle, stock: stock, negative: negative)))
            return (try service.framedScene(prepared), prepared.geometry.filmLens)
        }
        let (left, top) = (Double(rebate) / Double(width), Double(rebate) / Double(height))
        let area = [[left, top], [1 - left, top], [1 - left, 1 - top], [left, 1 - top]]
        for picked in [true, false] {
            var negative: [String: Any] = [:]
            if picked { negative["area"] = area }
            let without = try scene(negative)
            XCTAssertNil(without.lens)
            negative["filmLens"] = lens.merging(["enabled": false]) { $1 }
            let off = try scene(negative)
            XCTAssertNil(off.lens)
            XCTAssertEqual(off.rgba, without.rgba)
            negative["filmLens"] = lens.merging(["enabled": true]) { $1 }
            let on = try scene(negative)
            let placed = try XCTUnwrap(on.lens)
            // A found picture is found to a few pixels.
            for (corner, point) in zip(area, placed.corners) {
                XCTAssertEqual(point.x, corner[0] * Double(width), accuracy: picked ? 1e-6 : 4)
                XCTAssertEqual(point.y, corner[1] * Double(height), accuracy: picked ? 1e-6 : 4)
            }
            var changed = (inside: 0, outside: 0)
            for y in 0..<height { for x in 0..<width {
                let i = (y * width + x) * 4
                guard on.rgba[i..<i + 3] != without.rgba[i..<i + 3] else { continue }
                if placed.holds(SIMD2(Double(x) + 0.5, Double(y) + 0.5)) {
                    changed.inside += 1
                } else {
                    changed.outside += 1
                }
            } }
            XCTAssertEqual(changed.outside, 0)
            XCTAssertGreaterThan(changed.inside, 90_000)
        }
        // Read without a film, the positive is the light itself.
        XCTAssertEqual(try scene(["filmLens": lens.merging(["enabled": true]) { $1 }],
                                 stock: nil).lens?.light, .scene)
    }

    /// The corrected picture reaches its frame's edges without reading the film past them.
    func testTheFilmCamerasLensReadsNothingPastThePicture() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let size = SIMD2(600.0, 400.0)
        let corners = pictureArea.map { SIMD2($0[0], $0[1]) * size }
        for distortion in [-1.0, -0.4, 0.4, 1.0] {
            let table = try XCTUnwrap(service.filmLensTable(.init(distortion: distortion)))
            let lens = try XCTUnwrap(SceneGeometry.FilmLens(corners: corners, size: size, table: table,
                                                            light: .none))
            var nearest = Double.infinity
            for x in stride(from: corners[0].x, through: corners[1].x, by: 4) {
                for y in [corners[0].y, corners[2].y] {
                    let from = (SIMD2(x, y) - lens.center) * lens.scale
                    let row = SceneGeometry.lensRow(table, at: hypot(from.x, from.y) / lens.half)
                    let read = lens.center + from * row[1]
                    let past = max(corners[0].y - read.y, read.y - corners[2].y,
                                   corners[0].x - read.x, read.x - corners[2].x)
                    XCTAssertLessThan(past, 0.01, "\(distortion)")
                    nearest = min(nearest, -past)
                }
            }
            // As much of it as fits: somewhere it touches an edge.
            XCTAssertLessThan(nearest, 0.5, "\(distortion)")
        }
    }

    /// A profile measured at several apertures says how dark the corners were only at one of them.
    func testAFilmLensOfUnknownApertureKeepsItsVignetting() throws {
        let profile = LensProfile(maker: "Test", model: "50mm f/1.8", calibrations: [1.8, 8].map {
            LensCalibration(focalLength: 50, aperture: $0, distortion: .ptLens(a: 0, b: 0.02, c: 0),
                            vignetting: .radial(k1: $0 < 4 ? -0.6 : -0.1, k2: 0, k3: 0))
        })
        /// Halfway out, since a profile holds the corners where they are.
        func halfway(_ aperture: Float?) throws -> SIMD4<Double> {
            let plan = try HostService.filmLensPlan(
                .init(profileID: profile.id, aperture: aperture), profile: profile)
            return SceneGeometry.lensRow(plan.table, at: 0.5)
        }
        XCTAssertEqual(try halfway(nil).w, 1, accuracy: 1e-6)
        XCTAssertEqual(try halfway(nil).y, try halfway(8).y)
        XCTAssertNotEqual(try halfway(nil).y, 1, accuracy: 1e-3)
        XCTAssertGreaterThan(try halfway(1.8).w, try halfway(8).w)
        XCTAssertGreaterThan(try halfway(8).w, 1)
    }

    /// A frame measures its own densest end for its roll, and develops on the roll's colour: a
    /// roll of the frame's own colour is no change, another colour is, read as a film or not.
    func testAFrameMeasuresForItsRollAndDevelopsOnTheRollsColour() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let handle = open(service, width: 300, height: 200)
        let reading: [String: Any] = ["border": border.indices.map { Double(border[$0]) }]
        let prepared = try service.prepare(JSONSerialization.data(
            withJSONObject: request(handle, maxEdge: 150, negative: reading)))
        let measure = try XCTUnwrap(prepared.negativeMeasure)
        let dense = try XCTUnwrap(measure["denseEnd"] as? [Double])
        XCTAssertEqual(dense.count, 3)
        XCTAssertGreaterThan(dense[1], 0.05)
        XCTAssertEqual((measure["border"] as? [Double])?.map(Float.init), [border.x, border.y, border.z])

        func green(_ print: (rgba: [Float], width: Int, height: Int)) -> Float {
            print.rgba[(50 * print.width + 60) * 4 + 1]
        }
        func red(_ print: (rgba: [Float], width: Int, height: Int)) -> Float {
            print.rgba[(50 * print.width + 60) * 4]
        }
        func rolled(_ colour: [Double]) -> [String: Any] {
            reading.merging(["roll": ["colour": colour, "frames": 12]]) { $1 }
        }
        let own = [dense[0] / dense[1], dense[2] / dense[1]]
        let warmer = [own[0] * 0.8, own[1]]
        for stock in ["gold200", nil] as [String?] {
            let alone = try develop(service, request(handle, stock: stock, maxEdge: 150, negative: reading))
            let same = try develop(service, request(handle, stock: stock, maxEdge: 150, negative: rolled(own)))
            let other = try develop(service, request(handle, stock: stock, maxEdge: 150,
                                                     negative: rolled(warmer)))
            XCTAssertEqual(red(same), red(alone), accuracy: 1e-4, stock ?? "Normal")
            XCTAssertNotEqual(red(other), red(alone), accuracy: 1e-3, stock ?? "Normal")
            // The roll's colour leaves green, which times the frame, where it was.
            XCTAssertEqual(green(other), green(alone), accuracy: 2e-2, stock ?? "Normal")
        }
        // The measurement stays the frame's own whatever roll it is balanced on.
        let onRoll = try service.prepare(JSONSerialization.data(
            withJSONObject: request(handle, maxEdge: 150, negative: rolled(warmer))))
        XCTAssertEqual(onRoll.negativeMeasure?["denseEnd"] as? [Double], dense)
    }

    /// A frame on a roll that measured its clear film's colour is read against its own clear
    /// film in that colour, and still says its own for the roll to be measured again.
    func testAFrameOnItsRollIsReadAgainstTheRollsColourOfClearFilm() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let handle = open(service, width: 300, height: 200)
        func prepared(_ negative: [String: Any]) throws -> HostService.Prepared {
            try service.prepare(JSONSerialization.data(withJSONObject: request(
                handle, maxEdge: 150, negative: negative)))
        }
        let alone = try XCTUnwrap(try prepared(["reading": 2]).negativeMeasure)
        let own = try XCTUnwrap(alone["clear"] as? [Double])
        XCTAssertEqual(alone["border"] as? [Double], own)
        // A roll whose clear film is a little redder than this frame read its own.
        let colour = [own[0] / own[1] * 1.1, own[2] / own[1]]
        let roll: [String: Any] = ["colour": [1, 1], "frames": 8, "clear": colour]
        let rolled = try XCTUnwrap(try prepared(["reading": 2, "roll": roll]).negativeMeasure)
        XCTAssertEqual(rolled["clear"] as? [Double], own)
        let border = try XCTUnwrap(rolled["border"] as? [Double])
        XCTAssertEqual(border[1], own[1], accuracy: 1e-6)
        XCTAssertEqual(border[0], own[0] * 1.1, accuracy: 1e-5)
        XCTAssertEqual(border[2], own[2], accuracy: 1e-6)
        // A scan merged from an exposure under each LED keeps its own, and gives its roll none.
        let merged = try XCTUnwrap(try prepared(
            ["reading": 2, "roll": roll, "scanLight": "rgb"]).negativeMeasure)
        XCTAssertEqual(merged["border"] as? [Double], own)
        XCTAssertTrue(merged["clear"] is NSNull)
        // Clear film sampled on the frame is the frame's, whatever its roll.
        let sampled = try XCTUnwrap(try prepared(
            ["reading": 2, "roll": roll, "border": own]).negativeMeasure)
        XCTAssertEqual(sampled["border"] as? [Double], own)
    }

    /// A picture area picked on the scan is what the frame measures, whatever it is cropped
    /// to; without one the frame measures the middle of its crop.
    func testAPickedPictureAreaIsWhatTheFrameMeasures() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let handle = open(service, width: 300, height: 200)
        let border = self.border
        let sampled: [String: Any] = ["reading": 2, "border": border.indices.map { Double(border[$0]) }]
        func measure(_ negative: [String: Any], crop: [[Double]]? = nil) throws -> [String: Any] {
            var body = request(handle, maxEdge: 150, negative: sampled.merging(negative) { $1 })
            if let crop {
                var edit = try XCTUnwrap(body["edit"] as? [String: Any])
                edit["crop"] = crop
                body["edit"] = edit
            }
            return try XCTUnwrap(try service.prepare(JSONSerialization.data(withJSONObject: body))
                .negativeMeasure)
        }
        // The strip's picture, its density rising left to right: the left half of it is thin.
        let left: [[Double]] = [[0.12, 0.2], [0.5, 0.2], [0.5, 0.8], [0.12, 0.8]]
        let whole = try measure([:])
        let picked = try measure(["area": left])
        let tone = { (measure: [String: Any]) in try XCTUnwrap(measure["midtone"] as? [Double])[1] }
        XCTAssertLessThan(try tone(picked), try tone(whole) - 0.05)
        // The crop moves what prints, not what the area measures.
        let right: [[Double]] = [[0.5, 0.2], [0.88, 0.2], [0.88, 0.8], [0.5, 0.8]]
        let cropped = try measure(["area": left], crop: right)
        XCTAssertEqual(try tone(cropped), try tone(picked), accuracy: 1e-6)
        XCTAssertGreaterThan(try tone(try measure([:], crop: right)), try tone(whole))
        // Corners that make no area leave the frame measuring its crop.
        let folded: [[Double]] = [left[0], left[2], left[1], left[3]]
        XCTAssertEqual(try tone(try measure(["area": folded])), try tone(whole), accuracy: 1e-6)
    }

    /// The Print panel's Auto Exposure meters a scan's print inside its picked picture area,
    /// whatever the frame is cropped to; without one it meters the frame as cropped.
    func testAutoPrintExposureMetersInsideThePickedPictureArea() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let handle = open(service, width: 300, height: 200)
        let border = self.border
        // A manual reading, so the picture area moves the metering and not the reading itself.
        let sampled: [String: Any] = ["border": border.indices.map { Double(border[$0]) },
                                      "denseEnd": [0.03, 0.012, 0.004]]
        func auto(area: [[Double]]? = nil, crop: [[Double]]? = nil) throws -> Double {
            var negative = sampled
            if let area { negative["area"] = area }
            var body = request(handle, maxEdge: 150, negative: negative, medium: "screen",
                               controls: ["digitalReference": "graded-print"])
            if let crop {
                var edit = try XCTUnwrap(body["edit"] as? [String: Any])
                edit["crop"] = crop
                body["edit"] = edit
            }
            let profile = try XCTUnwrap(
                try call(service, "autoPrintExposure", body).json["profile"] as? [String: Any])
            XCTAssertEqual(Array(profile.keys), ["printExposure"])
            return try XCTUnwrap(profile["printExposure"] as? Double)
        }
        // The strip's picture, its density rising left to right, and its two halves.
        let picture: [[Double]] = [[0.12, 0.2], [0.88, 0.2], [0.88, 0.8], [0.12, 0.8]]
        let left: [[Double]] = [[0.12, 0.2], [0.5, 0.2], [0.5, 0.8], [0.12, 0.8]]
        let right: [[Double]] = [[0.5, 0.2], [0.88, 0.2], [0.88, 0.8], [0.5, 0.8]]

        // The area is what is metered, wherever the crop is.
        let inPicture = try auto(area: picture)
        XCTAssertEqual(try auto(area: picture, crop: right), inPicture, accuracy: 0.02)
        XCTAssertEqual(try auto(area: picture, crop: picture), inPicture, accuracy: 0.02)
        // A different area is a different print to time: the thin half of the negative prints
        // dark and is timed lighter than the dense half.
        let thin = try auto(area: left), dense = try auto(area: right)
        XCTAssertGreaterThan(thin, dense + 0.3)
        XCTAssertEqual(try auto(area: left, crop: right), thin, accuracy: 0.02)
        // Without an area the crop is what is metered, as it was.
        XCTAssertGreaterThan(try auto(crop: left), try auto(crop: right) + 0.3)
        // The rebate and the holder around the picture time the whole frame's print otherwise.
        XCTAssertNotEqual(try auto(), inPicture, accuracy: 0.05)
    }

    /// An edit made with the current reading is read through the scan's light and camera and
    /// balanced as it says, from what its frame measures; one made before keeps its reading.
    func testAnEditMadeWithTheCurrentReadingIsReadAsItSays() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let handle = open(service, width: 300, height: 200)
        let border = self.border
        let sampled: [String: Any] = ["border": border.indices.map { Double(border[$0]) }]
        func prepared(_ negative: [String: Any], stock: String? = "gold200") throws -> HostService.Prepared {
            try service.prepare(JSONSerialization.data(withJSONObject: request(
                handle, stock: stock, maxEdge: 150, negative: sampled.merging(negative) { $1 })))
        }
        let first = try prepared([:])
        let measure = try XCTUnwrap(first.negativeMeasure)
        let vector = { (measure: [String: Any], key: String) throws -> SIMD3<Float> in
            let values = try XCTUnwrap(measure[key] as? [Double]).map(Float.init)
            XCTAssertEqual(values.count, 3)
            return SIMD3(values[0], values[1], values[2])
        }
        // The frame's mid-tones are measured with its densest end, and lie under it.
        let midtone = try vector(measure, "midtone")
        XCTAssertLessThan(midtone.y, try vector(measure, "denseEnd").y)
        // The rises across the frame's tonal steps are measured with it, or said to be none.
        let slopes: SIMD2<Float>?
        if let pair = measure["slopes"] as? [Double] {
            XCTAssertEqual(pair.count, 2)
            XCTAssertTrue(pair.allSatisfy { $0 > 0 })
            slopes = SIMD2(Float(pair[0]), Float(pair[1]))
        } else {
            XCTAssertTrue(measure["slopes"] is NSNull)
            slopes = nil
        }

        // Its average is measured with them. The first reading has no roll's clear film to
        // take, and says none of its own for one.
        let average = try vector(measure, "average")
        XCTAssertLessThan(average.y, try vector(measure, "denseEnd").y)
        XCTAssertTrue(measure["clear"] is NSNull)

        let stock = try NegativeScanPrint.film("gold200")
        let roll: [String: Any] = ["colour": [0.9, 1.1], "frames": 12, "level": 1.1, "slopes": [0.9, 1.1]]
        let neutral = [0.2, 0.05, 0.012]
        let edits: [[String: Any]] = [
            [:], ["crosstalk": 0.5, "roll": ["colour": [0.9, 1.1], "frames": 12]],
            ["reading": 2], ["reading": 2, "scanLight": "screen", "camera": "scanner"],
            ["reading": 2, "balance": "none"], ["reading": 2, "balance": "roll", "roll": roll],
            ["reading": 2, "roll": roll], ["reading": 2, "neutral": neutral, "crosstalk": 0.4],
        ]
        var calibrations: [ApproximateNegativeScan] = []
        for edit in edits {
            let negative = try JSONDecoder().decode(
                WebNativeEdit.Negative.self, from: JSONSerialization.data(withJSONObject: edit))
            let read = try prepared(edit)
            // The first reading keeps its own densest end; each reading says the one it took.
            let denseEnd = try vector(try XCTUnwrap(read.negativeMeasure), "denseEnd")
            let measuredGrid = read.edit.negativeReading?.calibration.spectralUnmix?.grid
            let expected = try NegativeScanPrint.Reading(
                stock: stock, border: border,
                balance: negative.balance(stock: stock, border: border, denseEnd: denseEnd,
                                          average: average, midtone: midtone, grid: measuredGrid))
            let calibration = try XCTUnwrap(read.edit.negativeReading?.calibration, "\(edit)")
            XCTAssertEqual(calibration, expected.calibration, "\(edit)")
            XCTAssertEqual(read.edit.negativeReading?.highlightStops, expected.highlightStops, "\(edit)")
            // The frame's mid-tones and tonal steps measure the same whichever way it is read.
            XCTAssertEqual(read.negativeMeasure?["midtone"] as? [Double],
                           measure["midtone"] as? [Double], "\(edit)")
            XCTAssertEqual(read.negativeMeasure?["slopes"] as? [Double],
                           measure["slopes"] as? [Double], "\(edit)")
            XCTAssertFalse(calibrations.contains(calibration), "\(edit)")
            calibrations.append(calibration)
        }

        // Without a film, each way of reading the frame makes its own positive.
        func red(_ print: (rgba: [Float], width: Int, height: Int)) -> Float {
            print.rgba[(50 * print.width + 60) * 4]
        }
        var reds: [Float] = []
        for edit in [[:], ["reading": 2], ["reading": 2, "balance": "none"],
                     ["reading": 2, "balance": "roll", "roll": roll],
                     ["reading": 2, "neutral": neutral]] as [[String: Any]] {
            let print = try develop(service, request(handle, stock: nil, maxEdge: 150,
                                                     negative: sampled.merging(edit) { $1 }))
            XCTAssertTrue(print.rgba.allSatisfy(\.isFinite), "\(edit)")
            XCTAssertGreaterThan(red(print), 0, "\(edit)")
            for other in reds { XCTAssertNotEqual(red(print), other, accuracy: 1e-4, "\(edit)") }
            reds.append(red(print))
        }
    }

    /// The print stage on the CPU and on the GPU make the same print of a scan.
    func testCPUAndGPUPrintsAgree() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        guard service.engine.developer.kind != "cpu", FotufilmEngine.isHalideBackendAvailable else {
            throw XCTSkip("needs both developers")
        }
        let width = 120, height = 80
        let scan = strip(width: width, height: height)
        let stock = try NegativeScanPrint.film("gold200")
        let dense = ApproximateNegativeScan.denseEnd(
            border: border, preview: HostNegativeScan.planes(scan, width: width, height: height))
        var readings: [(String, NegativeScanPrint.Reading)] = try [Float(0), 1].map { crosstalk in
            ("crosstalk \(crosstalk)", try NegativeScanPrint.Reading(
                stock: stock, border: border,
                balance: ApproximateNegativeScan.balance(
                    stock: stock, denseEnd: dense,
                    correction: .init(strength: crosstalk, light: .white))))
        }
        // The current reading: fitted on the scan's light and camera, its roll's contrast
        // measured so its neutral is balanced by an exposure, the scan's stray light taken off.
        let balanced = ApproximateNegativeScan.balance(
            stock: stock, setup: NegativeScanSetup(light: .white), separation: 1, mode: .frame,
            tones: .init(denseEnd: dense),
            roll: .init(colour: [1, 1], frames: 8, level: 1, slopes: [0.55, 1.1]))
        XCTAssertNotEqual(balanced.exposure, .zero)
        readings.append(("balance and flare", try NegativeScanPrint.Reading(
            stock: stock, border: border, balance: balanced, flare: border * 0.002)))
        for (name, reading) in readings {
        var edit = FotufilmEngine.Options()
        edit.paper = .crystalArchive
        let options = reading.printing(edit, stock: stock)
        func print(_ developer: HostDeveloper) throws -> [Float] {
            var out = [Float](repeating: 0, count: width * height * 4)
            try developer.printScan(
                width: width, height: height, stock: stock, options: options,
                calibration: reading.calibration, shouldContinue: { true },
                readScan: { rows, into in
                    for (local, y) in rows.enumerated() {
                        for i in 0..<(width * 4) { into[local * width * 4 + i] = scan[y * width * 4 + i] }
                    }
                },
                writeRows: { rows, from in
                    for (local, y) in rows.enumerated() {
                        for i in 0..<(width * 4) { out[y * width * 4 + i] = from[local * width * 4 + i] }
                    }
                })
            return out
        }
        let gpu = try print(service.engine.developer), cpu = try print(HalideCPUDeveloper())
        var worst: Float = 0
        for i in gpu.indices where i % 4 != 3 {
            worst = max(worst, abs(gpu[i] - cpu[i]))
        }
        XCTAssertLessThan(worst, 0.01, name)
        }
    }

    /// The Film panel's crosstalk correction separates the colours of a frame read as a film or
    /// without one, and is kept with the reading.
    func testCrosstalkCorrectionSeparatesTheColours() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let handle = open(service, width: 300, height: 200)
        let reading: [String: Any] = ["border": border.indices.map { Double(border[$0]) }]
        // A faintly coloured mid-tone of the frame: how far apart its channels print, relative to
        // the brightest.
        func spread(_ print: (rgba: [Float], width: Int, height: Int)) -> Float {
            let i = (50 * print.width + 60) * 4
            let rgb = print.rgba[i..<(i + 3)]
            return (rgb.max()! - rgb.min()!) / rgb.max()!
        }
        for stock in ["gold200", nil] as [String?] {
            let muted = try develop(service, request(handle, stock: stock, maxEdge: 150, negative: reading))
            let separated = try develop(service, request(
                handle, stock: stock, maxEdge: 150,
                negative: reading.merging(["crosstalk": 1]) { $1 }))
            XCTAssertGreaterThan(spread(separated), spread(muted) * 1.1, stock ?? "Normal")
        }
        XCTAssertThrowsError(try develop(service, request(
            handle, maxEdge: 150, negative: reading.merging(["crosstalk": 2]) { $1 })))
    }

    /// Prints the strip through `developer` with `edit`'s light controls on the print.
    private func printStrip(_ developer: HostDeveloper, width: Int = 120, height: Int = 80,
                            edit: FotufilmEngine.Options,
                            finish: PrintFinish? = nil) throws -> [Float] {
        let scan = strip(width: width, height: height)
        let stock = try NegativeScanPrint.film("gold200")
        let reading = try NegativeScanPrint.Reading(
            stock: stock, border: border,
            balance: ApproximateNegativeScan.balance(
                stock: stock, border: border,
                preview: HostNegativeScan.planes(scan, width: width, height: height)))
        var options = reading.printing(edit, stock: stock)
        if let finish { options.printFinish = finish }
        var out = [Float](repeating: 0, count: width * height * 4)
        try developer.printScan(
            width: width, height: height, stock: stock, options: options,
            calibration: reading.calibration, shouldContinue: { true },
            readScan: { rows, into in
                for (local, y) in rows.enumerated() {
                    for i in 0..<(width * 4) { into[local * width * 4 + i] = scan[y * width * 4 + i] }
                }
            },
            writeRows: { rows, from in
                for (local, y) in rows.enumerated() {
                    for i in 0..<(width * 4) { out[y * width * 4 + i] = from[local * width * 4 + i] }
                }
            })
        return out
    }

    /// The print's finish is `PrintFinish.apply` on the print it finishes, on every developer.
    func testLightControlsFinishThePrintAsPrintFinishDoes() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        var developers: [HostDeveloper] = [HalideCPUDeveloper()]
        if service.engine.developer.kind != "cpu" { developers.append(service.engine.developer) }
        var edit = FotufilmEngine.Options()
        edit.paper = .crystalArchive
        let finish = PrintFinish(gains: SIMD3(1.2, 1, 0.8), highlights: -0.7, shadows: 0.6,
                                 saturation: 1.3, vibrance: 0.4)
        for developer in developers {
            let plain = try printStrip(developer, edit: edit)
            let finished = try printStrip(developer, edit: edit, finish: finish)
            var worst: Float = 0
            // Where a GPU's delivery clipped the print out of gamut, it finished the unclipped value.
            for i in stride(from: 0, to: plain.count, by: 4)
            where (0..<3).allSatisfy({ plain[i + $0] > 0 }) {
                let expected = finish.apply(SIMD3(plain[i], plain[i + 1], plain[i + 2]))
                for c in 0..<3 {
                    worst = max(worst, abs(finished[i + c] - expected[c]) / max(expected[c], 0.01))
                }
            }
            XCTAssertLessThan(worst, 0.01, developer.name)
        }
    }

    /// Exposure moves an enlarged print about a stop at mid-grey, through the enlarger; warmth
    /// warms it, on paper through filtration and on a screen after the print alike.
    func testExposureAndWarmthReachThePrint() throws {
        let developer = HalideCPUDeveloper()
        func luminance(_ rgba: [Float], _ i: Int) -> Float {
            (SIMD3(rgba[i], rgba[i + 1], rgba[i + 2]) * PrintFinish.luminance).sum()
        }
        var paper = FotufilmEngine.Options()
        paper.paper = .crystalArchive
        let plain = try printStrip(developer, edit: paper)
        // The strip's picture row at mid-grey.
        let width = 120, row = 40
        let pixels = (12..<108).map { (row * width + $0) * 4 }
        let mid = try XCTUnwrap(pixels.min { abs(luminance(plain, $0) - 0.18) < abs(luminance(plain, $1) - 0.18) })
        var brighter = paper
        brighter.exposureEV = 1
        let stops = log2(luminance(try printStrip(developer, edit: brighter), mid) / luminance(plain, mid))
        XCTAssertEqual(stops, 1, accuracy: 0.35)
        for medium in [PrintPaper.crystalArchive, .screen] {
            var edit = FotufilmEngine.Options()
            edit.paper = medium
            let neutral = try printStrip(developer, edit: edit)
            edit.whiteBalance.kelvin = 4500
            let warm = try printStrip(developer, edit: edit)
            XCTAssertGreaterThan(warm[mid] / warm[mid + 2], neutral[mid] / neutral[mid + 2] * 1.1,
                                 medium.rawValue)
        }
    }

    /// Light frames are kept, listed and forgotten; an edit that names one evens out the scan.
    func testLightFramesAreKeptAndEvenTheScan() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-lights-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, engine) = try service(lights: directory)
        defer { fotufilm_engine_destroy(engine) }
        let width = 96, height = 64
        func lamp(_ x: Int, _ y: Int) -> Float {
            let dx = Float(x) / Float(width) - 0.5, dy = Float(y) / Float(height) - 0.5
            return 1 - 1.2 * (dx * dx + dy * dy)
        }
        let light = try NegativeLightFrame(linearSRGB: (0..<(width * height * 4)).map { i in
            i % 4 == 3 ? 1 : lamp((i / 4) % width, (i / 4) / width)
        }, width: width, height: height)
        let kept = try service.negativeScans.lights.add(light)
        let listed = try JSONSerialization.jsonObject(with: service.call(
            "negativeLightFrames", params: Data("{}".utf8), payload: nil).json) as? [[String: String]]
        XCTAssertEqual(listed?.map { $0["id"] }, [kept.id])

        // Film of one density on the uneven lamp reads even once the lamp is divided out.
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height { for x in 0..<width { for c in 0..<3 {
            rgba[(y * width + x) * 4 + c] = 0.3 * lamp(x, y)
        } } }
        let lights = service.negativeScans.lights
        let scan = HostNegativeScan(scan: HostImage(rgba: rgba, width: width, height: height,
                                                    contentHeadroom: 1)) {
            lights.frame($0)?.measured
        }
        XCTAssertTrue(try scan.image(light: nil) === scan.scan)
        let even = try scan.image(light: kept.id).scene(width: width, height: height)
        XCTAssertTrue(try scan.image(light: kept.id) === scan.image(light: kept.id))
        let centre = even[(32 * width + 48) * 4], corner = even[(4 * width + 4) * 4]
        XCTAssertEqual(corner / centre, 1, accuracy: 0.05)
        XCTAssertLessThan(rgba[(4 * width + 4) * 4] / rgba[(32 * width + 48) * 4], 0.8)

        _ = try service.call("negativeRemoveLightFrame",
                             params: JSONSerialization.data(withJSONObject: ["id": kept.id]),
                             payload: nil)
        XCTAssertTrue(service.negativeScans.lights.all().isEmpty)
        XCTAssertTrue(try scan.image(light: kept.id) === scan.scan)
    }

    #if canImport(ImageIO)
    /// A scan opened from a file as a negative: a document like any photograph's, described with
    /// the films its base looks like and the kept light frames, its linear profile honoured.
    func testOpeningANegativeFileOpensADocument() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let width = 120, height = 80
        let rgba = strip(width: width, height: height)
        var samples = [UInt16](repeating: 65535, count: width * height * 4)
        for i in 0..<(width * height) {
            let srgb = AutomaticNegativeScan.rec2020ToSRGB(SIMD3(rgba[i * 4], rgba[i * 4 + 1],
                                                                 rgba[i * 4 + 2]))
            for c in 0..<3 { samples[i * 4 + c] = UInt16(min(max(srgb[c], 0), 1) * 65535) }
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("negative-\(UUID().uuidString).tiff")
        defer { try? FileManager.default.removeItem(at: url) }
        let data = samples.withUnsafeBytes { Data($0) }
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
            bytesPerRow: width * 8, space: CGColorSpace(name: CGColorSpace.linearSRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue),
            provider: CGDataProvider(data: data as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let opened = try call(service, "importPath", ["path": url.path, "negative": true])
        let handle = try XCTUnwrap(opened.json["handle"] as? Int)
        XCTAssertEqual(opened.json["naturalWidth"] as? Int, width)
        XCTAssertFalse(opened.payload.isEmpty)
        let negative = try XCTUnwrap(opened.json["negative"] as? [String: Any])
        XCTAssertNotNil(negative["suggestions"] as? [Any])
        XCTAssertNotNil(negative["lightFrames"] as? [Any])
        // A new document's edit is made with the current reading, and a file that names no
        // camera is read as the generic one.
        XCTAssertEqual(negative["reading"] as? Int, WebNativeEdit.Negative.currentReading)
        XCTAssertEqual((negative["camera"] as? [String: Any])?["id"] as? String, "generic")
        XCTAssertNil((negative["camera"] as? [String: Any])?["name"])
        let scan = try XCTUnwrap(service.negativeScans.scan(handle))
        XCTAssertEqual(scan.source, NegativeScanCapture())

        // The clear film reads back as it was written, through the file's linear profile.
        let sampled = try JSONSerialization.jsonObject(with: service.call(
            "negativeSampleFilmBase",
            params: JSONSerialization.data(withJSONObject: [
                "render": request(handle), "point": [0.5, 0.05]]),
            payload: nil).json) as? [Double]
        for c in 0..<3 {
            XCTAssertEqual(Float(try XCTUnwrap(sampled)[c]), border[c] * pow(10, -0.02),
                           accuracy: 0.01)
        }
        // The same file opened as a photograph is no negative.
        let photo = try call(service, "importPath", ["path": url.path])
        XCTAssertNil(photo.json["negative"])
        XCTAssertNil(service.negativeScans.scan(photo.json["handle"]))

        // A frame waiting in the strip is kept small and answered without a picture: a negative
        // described like the whole one, which develops as any document does.
        let small = try call(service, "importPath",
                             ["path": url.path, "negative": true, "proxyEdge": 64])
        let proxy = try XCTUnwrap(small.json["handle"] as? Int)
        XCTAssertEqual(small.json["naturalWidth"] as? Int, 64)
        XCTAssertTrue(small.payload.isEmpty)
        XCTAssertNotNil((small.json["negative"] as? [String: Any])?["suggestions"] as? [Any])
        XCTAssertNotNil(service.negativeScans.scan(proxy))
        let developed = try develop(service, request(proxy, maxEdge: 32))
        XCTAssertEqual(developed.width, 32)
        // A scan no longer than the edge asked for is kept as it is.
        let whole = try call(service, "importPath",
                             ["path": url.path, "negative": true, "proxyEdge": 640])
        XCTAssertEqual(whole.json["naturalWidth"] as? Int, width)
    }

    #endif

    /// Writes `samples`, interleaved 16-bit RGB, as an uncompressed TIFF with no profile.
    private func writeUntaggedTIFF(_ samples: [UInt16], width: Int, height: Int, to url: URL) throws {
        var bytes: [UInt8] = Array("II".utf8) + [42, 0, 8, 0, 0, 0]
        func short(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8)] }
        func long(_ v: Int) -> [UInt8] { short(v & 0xffff) + short(v >> 16) }
        let entries: [(tag: Int, type: Int, count: Int, value: Int)] = [
            (256, 3, 1, width), (257, 3, 1, height), (258, 3, 3, 0), (259, 3, 1, 1), (262, 3, 1, 2),
            (273, 4, 1, 0), (277, 3, 1, 3), (278, 3, 1, height), (279, 4, 1, width * height * 6),
            (284, 3, 1, 1),
        ]
        let ifdEnd = 8 + 2 + entries.count * 12 + 4, depths = ifdEnd, pixels = depths + 6
        bytes += short(entries.count)
        for entry in entries {
            let value = entry.tag == 258 ? depths : entry.tag == 273 ? pixels : entry.value
            bytes += short(entry.tag) + short(entry.type) + long(entry.count)
                + (entry.type == 3 && entry.count == 1 ? short(value) + [0, 0] : long(value))
        }
        bytes += long(0) + short(16) + short(16) + short(16)
        for v in samples { bytes += short(Int(v)) }
        try Data(bytes).write(to: url)
    }

    /// Spearman's rank correlation: 1 where one rises wherever the other does.
    private func rankCorrelation(_ a: [Double], _ b: [Double]) -> Double {
        func ranks(_ values: [Double]) -> [Double] {
            var ranks = [Double](repeating: 0, count: values.count)
            for (rank, index) in values.indices.sorted(by: { values[$0] < values[$1] }).enumerated() {
                ranks[index] = Double(rank)
            }
            return ranks
        }
        let mean = Double(a.count - 1) / 2
        let pairs = zip(ranks(a), ranks(b)).map { ($0 - mean, $1 - mean) }
        return pairs.reduce(0) { $0 + $1.0 * $1.1 } / pairs.reduce(0) { $0 + $1.0 * $1.0 }
    }

    /// Import Trichromatic Scan: three exposures, chosen by the host's panel, merge into a scan
    /// beside the red one that opens as a negative; exposures that make no frame are refused.
    func testTrichromaticExposuresMergeIntoANegative() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trichromatic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let width = 400, height = 300
        // Detail at every scale that never repeats: smoothly interpolated lattice noise.
        func film(_ x: Double, _ y: Double) -> Double {
            func lattice(_ i: Int, _ j: Int, _ octave: Int) -> Double {
                var h = UInt64(bitPattern: Int64(i &* 73_856_093 ^ j &* 19_349_663 ^ octave &* 83_492_791))
                h = (h ^ (h >> 33)) &* 0xff51afd7ed558ccd
                h = (h ^ (h >> 33)) &* 0xc4ceb9fe1a85ec53
                return Double(h >> 11) / Double(1 << 53) - 0.5
            }
            var value = 0.0, cell = 32.0, amplitude = 1.0
            for octave in 0..<5 {
                let fx = x / cell, fy = y / cell
                let i = Int(fx.rounded(.down)), j = Int(fy.rounded(.down))
                let tx = fx - Double(i), ty = fy - Double(j)
                let sx = tx * tx * (3 - 2 * tx), sy = ty * ty * (3 - 2 * ty)
                let top = lattice(i, j, octave) * (1 - sx) + lattice(i + 1, j, octave) * sx
                let bottom = lattice(i, j + 1, octave) * (1 - sx) + lattice(i + 1, j + 1, octave) * sx
                value += amplitude * (top * (1 - sy) + bottom * sy)
                cell /= 2
                amplitude *= 0.7
            }
            return pow(10, -0.5 - 0.8 * value)
        }
        // Red, green and blue light, each exposure a few pixels from the last, named in order.
        let lights: [SIMD3<Double>] = [SIMD3(0.8, 0.03, 0), SIMD3(0.02, 0.7, 0.06), SIMD3(0.05, 0.03, 0.6)]
        let shifts: [(Double, Double)] = [(0, 0), (6.5, -3.25), (-4.75, 5.5)]
        var paths: [String] = []
        for (index, (light, shift)) in zip(lights, shifts).enumerated() {
            var samples = [UInt16](repeating: 0, count: width * height * 3)
            for y in 0..<height {
                for x in 0..<width {
                    let t = film(Double(x) + shift.0, Double(y) + shift.1)
                    for c in 0..<3 {
                        samples[(y * width + x) * 3 + c] = UInt16(min(light[c] * t, 1) * 65535)
                    }
                }
            }
            let url = directory.appendingPathComponent("frame-\(index + 1).tif")
            try writeUntaggedTIFF(samples, width: width, height: height, to: url)
            paths.append(url.path)
        }

        let merged = try call(service, "mergeTrichromatic", ["paths": Array(paths.reversed())]).json
        let scans = try XCTUnwrap(merged["scans"] as? [[String: Any]])
        XCTAssertEqual(scans.count, 1)
        XCTAssertEqual(scans.first?["name"] as? String, "frame-1-rgb.tif")
        XCTAssertEqual(scans.first?["sources"] as? [String], ["frame-1.tif", "frame-2.tif", "frame-3.tif"])
        XCTAssertEqual((merged["failures"] as? [Any])?.count, 0)
        let path = try XCTUnwrap(scans.first?["path"] as? String)
        let opened = try call(service, "importPath", ["path": path, "negative": true])
        XCTAssertEqual(opened.json["naturalWidth"] as? Int, width)
        XCTAssertNotNil(opened.json["negative"])

        // The merged scan prints as any negative does, in every channel: denser film brighter.
        let handle = try XCTUnwrap(opened.json["handle"] as? Int)
        let print = try develop(service, request(handle))
        XCTAssertEqual([print.width, print.height], [width, height])
        var densities: [Double] = [], prints: [SIMD3<Double>] = []
        for y in stride(from: 40, to: height - 40, by: 7) {
            for x in stride(from: 40, to: width - 40, by: 7) {
                densities.append(-log10(film(Double(x), Double(y))))
                let i = (y * width + x) * 4
                prints.append(SIMD3(Double(print.rgba[i]), Double(print.rgba[i + 1]),
                                    Double(print.rgba[i + 2])))
            }
        }
        for c in 0..<3 {
            XCTAssertGreaterThan(rankCorrelation(densities, prints.map { $0[c] }), 0.95, "channel \(c)")
        }

        XCTAssertThrowsError(try call(service, "mergeTrichromatic", ["paths": Array(paths.prefix(2))])) {
            XCTAssertTrue(String(describing: $0).contains("do not group into frames"))
        }
    }

    #if canImport(ImageIO)
    /// A document names the camera its scan is read as taken with: a measured one where the
    /// decoder says the matrix it used, the generic one otherwise.
    func testADocumentSaysWhatItsScanIsReadAsTakenWith() {
        let matrix: [Float] = [1.18, -0.09, -0.09, -0.04, 1.52, -0.48, 0.01, -0.25, 1.24]
        let measured = HostService.readCamera(NegativeScanCapture(
            camera: CameraIdentity(make: "SONY", model: "ILCE-7CM2"), kelvin: 5100, matrix: matrix))
        XCTAssertEqual(measured["id"] as? String, "sony-ilce-7cm2")
        XCTAssertEqual(measured["name"] as? String, "SONY ILCE-7CM2")
        // A measured camera whose decoder's matrix is not known, one nobody measured, and a
        // decoder that says nothing are all read as the generic camera.
        for source in [NegativeScanCapture(camera: CameraIdentity(make: "SONY", model: "ILCE-7CM2")),
                       NegativeScanCapture(camera: CameraIdentity(make: "Unmeasured", model: "Camera"),
                                          matrix: matrix), nil] {
            let read = HostService.readCamera(source)
            XCTAssertEqual(read["id"] as? String, "generic")
            XCTAssertNil(read["name"])
        }
    }

    /// A scan with no colour profile is the scanner's raw output: its samples are linear light,
    /// though ImageIO would read them as sRGB.
    func testAnUntaggedScanIsReadAsLinearSamples() throws {
        let width = 4, height = 2, sample: [Float] = [0.16, 0.2, 0.08]
        // A minimal uncompressed 16-bit RGB TIFF, with no profile.
        var bytes: [UInt8] = Array("II".utf8) + [42, 0, 8, 0, 0, 0]
        func short(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8)] }
        func long(_ v: Int) -> [UInt8] { short(v & 0xffff) + short(v >> 16) }
        let entries: [(tag: Int, type: Int, count: Int, value: Int)] = [
            (256, 3, 1, width), (257, 3, 1, height), (258, 3, 3, 0), (259, 3, 1, 1), (262, 3, 1, 2),
            (273, 4, 1, 0), (277, 3, 1, 3), (278, 3, 1, height), (279, 4, 1, width * height * 6),
            (284, 3, 1, 1),
        ]
        let ifdEnd = 8 + 2 + entries.count * 12 + 4, depths = ifdEnd, pixels = depths + 6
        bytes += short(entries.count)
        for entry in entries {
            let value = entry.tag == 258 ? depths : entry.tag == 273 ? pixels : entry.value
            bytes += short(entry.tag) + short(entry.type) + long(entry.count)
                + (entry.type == 3 && entry.count == 1 ? short(value) + [0, 0] : long(value))
        }
        bytes += long(0) + short(16) + short(16) + short(16)
        for _ in 0..<(width * height) { for v in sample { bytes += short(Int(v * 65535)) } }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("untagged-\(UUID().uuidString).tiff")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(bytes).write(to: url)
        XCTAssertFalse(NegativeScanImport.statesEncoding(Data(bytes)))

        let scan = try CoreImageScanDecoder().decodeScan(url)
        // A file that names no camera says nothing of one.
        XCTAssertEqual(scan.scanSource, NegativeScanCapture())
        let rgba = scan.scene(width: width, height: height)
        let expected = ColorScience.linearSRGBToRec2020(SIMD3(sample[0], sample[1], sample[2]))
        for c in 0..<3 { XCTAssertEqual(rgba[c], expected[c], accuracy: 0.002) }
    }

    /// An untagged 8-bit integer scan cannot physically encode linear film densities and always
    /// decodes as sRGB (γ2.2), while still permitting an explicit manual override to Linear.
    func testUntagged8BitScanDecodesAsSRGBAndAllowsLinearOverride() throws {
        let width = 8, height = 8, sample: [Float] = [0.64, 0.40, 0.30]
        var bytes: [UInt8] = Array("II".utf8) + [42, 0, 8, 0, 0, 0]
        func short(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8)] }
        func long(_ v: Int) -> [UInt8] { short(v & 0xffff) + short(v >> 16) }
        let entries: [(tag: Int, type: Int, count: Int, value: Int)] = [
            (256, 3, 1, width), (257, 3, 1, height), (258, 3, 3, 0), (259, 3, 1, 1), (262, 3, 1, 2),
            (273, 4, 1, 0), (277, 3, 1, 3), (278, 3, 1, height), (279, 4, 1, width * height * 3),
            (284, 3, 1, 1),
        ]
        let ifdEnd = 8 + 2 + entries.count * 12 + 4, depths = ifdEnd, pixels = depths + 6
        bytes += short(entries.count)
        for entry in entries {
            let value = entry.tag == 258 ? depths : entry.tag == 273 ? pixels : entry.value
            bytes += short(entry.tag) + short(entry.type) + long(entry.count)
                + (entry.type == 3 && entry.count == 1 ? short(value) + [0, 0] : long(value))
        }
        bytes += long(0) + short(8) + short(8) + short(8)
        for _ in 0..<(width * height) {
            for v in sample { bytes.append(UInt8((v * 255).rounded())) }
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("untagged8-\(UUID().uuidString).tiff")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(bytes).write(to: url)
        XCTAssertFalse(NegativeScanImport.statesEncoding(Data(bytes)))
        XCTAssertEqual(NegativeScanImport.bitsPerSample(Data(bytes)), 8)

        let image = try CoreImageScanDecoder().decodeScan(url)
        XCTAssertEqual(image.untaggedScanBitDepth, 8)
        XCTAssertFalse(image.scanDecodedAsLinear)
        let hostScan = HostNegativeScan(scan: image, source: image.scanSource) { _ in nil }
        XCTAssertTrue(hostScan.isUntagged)
        XCTAssertEqual(hostScan.autoDetectedEncoding, .srgb)

        let autoRGBA = hostScan.baseImage(encoding: .auto).scene(width: width, height: height)
        let expectedSRGB = ColorScience.linearSRGBToRec2020(SIMD3(
            ColorScience.srgbToLinear(Float(Int((sample[0] * 255).rounded())) / 255),
            ColorScience.srgbToLinear(Float(Int((sample[1] * 255).rounded())) / 255),
            ColorScience.srgbToLinear(Float(Int((sample[2] * 255).rounded())) / 255)))
        for c in 0..<3 { XCTAssertEqual(autoRGBA[c], expectedSRGB[c], accuracy: 0.005) }

        let forcedLinRGBA = hostScan.baseImage(encoding: .linear).scene(width: width, height: height)
        let expectedLin = ColorScience.linearSRGBToRec2020(SIMD3(
            Float(Int((sample[0] * 255).rounded())) / 255,
            Float(Int((sample[1] * 255).rounded())) / 255,
            Float(Int((sample[2] * 255).rounded())) / 255))
        for c in 0..<3 { XCTAssertEqual(forcedLinRGBA[c], expectedLin[c], accuracy: 0.006) }
    }

    /// Untagged 16-bit C-41 scans auto-detect gamma-2.2 encoding (flatbed scans like Epson Scan)
    /// while preserving true linear decoding for 48-bit linear scanner raws (VueScan / SilverFast).
    func testUntagged16BitEncodingAutoDetectionAndOverride() throws {
        let w = 64, h = 64
        // Physical linear C-41 clear base (Portra-like orange mask) + 1.0 D interior step wedge.
        let linBase = SIMD3<Float>(0.35, 0.125, 0.070)
        func makeUntagged16TIFF(gamma22: Bool) throws -> URL {
            var samples = [UInt16]()
            samples.reserveCapacity(w * h * 3)
            for y in 0..<h {
                for x in 0..<w {
                    let isRebate = x < 6 || x >= w - 6 || y < 6 || y >= h - 6
                    let t = isRebate ? Float(0) : Float(x - 6) / Float(max(1, w - 13))
                    let dens = t * 1.05 // 0...1.05 D linear density wedge
                    let lin = linBase * pow(10, -dens)
                    let code = gamma22
                        ? SIMD3(ColorScience.linearToSrgb(lin.x),
                                ColorScience.linearToSrgb(lin.y),
                                ColorScience.linearToSrgb(lin.z))
                        : lin
                    for c in 0..<3 {
                        samples.append(UInt16(min(max(code[c], 0), 1) * 65535))
                    }
                }
            }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("enc16-\(gamma22 ? "g22" : "lin")-\(UUID().uuidString).tiff")
            try writeUntaggedTIFF(samples, width: w, height: h, to: url)
            return url
        }

        let g22URL = try makeUntagged16TIFF(gamma22: true)
        let linURL = try makeUntagged16TIFF(gamma22: false)
        defer {
            try? FileManager.default.removeItem(at: g22URL)
            try? FileManager.default.removeItem(at: linURL)
        }

        let g22Img = try CoreImageScanDecoder().decodeScan(g22URL)
        let g22Scan = HostNegativeScan(scan: g22Img, source: g22Img.scanSource) { _ in nil }
        XCTAssertEqual(g22Scan.autoDetectedEncoding, .srgb)
        // Auto-linearized corner pixel should match the original physical linear base!
        let g22Auto = g22Scan.baseImage(encoding: .auto).scene(width: w, height: h)
        let expectedBase2020 = ColorScience.linearSRGBToRec2020(linBase)
        for c in 0..<3 { XCTAssertEqual(g22Auto[c], expectedBase2020[c], accuracy: 0.003) }
        // Manual override to .linear returns raw un-linearized sRGB code values.
        let g22Lin = g22Scan.baseImage(encoding: .linear).scene(width: w, height: h)
        XCTAssertGreaterThan(g22Lin[0], g22Auto[0] + 0.15)

        let linImg = try CoreImageScanDecoder().decodeScan(linURL)
        let linScan = HostNegativeScan(scan: linImg, source: linImg.scanSource) { _ in nil }
        XCTAssertEqual(linScan.autoDetectedEncoding, .linear)
        let linAuto = linScan.baseImage(encoding: .auto).scene(width: w, height: h)
        for c in 0..<3 { XCTAssertEqual(linAuto[c], expectedBase2020[c], accuracy: 0.003) }

        // Bright clear-base γ2.2 TIFF (`R = 0.999`, `G = 0.70`, `B = 0.56`) still auto-detects as .srgb.
        var brightSamples = [UInt16]()
        brightSamples.reserveCapacity(w * h * 3)
        let brightBase = SIMD3<Float>(0.9994, 0.701, 0.566)
        for y in 0..<h {
            for x in 0..<w {
                let isRebate = x < 6 || x >= w - 6 || y < 6 || y >= h - 6
                let t = isRebate ? Float(0) : Float(x - 6) / Float(max(1, w - 13))
                let atten = pow(10, -t * 0.42)
                for c in 0..<3 {
                    brightSamples.append(UInt16(min(max(brightBase[c] * atten, 0), 1) * 65535))
                }
            }
        }
        let brightURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("enc16-bright-\(UUID().uuidString).tiff")
        defer { try? FileManager.default.removeItem(at: brightURL) }
        try writeUntaggedTIFF(brightSamples, width: w, height: h, to: brightURL)
        let brightImg = try CoreImageScanDecoder().decodeScan(brightURL)
        let brightScan = HostNegativeScan(scan: brightImg, source: brightImg.scanSource) { _ in nil }
        XCTAssertEqual(brightScan.autoDetectedEncoding, .srgb)
    }

    /// `negativeSampleDensity` returns the pixel's true pre-window luminance net optical density
    /// (invariant to any active `dMin`/`dMax` window), and raising `dMax` darkens the rendered
    /// output monotonically without auto-exposure lifting it back up.
    func testNegativeSampleDensityAndManualDensityWindow() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let handle = open(service, width: 300, height: 200)
        let border = self.border
        let baseNeg: [String: Any] = [
            "reading": 2,
            "border": border.indices.map { Double(border[$0]) },
        ]
        func sampleDensity(at point: [Double], negative: [String: Any]) throws -> Double {
            var render = request(handle, maxEdge: 150, negative: negative)
            render["original"] = true
            let answer = try call(service, "negativeSampleDensity", [
                "render": render,
                "point": point,
            ])
            return try XCTUnwrap(answer.json["density"] as? Double)
        }
        // The synthetic strip rises in density left-to-right across x in [0.15, 0.85].
        let dShadow = try sampleDensity(at: [0.20, 0.50], negative: baseNeg)
        let dHighlight = try sampleDensity(at: [0.80, 0.50], negative: baseNeg)
        XCTAssertGreaterThan(dHighlight, dShadow + 0.15)

        // Setting a manual density window (including dGamma) must NOT double-remap subsequent picks.
        var windowed = baseNeg
        windowed["dMin"] = dShadow
        windowed["dMax"] = dHighlight
        windowed["dGamma"] = 1.6
        let dHighlightAfter = try sampleDensity(at: [0.80, 0.50], negative: windowed)
        XCTAssertEqual(dHighlightAfter, dHighlight, accuracy: 0.01)

        // Diagnostics emit activeDMin/activeDMax/activeDGamma and a 48-bin histogram.
        let prepared = try service.prepare(JSONSerialization.data(withJSONObject:
            request(handle, maxEdge: 150, negative: windowed)))
        let diag = try XCTUnwrap(prepared.negativeMeasure?["diagnostics"] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(diag["activeDMin"] as? Double), dShadow, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(diag["activeDMax"] as? Double), dHighlight, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(diag["activeDGamma"] as? Double), 1.6, accuracy: 1e-4)
        XCTAssertEqual((diag["densityHistogram"] as? [Double])?.count,
                       ApproximateNegativeScan.DensityWindow.histogramBins)

        // Rendering with a higher dMax must monotonically darken midtones (PrintTone::Fixed
        // does not auto-lift the window back out), and raising dGamma must brighten midtones.
        func meanLuma(dMin: Double, dMax: Double, dGamma: Double? = nil) throws -> Double {
            var neg = baseNeg
            neg["dMin"] = dMin
            neg["dMax"] = dMax
            if let dGamma { neg["dGamma"] = dGamma }
            let body = request(handle, maxEdge: 120, negative: neg, medium: "screen")
            let (rgba, w, h) = try develop(service, body)
            var sum = 0.0, count = 0
            for y in (h / 3)..<(2 * h / 3) {
                for x in (w / 3)..<(2 * w / 3) {
                    let i = (y * w + x) * 4
                    sum += 0.2627 * Double(rgba[i]) + 0.6780 * Double(rgba[i + 1]) + 0.0593 * Double(rgba[i + 2])
                    count += 1
                }
            }
            return sum / Double(max(count, 1))
        }
        let bright = try meanLuma(dMin: 0.05, dMax: 0.85)
        let dark = try meanLuma(dMin: 0.05, dMax: 2.20)
        XCTAssertGreaterThan(bright, dark * 1.5 + 0.05)

        let gammaDark = try meanLuma(dMin: 0.05, dMax: 1.50, dGamma: 0.6)
        let gammaUnit = try meanLuma(dMin: 0.05, dMax: 1.50, dGamma: 1.0)
        let gammaBright = try meanLuma(dMin: 0.05, dMax: 1.50, dGamma: 1.6)
        XCTAssertGreaterThan(gammaUnit, gammaDark + 0.04)
        XCTAssertGreaterThan(gammaBright, gammaUnit + 0.04)

        // Live negative tone curve returns a 256-step rising RGB curve reflecting dGamma.
        func curveMid(dGamma: Double) throws -> [Double] {
            var neg = baseNeg
            neg["dMin"] = 0.05
            neg["dMax"] = 1.50
            neg["dGamma"] = dGamma
            let body = request(handle, maxEdge: 120, negative: neg, medium: "screen")
            let ans = try call(service, "toneCurve", ["render": body]).json
            let g = try XCTUnwrap(ans["green"] as? [Double])
            XCTAssertEqual(g.count, HostService.toneCurveSteps)
            XCTAssertEqual((ans["red"] as? [Double])?.count, HostService.toneCurveSteps)
            XCTAssertEqual((ans["blue"] as? [Double])?.count, HostService.toneCurveSteps)
            XCTAssertGreaterThan(g.last!, g.first! + 0.5)
            return g
        }
        let cDark = try curveMid(dGamma: 0.6)
        let cBright = try curveMid(dGamma: 1.6)
        XCTAssertGreaterThan(cBright[110], cDark[110] + 0.08)

        // Lightroom-style monotone cubic Tone Curve (`dCurve` + `dRedCurve`):
        // - `negativeSampleDensity` remains invariant to active tone curves.
        // - Raising `dCurve` midtone brightens the rendered print and lifts the live toneCurve.
        // - Raising `dRedCurve` increases rendered Red relative to Green without shifting Green.
        let liftedCurve: [[Double]] = [[0.0, 0.0], [0.5, 0.72], [1.0, 1.0]]
        let loweredCurve: [[Double]] = [[0.0, 0.0], [0.5, 0.28], [1.0, 1.0]]
        var curvedNeg = baseNeg
        curvedNeg["dMin"] = dShadow
        curvedNeg["dMax"] = dHighlight
        curvedNeg["dCurve"] = liftedCurve
        curvedNeg["dRedCurve"] = liftedCurve
        let dHighlightCurved = try sampleDensity(at: [0.80, 0.50], negative: curvedNeg)
        XCTAssertEqual(dHighlightCurved, dHighlight, accuracy: 0.01)

        func meanRGB(extra: [String: Any]) throws -> (r: Double, g: Double, b: Double) {
            var neg = baseNeg
            neg["dMin"] = 0.05
            neg["dMax"] = 1.50
            for (k, v) in extra { neg[k] = v }
            let body = request(handle, maxEdge: 120, negative: neg, medium: "screen")
            let (rgba, w, h) = try develop(service, body)
            var sr = 0.0, sg = 0.0, sb = 0.0, count = 0
            for y in (h / 3)..<(2 * h / 3) {
                for x in (w / 3)..<(2 * w / 3) {
                    let i = (y * w + x) * 4
                    sr += Double(rgba[i])
                    sg += Double(rgba[i + 1])
                    sb += Double(rgba[i + 2])
                    count += 1
                }
            }
            let n = Double(max(count, 1))
            return (sr / n, sg / n, sb / n)
        }
        let rgbLow = try meanRGB(extra: ["dCurve": loweredCurve])
        let rgbHigh = try meanRGB(extra: ["dCurve": liftedCurve])
        XCTAssertGreaterThan(rgbHigh.g, rgbLow.g + 0.08)

        let rgbPlain = try meanRGB(extra: [:])
        let rgbRedBoost = try meanRGB(extra: ["dRedCurve": liftedCurve])
        XCTAssertGreaterThan(rgbRedBoost.r - rgbRedBoost.g, (rgbPlain.r - rgbPlain.g) + 0.05)

        var tcReq = baseNeg
        tcReq["dMin"] = 0.05
        tcReq["dMax"] = 1.50
        tcReq["dRedCurve"] = liftedCurve
        let tcAns = try call(service, "toneCurve", [
            "render": request(handle, maxEdge: 120, negative: tcReq, medium: "screen"),
        ]).json
        let tcR = try XCTUnwrap(tcAns["red"] as? [Double])
        let tcG = try XCTUnwrap(tcAns["green"] as? [Double])
        XCTAssertGreaterThan(tcR[110], tcG[110] + 0.05)
    }

    func testPushDevelopmentAdjustsNegativeScanReading() throws {
        let (service, engine) = try service()
        defer { fotufilm_engine_destroy(engine) }
        let handle = open(service, width: 160, height: 110)

        let baseNeg: [String: Any] = ["reading": WebNativeEdit.Negative.currentReading]
        let (rgba0, w, h) = try develop(service, request(handle, stock: "vision500t", maxEdge: 120,
                                                         negative: baseNeg, medium: "screen",
                                                         controls: ["push": 0]))
        let (rgba1, w1, h1) = try develop(service, request(handle, stock: "vision500t", maxEdge: 120,
                                                           negative: baseNeg, medium: "screen",
                                                           controls: ["push": 1]))
        XCTAssertEqual(w, w1)
        XCTAssertEqual(h, h1)
        var maxDiff: Float = 0
        var sumDiff: Float = 0
        var count = 0
        for y in (h / 4)..<(3 * h / 4) {
            for x in (w / 4)..<(3 * w / 4) {
                let i = (y * w + x) * 4
                for c in 0..<3 {
                    let d = abs(rgba0[i + c] - rgba1[i + c])
                    maxDiff = max(maxDiff, d)
                    sumDiff += d
                    count += 1
                }
            }
        }
        XCTAssertGreaterThan(maxDiff, 0.01, "push +1 must update negative scan reading & output")
        XCTAssertGreaterThan(sumDiff / Float(max(count, 1)), 0.002)
    }
    #endif
}
