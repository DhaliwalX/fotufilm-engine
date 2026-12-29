import Dispatch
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
        "negativeSampleFilmBase", "negativeSampleNeutral", "negativeSampleDensity",
        "negativeLightFrames", "negativeAddLightFrame", "negativeRemoveLightFrame",
        "negativeFrameBoundary",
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
            case "negativeSampleDensity":
                return try answer(sampleScanDensity(parameters))
            case "negativeLightFrames":
                return try answer(value: negativeScans.lights.all().map { ["id": $0.id, "name": $0.name] })
            case "negativeAddLightFrame":
                let frame = try withFile(parameters, payload: payload) { url in
                    try negativeScans.lights.add(measureLight(url))
                }
                return try answer(["id": frame.id, "name": frame.name])
            case "negativeFrameBoundary":
                return try answer(negativeFrameBoundary(parameters))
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
            small.lensShot = image.lensShot
            small.untaggedScanBitDepth = image.untaggedScanBitDepth
            small.scanDecodedAsLinear = image.scanDecodedAsLinear
            image = small
        }
        let lights = negativeScans.lights
        var descriptor = image.descriptor
        let handle = register(image)
        let scan = HostNegativeScan(scan: image, source: source) { lights.frame($0)?.measured }
        negativeScans.add(scan, handle: handle)
        descriptor["handle"] = handle
        let wholePreview = (try? scan.wholePreview(light: nil, encoding: nil))
            ?? HostNegativeScan.preview(scan.baseImage(encoding: nil))
        var negDesc: [String: Any] = [
            "suggestions": negativeFilmSuggestions(preview: wholePreview, source: source),
            "lightFrames": lights.all().map { ["id": $0.id, "name": $0.name] },
            "reading": WebNativeEdit.Negative.currentReading,
            "camera": Self.readCamera(source),
            "untagged": scan.isUntagged,
        ]
        if scan.isUntagged {
            negDesc["detectedEncoding"] = scan.autoDetectedEncoding.rawValue
            if let depth = image.untaggedScanBitDepth { negDesc["bitDepth"] = depth }
        }
        descriptor["negative"] = negDesc
        return try answer(descriptor, images: proxyEdge == nil
            ? ["preview": previewPNG(scan.baseImage(encoding: nil))] : [:])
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
    func readNegative(_ prepared: inout Prepared, scan: HostNegativeScan,
                      engineOverride: HostRenderEngine? = nil) throws {
        let negative = prepared.edit.edit.negative
        let light = negative?.lightFrame
        let encoding = negative?.scanEncoding
        let effEncoding = scan.effectiveEncoding(for: encoding)
        prepared.image = try scan.image(light: light, encoding: encoding)
        let lens = try scanLens(prepared.request.edit.lens, on: prepared.image)
        var devEV: Float = 0
        let stock = try prepared.edit.edit.stock.map { id -> FilmStock in
            guard let base = engine.stock(id) else {
                throw HostEngine.Failure(description: "This film is not installed.")
            }
            guard NegativeScanPrint.reads(base) else { throw NegativeScanPrint.Failure.reversalFilm }
            let resolvedDevEV = (try? prepared.edit.options(for: base, nativeFormatID: nil))?.developmentEV
                ?? (prepared.edit.edit.params?["developmentEV"]).map(Float.init)
                ?? 0
            devEV = resolvedDevEV.isFinite ? resolvedDevEV : 0
            return (abs(devEV) > 1e-4 ? (try? base.pushed(stops: devEV)) : nil) ?? base
        }
        // The frame's own clear film, and the one it is read against: on a roll, its own in
        // the roll's colour of clear film. Never apply backlight mask subtraction to an
        // estimated film base (`sampledBorder == false`) — `estimatedFilmBase` already returns
        // film base, not bare lamp light.
        let sampledBorder = (negative?.border?.count == 3)
        let own = try negative?.border
            ?? scan.estimatedBorder(light: light, filmBase: negative?.readsModel ?? false,
                                    encoding: encoding, lens: lens)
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
        framing.filmLens = try filmLens(prepared, scan: scan, lens: lens, border: border, stock: stock)
        prepared.geometry.filmLens = framing.filmLens
        // When the scan is still uncropped and has no manual picture area, isolate the detected
        // exposed picture gate for frame measurement and print metering so holders, bare-backlight
        // bars and rebates never bias exposure or colour balance.
        let detectedBoundary = try? scan.frameBoundary(light: light, encoding: encoding, lens: lens)
        let autoArea: [[Double]]?
        if negative?.pictureArea == nil,
           framing.showsWholeFrame,
           let boundary = detectedBoundary,
           !boundary.alreadyCropped,
           boundary.hasDarkHolder || boundary.hasBrightSurround || boundary.lampTrim.any {
            autoArea = boundary.pictureQuad.normalizedPoints
        } else {
            autoArea = nil
        }
        // When the user opts into quad-based outer-frame HDR clamping (default off), project the
        // exposed picture gate into output-frame normalized coordinates so any surrounding holder,
        // chamfer bevel, rebate, and edge lettering stay strictly anchored in SDR (<= 1.0).
        if negative?.clampOuterFrameHDR == true {
            prepared.negativePictureQuadInOutput = Self.projectNegativePictureQuad(
                manualArea: negative?.pictureArea,
                boundary: detectedBoundary,
                geometry: prepared.geometry,
                orientedSize: prepared.sizes.frame
            )
        } else {
            prepared.negativePictureQuadInOutput = nil
        }
        if let area = negative?.pictureArea ?? autoArea {
            framing.crop = area
            // Project the active picture area into normalized [x, y, w, h] coordinates of the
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
        let key = "\(framing)|\(border)|\(light ?? "")|\(effEncoding.rawValue)|\(lens?.key ?? "")"
        // The whole scan's own preview has the film camera's lens still in it.
        let wholeIdentity = framing.showsWholeFrame && framing.filmLens == nil
        let preview = {
            let sizes = framing.sizes(width: image.width, height: image.height,
                                      maxEdge: HostNegativeScan.previewEdge)
            return HostNegativeScan.preview(
                try self.makeScene(image, geometry: framing, sizes: sizes, draft: true),
                width: sizes.output.0, height: sizes.output.1)
        }
        if let stock {
            prepared.edit.negativeReading = try scan.reading(
                key, stock: stock, border: border, light: light, negative: reading,
                developmentEV: devEV, wholeIdentity: wholeIdentity, lens: lens, preview: preview)
        } else {
            prepared.image = try scan.positive(key, border: border, light: light,
                                               negative: reading, lens: lens, preview: preview)
            prepared.geometry.lens?.movesOnly = true
            // The positive is the light the lens let through.
            prepared.geometry.filmLens?.light = .scene
        }
        // What this frame measures for its roll, kept from the reading above.
        let (read, flare, holderLimit, frameLight, measure) = try scan.measure(
            key, border: border, light: light, negative: reading,
            wholeIdentity: wholeIdentity, lens: lens, preview: preview)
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
            let devTag = abs(devEV) > 1e-4 ? String(format: "|dev%.3f", devEV) : ""
            let stockKey = (stock?.name ?? "__plain__") + devTag
            let activeEngine = engineOverride ?? engine.renderEngine
            let diagBaseKey = "\(key)|\(stockKey)|\(rawBorder)|\(reading.baseReadingKey)|\(activeEngine.rawValue)"
            let diagFullKey = "\(key)|\(stockKey)|\(rawBorder)|\(reading.readingKey)|\(activeEngine.rawValue)"
            if let cached = scan.cachedDiagnostics(fullKey: diagFullKey, baseKey: diagBaseKey) {
                if cached.exact {
                    negMeasure["diagnostics"] = cached.json
                } else {
                    // Only Dmin/Dmax/Gamma/Curves changed: upstream balance, residuals, and density
                    // histogram are invariant, so fast-patch active window fields in <0.01 ms.
                    var patched = cached.json
                    let win = prepared.edit.negativeReading?.calibration.densityWindow
                    if let win {
                        patched["activeDMin"] = Double(win.dMin)
                        patched["activeDMax"] = Double(win.dMax)
                        patched["activeDGamma"] = Double(win.gamma)
                    } else if stock == nil {
                        let measuredDMax = (patched["measuredDMax"] as? Double).map(Float.init)
                        if let plainWin = ApproximateNegativeScan.DensityWindow.resolve(
                            dMin: reading.dMin, dMax: reading.dMax, gamma: reading.dGamma,
                            curves: reading.resolvedDensityCurves, measuredDMax: measuredDMax,
                            fallbackWhite: PlainNegativeScan.defaultReference) {
                            patched["activeDMin"] = Double(plainWin.dMin)
                            patched["activeDMax"] = Double(plainWin.dMax)
                            patched["activeDGamma"] = Double(plainWin.gamma)
                        } else {
                            patched.removeValue(forKey: "activeDMin")
                            patched.removeValue(forKey: "activeDMax")
                            patched.removeValue(forKey: "activeDGamma")
                        }
                    } else {
                        patched.removeValue(forKey: "activeDMin")
                        patched.removeValue(forKey: "activeDMax")
                        patched.removeValue(forKey: "activeDGamma")
                    }
                    negMeasure["diagnostics"] = patched
                }
            } else {
                let anchorVec = SIMD3<Float>(rawBorder[0], rawBorder[1], rawBorder[2])
                let diag: ApproximateNegativeScan.Diagnostics
                if let stock {
                    var oGains: SIMD3<Float>? = nil
                    var oExp: SIMD3<Float>? = nil
                    var oCross: ApproximateNegativeScan.CrossoverSolve? = nil
                    var oNeutral: SIMD3<Float>? = nil
                    var oShadow: SIMD3<Float>? = nil
                    var oAutoWindow: ApproximateNegativeScan.DensityWindow? = nil
                    #if FOTUFILM_VOGEL_ENABLED
                    if let cal = prepared.edit.negativeReading?.calibration,
                       let vogelSol = engine.solveVogelNegativeBalance(
                        stock: stock, calibration: cal, engineOverride: engineOverride) {
                        oGains = vogelSol.gains
                        oExp = vogelSol.exposure
                        oCross = vogelSol.crossover
                        oNeutral = vogelSol.neutral
                        oShadow = vogelSol.shadow
                        oAutoWindow = vogelSol.autoWindow
                    }
                    #endif
                    diag = reading.diagnostics(
                        stock: stock, border: read, anchorRGB: anchorVec,
                        denseEnd: measure.denseEnd, average: measure.average,
                        midtone: measure.midtone, source: scan.source,
                        flare: flare, frameLight: frameLight, holderDetected: holderLimit != nil,
                        grid: measure.grid,
                        overrideGains: oGains, overrideExposure: oExp, overrideCrossover: oCross,
                        overrideNeutral: oNeutral, overrideShadow: oShadow,
                        overrideAutoWindow: oAutoWindow)
                } else {
                    diag = reading.plainDiagnostics(
                        border: read, anchorRGB: anchorVec,
                        denseEnd: measure.denseEnd, average: measure.average,
                        midtone: measure.midtone, source: scan.source,
                        flare: flare, frameLight: frameLight, holderDetected: holderLimit != nil,
                        grid: measure.grid)
                }
                if let data = try? JSONEncoder().encode(diag),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    scan.rememberDiagnostics(fullKey: diagFullKey, baseKey: diagBaseKey, json: json)
                    negMeasure["diagnostics"] = json
                }
            }
        }
        prepared.negativeMeasure = negMeasure
    }

    /// The film camera's lens as an edit sets it, placed on the picture it exposed: the picked
    /// picture area, or the picture gate the scan shows, or the whole scan where it shows none.
    /// `lens` is the scan's own, corrected first; `stock` says how steeply the film's density
    /// follows the light the lens lost, and `border` where it starts, without which only lines
    /// and fringes are corrected. Nil where it changes nothing.
    func filmLens(_ prepared: Prepared, scan: HostNegativeScan, lens: HostNegativeScan.Lens?,
                  border: [Float]?, stock: FilmStock?) throws -> SceneGeometry.FilmLens? {
        guard let negative = prepared.edit.edit.negative, let setting = negative.filmLens,
              setting.enabled, let table = try filmLensTable(setting) else { return nil }
        let geometry = prepared.request.edit
        let (width, height) = (prepared.image.width, prepared.image.height)
        var corners = SceneGeometry.fullCrop.map { SIMD2($0[0], $0[1]) }
        if let area = negative.pictureArea {
            let oriented = geometry.rotation % 2 == 0 ? (width, height) : (height, width)
            corners = area.map { geometry.uprightPoint(SIMD2($0[0], $0[1]), orientedSize: oriented) }
        } else if let gate = try? scan.frameBoundary(light: negative.lightFrame,
                                                     encoding: negative.scanEncoding, lens: lens),
                  !gate.alreadyCropped {
            corners = gate.pictureQuad.points.map { SIMD2(Double($0.x), Double($0.y)) }
        }
        let size = SIMD2(Double(width), Double(height))
        var light = SceneGeometry.FilmLens.Light.none
        if let border, border.count == 3 {
            light = .density(border: SIMD3(border[0], border[1], border[2]),
                             gamma: Self.contrast(of: stock))
        }
        return .init(corners: corners.map { $0 * size }, size: size, table: table, light: light)
    }

    /// Each record's density per decade of exposure across a stop and a half either side of
    /// mid-grey, or a typical colour negative's where the scan is read without a film.
    static func contrast(of stock: FilmStock?) -> SIMD3<Float> {
        guard let stock, stock.curves.count == 3 else { return SIMD3(repeating: PlainNegativeScan.gamma) }
        let slopes = stock.curves.map { $0.density(logExposure: 0.5) - $0.density(logExposure: -0.5) }
        return SIMD3(slopes[0], slopes[1], slopes[2])
            .clamped(lowerBound: SIMD3(repeating: 0.3), upperBound: SIMD3(repeating: 1.2))
    }

    /// An edit's lens correction for the readings of a whole scan, nil where it changes nothing.
    func scanLens(_ lens: SceneGeometry.Lens?, on image: HostImage) throws -> HostNegativeScan.Lens? {
        guard let lens, let table = try lensTable(image, lens) else { return nil }
        return HostNegativeScan.Lens(key: "\(lens)|\(table.hashValue)", table: table)
    }

    /// Frame boundary and clear-film-base diagnostic snapshot for a scanned negative document
    /// (`negativeFrameBoundary` {handle, lightFrame?}). Used by the debug-only Frame Debug UI
    /// panel and developer inspection tools.
    private func negativeFrameBoundary(_ parameters: [String: Any]) throws -> [String: Any] {
        guard let scan = negativeScans.scan(parameters["handle"]) else {
            throw HostEngine.Failure(description: "The document is not a scanned negative.")
        }
        let light = parameters["lightFrame"] as? String
        let encoding = (parameters["scanEncoding"] as? String)
            .flatMap(ApproximateNegativeScan.ScanEncoding.init(rawValue:))
        let preview = try scan.wholePreview(light: light, encoding: encoding)
        guard let boundary = try scan.frameBoundary(light: light, encoding: encoding) else {
            throw HostEngine.Failure(description: "The scan is too small for frame boundary detection.")
        }
        let legacyBase = ApproximateNegativeScan.legacyEstimatedFilmBase(preview: preview)
        let legacyArea: [Double]? = {
            #if canImport(FotufilmImaging)
            guard let lb = legacyBase,
                  let rect = NegativeFrameDetection.imageArea(of: preview, border: lb) else {
                return nil
            }
            return [Double(rect.minX), Double(rect.minY), Double(rect.maxX), Double(rect.maxY)]
            #else
            return nil
            #endif
        }()
        func rgb(_ v: SIMD3<Float>?) -> Any {
            guard let v else { return NSNull() }
            return [Double(v.x), Double(v.y), Double(v.z)]
        }
        func sides(_ s: NegativeFrameBoundary.SideCounts) -> [String: Int] {
            ["left": s.left, "right": s.right, "top": s.top, "bottom": s.bottom]
        }
        let pb = boundary.pictureBounds
        return [
            "width": boundary.workingWidth,
            "height": boundary.workingHeight,
            "angleDegrees": Double(boundary.angleDegrees),
            "hasDarkHolder": boundary.hasDarkHolder,
            "hasBrightSurround": boundary.hasBrightSurround,
            "isOrangeFilm": boundary.isOrangeFilm,
            "coreRBMedian": Double(boundary.coreRBMedian),
            "alreadyCropped": boundary.alreadyCropped,
            "windowQuad": boundary.windowQuad.normalizedPoints,
            "filmQuad": boundary.filmQuad.normalizedPoints,
            "pictureQuad": boundary.pictureQuad.normalizedPoints,
            "pictureBounds": [Double(pb.x0), Double(pb.y0), Double(pb.x1), Double(pb.y1)],
            "rebateQuads": boundary.rebateQuads.map(\.normalizedPoints),
            "legacyBounds": legacyArea ?? NSNull(),
            "lampTrim": sides(boundary.lampTrim),
            "rebateTrim": sides(boundary.rebateTrim),
            "grooveTrim": sides(boundary.grooveTrim),
            "baseSource": boundary.baseSource.rawValue,
            "estimatedBase": rgb(boundary.estimatedBase),
            "rebateBase": rgb(boundary.rebateBase),
            "cleanFilmBase": rgb(boundary.cleanFilmBase),
            "legacyBase": rgb(legacyBase),
        ]
    }

    static let pointAtFilmBase = HostEngine.Failure(
        description: "Point at clear film on the negative.")
    static let pointAtNeutral = HostEngine.Failure(
        description: "Pick something grey or white in the picture, where the scan shows the film.")
    static let pointAtDensity = HostEngine.Failure(
        description: "Pick a shadow or highlight inside the picture, where the scan shows the film.")

    /// Samples the scan at `point` and returns its pre-window unmixed luminance net optical
    /// density (`density`, in `D` above clear film base) plus the raw linear Rec. 2020 `rgb`
    /// patch, matching `ApproximateNegativeScan.DensityWindow` and live histogram units.
    private func sampleScanDensity(_ parameters: [String: Any]) throws -> [String: Any] {
        let sampled = try sampleScan(parameters, pointing: Self.pointAtDensity,
                                     unreadable: Self.pointAtDensity)
        guard var render = parameters["render"] as? [String: Any] else {
            throw Self.pointAtDensity
        }
        render["viewport"] = nil
        render["original"] = false
        // Always prepare without any active Dmin/Dmax window so sampled densities are invariant
        // to the current window on both Vogel and Halide (0.0000 D re-sample drift).
        if var edit = render["edit"] as? [String: Any],
           var neg = edit["negative"] as? [String: Any] {
            neg.removeValue(forKey: "dMin")
            neg.removeValue(forKey: "dMax")
            neg.removeValue(forKey: "dGamma")
            neg.removeValue(forKey: "dCurve")
            neg.removeValue(forKey: "dRedCurve")
            neg.removeValue(forKey: "dGreenCurve")
            neg.removeValue(forKey: "dBlueCurve")
            edit["negative"] = neg
            render["edit"] = edit
        }
        let prepared = try prepare(JSONSerialization.data(withJSONObject: render), readsNegative: true)
        let borderArr = prepared.edit.negativeReading?.calibration.border
            ?? (prepared.negativeMeasure?["border"] as? [Double])?.map(Float.init)
        let flareArr = prepared.edit.negativeReading?.calibration.flare
            ?? (prepared.negativeMeasure?["flare"] as? [Double])?.map(Float.init)
            ?? [0, 0, 0]
        guard let borderArr, borderArr.count == 3, flareArr.count == 3 else {
            throw Self.pointAtDensity
        }
        var dRawNet = SIMD3<Float>.zero
        for c in 0..<3 {
            let net = Float(sampled[c]) - flareArr[c]
            let clear = borderArr[c] - flareArr[c]
            guard net.isFinite, clear.isFinite, net > 1e-6, clear > 1e-6 else {
                throw Self.pointAtDensity
            }
            dRawNet[c] = -log10(net / clear)
        }

        let density: Float
        if let stockID = prepared.edit.edit.stock,
           let baseStock = engine.stock(stockID),
           let cal = prepared.edit.negativeReading?.calibration {
            let resolvedDevEV = (try? prepared.edit.options(for: baseStock, nativeFormatID: nil))?.developmentEV
                ?? (prepared.edit.edit.params?["developmentEV"]).map(Float.init)
                ?? 0
            let devEV = resolvedDevEV.isFinite ? resolvedDevEV : 0
            let stock = (abs(devEV) > 1e-4 ? (try? baseStock.pushed(stops: devEV)) : nil) ?? baseStock
            if stock.isMonochrome {
                density = max(0, dRawNet.y)
            } else {
                var balanced: SIMD3<Float>? = nil
                #if FOTUFILM_VOGEL_ENABLED
                balanced = engine.unmixVogelNegativePoint(
                    stock: stock, calibration: cal, rawNetDensity: dRawNet)
                #endif
                if balanced == nil {
                    // Halide / CPU fallback: unmix + apply colour balance without densityWindow.
                    let ownRead = NegativeScanCrosstalk.apply(cal.weights, dRawNet)
                    let gains = SIMD3<Float>(
                        cal.gains.count > 0 ? cal.gains[0] : 1,
                        cal.gains.count > 1 ? cal.gains[1] : 1,
                        cal.gains.count > 2 ? cal.gains[2] : 1)
                    if cal.densityWindow == nil {
                        balanced = SIMD3<Float>(
                            max(0, gains.x * ownRead.x + cal.balance(record: 0, read: ownRead.x)),
                            max(0, gains.y * ownRead.y + cal.balance(record: 1, read: ownRead.y)),
                            max(0, gains.z * ownRead.z + cal.balance(record: 2, read: ownRead.z))
                        )
                    } else {
                        balanced = SIMD3<Float>(
                            max(0, gains.x * ownRead.x),
                            max(0, gains.y * ownRead.y),
                            max(0, gains.z * ownRead.z)
                        )
                    }
                }
                density = ApproximateNegativeScan.luminanceNetDensity(balanced!, stock: stock)
            }
        } else {
            let neg = prepared.edit.edit.negative ?? .init()
            let weights = neg.readsModel
                ? PlainNegativeScan.weights(setup: neg.setup(), separation: neg.separation)
                : NegativeScanCrosstalk.plainWeights(correction: neg.correction, neutral: nil)
            let u = NegativeScanCrosstalk.apply(weights, dRawNet)
            density = max(0, 0.25 * max(0, u.x) + 0.65 * max(0, u.y) + 0.10 * max(0, u.z))
        }
        let clamped = min(max(density.isFinite ? density : 0, 0),
                          ApproximateNegativeScan.DensityWindow.dMaxRange.upperBound)
        return [
            "density": Double(clamped),
            "rgb": sampled,
        ]
    }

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

    /// Projects a scanned negative's exposed picture quad (manual `pictureArea` or automatic
    /// `NegativeFrameBoundary.pictureQuad`) into normalized `[0, 1] × [0, 1]` output coordinates.
    /// Returns `nil` when the active crop already lies strictly inside the exposed picture area.
    static func projectNegativePictureQuad(
        manualArea: [[Double]]?,
        boundary: NegativeFrameBoundary.Result?,
        geometry: SceneGeometry,
        orientedSize: (Int, Int)
    ) -> [SIMD2<Float>]? {
        let projected: [SIMD2<Float>]?
        if let manual = manualArea, manual.count == 4,
           manual.allSatisfy({ $0.count == 2 && $0[0].isFinite && $0[1].isFinite }) {
            var pts: [SIMD2<Float>] = []
            pts.reserveCapacity(4)
            for p in manual {
                guard let (ox, oy) = geometry.mapCropSpacePoint(p[0], p[1]) else { return nil }
                pts.append(SIMD2(Float(ox), Float(oy)))
            }
            projected = pts
        } else if let boundary, !boundary.alreadyCropped {
            var pts: [SIMD2<Float>] = []
            pts.reserveCapacity(4)
            for p in boundary.pictureQuad.points {
                guard let (ox, oy) = geometry.mapSourcePoint(
                    Double(p.x), Double(p.y), orientedSize: orientedSize) else { return nil }
                pts.append(SIMD2(Float(ox), Float(oy)))
            }
            projected = pts
        } else {
            projected = nil
        }
        guard let quad = projected, quad.count == 4 else { return nil }
        var area2: Float = 0
        for i in 0..<4 {
            let a = quad[i], b = quad[(i + 1) & 3]
            area2 += a.x * b.y - b.x * a.y
        }
        guard abs(area2) > 1e-4 else { return nil }
        let sign: Float = area2 > 0 ? 1 : -1
        func insideUnitQuad(_ q: SIMD2<Float>) -> Bool {
            for i in 0..<4 {
                let a = quad[i], b = quad[(i + 1) & 3]
                let e = b - a
                let len = max(hypot(e.x, e.y), 1e-6)
                let n = SIMD2<Float>(-e.y / len * sign, e.x / len * sign)
                if (q.x - a.x) * n.x + (q.y - a.y) * n.y <= 1e-4 { return false }
            }
            return true
        }
        // If all 4 corners of the output image are already inside the picture gate, no outer frame is visible.
        if insideUnitQuad(SIMD2(0, 0)), insideUnitQuad(SIMD2(1, 0)),
           insideUnitQuad(SIMD2(1, 1)), insideUnitQuad(SIMD2(0, 1)) {
            return nil
        }
        return quad
    }

    /// Anchors any visible outer frame of an inverted negative (dark film holder, bevel, rebate,
    /// edge printing, or opaque holder samples) strictly to SDR (`<= 1.0`) while preserving full
    /// HDR highlights inside the exposed photograph.
    static func clampNegativeOuterFrameIfNeeded(
        linearDisplayP3: inout [Float],
        width: Int,
        height: Int,
        quadInOutput: [SIMD2<Float>]?,
        fullOutputSize: (Int, Int),
        frameCrop: PrintFramePlacement.Rect? = nil,
        stripMargins: UnexposedEdge.Margins? = nil,
        scanScene: [Float]? = nil,
        calibration: ApproximateNegativeScan? = nil
    ) {
        if let quad = quadInOutput, quad.count == 4 {
            let fullW = Float(fullOutputSize.0)
            let fullH = Float(fullOutputSize.1)
            let cropX = Float(frameCrop?.x ?? 0)
            let cropY = Float(frameCrop?.y ?? 0)
            let stripL = Float(stripMargins?.left ?? 0)
            let stripT = Float(stripMargins?.top ?? 0)
            let pixelQuad = quad.map { pt in
                SIMD2<Float>(pt.x * fullW - cropX + stripL, pt.y * fullH - cropY + stripT)
            }
            HDRFilmicDelivery.clampOuterFrameToSDR(
                linearDisplayP3: &linearDisplayP3,
                width: width,
                height: height,
                pictureQuad: pixelQuad,
                featherPixels: 2.0
            )
        }
        // Also ensure any scan sample classified as opaque film holder stays strictly <= 1.0 SDR
        // even on Halide/CPU paths or one-sided borders where boundary detection reports alreadyCropped.
        let count = width * height
        if let calibration, let scan = scanScene,
           scan.count >= count * 4, linearDisplayP3.count >= count * 4,
           calibration.flare.count == 3, calibration.minimumSample.count == 3,
           calibration.maximumSample.count == 3 {
            let f0 = calibration.flare[0], f1 = calibration.flare[1], f2 = calibration.flare[2]
            let lo0 = calibration.minimumSample[0], lo1 = calibration.minimumSample[1], lo2 = calibration.minimumSample[2]
            let hi0 = calibration.maximumSample[0], hi1 = calibration.maximumSample[1], hi2 = calibration.maximumSample[2]
            scan.withUnsafeBufferPointer { sBuf in
                linearDisplayP3.withUnsafeMutableBufferPointer { lBuf in
                    DispatchQueue.concurrentPerform(iterations: height) { y in
                        let row = y * width
                        for x in 0..<width {
                            let i = (row + x) * 4
                            let v0 = sBuf[i] - f0
                            let v1 = sBuf[i + 1] - f1
                            let v2 = sBuf[i + 2] - f2
                            let bright = !(v0 < hi0) || !(v1 < hi1) || !(v2 < hi2)
                            if bright { continue }
                            let opaque = !(v0 > lo0) && !(v1 > lo1) && !(v2 > lo2)
                            if opaque {
                                let r = lBuf[i].isFinite ? max(lBuf[i], 0) : 0
                                let g = lBuf[i + 1].isFinite ? max(lBuf[i + 1], 0) : 0
                                let b = lBuf[i + 2].isFinite ? max(lBuf[i + 2], 0) : 0
                                let peak = max(r, max(g, b))
                                if peak > 1.0 {
                                    let inv = 1.0 / peak
                                    lBuf[i] = r * inv
                                    lBuf[i + 1] = g * inv
                                    lBuf[i + 2] = b * inv
                                }
                            }
                        }
                    }
                }
            }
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
