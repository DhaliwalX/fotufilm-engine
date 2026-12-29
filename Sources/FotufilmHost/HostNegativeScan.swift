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

/// A scanned negative open in the editor: the decoded scan, never changed, and what reading it as
/// a film needs. The editor frames it like any photograph; each develop reads the framed scan as
/// the edit's film and prints it (`NegativeScanPrint.Reading`). The scan is linear Rec. 2020.
final class HostNegativeScan {
    /// The correction of the lens a scan was photographed through, as an edit sets it: the
    /// resampling table `SceneGeometry.apply` takes, and what names it in the caches. Everything
    /// read off the whole scan is read off the corrected one, which is what is framed and printed.
    struct Lens {
        let key: String
        let table: [Float]
    }

    /// The scan as decoded.
    let scan: HostImage
    /// The light frames an edit may name, by id (`HostNegativeLightFrames`).
    let lightFrame: (String) -> NegativeLightFrame?
    /// What the scan's file says of its camera and of how it was decoded, nil where its decoder
    /// does not say: the readings then take a generic camera's channels.
    let source: NegativeScanCapture?

    private let lock = NSLock()
    /// Lazily detected encoding for untagged integer scans (`nil` until first checked).
    private var detectedEncoding: ApproximateNegativeScan.ScanEncoding?
    /// Cached encoding-transformed scan when the effective encoding differs from initial decode.
    private var encoded: (encoding: ApproximateNegativeScan.ScanEncoding, image: HostImage)?
    /// The scan evened under the newest light frame and encoding it was asked for.
    private var lit: (key: String, image: HostImage)?
    /// The whole scan drawn down to 512 px for readings, by light frame id.
    private var wholePreviews: [String: ImageBuffer] = [:]
    /// The newest lens correction's whole scan, by the key of its readings.
    private var correctedPreview: (key: String, planes: ImageBuffer)?
    private var estimates: [String: [Float]] = [:]
    private var boundaries: [String: NegativeFrameBoundary.Result?] = [:]
    /// Framings drawn down for their readings, with their average light, by their keys.
    private var frames: [(key: String, planes: ImageBuffer, light: SIMD3<Float>?)] = []
    /// What framings measure (`Measure`) net of the stray light a reading takes off, which
    /// every film reads.
    private var measures: [(key: String, measure: ApproximateNegativeScan.RollBalance.Measure)] = []
    /// The light the whole scan's holder shows and the stray light read from it, by clear film
    /// and light frame; none where it shows no holder.
    private var holders: [String: (light: SIMD3<Float>, stray: SIMD3<Float>, limit: Float)?] = [:]
    /// The newest plain positive asked for (`positive`), by its framing's key.
    private var plain: (key: String, image: HostImage)?
    /// Level-1 cached upstream balance (independent of density window, tone curves, and denoise)
    /// so interactive Dmin/Dmax/Curve/Noise drags skip `analyzeGrid` (~66 ms -> <0.05 ms).
    private struct BaseBalanceEntry {
        let key: String
        let border: SIMD3<Float>
        let flare: SIMD3<Float>
        let holder: Float?
        let balance: ApproximateNegativeScan.Balance
        let autoHighlightStops: Float?
        let measuredDMax: Float?
    }
    private var baseBalances: [BaseBalanceEntry] = []
    /// Cached negative readings by `(framing|border|light|stock|readingKey)`.
    private var readings: [(key: String, reading: NegativeScanPrint.Reading)] = []
    /// Cached serialized diagnostics JSON by `(fullKey, baseKey)` so print/light/noise drags hit
    /// immediately and window/curve drags fast-patch `activeDMin`/`activeDMax`/`activeDGamma`.
    private var diagnosticsEntries: [(fullKey: String, baseKey: String, json: [String: Any])] = []

    init(scan: HostImage, source: NegativeScanCapture? = nil,
         lightFrame: @escaping (String) -> NegativeLightFrame?) {
        self.scan = scan
        self.source = source
        self.lightFrame = lightFrame
    }

    /// Whether this scan came from an untagged integer file (no ICC profile / PNG colour chunks,
    /// non-RAW, non-float) whose transfer curve may be linear (γ1.0) or sRGB (γ2.2).
    var isUntagged: Bool { scan.untaggedScanBitDepth != nil }

    /// Automatically detected encoding for untagged integer scans (`.srgb` for 8-bit or γ2.2 C-41
    /// 16-bit scans; `.linear` for linear 16-bit raws and tagged/RAW files).
    var autoDetectedEncoding: ApproximateNegativeScan.ScanEncoding {
        if let kept = lock.withLock({ detectedEncoding }) { return kept }
        guard let bitDepth = scan.untaggedScanBitDepth else { return .linear }
        let detected: ApproximateNegativeScan.ScanEncoding = bitDepth <= 8
            ? .srgb
            : ApproximateNegativeScan.detectUntaggedEncoding(
                preview: Self.preview(scan), bitDepth: bitDepth)
        lock.withLock { detectedEncoding = detected }
        return detected
    }

    /// Resolves `requested` (`.auto` / `nil`, `.linear`, or `.srgb`) to a concrete encoding
    /// (`.linear` or `.srgb`) for this scan.
    func effectiveEncoding(
        for requested: ApproximateNegativeScan.ScanEncoding?
    ) -> ApproximateNegativeScan.ScanEncoding {
        guard scan.untaggedScanBitDepth != nil else { return .linear }
        switch requested ?? .auto {
        case .auto: return autoDetectedEncoding
        case .linear: return .linear
        case .srgb: return .srgb
        }
    }

    /// Drops heavy pixel buffers (`encoded`, `lit`, `plain`, and the scan's working copy if
    /// disk-backed) while preserving lightweight 512 px previews, readings, measures, and diagnostics.
    func purgeHeavyImages() {
        lock.withLock {
            encoded = nil
            lit = nil
            plain = nil
        }
        scan.purgeResidentPixels()
    }

    /// The scan converted to `requested` encoding (zero-cost passthrough when it already matches
    /// the initial decode or when the file declared its colour encoding).
    func baseImage(encoding requested: ApproximateNegativeScan.ScanEncoding? = nil) -> HostImage {
        guard scan.untaggedScanBitDepth != nil else { return scan }
        let eff = effectiveEncoding(for: requested)
        let wantLinear = (eff == .linear)
        if wantLinear == scan.scanDecodedAsLinear { return scan }
        if let kept = lock.withLock({ encoded }), kept.encoding == eff { return kept.image }
        let srgbToLinear = !wantLinear
        let (workW, workH) = scan.workingSize
        var rgba = scan.scene(width: workW, height: workH)
        ApproximateNegativeScan.convertUntaggedScanEncoding(
            &rgba, width: workW, height: workH, srgbToLinear: srgbToLinear)
        let isWorking = workW < scan.width || workH < scan.height
        let out: HostImage
        if isWorking {
            out = HostImage(working: rgba, width: workW, height: workH,
                            naturalWidth: scan.width, naturalHeight: scan.height,
                            contentHeadroom: 1, alreadyOpaque: true)
            out.allowsFullZoom = scan.allowsFullZoom
            if let decodeLarger = scan.decodeLarger {
                out.decodeLarger = { longEdge in
                    var larger = try decodeLarger(longEdge)
                    ApproximateNegativeScan.convertUntaggedScanEncoding(
                        &larger.rgba, width: larger.width, height: larger.height,
                        srgbToLinear: srgbToLinear)
                    return larger
                }
            }
        } else {
            out = HostImage(rgba: rgba, width: workW, height: workH,
                            contentHeadroom: 1, alreadyOpaque: true)
        }
        out.scanSource = scan.scanSource
        out.lensShot = scan.lensShot
        out.untaggedScanBitDepth = scan.untaggedScanBitDepth
        out.scanDecodedAsLinear = wantLinear
        lock.withLock { encoded = (eff, out) }
        return out
    }

    /// The scan with the light source's unevenness divided out and `encoding` applied, or as
    /// decoded when the edit names no light frame, or one no longer kept.
    func image(light id: String?,
               encoding: ApproximateNegativeScan.ScanEncoding? = nil) throws -> HostImage {
        let base = baseImage(encoding: encoding)
        guard let id, let light = lightFrame(id) else { return base }
        let litKey = "\(effectiveEncoding(for: encoding).rawValue)|\(id)"
        if let lit = lock.withLock({ lit }), lit.key == litKey { return lit.image }
        let image = try prepared(source: base, light: light, plain: nil)
        lock.withLock { lit = (litKey, image) }
        return image
    }

    /// The scan prepared by the engine (`NegativeScanPreparation`), operating at the working
    /// copy's resolution and re-applying `light`/`plain` on demand if full-resolution decode is
    /// requested for export or deep zoom.
    /// `lens` puts back the light the lens lost toward the corners before either.
    private func prepared(source: HostImage, light: NegativeLightFrame?,
                          plain: PlainNegativeScan?, lens: Lens? = nil) throws -> HostImage {
        let (workW, workH) = source.workingSize
        let falloff = lens.flatMap { SceneGeometry.sourceGains($0.table) }
        var rgba = source.scene(width: workW, height: workH)
        if let falloff { SceneGeometry.applyGains(falloff, to: &rgba, width: workW, height: workH) }
        try NegativeScanPreparation.prepare(
            &rgba, width: workW, height: workH,
            light: light.map { ($0.width, $0.height, $0.gains) }, plain: plain)
        let isWorking = workW < source.width || workH < source.height
        let out: HostImage
        if isWorking {
            out = HostImage(working: rgba, width: workW, height: workH,
                            naturalWidth: source.width, naturalHeight: source.height,
                            contentHeadroom: 1, alreadyOpaque: true)
            out.allowsFullZoom = source.allowsFullZoom
            if let decodeLarger = source.decodeLarger {
                out.decodeLarger = { longEdge in
                    var larger = try decodeLarger(longEdge)
                    if let falloff {
                        SceneGeometry.applyGains(falloff, to: &larger.rgba,
                                                 width: larger.width, height: larger.height)
                    }
                    try NegativeScanPreparation.prepare(
                        &larger.rgba, width: larger.width, height: larger.height,
                        light: light.map { ($0.width, $0.height, $0.gains) }, plain: plain)
                    return larger
                }
            }
        } else {
            out = HostImage(rgba: rgba, width: workW, height: workH,
                            contentHeadroom: 1, alreadyOpaque: true)
        }
        out.lensShot = source.lensShot
        return out
    }

    /// What names a reading of the whole scan in the caches.
    private func scanKey(_ id: String?, _ encoding: ApproximateNegativeScan.ScanEncoding?,
                         _ lens: Lens?) -> String {
        "\(effectiveEncoding(for: encoding).rawValue)|\(id ?? "")"
            + (lens.map { "|\($0.key)" } ?? "")
    }

    /// The whole scan drawn down to 512 px for readings, cached per encoding, light frame and
    /// lens correction.
    func wholePreview(light id: String? = nil,
                      encoding: ApproximateNegativeScan.ScanEncoding? = nil,
                      lens: Lens? = nil) throws -> ImageBuffer {
        let key = scanKey(id, encoding, lens)
        if let lens {
            if let kept = lock.withLock({ correctedPreview }), kept.key == key { return kept.planes }
            let whole = try wholePreview(light: id, encoding: encoding)
            let size = (whole.width, whole.height)
            var rgba = [Float](repeating: 1, count: whole.width * whole.height * 4)
            for c in 0..<3 { for i in 0..<(whole.width * whole.height) {
                rgba[i * 4 + c] = whole.planes[c][i]
            } }
            // Bilinear: a sharper kernel's ringing would push past any pixel of the scan.
            let corrected = Self.planes(
                SceneGeometry().apply(rgba, width: whole.width, height: whole.height,
                                      orientedSize: size, output: size,
                                      lensTable: lens.table, draft: true),
                width: whole.width, height: whole.height)
            lock.withLock { correctedPreview = (key, corrected) }
            return corrected
        }
        if let kept = lock.withLock({ wholePreviews[key] }) { return kept }
        let built = Self.preview(try image(light: id, encoding: encoding))
        lock.withLock {
            if wholePreviews.count >= 4 { wholePreviews.removeAll() }
            wholePreviews[key] = built
        }
        return built
    }

    /// Border-independent, deskew-aware frame boundary detection on the scan's whole preview,
    /// cached per encoding, light frame and lens correction.
    func frameBoundary(
        light id: String?,
        encoding: ApproximateNegativeScan.ScanEncoding? = nil, lens: Lens? = nil
    ) throws -> NegativeFrameBoundary.Result? {
        let key = scanKey(id, encoding, lens)
        if let kept = lock.withLock({ boundaries[key] }) { return kept }
        let preview = try wholePreview(light: id, encoding: encoding, lens: lens)
        let detected = NegativeFrameBoundary.detect(preview: preview)
        lock.withLock {
            if boundaries.count >= 6 { boundaries.removeAll() }
            boundaries[key] = .some(detected)
        }
        return detected
    }

    /// A stand-in for the film border until one is sampled: the thinnest film of the whole scan
    /// (`ApproximateNegativeScan.estimatedBorder`), or with `filmBase`, as a reading through the
    /// scan's light and camera takes it, the film's base where the scan shows its bare light
    /// past the film (`ApproximateNegativeScan.estimatedFilmBase`, reusing `frameBoundary`).
    func estimatedBorder(
        light id: String?, filmBase: Bool = false,
        encoding: ApproximateNegativeScan.ScanEncoding? = nil, lens: Lens? = nil
    ) throws -> [Float] {
        let key = "\(scanKey(id, encoding, lens))|\(filmBase)"
        if let estimate = lock.withLock({ estimates[key] }) { return estimate }
        let estimate: SIMD3<Float>?
        if filmBase {
            if let boundary = try frameBoundary(light: id, encoding: encoding, lens: lens),
               let base = boundary.estimatedBase {
                estimate = base
            } else {
                estimate = ApproximateNegativeScan.estimatedFilmBase(
                    preview: try wholePreview(light: id, encoding: encoding, lens: lens))
            }
        } else {
            estimate = ApproximateNegativeScan.estimatedBorder(
                preview: try wholePreview(light: id, encoding: encoding, lens: lens))
        }
        guard let estimate else { throw Self.invalidBorder }
        let border = [estimate.x, estimate.y, estimate.z]
        lock.withLock {
            if estimates.count >= 16 { estimates.removeAll() }
            estimates[key] = border
        }
        return border
    }

    /// The light the whole scan's holder shows against `border`, under the light frame `id`,
    /// and the stray light read from it (`ApproximateNegativeScan.holderLight`, `.strayLight`);
    /// nil where the scan shows no holder.
    func holder(
        border: SIMD3<Float>, light id: String?,
        encoding: ApproximateNegativeScan.ScanEncoding? = nil, lens: Lens? = nil
    ) throws -> (light: SIMD3<Float>, stray: SIMD3<Float>, limit: Float)? {
        let key = "\(scanKey(id, encoding, lens))|\(border)"
        if let kept = lock.withLock({ holders[key] }) { return kept }
        let found = ApproximateNegativeScan.holder(
            border: border, preview: try wholePreview(light: id, encoding: encoding, lens: lens))
        lock.withLock {
            if holders.count >= 8 { holders.removeAll() }
            holders[key] = .some(found)
        }
        return found
    }

    /// The reading of a framing on `stock` as the edit's `negative` says to read it
    /// (`WebNativeEdit.Negative.balance`). What the framing measures is kept by `key` (the
    /// framing, border and light), so each film and each way of reading it takes it without
    /// drawing the scan again; `preview` is the framed scan, made only when none is kept, and
    /// `id` the light frame the scan is evened under.
    func reading(_ key: String, stock: FilmStock, border: [Float], light id: String? = nil,
                 negative: WebNativeEdit.Negative = .init(),
                 developmentEV: Float = 0,
                 wholeIdentity: Bool = false, lens: Lens? = nil,
                 preview: () throws -> (rgba: [Float], width: Int, height: Int)) throws
        -> NegativeScanPrint.Reading {
        let devTag = abs(developmentEV) > 1e-4 ? String(format: "|dev%.3f", developmentEV) : ""
        let cacheKey = "\(key)|\(stock.name)\(devTag)|\(negative.readingKey)"
        if let kept = lock.withLock({ readings.first { $0.key == cacheKey } }) {
            return kept.reading
        }
        let baseKey = "\(key)|\(stock.name)\(devTag)|\(negative.baseReadingKey)"
        let baseEntry: BaseBalanceEntry
        if let keptBase = lock.withLock({ baseBalances.first { $0.key == baseKey } }) {
            baseEntry = keptBase
        } else {
            let read = try measure(key, border: border, light: id, negative: negative,
                                   wholeIdentity: wholeIdentity, lens: lens, preview: preview)
            // Solve base upstream balance WITHOUT density window so `autoHighlightStops` is true
            // for Auto mode and `analyzeGrid` only runs once per base configuration.
            var baseNeg = negative
            baseNeg.dMin = nil
            baseNeg.dMax = nil
            baseNeg.dGamma = nil
            baseNeg.dCurve = nil
            baseNeg.dRedCurve = nil
            baseNeg.dGreenCurve = nil
            baseNeg.dBlueCurve = nil
            let baseBal = baseNeg.balance(stock: stock, border: read.border,
                                          denseEnd: read.measure.denseEnd,
                                          average: read.measure.average,
                                          midtone: read.measure.midtone, source: source,
                                          flare: read.flare, grid: read.measure.grid)
            let weights = baseBal.weights ?? [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
            let unmix = { (d: SIMD3<Float>) in
                stock.isMonochrome ? d
                    : ApproximateNegativeScan.straightened(
                        NegativeScanCrosstalk.apply(weights, d), grey: baseBal.grey)
            }
            let measuredDMax: Float? = {
                if let stats = ApproximateNegativeScan.densityHistogramStats(
                    grid: read.measure.grid, unmix: unmix, stock: stock) {
                    return stats.p99
                }
                return read.measure.denseEnd.map {
                    ApproximateNegativeScan.luminanceNetDensity(unmix($0), stock: stock)
                }
            }()
            let entry = BaseBalanceEntry(
                key: baseKey, border: read.border, flare: read.flare, holder: read.holder,
                balance: baseBal, autoHighlightStops: baseBal.highlightStops,
                measuredDMax: measuredDMax)
            lock.withLock {
                baseBalances.removeAll { $0.key == baseKey }
                baseBalances.append(entry)
                if baseBalances.count > 6 { baseBalances.removeFirst() }
            }
            baseEntry = entry
        }
        var bal = baseEntry.balance
        let window = ApproximateNegativeScan.DensityWindow.resolve(
            dMin: negative.dMin, dMax: negative.dMax, gamma: negative.dGamma,
            curves: negative.resolvedDensityCurves,
            measuredDMax: baseEntry.measuredDMax,
            fallbackWhite: ApproximateNegativeScan.DensityWindow.targetWhiteDensity(for: stock))
        bal.densityWindow = window
        bal.highlightStops = window != nil
            ? ApproximateNegativeScan.DensityWindow.targetWhiteStops
            : baseEntry.autoHighlightStops
        if var unmix = bal.spectralUnmix {
            unmix.densityWindow = window
            bal.spectralUnmix = unmix
        }
        let built = try NegativeScanPrint.Reading(
            stock: stock, border: baseEntry.border,
            balance: bal,
            flare: baseEntry.flare, holder: baseEntry.holder,
            chromaDenoise: negative.resolvedChromaDenoise,
            lumaDenoise: negative.resolvedLumaDenoise,
            denoiseDetail: negative.resolvedDenoiseDetail,
            denoiseSize: negative.resolvedDenoiseSize)
        lock.withLock {
            readings.removeAll { $0.key == cacheKey }
            readings.append((cacheKey, built))
            if readings.count > 8 { readings.removeFirst() }
        }
        return built
    }

    func cachedDiagnostics(fullKey: String, baseKey: String) -> (json: [String: Any], exact: Bool)? {
        lock.withLock {
            if let exact = diagnosticsEntries.first(where: { $0.fullKey == fullKey }) {
                return (exact.json, true)
            }
            if let base = diagnosticsEntries.last(where: { $0.baseKey == baseKey }) {
                return (base.json, false)
            }
            return nil
        }
    }

    func rememberDiagnostics(fullKey: String, baseKey: String, json: [String: Any]) {
        lock.withLock {
            diagnosticsEntries.removeAll { $0.fullKey == fullKey }
            diagnosticsEntries.append((fullKey, baseKey, json))
            if diagnosticsEntries.count > 12 { diagnosticsEntries.removeFirst() }
        }
    }

    /// What a framing measures for its reading and its roll: the clear film it is read against,
    /// the stray light the reading takes off (`WebNativeEdit.Negative.strayLight`), and, net of
    /// that, its own densest end, before any roll's colour, the rises across its tonal steps,
    /// its mid-tones and its average. Arguments as `reading`.
    func measure(_ key: String, border: [Float], light id: String? = nil,
                 negative: WebNativeEdit.Negative = .init(),
                 wholeIdentity: Bool = false, lens: Lens? = nil,
                 preview: () throws -> (rgba: [Float], width: Int, height: Int)) throws
        -> (border: SIMD3<Float>, flare: SIMD3<Float>, holder: Float?,
            frameLight: SIMD3<Float>?,
            measure: ApproximateNegativeScan.RollBalance.Measure) {
        guard border.count == 3, border.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw Self.invalidBorder
        }
        let border = SIMD3(border[0], border[1], border[2])
        let encoding = negative.scanEncoding
        // A reading through the scan's light and camera leaves the scan's holder out of what
        // it measures of the frame; the first reading measures as it did.
        let holder = negative.readsModel
            ? try self.holder(border: border, light: id, encoding: encoding, lens: lens) : nil
        let frameKey = "\(key)|\(holder.map { "\($0.limit)" } ?? "")|\(negative.pictureArea != nil)"
        let frame: (planes: ImageBuffer, light: SIMD3<Float>?)
        if let kept = lock.withLock({ frames.first { $0.key == frameKey } }) {
            frame = (kept.planes, kept.light)
        } else {
            var planes: ImageBuffer
            if wholeIdentity {
                planes = try wholePreview(light: id, encoding: encoding, lens: lens)
            } else {
                let framed = try preview()
                planes = Self.planes(framed.rgba, width: framed.width, height: framed.height)
            }
            if let holder {
                planes = ApproximateNegativeScan.withoutHolder(planes, border: border,
                                                               limit: holder.limit)
            }
            // A picked picture area is read whole (`ApproximateNegativeScan.pictureArea`).
            if negative.pictureArea != nil {
                planes = ApproximateNegativeScan.pictureArea(planes)
            }
            frame = (planes, ApproximateNegativeScan.frameLight(preview: planes))
            lock.withLock {
                frames.removeAll { $0.key == frameKey }
                frames.append((frameKey, frame.planes, frame.light))
                if frames.count > 3 { frames.removeFirst() }
            }
        }
        // The holder's stray light is taken only where the edit leaves it to be measured.
        let flare = negative.strayLight(border: border, frameLight: frame.light,
                                        holder: negative.measuresFlare ? holder?.stray : nil)
        let measured = "\(frameKey)|\(flare)|\(negative.readsModel)"
        if let kept = lock.withLock({ measures.first { $0.key == measured } }) {
            return (border, flare, holder?.limit, frame.light, kept.measure)
        }
        var planes = frame.planes
        if flare != .zero {
            for c in 0..<3 {
                let f = flare[c]
                planes.planes[c].withUnsafeMutableBufferPointer { buf in
                    for i in 0..<buf.count { buf[i] -= f }
                }
            }
        }
        let clear = border - flare
        let measure = ApproximateNegativeScan.measureFrame(
            border: clear, preview: planes, readsModel: negative.readsModel)
        lock.withLock {
            measures.removeAll { $0.key == measured }
            measures.append((measured, measure))
            if measures.count > 8 { measures.removeFirst() }
        }
        return (border, flare, holder?.limit, frame.light, measure)
    }

    /// The scan read without a film (`PlainNegativeScan`), evened under the light frame `light`:
    /// a scene-linear positive of the whole scan, which the editor frames and develops as it does
    /// any photograph, read as the edit's `negative` says (`WebNativeEdit.Negative.plain`).
    /// Of `lens` it takes the light put back, which has to be before the scan is read; its lines
    /// and fringes are the framing's (`SceneGeometry.Lens.movesOnly`). Arguments as `reading`.
    func positive(_ key: String, border: [Float], light id: String?,
                  negative: WebNativeEdit.Negative = .init(), lens: Lens? = nil,
                  preview: () throws -> (rgba: [Float], width: Int, height: Int)) throws -> HostImage {
        let plainKey = "\(key)|\(negative.readingKey)"
        if let kept = lock.withLock({ plain }), kept.key == plainKey { return kept.image }
        let read = try measure(key, border: border, light: id, negative: negative, lens: lens,
                               preview: preview)
        let positive = try prepared(
            source: baseImage(encoding: negative.scanEncoding),
            light: id.flatMap(lightFrame),
            plain: negative.plain(border: read.border, denseEnd: read.measure.denseEnd,
                                  average: read.measure.average, source: source,
                                  flare: read.flare), lens: lens)
        lock.withLock { plain = (plainKey, positive) }
        return positive
    }

    static let previewEdge = 512

    /// `rgba` drawn down to the readings' 512 pixels by area: the readings take a scan's extremes,
    /// which a sharper resampler's ringing at hard edges would push past any pixel of the scan.
    static func preview(_ rgba: [Float], width: Int, height: Int) -> (rgba: [Float], width: Int, height: Int) {
        let size = AreaResample.size(width: width, height: height, maxEdge: previewEdge)
        return (AreaResample.reduce(rgba, width: width, height: height, to: size.width, size.height),
                size.width, size.height)
    }

    /// The whole scan, drawn down for its readings (`preview(_:width:height:)`). Reads from the
    /// resident working copy (`workingSize`) so opening a high-megapixel scan never triggers a
    /// full-resolution decode just to build its 512 px measurement preview.
    static func preview(_ image: HostImage) -> ImageBuffer {
        let (w, h) = image.workingSize
        let reduced = preview(image.scene(width: w, height: h), width: w, height: h)
        return planes(reduced.rgba, width: reduced.width, height: reduced.height)
    }

    /// The median clear film over a patch of framed scan RGBA, each channel read from the
    /// positive, finite samples, which must be nine in ten of them.
    static func border(_ rgba: [Float], width: Int, height: Int,
                       x0: Int, y0: Int, x1: Int, y1: Int) throws -> [Float] {
        let x0 = max(0, x0), y0 = max(0, y0), x1 = min(width, x1), y1 = min(height, y1)
        guard x1 - x0 >= 2, y1 - y0 >= 2 else { throw invalidBorder }
        var channels = [[Float]](repeating: [], count: 3)
        for y in y0..<y1 {
            for x in x0..<x1 {
                let i = (y * width + x) * 4
                for c in 0..<3 where rgba[i + c].isFinite && rgba[i + c] > 0 {
                    channels[c].append(rgba[i + c])
                }
            }
        }
        let count = (x1 - x0) * (y1 - y0)
        return try channels.map { values in
            guard values.count >= count * 9 / 10, !values.isEmpty else { throw invalidBorder }
            return values.sorted()[values.count / 2]
        }
    }

    static let invalidBorder = HostEngine.Failure(description: "Pick clear, unexposed film: the gap between frames or the film's edge, away from the holder, sprocket holes and lettering.")

    static func planes(_ rgba: [Float], width: Int, height: Int) -> ImageBuffer {
        var buffer = ImageBuffer(width: width, height: height)
        for i in 0..<(width * height) {
            for c in 0..<3 { buffer.planes[c][i] = rgba[i * 4 + c] }
        }
        return buffer
    }
}
