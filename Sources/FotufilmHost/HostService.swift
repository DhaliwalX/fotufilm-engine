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

/// The editor's native backend answered in Swift: every call is a method name, JSON parameters and
/// optional bytes, and every answer JSON plus named byte ranges of one payload. A host only moves
/// messages; what they mean lives here.
public final class HostService {
    public struct Answer {
        public var json: Data
        public var payload: [UInt8]
    }

    public unowned let engine: HostEngine
    private let lock = NSLock()
    private var images: [Int: HostImage] = [:]
    /// Recently active disk-backed document handles (LRU order, newest last). Idle handles beyond
    /// `residentImageLimit` purge their pixel arrays transparently and reload on demand, keeping
    /// multi-roll memory usage strictly bounded (~210 MB instead of 10+ GB).
    private var residentHandles: [Int] = []
    private static let residentImageLimit = (count: 2, bytes: 140 << 20)
    /// The files photographs and movies were opened from in place. Edits never touch them, and
    /// no export may be written over one (`refuseOriginal`).
    private var sourceFiles: [Int: URL] = [:]
    private var nextHandle = 1
    /// `photo` is where the photograph stands in a framed picture; nil is all of it.
    private typealias DevelopedCacheEntry = (key: String, width: Int, height: Int,
                                             format: HostSurfaceFormat, pixels: [UInt8],
                                             photo: PrintFramePlacement.Rect?)
    /// The last develop, kept so panning a zoomed picture only cuts new tiles from it: 8-bit
    /// Display P3, or extended-linear half floats when it was developed for an EDR layer.
    private var developed: DevelopedCacheEntry?
    /// Per-engine cache so side-by-side Halide vs Vogel comparison hits both caches when panning.
    private var developedByEngine: [HostRenderEngine: DevelopedCacheEntry] = [:]
    /// Cached extended-linear Display P3 master for instantaneous HDR overlay / Preview SDR /
    /// live EDR headroom re-compositing and GPU 384-bin Lightroom histogram measurement.
    struct LinearMasterCacheEntry {
        var key: String
        var width: Int
        var height: Int
        var hdrLinear: [Float]
        /// Where the photograph stands in a framed picture; nil is all of it.
        var photo: PrintFramePlacement.Rect?
        var hdrActive: Bool
        var targetHeadroomStops: Float
        var sdrRollOff: Float
        var sdrTrimEV: Float
        var engine: HostRenderEngine
    }
    var lastLinearMaster: LinearMasterCacheEntry?
    /// Cached Vogel Auto PrintTone equivalent `(dMin, dMax)` density window per `developKey`.
    private var autoDensityWindowByKey: [String: (dMin: Double, dMax: Double)] = [:]
    /// Latest Auto equivalent `(dMin, dMax)` per document handle for live negative tone curves.
    private var autoDensityWindowByHandle: [Int: (dMin: Float, dMax: Float)] = [:]
    /// The undeveloped pictures last delivered, least recently used first: the settled preview,
    /// a moving edit's drafts and the detail view each keep theirs.
    private var originals: [(key: String, width: Int, height: Int, pixels: [UInt8])] = []
    /// Where the host draws the photograph itself, when it does (`HostPresentation.swift`).
    public var presenter: HostPresenter?
    /// The undeveloped frame each layer last showed, so it is presented again only when it
    /// changes.
    private var presentedOriginals: [String: (key: String, id: UInt64)] = [:]
    /// Last negative noise parameters seen per document handle, so interactive `draft` drags of
    /// non-noise controls (curve, Dmin/Dmax, EV, balance) skip the 5-octave density bilateral pass
    /// for 120fps responsiveness while keeping full live denoise when dragging noise sliders.
    private var lastNoiseByHandle: [Int: (Float, Float, Float, Float)] = [:]
    /// Movie uploads in progress (`HostService+Video.swift`).
    let videos = HostVideoLibrary()
    /// Scans open in a negative-scan session (`HostService+NegativeScan.swift`); tests keep their
    /// light frames apart.
    var negativeScans = HostNegativeScans(lights: HostNegativeLightFrames(
        directory: HostNegativeLightFrames.defaultDirectory))

    /// The camera a scan session has connected (`HostCameras.swift`).
    let cameras = HostCameras(tether: HostPlatform.current.cameras)

    /// Dedicated real-time negative-to-positive converter for tethered live-view frames
    /// (`HostLiveNegative.swift`), isolated from editor renders on its own Vogel Metal queue.
    let liveNegative = HostLiveNegative()

    /// Where Copy Photo puts the picture, when the platform has a clipboard; tests use a private
    /// one.
    var clipboard: HostClipboard? = HostPlatform.current.clipboard
    /// Installs the plug-ins for other editors, when the platform has them; tests install into a
    /// temporary directory.
    var plugins: HostPluginInstaller? = HostPlatform.current.plugins
    /// What this person has chosen before, for Choose Film Per Photo; tests use their own file.
    var filmPreferences = HostFilmPreferences(file: HostFilmPreferences.defaultFile)
    /// Check for Updates (`HostUpdates.swift`), where the platform has a release channel.
    lazy var updates: HostUpdates? = {
        guard let channel = HostPlatform.current.updates,
              let digest = HostPlatform.current.fileDigest else { return nil }
        return HostUpdates(channel: channel, digest: digest)
    }()

    public init(engine: HostEngine) {
        self.engine = engine
    }

    /// Whether every call's duration goes to stderr, as `FOTUFILM_HOST_TIMINGS` asks.
    static let logsTimings = ProcessInfo.processInfo.environment["FOTUFILM_HOST_TIMINGS"] != nil

    public func call(_ method: String, params: Data, payload: UnsafeRawBufferPointer?) throws -> Answer {
        let parameters = (try? JSONSerialization.jsonObject(with: params)) as? [String: Any] ?? [:]
        let started = DispatchTime.now().uptimeNanoseconds
        defer {
            if Self.logsTimings {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
                let detail = ["maxEdge", "previewQuality", "stage", "present"]
                    .compactMap { key in parameters[key].map { "\(key)=\($0)" } }
                    .joined(separator: " ")
                FileHandle.standardError.write(Data(String(
                    format: "fotufilm call %@ %.1f ms %@\n", method, ms, detail).utf8))
            }
        }
        switch method {
        case "prepare":
            defer { engine.warmUp() }
            return try answer(["stocks": engine.stockIDs, "backend": engine.backendName,
                               "renderEngine": engine.renderEngine.rawValue,
                               "catalogue": try catalogue()])
        case "setRenderEngine":
            guard let id = parameters["engine"] as? String, !id.isEmpty else {
                throw HostEngine.Failure(description: "setRenderEngine requires an 'engine' identifier ('halide' or 'vogel').")
            }
            let result = try engine.setRenderEngine(id)
            lock.lock()
            developed = nil
            developedByEngine.removeAll()
            lastLinearMaster = nil
            lock.unlock()
            return try answer(result)
        case "import":
            guard let payload, payload.count > 0 else {
                throw HostEngine.Failure(description: "The photograph's bytes did not arrive.")
            }
            return try importImage(name: parameters["name"] as? String ?? "photo",
                                   bytes: payload,
                                   negative: parameters["negative"] as? Bool == true)
        case "importPath":
            // A file the host chose (open panel, Finder, a drop): read in place, so its bytes
            // never cross the bridge.
            guard let path = parameters["path"] as? String, !path.isEmpty else {
                throw HostEngine.Failure(description: "No file was named.")
            }
            guard FileManager.default.isReadableFile(atPath: path) else {
                throw HostEngine.Failure(
                    description: "\(URL(fileURLWithPath: path).lastPathComponent) cannot be read.")
            }
            let url = URL(fileURLWithPath: path)
            let negative = parameters["negative"] as? Bool == true
            let isMovie = !negative && HostPlatform.current.videoSource?.isMovie(url) == true
            var opened = negative ? try importNegative(url, proxyEdge: parameters["proxyEdge"] as? Int)
                : isMovie
                ? try importMovie(at: url, owned: false,
                                  playback: parameters["playback"] as? Bool == true)
                : try imported({
                    let image = try HostImage.openPhotograph(url)
                    // A camera RAW read in place can be exported as itself.
                    if image.isRAW { image.originalFile = url }
                    return image
                }())
            if var body = try JSONSerialization.jsonObject(with: opened.json) as? [String: Any] {
                if let handle = body["handle"] as? Int {
                    lock.lock()
                    sourceFiles[handle] = url
                    lock.unlock()
                }
                // What the editor keeps this file's last edit under.
                if let identity = HostFileIdentity.identity(of: url, isMovie: isMovie) {
                    body["identity"] = identity
                    opened.json = try JSONSerialization.data(withJSONObject: body)
                }
            }
            return opened
        case "exportOriginal":
            return try answer(exportOriginal(parameters))
        case "cancelBackground":
            engine.cancelBackground()
            return try answer([:])
        case "thumbnail":
            return try thumbnail(parameters, payload: payload)
        case "photoInfo":
            return try photoInfo(parameters)
        case "fileReach":
            return try fileReach(parameters)
        case "release":
            if let handle = parameters["handle"] as? Int {
                let prefix = "\(handle)|"
                lock.lock()
                images[handle] = nil
                sourceFiles[handle] = nil
                residentHandles.removeAll { $0 == handle }
                lastNoiseByHandle[handle] = nil
                autoDensityWindowByHandle[handle] = nil
                let isEmpty = images.isEmpty
                lock.unlock()
                scenes.removeAll { $0.image.object == nil }
                originals.removeAll { $0.key.hasPrefix(prefix) }
                if developed?.key.hasPrefix(prefix) == true { developed = nil }
                developedByEngine = developedByEngine.filter { !$0.value.key.hasPrefix(prefix) }
                if lastLinearMaster?.key.hasPrefix(prefix) == true { lastLinearMaster = nil }
                trimPortraits(all: isEmpty)
                if isEmpty {
                    scenes.removeAll(keepingCapacity: false)
                    originals.removeAll(keepingCapacity: false)
                    developed = nil
                    developedByEngine.removeAll()
                    lastLinearMaster = nil
                    autoDensityWindowByKey.removeAll()
                    presentedOriginals.removeAll()
                    engine.trimMemory()
                }
            }
            videos.release(parameters["handle"])
            negativeScans.release(parameters["handle"])
            return try answer([:])
        case "render":
            return try render(params)
        case "presentedImage":
            return try presentedImage()
        case "portraitPoint", "depthModels", "installDepthModel", "cancelDepthModel", "removeDepthModel":
            return try portrait(method, parameters)
        case "hdrHistogram":
            return try hdrHistogram(parameters)
        case "beginVideo", "appendVideo", "importVideo", "exportVideo":
            return try video(method, params: params, payload: payload, progress: nil)
        case "lensPlan":
            let image = try self.image(parameters["handle"])
            let lens = try JSONDecoder().decode(
                SceneGeometry.Lens.self,
                from: JSONSerialization.data(withJSONObject: parameters["lens"] ?? [:]))
            return Answer(json: try JSONEncoder().encode(lensPlan(image, lens)), payload: [])
        case let method where Self.negativeScanMethods.contains(method):
            return try negativeScan(method, parameters: parameters, payload: payload)
        case let method where Self.liveNegativeMethods.contains(method):
            return try liveNegativeCall(method, parameters: parameters, payload: payload)
        case let method where Self.cameraMethods.contains(method):
            return try camera(method, parameters: parameters)
        case "stages":
            return try answer(value: stages(parameters))
        case "printFrame":
            return Answer(json: try HostFrames.answer(parameters), payload: [])
        case "autoAdjust":
            return try answer(autoAdjust(params))
        case "autoCrop":
            return try answer(autoCrop(parameters))
        case "autoPrintExposure":
            return try answer(autoPrintExposure(params))
        case "balancePrintNeutral":
            return try answer(balancePrintNeutral(parameters))
        case "sampleScene":
            return try answer(value: sampleScene(parameters))
        case "toneCurve":
            return try answer(value: toneCurve(parameters))
        case "export":
            return try answer(HostActivity.during("Exporting a photograph") {
                try export(params, parameters: parameters)
            })
        case "exportOptions":
            return try answer(exportOptions(parameters))
        case "exportBatch":
            return try answer(exportBatch(parameters, progress: { _ in }))
        case "mergeTrichromatic":
            return try answer(mergeTrichromatic(parameters, progress: { _ in }))
        case "fileIdentities":
            return try answer(fileIdentities(parameters))
        case "suggestFilm":
            return try answer(suggestFilm(parameters))
        case "recordFilmChoice":
            guard let photoID = parameters["photoID"] as? String,
                  let film = parameters["film"] as? String else {
                throw HostEngine.Failure(description: "A film choice needs a photograph and a film.")
            }
            filmPreferences.record(photoID: photoID, chosenFilmID: film)
            return try answer(["observations": filmPreferences.observationCount])
        case "forgetFilmChoices":
            filmPreferences.forget()
            return try answer([:])
        case "filmChoices":
            // How many choices it has learned from: nothing to forget greys Forget out.
            return try answer(["observations": filmPreferences.observationCount])
        case "copyImage":
            return try answer(copyImage(parameters))
        case "plugins", "installPlugin", "revealPlugin":
            return try plugin(method, parameters)
        case "lensCatalogue":
            return try answer(value: lensProfiles.listing())
        case "importLensCatalogue":
            guard let profiles = parameters["profiles"] as? [Any], let url = lensProfiles.importedURL else {
                throw HostEngine.Failure(description: "Choose a Fotufilm lens-profile JSON catalogue.")
            }
            let data = try JSONSerialization.data(withJSONObject: profiles)
            let catalogue = try LensCatalogue.load(from: data)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return try answer(value: catalogue.profiles.count)
        case "updateCheck", "updateStatus", "updateInstall", "updateCancel", "updateNotes",
             "updateQuitAndInstall", "updateQuitCancelled":
            guard let updates else {
                throw HostEngine.Failure(description: "This host cannot check for updates.")
            }
            switch method {
            case "updateCheck": updates.check(prereleases: parameters["prereleases"] as? Bool ?? false)
            case "updateInstall": try updates.install()
            case "updateQuitAndInstall": try updates.installAfterQuit()
            case "updateQuitCancelled": updates.quitCancelled()
            case "updateCancel": updates.cancel()
            case "updateNotes": try updates.openNotes()
            default: break
            }
            return try answer(updates.status())
        case "filmPacks", "importFilmPack", "removeFilmPack":
            return try filmPacks(method, parameters: parameters, payload: payload)
        case "removeLensCatalogue":
            if let url = lensProfiles.importedURL { try? FileManager.default.removeItem(at: url) }
            return try answer(value: NSNull())
        default:
            throw HostEngine.Failure(description: "\(method) is not available in this host yet.")
        }
    }

    private var catalogueEntries: [[String: Any]]?

    /// The installed films changed (a film pack added or removed): the engine reloads them, and
    /// the library and the last develop are built again from what is there now.
    func filmsChanged() {
        engine.reloadFilms()
        catalogueEntries = nil
        developed = nil
        developedByEngine.removeAll()
    }

    /// The film library, built once: the screen conversions solve their meter tables.
    private func catalogue() throws -> [[String: Any]] {
        if let catalogueEntries { return catalogueEntries }
        let entries = try WebStockCatalogue.entries()
        catalogueEntries = entries
        return entries
    }

    // MARK: Images

    func image(_ handle: Any?) throws -> HostImage {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = handle as? Int, let image = images[handle] else {
            throw HostEngine.Failure(description: "That photograph is no longer open.")
        }
        return image
    }

    private func importImage(name: String, bytes: UnsafeRawBufferPointer,
                             negative: Bool) throws -> Answer {
        // The decoders read files, and RAW decoding wants the extension as its hint.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-import", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(
            UUID().uuidString + "." + URL(fileURLWithPath: name).pathExtension)
        let data = Data(bytes: bytes.baseAddress!, count: bytes.count)
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try negative ? importNegative(file) : imported(HostImage.openPhotograph(file))
    }

    /// Export Original: the camera RAW file itself, copied where the save panel chose. No edit
    /// and no size applies, as in the Mac app.
    private func exportOriginal(_ parameters: [String: Any]) throws -> [String: Any] {
        let image = try self.image(parameters["handle"])
        guard let source = image.originalFile else {
            throw HostEngine.Failure(description: "Export Original needs a camera RAW opened from a file.")
        }
        guard let path = parameters["path"] as? String, !path.isEmpty else {
            throw HostEngine.Failure(description: "No destination was chosen.")
        }
        let destination = URL(fileURLWithPath: path)
        // Saved onto itself, the original is already there.
        if !Self.sameFile(destination, source) {
            try refuseOriginal(destination)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.copyItem(at: source, to: destination)
        }
        return ["filename": destination.lastPathComponent, "path": destination.path]
    }

    /// Edits are non-destructive: an export chosen over a file a photograph or movie was opened
    /// from is refused before anything is written, however the path names it (case, links).
    func refuseOriginal(_ destination: URL) throws {
        lock.lock()
        let opened = Array(sourceFiles.values)
        lock.unlock()
        if opened.contains(where: { Self.sameFile(destination, $0) }) {
            throw HostEngine.Failure(description:
                "\(destination.lastPathComponent) is an original. Fotufilm never writes over one; "
                + "choose another name or folder.")
        }
    }

    /// Whether two paths name one file: by the file system's identity where both exist.
    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        // A link's own identity is not its file's.
        let a = a.resolvingSymlinksInPath().standardizedFileURL
        let b = b.resolvingSymlinksInPath().standardizedFileURL
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        if let x = try? a.resourceValues(forKeys: key).fileResourceIdentifier,
           let y = try? b.resourceValues(forKeys: key).fileResourceIdentifier {
            return x.isEqual(y)
        }
        return a.path == b.path
    }

    /// Keeps a decoded photograph under a new handle and describes it to the editor.
    private func imported(_ image: HostImage) throws -> Answer {
        var descriptor = image.descriptor
        descriptor["handle"] = register(image)
        return try answer(descriptor, images: ["preview": previewPNG(image)])
    }

    /// Opens a lease on a photograph the host already holds; the editor releases it.
    @discardableResult
    public func register(_ image: HostImage) -> Int {
        lock.lock()
        let handle = nextHandle
        nextHandle += 1
        images[handle] = image
        lock.unlock()
        if image.reloadWorking != nil {
            touchResident(handle)
        }
        return handle
    }

    /// Marks `handle` as most recently used and purges pixel arrays of older idle disk-backed
    /// handles once the resident budget is exceeded.
    private func touchResident(_ handle: Int) {
        var toPurge: [(handle: Int, image: HostImage)] = []
        lock.lock()
        guard let current = images[handle], current.reloadWorking != nil else {
            lock.unlock()
            return
        }
        residentHandles.removeAll { $0 == handle || images[$0] == nil }
        residentHandles.append(handle)
        while residentHandles.count > Self.residentImageLimit.count
            || (residentHandles.count > 1 && residentHandles.reduce(0) {
                $0 + (images[$1]?.residentBytes ?? 0)
            } > Self.residentImageLimit.bytes) {
            let victim = residentHandles.removeFirst()
            if victim != handle, let img = images[victim] {
                toPurge.append((victim, img))
            }
        }
        lock.unlock()
        for victim in toPurge {
            if let scan = negativeScans.scan(victim.handle) {
                scan.purgeHeavyImages()
            } else {
                victim.image.purgeResidentPixels()
            }
        }
    }

    /// The photograph as decoded, bounded for the library and the strip. A camera RAW is shown at
    /// Camera Brightness with smooth highlight roll-off so newly imported RAWs match the camera
    /// rather than flashing dark before the first develop.
    func previewPNG(_ image: HostImage) -> [UInt8] {
        let size = image.renderSize(maxEdge: 512)
        var scene = image.scene(width: size.width, height: size.height)
        let rollOff: Bool
        if let stops = image.cameraBrightnessEV {
            if stops != 0 {
                let gain = exp2(stops)
                for index in stride(from: 0, to: scene.count, by: 4) {
                    scene[index] *= gain
                    scene[index + 1] *= gain
                    scene[index + 2] *= gain
                }
            }
            rollOff = true
        } else {
            rollOff = false
        }
        let pixels = image.display(scene, width: size.width, height: size.height,
                                   rollOffHighlights: rollOff)
        return pixels.withUnsafeBytes {
            StoredPNG.encode($0.baseAddress!, width: size.width, height: size.height,
                             rowBytes: size.width * 4)
        }
    }

    // MARK: Rendering

    struct RenderRequest: Decodable {
        struct Viewport: Decodable {
            struct Region: Decodable { var x, y, width, height: Int }
            var width: Int
            var height: Int
            var region: Region
        }
        /// Nil when the photograph is named another way: a batch export's file.
        var handle: Int?
        var maxEdge: Int?
        var cropMode: Bool?
        var renderEngine: String?
        var viewport: Viewport?
        /// A moving edit's preview, soon replaced.
        var draft: Bool?
        /// Shows the distances portrait mode reads instead of the picture.
        var portraitDepth: Bool?
        /// The colours it shows them in, one of the catalogue's `depthColors`; nil is the first.
        var portraitDepthColors: String?
        var edit: SceneGeometry
    }

    /// A render request resolved against its photograph: the geometry, the sizes it delivers at,
    /// and the edit as the engine reads it.
    struct Prepared {
        var request: RenderRequest
        var edit: WebNativeEdit
        var image: HostImage
        var geometry: SceneGeometry
        var maxEdge: Int?
        var sizes: (frame: (Int, Int), output: (Int, Int))
        /// The photograph a portrait is taken of, in whose unit points its focus is kept, where
        /// `image` is the portrait or its distances.
        var portraitOf: HostImage?
        var showsDepth = false
        /// A scanned negative's measurement for its roll (`readNegative`): its clear film and its
        /// own densest end, nil for a photograph.
        var negativeMeasure: [String: Any]?
        /// A scanned negative's exposed picture gate projected into normalized `[0, 1] × [0, 1]`
        /// output coordinates when an outer frame (holder/rebate) is visible, nil otherwise.
        var negativePictureQuadInOutput: [SIMD2<Float>]?

        /// The edit with what the photograph and its framing decide, as the Mac app's develop
        /// reads them off the scene (`FilmRender.develop`): a gauge nobody picked follows the
        /// frame the camera exposed (`EditState.resolvedFormat(sensor:)`), and a crop is an
        /// enlargement of the film it keeps.
        func developing(_ decoded: WebNativeEdit) -> WebNativeEdit {
            var edit = decoded.following(image.sensorFrame)
            edit.frameCoverage = geometry.frameCoverage(width: image.width, height: image.height)
            return edit
        }

        /// A render request's body read again after the host changed it (a print frame's
        /// settings), developed on this photograph and framing.
        func edit(_ body: [String: Any]) throws -> WebNativeEdit {
            var next = developing(try JSONDecoder().decode(WebNativeEdit.self,
                                                from: JSONSerialization.data(withJSONObject: body)))
            next.negativeReading = edit.negativeReading
            next.pictureAreaInCrop = edit.pictureAreaInCrop
            return next
        }
    }

    /// `image` stands in for the request's handle: a photograph the call opened itself.
    /// A negative — the handle's, or `negative` for a scan the call opened itself — reads its
    /// scan (`readNegative`) unless `readsNegative` is false, for a call that looks at the scan.
    /// `finished` is a picture to keep, for which a portrait takes its time.
    func prepare(_ params: Data, image source: HostImage? = nil,
                 negative: HostNegativeScan? = nil, readsNegative: Bool = true,
                 finished: Bool = false) throws -> Prepared {
        let request: RenderRequest, decoded: WebNativeEdit
        do {
            request = try JSONDecoder().decode(RenderRequest.self, from: params)
            decoded = try JSONDecoder().decode(WebNativeEdit.self, from: params)
        } catch {
            throw HostEngine.Failure(description: "Unreadable render request: \(error)")
        }
        let opened = try source ?? self.image(request.handle)
        if source == nil, let handle = request.handle {
            touchResident(handle)
        }
        // RAW Corrections off develops the capture as the sensor recorded it.
        var image = request.edit.rawCorrections ? opened : try opened.uncorrected() ?? opened
        image.video?.select(params)
        var portraitOf: HostImage?, showsDepth = false
        if let portrait = request.edit.portrait, image.video == nil, decoded.edit.negative == nil,
           finished || canTake(portrait) {
            portraitOf = image
            showsDepth = request.portraitDepth == true
            image = try takePortrait(image, portrait, turns: request.edit.rotation, depth: showsDepth,
                                     colors: request.portraitDepthColors,
                                     draft: request.draft == true, finished: finished)
        }
        var geometry = (request.cropMode == true ? request.edit.uncropped() : request.edit)
            .snapped(width: image.width, height: image.height)
        if decoded.edit.negative != nil { geometry.cameraBrightness = false }
        // A viewport asks for part of a larger virtual picture: develop the whole frame at that
        // size, bounded by the photograph's own pixels, and cut the region out of it.
        var maxEdge = request.maxEdge
        let full = geometry.sizes(width: image.width, height: image.height, maxEdge: nil)
        if let viewport = request.viewport {
            // Mobile working copies stay within their working edge; desktop working copies decode
            // full resolution on demand when zoomed in past `workingLongEdge`.
            let zoomCeiling = image.allowsFullZoom ? Int.max : (image.workingLongEdge ?? .max)
            maxEdge = min(max(viewport.width, viewport.height), zoomCeiling)
        }
        // A limit at or past the picture's own size is no limit, and keys the same develop.
        if let limit = maxEdge, limit <= 0 || limit >= max(full.output.0, full.output.1) { maxEdge = nil }
        let sizes = geometry.sizes(width: image.width, height: image.height, maxEdge: maxEdge)
        var prepared = Prepared(request: request, edit: decoded, image: image, geometry: geometry,
                                maxEdge: maxEdge, sizes: sizes)
        (prepared.portraitOf, prepared.showsDepth) = (portraitOf, showsDepth)
        prepared.edit = prepared.developing(decoded)
        if let scan = negative ?? (source == nil ? negativeScans.scan(request.handle) : nil) {
            let evened = decoded.edit.negative?.lightFrame.flatMap(scan.lightFrame) != nil
            prepared.geometry.lens?.evened = evened
            prepared.request.edit.lens?.evened = evened
            if readsNegative {
                let engineOverride = request.renderEngine.flatMap { $0.isEmpty ? nil : HostRenderEngine(rawValue: $0) }
                try readNegative(&prepared, scan: scan, engineOverride: engineOverride)
            } else {
                prepared.image = try scan.image(
                    light: decoded.edit.negative?.lightFrame,
                    encoding: decoded.edit.negative?.scanEncoding)
                if decoded.edit.negative?.filmLens != nil {
                    // What is pointed at is what prints: against the clear film picked, or the
                    // scan's own until then.
                    let lens = try scanLens(prepared.request.edit.lens, on: prepared.image)
                    let negative = decoded.edit.negative ?? .init()
                    let picked = negative.resolvedBorderAnchor == .backlight ? nil : negative.border
                    prepared.geometry.filmLens = try filmLens(
                        prepared, scan: scan, lens: lens,
                        border: picked ?? (try? scan.estimatedBorder(
                            light: negative.lightFrame, filmBase: negative.readsModel,
                            encoding: negative.scanEncoding, lens: lens)),
                        stock: decoded.edit.stock.flatMap(engine.stock))
                }
            }
        }
        return prepared
    }

    private func render(_ params: Data) throws -> Answer {
        let started = DispatchTime.now().uptimeNanoseconds
        let prepared = try prepare(params)
        let (request, image, geometry) = (prepared.request, prepared.image, prepared.geometry)
        let (maxEdge, sizes) = (prepared.maxEdge, prepared.sizes)
        var (width, height) = sizes.output
        var body = (try? JSONSerialization.jsonObject(with: params)) as? [String: Any] ?? [:]

        // Per-request engine override (`"renderEngine": "halide" | "vogel"`) passed explicitly
        // down to HostEngine without mutating global selectedRenderEngine (W9).
        var engineOverride: HostRenderEngine? = nil
        if let requestedEngine = body["renderEngine"] as? String, !requestedEngine.isEmpty {
            guard let parsed = HostRenderEngine(rawValue: requestedEngine) else {
                throw HostEngine.Failure(description: "Unknown render engine '\(requestedEngine)'. Expected 'halide' or 'vogel'.")
            }
            engineOverride = parsed
        }
        let activeEngine = engineOverride ?? engine.renderEngine

        // A frame surrounds the whole picture, never a tile of it, and changes how it develops.
        let plan = request.viewport == nil && !prepared.showsDepth
            ? try (body["printFrame"] as? [String: Any]).flatMap {
                try HostFrames.plan($0, width: width, height: height)
            }
            : nil
        // A film border shows the part of the photograph its aperture fills, and the rest of
        // the render is of that part.
        let crop = plan?.crop
        if let crop {
            HostFrames.cropped(&body, to: crop, width: width, height: height)
            (width, height) = (Int(crop.width), Int(crop.height))
        }
        var edit = prepared.edit
        if let plan {
            HostFrames.settings(&body, for: plan)
            edit = try prepared.edit(body)
        }

        // A request that names a layer is shown by the host's compositor, in extended range when
        // the film delivers light above display white and the display has room for it.
        let presentation = presenter.flatMap { presenter in
            HostPresentation.Request(body).map { (presenter: presenter, request: $0) }
        }
        let inspect = HostHdrInspect(body["hdrInspect"] as? [String: Any])
        let hdrSpec = resolvedPrintHDR(for: edit)
        let rawDisplayHeadroom = max(presentation?.presenter.headroom ?? 1.0, 1.0)
        // Quantize live display headroom to 0.05 stops for the cache key so tiny ambient-light jitter
        // never thrashes the preview cache, while keeping the exact headroom ceiling for clamping & metadata.
        let cachedHeadroomStops = (log2(rawDisplayHeadroom) * 20).rounded() / 20
        let displayHeadroomStops = log2(rawDisplayHeadroom)
        let displayHeadroom = rawDisplayHeadroom
        let hdrActive = hdrSpec.deliversHDR && !prepared.showsDepth && body["stage"] as? Int == nil && !hasSelection(body)
        let wantsExtendedSurface = presentation != nil && displayHeadroom > 1.01
            && hdrActive && !inspect.previewSDR
        let ceiling: Float? = wantsExtendedSurface ? displayHeadroom : nil
        // Use the extended-linear + ISO 21496-1 adaptive composite path whenever Print HDR is
        // active (even on an SDR display, so SDR Trim/Roll-Off and overlays match!) OR whenever
        // extended EDR presentation or shadow/highlight clipping overlays are enabled.
        let useHdrCompositePath = !prepared.showsDepth && (body["stage"] as? Int == nil && !hasSelection(body))
            && (wantsExtendedSurface || hdrSpec.enabled || inspect.hasAnyOverlay)

        // Cache keys: `linearKey` omits view-only inspection flags and live display headroom so
        // toggling Preview SDR / HDR Zone Overlay / Clipping Overlays or changing screen brightness
        // re-composites instantaneously without re-developing the film.
        let sceneKey = "\(request.handle ?? 0)|\(ObjectIdentifier(image).hashValue)|\(image.frameKey)|\(maxEdge ?? 0)|\(request.cropMode == true)|\(geometry)"
        func settled() -> Data {
            var keyed = body
            for name in ["viewport", "maxEdge", "handle", "haveOriginal", "present", "pixels", "renderEngine", "original", "hdrInspect"] {
                keyed[name] = nil
            }
            return (try? JSONSerialization.data(withJSONObject: keyed, options: [.sortedKeys])) ?? Data()
        }
        // No two frames of a playing movie are alike, so its request is a key as it is.
        let linearKey = sceneKey + "|" + activeEngine.rawValue + "|"
            + String(decoding: image.pace.realtime ? params : settled(), as: UTF8.self)
        let developKey = linearKey
            + (inspect.hasAnyOverlay ? "|insp \(inspect.cacheKey)" : "")
            + (useHdrCompositePath ? "|edr \(cachedHeadroomStops)" : "")
        let draft = body["draft"] as? Bool == true
        if var reading = edit.negativeReading, let handle = request.handle {
            let curNoise = (reading.calibration.chromaDenoise,
                            reading.calibration.lumaDenoise,
                            reading.calibration.denoiseDetail,
                            reading.calibration.denoiseSize)
            let prevNoise = lastNoiseByHandle[handle]
            lastNoiseByHandle[handle] = curNoise
            if draft, prevNoise.map({ $0 == curNoise }) == true,
               reading.calibration.needsDenoise {
                reading.calibration.chromaDenoise = 0
                reading.calibration.lumaDenoise = 0
                edit.negativeReading = reading
            }
        }
        let strip = plan.flatMap { HostFrames.strip($0, width: width, height: height) }
        // A framed original composites the undeveloped photograph inside the finished frame so
        // borders, developed emulsion strips and markings never shift while comparing.
        let frameKey = (plan != nil ? "\(developKey)|framed" : sceneKey)
            + (crop.map { "|crop \($0)" } ?? "")
            + (draft ? "|draft" : "")

        // Made only when something below needs it: a played frame may need no light at all.
        var framedScene: [Float]?
        func scene() throws -> [Float] {
            if let framedScene { return framedScene }
            var made = try sceneFor(image, geometry: geometry, sizes: sizes, draft: draft)
            if let crop { made = PrintFramePlacement.cropped(made, width: sizes.output.0, to: crop) }
            framedScene = made
            return made
        }
        var renderMilliseconds = 0.0
        // A playing movie's frame the film takes as decoded — nothing cut, turned, selected or
        // framed, in standard range — develops from the decoder's codes in one pass, as the Mac
        // app plays a movie. Its original is those codes, kept only while the page may show it:
        // like the Mac app, a movie played without the comparison leaves its original alone.
        let showsOriginal = body["original"] as? Bool != false
        var withoutOriginal = !showsOriginal
        // A page without a compositor is sent the same frame; only Vogel develops one from its codes.
        let plays = developedByEngine[activeEngine]?.key != developKey && image.pace.realtime
            && (presentation != nil || activeEngine == .vogel) && plan == nil && body["stage"] as? Int == nil && !hasSelection(body)
            && request.cropMode != true
        // A frame shown in extended range goes through the compositor's tone on the GPU. Its overlays,
        // and Print HDR over no film, are the compositor's alone.
        let composites = useHdrCompositePath && !inspect.hasAnyOverlay
            && !(hdrSpec.enabled && edit.edit.stock == nil)
        let tone = !composites ? nil : HostMovieTone(
            key: "\(hdrSpec.headroom)|\(displayHeadroomStops)|\(hdrSpec.sdrRollOff)|\(hdrSpec.sdrTrimEV)|\(hdrActive)|\(inspect.previewSDR)",
            extended: wantsExtendedSurface,
            tone: HostHdrComposite.Tone(
                targetHeadroomStops: hdrSpec.headroom, displayHeadroomStops: displayHeadroomStops,
                sdrRollOff: hdrSpec.sdrRollOff, sdrTrimEV: hdrSpec.sdrTrimEV,
                hdr: hdrActive && !inspect.previewSDR).callAsFunction)
        // First from the decoder's own planes, where it has them and the GPU can read them: turned,
        // straightened, cut and resized there too.
        if plays, composites || !useHdrCompositePath, edit.edit.negative == nil,
           let map = geometry.affine(width: image.width, height: image.height),
           let planes = image.video?.planes() {
            let developStart = DispatchTime.now().uptimeNanoseconds
            let movie = HostMovieFrame(planes, u: map.u, v: map.v)
            func develop(undeveloped: Bool) throws -> [UInt8]? {
                try engine.developMovie(movie, width: width, height: height,
                                        contentHeadroom: image.contentHeadroom, edit: edit,
                                        frameIndex: image.pace.frameIndex, undeveloped: undeveloped,
                                        tone: undeveloped ? nil : tone,
                                        engineOverride: engineOverride)
            }
            if let frame = try develop(undeveloped: false) {
                renderMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - developStart) / 1e6
                let entry: DevelopedCacheEntry = (
                    developKey, width, height, tone?.extended == true ? .rgba16FloatExtendedLinearP3 : .rgba8DisplayP3, frame, nil)
                developed = entry
                developedByEngine[activeEngine] = entry
                if showsOriginal, !originals.contains(where: { $0.key == frameKey }),
                   let original = try develop(undeveloped: true) {
                    remember(original: (frameKey, width, height, original))
                }
                withoutOriginal = !showsOriginal
            }
        }
        if plays, !useHdrCompositePath, developedByEngine[activeEngine]?.key != developKey, geometry.isIdentity, sizes.frame == sizes.output,
           let codes = image.video?.displayCodes(width: width, height: height) {
            let developStart = DispatchTime.now().uptimeNanoseconds
            let kept = originals.contains(where: { $0.key == frameKey })
            if let frame = try engine.developDisplay8(
                codes, width: width, height: height, contentHeadroom: image.contentHeadroom,
                edit: edit, frameIndex: image.pace.frameIndex, keepsCodes: showsOriginal && !kept,
                engineOverride: engineOverride) {
                renderMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - developStart) / 1e6
                let entry: DevelopedCacheEntry = (developKey, width, height, .rgba8DisplayP3, frame.developed, nil)
                developed = entry
                developedByEngine[activeEngine] = entry
                if let original = frame.original {
                    remember(original: (frameKey, width, height, original))
                }
                withoutOriginal = !showsOriginal
            }
        }
        var didDevelop = false
        if developedByEngine[activeEngine]?.key != developKey {
            didDevelop = true
            let developStart = DispatchTime.now().uptimeNanoseconds
            var format = HostSurfaceFormat.rgba8DisplayP3
            var frame: (pixels: [UInt8], width: Int, height: Int)
            var photo: PrintFramePlacement.Rect?
            if useHdrCompositePath {
                // Fast path: reuse cached extended-linear master when only overlays or screen EDR changed!
                let master: LinearMasterCacheEntry
                if let cached = lastLinearMaster, cached.key == linearKey {
                    master = cached
                } else {
                    let scene = try scene()
                    var developedEdge: UnexposedEdge.Margins?
                    var linear: [Float]
                    var devW = width, devH = height
                    var scanSceneForClamp: [Float]? = edit.negativeReading != nil ? scene : nil
                    if plan != nil, let strip {
                        let extendedScene = UnexposedEdge.extended(scene, width: width, height: height, margins: strip)
                        let edge = try engine.unexposedEdge(scene, width: width, height: height, margins: strip,
                                                            edit: edit, contentHeadroom: image.contentHeadroom)
                        devW = width + strip.left + strip.right
                        devH = height + strip.top + strip.bottom
                        linear = try developLinear(extendedScene, width: devW, height: devH,
                                                   image: image, edit: edit, unexposedEdge: edge,
                                                   engineOverride: engineOverride)
                        developedEdge = strip
                        scanSceneForClamp = edit.negativeReading != nil ? extendedScene : nil
                    } else {
                        linear = try developLinear(scene, width: width, height: height,
                                                   image: image, edit: edit,
                                                   engineOverride: engineOverride)
                    }
                    // For Halide or No Film, apply CPU-parity Stage 2 Print HDR delivery so sliders match Vogel.
                    if hdrSpec.enabled && (activeEngine != .vogel || edit.edit.stock == nil) {
                        let isBoundedPrint: Bool = {
                            guard let stock = engine.stock(edit.edit.stock),
                                  let opts = try? engine.options(edit, stock: stock, contentHeadroom: image.contentHeadroom) else {
                                return false
                            }
                            let p = opts.paper(for: stock)
                            return !p.supportsHDRDelivery(for: stock)
                                || p.levelsPositive(for: stock, digitalReference: opts.digitalReference)
                        }()
                        HDRFilmicDelivery.applyPrintHDR(
                            linearDisplayP3: &linear, width: devW, height: devH,
                            headroomStops: hdrSpec.headroom,
                            shoulder: hdrSpec.shoulder,
                            specularExpansion: hdrSpec.specularExpansion,
                            highlightChroma: hdrSpec.highlightChroma,
                            extendBoundedPrint: isBoundedPrint)
                    } else if !hdrSpec.enabled && edit.edit.stock == nil && edit.edit.negative == nil
                                && geometry.cameraBrightness && image.cameraBrightnessEV != nil {
                        ColorScience.applyCameraHighlightRollOff(&linear, pixelCount: devW * devH)
                    }
                    // Keep the outer frame of an inverted negative (holder, bevel, rebate, edge printing)
                    // strictly anchored at SDR (<= 1.0) while preserving full HDR inside the photograph.
                    if edit.edit.negative != nil {
                        Self.clampNegativeOuterFrameIfNeeded(
                            linearDisplayP3: &linear,
                            width: devW, height: devH,
                            quadInOutput: prepared.negativePictureQuadInOutput,
                            fullOutputSize: sizes.output,
                            frameCrop: crop,
                            stripMargins: developedEdge,
                            scanScene: scanSceneForClamp,
                            calibration: edit.negativeReading?.calibration
                        )
                    }
                    var finalLinear = linear
                    var finalW = devW, finalH = devH
                    if let plan, let framed = HostFrames.frameExtendedLinear(
                        linear, width: devW, height: devH, plan: plan, edge: developedEdge) {
                        finalLinear = framed.pixels
                        finalW = framed.width
                        finalH = framed.height
                        photo = HostFrames.photo(width: width, height: height, in: plan, edge: developedEdge)
                    }
                    master = LinearMasterCacheEntry(
                        key: linearKey, width: finalW, height: finalH,
                        hdrLinear: finalLinear, photo: photo, hdrActive: hdrActive,
                        targetHeadroomStops: hdrSpec.headroom,
                        sdrRollOff: hdrSpec.sdrRollOff, sdrTrimEV: hdrSpec.sdrTrimEV,
                        engine: activeEngine
                    )
                    lastLinearMaster = master
                }
                let composited = HostHdrComposite.composite(
                    hdrLinear: master.hdrLinear, sdrLinear: nil,
                    width: master.width, height: master.height,
                    targetHeadroomStops: master.targetHeadroomStops,
                    displayHeadroomStops: displayHeadroomStops,
                    sdrRollOff: master.sdrRollOff, sdrTrimEV: master.sdrTrimEV,
                    inspect: inspect, extended: wantsExtendedSurface, hdrActive: master.hdrActive
                )
                format = wantsExtendedSurface ? .rgba16FloatExtendedLinearP3 : .rgba8DisplayP3
                frame = (composited, master.width, master.height)
                photo = master.photo
            } else {
                let scene = try scene()
                var pixels = [UInt8](repeating: 0, count: width * height * 4)
                var developedEdge: UnexposedEdge.Margins?
                let cameraRollOff = geometry.cameraBrightness && image.cameraBrightnessEV != nil
                    && edit.edit.stock == nil && edit.edit.negative == nil
                if prepared.showsDepth {
                    pixels = image.display(scene, width: width, height: height)
                } else if let stage = body["stage"] as? Int {
                    pixels = try developStage(stage, difference: body["difference"] as? Bool ?? false,
                                              scene: scene, width: width, height: height,
                                              image: image, edit: edit, engineOverride: engineOverride)
                } else if plan != nil, let strip {
                    pixels = try developStrip(scene, width: width, height: height, margins: strip,
                                              image: image, edit: edit, body: body,
                                              cropMode: request.cropMode == true,
                                              engineOverride: engineOverride,
                                              cameraHighlightRollOff: cameraRollOff)
                    developedEdge = strip
                } else {
                    pixels = try developSelective(scene, width: width, height: height, image: image,
                                                  edit: edit, body: body,
                                                  cropMode: request.cropMode == true,
                                                  engineOverride: engineOverride,
                                                  cameraHighlightRollOff: cameraRollOff)
                }
                let edge = developedEdge ?? UnexposedEdge.Margins(left: 0, right: 0, top: 0, bottom: 0)
                let (developedWidth, developedHeight) = (width + edge.left + edge.right,
                                                         height + edge.top + edge.bottom)
                frame = (pixels: pixels, width: developedWidth, height: developedHeight)
                if let plan, let framed = HostFrames.frame(pixels, width: developedWidth,
                                                           height: developedHeight, plan: plan,
                                                           edge: developedEdge) {
                    frame = framed
                    photo = HostFrames.photo(width: width, height: height, in: plan, edge: developedEdge)
                }
            }
            renderMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - developStart) / 1e6
            let entry: DevelopedCacheEntry = (developKey, frame.width, frame.height, format, frame.pixels, photo)
            developed = entry
            developedByEngine[activeEngine] = entry
        }
        let originalStart = DispatchTime.now().uptimeNanoseconds
        defer {
            if Self.logsTimings {
                FileHandle.standardError.write(Data(String(
                    format: "fotufilm develop %.1f ms, original %.1f ms\n", renderMilliseconds,
                    Double(DispatchTime.now().uptimeNanoseconds - originalStart) / 1e6).utf8))
            }
        }
        let developedFrame = developedByEngine[activeEngine]!
        developed = developedFrame
        if let index = originals.firstIndex(where: { $0.key == frameKey }) {
            originals.append(originals.remove(at: index))
        } else if !withoutOriginal {
            // Compare Original follows Camera Brightness: when on for a camera RAW, displays the
            // lifted scene with smooth photographic highlight roll-off so Before/After isolates the
            // film and edits rather than jumping a stop darker; when off, shows the sensor level.
            let originalRollOff = geometry.cameraBrightness && image.cameraBrightnessEV != nil
                && edit.edit.negative == nil
            var frame = (pixels: image.display(try scene(), width: width, height: height,
                                               rollOffHighlights: originalRollOff),
                         width: width, height: height)
            if let plan {
                if developedFrame.format == .rgba8DisplayP3,
                   let compared = HostFrames.compare(frame.pixels, width: width, height: height,
                                                     in: developedFrame.pixels,
                                                     framedWidth: developedFrame.width,
                                                     framedHeight: developedFrame.height,
                                                     plan: plan, edge: strip) {
                    frame = compared
                } else if let framed = HostFrames.frame(frame.pixels, width: width, height: height,
                                                        plan: plan) {
                    frame = framed
                }
            }
            remember(original: (frameKey, frame.width, frame.height, frame.pixels))
        }
        // A frame developed for an EDR layer is shown to the page in standard range.
        if presentation == nil, developedFrame.format != .rgba8DisplayP3 {
            throw HostEngine.Failure(description: "The develop is not in standard range.")
        }
        let (frameWidth, frameHeight) = (developedFrame.width, developedFrame.height)

        // The region of the picture to deliver, in developed pixels.
        var region = (x: 0, y: 0, width: frameWidth, height: frameHeight)
        var detailBounds: [Double]? = nil
        if let viewport = request.viewport {
            let sx = Double(width) / Double(viewport.width)
            let sy = Double(height) / Double(viewport.height)
            let x = max(0, min(width - 1, Int((Double(viewport.region.x) * sx).rounded(.down))))
            let y = max(0, min(height - 1, Int((Double(viewport.region.y) * sy).rounded(.down))))
            let right = min(width, Int((Double(viewport.region.x + viewport.region.width) * sx)
                .rounded(.up)))
            let bottom = min(height, Int((Double(viewport.region.y + viewport.region.height) * sy)
                .rounded(.up)))
            region = (x, y, max(1, right - x), max(1, bottom - y))
            detailBounds = [
                Double(region.x) / Double(width),
                Double(region.y) / Double(height),
                Double(region.width) / Double(width),
                Double(region.height) / Double(height),
            ]
        }
        var negativeMeasure = prepared.negativeMeasure
        #if FOTUFILM_VOGEL_ENABLED
        if activeEngine == .vogel,
           edit.edit.negative != nil,
           edit.edit.negative?.hasDensityWindow != true,
           let stock = engine.stock(edit.edit.stock) {
            if didDevelop, let tone = engine.lastVogelScanPrintTone(engineOverride: engineOverride) {
                let win = ApproximateNegativeScan.DensityWindow.equivalentWindow(
                    for: stock,
                    shiftEV: tone.shiftEV,
                    shadowSlope: tone.shadowSlope,
                    keyStops: tone.keyStops,
                    p01Stops: tone.p01Stops,
                    p995Stops: tone.p995Stops)
                let flooredMin = max(Float(0), win.dMin)
                let flooredMax = max(win.dMax, flooredMin + ApproximateNegativeScan.DensityWindow.minimumSpan)
                if autoDensityWindowByKey.count >= 64 { autoDensityWindowByKey.removeAll() }
                autoDensityWindowByKey[developKey] = (Double(flooredMin), Double(flooredMax))
                if let handle = request.handle {
                    autoDensityWindowByHandle[handle] = (flooredMin, flooredMax)
                }
            } else if didDevelop {
                autoDensityWindowByKey.removeValue(forKey: developKey)
                if let handle = request.handle,
                   let diag = negativeMeasure?["diagnostics"] as? [String: Any],
                   let aMin = diag["autoDMin"] as? Double,
                   let aMax = diag["autoDMax"] as? Double {
                    autoDensityWindowByHandle[handle] = (Float(max(0, aMin)), Float(aMax))
                }
            }
            if let autoWin = autoDensityWindowByKey[developKey],
               var measure = negativeMeasure,
               var diag = measure["diagnostics"] as? [String: Any] {
                diag["autoDMin"] = autoWin.dMin
                diag["autoDMax"] = autoWin.dMax
                measure["diagnostics"] = diag
                negativeMeasure = measure
            }
        }
        #endif
        let activeBackendName = engine.backendName(for: engineOverride)
        if let presentation {
            var presented: [String: Any] = [
                "width": region.width, "height": region.height, "colorSpace": "display-p3",
                "backend": activeBackendName, "renderMilliseconds": renderMilliseconds,
                "elapsed": Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6,
                "hdrActive": hdrActive,
                "targetHeadroomStops": Double(hdrSpec.headroom),
                "displayHeadroom": Double(displayHeadroom),
                "displayHeadroomStops": Double(displayHeadroomStops),
            ]
            if let plan { presented["framePlan"] = plan.json }
            if let detailBounds { presented["detailBounds"] = detailBounds }
            if let measure = negativeMeasure { presented["negativeMeasure"] = measure }
            if let portrait = try portraitReport(prepared) { presented["portrait"] = portrait }
            if let subjects = subjectCount(body, cropMode: request.cropMode == true) {
                presented["subjects"] = subjects
            }
            return try present(developedFrame, original: withoutOriginal ? nil : originals.last,
                               region: region,
                               to: presentation.presenter, request: presentation.request,
                               body: presented, headroom: ceiling, motion: image.pace.realtime)
        }
        // `"pixels": "rgba8"` asks for the codes as they are, as a playing movie does: wrapping each
        // frame in a PNG and unwrapping it again takes longer than developing it.
        let raw = body["pixels"] as? String == "rgba8"
        func picture(_ frame: (key: String, width: Int, height: Int, pixels: [UInt8])) -> [UInt8] {
            if raw {
                if region.width == frame.width, region.height == frame.height { return frame.pixels }
                var cut = [UInt8]()
                cut.reserveCapacity(region.width * region.height * 4)
                for y in region.y..<(region.y + region.height) {
                    let start = (y * frame.width + region.x) * 4
                    cut += frame.pixels[start..<(start + region.width * 4)]
                }
                return cut
            }
            return frame.pixels.withUnsafeBytes {
                StoredPNG.encode($0.baseAddress! + (region.y * frame.width + region.x) * 4,
                                 width: region.width, height: region.height,
                                 rowBytes: frame.width * 4)
            }
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        var answerBody: [String: Any] = [
            "width": region.width, "height": region.height, "colorSpace": "display-p3",
            "previewType": raw ? "image/x-rgba8" : "image/png", "backend": activeBackendName,
            "elapsed": elapsed, "renderMilliseconds": renderMilliseconds,
            "hdrActive": hdrActive,
            "targetHeadroomStops": Double(hdrSpec.headroom),
            "displayHeadroom": Double(displayHeadroom),
            "displayHeadroomStops": Double(displayHeadroomStops),
        ]
        if raw { answerBody["previewFormat"] = "rgba8" }
        if let plan { answerBody["framePlan"] = plan.json }
        if let detailBounds { answerBody["detailBounds"] = detailBounds }
        if let subjects = subjectCount(body, cropMode: request.cropMode == true) {
            answerBody["subjects"] = subjects
        }
        if let measure = negativeMeasure { answerBody["negativeMeasure"] = measure }
        if let portrait = try portraitReport(prepared) { answerBody["portrait"] = portrait }
        // The undeveloped picture changes only with the photograph, geometry and region: the
        // page names the one it holds and it crosses again only when it differs.
        var images = ["preview": picture((developedFrame.key, developedFrame.width,
                                     developedFrame.height, developedFrame.pixels))]
        if !withoutOriginal, let originalFrame = originals.last {
            let originalKey = "\(originalFrame.key)|\(region)"
            answerBody["originalKey"] = originalKey
            if body["haveOriginal"] as? String != originalKey {
                images["original"] = picture(originalFrame)
                if raw {
                    answerBody["originalFormat"] = "rgba8"
                    answerBody["originalWidth"] = region.width
                    answerBody["originalHeight"] = region.height
                }
            }
        }
        return try answer(answerBody, images: images)
    }

    /// Keeps an undeveloped picture as the newest, within the caches' limits.
    private func remember(original: (key: String, width: Int, height: Int, pixels: [UInt8])) {
        originals.append(original)
        while originals.count > Self.sceneLimit.count || originals.count > 1
            && originals.reduce(0, { $0 + $1.pixels.count }) > Self.originalLimitBytes {
            originals.removeFirst()
        }
    }

    /// Hands the region of a render to the host's compositor: the developed frame into the
    /// request's layer, and the undeveloped one into "<layer>.original" when it changed. The answer
    /// names the frames instead of carrying pictures; with no original it names none, and the
    /// compositor keeps the last one it has.
    private func present(_ developed: DevelopedCacheEntry,
                         original: (key: String, width: Int, height: Int, pixels: [UInt8])?,
                         region: (x: Int, y: Int, width: Int, height: Int),
                         to presenter: HostPresenter, request: HostPresentation.Request,
                         body: [String: Any], headroom: Float?, motion: Bool) throws -> Answer {
        let extended = developed.format == .rgba16FloatExtendedLinearP3
        // A frame of a moving picture replaces the last at once, as the Mac app's video preview
        // does; anything else may fade in over what it replaces.
        let info: [String: Any] = ["scope": request.scope,
                                   "dynamicRange": extended ? "hdr" : "sdr",
                                   "headroom": Double(headroom ?? 1), "motion": motion]
        guard let frame = HostPresentation.present(
            developed.pixels, frameWidth: developed.width, format: developed.format,
            region: region, to: presenter, layer: request.slot, info: info) else {
            throw HostEngine.Failure(description: "The display has no room for the picture.")
        }
        let layer = request.slot + ".original"
        var originalFrame: UInt64?
        if let original {
            let originalKey = "\(original.key)|\(region)|\(request.scope)"
            originalFrame = presentedOriginals[layer].flatMap { $0.key == originalKey ? $0.id : nil }
            if originalFrame == nil {
                originalFrame = HostPresentation.present(
                    original.pixels, frameWidth: original.width, format: .rgba8DisplayP3,
                    region: region, to: presenter, layer: layer,
                    info: ["scope": request.scope, "dynamicRange": "sdr", "headroom": 1.0,
                           "motion": motion])
                presentedOriginals[layer] = originalFrame.map { (originalKey, $0) }
            }
        }
        var answerBody = body
        answerBody["presented"] = HostPresentation.Presented(
            frame: frame, original: originalFrame ?? 0, extended: extended,
            headroom: headroom ?? 1).json
        return try answer(answerBody)
    }

    /// The last develop, as the page's histogram reads a preview: 8-bit PNG no larger than
    /// 1024 pixels, and an extended-range develop clipped to SDR white.
    private func presentedImage() throws -> Answer {
        guard let frame = developed else {
            throw HostEngine.Failure(description: "Nothing has been presented yet.")
        }
        var pixels = frame.pixels
        if frame.format == .rgba16FloatExtendedLinearP3 {
            pixels = HostPresentation.standardRange(pixels, width: frame.width, height: frame.height)
        }
        let step = max(1, Int((Double(max(frame.width, frame.height)) / 1024).rounded(.up)))
        let (width, height) = ((frame.width + step - 1) / step, (frame.height + step - 1) / step)
        var reduced = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let from = ((y * step) * frame.width + x * step) * 4, to = (y * width + x) * 4
                for c in 0..<4 { reduced[to + c] = pixels[from + c] }
            }
        }
        let png = reduced.withUnsafeBytes {
            StoredPNG.encode($0.baseAddress!, width: width, height: height, rowBytes: width * 4)
        }
        return try answer(["width": width, "height": height, "previewType": "image/png"],
                          images: ["preview": png])
    }

    /// Whether the edit carries an active selective adjustment.
    private func hasSelection(_ body: [String: Any]) -> Bool {
        guard let saved = (body["edit"] as? [String: Any])?["selective"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: saved),
              let selection = try? JSONDecoder().decode(HostSelection.self, from: data)
        else { return false }
        return selection.isActive
    }

    /// How many subjects a subject selection found, for the inspector's status.
    private func subjectCount(_ body: [String: Any], cropMode: Bool) -> Int? {
        guard ((body["edit"] as? [String: Any])?["selective"] as? [String: Any])?["kind"]
                as? String == "subject", !cropMode else { return nil }
        return subjectCache?.subject?.count ?? 0
    }

    /// The photograph's develop in display-linear Display P3, before any shoulder, for a layer
    /// that shows light above display white.
    private func developLinear(_ scene: [Float], width: Int, height: Int, image: HostImage,
                               edit: WebNativeEdit,
                               unexposedEdge: UnexposedEdge.Develop? = nil,
                               engineOverride: HostRenderEngine? = nil) throws -> [Float] {
        var linear = [Float](repeating: 0, count: width * height * 4)
        try linear.withUnsafeMutableBytes { buffer in
            try engine.develop(scene, width: width, height: height,
                               contentHeadroom: image.contentHeadroom, edit: edit,
                               frameIndex: image.pace.frameIndex, realtime: image.pace.realtime,
                               unexposedEdge: unexposedEdge,
                               cameraSensor: image.cameraSensor,
                               engineOverride: engineOverride,
                               into: .init(maxEdge: 0, format: .rgba32FloatLinearP3,
                                           pixels: buffer.baseAddress!, rowBytes: width * 16,
                                           capacity: buffer.count))
        }
        return linear
    }

    /// Computes a Lightroom-style 384-bin SDR+HDR float histogram + clipping telemetry for the
    /// currently developed frame (using Vogel GPU when available, else exact CPU parity). A print
    /// frame is left out: the tones are the photograph's alone, whatever surrounds it.
    private func hdrHistogram(_ parameters: [String: Any]) throws -> Answer {
        let liveHeadroom = max(presenter?.headroom ?? 1.0, 1.0)
        let displayStops = log2(liveHeadroom)
        if let master = lastLinearMaster,
           let current = developed,
           current.key.hasPrefix(master.key) {
            let hist = engine.computeHdrHistogram(
                linearDisplayP3: master.photo.map {
                    PrintFramePlacement.cropped(master.hdrLinear, width: master.width, to: $0)
                } ?? master.hdrLinear,
                width: master.photo.map { Int($0.width) } ?? master.width,
                height: master.photo.map { Int($0.height) } ?? master.height,
                targetHeadroomStops: master.targetHeadroomStops,
                displayHeadroomStops: displayStops,
                hdrActive: master.hdrActive,
                engineOverride: master.engine
            )
            let encoded = hist.encodeAnswer()
            return try answer(encoded.json, images: ["bins": encoded.binsBytes])
        }
        guard let current = developed else {
            throw HostEngine.Failure(description: "No photograph has been developed yet.")
        }
        // Fallback for fast 8-bit SDR frames: convert strided pixels to linear Display P3 and bin.
        let w = current.photo.map { Int($0.width) } ?? current.width
        let h = current.photo.map { Int($0.height) } ?? current.height
        let left = Int(current.photo?.x ?? 0), top = Int(current.photo?.y ?? 0)
        let stridePx = max(1, (max(w, h) + 383) / 384)
        let sw = (w + stridePx - 1) / stridePx
        let sh = (h + stridePx - 1) / stridePx
        var linear = [Float](repeating: 1, count: sw * sh * 4)
        if current.format == .rgba16FloatExtendedLinearP3 {
            current.pixels.withUnsafeBytes { raw in
                let halves = raw.bindMemory(to: UInt16.self)
                for sy in 0..<sh {
                    let y = min(sy * stridePx, h - 1)
                    for sx in 0..<sw {
                        let x = min(sx * stridePx, w - 1)
                        let s = ((top + y) * current.width + left + x) * 4, d = (sy * sw + sx) * 4
                        linear[d] = HostPresentation.float(halves[s])
                        linear[d + 1] = HostPresentation.float(halves[s + 1])
                        linear[d + 2] = HostPresentation.float(halves[s + 2])
                        linear[d + 3] = 1
                    }
                }
            }
        } else {
            for sy in 0..<sh {
                let y = min(sy * stridePx, h - 1)
                for sx in 0..<sw {
                    let x = min(sx * stridePx, w - 1)
                    let s = ((top + y) * current.width + left + x) * 4, d = (sy * sw + sx) * 4
                    linear[d] = HostVideoFrame.srgbTable[Int(current.pixels[s])]
                    linear[d + 1] = HostVideoFrame.srgbTable[Int(current.pixels[s + 1])]
                    linear[d + 2] = HostVideoFrame.srgbTable[Int(current.pixels[s + 2])]
                    linear[d + 3] = Float(current.pixels[s + 3]) / 255.0
                }
            }
        }
        let hist = HostHdrHistogram.computeCPU(
            linearDisplayP3: linear, width: sw, height: sh,
            targetHeadroomStops: 3.0, displayHeadroomStops: displayStops,
            hdrActive: current.format == .rgba16FloatExtendedLinearP3
        )
        let encoded = hist.encodeAnswer()
        return try answer(encoded.json, images: ["bins": encoded.binsBytes])
    }

    /// A Film Border's whole strip, `margins` beyond the photograph `scene`, developed as one
    /// piece of film with the photograph: the scene continued over it and passed by the gate
    /// (`UnexposedEdge`), on the photograph's own levels. A selective adjustment's mask reaches
    /// the film as the picture does, continued from the nearest edge.
    private func developStrip(_ scene: [Float], width: Int, height: Int,
                              margins: UnexposedEdge.Margins, image: HostImage,
                              edit: WebNativeEdit, body: [String: Any],
                              cropMode: Bool,
                              engineOverride: HostRenderEngine? = nil,
                              cameraHighlightRollOff: Bool = false) throws -> [UInt8] {
        let film = UnexposedEdge.extended(scene, width: width, height: height, margins: margins)
        let edge = try engine.unexposedEdge(scene, width: width, height: height, margins: margins,
                                            edit: edit, contentHeadroom: image.contentHeadroom)
        return try developSelective(film, width: width + margins.left + margins.right,
                                    height: height + margins.top + margins.bottom, image: image,
                                    edit: edit, body: body, cropMode: cropMode,
                                    unexposedEdge: edge,
                                    photo: (scene, width, height, margins),
                                    engineOverride: engineOverride,
                                    cameraHighlightRollOff: cameraHighlightRollOff)
    }

    /// The photograph's develop, with a selective adjustment blended over it when the edit has
    /// one and the crop tool is not showing. With `unexposedEdge` the scene is a larger piece of
    /// film around `photo`, whose subject is found on the photograph alone.
    private func developSelective(_ scene: [Float], width: Int, height: Int, image: HostImage,
                                  edit: WebNativeEdit, body: [String: Any],
                                  cropMode: Bool, unexposedEdge: UnexposedEdge.Develop? = nil,
                                  photo: (scene: [Float], width: Int, height: Int,
                                          margins: UnexposedEdge.Margins)? = nil,
                                  engineOverride: HostRenderEngine? = nil,
                                  cameraHighlightRollOff: Bool = false) throws -> [UInt8] {
        func develop(_ edit: WebNativeEdit) throws -> [UInt8] {
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            try pixels.withUnsafeMutableBytes { buffer in
                try engine.develop(scene, width: width, height: height,
                                   contentHeadroom: image.contentHeadroom, edit: edit,
                                   frameIndex: image.pace.frameIndex,
                                   realtime: image.pace.realtime, unexposedEdge: unexposedEdge,
                                   cameraSensor: image.cameraSensor,
                                   engineOverride: engineOverride,
                                   cameraHighlightRollOff: cameraHighlightRollOff,
                                   into: .init(maxEdge: 0, format: .rgba8DisplayP3,
                                               pixels: buffer.baseAddress!, rowBytes: width * 4,
                                               capacity: buffer.count))
            }
            return pixels
        }
        let ground = try develop(edit)
        guard !cropMode,
              let saved = (body["edit"] as? [String: Any])?["selective"] as? [String: Any]
        else { return ground }
        let selection = try JSONDecoder().decode(HostSelection.self,
                                                 from: JSONSerialization.data(withJSONObject: saved))
        guard selection.isActive else { return ground }
        let showMask = body["showMask"] as? Bool ?? false
        var subject: [Float]?
        if selection.isSubject {
            // With nobody found the photograph stays as it is and the inspector says so.
            let picture = photo ?? (scene, width, height, UnexposedEdge.Margins(left: 0, right: 0,
                                                                                 top: 0, bottom: 0))
            guard let found = subjects(picture.scene, width: picture.width, height: picture.height,
                                       image: image),
                  found.count > 0 else { return ground }
            let weights = found.weights(at: selection.point, width: picture.width,
                                        height: picture.height, edge: selection.subjectEdge,
                                        feather: selection.subjectFeather)
            subject = photo == nil ? weights
                : Self.extended(weights, width: picture.width, height: picture.height,
                                margins: picture.margins)
        }
        let selected = showMask ? nil : try develop(selection.develop(edit))
        return selection.composite(ground: ground, selected: selected, scene: scene, width: width,
                                   height: height, showMask: showMask, subject: subject)
    }

    /// One value per pixel continued past the photograph's edges over a larger piece of film.
    static func extended(_ plane: [Float], width: Int, height: Int,
                         margins: UnexposedEdge.Margins) -> [Float] {
        let outerWidth = width + margins.left + margins.right
        let outerHeight = height + margins.top + margins.bottom
        var out = [Float](repeating: 0, count: outerWidth * outerHeight)
        for row in 0..<outerHeight {
            let source = min(max(row - margins.top, 0), height - 1) * width
            for column in 0..<outerWidth {
                out[row * outerWidth + column] = plane[source + min(max(column - margins.left, 0), width - 1)]
            }
        }
        return out
    }

    private var subjectCache: (key: String, subject: HostSubject?)?

    /// Subject detection over the framed photograph, kept per photograph and geometry: the model
    /// sees the picture at no more than 1024 pixels, so a preview and an export share a reading.
    func subjects(_ scene: [Float], width: Int, height: Int, image: HostImage) -> HostSubject? {
        let key = sceneKey.map { $0.split(separator: "|").prefix(2).joined(separator: "|") }
            ?? "\(ObjectIdentifier(image))"
        if let subjectCache, subjectCache.key == key { return subjectCache.subject }
        let scale = min(1, 1024 / Double(max(width, height)))
        let (w, h) = (max(1, Int(Double(width) * scale)), max(1, Int(Double(height) * scale)))
        let reduced = scale < 1 ? AreaResample.reduce(scene, width: width, height: height, to: w, h)
                                : scene
        let subject = HostPlatform.current.subjects?.detect(
            image.display(reduced, width: w, height: h), width: w, height: h)
        subjectCache = (key, subject)
        return subject
    }

    // MARK: Pipeline walk

    /// The walk's steps for a film, as the pipeline inspector lists them. Layered transport
    /// develops in one piece and has none, as in the browser.
    private func stages(_ parameters: [String: Any]) throws -> [[String: Any]] {
        guard parameters["halationModel"] as? String != "layered",
              let stock = engine.stock(parameters["stock"] as? String) else { return [] }
        var settings: [String: Any] = ["controls": [
            "digitalReference": parameters["digitalReference"] as? String ?? "auto-levels"]]
        if let medium = parameters["medium"] as? String { settings["medium"] = medium }
        let edit = try JSONDecoder().decode(WebNativeEdit.self, from: JSONSerialization.data(
            withJSONObject: ["edit": ["stock": parameters["stock"]!], "profileRequest": settings]))
        let options = try engine.options(edit, stock: stock, contentHeadroom: 1)
        return PipelineWalk.steps(stock: stock, options: options).map { ["id": $0.id, "label": $0.label] }
    }

    /// One step of the walk, or its difference from the step before, amplified as the browser
    /// amplifies it: a peak change under half a code value shows as is, a larger one is scaled so
    /// it fills the range about mid-grey.
    private func developStage(_ index: Int, difference: Bool, scene: [Float], width: Int,
                              height: Int, image: HostImage, edit: WebNativeEdit,
                              engineOverride: HostRenderEngine? = nil) throws -> [UInt8] {
        guard let stock = engine.stock(edit.edit.stock) else {
            throw HostEngine.Failure(description: "Pipeline inspection needs a film.")
        }
        let steps = PipelineWalk.steps(stock: stock, options: try engine.options(
            edit, stock: stock, contentHeadroom: image.contentHeadroom))
        guard steps.indices.contains(index) else {
            throw HostEngine.Failure(description: "This pipeline stage is unavailable.")
        }
        func develop(_ step: PipelineWalk.Step) throws -> [UInt8] {
            var stepOptions = step.options
            stepOptions.cameraSensor = image.cameraSensor
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            try pixels.withUnsafeMutableBytes { buffer in
                try engine.develop(scene, width: width, height: height, film: step.stock,
                                   options: stepOptions,
                                   engineOverride: engineOverride,
                                   into: .init(maxEdge: 0, format: .rgba8DisplayP3,
                                               pixels: buffer.baseAddress!, rowBytes: width * 4,
                                               capacity: buffer.count))
            }
            return pixels
        }
        let pixels = try develop(steps[index])
        guard difference, index > 0 else { return pixels }
        let before = try develop(steps[index - 1])
        var peak: Float = 0
        for i in pixels.indices where i % 4 != 3 {
            peak = max(peak, abs(Float(pixels[i]) - Float(before[i])))
        }
        let gain: Float = peak < 0.5 ? 1 : min(128, 127 / peak)
        return pixels.indices.map { i in
            i % 4 == 3 ? 255
                : UInt8(clamp(128 + (Float(pixels[i]) - Float(before[i])) * gain, 0, 255))
        }
    }

    // MARK: Measuring and exporting

    /// Exposure, highlights and shadows solved against the film's latitude from the framed
    /// scene's regional stops, as the native Mac app's Auto does.
    private func autoAdjust(_ params: Data) throws -> [String: Any] {
        var body = (try? JSONSerialization.jsonObject(with: params)) as? [String: Any] ?? [:]
        let edit = body["edit"] as? [String: Any] ?? [:]
        body["maxEdge"] = 1024
        body["profileRequest"] = body["profileRequest"] ?? [:]
        let prepared = try prepare(JSONSerialization.data(withJSONObject: body))
        let scene = try sceneFor(prepared.image, geometry: prepared.geometry, sizes: prepared.sizes)
        let (width, height) = prepared.sizes.output
        var measurement = ToneBaseMeasurement(frameWidth: width, frameHeight: height,
                                              balance: SIMD3(1, 1, 1), exposureGain: 1)
        scene.withUnsafeBufferPointer { measurement.add(linearRGBA: $0.baseAddress!, rows: 0..<height) }
        let window: (shadows: Float, highlights: Float)
        if let id = edit["stock"] as? String {
            guard let stock = FilmStock.presets[id] else {
                throw HostEngine.Failure(description: "Film \(id) is not installed.")
            }
            let correction = ((edit["profile"] as? [String: Any])?["printCorrection"] as? Double) ?? 0
            window = AutoAdjustment.latitude(stock: stock, printCorrection: Float(correction))
        } else {
            window = PlainDevelop.latitude
        }
        guard let stops = AutoAdjustment.SceneStops(regionStops: measurement.regionStops()) else {
            return ["ev": 0, "highlights": 0, "shadows": 0]
        }
        let solution = AutoAdjustment.solve(scene: stops, window: window)
        return ["ev": Double(min(max(solution.exposureEV, -3), 3)),
                "highlights": Double(min(max(solution.highlights, -1), 1)),
                "shadows": Double(min(max(solution.shadows, -1), 1))]
    }

    /// Automatic crop, image-area isolation, and perspective correction (`autoCrop` {handle,
    /// lightFrame?, lens?}):
    /// - Scanned negatives: combines `NegativeFrameBoundary`, optical-density image-area detection,
    ///   and 4-edge sub-pixel RANSAC projective line fitting on a 640px working preview.
    /// - Standard photos & scans: runs Apple Vision rectangle detection + 4-edge RANSAC projective
    ///   refinement, uniform border/letterbox trimming, and full-bleed Vision horizon + vanishing-
    ///   line vertical/horizontal keystone correction.
    private func autoCrop(_ parameters: [String: Any]) throws -> [String: Any] {
        #if canImport(FotufilmCore)
        if let scan = negativeScans.scan(parameters["handle"]) {
            let light = parameters["lightFrame"] as? String
            let encoding = (parameters["scanEncoding"] as? String)
                .flatMap(ApproximateNegativeScan.ScanEncoding.init(rawValue:))
            let image = try scan.image(light: light, encoding: encoding)
            var geometry = SceneGeometry()
            geometry.lens = try (parameters["lens"] as? [String: Any]).map {
                try JSONDecoder().decode(SceneGeometry.Lens.self,
                                         from: JSONSerialization.data(withJSONObject: $0))
            }.flatMap { $0.enabled ? $0 : nil }
            geometry.lens?.evened = light.flatMap(scan.lightFrame) != nil
            let lens = try scanLens(geometry.lens, on: image)
            if let boundary = try scan.frameBoundary(light: light, encoding: encoding, lens: lens) {
                let (w, h) = image.renderSize(maxEdge: 640)
                let rgba = lens == nil ? image.scene(width: w, height: h, draft: true)
                    : try makeScene(image, geometry: geometry, sizes: ((w, h), (w, h)), draft: true)
                return HostAutoCrop.detectNegative(
                    boundary: boundary, rgba: rgba, width: w, height: h
                ).json
            }
            return HostAutoCrop.Detection.none(source: "negativeBoundary").json
        }
        #endif
        let image = try self.image(parameters["handle"])
        let (w, h) = image.renderSize(maxEdge: 640)
        let rgba = image.scene(width: w, height: h, draft: true)
        return HostAutoCrop.detectStandardPhoto(rgba: rgba, width: w, height: h).json
    }

    /// Strips grain, selective adjustments, and colour grade from a probe render body so the
    /// sampled print reflects pure paper output without stochastic grain or output-stage grading.
    private static func neutralizePrintTimingProbe(_ render: inout [String: Any]) {
        guard var edit = render["edit"] as? [String: Any] else { return }
        edit["selective"] = nil
        var params = edit["params"] as? [String: Any] ?? [:]
        params["grain"] = 0
        for key in [
            "gradeShadowsWarmth", "gradeShadowsTint", "gradeShadowsLevel",
            "gradeMidtonesWarmth", "gradeMidtonesTint", "gradeMidtonesLevel",
            "gradeHighlightsWarmth", "gradeHighlightsTint", "gradeHighlightsLevel",
            "blackPoint",
        ] {
            params[key] = 0
        }
        params["whitePoint"] = 1
        edit["params"] = params
        render["edit"] = edit
    }

    /// Print-stage auto-exposure (`PrintTiming.autoPrintExposure`), solving the print's own
    /// exposure (Print Exposure) on whatever times the print, while leaving camera/film exposure
    /// untouched. A scanned negative is metered on its picture alone: its picked picture area in
    /// place of the crop, so a rebate, a holder or the edge of a frame printed around the
    /// picture does not time the print.
    private func autoPrintExposure(_ params: Data) throws -> [String: Any] {
        var body = (try? JSONSerialization.jsonObject(with: params)) as? [String: Any] ?? [:]
        if let render = body["render"] as? [String: Any] {
            body = render
        }
        body["viewport"] = nil
        body["printFrame"] = nil
        body["maxEdge"] = 1024
        if var edit = body["edit"] as? [String: Any], negativeScans.scan(body["handle"]) != nil,
           let area = Self.pictureArea(of: edit) {
            // The area's four corners frame the scan as a four-corner crop does, whatever the
            // frame is cropped to (`readNegative` reads the frame's measures the same way).
            edit["crop"] = area
            body["edit"] = edit
            body["cropMode"] = nil
        }
        if body["profileRequest"] == nil {
            let edit = body["edit"] as? [String: Any] ?? [:]
            var controls = edit["profile"] as? [String: Any] ?? [:]
            if let ref = edit["digitalReference"] as? String { controls["digitalReference"] = ref }
            var req: [String: Any] = ["controls": controls]
            if let medium = edit["medium"] as? String { req["medium"] = medium }
            if let format = edit["format"] as? String { req["format"] = format }
            body["profileRequest"] = req
        }
        Self.neutralizePrintTimingProbe(&body)
        let prepared = try prepare(JSONSerialization.data(withJSONObject: body))
        guard let film = engine.stock(prepared.edit.edit.stock) else {
            throw HostEngine.Failure(description: PrintTiming.Error.unsupportedMedium.localizedDescription)
        }
        let scene = try sceneFor(prepared.image, geometry: prepared.geometry, sizes: prepared.sizes)
        let (width, height) = prepared.sizes.output
        let solution: PrintTiming.PrintExposureSolution
        do {
            if let reading = prepared.edit.negativeReading {
                let scanFilm = try NegativeScanPrint.film(film)
                let editOptions = try engine.options(prepared.edit, stock: scanFilm,
                                                     contentHeadroom: 1)
                let linear = try developLinear(scene, width: width, height: height,
                                               image: prepared.image, edit: prepared.edit)
                let lumas = linear.withUnsafeBufferPointer {
                    PrintTiming.regionLuminances(rgba: $0, width: width, height: height)
                }
                solution = try PrintTiming.autoPrintExposure(
                    printLuminances: lumas, stock: scanFilm, edit: editOptions,
                    printed: { reading.printing($0, stock: scanFilm) })
            } else {
                let options = try engine.options(prepared.edit, stock: film,
                                                 contentHeadroom: prepared.image.contentHeadroom)
                var measurement = ToneBaseMeasurement(frameWidth: width, frameHeight: height,
                                                      balance: SIMD3(1, 1, 1), exposureGain: 1)
                scene.withUnsafeBufferPointer {
                    measurement.add(linearRGBA: $0.baseAddress!, rows: 0..<height)
                }
                guard let stops = AutoAdjustment.SceneStops(regionStops: measurement.regionStops()) else {
                    throw PrintTiming.Error.emptyScene
                }
                solution = try PrintTiming.autoPrintExposure(scene: stops, stock: film,
                                                             options: options)
            }
        } catch {
            throw HostEngine.Failure(description: error.localizedDescription)
        }
        let range = PrintExposure.range
        let stops = Double(min(max(solution.stops, range.lowerBound), range.upperBound))
        return ["profile": ["printExposure": stops], "limited": solution.limited]
    }

    /// The picture area picked on a render request's scanned negative, where it is one a frame
    /// can be read on (`WebNativeEdit.Negative.pictureArea`); nil without one.
    private static func pictureArea(of edit: [String: Any]) -> [[Double]]? {
        guard let negative = edit["negative"] as? [String: Any],
              let corners = negative["area"] as? [[Any]] else { return nil }
        let area = corners.map { $0.compactMap { ($0 as? NSNumber)?.doubleValue } }
        return WebNativeEdit.Negative(area: area).pictureArea
    }

    /// Eyedropper print colour balance (`PrintTiming.balancePrintColour`) at a unit point of the
    /// photograph, answered as the print's own colour (`printCyan`, `printMagenta`, `printYellow`,
    /// in CC) on Digital Reference, Lab Scan, an enlarged paper or a cinema release print.
    private func balancePrintNeutral(_ parameters: [String: Any]) throws -> [String: Any] {
        guard var render = parameters["render"] as? [String: Any],
              let point = parameters["point"] as? [Double], point.count == 2,
              (0...1).contains(point[0]), (0...1).contains(point[1]) else {
            throw HostEngine.Failure(description: "Pick a point inside the photograph.")
        }
        render["viewport"] = nil
        render["printFrame"] = nil
        render["maxEdge"] = min((render["maxEdge"] as? Int) ?? 1024, 1024)
        // Disable grain, selective adjustments, and colour grade on the sampling probe so the
        // sampled patch reflects pure paper output without stochastic grain jitter or grading.
        Self.neutralizePrintTimingProbe(&render)
        let prepared = try prepare(JSONSerialization.data(withJSONObject: render))
        guard let film = engine.stock(prepared.edit.edit.stock) else {
            throw HostEngine.Failure(description: PrintTiming.Error.unsupportedMedium.localizedDescription)
        }
        let scene = try sceneFor(prepared.image, geometry: prepared.geometry, sizes: prepared.sizes)
        let (width, height) = prepared.sizes.output
        let linear = try developLinear(scene, width: width, height: height,
                                       image: prepared.image, edit: prepared.edit)
        guard let sampled = linear.withUnsafeBufferPointer({
            PrintTiming.sampleLinearPatch(rgba: $0, width: width, height: height,
                                          at: (Float(point[0]), Float(point[1])))
        }) else {
            throw HostEngine.Failure(description: PrintTiming.Error.clippedSample.localizedDescription)
        }
        let solution: PrintTiming.PrintColourSolution
        do {
            if let reading = prepared.edit.negativeReading {
                let scanFilm = try NegativeScanPrint.film(film)
                let editOptions = try engine.options(prepared.edit, stock: scanFilm,
                                                     contentHeadroom: 1)
                solution = try PrintTiming.balancePrintColour(
                    sampledRGB: sampled, stock: scanFilm,
                    printed: reading.printing(editOptions, stock: scanFilm), edit: editOptions)
            } else {
                var options = try engine.options(prepared.edit, stock: film,
                                                 contentHeadroom: prepared.image.contentHeadroom)
                let metered = try scene.withUnsafeBufferPointer {
                    try UnexposedEdge.Develop.metering(
                        $0, width: width, height: height,
                        margins: .init(left: 0, right: 0, top: 0, bottom: 0),
                        stock: film, options: options)
                }
                options.sceneHighlightStops = metered.sceneHighlightStops
                options.sceneChannelMedians = metered.sceneChannelMedians
                options.sceneToneStops = metered.sceneToneStops
                solution = try PrintTiming.balancePrintColour(sampledRGB: sampled, stock: film,
                                                              printed: options)
            }
        } catch {
            throw HostEngine.Failure(description: error.localizedDescription)
        }
        let cc = PrintColour.held(solution.cc)
        let profile: [String: Any] = [
            "printCyan": Double(cc.x), "printMagenta": Double(cc.y), "printYellow": Double(cc.z),
        ]
        return ["profile": profile, "limited": solution.limited]
    }

    /// Scene-linear Rec.2020 at a point of the framed photograph, in unit coordinates.
    private func sampleScene(_ parameters: [String: Any]) throws -> Any {
        guard var render = parameters["render"] as? [String: Any],
              let point = parameters["point"] as? [Double], point.count == 2,
              (0...1).contains(point[0]), (0...1).contains(point[1]) else { return NSNull() }
        render["viewport"] = nil
        let prepared = try prepare(JSONSerialization.data(withJSONObject: render))
        let scene = try sceneFor(prepared.image, geometry: prepared.geometry, sizes: prepared.sizes)
        let (width, height) = prepared.sizes.output
        let x = min(width - 1, Int(point[0] * Double(width)))
        let y = min(height - 1, Int(point[1] * Double(height)))
        // A 5 x 5 mean, so a sample is the colour there rather than one grain of noise.
        var sum = SIMD3<Double>(repeating: 0), count = 0.0
        for sy in max(0, y - 2)...min(height - 1, y + 2) {
            for sx in max(0, x - 2)...min(width - 1, x + 2) {
                let i = (sy * width + sx) * 4
                sum += SIMD3(Double(scene[i]), Double(scene[i + 1]), Double(scene[i + 2]))
                count += 1
            }
        }
        return [sum.x / count, sum.y / count, sum.z / count]
    }

    /// Steps of the tone curve's grey ramp, the pixels each step spans, and the strip's rows.
    static let toneCurveSteps = 256, toneCurveStepWidth = 4, toneCurveRows = 4

    /// The edit's tone curve: a neutral grey ramp of input codes 0…255, sRGB-encoded as a JPEG
    /// holds them, developed exactly as the shown photograph is — its film, output medium, grade
    /// and output levels, on the photograph's own Auto Levels readings — and read back as the
    /// Display P3 codes the preview shows, 0…1 per channel. Grain, regional tone and veiling glare
    /// are left off, so the strip shows tone alone. For a scanned negative, prints a neutral
    /// density ramp through the active density window and print pipeline. Nil with no film.
    private func toneCurve(_ parameters: [String: Any]) throws -> Any {
        guard var render = parameters["render"] as? [String: Any] else { return NSNull() }
        render["viewport"] = nil
        let prepared = try prepare(JSONSerialization.data(withJSONObject: render))
        guard let film = engine.stock(prepared.edit.edit.stock) else { return NSNull() }
        if let reading = prepared.edit.negativeReading {
            return try negativeToneCurve(prepared: prepared, reading: reading, film: film,
                                         handle: render["handle"] as? Int)
        }
        guard prepared.negativeMeasure == nil else { return NSNull() }
        let scene = try sceneFor(prepared.image, geometry: prepared.geometry, sizes: prepared.sizes)
        let (sceneWidth, sceneHeight) = prepared.sizes.output
        var options = try engine.options(prepared.edit, stock: film,
                                         contentHeadroom: prepared.image.contentHeadroom)
        let metered = try scene.withUnsafeBufferPointer {
            try UnexposedEdge.Develop.metering(
                $0, width: sceneWidth, height: sceneHeight,
                margins: .init(left: 0, right: 0, top: 0, bottom: 0), stock: film, options: options)
        }
        options.sceneHighlightStops = metered.sceneHighlightStops
        options.sceneChannelMedians = metered.sceneChannelMedians
        options.sceneToneStops = metered.sceneToneStops
        options.grainScale = 0
        options.localTone = false
        options.flareScale = 0
        options.unexposedEdge = nil

        let steps = Self.toneCurveSteps, stepWidth = Self.toneCurveStepWidth
        let width = steps * stepWidth, height = Self.toneCurveRows
        var strip = [Float](repeating: 1, count: width * height * 4)
        for x in 0..<width {
            let grey = ColorScience.gradingDecode(Float(x / stepWidth) / Float(steps - 1))
            for y in 0..<height {
                let i = (y * width + x) * 4
                strip[i] = grey; strip[i + 1] = grey; strip[i + 2] = grey
            }
        }
        let paper = options.paper(for: film)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        if options.printHDREnabled && paper.supportsPrintHDR && !paper.deliversCodeValues {
            // Develop the HDR ramp in extended linear Display P3 and apply the exact smooth C1
            // matched SDR roll-off (honoring SDR Trim & SDR Roll-Off) instead of hard-clipping > 1.0.
            var linear = [Float](repeating: 0, count: width * height * 4)
            try linear.withUnsafeMutableBytes { buffer in
                try engine.develop(strip, width: width, height: height, film: film, options: options,
                                   into: .init(maxEdge: 0, format: .rgba32FloatLinearP3,
                                               pixels: buffer.baseAddress!, rowBytes: width * 16,
                                               capacity: buffer.count))
            }
            if engine.renderEngine != .vogel {
                let isBoundedPrint = !paper.supportsHDRDelivery(for: film)
                    || paper.levelsPositive(for: film, digitalReference: options.digitalReference)
                HDRFilmicDelivery.applyPrintHDR(
                    linearDisplayP3: &linear, width: width, height: height,
                    headroomStops: options.printHDRHeadroom,
                    shoulder: options.printHDRShoulder,
                    specularExpansion: options.printHDRSpecularExpansion,
                    highlightChroma: options.printHDRHighlightChroma,
                    extendBoundedPrint: isBoundedPrint)
            }
            let matched = HDRFilmicDelivery.makeMatchedSDRBase(
                fromHDRLinearDisplayP3: linear, width: width, height: height,
                sdrRollOff: options.printHDRSDRRollOff, sdrTrimEV: options.printHDRSDRTrimEV)
            pixels = DisplayEncoding.encode8(matched, width: width, height: height, knee: 1.0, seed: 0)
        } else {
            try pixels.withUnsafeMutableBytes { buffer in
                try engine.develop(strip, width: width, height: height, film: film, options: options,
                                   into: .init(maxEdge: 0, format: .rgba8DisplayP3,
                                               pixels: buffer.baseAddress!, rowBytes: width * 4,
                                               capacity: buffer.count))
            }
        }
        // Each step's mean, inside its edges, so the dither averages out.
        var curve = [[Double]](repeating: [Double](repeating: 0, count: steps), count: 3)
        for step in 0..<steps {
            var sum = SIMD3<Double>(repeating: 0), count = 0.0
            for y in 0..<height {
                for x in (step * stepWidth + 1)..<(step * stepWidth + stepWidth - 1) {
                    let i = (y * width + x) * 4
                    sum += SIMD3(Double(pixels[i]), Double(pixels[i + 1]), Double(pixels[i + 2]))
                    count += 1
                }
            }
            for channel in 0..<3 { curve[channel][step] = sum[channel] / count / 255 }
        }
        return ["red": curve[0], "green": curve[1], "blue": curve[2]]
    }

    /// Computes a 256-step RGB tone curve for a scanned negative printed through `film`, showing
    /// the combined response of `Dmin`/`Dmax`/`Gamma`, exposure/light trims, output medium curve,
    /// colour grade, and black/white output levels across the frame's neutral density span.
    private func negativeToneCurve(prepared: Prepared,
                                   reading: NegativeScanPrint.Reading,
                                   film: FilmStock,
                                   handle: Int?) throws -> Any {
        let diag = prepared.negativeMeasure?["diagnostics"] as? [String: Any]
        let measuredDMax = (diag?["measuredDMax"] as? Double).map(Float.init)
        let targetWhite = ApproximateNegativeScan.DensityWindow.targetWhiteDensity(for: film)
        let rampMaxD = max((measuredDMax ?? targetWhite) * 1.15, targetWhite)

        let activeWindow: ApproximateNegativeScan.DensityWindow
        if let explicit = reading.calibration.densityWindow {
            activeWindow = explicit
        } else if let aMin = (diag?["autoDMin"] as? Double).map(Float.init),
                  let aMax = (diag?["autoDMax"] as? Double).map(Float.init) {
            activeWindow = ApproximateNegativeScan.DensityWindow(dMin: aMin, dMax: aMax)
        } else if let handle, let cached = autoDensityWindowByHandle[handle] {
            activeWindow = ApproximateNegativeScan.DensityWindow(dMin: cached.dMin, dMax: cached.dMax)
        } else {
            activeWindow = ApproximateNegativeScan.DensityWindow(
                dMin: ApproximateNegativeScan.DensityWindow.targetBlackDensity(for: film),
                dMax: targetWhite)
        }

        let curveCal = try ApproximateNegativeScan(
            stock: film,
            border: SIMD3(0.5, 0.5, 0.5),
            gains: .one,
            exposure: .zero,
            weights: nil,
            flare: .zero,
            densityWindow: activeWindow)

        var baseOptions = try engine.options(prepared.edit, stock: film, contentHeadroom: 1)
        let paper = baseOptions.paper(for: film)
        if engine.renderEngine == .vogel,
           prepared.edit.edit.negative?.readsModel == true,
           !film.isReversal, !film.isReflectionPrint,
           paper != .cineonLog,
           (paper == .screen || Enlarger.illuminates(stock: film, paper: paper)
            || PrinterLights.applies(stock: film, paper: paper)) {
            baseOptions.printToneMode = .fixed
            if baseOptions.deliveryIntent == .legacy {
                baseOptions.deliveryIntent = (baseOptions.printHDREnabled && paper.supportsPrintHDR) ? .hdr : .sdrBounded
            }
        }
        if engine.renderEngine == .vogel, baseOptions.printHDREnabled, paper.supportsPrintHDR {
            baseOptions.deliveryIntent = .hdr
        }
        var options = reading.printing(baseOptions, stock: film)
        options.grainScale = 0
        options.localTone = false
        options.flareScale = 0
        options.unexposedEdge = nil
        if engine.renderEngine != .vogel {
            options.sceneHighlightStops = ApproximateNegativeScan.DensityWindow.targetWhiteStops
        }

        let steps = Self.toneCurveSteps, stepWidth = Self.toneCurveStepWidth
        let width = steps * stepWidth, height = Self.toneCurveRows
        var strip = [Float](repeating: 1, count: width * height * 4)
        let dPeakG: Float
        let dPeakRGB: SIMD3<Float>
        if film.isMonochrome {
            dPeakG = 0
            dPeakRGB = .zero
        } else {
            let green = film.curves[1]
            let peakG = max(0.5, (green.sampled?.density.max() ?? green.dMax) - green.dMin)
            let hPeak = green.logExposure(density: green.dMin + peakG)
            dPeakG = peakG
            dPeakRGB = SIMD3(
                max(0, film.curves[0].density(logExposure: hPeak) - film.curves[0].dMin),
                peakG,
                max(0, film.curves[2].density(logExposure: hPeak) - film.curves[2].dMin))
        }
        for step in 0..<steps {
            let dG = Float(step) / Float(steps - 1) * rampMaxD
            var rgb = SIMD3<Float>.zero
            if film.isMonochrome {
                let t = 0.5 * pow(10, -dG)
                rgb = SIMD3(t, t, t)
            } else if dG <= dPeakG {
                let h = film.curves[1].logExposure(density: film.curves[1].dMin + dG)
                for c in 0..<3 {
                    let dC = max(0, film.curves[c].density(logExposure: h) - film.curves[c].dMin)
                    rgb[c] = 0.5 * pow(10, -dC)
                }
            } else {
                let extra = dG - dPeakG
                for c in 0..<3 {
                    let dC = max(0, dPeakRGB[c] + extra)
                    rgb[c] = 0.5 * pow(10, -dC)
                }
            }
            for x in (step * stepWidth)..<((step + 1) * stepWidth) {
                for y in 0..<height {
                    let i = (y * width + x) * 4
                    strip[i] = rgb.x; strip[i + 1] = rgb.y; strip[i + 2] = rgb.z
                }
            }
        }

        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let codeValues = paper.deliversCodeValues
        if options.printHDREnabled && paper.supportsPrintHDR && !codeValues {
            var linear = [Float](repeating: 0, count: width * height * 4)
            try engine.printScan(
                width: width, height: height, stock: film, options: options,
                calibration: curveCal,
                readScan: { rows, into in
                    strip.withUnsafeBufferPointer {
                        into.baseAddress!.update(
                            from: $0.baseAddress! + rows.lowerBound * width * 4,
                            count: rows.count * width * 4)
                    }
                },
                writeRows: { range, rows in
                    linear.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress!.advanced(by: range.lowerBound * width * 4)
                            .update(from: rows.baseAddress!, count: range.count * width * 4)
                    }
                })
            if engine.renderEngine != .vogel {
                let isBoundedPrint = !paper.supportsHDRDelivery(for: film)
                    || paper.levelsPositive(for: film, digitalReference: options.digitalReference)
                HDRFilmicDelivery.applyPrintHDR(
                    linearDisplayP3: &linear, width: width, height: height,
                    headroomStops: options.printHDRHeadroom,
                    shoulder: options.printHDRShoulder,
                    specularExpansion: options.printHDRSpecularExpansion,
                    highlightChroma: options.printHDRHighlightChroma,
                    extendBoundedPrint: isBoundedPrint)
            }
            let matched = HDRFilmicDelivery.makeMatchedSDRBase(
                fromHDRLinearDisplayP3: linear, width: width, height: height,
                sdrRollOff: options.printHDRSDRRollOff, sdrTrimEV: options.printHDRSDRTrimEV)
            pixels = DisplayEncoding.encode8(matched, width: width, height: height, knee: 1.0, seed: 0)
        } else {
            let knee = options.sdrShoulderKnee(for: film)
            try pixels.withUnsafeMutableBytes { buffer in
                let dst = buffer.baseAddress!
                let rowBytes = width * 4
                try engine.printScan(
                    width: width, height: height, stock: film, options: options,
                    calibration: curveCal,
                    readScan: { rows, into in
                        strip.withUnsafeBufferPointer {
                            into.baseAddress!.update(
                                from: $0.baseAddress! + rows.lowerBound * width * 4,
                                count: rows.count * width * 4)
                        }
                    },
                    writeRows: { range, rows in
                        if codeValues {
                            DisplayEncoding.quantize8(encoded: rows, rows: range, width: width,
                                                      into: dst, rowBytes: rowBytes, seed: 0)
                        } else {
                            DisplayEncoding.quantize8(linear: rows, rows: range, width: width,
                                                      knee: knee, into: dst, rowBytes: rowBytes, seed: 0)
                        }
                    })
            }
        }

        var curve = [[Double]](repeating: [Double](repeating: 0, count: steps), count: 3)
        for step in 0..<steps {
            var sum = SIMD3<Double>(repeating: 0), count = 0.0
            for y in 0..<height {
                for x in (step * stepWidth + 1)..<(step * stepWidth + stepWidth - 1) {
                    let i = (y * width + x) * 4
                    sum += SIMD3(Double(pixels[i]), Double(pixels[i + 1]), Double(pixels[i + 2]))
                    count += 1
                }
            }
            for channel in 0..<3 { curve[channel][step] = sum[channel] / count / 255 }
        }
        return ["red": curve[0], "green": curve[1], "blue": curve[2]]
    }

    /// Develops the whole frame at the export size and writes it where the host's save panel said.
    private func export(_ params: Data, parameters: [String: Any]) throws -> [String: Any] {
        guard let path = parameters["path"] as? String else {
            throw HostEngine.Failure(description: "No destination was chosen.")
        }
        try refuseOriginal(URL(fileURLWithPath: path))
        if parameters["type"] as? String == CineonDPX.mimeType {
            return try exportDPX(parameters, to: URL(fileURLWithPath: path))
        }
        guard let encoder = HostPlatform.current.encoder else {
            throw HostEngine.Failure(description: "This build has no image encoder.")
        }
        let type = parameters["type"] as? String ?? "image/png"
        let quality = (parameters["quality"] as? Double).map { min(max($0, 0.01), 1) } ?? 0.95
        let hdrCapable = Self.hdrStillTypes.contains(type) && encoder.writesHDR
        let requestedHDR = (parameters["hdr"] as? Bool) ?? false
        let forceLinearEXR = (type == "image/x-exr")
        let hdrTransfer = (parameters["hdrTransfer"] as? String).flatMap(HDRTransferFunction.init) ?? .pq
        let exrDepth = (parameters["exrDepth"] as? Int).flatMap(HDREXRBitDepth.init) ?? .half16
        let hdrGamut = (parameters["hdrGamut"] as? String).flatMap(HDRColorGamut.init) ?? .rec2020
        var still = try developStill(parameters,
                                     deep: Self.deepStillTypes.contains(type),
                                     hdr: (hdrCapable && requestedHDR) || forceLinearEXR,
                                     hdrTransfer: hdrTransfer,
                                     exrDepth: exrDepth,
                                     hdrGamut: hdrGamut,
                                     colorSpace: Self.stillColorSpace(parameters, type: type))
        still.metadata = (parameters["metadata"] as? String).flatMap(HostMetadataPolicy.init)
            ?? .default
        let written = try encoder.write(still, type: type, quality: quality,
                                        to: URL(fileURLWithPath: path))
        return ["filename": URL(fileURLWithPath: path).lastPathComponent, "path": path,
                "width": written.width,
                "height": written.height, "hdr": still.isHDR]
    }

    /// The colour space an export asks for (`colorSpace`), where a file of its type holds it.
    static func stillColorSpace(_ parameters: [String: Any], type: String) -> StillColorSpace {
        ((parameters["colorSpace"] as? String).flatMap(StillColorSpace.init) ?? .displayP3)
            .offered(deep: deepStillTypes.contains(type))
    }

    /// The still types written at 16 bits a channel.
    static let deepStillTypes: Set<String> = ["image/tiff", "image/png"]

    /// A Cineon Log edit as a 10-bit DPX negative scan for grading: the engine's code values
    /// written as they leave it, with no print frame, no shoulder and no transfer. Needs no
    /// platform encoder, so every host writes it.
    private func exportDPX(_ parameters: [String: Any], to url: URL) throws -> [String: Any] {
        var body = parameters
        body["viewport"] = nil
        body["printFrame"] = nil
        let prepared = try prepare(JSONSerialization.data(withJSONObject: body), finished: true)
        guard deliversCodeValues(prepared.edit), let stock = engine.stock(prepared.edit.edit.stock)
        else {
            throw HostEngine.Failure(
                description: "DPX carries a Cineon Log scan. Choose Cineon Log as the output medium.")
        }
        let scene = try sceneFor(prepared.image, geometry: prepared.geometry, sizes: prepared.sizes)
        let job = try stillJob(prepared, scene: scene, body: body)
        var signals = [Float](repeating: 0, count: job.width * job.height * 4)
        try signals.withUnsafeMutableBytes { buffer in
            try engine.develop(job.scene, width: job.width, height: job.height,
                               contentHeadroom: job.contentHeadroom, edit: job.edit,
                               exactMath: parameters["photoQuality"] as? String != "fast",
                               unexposedEdge: nil,
                               cameraSensor: job.cameraSensor,
                               into: .init(maxEdge: 0, format: .rgba32FloatLinearP3,
                                           pixels: buffer.baseAddress!,
                                           rowBytes: job.width * 16, capacity: buffer.count))
        }
        let format = try? engine.options(job.edit, stock: stock, contentHeadroom: 1).format.name
        let data = signals.withUnsafeBufferPointer {
            CineonDPX.encode(signals: $0, width: job.width, height: job.height,
                             film: .init(format: format, stock: stock.name))
        }
        try data.write(to: url, options: .atomic)
        return ["filename": url.lastPathComponent, "path": url.path,
                "width": job.width, "height": job.height, "hdr": false]
    }

    /// Whether the edit's medium delivers Cineon code values, which only a DPX carries.
    func deliversCodeValues(_ edit: WebNativeEdit) -> Bool {
        guard let stock = engine.stock(edit.edit.stock) else { return false }
        return (try? engine.options(edit, stock: stock, contentHeadroom: 1))?
            .paper(for: stock).deliversCodeValues ?? false
    }

    /// The developed picture on the clipboard, as the Mac app's Copy Photo puts it: the print as
    /// it stands, in 8-bit Display P3.
    private func copyImage(_ parameters: [String: Any]) throws -> [String: Any] {
        guard let clipboard else {
            throw HostEngine.Failure(description: "This host has no clipboard.")
        }
        var still = try developStill(parameters, deep: false, hdr: false)
        still.metadata = .strip
        let copied = try clipboard.copy(still)
        return ["width": copied.width, "height": copied.height]
    }

    /// What the export dialog may offer for this edit: HDR only where the platform writes it and
    /// the film delivers light above display white (`supportsHDRDelivery`), as the Mac app's
    /// export sheet decides.
    private func exportOptions(_ parameters: [String: Any]) throws -> [String: Any] {
        let prepared = try prepare(JSONSerialization.data(withJSONObject: parameters))
        // The sizes the sheet offers, `{id, width, height}` of the cropped picture: those past the
        // developer's memory limit are unavailable, as the Mac app's export sheet marks them.
        let exact = parameters["photoQuality"] as? String != "fast"
        let unavailable = (parameters["sizes"] as? [[String: Any]] ?? []).compactMap { size -> String? in
            guard let id = size["id"] as? String, let width = size["width"] as? Int,
                  let height = size["height"] as? Int, width > 0, height > 0 else { return nil }
            return engine.canDevelop(width: width, height: height, edit: prepared.edit,
                                     contentHeadroom: prepared.image.contentHeadroom,
                                     exactMath: exact) ? nil : id
        }
        return [
            "metadata": HostMetadataPolicy.allCases.map(\.rawValue),
            "hdr": (HostPlatform.current.encoder?.writesHDR ?? false)
                && deliversHDR(prepared.edit),
            "printHDREnabled": resolvedPrintHDR(for: prepared.edit).enabled,
            "hdrFormats": Array(Self.hdrStillTypes).sorted(),
            "unavailable": unavailable,
            // A Cineon Log edit is a negative scan in code values: it exports as DPX.
            "dpx": deliversCodeValues(prepared.edit),
        ]
    }

    /// All still MIME types capable of carrying full-headroom HDR output.
    static let hdrStillTypes: Set<String> = [
        "image/heic", "image/jpeg", "image/png", "image/avif", "image/jxl",
        "image/x-exr", "image/tiff",
    ]

    struct ResolvedPrintHDR {
        var enabled: Bool
        var headroom: Float
        var shoulder: Float
        var specularExpansion: Float
        var highlightChroma: Float
        var sdrRollOff: Float
        var sdrTrimEV: Float
        var deliversHDR: Bool
    }

    func resolvedPrintHDR(for edit: WebNativeEdit) -> ResolvedPrintHDR {
        let stock = engine.stock(edit.edit.stock) ?? .noFilm
        guard let opts = try? engine.options(edit, stock: stock, contentHeadroom: 1) else {
            return ResolvedPrintHDR(enabled: false, headroom: 3.0, shoulder: 0.5,
                                    specularExpansion: 0, highlightChroma: 0.65,
                                    sdrRollOff: 0.5, sdrTrimEV: 0, deliversHDR: false)
        }
        let paper = opts.paper(for: stock)
        let enabled = opts.printHDREnabled && paper.supportsPrintHDR
        let delivers = edit.edit.stock == nil ? true : opts.supportsHDRDelivery(for: stock)
        return ResolvedPrintHDR(
            enabled: enabled,
            headroom: min(max(opts.printHDRHeadroom, 0.5), 4.0),
            shoulder: min(max(opts.printHDRShoulder, 0), 1),
            specularExpansion: min(max(opts.printHDRSpecularExpansion, -1), 2),
            highlightChroma: min(max(opts.printHDRHighlightChroma, 0), 1),
            sdrRollOff: min(max(opts.printHDRSDRRollOff, 0), 1),
            sdrTrimEV: min(max(opts.printHDRSDRTrimEV, -1), 1),
            deliversHDR: delivers
        )
    }

    func deliversHDR(_ edit: WebNativeEdit) -> Bool {
        resolvedPrintHDR(for: edit).deliversHDR
    }

    /// The whole frame of a render request at its delivered size, print frame included: 8-bit
    /// Display P3, or 16-bit when `deep`, and the extended-linear HDR master beside it when `hdr`
    /// and the edit delivers HDR.
    private func developStill(_ parameters: [String: Any], deep: Bool, hdr: Bool,
                              hdrTransfer: HDRTransferFunction = .pq,
                              exrDepth: HDREXRBitDepth = .half16,
                              hdrGamut: HDRColorGamut = .rec2020,
                              colorSpace: StillColorSpace = .displayP3) throws
        -> HostStill {
        var body = parameters
        body["viewport"] = nil
        let prepared = try prepare(JSONSerialization.data(withJSONObject: body), finished: true)
        let scene = try sceneFor(prepared.image, geometry: prepared.geometry, sizes: prepared.sizes)
        let engineOverride = (parameters["renderEngine"] as? String)
            .flatMap { $0.isEmpty ? nil : HostRenderEngine(rawValue: $0) }
        return try developStill(stillJob(prepared, scene: scene, body: body), deep: deep, hdr: hdr,
                                exact: parameters["photoQuality"] as? String != "fast",
                                hdrTransfer: hdrTransfer, exrDepth: exrDepth, hdrGamut: hdrGamut,
                                colorSpace: colorSpace, engineOverride: engineOverride)
    }

    /// A still ready to develop: its framed scene, and the edit a print frame around it decides.
    struct StillJob {
        var scene: [Float]
        var width: Int
        var height: Int
        var edit: WebNativeEdit
        var plan: HostFrames.Plan?
        var contentHeadroom: Float
        var capture: [String: Any]?
        var cameraSensor: CameraSensorObservation?
        var negativePictureQuadInOutput: [SIMD2<Float>]?
        var fullOutputSize: (Int, Int) = (0, 0)
        var frameCrop: PrintFramePlacement.Rect?
        var cameraHighlightRollOff: Bool = false
    }

    func stillJob(_ prepared: Prepared, scene: [Float], body: [String: Any]) throws -> StillJob {
        var body = body
        let fullOutputSize = prepared.sizes.output
        var (width, height) = fullOutputSize
        let plan = try (body["printFrame"] as? [String: Any]).flatMap {
            try HostFrames.plan($0, width: width, height: height)
        }
        var scene = scene
        if let crop = plan?.crop {
            HostFrames.cropped(&body, to: crop, width: width, height: height)
            scene = PrintFramePlacement.cropped(scene, width: width, to: crop)
            (width, height) = (Int(crop.width), Int(crop.height))
        }
        var edit = prepared.edit
        if let plan {
            HostFrames.settings(&body, for: plan)
            edit = try prepared.edit(body)
        }
        let cameraRollOff = prepared.geometry.cameraBrightness
            && prepared.image.cameraBrightnessEV != nil
            && edit.edit.stock == nil && edit.edit.negative == nil
        return StillJob(scene: scene, width: width, height: height, edit: edit, plan: plan,
                        contentHeadroom: prepared.image.contentHeadroom,
                        capture: prepared.image.captureMetadata,
                        cameraSensor: prepared.image.cameraSensor,
                        negativePictureQuadInOutput: prepared.negativePictureQuadInOutput,
                        fullOutputSize: fullOutputSize,
                        frameCrop: plan?.crop,
                        cameraHighlightRollOff: cameraRollOff)
    }

    /// Develops a still job. Photo Quality: exact film math unless the page asks for Fast, as the
    /// Mac app exports.
    func developStill(_ job: StillJob, deep: Bool, hdr: Bool, exact: Bool,
                      hdrTransfer: HDRTransferFunction = .pq,
                      exrDepth: HDREXRBitDepth = .half16,
                      hdrGamut: HDRColorGamut = .rec2020,
                      colorSpace: StillColorSpace = .displayP3,
                      engineOverride: HostRenderEngine? = nil) throws -> HostStill {
        // A standard-range file is the print with HDR Output off, whatever its format or colours.
        var job = job
        if !hdr { job.edit.profileRequest.controls?["printHdrEnabled"] = .flag(false) }
        // A Film Border develops its whole strip, as the preview does.
        let strip = job.plan.flatMap { HostFrames.strip($0, width: job.width, height: job.height) }
        let unexposedEdge = try strip.flatMap {
            try engine.unexposedEdge(job.scene, width: job.width, height: job.height, margins: $0,
                                     edit: job.edit, contentHeadroom: job.contentHeadroom)
        }
        let scene = strip.map {
            UnexposedEdge.extended(job.scene, width: job.width, height: job.height, margins: $0)
        } ?? job.scene
        let (width, height) = (job.width + (strip.map { $0.left + $0.right } ?? 0),
                               job.height + (strip.map { $0.top + $0.bottom } ?? 0))
        let activeEngine = engineOverride ?? engine.renderEngine
        func develop(_ format: HostEngine.PixelFormat) throws -> [UInt8] {
            let stride = format == .rgba8DisplayP3 ? 4 : 16
            var pixels = [UInt8](repeating: 0, count: width * height * stride)
            try pixels.withUnsafeMutableBytes { buffer in
                try engine.develop(scene, width: width, height: height,
                                   contentHeadroom: job.contentHeadroom,
                                   edit: job.edit, exactMath: exact, unexposedEdge: unexposedEdge,
                                   cameraSensor: job.cameraSensor,
                                   engineOverride: engineOverride,
                                   cameraHighlightRollOff: job.cameraHighlightRollOff
                                       && format == .rgba8DisplayP3,
                                   into: .init(maxEdge: 0, format: format,
                                               pixels: buffer.baseAddress!,
                                               rowBytes: width * stride, capacity: buffer.count))
            }
            return pixels
        }
        let stock = engine.stock(job.edit.edit.stock)
        let hdrSpec = resolvedPrintHDR(for: job.edit)
        let options = stock.flatMap { try? engine.options(job.edit, stock: $0, contentHeadroom: 1) }
        let knee = stock.flatMap { options?.sdrShoulderKnee(for: $0) } ?? FilmSDRDelivery.boundedShoulderKnee
        let wantsHDR = hdr && (hdrSpec.deliversHDR || !deliversCodeValues(job.edit))
        let deliverHDRMaster = hdr && hdrSpec.deliversHDR
        // An HDR file's own rendition says its colours, and a Cineon Log scan has none.
        let colorSpace = hdr || deliversCodeValues(job.edit) ? .displayP3 : colorSpace
        // One develop in linear light serves deep files, OpenEXR, 32-bit float TIFF, HDR gain maps,
        // and every colour space but the preview's own.
        var linear = (deep || wantsHDR || colorSpace != .displayP3)
            ? try develop(.rgba32FloatLinearP3).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            : nil
        if deliverHDRMaster, var lin = linear, hdrSpec.enabled && (activeEngine != .vogel || stock == nil) {
            let isBoundedPrint: Bool = {
                guard let stock,
                      let opts = try? engine.options(job.edit, stock: stock, contentHeadroom: job.contentHeadroom) else {
                    return false
                }
                let p = opts.paper(for: stock)
                return !p.supportsHDRDelivery(for: stock)
                    || p.levelsPositive(for: stock, digitalReference: opts.digitalReference)
            }()
            HDRFilmicDelivery.applyPrintHDR(
                linearDisplayP3: &lin, width: width, height: height,
                headroomStops: hdrSpec.headroom,
                shoulder: hdrSpec.shoulder,
                specularExpansion: hdrSpec.specularExpansion,
                highlightChroma: hdrSpec.highlightChroma,
                extendBoundedPrint: isBoundedPrint)
            linear = lin
        }
        if var lin = linear, job.edit.edit.negative != nil {
            let fullOut = (job.fullOutputSize.0 > 0 && job.fullOutputSize.1 > 0)
                ? job.fullOutputSize : (job.width, job.height)
            Self.clampNegativeOuterFrameIfNeeded(
                linearDisplayP3: &lin,
                width: width, height: height,
                quadInOutput: job.negativePictureQuadInOutput,
                fullOutputSize: fullOut,
                frameCrop: job.frameCrop,
                stripMargins: strip,
                scanScene: job.edit.negativeReading != nil ? scene : nil,
                calibration: job.edit.negativeReading?.calibration
            )
            linear = lin
        }
        // Matched SDR rendition honoring user's SDR Trim & SDR Roll-Off for ISO 21496-1 base images!
        let sdrPixels: HostStill.Pixels
        if deliverHDRMaster, let lin = linear {
            let matchedSDR = HDRFilmicDelivery.makeMatchedSDRBase(
                fromHDRLinearDisplayP3: lin, width: width, height: height,
                sdrRollOff: hdrSpec.sdrRollOff, sdrTrimEV: hdrSpec.sdrTrimEV)
            sdrPixels = .display16(HostExport.display16(linear: matchedSDR, width: width, height: height, knee: 1.0))
        } else if deep || colorSpace != .displayP3, let lin = linear {
            var deepLin = lin
            if job.cameraHighlightRollOff {
                ColorScience.applyCameraHighlightRollOff(&deepLin, pixelCount: width * height)
            }
            let deepKnee = job.cameraHighlightRollOff ? 1.0 : knee
            if deliversCodeValues(job.edit) {
                sdrPixels = .display16(HostExport.signal16(deepLin, width: width, height: height))
            } else if colorSpace == .displayP3 {
                sdrPixels = .display16(HostExport.display16(linear: deepLin, width: width,
                                                            height: height, knee: deepKnee))
            } else {
                sdrPixels = HostExport.pixels(linear: deepLin, width: width, height: height,
                                              knee: deepKnee, in: colorSpace, deep: deep,
                                              seed: UInt32(truncatingIfNeeded: options?.seed ?? 0))
            }
        } else {
            sdrPixels = .display8(try develop(.rgba8DisplayP3))
        }
        var still = HostStill(
            pixels: sdrPixels,
            width: width, height: height,
            colorSpace: colorSpace,
            hdrTransfer: hdrTransfer,
            exrDepth: exrDepth,
            hdrGamut: hdrGamut,
            hdrHeadroomStops: hdrSpec.headroom,
            frame: job.plan?.configuration, frameEdge: strip,
            capture: job.capture)
        if deliverHDRMaster, let lin = linear {
            still.hdrLinear = lin
        } else if hdr && !deliversCodeValues(job.edit), let lin = linear {
            // OpenEXR / linear float requested on an SDR edit still carries linear light cleanly.
            still.hdrLinear = lin
        }
        return still
    }

    private let lensPlanLock = NSLock()
    private var lensPlans: [(key: String, plan: WebLensRequest.Plan)] = []
    private let lensProfiles = InstalledLensProfiles()

    /// The correction for a lens setting on this photograph: the chosen or matched profile from
    /// the installed ones, then the sliders (`WebLensRequest`, as the browser plans it).
    /// The newest are kept: a scanned negative asks for its own on every develop.
    private func lensPlan(_ image: HostImage, _ lens: SceneGeometry.Lens) throws -> WebLensRequest.Plan {
        try keptLensPlan("\(lens)|\(String(describing: image.lensShot))") { installed in
            var profile = lens.profileID.flatMap { id in
                installed.catalogue.profiles.first { $0.id == id }
            } ?? image.lensShot.flatMap(installed.match)
            if lens.evened { profile = profile?.withoutVignetting }
            return try Self.makeLensPlan(
                LensAdjustment(distortion: lens.distortion, vignetting: lens.vignetting,
                               redCyan: lens.redCyan, blueYellow: lens.blueYellow),
                amount: lens.amount ?? 1, profile: profile, shot: image.lensShot)
        }
    }

    /// The resampling table of a film camera's lens, nil where it changes nothing. A profile no
    /// longer installed leaves the sliders.
    func filmLensTable(_ lens: WebNativeEdit.Negative.FilmLens) throws -> [Float]? {
        let plan = try keptLensPlan("\(lens)") { installed in
            let profile = lens.profileID.flatMap { id in
                installed.catalogue.profiles.first { $0.id == id }
            }
            return try Self.filmLensPlan(lens, profile: profile)
        }
        return plan.identity ? nil : plan.table
    }

    static func filmLensPlan(_ lens: WebNativeEdit.Negative.FilmLens, profile: LensProfile?) throws
        -> WebLensRequest.Plan {
        let apertures = Set((profile?.calibrations ?? []).compactMap(\.aperture))
        let known = lens.aperture != nil || apertures.count < 2
        return try makeLensPlan(
            lens.adjustment, amount: Double(lens.amount ?? 1),
            profile: known ? profile : profile?.withoutVignetting,
            shot: profile.map { LensShot(lensModel: $0.model, lensMaker: $0.maker, cameraModel: nil,
                                         focalLength: lens.focalLength, aperture: lens.aperture) })
    }

    private func keptLensPlan(_ setting: String,
                              _ make: (InstalledLensProfiles.Shelf) throws -> WebLensRequest.Plan) throws
        -> WebLensRequest.Plan {
        let modified = lensProfiles.modified
        let key = "\(setting)|\(modified?.timeIntervalSinceReferenceDate ?? 0)"
        if let kept = lensPlanLock.withLock({ lensPlans.first { $0.key == key } }) { return kept.plan }
        let plan = try make(lensProfiles.current())
        lensPlanLock.withLock {
            lensPlans.append((key, plan))
            if lensPlans.count > 4 { lensPlans.removeFirst() }
        }
        return plan
    }

    private static func makeLensPlan(_ adjustment: LensAdjustment, amount: Double,
                                     profile: LensProfile?, shot: LensShot?) throws
        -> WebLensRequest.Plan {
        var request: [String: Any] = [
            "adjustment": ["distortion": adjustment.distortion, "vignetting": adjustment.vignetting,
                           "redCyan": adjustment.redCyan, "blueYellow": adjustment.blueYellow],
            "amount": amount,
        ]
        if let profile {
            request["profile"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile))
        }
        if let shot {
            request["shot"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(shot))
        }
        return try JSONDecoder().decode(WebLensRequest.self,
                                        from: JSONSerialization.data(withJSONObject: request)).plan()
    }

    /// The resampling table of a lens setting on this photograph (`SceneGeometry.apply`), nil
    /// where it changes nothing.
    func lensTable(_ image: HostImage, _ lens: SceneGeometry.Lens) throws -> [Float]? {
        let plan = try lensPlan(image, lens)
        guard !plan.identity else { return nil }
        guard lens.movesOnly else { return plan.table }
        var table = plan.table
        for i in stride(from: 3, to: table.count, by: 4) { table[i] = 1 }
        return table
    }

    /// Framed scenes, least recently used first: the preview, the detail view and the film
    /// strip's thumbnails each keep their own, so one never makes another rebuild. An entry holds
    /// its photograph weakly, so a released one never answers for a new photograph at its address.
    private var scenes: [(image: Weak<HostImage>, key: String, scene: [Float])] = []
    /// The newest framed scene's key, which subject detection reads the photograph from.
    private var sceneKey: String?
    private static let sceneLimit = (count: 3, bytes: 128 << 20)
    private static let originalLimitBytes = 32 << 20
    final class Weak<Object: AnyObject> {
        weak var object: Object?
        init(_ object: Object) { self.object = object }
    }

    /// The photograph through the edit's geometry at the frame's size, scene-linear.
    /// The prepared request's picture through its geometry, scene-linear.
    func framedScene(_ prepared: Prepared) throws -> [Float] {
        try sceneFor(prepared.image, geometry: prepared.geometry, sizes: prepared.sizes)
    }

    /// A `draft` may be reduced from a smaller copy of the photograph already made, where a
    /// settled picture is always reduced from the photograph itself.
    func sceneFor(_ image: HostImage, geometry: SceneGeometry,
                  sizes: (frame: (Int, Int), output: (Int, Int)), draft: Bool = false) throws -> [Float] {
        let key = "\(ObjectIdentifier(image))|\(image.frameKey)|\(geometry)|\(sizes.frame)|\(sizes.output)"
            + (draft ? "|draft" : "")
        scenes.removeAll { $0.image.object == nil }
        if let index = scenes.firstIndex(where: { $0.key == key && $0.image.object === image }) {
            let hit = scenes.remove(at: index)
            scenes.append(hit)
            sceneKey = key
            return hit.scene
        }
        let scene = try makeScene(image, geometry: geometry, sizes: sizes, draft: draft)
        scenes.append((Weak(image), key, scene))
        sceneKey = key
        while scenes.count > Self.sceneLimit.count || scenes.count > 1
            && scenes.reduce(0, { $0 + $1.scene.count * 4 }) > Self.sceneLimit.bytes {
            scenes.removeFirst()
        }
        return scene
    }

    /// The framed scene, made afresh and kept nowhere: safe off the engine thread, as a batch
    /// export makes the next photograph's while the current one develops.
    func makeScene(_ image: HostImage, geometry: SceneGeometry,
                   sizes: (frame: (Int, Int), output: (Int, Int)), draft: Bool = false) throws -> [Float] {
        let started = DispatchTime.now().uptimeNanoseconds
        defer {
            if Self.logsTimings {
                FileHandle.standardError.write(Data(String(
                    format: "fotufilm scene %dx%d%@ %.1f ms\n", sizes.output.0, sizes.output.1,
                    draft ? " draft" : "",
                    Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6).utf8))
            }
        }
        let swapped = geometry.rotation % 2 != 0
        let oriented = swapped ? (image.height, image.width) : (image.width, image.height)
        let table = try geometry.lens.flatMap { try lensTable(image, $0) }
        let scene: [Float]
        if !draft, geometry.crop != SceneGeometry.fullCrop, sizes.frame != oriented {
            // Cut from the resident working copy whenever it covers the requested frame size (at
            // least 1x output resolution), avoiding a 400–960 MB full-res decode+crop just to
            // downsample to a screen preview. Full-res exports and deep zooms still cut from native.
            let (workW, workH) = image.workingSize
            let workOriented = swapped ? (workH, workW) : (workW, workH)
            let useWorking = (workW < image.width || workH < image.height)
                && sizes.frame.0 <= workOriented.0 && sizes.frame.1 <= workOriented.1
            let srcW = useWorking ? workW : image.width
            let srcH = useWorking ? workH : image.height
            let srcOriented = useWorking ? workOriented : oriented
            let srcSizes = geometry.sizes(width: srcW, height: srcH, maxEdge: nil)
            let cut = geometry.apply(image.scene(width: srcW, height: srcH),
                                     width: srcW, height: srcH,
                                     orientedSize: srcOriented, output: srcSizes.output,
                                     lensTable: table)
            let (width, height) = srcSizes.output
            scene = (width == sizes.output.0 && height == sizes.output.1)
                ? cut
                : HostPlatform.current.resampler?.reduce(
                    cut, width: width, height: height, to: sizes.output.0, sizes.output.1)
                ?? AreaResample.reduce(cut, width: width, height: height,
                                       to: sizes.output.0, sizes.output.1)
        } else {
            // Otherwise the unrotated photograph is reduced to the frame's scale first, as the
            // Mac app decodes it, so the one bilinear resample never skips pixels.
            let frameWidth = swapped ? sizes.frame.1 : sizes.frame.0
            let frameHeight = swapped ? sizes.frame.0 : sizes.frame.1
            let reduced = image.scene(width: frameWidth, height: frameHeight, draft: draft)
            scene = geometry.isIdentity && (frameWidth, frameHeight) == sizes.output
                ? reduced
                : geometry.apply(reduced, width: frameWidth, height: frameHeight,
                                 orientedSize: oriented, output: sizes.output, lensTable: table,
                                 draft: draft)
        }
        if let failure = image.takeFailure?() { throw failure }
        // Camera Brightness is a pure linear gain (verified identical to CIRAWFilter.exposure and
        // LibRaw baseline gain across all cameras), so toggling it requires zero RAW re-decode.
        if geometry.cameraBrightness, let stops = image.cameraBrightnessEV, stops != 0 {
            let gain = exp2(stops)
            var lifted = scene
            for index in stride(from: 0, to: lifted.count, by: 4) {
                lifted[index] *= gain
                lifted[index + 1] *= gain
                lifted[index + 2] *= gain
            }
            return lifted
        }
        return scene
    }

    // MARK: Answers

    /// An answer that is a bare JSON value rather than an object.
    func answer(value: Any) throws -> Answer {
        Answer(json: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
               payload: [])
    }

    func answer(_ body: [String: Any], images: [String: [UInt8]] = [:]) throws -> Answer {
        var body = body
        var payload: [UInt8] = []
        var ranges: [String: [Int]] = [:]
        for (name, bytes) in images.sorted(by: { $0.key < $1.key }) {
            // Page views of the payload start on 64-byte boundaries, as the bridge aligns it.
            while payload.count % 64 != 0 { payload.append(0) }
            ranges[name] = [payload.count, bytes.count]
            payload += bytes
        }
        if !ranges.isEmpty { body["payloads"] = ranges }
        return Answer(json: try JSONSerialization.data(withJSONObject: body), payload: payload)
    }
}

extension WebNativeEdit {
    /// A gauge nobody picked follows the frame the photograph's camera exposed, the nearest film
    /// format to it, as the Mac app develops it (`EditState.resolvedFormat(sensor:)`).
    func following(_ sensor: SensorFrame?) -> WebNativeEdit {
        guard profileRequest.format == nil, let sensor else { return self }
        var edit = self
        edit.profileRequest.format = sensor.gauge.id
        return edit
    }
}
