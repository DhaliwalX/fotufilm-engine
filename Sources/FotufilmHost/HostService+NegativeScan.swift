import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmEditModel)
import FotufilmEditModel
#endif
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

/// The scanned negatives open in the editor, and the light frames kept for them.
final class HostNegativeScans {
    private let lock = NSLock()
    private var open: [Int: HostNegativeScan] = [:]
    /// Photographs of bare light sources, kept for every scan made on them.
    let lights: HostNegativeLightFrames

    init(lights: HostNegativeLightFrames) {
        self.lights = lights
    }

    func add(_ scan: HostNegativeScan, handle: Int) {
        lock.withLock { open[handle] = scan }
    }

    /// The scan a document's handle names, nil for a photograph.
    func scan(_ handle: Any?) -> HostNegativeScan? {
        guard let handle = handle as? Int else { return nil }
        return lock.withLock { open[handle] }
    }

    func release(_ handle: Any?) {
        guard let handle = handle as? Int else { return }
        lock.withLock { open[handle] = nil }
    }
}

/// Light frames on disk, in the apps' form (`NegativeScanRoll.LightFrame`): one JSON file each
/// holding an id, a name and the measured light.
final class HostNegativeLightFrames {
    struct LightFrame: Codable {
        let id: String
        let name: String
        let measured: NegativeLightFrame
    }

    private let directory: URL?
    private let lock = NSLock()
    private var loaded: [String: LightFrame] = [:]

    init(directory: URL?) {
        self.directory = directory
    }

    static var defaultDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Fotufilm Desktop/LightFrames", isDirectory: true)
    }

    private func url(_ id: String) -> URL? {
        // Ids are the host's own UUIDs; anything else names no file.
        guard UUID(uuidString: id) != nil else { return nil }
        return directory?.appendingPathComponent(id).appendingPathExtension("json")
    }

    /// Every kept light frame, oldest first.
    func all() -> [LightFrame] {
        guard let directory else { return [] }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        func created(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
        }
        return files.filter { $0.pathExtension == "json" }
            .sorted { created($0) < created($1) }
            .compactMap { frame($0.deletingPathExtension().lastPathComponent) }
    }

    func frame(_ id: String) -> LightFrame? {
        if let frame = lock.withLock({ loaded[id] }) { return frame }
        guard let url = url(id), let data = try? Data(contentsOf: url),
              let frame = try? JSONDecoder().decode(LightFrame.self, from: data) else { return nil }
        lock.withLock { loaded[id] = frame }
        return frame
    }

    func add(_ measured: NegativeLightFrame) throws -> LightFrame {
        let frame = LightFrame(id: UUID().uuidString, name: "Light \(all().count + 1)",
                               measured: measured)
        guard let directory, let url = url(frame.id) else {
            throw HostEngine.Failure(description: "This host has nowhere to keep light frames.")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(frame).write(to: url, options: .atomic)
        lock.withLock { loaded[frame.id] = frame }
        return frame
    }

    func remove(_ id: String) {
        if let url = url(id) { try? FileManager.default.removeItem(at: url) }
        lock.withLock { loaded[id] = nil }
    }
}

/// Scanned negatives in the editor: a scan opens as a document, its film is the edit's, and every
/// develop of it prints the framed scan through the edit's own print (`HostEngine.printNegative`).
extension HostService {
    static let negativeScanMethods: Set<String> = [
        "negativeSampleFilmBase", "negativeSampleNeutral", "negativeLightFrames",
        "negativeAddLightFrame", "negativeRemoveLightFrame",
    ]

    func negativeScan(_ method: String, parameters: [String: Any],
                      payload: UnsafeRawBufferPointer?) throws -> Answer {
        do {
            switch method {
            case "negativeSampleFilmBase":
                return try answer(value: sampleScan(parameters, pointing: Self.pointAtFilmBase,
                                                    unreadable: HostNegativeScan.invalidBorder,
                                                    areas: true))
            case "negativeSampleNeutral":
                return try answer(value: sampleScan(parameters, pointing: Self.pointAtNeutral,
                                                    unreadable: Self.pointAtNeutral))
            case "negativeLightFrames":
                return try answer(value: negativeScans.lights.all().map { ["id": $0.id, "name": $0.name] })
            case "negativeAddLightFrame":
                let frame = try withFile(parameters, payload: payload) { url in
                    try negativeScans.lights.add(measureLight(url))
                }
                return try answer(["id": frame.id, "name": frame.name])
            default:
                if let id = parameters["id"] as? String { negativeScans.lights.remove(id) }
                return try answer([:])
            }
        } catch let failure as HostEngine.Failure {
            throw failure
        } catch {
            throw HostEngine.Failure(description: (error as? LocalizedError)?.errorDescription
                                     ?? String(describing: error))
        }
    }

    /// Merge Trichromatic Scans (`mergeTrichromatic` {paths}): exposures of negatives under red,
    /// green and blue light, chosen in the host's open panel, merged frame by frame into scans
    /// beside their red exposures (`TrichromaticRoll`), which the editor then opens as negatives.
    /// Progress is `{progress, status}`.
    func mergeTrichromatic(_ parameters: [String: Any],
                           progress: @escaping ([String: Any]) -> Void) throws -> [String: Any] {
        guard let scans = HostPlatform.current.scans else {
            throw HostEngine.Failure(description: "This host cannot read scanned negatives.")
        }
        let files = (parameters["paths"] as? [String] ?? []).map { URL(fileURLWithPath: $0) }
        guard !files.isEmpty else { throw HostEngine.Failure(description: "No exposures were chosen.") }
        let shouldContinue = engine.continuation()
        let outcome: TrichromaticRoll.Outcome
        do {
            outcome = try HostActivity.during("Merging trichromatic scans") {
                try TrichromaticRoll.merge(
                    files, decode: scans.decodeExposure, readers: TrichromaticRoll.readers,
                    store: { scan, red in
                        let url = TrichromaticRoll.scanURL(red: red)
                        try scan.write(to: url, options: .atomic)
                        return url
                    },
                    progress: { progress(["progress": $0, "status": $1]) },
                    shouldContinue: shouldContinue)
            }
        } catch is TrichromaticRoll.Cancelled {
            throw HostEngine.Failure(description: "The merge was cancelled.", cancelled: true)
        } catch let failure as HostEngine.Failure {
            throw failure
        } catch {
            throw HostEngine.Failure(description: (error as? LocalizedError)?.errorDescription
                                     ?? String(describing: error))
        }
        let names = { (files: [URL]) in files.map(\.lastPathComponent) }
        return [
            "scans": outcome.frames.map {
                ["path": $0.scan.path, "name": $0.scan.lastPathComponent, "sources": names($0.sources)]
            },
            "failures": outcome.failures.map { ["sources": names($0.sources), "reason": $0.reason] },
            "blanks": names(outcome.blanks),
            "others": names(outcome.others),
            "repeats": names(outcome.repeats),
            "loose": names(outcome.frames.filter(\.loose).map(\.scan)),
        ]
    }

    /// Runs `body` on the file the call names: a path the host chose, read in place, or the bytes
    /// the page sent, written where the decoders can read them with their extension.
    private func withFile<T>(_ parameters: [String: Any], payload: UnsafeRawBufferPointer?,
                             _ body: (URL) throws -> T) throws -> T {
        if let path = parameters["path"] as? String, !path.isEmpty {
            guard FileManager.default.isReadableFile(atPath: path) else {
                throw HostEngine.Failure(
                    description: "\(URL(fileURLWithPath: path).lastPathComponent) cannot be read.")
            }
            return try body(URL(fileURLWithPath: path))
        }
        // A binary channel sends the bytes beside the message; WebKit's sends base64.
        let bytes: Data
        if let payload, payload.count > 0, let base = payload.baseAddress {
            bytes = Data(bytes: base, count: payload.count)
        } else if let text = parameters["data"] as? String, let data = Data(base64Encoded: text) {
            bytes = data
        } else {
            throw HostEngine.Failure(description: "The file's bytes did not arrive.")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-import", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = parameters["name"] as? String ?? "scan"
        let file = directory.appendingPathComponent(
            UUID().uuidString + "." + URL(fileURLWithPath: name).pathExtension)
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try body(file)
    }

    private func measureLight(_ url: URL) throws -> NegativeLightFrame {
        if let scans = HostPlatform.current.scans { return try scans.measureLight(url) }
        let photo = try HostImage.open(url)
        let rgba = photo.scene(width: photo.width, height: photo.height)
        var srgb = rgba
        for i in 0..<(photo.width * photo.height) {
            let rgb = AutomaticNegativeScan.rec2020ToSRGB(SIMD3(rgba[i * 4], rgba[i * 4 + 1],
                                                                rgba[i * 4 + 2]))
            for c in 0..<3 { srgb[i * 4 + c] = rgb[c] }
        }
        return try NegativeLightFrame(linearSRGB: srgb, width: photo.width, height: photo.height)
    }

    /// Opens a scanned negative as a document: decoded as a scan, kept under a handle like any
    /// photograph, and described with the films its base looks like and the kept light frames.
    ///
    /// With `proxyEdge` the scan is kept no longer than that along its long edge and answered
    /// without a picture: a frame waiting in the photo strip, which the editor develops small
    /// with its roll's film before it is opened whole.
    func importNegative(_ url: URL, proxyEdge: Int? = nil) throws -> Answer {
        var image: HostImage
        if let scans = HostPlatform.current.scans {
            image = try scans.decodeScan(url, maxEdge: proxyEdge.map { max(64, $0) })
        } else {
            image = try HostImage.open(url)
        }
        let source = image.scanSource
        if let proxyEdge, max(image.width, image.height) > proxyEdge {
            let size = image.renderSize(maxEdge: max(64, proxyEdge))
            let small = HostImage(rgba: image.scene(width: size.width, height: size.height),
                                  width: size.width, height: size.height, contentHeadroom: 1)
            small.scanSource = source
            image = small
        }
        let lights = negativeScans.lights
        var descriptor = image.descriptor
        let handle = register(image)
        let scan = HostNegativeScan(scan: image, source: source) { lights.frame($0)?.measured }
        negativeScans.add(scan, handle: handle)
        descriptor["handle"] = handle
        let wholePreview = (try? scan.wholePreview(light: nil)) ?? HostNegativeScan.preview(image)
        descriptor["negative"] = [
            "suggestions": negativeFilmSuggestions(preview: wholePreview, source: source),
            "lightFrames": lights.all().map { ["id": $0.id, "name": $0.name] },
            "reading": WebNativeEdit.Negative.currentReading,
            "camera": Self.readCamera(source),
        ]
        return try answer(descriptor, images: proxyEdge == nil ? ["preview": previewPNG(image)] : [:])
    }

    /// What a scan is read as taken with where its edit leaves that to the file: `id` as an edit
    /// names a camera (`NegativeScanSetup.Camera.name`), and for a measured camera its `name`.
    static func readCamera(_ source: NegativeScanCapture?) -> [String: Any] {
        let camera = (source ?? NegativeScanCapture()).readCamera
        var read: [String: Any] = ["id": camera.id]
        if let name = camera.name { read["name"] = name }
        return read
    }

    /// A negative document's develop: the scan evened under the edit's light frame, and its
    /// framing read against the sampled or estimated film base: as the edit's film, or without one
    /// (Normal) as a plain positive developed like any photograph.
    func readNegative(_ prepared: inout Prepared, scan: HostNegativeScan) throws {
        let negative = prepared.edit.edit.negative
        let light = negative?.lightFrame
        prepared.image = try scan.image(light: light)
        let stock = try prepared.edit.edit.stock.map { id -> FilmStock in
            guard let stock = engine.stock(id) else {
                throw HostEngine.Failure(description: "This film is not installed.")
            }
            guard NegativeScanPrint.reads(stock) else { throw NegativeScanPrint.Failure.reversalFilm }
            return stock
        }
        // The frame's own clear film, and the one it is read against: on a roll, its own in
        // the roll's colour of clear film. Never apply backlight mask subtraction to an
        // estimated film base (`sampledBorder == false`) — `estimatedFilmBase` already returns
        // film base, not bare lamp light.
        let sampledBorder = (negative?.border?.count == 3)
        let own = try negative?.border
            ?? scan.estimatedBorder(light: light, filmBase: negative?.readsModel ?? false)
        var rawBorder = own
        if let negative, own.count == 3 {
            let film = negative.clearFilm(estimated: SIMD3(own[0], own[1], own[2]))
            rawBorder = [film.x, film.y, film.z]
        }
        let reading = negative ?? .init()
        var border = rawBorder
        if sampledBorder, rawBorder.count == 3, reading.resolvedBorderAnchor == .backlight {
            let eff = reading.effectiveBorder(
                SIMD3(rawBorder[0], rawBorder[1], rawBorder[2]),
                stock: stock, source: scan.source, fromEstimated: false)
            border = [eff.x, eff.y, eff.z]
        }
        // The picture as framed, crop included even while the crop tool shows the whole frame:
        // the reading follows what will print. A picture area picked on the scan is read
        // instead, whatever the frame is cropped to.
        let image = prepared.image
        var framing = prepared.request.edit.snapped(width: image.width, height: image.height)
        if let area = negative?.pictureArea {
            framing.crop = area
            // Project the picked picture area into normalized [x, y, w, h] coordinates of the
            // active output crop so Vogel PrintMeterGrid excludes borders automatically.
            let cropPts = prepared.geometry.crop
            if cropPts.count == 4, area.count == 4 {
                let cx0 = cropPts.map { $0[0] }.min() ?? 0
                let cx1 = cropPts.map { $0[0] }.max() ?? 1
                let cy0 = cropPts.map { $0[1] }.min() ?? 0
                let cy1 = cropPts.map { $0[1] }.max() ?? 1
                let cw = cx1 - cx0, ch = cy1 - cy0
                if cw > 1e-4, ch > 1e-4 {
                    let ax0 = area.map { $0[0] }.min() ?? 0
                    let ax1 = area.map { $0[0] }.max() ?? 1
                    let ay0 = area.map { $0[1] }.min() ?? 0
                    let ay1 = area.map { $0[1] }.max() ?? 1
                    let ix0 = max(cx0, ax0), ix1 = min(cx1, ax1)
                    let iy0 = max(cy0, ay0), iy1 = min(cy1, ay1)
                    let nx = Float(min(max((ix0 - cx0) / cw, 0), 1))
                    let ny = Float(min(max((iy0 - cy0) / ch, 0), 1))
                    let nw = Float(min(max((ix1 - ix0) / cw, 0), 1))
                    let nh = Float(min(max((iy1 - iy0) / ch, 0), 1))
                    if nw >= 0.04, nh >= 0.04 {
                        prepared.edit.pictureAreaInCrop = SIMD4<Float>(nx, ny, nw, nh)
                    }
                }
            }
        }
        let key = "\(framing)|\(border)|\(light ?? "")"
        let wholeIdentity = framing.isIdentity
        let preview = {
            let sizes = framing.sizes(width: image.width, height: image.height, maxEdge: nil)
            return HostNegativeScan.preview(try self.makeScene(image, geometry: framing, sizes: sizes),
                                            width: sizes.output.0, height: sizes.output.1)
        }
        if let stock {
            prepared.edit.negativeReading = try scan.reading(
                key, stock: stock, border: border, light: light, negative: reading,
                wholeIdentity: wholeIdentity, preview: preview)
        } else {
            prepared.image = try scan.positive(key, border: border, light: light,
                                               negative: reading, preview: preview)
        }
        // What this frame measures for its roll, kept from the reading above.
        let (read, flare, holderLimit, frameLight, measure) = try scan.measure(
            key, border: border, light: light, negative: reading,
            wholeIdentity: wholeIdentity, preview: preview)
        var negMeasure: [String: Any] = [
            "border": (0..<3).map { Double(read[$0]) },
            // Its own clear film, for its roll's colour of it, where a roll shares one.
            "clear": (negative?.sharesClearFilm ?? false)
                ? (sampledBorder && reading.resolvedBorderAnchor == .backlight ? border : own).map(Double.init) as Any
                : NSNull(),
            "flare": (0..<3).map { Double(flare[$0]) },
            "denseEnd": measure.denseEnd.map { dense in (0..<3).map { Double(dense[$0]) } as Any }
                ?? NSNull(),
            "slopes": measure.slopes.map { slopes in (0..<2).map { Double(slopes[$0]) } as Any }
                ?? NSNull(),
            "midtone": measure.midtone.map { tone in (0..<3).map { Double(tone[$0]) } as Any }
                ?? NSNull(),
            "average": measure.average.map { tone in (0..<3).map { Double(tone[$0]) } as Any }
                ?? NSNull(),
        ]
        if rawBorder.count == 3 {
            let anchorVec = SIMD3<Float>(rawBorder[0], rawBorder[1], rawBorder[2])
            let diag: ApproximateNegativeScan.Diagnostics
            if let stock {
                var oGains: SIMD3<Float>? = nil
                var oExp: SIMD3<Float>? = nil
                var oCross: ApproximateNegativeScan.CrossoverSolve? = nil
                var oNeutral: SIMD3<Float>? = nil
                var oShadow: SIMD3<Float>? = nil
                #if FOTUFILM_VOGEL_ENABLED
                if let cal = prepared.edit.negativeReading?.calibration,
                   let vogelSol = engine.solveVogelNegativeBalance(stock: stock, calibration: cal) {
                    oGains = vogelSol.gains
                    oExp = vogelSol.exposure
                    oCross = vogelSol.crossover
                    oNeutral = vogelSol.neutral
                    oShadow = vogelSol.shadow
                }
                #endif
                diag = reading.diagnostics(
                    stock: stock, border: read, anchorRGB: anchorVec,
                    denseEnd: measure.denseEnd, average: measure.average,
                    midtone: measure.midtone, source: scan.source,
                    flare: flare, frameLight: frameLight, holderDetected: holderLimit != nil,
                    overrideGains: oGains, overrideExposure: oExp, overrideCrossover: oCross,
                    overrideNeutral: oNeutral, overrideShadow: oShadow)
            } else {
                diag = reading.plainDiagnostics(
                    border: read, anchorRGB: anchorVec,
                    denseEnd: measure.denseEnd, average: measure.average,
                    midtone: measure.midtone, source: scan.source,
                    flare: flare, frameLight: frameLight, holderDetected: holderLimit != nil)
            }
            if let data = try? JSONEncoder().encode(diag),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                negMeasure["diagnostics"] = json
            }
        }
        prepared.negativeMeasure = negMeasure
    }

    static let pointAtFilmBase = HostEngine.Failure(
        description: "Point at clear film on the negative.")
    static let pointAtNeutral = HostEngine.Failure(
        description: "Pick something grey or white in the picture, where the scan shows the film.")

    /// The scan sampled where the page points on the framed scan, as linear Rec. 2020 scan RGB:
    /// the median over a patch a fortieth of the picture's long edge across. Clear film to read
    /// the scan against (`border`), or something neutral in the picture to balance it on
    /// (`neutral`). Fails as `pointing` for a call that points nowhere, and as `unreadable`
    /// where the patch shows too little film. With `areas`, a call may give an `area` in place
    /// of the point, a rectangle drawn on the framed scan as its left, top, right and bottom:
    /// the sample is then the clearest film in it (`ApproximateNegativeScan.clearestFilm`).
    private func sampleScan(_ parameters: [String: Any], pointing: HostEngine.Failure,
                            unreadable: HostEngine.Failure, areas: Bool = false) throws -> [Double] {
        let area = areas ? parameters["area"] as? [Double] : nil
        let point = parameters["point"] as? [Double] ?? (area == nil ? [] : [0, 0])
        guard var render = parameters["render"] as? [String: Any], point.count == 2,
              (0...1).contains(point[0]), (0...1).contains(point[1]),
              area.map({ $0.count == 4 && $0.allSatisfy((0...1).contains)
                  && $0[0] < $0[2] && $0[1] < $0[3] }) ?? true else {
            throw pointing
        }
        render["viewport"] = nil
        let prepared = try prepare(JSONSerialization.data(withJSONObject: render), readsNegative: false)
        let scene = try sceneFor(prepared.image, geometry: prepared.geometry, sizes: prepared.sizes)
        let (width, height) = prepared.sizes.output
        if let area {
            let x0 = min(width - 1, Int(area[0] * Double(width)))
            let y0 = min(height - 1, Int(area[1] * Double(height)))
            let x1 = min(width, max(x0 + 1, Int((area[2] * Double(width)).rounded(.up))))
            let y1 = min(height, max(y0 + 1, Int((area[3] * Double(height)).rounded(.up))))
            guard x1 - x0 >= 2, y1 - y0 >= 2 else { throw unreadable }
            var drawn = ImageBuffer(width: x1 - x0, height: y1 - y0)
            for y in y0..<y1 { for x in x0..<x1 { for c in 0..<3 {
                drawn.planes[c][(y - y0) * drawn.width + x - x0] = scene[(y * width + x) * 4 + c]
            } } }
            guard let clear = ApproximateNegativeScan.clearestFilm(preview: drawn) else {
                throw unreadable
            }
            return (0..<3).map { Double(clear[$0]) }
        }
        let radius = max(2, max(width, height) / 80)
        let x = Int(point[0] * Double(width)), y = Int(point[1] * Double(height))
        guard let sampled = try? HostNegativeScan.border(
            scene, width: width, height: height, x0: x - radius, y0: y - radius,
            x1: x + radius + 1, y1: y + radius + 1) else { throw unreadable }
        return sampled.map(Double.init)
    }

    /// Cached clear-film spectral transmittances for installed negative stocks, projected per scan
    /// setup without rebuilding 40+ `NegativeScanModel`s on every import.
    private static let cachedBaseTransmittances = NegativeBaseTransmittanceCache()

    /// Up to three readings of the film base, each naming the films it could be.
    func negativeFilmSuggestions(_ image: HostImage,
                                 source: NegativeScanCapture? = nil) -> [[String: Any]] {
        negativeFilmSuggestions(preview: HostNegativeScan.preview(image), source: source)
    }

    func negativeFilmSuggestions(preview: ImageBuffer,
                                 source: NegativeScanCapture? = nil) -> [[String: Any]] {
        let setup = (source ?? NegativeScanCapture()).setup(light: .white)
        let response = setup.response()
        let entries = Self.cachedBaseTransmittances.entries(for: FilmStock.presets)
        let films = entries.map {
            NegativeFilmSuggestions.Film(
                id: $0.id, name: $0.name,
                base: NegativeFilmSuggestions.base(transmittance: $0.transmittance, response: response))
        }
        let catalogue = NegativeFilmSuggestions(films: films, setup: setup)
        let suggestions = NegativeFilmSuggestions.read(preview: preview)
            .map { catalogue.suggest($0, limit: 3) } ?? []
        return suggestions.map { suggestion in
            ["films": suggestion.films.map { ["id": $0.id, "name": $0.name] },
             "likelihood": suggestion.likelihood]
        }
    }
}

private final class NegativeBaseTransmittanceCache: @unchecked Sendable {
    struct Entry {
        let id: String
        let name: String
        let transmittance: [Float]
    }
    private let lock = NSLock()
    private var keys: [String] = []
    private var cached: [Entry] = []

    func entries(for stocks: [String: FilmStock]) -> [Entry] {
        let currentKeys = stocks.keys.sorted()
        return lock.withLock {
            if currentKeys == keys && !cached.isEmpty { return cached }
            keys = currentKeys
            cached = currentKeys.compactMap { id in
                guard let stock = stocks[id], !stock.isReversal, !stock.isReflectionPrint else { return nil }
                return Entry(id: id, name: stock.name,
                             transmittance: NegativeFilmSuggestions.baseTransmittance(of: stock))
            }
            return cached
        }
    }
}
