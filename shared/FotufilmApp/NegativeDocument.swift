import CoreGraphics
import CoreImage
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

/// A scanned negative opened in the photo editor as a document, as the desktop opens one
/// (`HostNegativeScan`): the decoded scan, never changed, and what reading it needs. The editor
/// frames it like any photograph (`FilmRender.scene`); each develop reads the framed scan as the
/// edit's film and prints it (`NegativeScanPrint.Reading`), or with no film reads it as a plain
/// positive (`PlainNegativeScan`) developed like any photograph. The edit's reading is
/// `EditState.negative`.
final class NegativeDocument: @unchecked Sendable {
    let original: Data
    let typeHint: String?
    /// The scan as decoded, its extent at the origin. An untagged scan is the scanner's raw output,
    /// read as linear samples as the desktop reads it: a merged trichromatic scan is one.
    let image: CIImage
    var size: CGSize { image.extent.size }

    init(data: Data, typeHint: String?) throws {
        original = data
        self.typeHint = typeHint
        image = try NegativeScanImport.decode(data: data, identifierHint: typeHint,
                                              linearSamples: !NegativeScanImport.statesEncoding(data))
    }

    private static let decodes = NSRecursiveLock()

    /// Runs `body`, which draws a picture from a scan, once no other thread is drawing one. Core
    /// Image's RAW decoder can stop for good when several threads draw from one scan at once, and
    /// any picture of a scan, however small, decodes it whole. Everything that draws from a scan
    /// goes through here.
    static func decoding<T>(_ body: () throws -> T) rethrows -> T {
        decodes.lock()
        defer { decodes.unlock() }
        return try body()
    }

    // MARK: - Preparation

    /// Work an app does on the scan before an edit reads it: what the work is, and the scan it
    /// makes, or nil when `shouldContinue` stopped it.
    struct Preparation: @unchecked Sendable {
        let identity: AnyHashable
        let prepare: (_ shouldContinue: (() -> Bool)?) -> CIImage?
    }

    /// How an app prepares a scan for an edit, such as taking dust off; nil, or nil from it, reads
    /// the scan as it is.
    nonisolated(unsafe) static var preparation: ((NegativeDocument, EditState) -> Preparation?)?

    /// What decides the scan an edit reads before it is framed.
    struct SourceKey: Hashable {
        var light: String?
        var prepared: AnyHashable?
    }

    func sourceKey(_ state: EditState) -> SourceKey {
        SourceKey(light: state.negative?.lightFrame,
                  prepared: Self.preparation?(self, state)?.identity)
    }

    /// The scan an edit reads: prepared by the app, then the light source it was scanned on
    /// evened out. Nil when `shouldContinue` stopped the preparation.
    func source(_ state: EditState, shouldContinue: (() -> Bool)? = nil) -> CIImage? {
        var scan = image
        if let preparation = Self.preparation?(self, state) {
            guard let prepared = Self.decoding({ preparation.prepare(shouldContinue) }) else {
                return shouldContinue?() == false ? nil : image
            }
            scan = prepared
        }
        if let id = state.negative?.lightFrame, let light = NegativeScanRoll.lightFrame(id) {
            scan = light.measured.flatten(scan)
        }
        return scan
    }

    // MARK: - Readings

    private let lock = NSLock()
    private var estimates: [EstimateKey: SIMD3<Float>] = [:]
    private var holders: [HolderKey: Holder?] = [:]
    private var measures: [(key: MeasureKey, measure: Measure)] = []
    private var previews: [(key: PreviewKey, preview: ImageBuffer)] = []

    private var readCapture: NegativeScanCapture?

    /// What the scan's file says of its camera and of how it was decoded
    /// (`NegativeScanImport.source`), which a reading through the scan's light and camera is
    /// made of. Read once, when a reading or a control first asks, whichever thread that is on.
    var capture: NegativeScanCapture {
        if let kept = lock.withLock({ readCapture }) { return kept }
        let read = Self.decoding {
            NegativeScanImport.source(data: original, identifierHint: typeHint)
        }
        lock.withLock { readCapture = read }
        return read
    }

    /// The camera the scan is read as taken with where its edit leaves that to the file
    /// (`NegativeScanCapture.readCamera`): its name, nil for the generic camera.
    var cameraName: String? { capture.readCamera.name }

    /// Whether a new edit of the scan starts with its dyes separated all the way: its camera's
    /// colour channels are measured, so the separation is worked out from what took the scan.
    /// For any other camera it is a guess at its channels and starts off, as the desktop starts
    /// it.
    var separates: Bool {
        let camera = capture.readCamera.id
        return camera != "generic" && camera != "scanner"
    }

    /// What a framing measures: the clear film it is read against, and its own densest end before
    /// any roll's colour (`ApproximateNegativeScan.denseEnd`). A reading through the scan's light
    /// and camera also measures the framing's average and the rises across its tonal steps, the
    /// stray light it takes off, which those are net of, and where the scan's holder begins,
    /// which is left out of them; and carries what the scan's file says of its camera and the
    /// frame's own clear film, before its roll's colour of it.
    struct Measure: Equatable, Sendable {
        var border: SIMD3<Float>
        var anchorRGB: SIMD3<Float>
        var clear: SIMD3<Float>?
        var dense: SIMD3<Float>?
        var midtone: SIMD3<Float>?
        var average: SIMD3<Float>?
        var slopes: SIMD2<Float>?
        var flare: SIMD3<Float> = .zero
        var frameLight: SIMD3<Float>?
        var holder: Float?
        var capture: NegativeScanCapture?

        /// What the framing gives its roll (`ApproximateNegativeScan.RollBalance.Measure`).
        var forRoll: ApproximateNegativeScan.RollBalance.Measure {
            .init(denseEnd: dense, slopes: slopes, midtone: midtone, average: average, clear: clear,
                  border: border)
        }
    }

    private struct EstimateKey: Hashable {
        var source: SourceKey
        var filmBase: Bool
    }

    private struct HolderKey: Hashable {
        var source: SourceKey
        var border: SIMD3<Float>
    }

    private typealias Holder = (light: SIMD3<Float>, stray: SIMD3<Float>, limit: Float)

    private struct MeasureKey: Equatable {
        var source: SourceKey
        var framing: FilmRender.SceneKey
        var border: [Float]?
        var borderAnchor: ApproximateNegativeScan.BorderAnchor
        var stockID: String?
        /// What of the edit's reading a measure turns on: which reading, its flare, and its
        /// roll's colour of clear film.
        var readsModel: Bool
        var flare: Float?
        var flareRGB: [Float]?
        var scanLight: NegativeScanCrosstalk.Light?
        var camera: String?
        var sharesClearFilm: Bool
        var rollClear: [Float]?
        /// The picture area the framing is measured on in place of its crop.
        var area: [[Double]]?
    }

    /// A picture the readings take their samples of: the scan it is drawn from, and the framing it
    /// is drawn under, nil for the scan whole.
    private struct PreviewKey: Equatable {
        var source: SourceKey
        var framing: FilmRender.SceneKey?
        var area: [[Double]]?
    }

    /// The whole scan at the readings' size.
    private func wholePreview(_ state: EditState) throws -> ImageBuffer {
        try readingPreview(PreviewKey(source: sourceKey(state))) { source(state) }
    }

    /// The scan at the readings' size as `key` names it, drawn from `picture`, and kept for the
    /// latest three. Readings asked for together, as a drag asks for them, take the one drawn for
    /// the first.
    private func readingPreview(_ key: PreviewKey, of picture: () -> CIImage?) throws -> ImageBuffer {
        func kept() -> ImageBuffer? {
            lock.withLock { previews.first { $0.key == key }?.preview }
        }
        if let preview = kept() { return preview }
        return try Self.decoding {
            if let preview = kept() { return preview }
            guard let picture = picture() else { throw CancellationError() }
            let preview = try Self.samples(FilmRender.downsample(picture, longEdge: Self.readingEdge))
            lock.withLock {
                previews.append((key, preview))
                if previews.count > 3 { previews.removeFirst() }
            }
            return preview
        }
    }

    /// The thinnest film of the whole scan, standing in for clear film until some is picked
    /// (`ApproximateNegativeScan.estimatedBorder`); for a reading through the scan's light and
    /// camera, the film's base where the scan shows its bare light past the film
    /// (`ApproximateNegativeScan.estimatedFilmBase`).
    func estimatedBorder(_ state: EditState) throws -> SIMD3<Float> {
        let filmBase = state.negative?.readsModel ?? false
        let key = EstimateKey(source: sourceKey(state), filmBase: filmBase)
        if let estimate = lock.withLock({ estimates[key] }) { return estimate }
        let preview = try wholePreview(state)
        guard let estimate = filmBase
            ? ApproximateNegativeScan.estimatedFilmBase(preview: preview)
            : ApproximateNegativeScan.estimatedBorder(preview: preview) else {
            throw NegativeScanImport.Failure.invalidBorder
        }
        lock.withLock { estimates[key] = estimate }
        return estimate
    }

    /// The light the whole scan's holder shows against `border`, the stray light read from it
    /// and where the holder ends (`ApproximateNegativeScan.holder`); nil where the scan shows no
    /// holder.
    private func holder(_ state: EditState, border: SIMD3<Float>) throws -> Holder? {
        let key = HolderKey(source: sourceKey(state), border: border)
        if let kept = lock.withLock({ holders[key] }) { return kept }
        let preview = try wholePreview(state)
        let found = ApproximateNegativeScan.holder(border: border, preview: preview)
        lock.withLock {
            if holders.count >= 8 { holders.removeAll() }
            holders[key] = .some(found)
        }
        return found
    }

    /// What the edit's framing measures, read on `framed`, the scan as the edit frames it.
    func measure(_ state: EditState, framed: (CIImage) -> CIImage) throws -> Measure {
        let negative = state.negative ?? .init()
        let anchor = negative.resolvedBorderAnchor
        let activeStock = state.hasFilm ? FilmStock.negativeStock(id: state.stockID) : nil
        // The framing alone: what a measure takes of the reading is named beside it, so a control
        // that only changes how the measure is printed, such as Dmax, does not read the scan again.
        var framing = FilmRender.SceneKey(state: state, longEdge: Self.readingEdge)
        framing.negative = nil
        framing.printsPlain = false
        let key = MeasureKey(source: sourceKey(state),
                             framing: framing,
                             border: negative.border, borderAnchor: anchor,
                             stockID: anchor == .backlight ? state.stockID : nil,
                             readsModel: negative.readsModel,
                             flare: negative.flare, flareRGB: negative.flareRGB,
                             scanLight: anchor == .backlight ? negative.scanLight : nil,
                             camera: anchor == .backlight ? negative.camera : nil,
                             sharesClearFilm: negative.sharesClearFilm,
                             rollClear: negative.roll?.clear,
                             area: negative.pictureArea)
        if let kept = lock.withLock({ measures.first { $0.key == key } }) { return kept.measure }
        // The frame's own clear film, and the one it is read against: on a roll, its own in
        // the roll's colour of clear film (`WebNativeEdit.Negative.clearFilm`).
        // Never apply backlight mask conversion to `estimatedBorder` — it already returns film base.
        let own: SIMD3<Float>, rawBorder: SIMD3<Float>
        let sampledBorder: Bool
        if let picked = negative.border, picked.count == 3,
           picked.allSatisfy({ $0.isFinite && $0 > 0 }) {
            own = SIMD3(picked[0], picked[1], picked[2])
            rawBorder = own
            sampledBorder = true
        } else {
            own = try estimatedBorder(state)
            rawBorder = negative.sharesClearFilm ? negative.roll?.clearFilm(own) ?? own : own
            sampledBorder = false
        }
        let border = (sampledBorder && anchor == .backlight)
            ? negative.effectiveBorder(rawBorder, stock: activeStock, source: capture,
                                       fromEstimated: false)
            : rawBorder
        // A picture area picked on the scan is measured in place of the crop, and whole
        // (`WebNativeEdit.Negative.pictureArea`): its four corners frame the scan as a
        // four-corner crop's do, whatever the edit is cropped to.
        let area = state.pictureAreaCorners
        var preview: ImageBuffer
        if area == nil, state.framesWholePicture {
            preview = try wholePreview(state)
        } else {
            let picture = PreviewKey(source: key.source, framing: framing, area: negative.pictureArea)
            preview = try readingPreview(picture) {
                guard let source = source(state) else { return nil }
                guard let corners = area else { return framed(source) }
                var framing = state
                framing.crop = nil
                framing.cornerCrop = corners
                return FilmRender.geometry(source, state: framing)
            }
        }
        var measure = Measure(border: border, anchorRGB: rawBorder,
                              clear: negative.sharesClearFilm
                                  ? ((sampledBorder && anchor == .backlight) ? border : own)
                                  : nil)
        if negative.readsModel {
            // As the desktop host measures a framing (`HostNegativeScan.measure`): the scan's
            // holder left out, then the stray light taken off.
            let holder = try self.holder(state, border: border)
            if let holder {
                preview = ApproximateNegativeScan.withoutHolder(preview, border: border,
                                                                limit: holder.limit)
            }
            if area != nil { preview = ApproximateNegativeScan.pictureArea(preview) }
            let frameLight = ApproximateNegativeScan.frameLight(preview: preview)
            let flare = negative.strayLight(
                border: border, frameLight: frameLight,
                holder: negative.measuresFlare ? holder?.stray : nil)
            if flare != .zero {
                for c in 0..<3 { for i in preview.planes[c].indices { preview.planes[c][i] -= flare[c] } }
            }
            let clear = border - flare
            measure.dense = ApproximateNegativeScan.denseEnd(border: clear, preview: preview)
            measure.midtone = ApproximateNegativeScan.midtone(border: clear, preview: preview)
            measure.average = ApproximateNegativeScan.average(border: clear, preview: preview)
            measure.slopes = ApproximateNegativeScan.tonalSlopes(border: clear, preview: preview)
            measure.flare = flare
            measure.frameLight = frameLight
            measure.holder = holder?.limit
            measure.capture = capture
        } else {
            if area != nil { preview = ApproximateNegativeScan.pictureArea(preview) }
            measure.dense = ApproximateNegativeScan.denseEnd(border: border, preview: preview)
        }
        lock.withLock {
            measures.removeAll { $0.key == key }
            measures.append((key, measure))
            if measures.count > 8 { measures.removeFirst() }
        }
        return measure
    }

    /// A framing's densest end on its roll's colour, when the edit is balanced on one.
    static func denseEnd(_ measure: Measure, state: EditState) -> SIMD3<Float>? {
        ApproximateNegativeScan.denseEnd(measure.dense, roll: state.negative?.roll)
    }

    /// The reading of a measured framing as `stock`, which prints it: as the edit's negative
    /// says to read it, the one way every surface does (`WebNativeEdit.Negative.balance`).
    static func reading(_ measure: Measure, state: EditState,
                        stock: FilmStock) throws -> NegativeScanPrint.Reading {
        let negative = state.negative ?? .init()
        return try NegativeScanPrint.Reading(
            stock: NegativeScanPrint.film(stock), border: measure.border,
            balance: negative.balance(stock: stock, border: measure.border, denseEnd: measure.dense,
                                      average: measure.average, midtone: measure.midtone,
                                      source: measure.capture, flare: measure.flare),
            flare: measure.flare, holder: measure.holder,
            chromaDenoise: negative.resolvedChromaDenoise,
            lumaDenoise: negative.resolvedLumaDenoise,
            denoiseDetail: negative.resolvedDenoiseDetail,
            denoiseSize: negative.resolvedDenoiseSize)
    }

    /// Live diagnostic snapshot for explanatory UI visuals on iPhone and iPad (both film and Plain).
    static func diagnostics(_ measure: Measure, state: EditState,
                            stock: FilmStock?) -> ApproximateNegativeScan.Diagnostics {
        let negative = state.negative ?? .init()
        if let stock {
            return negative.diagnostics(
                stock: stock, border: measure.border, anchorRGB: measure.anchorRGB,
                denseEnd: measure.dense, average: measure.average, midtone: measure.midtone,
                source: measure.capture, flare: measure.flare,
                frameLight: measure.frameLight, holderDetected: measure.holder != nil)
        }
        return negative.plainDiagnostics(
            border: measure.border, anchorRGB: measure.anchorRGB,
            denseEnd: measure.dense, average: measure.average, midtone: measure.midtone,
            source: measure.capture, flare: measure.flare,
            frameLight: measure.frameLight, holderDetected: measure.holder != nil)
    }

    /// The scan read without a film, as Normal reads it (`WebNativeEdit.Negative.plain`).
    static func plain(_ measure: Measure, state: EditState) -> PlainNegativeScan {
        (state.negative ?? .init()).plain(border: measure.border, denseEnd: measure.dense,
                                          average: measure.average, source: measure.capture,
                                          flare: measure.flare)
    }

    // MARK: - Clear film

    /// Clear film picked at `point`, a unit point from the top left of `framed`: the median over a
    /// patch a fortieth of the picture's long edge across, as the desktop samples it.
    static func sampleBorder(at point: CGPoint, in framed: CIImage) throws -> [Float] {
        let extent = framed.extent
        let side = 0.025 * max(extent.width, extent.height)
        let rect = CGRect(x: point.x - side / 2 / extent.width, y: point.y - side / 2 / extent.height,
                          width: side / extent.width, height: side / extent.height)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        let border = try decoding {
            try NegativeScanImport.sampleBorder(image: framed, rect: rect,
                                                colorSpace: NegativeScanImport.filmSpace)
        }
        return [border.x, border.y, border.z]
    }

    /// The clearest film inside `area`, a unit rectangle from the top left of `framed`, as the
    /// desktop reads a rectangle drawn over clear film
    /// (`ApproximateNegativeScan.clearestFilm`): the film's edge or the gap between two frames,
    /// with whatever picture the rectangle takes in beside it left out.
    static func sampleClearestFilm(in area: CGRect, of framed: CIImage) throws -> [Float] {
        let unit = area.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        let extent = framed.extent
        guard !unit.isNull else { throw NegativeScanImport.Failure.invalidBorder }
        let drawn = CGRect(x: extent.minX + unit.minX * extent.width,
                           y: extent.maxY - unit.maxY * extent.height,
                           width: unit.width * extent.width, height: unit.height * extent.height)
            .integral.intersection(extent)
        guard drawn.width >= 2, drawn.height >= 2 else {
            throw NegativeScanImport.Failure.invalidBorder
        }
        let preview = try samples(FilmRender.downsample(framed.cropped(to: drawn),
                                                        longEdge: readingEdge))
        guard let clear = ApproximateNegativeScan.clearestFilm(preview: preview) else {
            throw NegativeScanImport.Failure.invalidBorder
        }
        return [clear.x, clear.y, clear.z]
    }

    // MARK: - Points on the scan

    private static let coordinates = CIContext(options: [
        .workingColorSpace: NSNull(), .outputColorSpace: NSNull(),
        .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false,
    ])

    /// The point of the scan's own frame, a unit point from its top left, that the edit shows at
    /// `point` of its framed picture, also from the top left; nil outside it. Read off a picture
    /// of the scan's own coordinates framed as the edit frames the scan, so every turn, flip,
    /// straighten, tilt and crop is undone exactly as the scene does it.
    func scanPoint(ofShown point: CGPoint, state: EditState) -> CGPoint? {
        let extent = CGRect(origin: .zero, size: size)
        func ramp(to end: CGPoint, _ colour: CIColor) -> CIImage? {
            CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(cgPoint: end),
                "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 1),
                "inputColor1": colour,
            ])?.outputImage?.cropped(to: extent)
        }
        guard let across = ramp(to: CGPoint(x: size.width, y: 0),
                                CIColor(red: 1, green: 0, blue: 0, alpha: 1)),
              let up = ramp(to: CGPoint(x: 0, y: size.height),
                            CIColor(red: 0, green: 1, blue: 0, alpha: 1)) else { return nil }
        let map = FilmRender.geometry(across.applyingFilter("CIAdditionCompositing", parameters: [
            kCIInputBackgroundImageKey: up,
        ]), state: state)
        let shown = map.extent
        let x = (shown.minX + point.x * shown.width).rounded(.down)
        let y = (shown.maxY - point.y * shown.height).rounded(.down)
        guard shown.contains(CGPoint(x: x, y: y)) else { return nil }
        var pixel = [Float](repeating: 0, count: 4)
        Self.coordinates.render(map, toBitmap: &pixel, rowBytes: 16,
                                bounds: CGRect(x: x, y: y, width: 1, height: 1),
                                format: .RGBAf, colorSpace: nil)
        guard pixel[0].isFinite, pixel[1].isFinite else { return nil }
        return CGPoint(x: CGFloat(pixel[0]), y: 1 - CGFloat(pixel[1]))
    }

    /// `picture`, laid over the scan's own frame, framed as the edit frames the scan and drawn
    /// down to `longEdge`: marks made on the film, placed over the picture the edit shows.
    func framed(_ picture: CIImage, state: EditState, longEdge: Int) -> CIImage {
        let placed = picture.transformed(by: CGAffineTransform(
            scaleX: size.width / max(1, picture.extent.width),
            y: size.height / max(1, picture.extent.height)))
            .cropped(to: CGRect(origin: .zero, size: size))
        return FilmRender.downsample(FilmRender.geometry(placed, state: state), longEdge: longEdge)
    }

    // MARK: - Pictures of the negative

    private static let pictures = CIContext(options: [
        .workingColorSpace: NegativeScanImport.linearSpace, .cacheIntermediates: false,
    ])

    /// A picture of the negative itself, as it would be seen on a light box, drawn down to
    /// `longEdge`: what the editor holds up as the original.
    static func picture(of scan: CIImage, longEdge: Int) -> CGImage? {
        let picture = FilmRender.downsample(scan, longEdge: longEdge)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return decoding {
            // The context keeps what it decoded of the scan until told otherwise.
            defer { pictures.clearCaches() }
            return pictures.createCGImage(picture, from: picture.extent, format: .RGBA8,
                                          colorSpace: space)
        }
    }

    // MARK: - Films
    // MARK: - Films

    /// Up to three readings of the film base, each naming the installed negatives it could be,
    /// most likely first. Read once, on the scan as decoded.
    private(set) lazy var suggestions: [NegativeFilmSuggestions.Suggestion] = {
        var stocks: [String: FilmStock] = [:]
        for preset in StockPreset.all where NegativeScanPrint.reads(preset.stock) {
            stocks[preset.id] = preset.stock
        }
        guard let preview = try? readingPreview(PreviewKey(source: SourceKey()), of: { image }),
              let reading = NegativeFilmSuggestions.read(preview: preview) else { return [] }
        return NegativeFilmSuggestions(stocks: stocks, setup: capture.setup(light: .white))
            .suggest(reading, limit: 3)
    }()

    // MARK: - Samples

    /// The readings' long edge, as the desktop and the scan editor read a frame.
    static let readingEdge = 512

    /// Linear Rec. 2020 samples, the space a film reading takes its samples in.
    static func samples(_ image: CIImage) throws -> ImageBuffer {
        try decoding {
            try NegativeScanImport.samples(image, colorSpace: NegativeScanImport.filmSpace)
        }
    }
}

private extension EditState {
    /// Whether `FilmRender.geometry` leaves a picture as it is.
    var framesWholePicture: Bool {
        rotation % 4 == 0 && !flipH && abs(straighten) <= 0.001
            && abs(perspectiveV) <= 0.001 && abs(perspectiveH) <= 0.001
            && cornerCrop == nil && crop == nil
    }
}

/// What the frames of a roll share: the colour of its clear film, the average its pictures come
/// to and how steep its records read, measured over every frame and kept with each frame's
/// reading, as the desktop's Roll panel measures it
/// (web/src/negative-document.js `rollBalance`).
enum NegativeRollBalance {
    /// Densest ends too thin to tell a colour from.
    static let readable: Float = 0.05

    /// What a roll's frames share, from what each measures (`measure(of:edit:)`): the colour of
    /// their clear film, the average they come to, the colour and level of their densest ends,
    /// and with six frames' tonal steps or more how steep their records read against each other
    /// (`ApproximateNegativeScan.RollBalance(measures:)`). Nil when fewer than two frames can
    /// be read.
    static func balance(
        of measures: [ApproximateNegativeScan.RollBalance.Measure?]
    ) -> ApproximateNegativeScan.RollBalance? {
        ApproximateNegativeScan.RollBalance(measures: measures.compactMap { $0 })
    }

    /// The roll's colour over the frames whose densest ends can be read. Nil when fewer than
    /// two frames can be read.
    static func balance(of denseEnds: [SIMD3<Float>?]) -> ApproximateNegativeScan.RollBalance? {
        balance(of: denseEnds.map { $0.map { .init(denseEnd: $0) } })
    }

    /// What a frame gives its roll under its edit's framing, light and clear film: its own
    /// densest end and clear film, and for a reading through the scan's light and camera its
    /// average and the rises across its tonal steps. Nil for a frame that cannot be read.
    static func measure(of document: NegativeDocument,
                        edit: EditState) -> ApproximateNegativeScan.RollBalance.Measure? {
        try? document.measure(edit) { FilmRender.geometry($0, state: edit) }.forRoll
    }

    /// A frame's own densest end: what it gives the roll of an edit made with the first reading.
    static func denseEnd(of document: NegativeDocument, edit: EditState) -> SIMD3<Float>? {
        measure(of: document, edit: edit)?.denseEnd
    }
}

extension NegativeDocument {
    /// A small print of the scan as `state` develops it, for the shelf.
    func print(_ state: EditState, longEdge: Int = 512) -> CGImage? {
        FilmRender.render(source: .scan(self), state: state, longEdge: longEdge)?.image
    }

    /// The film a scan with nothing else to go on opens on.
    static let fallbackStockID = "portra400"

    /// The film a new scan opens on, as the desktop chooses it: a black-and-white scan on the first
    /// installed black-and-white film its base looks like; else the film chosen in settings when it
    /// reads negatives, else Portra 400 (`fallbackStockID`), else the first that reads negatives.
    /// A colour film's base only suggests one: films of a family sit closer together than the
    /// scan's own white balance moves them.
    static func startingStockID(
        suggestions: [NegativeFilmSuggestions.Suggestion]) -> String {
        let wall = FilmChoice.negativeWall.map(\.id).filter { !StockPreset.isNoFilm($0) }
        let mono = suggestions.flatMap(\.films).filter(\.isMonochrome).map(\.id)
        if let suggested = mono.first(where: wall.contains) {
            return suggested
        }
        if let chosen = AppSettings.storedStockID, wall.contains(chosen) { return chosen }
        return wall.contains(fallbackStockID) ? fallbackStockID
            : wall.first ?? StockPreset.noFilmID
    }
}

extension EditState {
    /// A scanned negative's first edit: the reading starts estimated, as scanned, on `stockID`,
    /// made with the current reading as the desktop makes a new negative's, Colour Separation at
    /// 0 whatever took the scan (`separates` no longer changes where it starts).
    static func negativeDocument(stockID: String, separates: Bool = false, vogel: Bool = false) -> EditState {
        var edit = EditState()
        edit.stockID = stockID
        edit.negative = WebNativeEdit.Negative(
            crosstalk: 0,
            reading: WebNativeEdit.Negative.currentReading,
            balanceStrength: vogel ? 0.68 : nil,
            chromaDenoise: NegativeScanDenoise.defaultChroma)
        // A scan opens on the print the scan editor and the desktop open on: the display
        // conversion, each frame timed on its own highlights as a lab times a negative, whatever
        // conversion a photograph's edit starts with. A print at a fixed exposure shows a thin
        // negative dark and a dense one light.
        edit.paper = .screen
        edit.paperFollowsStock = false
        edit.digitalReference = .default
        return edit
    }

    /// What Reset All Edits leaves, as on the desktop: a new edit, and for a scanned negative one
    /// still read as a negative on its film, with what is its scan's or its roll's rather than an
    /// edit kept — the Scan Setup, the roll's measurement, and where its clear film and its
    /// picture are.
    func withoutEdits() -> EditState {
        guard negative != nil else { return EditState() }
        // The picture area turns back with the frame.
        var upright = self
        upright.resetGeometry()
        guard let kept = upright.negative else { return EditState() }
        var reset = EditState.negativeDocument(stockID: stockID, vogel: true)
        reset.negative?.reading = kept.reading
        if (kept.reading ?? 1) < 2 {
            // The first reading takes neither.
            reset.negative?.balanceStrength = nil
            reset.negative?.chromaDenoise = nil
        }
        reset.negative?.camera = kept.camera
        reset.negative?.scanLight = kept.scanLight
        reset.negative?.lightFrame = kept.lightFrame
        reset.negative?.scanEncoding = kept.scanEncoding
        reset.negative?.roll = kept.roll
        reset.negative?.border = kept.border
        reset.negative?.borderAnchor = kept.borderAnchor
        reset.negative?.area = kept.area
        return reset
    }

    /// A scan's edit that lost its reading, read as a new negative's again.
    func readAsNegative() -> EditState {
        guard negative == nil else { return self }
        let start = EditState.negativeDocument(stockID: stockID, vogel: true)
        var read = self
        read.negative = start.negative
        if paperFollowsStock {
            read.paper = start.paper
            read.paperFollowsStock = start.paperFollowsStock
            read.digitalReference = start.digitalReference
        }
        return read
    }

    /// The scan editor's recipe as the photo editor's edit of the same scan: its film, print,
    /// clear film, light source, attachments and framing. An automatic reading has no film, and
    /// opens in Normal; the recipe's own tone sliders have no counterpart and start at rest.
    init(scanRecipe recipe: NegativeScanRecipe) {
        let film = recipe.conversion == .film
            ? StockPreset.all.first { $0.id == recipe.stockID } : nil
        self = .negativeDocument(stockID: film?.id ?? StockPreset.noFilmID)
        if let film { paper = recipe.paper(for: film.stock) }
        // A recipe was made with the first reading, and its edit keeps it until it is updated.
        negative = WebNativeEdit.Negative(border: recipe.border, lightFrame: recipe.lightFrameID,
                                          attachments: recipe.attachments)
        // The recipe flips before it turns; this edit turns before it flips, and a turn then a
        // flip is the flip then the opposite turn.
        let turns = ((recipe.quarterTurns % 4) + 4) % 4
        rotation = recipe.mirrored ? (4 - turns) % 4 : turns
        flipH = recipe.mirrored
        straighten = recipe.straighten
        // The recipe's crop is from the top left; this edit's from the bottom left.
        let crop = recipe.crop.clamped()
        self.crop = recipe.crop == .full ? nil
            : CGRect(x: crop.x, y: 1 - crop.y - crop.height, width: crop.width, height: crop.height)
    }
}
