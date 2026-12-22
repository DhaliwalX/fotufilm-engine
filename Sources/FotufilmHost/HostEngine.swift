import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmEditModel)
import FotufilmEditModel
#endif

/// A decoded photograph and the reduced copies previews have asked for.
public final class HostImage {
    public let width: Int
    public let height: Int
    /// The range above diffuse white the source records. A video's follows the interpretation
    /// its edit chooses.
    var contentHeadroom: Float
    /// The lens the file records, for matching a correction profile.
    var lensShot: LensShot?
    /// The file's capture records (camera, exposure, lens, place) in the decoder's own form, for
    /// the encoder to carry into exports.
    var captureMetadata: [String: Any]?
    /// How the photograph was taken, for the editor to state.
    var captureSummary: HostCaptureSummary?
    /// Scene-linear RGBA in the engine's working space, alpha flattened over black: the
    /// photograph, or a working copy of it (`decodeLarger`). Empty when purged while idle;
    /// restored transparently via `reloadWorking` on next access.
    private var scene: [Float]
    /// The scene's own size: the photograph's, or its working copy's.
    private let sceneWidth: Int, sceneHeight: Int
    /// Where the scene is a working copy smaller than the photograph, as a phone or desktop
    /// editor holds a large camera RAW: decodes the file again for a size the copy cannot cover
    /// (full-resolution export or deep desktop zoom).
    var decodeLarger: ((_ longEdge: Int) throws -> (rgba: [Float], width: Int, height: Int))?
    /// Reloads the working copy from disk after `purgeResidentPixels()` evicted it while idle.
    var reloadWorking: (() throws -> (rgba: [Float], width: Int, height: Int))?
    /// True on desktop working copies so magnified 100%–400% detail views can still request full
    /// resolution via `decodeLarger`, while mobile keeps zoom bounded to `workingLongEdge`.
    var allowsFullZoom = false
    /// A video's pixels: the frame the current request selected, decoded at the size asked for.
    private let frames: ((_ width: Int, _ height: Int) -> [Float])?
    /// Names the pixels `frames` delivers now, so caches keyed on the image see a new frame.
    var frameKey = ""
    /// How the selected frame develops: its number, which moves the grain, and whether
    /// interactive playback asked for the realtime schedule.
    var pace: (frameIndex: UInt64, realtime: Bool) = (0, false)
    /// The movie a video's image shows, kept alive by it.
    var video: HostVideo?
    /// Whether the source is camera RAW, and the file it was read from in place: what Export
    /// Original copies, as the Mac app's does.
    var isRAW = false
    var originalFile: URL?
    /// The frame the file says its camera exposed, which a gauge nobody picked follows.
    var sensorFrame: SensorFrame?
    /// Measured camera spectral observation from RAW ingest, carried into Vogel Tier 1B exposure.
    public var cameraSensor: CameraSensorObservation?
    /// What a scanned negative's file says of its camera and of how it was decoded
    /// (`HostScanDecoder.decodeScan`), nil where the decoder cannot say.
    var scanSource: NegativeScanCapture?
    /// For untagged integer scanned negatives (no ICC profile or PNG colour chunks, non-RAW,
    /// non-float), the source file's bits per sample (`8` or `16`); `nil` when the file stated its
    /// colour encoding.
    var untaggedScanBitDepth: Int?
    /// True when an untagged integer scan was initially rasterized with linear sample transfer
    /// (`linearSamples: true`, i.e. 16-bit untagged); false when decoded as sRGB (8-bit untagged).
    var scanDecodedAsLinear = false
    /// Decodes the file again no larger than needed for a long edge (twice it, for a RAW's
    /// demosaic), as the Mac app decodes an uncropped preview; nil where it reduces the full decode.
    var decodeReduced: ((_ longEdge: Int) throws -> (rgba: [Float], width: Int, height: Int))?
    /// Stops Camera Brightness adds to this camera RAW so it matches the camera's own rendering;
    /// nil when not a camera RAW photograph (or for scanned negatives and plain reads).
    var cameraBrightnessEV: Float?
    /// Decodes a camera RAW again with none of the camera's corrections (RAW Corrections off):
    /// no lens distortion or vignetting correction, and where the decoder can, the whole sensor
    /// area instead of the camera's crop. Made on first use and kept with this one.
    var decodeUncorrected: (() throws -> HostImage)?
    private var uncorrectedImage: HostImage?
    private let lock = NSLock()
    /// The most recent reductions, least recently used first: the settled preview, a moving
    /// edit's drafts and the film strip's thumbnails. A draft was made from another reduction.
    private var reductions: [(width: Int, height: Int, rgba: [Float], draft: Bool)] = []

    /// The photograph without the camera's corrections, or nil where it has none to leave out.
    func uncorrected() throws -> HostImage? {
        lock.lock()
        defer { lock.unlock() }
        if let uncorrectedImage { return uncorrectedImage }
        guard let decodeUncorrected else { return nil }
        let made = try decodeUncorrected()
        if made.cameraBrightnessEV == nil { made.cameraBrightnessEV = cameraBrightnessEV }
        uncorrectedImage = made
        return made
    }

    /// What the editor's image descriptor says about the source.
    var descriptor: [String: Any] {
        var descriptor: [String: Any] = ["naturalWidth": width, "naturalHeight": height]
        if contentHeadroom > 1 { descriptor["hdr"] = ["headroom": contentHeadroom] }
        if let video { descriptor["video"] = video.descriptor }
        if let capture = captureSummary?.descriptor { descriptor["capture"] = capture }
        if let originalFile { descriptor["original"] = ["name": originalFile.lastPathComponent] }
        if let cameraBrightnessEV {
            descriptor["cameraBrightness"] = ["ev": Double(cameraBrightnessEV)]
        }
        // The editor's format picker says what an unpicked gauge follows, as the Mac app's does.
        if let sensorFrame {
            descriptor["sensor"] = ["gauge": sensorFrame.gauge.id, "frameSize": sensorFrame.frameSize]
        }
        return descriptor
    }

    /// Scene light as the screen shows the photograph before any film: Display P3. When
    /// `rollOffHighlights` is true (a lifted camera RAW in Compare Original or import preview),
    /// applies the hue-preserving photographic SDR highlight roll-off above the knee so raised
    /// skies never clip.
    func display(_ scene: [Float], width: Int, height: Int,
                 rollOffHighlights: Bool = false) -> [UInt8] {
        var display = [Float](repeating: 1, count: width * height * 4)
        for i in 0..<(width * height) {
            var p3 = ColorScience.linearRec2020ToDisplayP3(
                SIMD3(scene[i * 4], scene[i * 4 + 1], scene[i * 4 + 2]))
            if rollOffHighlights {
                p3 = ColorScience.cameraHighlightRollOff(p3)
            }
            display[i * 4] = p3.x
            display[i * 4 + 1] = p3.y
            display[i * 4 + 2] = p3.z
        }
        return DisplayEncoding.encode8(display, width: width, height: height, knee: 1, seed: 0)
    }

    public init(rgba: [Float], width: Int, height: Int, contentHeadroom: Float,
                alreadyOpaque: Bool = false) {
        precondition(rgba.count >= width * height * 4)
        if alreadyOpaque {
            self.scene = rgba
        } else {
            var scene = rgba
            PremultipliedAlpha.flatten(&scene, over: .zero)
            self.scene = scene
        }
        self.width = width
        self.height = height
        sceneWidth = width
        sceneHeight = height
        self.contentHeadroom = contentHeadroom
        frames = nil
    }

    /// A photograph of `width` × `height` held as a smaller working copy, `rgba` of `workingWidth`
    /// × `workingHeight`; `decodeLarger` delivers what the copy cannot.
    init(working rgba: [Float], width workingWidth: Int, height workingHeight: Int,
         naturalWidth width: Int, naturalHeight height: Int, contentHeadroom: Float,
         alreadyOpaque: Bool = false) {
        precondition(rgba.count >= workingWidth * workingHeight * 4)
        if alreadyOpaque {
            self.scene = rgba
        } else {
            var scene = rgba
            PremultipliedAlpha.flatten(&scene, over: .zero)
            self.scene = scene
        }
        self.width = width
        self.height = height
        sceneWidth = workingWidth
        sceneHeight = workingHeight
        self.contentHeadroom = contentHeadroom
        frames = nil
    }

    /// The dimensions of the resident working copy (equal to `(width, height)` for full images).
    var workingSize: (width: Int, height: Int) { (sceneWidth, sceneHeight) }

    /// The longest edge developed from what is held, without decoding the file again: a working
    /// copy's, so a magnified view stops there rather than decoding the whole photograph.
    var workingLongEdge: Int? { decodeLarger == nil ? nil : max(sceneWidth, sceneHeight) }

    /// Approximate resident pixel bytes currently held by this image.
    var residentBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        let main = scene.count * 4
        let red = reductions.reduce(0) { $0 + $1.rgba.count * 4 }
        let uncorr = uncorrectedImage?.residentBytes ?? 0
        return main + red + uncorr
    }

    /// Frees cached reductions and (for disk-backed images with `reloadWorking`) the main working
    /// pixel array so idle open documents consume near-zero memory while staying seamlessly open.
    func purgeResidentPixels() {
        lock.lock()
        reductions.removeAll(keepingCapacity: false)
        uncorrectedImage = nil
        if reloadWorking != nil {
            scene.removeAll(keepingCapacity: false)
        }
        lock.unlock()
    }

    private func ensureWorkingScene() -> [Float] {
        lock.lock()
        if !scene.isEmpty || frames != nil {
            let current = scene
            lock.unlock()
            return current
        }
        let reload = reloadWorking
        lock.unlock()
        guard let reload, let loaded = try? reload() else {
            return [Float](repeating: 0, count: sceneWidth * sceneHeight * 4)
        }
        var rgba = loaded.rgba
        if loaded.width != sceneWidth || loaded.height != sceneHeight {
            rgba = AreaResample.reduce(rgba, width: loaded.width, height: loaded.height,
                                       to: sceneWidth, sceneHeight)
        }
        lock.lock()
        if scene.isEmpty { scene = rgba }
        let current = scene
        lock.unlock()
        return current
    }

    /// An image whose pixels are produced on demand at the size asked for, as a video's frames.
    init(width: Int, height: Int, contentHeadroom: Float,
         frames: @escaping (_ width: Int, _ height: Int) -> [Float]) {
        scene = []
        self.width = width
        self.height = height
        sceneWidth = width
        sceneHeight = height
        self.contentHeadroom = contentHeadroom
        self.frames = frames
    }

    public func renderSize(maxEdge: Int) -> (width: Int, height: Int) {
        AreaResample.size(width: width, height: height, maxEdge: maxEdge)
    }

    /// The photograph reduced to a size, kept for the next ask. A `draft` is reduced by area from
    /// the smallest reduction already made that covers it, where there is one.
    func scene(width targetWidth: Int, height targetHeight: Int, draft: Bool = false) -> [Float] {
        if let frames { return frames(targetWidth, targetHeight) }
        if targetWidth == sceneWidth && targetHeight == sceneHeight { return ensureWorkingScene() }
        // Larger than a working copy: decoded again for this ask (an export or deep zoom) and not
        // kept on the image. A pixel over is the two sizes' rounding, which the copy covers.
        if let decodeLarger, targetWidth > sceneWidth + 1 || targetHeight > sceneHeight + 1 {
            let larger = (try? decodeLarger(max(targetWidth, targetHeight)))
                ?? (rgba: ensureWorkingScene(), width: sceneWidth, height: sceneHeight)
            if larger.width == targetWidth && larger.height == targetHeight { return larger.rgba }
            return AreaResample.reduce(larger.rgba, width: larger.width, height: larger.height,
                                       to: targetWidth, targetHeight)
        }
        lock.lock()
        if let index = reductions.firstIndex(where: {
            $0.width == targetWidth && $0.height == targetHeight && (draft || !$0.draft)
        }) {
            let cached = reductions.remove(at: index)
            reductions.append(cached)
            lock.unlock()
            return cached.rgba
        }
        let covering = draft
            ? reductions.filter { $0.width >= targetWidth && $0.height >= targetHeight && !$0.draft }
                .min { $0.width < $1.width }
            : nil
        lock.unlock()
        let source: (rgba: [Float], width: Int, height: Int) = covering.map { ($0.rgba, $0.width, $0.height) }
            ?? (try? decodeReduced?(max(targetWidth, targetHeight)))
            ?? (ensureWorkingScene(), sceneWidth, sceneHeight)
        // A draft takes the plain area reduction: the platform's resampler may build a filter for
        // every new ratio, and a moving edit asks for a new size at every step.
        let reduced = source.width == targetWidth && source.height == targetHeight
            ? source.rgba
            : (draft ? nil : HostPlatform.current.resampler)?.reduce(
                source.rgba, width: source.width, height: source.height,
                to: targetWidth, targetHeight)
            ?? AreaResample.reduce(source.rgba, width: source.width, height: source.height,
                                   to: targetWidth, targetHeight)
        lock.lock()
        reductions.removeAll { $0.width == targetWidth && $0.height == targetHeight }
        reductions.append((targetWidth, targetHeight, reduced, covering != nil))
        if reductions.count > 2 { reductions.removeFirst() }
        lock.unlock()
        return reduced
    }
}

/// Selectable rendering engine exposed in app Settings.
/// Switching to `.vogel` runs strictly on the Vogel GPU engine with zero silent fallback.
public enum HostRenderEngine: String, CaseIterable, Sendable {
    case halide = "halide"
    case vogel = "vogel"
}

/// What the C interface's engine handle holds: the loaded films and one develop at a time.
public final class HostEngine {
    public enum PixelFormat: Int32 {
        case rgba8DisplayP3 = 0
        case rgba32FloatLinearP3 = 1
    }

    public struct Failure: Error, CustomStringConvertible {
        public var description: String
        public var cancelled = false
    }

    public struct Target {
        public var maxEdge: Int
        public var format: PixelFormat
        public var pixels: UnsafeMutableRawPointer
        public var rowBytes: Int
        public var capacity: Int
    }

    /// The web editor's backend calls, answered against this engine.
    public private(set) lazy var service = HostService(engine: self)

    private let renderLock = NSLock()
    private let stateLock = NSLock()
    /// Each cancel scope's count of cancels, by `CancelScope.rawValue`.
    private var generations: [UInt64] = [0, 0]
    private var loadedStocks: [String: FilmStock] = [:]
    /// The kernel schedules warm-up has compiled, so films added later compile only new ones.
    private var warmedSchedules = Set<Int32>()
    /// The films warm-up has still to prepare, and whether it is under way.
    private var filmsToWarm: [String] = []
    private var warming = false

    /// The platform's Halide developer (GPU or portable CPU); nil in a build of Vogel alone.
    private let halideDeveloper: HostDeveloper?
    /// Optional Vogel GPU developer.
    private let vogelDeveloper: HostDeveloper?
    private var selectedRenderEngine: HostRenderEngine

    private static let noHalide = Failure(description: "This build develops on Vogel only.")

    /// Returns the developer for an explicit per-request engine override (or the active engine when nil)
    /// without mutating global engine state (W9).
    func developer(for engineOverride: HostRenderEngine?) throws -> HostDeveloper {
        let target: HostRenderEngine
        if let engineOverride {
            target = engineOverride
        } else {
            stateLock.lock()
            target = selectedRenderEngine
            stateLock.unlock()
        }
        switch target {
        case .halide:
            guard let halideDeveloper else { throw Self.noHalide }
            return halideDeveloper
        case .vogel:
            guard let vogel = vogelDeveloper else {
                throw Failure(description: "Vogel GPU engine is not linked into this build (no fallback to Halide).")
            }
            #if FOTUFILM_VOGEL_ENABLED
            if let vogel = vogel as? VogelDeveloper {
                try vogel.ensureReady()
            }
            #endif
            return vogel
        }
    }

    func backendName(for engineOverride: HostRenderEngine?) -> String {
        if let engineOverride {
            switch engineOverride {
            case .halide: return halideDeveloper?.name ?? "Halide"
            case .vogel:  return vogelDeveloper?.name ?? "Vogel"
            }
        }
        return backendName
    }

    /// The currently active developer. Never falls back silently between engines.
    var developer: HostDeveloper {
        stateLock.lock()
        let active = selectedRenderEngine
        stateLock.unlock()
        switch active {
        case .halide:
            guard let halideDeveloper else {
                preconditionFailure("Halide render engine selected in a build without it.")
            }
            return halideDeveloper
        case .vogel:
            guard let vogel = vogelDeveloper else {
                preconditionFailure("Vogel render engine selected without a linked Vogel developer.")
            }
            return vogel
        }
    }

    public var renderEngine: HostRenderEngine {
        stateLock.lock()
        defer { stateLock.unlock() }
        return selectedRenderEngine
    }

    #if FOTUFILM_VOGEL_ENABLED
    func solveVogelNegativeBalance(stock: FilmStock,
                                   calibration: ApproximateNegativeScan,
                                   engineOverride: HostRenderEngine? = nil)
        -> VogelDeveloper.VogelNegativeSolution?
    {
        let target = engineOverride ?? renderEngine
        guard target == .vogel,
              let vogel = vogelDeveloper as? VogelDeveloper else { return nil }
        try? vogel.ensureReady()
        return vogel.solveNegativeBalance(stock: stock, calibration: calibration)
    }

    func unmixVogelNegativePoint(stock: FilmStock,
                                 calibration: ApproximateNegativeScan,
                                 rawNetDensity: SIMD3<Float>,
                                 engineOverride: HostRenderEngine? = nil) -> SIMD3<Float>? {
        let target = engineOverride ?? renderEngine
        guard target == .vogel,
              let vogel = vogelDeveloper as? VogelDeveloper else { return nil }
        try? vogel.ensureReady()
        return vogel.unmixNegativePoint(stock: stock, calibration: calibration,
                                        rawNetDensity: rawNetDensity)
    }

    func lastVogelScanPrintTone(engineOverride: HostRenderEngine? = nil)
        -> VogelDeveloper.VogelPrintToneTelemetry?
    {
        let target = engineOverride ?? renderEngine
        guard target == .vogel,
              let vogel = vogelDeveloper as? VogelDeveloper else { return nil }
        return vogel.latestScanPrintTone
    }
    #endif

    /// Releases idle GPU surfaces and scratch buffers when photographs are closed.
    func trimMemory() {
        #if FOTUFILM_VOGEL_ENABLED
        if let vogel = vogelDeveloper as? VogelDeveloper {
            vogel.trimMemory()
        }
        #endif
    }

    /// Computes a Lightroom-style 384-bin SDR+HDR float histogram using Vogel GPU when available,
    /// falling back to exact CPU parity for Halide / No Film.
    func computeHdrHistogram(
        linearDisplayP3: [Float],
        width: Int,
        height: Int,
        targetHeadroomStops: Float,
        displayHeadroomStops: Float,
        hdrActive: Bool,
        engineOverride: HostRenderEngine? = nil
    ) -> HostHdrHistogram {
        #if FOTUFILM_VOGEL_ENABLED
        let target = engineOverride ?? renderEngine
        if target == .vogel, let vogel = vogelDeveloper as? VogelDeveloper,
           let gpu = vogel.computeHdrHistogram(
            linearDisplayP3: linearDisplayP3, width: width, height: height,
            targetHeadroomStops: targetHeadroomStops,
            displayHeadroomStops: displayHeadroomStops,
            hdrActive: hdrActive) {
            return gpu
        }
        #endif
        return HostHdrHistogram.computeCPU(
            linearDisplayP3: linearDisplayP3, width: width, height: height,
            targetHeadroomStops: targetHeadroomStops,
            displayHeadroomStops: displayHeadroomStops,
            hdrActive: hdrActive
        )
    }

    /// Switches the active rendering engine at runtime. Selecting `"vogel"` verifies the Vogel GPU
    /// engine is ready and throws an explicit `Failure` on any error — never silently falling back.
    @discardableResult
    public func setRenderEngine(_ id: String) throws -> [String: Any] {
        guard let target = HostRenderEngine(rawValue: id) else {
            throw Failure(description: "Unknown render engine '\(id)'. Expected 'halide' or 'vogel'.")
        }
        takeRenderLock()
        defer { renderLock.unlock() }
        if target == .halide, halideDeveloper == nil { throw Self.noHalide }
        if target == .vogel {
            guard let vogel = vogelDeveloper else {
                throw Failure(description: "Vogel GPU engine is not linked into this build (no fallback to Halide).")
            }
            #if FOTUFILM_VOGEL_ENABLED
            if let vogel = vogel as? VogelDeveloper {
                try vogel.ensureReady()
            }
            #endif
        }
        stateLock.lock()
        selectedRenderEngine = target
        stateLock.unlock()
        warmUp()
        return [
            "renderEngine": target.rawValue,
            "backend": backend,
            "backendName": backendName,
        ]
    }

    /// Where this person's film packs are installed; tests use their own. `reloadFilms` reads it.
    var filmPacks: HostFilmPackLibrary? = HostPlatform.current.filmPacks

    public init() throws {
        if !HostPlatform.offersHalide {
            guard HostPlatform.current.vogelDeveloper != nil else {
                throw Failure(description: "The Vogel engine is not linked into this build.")
            }
            halideDeveloper = nil
        } else if let gpu = HostPlatform.current.developer {
            halideDeveloper = gpu
        } else if FotufilmEngine.isHalideBackendAvailable {
            halideDeveloper = HalideCPUDeveloper()
        } else {
            throw Failure(description: "The Halide engine is not linked into this build.")
        }
        vogelDeveloper = HostPlatform.current.vogelDeveloper
        selectedRenderEngine = HostPlatform.offersHalide ? .halide : .vogel
        if let envEngine = ProcessInfo.processInfo.environment["FOTUFILM_RENDER_ENGINE"]?.lowercased(),
           !envEngine.isEmpty {
            if envEngine == HostRenderEngine.vogel.rawValue {
                guard let vogel = vogelDeveloper else {
                    throw Failure(description: "FOTUFILM_RENDER_ENGINE=vogel requested, but Vogel GPU is not linked into this build.")
                }
                #if FOTUFILM_VOGEL_ENABLED
                if let vogel = vogel as? VogelDeveloper {
                    try vogel.ensureReady()
                }
                #endif
                selectedRenderEngine = .vogel
            } else if envEngine == HostRenderEngine.halide.rawValue {
                guard halideDeveloper != nil else { throw Self.noHalide }
                selectedRenderEngine = .halide
            } else {
                throw Failure(description: "Invalid FOTUFILM_RENDER_ENGINE '\(envEngine)'. Expected 'halide' or 'vogel'.")
            }
        }
        HostFilmPacks.publish(filmPacks)
        loadedStocks = FilmStock.presets
        guard !loadedStocks.isEmpty else {
            throw Failure(description: "No film stocks are installed.")
        }
        filmsToWarm = FilmStock.presetIDs
    }

    private var stocks: [String: FilmStock] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return loadedStocks
    }

    /// Reads the installed films again, after a film pack was added or removed, and warms the
    /// ones that arrived.
    func reloadFilms() {
        HostFilmPacks.publish(filmPacks)
        let presets = FilmStock.presets
        stateLock.lock()
        let previous = loadedStocks
        loadedStocks = presets
        stateLock.unlock()
        // A pack's films are warmed whenever it arrives: an updated pack may keep its ids.
        let arrived = FilmStock.presetIDs.filter {
            previous[$0] == nil || FilmStock.origin(of: $0)?.packID != nil
        }
        stateLock.lock()
        filmsToWarm.removeAll { arrived.contains($0) || presets[$0] == nil }
        filmsToWarm += arrived
        stateLock.unlock()
        warmUp()
    }

    /// Builds each film's spectral tables and compiles each distinct kernel schedule in the
    /// background, as the Mac app's `StockTableWarmup` does, so the first develop on a film costs
    /// what later ones do rather than seconds. Begun once the editor has said which engine it
    /// develops on (`prepare`), for Vogel reads its films from its own pack and needs none of it.
    /// It works between the editor's develops: it takes every core, which a playing movie's
    /// decoder needs too.
    func warmUp() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !warming, !filmsToWarm.isEmpty, selectedRenderEngine == .halide else { return }
        warming = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while true {
                while let self, self.sinceDevelop < Self.warmUpDelay {
                    Thread.sleep(forTimeInterval: 0.1)
                }
                guard let (id, stock) = self?.nextFilmToWarm() else { return }
                guard let self,
                      let request = try? JSONSerialization.data(withJSONObject: [
                        "edit": ["stock": id], "profileRequest": ["controls": [String: Any]()],
                      ]),
                      let edit = try? JSONDecoder().decode(WebNativeEdit.self, from: request),
                      let options = try? self.options(edit, stock: stock, contentHeadroom: 1),
                      let invocation = try? FilmEngineInvocation(
                        validating: stock, options: options, width: Self.warmWidth,
                        height: Self.warmHeight)
                else { continue }
                self.stateLock.lock()
                let fresh = self.warmedSchedules.insert(invocation.featureMask).inserted
                self.stateLock.unlock()
                if fresh {
                    self.halideDeveloper?.prepare(stock: stock, options: options,
                                                 width: Self.warmWidth, height: Self.warmHeight)
                }
            }
        }
    }

    /// Takes the next film from the list; nil ends the warm-up, which a return to Halide resumes.
    private func nextFilmToWarm() -> (String, FilmStock)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        while selectedRenderEngine == .halide, !filmsToWarm.isEmpty {
            let id = filmsToWarm.removeFirst()
            if let stock = loadedStocks[id] { return (id, stock) }
        }
        warming = false
        return nil
    }

    /// How many films warm-up has still to take up, and whether it is under way.
    var warmUpState: (left: Int, running: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (filmsToWarm.count, warming)
    }

    /// The seconds since the editor last asked for a develop.
    private var sinceDevelop: TimeInterval {
        turns.lock()
        defer { turns.unlock() }
        return editorWaiting > 0 ? 0 : ProcessInfo.processInfo.systemUptime - lastDevelop
    }

    private static let warmUpDelay: TimeInterval = 0.5
    private static let warmWidth = 192
    private static let warmHeight = 128

    public var backend: String { developer.kind }
    /// The name the editor shows.
    public var backendName: String { developer.name }
    public var stockIDs: [String] {
        let stocks = self.stocks
        return FilmStock.presetIDs.filter { stocks[$0] != nil }
    }

    public func describe() -> String {
        let definitions = FilmStock.presetDefinitions
        let loaded = self.stocks
        let stocks = FilmStock.presetIDs.compactMap { id -> [String: Any]? in
            guard let stock = loaded[id] else { return nil }
            var row: [String: Any] = ["id": id, "name": stock.name]
            if let format = definitions[id]?.nativeFormatID { row["nativeFormat"] = format }
            return row
        }
        let body: [String: Any] = [
            "apiVersion": 1,
            "backend": backend,
            "renderEngine": renderEngine.rawValue,
            "stocks": stocks,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// What stops a call. The editor's develops answer `cancel`, which a host calls before each
    /// newer edit; a call the host runs beside them (an export it lets go on while the person
    /// keeps editing, `"background": true`) answers only `cancelBackground`. Both still develop
    /// one at a time.
    public enum CancelScope: Int, Sendable { case foreground, background }

    /// The scope of the call running on this thread.
    @TaskLocal public static var scope: CancelScope = .foreground

    public func cancel() { cancel(.foreground) }

    public func cancelBackground() { cancel(.background) }

    private func cancel(_ scope: CancelScope) {
        stateLock.lock()
        generations[scope.rawValue] &+= 1
        stateLock.unlock()
    }

    /// The editor's develops waiting for the render lock, which a background call lets go first.
    private let turns = NSCondition()
    private var editorWaiting = 0
    private var lastDevelop = -TimeInterval.infinity

    /// Takes the render lock: a background call (an export) waits while the editor's develops do,
    /// so a person editing beside a long Export All waits for one photograph's develop at most.
    private func takeRenderLock() {
        if Self.scope == .background {
            turns.lock()
            while editorWaiting > 0 { turns.wait() }
            turns.unlock()
            renderLock.lock()
            return
        }
        turns.lock()
        editorWaiting += 1
        turns.unlock()
        renderLock.lock()
        turns.lock()
        lastDevelop = ProcessInfo.processInfo.systemUptime
        editorWaiting -= 1
        turns.broadcast()
        turns.unlock()
    }

    private func generation(_ scope: CancelScope) -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generations[scope.rawValue]
    }

    /// True until the calling thread's scope is next cancelled: how a long call (an export, a
    /// video export) and a develop see a cancel, from whichever thread asks.
    func continuation() -> () -> Bool {
        let scope = Self.scope
        let started = generation(scope)
        return { self.generation(scope) == started }
    }

    /// Develops `image` with a web render request into `target`; returns the delivered size.
    public func render(_ image: HostImage, request: Data, into target: Target) throws
        -> (width: Int, height: Int) {
        let edit: WebNativeEdit
        do { edit = try JSONDecoder().decode(WebNativeEdit.self, from: request).following(image.sensorFrame) }
        catch { throw Failure(description: "Unreadable render request: \(error)") }
        let (width, height) = image.renderSize(maxEdge: target.maxEdge)
        let bytesPerPixel = target.format == .rgba8DisplayP3 ? 4 : 16
        guard target.rowBytes >= width * bytesPerPixel,
              target.capacity >= target.rowBytes * (height - 1) + width * bytesPerPixel else {
            throw Failure(description: "The target holds less than \(width)x\(height).")
        }
        try develop(image.scene(width: width, height: height), width: width, height: height,
                    contentHeadroom: image.contentHeadroom, edit: edit,
                    cameraSensor: image.cameraSensor, into: target)
        return (width, height)
    }

    /// Develops a scene already cut to the delivered size: scene-linear Rec.2020 RGBA. A video
    /// frame names its `frameIndex`, which moves the grain from frame to frame, and interactive
    /// playback may ask for the engine's `realtime` schedule. `unexposedEdge` develops a piece of
    /// film larger than the aperture, the scene continued over it (`UnexposedEdge`).
    public func develop(_ scene: [Float], width: Int, height: Int, contentHeadroom: Float,
                        edit: WebNativeEdit, frameIndex: UInt64 = 0, realtime: Bool = false,
                        exactMath: Bool = false, unexposedEdge: UnexposedEdge.Develop? = nil,
                        cameraSensor: CameraSensorObservation? = nil,
                        engineOverride: HostRenderEngine? = nil,
                        cameraHighlightRollOff: Bool = false,
                        into target: Target) throws {
        if let reading = edit.negativeReading {
            return try printNegative(scene, width: width, height: height, reading: reading,
                                     edit: edit, engineOverride: engineOverride, into: target)
        }
        let film: FilmStock?
        if let stockID = edit.edit.stock {
            guard let stock = stocks[stockID] else {
                throw Failure(description: "Film \(stockID) is not installed.")
            }
            film = stock
        } else {
            film = nil
        }
        var options = try options(edit, stock: film ?? .noFilm, contentHeadroom: contentHeadroom)
        options.cameraSensor = cameraSensor
        if let film {
            options.unexposedEdge = unexposedEdge
            applyVogelPrintToneDefaults(&options, film: film, targetEngine: engineOverride ?? renderEngine)
        }
        try develop(scene, width: width, height: height, film: film, options: options,
                    frameIndex: frameIndex, realtime: realtime, exactMath: exactMath,
                    engineOverride: engineOverride,
                    cameraHighlightRollOff: cameraHighlightRollOff, into: target)
    }

    private func applyVogelPrintToneDefaults(_ options: inout FotufilmEngine.Options,
                                             film: FilmStock,
                                             targetEngine: HostRenderEngine) {
        guard targetEngine == .vogel else { return }
        let paper = options.paper(for: film)
        let isOpticalColorPrint = !film.isReflectionPrint && !film.isMonochrome
            && paper != .negative && paper != .cineonLog
            && (Enlarger.illuminates(stock: film, paper: paper)
                || PrinterLights.applies(stock: film, paper: paper))
        // When the user explicitly selects a Meter Region on a Vogel photograph printed to an
        // eligible medium (Digital Reference, RA-4 paper, or cinema print), activate Stage 1
        // PrintMeterGrid + Stage 2 SDRBounded so the selected region actively meters the print.
        if options.meterRectExplicit,
           options.meterRegion != nil,
           !film.isReversal, !film.isReflectionPrint,
           paper != .cineonLog,
           (paper == .screen || isOpticalColorPrint) {
            if options.printToneMode == .off {
                options.printToneMode = .global
            }
            if options.deliveryIntent == .legacy {
                options.deliveryIntent = (options.printHDREnabled && paper.supportsPrintHDR) ? .hdr : .sdrBounded
            }
        } else if isOpticalColorPrint {
            // Optical print papers and cinema release prints use the smooth log optical roll-off
            // (PrintToneMode::Fixed + SDRBounded) by default so steep paper H&D curves never crush
            // shadows or hard-clip highlights while keeping 0 EV auto-shift and 1:1 trim control.
            if options.printToneMode == .off {
                options.printToneMode = .fixed
            }
            if options.deliveryIntent == .legacy {
                options.deliveryIntent = (options.printHDREnabled && paper.supportsPrintHDR) ? .hdr : .sdrBounded
            }
        }
        if options.printHDREnabled, paper.supportsPrintHDR {
            options.deliveryIntent = .hdr
        }
    }

    /// A video frame's decoded 8-bit Display P3 codes developed in one pass, as the Mac app plays
    /// a movie, and the codes as read when `keepsCodes`; nil where the edit has no film, the film is layered, or the developer has no such
    /// road, and the frame then develops as light.
    func developDisplay8(_ codes: HostVideoCodes, width: Int, height: Int, contentHeadroom: Float,
                         edit: WebNativeEdit, frameIndex: UInt64,
                         keepsCodes: Bool,
                         engineOverride: HostRenderEngine? = nil) throws -> (developed: [UInt8], original: [UInt8]?)? {
        guard let film = stock(edit.edit.stock) else { return nil }
        var options = try options(edit, stock: film, contentHeadroom: contentHeadroom)
        applyVogelPrintToneDefaults(&options, film: film, targetEngine: engineOverride ?? renderEngine)
        guard options.transportConstruction(for: film) == nil,
              !options.paper(for: film).deliversCodeValues else { return nil }
        let shouldContinue = continuation()
        takeRenderLock()
        defer { renderLock.unlock() }
        guard shouldContinue() else {
            throw Failure(description: "Cancelled.", cancelled: true)
        }
        let dev = try developer(for: engineOverride)
        return dev.developDisplay8(codes, width: width, height: height, stock: film,
                                   options: options, frameIndex: frameIndex,
                                   keepsCodes: keepsCodes)
    }

    /// A playing movie's frame developed from its decoder's planes to 8-bit Display P3, as `develop`
    /// develops its light, or as it was shot where the edit has no film; `undeveloped` leaves the
    /// whole edit out. `tone` shows it in extended range. Nil where the developer has no such road.
    func developMovie(_ frame: HostMovieFrame, width: Int, height: Int, contentHeadroom: Float,
                      edit: WebNativeEdit, frameIndex: UInt64, undeveloped: Bool = false,
                      tone: HostMovieTone? = nil,
                      engineOverride: HostRenderEngine? = nil) throws -> [UInt8]? {
        guard edit.negativeReading == nil else { return nil }
        let film = undeveloped ? nil : stock(edit.edit.stock)
        if !undeveloped, film == nil, let missing = edit.edit.stock {
            throw Failure(description: "Film \(missing) is not installed.")
        }
        var options = undeveloped ? FotufilmEngine.Options()
            : try self.options(edit, stock: film ?? .noFilm, contentHeadroom: contentHeadroom)
        if let film {
            applyVogelPrintToneDefaults(&options, film: film, targetEngine: engineOverride ?? renderEngine)
        }
        let shouldContinue = continuation()
        takeRenderLock()
        defer { renderLock.unlock() }
        guard shouldContinue() else {
            throw Failure(description: "Cancelled.", cancelled: true)
        }
        let dev = try developer(for: engineOverride)
        var pixels = [UInt8](repeating: 0, count: width * height * (tone?.bytesPerPixel ?? 4))
        let developed = try pixels.withUnsafeMutableBytes {
            try dev.developMovie(frame, width: width, height: height, stock: film ?? .noFilm,
                                 noFilm: film == nil, options: options, frameIndex: frameIndex,
                                 knee: undeveloped ? 1 : nil, tone: tone, shouldContinue: shouldContinue,
                                 into: $0.baseAddress!)
        }
        return developed ? pixels : nil
    }

    /// The options an edit develops with on `stock`, the scene's recorded range included.
    public func options(_ edit: WebNativeEdit, stock: FilmStock,
                        contentHeadroom: Float) throws -> FotufilmEngine.Options {
        var options = try edit.options(
            for: stock,
            nativeFormatID: edit.edit.stock.flatMap { FilmStock.negativeDefinition(id: $0)?.nativeFormatID })
        options.sceneHeadroom = contentHeadroom
        return options
    }

    public func stock(_ id: String?) -> FilmStock? {
        id.flatMap { stocks[$0] ?? FilmStock.genericNegativeStocks[$0] }
    }

    /// The develop of a larger piece of film reaching `margins` beyond the photograph `scene`,
    /// on the photograph's own Auto Levels readings (`UnexposedEdge.Develop.metering`). Nil with
    /// no film.
    public func unexposedEdge(_ scene: [Float], width: Int, height: Int,
                              margins: UnexposedEdge.Margins, edit: WebNativeEdit,
                              contentHeadroom: Float) throws -> UnexposedEdge.Develop? {
        guard let stock = stock(edit.edit.stock) else { return nil }
        let options = try options(edit, stock: stock, contentHeadroom: contentHeadroom)
        return try scene.withUnsafeBufferPointer {
            try UnexposedEdge.Develop.metering($0, width: width, height: height, margins: margins,
                                               stock: stock, options: options)
        }
    }

    /// Whether the edit's film develops a frame this large within the developer's memory limit.
    /// No film streams in bands and has no limit.
    public func canDevelop(width: Int, height: Int, edit: WebNativeEdit, contentHeadroom: Float,
                           exactMath: Bool) -> Bool {
        guard let stock = stock(edit.edit.stock),
              let options = try? options(edit, stock: stock, contentHeadroom: contentHeadroom)
        else { return true }
        return developer.canDevelop(width: width, height: height, stock: stock, options: options,
                                    exactMath: exactMath)
    }

    /// Develops with an explicit film and options: a step of the pipeline walk, for instance.
    /// `film` nil develops with no film. When `cameraHighlightRollOff` is true with no film in
    /// SDR 8-bit delivery, applies `ColorScience.cameraHighlightRollOff` before quantization so a
    /// lifted camera RAW keeps smooth highlights without clipping skies.
    public func develop(_ scene: [Float], width: Int, height: Int, film: FilmStock?,
                        options: FotufilmEngine.Options, frameIndex: UInt64 = 0,
                        realtime: Bool = false, exactMath: Bool = false,
                        engineOverride: HostRenderEngine? = nil,
                        cameraHighlightRollOff: Bool = false,
                        into target: Target) throws {
        let stock = film ?? .noFilm
        let shouldContinue = continuation()
        takeRenderLock()
        defer { renderLock.unlock() }
        guard shouldContinue() else { throw Failure(description: "Cancelled.", cancelled: true) }

        let dev = try developer(for: engineOverride)
        let knee = film.map { options.sdrShoulderKnee(for: $0) } ?? FilmSDRDelivery.boundedShoulderKnee
        let seed = UInt32(truncatingIfNeeded: options.seed)
        // Cineon Log delivers code values, not light: they are shown as the signal they are, a
        // flat scan, with no shoulder and no transfer, and a float target receives them verbatim.
        let codeValues = film.map { options.paper(for: $0).deliversCodeValues } ?? false
        let rollOffNoFilm = film == nil && cameraHighlightRollOff
            && target.format == .rgba8DisplayP3 && !codeValues
        try dev.develop(
            scene, width: width, height: height, stock: stock, noFilm: film == nil,
            options: options, pace: HostDevelopPace(frameIndex: frameIndex, realtime: realtime,
                                                    exactMath: exactMath),
            encode: target.format == .rgba8DisplayP3 && !codeValues && !rollOffNoFilm,
            knee: film == nil ? nil : knee, shouldContinue: shouldContinue,
            deliver: { rows, range, encoded in
                self.deliver(rows, rows: range, width: width, encoded: encoded || codeValues,
                             knee: rollOffNoFilm ? 1 : knee, seed: seed,
                             cameraHighlightRollOff: rollOffNoFilm && !encoded, target: target)
            })
    }

    /// A scanned negative's framed scan printed as the edit's film: the scan read as the film's
    /// densities, then the edit's own print, exactly the stages a develop runs after grain.
    private func printNegative(_ scan: [Float], width: Int, height: Int,
                               reading: NegativeScanPrint.Reading, edit: WebNativeEdit,
                               engineOverride: HostRenderEngine? = nil,
                               into target: Target) throws {
        guard let stock = stock(edit.edit.stock) else {
            throw Failure(description: "Choose the film this negative was shot on.")
        }
        var baseOptions = try options(edit, stock: stock, contentHeadroom: 1)
        let targetEngine = engineOverride ?? renderEngine
        let paper = baseOptions.paper(for: stock)
        // Default v2+ scanned negatives on Vogel to Lab-Grade Digital Reference v2 / PrintMeterGrid
        // (and Stage 1 + Stage 2 optical print tone mapping for RA-4 & cinema prints).
        if targetEngine == .vogel,
           edit.edit.negative?.readsModel == true,
           !stock.isReversal, !stock.isReflectionPrint,
           paper != .cineonLog,
           (paper == .screen || Enlarger.illuminates(stock: stock, paper: paper)
            || PrinterLights.applies(stock: stock, paper: paper)) {
            if edit.edit.negative?.hasDensityWindow == true {
                baseOptions.printToneMode = .fixed
            } else if baseOptions.printToneMode == .off {
                baseOptions.printToneMode = .global
            }
            if baseOptions.deliveryIntent == .legacy {
                baseOptions.deliveryIntent = (baseOptions.printHDREnabled && paper.supportsPrintHDR) ? .hdr : .sdrBounded
            }
        }
        if targetEngine == .vogel, baseOptions.printHDREnabled, paper.supportsPrintHDR {
            baseOptions.deliveryIntent = .hdr
        }
        let options = reading.printing(baseOptions, stock: stock)
        let knee = options.sdrShoulderKnee(for: stock)
        let seed = UInt32(truncatingIfNeeded: options.seed)
        let codeValues = options.paper(for: stock).deliversCodeValues
        let readRows: (Range<Int>, UnsafeMutableBufferPointer<Float>) -> Void = { rows, into in
            scan.withUnsafeBufferPointer {
                into.baseAddress!.update(from: $0.baseAddress! + rows.lowerBound * width * 4,
                                         count: rows.count * width * 4)
            }
        }
        if target.format == .rgba8DisplayP3 && !codeValues {
            let shouldContinue = continuation()
            takeRenderLock()
            defer { renderLock.unlock() }
            guard shouldContinue() else { throw Failure(description: "Cancelled.", cancelled: true) }
            let dev = try developer(for: engineOverride)
            if try dev.printScanEncoded8(width: width, height: height, stock: stock, options: options,
                                         calibration: reading.calibration, shouldContinue: shouldContinue,
                                         readScan: readRows,
                                         targetPixels: target.pixels, targetRowBytes: target.rowBytes) {
                return
            }
        }
        try printScan(width: width, height: height, stock: stock, options: options,
                      calibration: reading.calibration,
                      engineOverride: engineOverride,
                      readScan: readRows,
                      writeRows: { range, rows in
                          self.deliver(rows, rows: range, width: width, encoded: codeValues,
                                       knee: knee, seed: seed, target: target)
                      })
    }

    /// Prints a scanned negative's rows through the developer's print stage, one print or develop
    /// at a time, stopped by `cancel` (`HostDeveloper.printScan`).
    func printScan(width: Int, height: Int, stock: FilmStock, options: FotufilmEngine.Options,
                   calibration: ApproximateNegativeScan,
                   engineOverride: HostRenderEngine? = nil,
                   readScan: (Range<Int>, UnsafeMutableBufferPointer<Float>) -> Void,
                   writeRows: (Range<Int>, UnsafeBufferPointer<Float>) -> Void) throws {
        let shouldContinue = continuation()
        takeRenderLock()
        defer { renderLock.unlock() }
        guard shouldContinue() else { throw Failure(description: "Cancelled.", cancelled: true) }
        let dev = try developer(for: engineOverride)
        try dev.printScan(width: width, height: height, stock: stock, options: options,
                          calibration: calibration, shouldContinue: shouldContinue,
                          readScan: readScan, writeRows: writeRows)
    }

    private func deliver(_ rows: UnsafeBufferPointer<Float>, rows range: Range<Int>, width: Int,
                         encoded: Bool, knee: Float, seed: UInt32,
                         cameraHighlightRollOff: Bool = false, target: Target) {
        switch target.format {
        case .rgba8DisplayP3:
            if encoded {
                DisplayEncoding.quantize8(encoded: rows, rows: range, width: width,
                                          into: target.pixels, rowBytes: target.rowBytes, seed: seed)
            } else if cameraHighlightRollOff {
                let count = range.count * width
                var rolled = Array(UnsafeBufferPointer(start: rows.baseAddress, count: count * 4))
                ColorScience.applyCameraHighlightRollOff(&rolled, pixelCount: count)
                rolled.withUnsafeBufferPointer { buf in
                    DisplayEncoding.quantize8(linear: buf, rows: range, width: width, knee: 1,
                                              into: target.pixels, rowBytes: target.rowBytes,
                                              seed: seed)
                }
            } else {
                DisplayEncoding.quantize8(linear: rows, rows: range, width: width, knee: knee,
                                          into: target.pixels, rowBytes: target.rowBytes, seed: seed)
            }
        case .rgba32FloatLinearP3:
            for (local, y) in range.enumerated() {
                target.pixels.advanced(by: y * target.rowBytes)
                    .copyMemory(from: rows.baseAddress! + local * width * 4, byteCount: width * 16)
            }
        }
    }
}
