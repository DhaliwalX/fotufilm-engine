import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(CFilmEngineVogel)
import CFilmEngineVogel
#endif
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmEditModel)
import FotufilmEditModel
#endif
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

/// Dedicated real-time negative-to-positive converter for tethered live-view frames.
///
/// Owns its own lock, its own independent Vogel Metal context (`MTLCommandQueue`), its own
/// zero-allocation `ff_session_live_scan_t`, and reusable decode buffers so live-view conversion
/// runs concurrently alongside editor `StillSession` renders without ever contending on
/// `HostEngine.renderLock` or `VogelMetalDeveloper.lock`.
final class HostLiveNegative {
    enum ToneMode: String {
        /// Temporal EMA on Stage 1 PrintToneState in a single GPU command buffer, holding state
        /// across empty-backlight or film-holder gaps between frames.
        case smooth
        /// Locks Stage 1 PrintToneState after the initial frame (skips per-frame PrintMeterGrid
        /// completely while still applying manual exposure/grade/detail trims immediately).
        case locked
        /// Exact per-frame Stage 1 PrintToneState solve (matches StillSession on every frame).
        case frame
    }

    enum OutputFormat: String {
        case rgba8
        case png
    }

    enum OutputColorSpace: String {
        case displayP3 = "display-p3"
        case srgb
    }

    #if canImport(Metal) && canImport(CoreGraphics) && canImport(ImageIO) && FOTUFILM_VOGEL_ENABLED
    private struct PreparedCalibration {
        let stockID: String
        let stock: FilmStock
        let options: FotufilmEngine.Options
        let calibration: ApproximateNegativeScan
        let border: (Float, Float, Float)
        let flare: (Float, Float, Float)
        let gains: (Float, Float, Float)
        let minSample: (Float, Float, Float)
        let maxSample: (Float, Float, Float)
        let dyePeaks: (Float, Float, Float)
        let customResp243: [Float]?
        let customUnmix9: [Float]?
        let balance3x65: [Float]
        let hasNonZeroBalance: Bool
        let autoWindowTable: [Float]?
        let hasExplicitDensityWindow: Bool
        let useNonlinearSpectral: Bool
        let separation: Float
        let unmixDensityScale: Float
        let medium: ff_medium_kind_t
        let printOrPaperID: String?
        let holderDetected: Bool
    }

    private let lock = NSLock()
    private var ctx: ff_context_t?
    private var session: ff_session_live_scan_t?
    private var nameToStockID: [String: String] = [:]
    private var unmixGridCache: [VogelMetalDeveloper.UnmixGridKey: [SIMD3<Float>]] = [:]

    // Reusable host decode buffer (sized lazily on resolution change; zero steady-state allocs).
    private var decodeRGBA8: [UInt8] = []

    // Current session configuration (measured/updated via negativeLiveConfigure / Calibrate).
    private var editJSON: [String: Any] = [:]
    private var profileRequestJSON: [String: Any] = ["controls": [String: Any]()]
    private var configuredStockID: String?
    private var explicitBorder: [Float]?
    private var explicitFlare: [Float]?
    private var captureSource: NegativeScanCapture?
    private var toneMode: ToneMode = .smooth
    private var emaAlpha: Float = 0.12
    private var outputFormat: OutputFormat = .rgba8
    private var colorSpace: OutputColorSpace = .displayP3
    private var chromaDenoiseOverride: Float?
    private var lumaDenoiseOverride: Float?
    private var ditherEnabled: Bool = true

    // Roll calibration cached once per roll / calibration frame (rebuilt only when config changes).
    private var calibrationPreview: ImageBuffer?
    private var lastSuggestions: [[String: Any]] = []
    private var prepared: PreparedCalibration?

    // Precomputed 256-entry sRGB -> linear table for fast calibration-frame downsampling.
    private static let srgbToLinearLUT: [Float] = (0..<256).map { i in
        let v = Float(i) / 255.0
        return v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
    }

    private static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    deinit {
        close()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if let session {
            ff_session_live_scan_destroy(session)
            self.session = nil
        }
        if let ctx {
            ff_context_destroy(ctx)
            self.ctx = nil
        }
        decodeRGBA8.removeAll(keepingCapacity: false)
        calibrationPreview = nil
        lastSuggestions = []
        prepared = nil
        explicitBorder = nil
        explicitFlare = nil
        captureSource = nil
    }

    func configure(parameters: [String: Any], service: HostService) throws -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        try applyConfigurationLocked(parameters: parameters, service: service)
        if parameters["resetCalibration"] as? Bool == true {
            calibrationPreview = nil
            lastSuggestions = []
            prepared = nil
            if let session { ff_session_live_scan_reset_tone(session) }
        } else if parameters["resetTone"] as? Bool == true {
            if let session { ff_session_live_scan_reset_tone(session) }
        }

        // If we already have a calibration preview or an explicit border, immediately rebuild the
        // Vogel negative calibration so slider/stock/paper edits take effect on the very next frame.
        if calibrationPreview != nil || explicitBorder != nil {
            try ensureReadyLocked()
            prepared = try buildCalibrationLocked(service: service)
        }
        return statusDictionaryLocked(calibrated: prepared != nil)
    }

    func calibrate(parameters: [String: Any],
                   payload: UnsafeRawBufferPointer?,
                   service: HostService) throws -> HostService.Answer {
        let started = DispatchTime.now().uptimeNanoseconds
        guard let payload, payload.count > 0 else {
            throw HostEngine.Failure(description: "negativeLiveCalibrate requires frame bytes in the payload.")
        }

        lock.lock()
        defer { lock.unlock() }

        try applyConfigurationLocked(parameters: parameters, service: service)
        try ensureReadyLocked()

        let (width, height, decodeMs) = try decodeFrameLocked(parameters: parameters, payload: payload)
        let preview = Self.linearRec2020Preview512(fromSRGBRGBA8: decodeRGBA8, width: width, height: height)
        calibrationPreview = preview
        lastSuggestions = service.negativeFilmSuggestions(preview: preview, source: captureSource)

        // If no stock was explicitly configured yet, pick the top suggested film (or Portra 400).
        if configuredStockID == nil && (editJSON["stock"] as? String ?? "").isEmpty {
            configuredStockID = Self.firstSuggestedStockID(from: lastSuggestions) ?? "portra400"
        }

        let cal = try buildCalibrationLocked(service: service)
        prepared = cal

        if let session {
            ff_session_live_scan_reset_tone(session)
        }

        let wantFrame = parameters["returnFrame"] as? Bool == true
        let reqFormat = (parameters["format"] as? String).flatMap(OutputFormat.init(rawValue:)) ?? outputFormat
        let reqSpace = (parameters["colorSpace"] as? String).flatMap(OutputColorSpace.init(rawValue:)) ?? colorSpace
        let reqDither = (parameters["dither"] as? Bool) ?? ditherEnabled

        var renderOut = try runLiveRenderLocked(
            cal: cal, width: width, height: height,
            colorSpace: reqSpace, dither: reqDither, emaAlpha: 1.0,
            effToneMode: toneMode)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6

        var body: [String: Any] = [
            "calibrated": true,
            "stock": cal.stockID,
            "suggestions": lastSuggestions,
            "border": [Double(cal.border.0), Double(cal.border.1), Double(cal.border.2)],
            "flare": [Double(cal.flare.0), Double(cal.flare.1), Double(cal.flare.2)],
            "holderDetected": cal.holderDetected,
            "toneMode": toneMode.rawValue,
            "emaAlpha": Double(emaAlpha),
            "width": width,
            "height": height,
            "solvedExposureEV": Double(renderOut.solvedEV),
            "decodeMs": decodeMs,
            "gpuMs": renderOut.gpuMs,
            "elapsed": elapsedMs,
        ]
        if wantFrame {
            return try packageFrameAnswer(body: &body, rgba: &renderOut.rgba, width: width, height: height,
                                          format: reqFormat, colorSpace: reqSpace,
                                          parameters: parameters, presenter: service.presenter)
        }
        return HostService.Answer(json: try JSONSerialization.data(withJSONObject: body), payload: [])
    }

    func convertFrame(parameters: [String: Any],
                      payload: UnsafeRawBufferPointer?,
                      service: HostService) throws -> HostService.Answer {
        let started = DispatchTime.now().uptimeNanoseconds
        guard let payload, payload.count > 0 else {
            throw HostEngine.Failure(description: "negativeLiveFrame requires frame bytes in the payload.")
        }

        lock.lock()
        defer { lock.unlock() }

        try ensureReadyLocked()
        let (width, height, decodeMs) = try decodeFrameLocked(parameters: parameters, payload: payload)

        var autoCalibrated = false
        let cal: PreparedCalibration
        if let existing = prepared {
            cal = existing
        } else {
            // Auto-calibrate once on the first frame so callers can start converting immediately.
            let preview = Self.linearRec2020Preview512(fromSRGBRGBA8: decodeRGBA8, width: width, height: height)
            calibrationPreview = preview
            lastSuggestions = service.negativeFilmSuggestions(preview: preview, source: captureSource)
            if configuredStockID == nil && (editJSON["stock"] as? String ?? "").isEmpty {
                configuredStockID = Self.firstSuggestedStockID(from: lastSuggestions) ?? "portra400"
            }
            let built = try buildCalibrationLocked(service: service)
            prepared = built
            if let session { ff_session_live_scan_reset_tone(session) }
            cal = built
            autoCalibrated = true
        }

        let effToneMode = (parameters["toneMode"] as? String).flatMap(ToneMode.init(rawValue:)) ?? toneMode
        let effAlpha: Float = {
            if let a = parameters["emaAlpha"] as? Double, a.isFinite {
                return Float(min(max(a, 0.0), 1.0))
            }
            switch effToneMode {
            case .smooth: return emaAlpha
            case .locked: return 0.0
            case .frame:  return 1.0
            }
        }()
        let reqFormat = (parameters["format"] as? String).flatMap(OutputFormat.init(rawValue:)) ?? outputFormat
        let reqSpace = (parameters["colorSpace"] as? String).flatMap(OutputColorSpace.init(rawValue:)) ?? colorSpace
        let reqDither = (parameters["dither"] as? Bool) ?? ditherEnabled

        var renderOut = try runLiveRenderLocked(
            cal: cal, width: width, height: height,
            colorSpace: reqSpace, dither: reqDither, emaAlpha: effAlpha,
            effToneMode: effToneMode)

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        var body: [String: Any] = [
            "width": width,
            "height": height,
            "format": reqFormat.rawValue,
            "colorSpace": reqSpace.rawValue,
            "rowBytes": width * 4,
            "frameIndex": Int(renderOut.frameIndex),
            "calibrated": true,
            "autoCalibrated": autoCalibrated,
            "stock": cal.stockID,
            "toneMode": effToneMode.rawValue,
            "border": [Double(cal.border.0), Double(cal.border.1), Double(cal.border.2)],
            "flare": [Double(cal.flare.0), Double(cal.flare.1), Double(cal.flare.2)],
            "solvedExposureEV": Double(renderOut.solvedEV),
            "decodeMs": decodeMs,
            "gpuMs": renderOut.gpuMs,
            "elapsed": elapsedMs,
        ]
        if autoCalibrated && !lastSuggestions.isEmpty {
            body["suggestions"] = lastSuggestions
        }
        return try packageFrameAnswer(body: &body, rgba: &renderOut.rgba, width: width, height: height,
                                      format: reqFormat, colorSpace: reqSpace,
                                      parameters: parameters, presenter: service.presenter)
    }

    // MARK: - Configuration & Calibration

    private func applyConfigurationLocked(parameters: [String: Any], service: HostService) throws {
        if let edit = parameters["edit"] as? [String: Any] {
            editJSON = edit
            if let s = edit["stock"] as? String, !s.isEmpty {
                configuredStockID = s
            }
        }
        if let pr = parameters["profileRequest"] as? [String: Any] {
            profileRequestJSON = pr
        }
        if let stock = parameters["stock"] as? String, !stock.isEmpty {
            configuredStockID = stock
            editJSON["stock"] = stock
        }
        if let rawBorder = parameters["border"] {
            if rawBorder is NSNull {
                explicitBorder = nil
            } else if let arr = Self.floatTriplet(rawBorder) {
                explicitBorder = arr
            }
        }
        if let rawFlare = parameters["flare"] {
            if rawFlare is NSNull {
                explicitFlare = nil
            } else if let arr = Self.floatTriplet(rawFlare) {
                explicitFlare = arr
            }
        }
        if let modeStr = parameters["toneMode"] as? String, let parsed = ToneMode(rawValue: modeStr) {
            toneMode = parsed
        }
        if let alpha = parameters["emaAlpha"] as? Double, alpha.isFinite {
            emaAlpha = Float(min(max(alpha, 0.02), 1.0))
        }
        if let fmtStr = parameters["format"] as? String, let parsed = OutputFormat(rawValue: fmtStr) {
            outputFormat = parsed
        }
        if let csStr = parameters["colorSpace"] as? String, let parsed = OutputColorSpace(rawValue: csStr) {
            colorSpace = parsed
        }
        if let cd = parameters["chromaDenoise"] as? Double, cd.isFinite {
            chromaDenoiseOverride = Float(min(max(cd, 0.0), 1.0))
        }
        if let ld = parameters["lumaDenoise"] as? Double, ld.isFinite {
            lumaDenoiseOverride = Float(min(max(ld, 0.0), 1.0))
        }
        if let dither = parameters["dither"] as? Bool {
            ditherEnabled = dither
        }
        if let handle = parameters["sourceHandle"] as? Int,
           let scan = service.negativeScans.scan(handle) {
            captureSource = scan.source
            if parameters["copyBorder"] as? Bool == true {
                if let est = try? scan.estimatedBorder(light: nil, filmBase: true) {
                    explicitBorder = est
                }
            }
        }
    }

    private func buildCalibrationLocked(service: HostService) throws -> PreparedCalibration {
        guard let ctx else {
            throw HostEngine.Failure(description: "Vogel live context is unavailable.")
        }

        // Compose a WebNativeEdit matching HostService.render / HostEngine.printNegative.
        var effectiveEdit = editJSON
        let stockName = configuredStockID ?? (effectiveEdit["stock"] as? String) ?? "portra400"
        effectiveEdit["stock"] = stockName
        var negDict = (effectiveEdit["negative"] as? [String: Any]) ?? [:]
        if negDict["reading"] == nil {
            negDict["reading"] = WebNativeEdit.Negative.currentReading
        }
        if let cd = chromaDenoiseOverride {
            negDict["chromaDenoise"] = Double(cd)
        } else if negDict["chromaDenoise"] == nil {
            negDict["chromaDenoise"] = 0.5
        }
        if let ld = lumaDenoiseOverride {
            negDict["lumaDenoise"] = Double(ld)
        }
        effectiveEdit["negative"] = negDict

        let requestObj: [String: Any] = [
            "edit": effectiveEdit,
            "profileRequest": profileRequestJSON,
        ]
        let reqData = try JSONSerialization.data(withJSONObject: requestObj)
        let webEdit = try JSONDecoder().decode(WebNativeEdit.self, from: reqData)

        guard let stock = service.engine.stock(stockName) else {
            throw HostEngine.Failure(description: "Film '\(stockName)' is not installed.")
        }
        guard NegativeScanPrint.reads(stock) else {
            throw NegativeScanPrint.Failure.reversalFilm
        }

        let negative = webEdit.edit.negative ?? .init()
        let borderArr: [Float]
        let sampledBorder: Bool
        if let explicitBorder {
            borderArr = explicitBorder
            sampledBorder = true
        } else if let negBorder = negative.border, negBorder.count == 3 {
            borderArr = negBorder
            sampledBorder = true
        } else if let preview = calibrationPreview {
            let est = negative.readsModel
                ? ApproximateNegativeScan.estimatedFilmBase(preview: preview)
                : ApproximateNegativeScan.estimatedBorder(preview: preview)
            guard let est else { throw HostNegativeScan.invalidBorder }
            borderArr = [est.x, est.y, est.z]
            sampledBorder = false
        } else {
            throw HostNegativeScan.invalidBorder
        }
        guard borderArr.count == 3, borderArr.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw HostNegativeScan.invalidBorder
        }

        var rawBorder = borderArr
        let clearFilm = negative.clearFilm(estimated: SIMD3(rawBorder[0], rawBorder[1], rawBorder[2]))
        rawBorder = [clearFilm.x, clearFilm.y, clearFilm.z]
        var borderVec = SIMD3<Float>(rawBorder[0], rawBorder[1], rawBorder[2])
        if sampledBorder && negative.resolvedBorderAnchor == .backlight {
            borderVec = negative.effectiveBorder(borderVec, stock: stock, source: captureSource, fromEstimated: false)
        }

        var flareVec = SIMD3<Float>.zero
        var holderLimit: Float? = nil
        var measure = ApproximateNegativeScan.RollBalance.Measure()
        if let preview = calibrationPreview {
            let holder = negative.readsModel
                ? ApproximateNegativeScan.holder(border: borderVec, preview: preview)
                : nil
            holderLimit = holder?.limit
            var planes = preview
            if let holder {
                planes = ApproximateNegativeScan.withoutHolder(planes, border: borderVec, limit: holder.limit)
            }
            if let area = negative.pictureArea {
                // The live view is measured inside the area picked on it, as a frame is.
                planes = ApproximateNegativeScan.pictureArea(Self.bounded(planes, by: area))
            }
            let frameLight = ApproximateNegativeScan.frameLight(preview: planes)
            if let explicitFlare {
                flareVec = SIMD3<Float>(explicitFlare[0], explicitFlare[1], explicitFlare[2])
            } else {
                flareVec = negative.strayLight(border: borderVec, frameLight: frameLight,
                                               holder: negative.measuresFlare ? holder?.stray : nil)
            }
            if flareVec != .zero {
                for c in 0..<3 {
                    let f = flareVec[c]
                    planes.planes[c].withUnsafeMutableBufferPointer { buf in
                        for i in 0..<buf.count { buf[i] -= f }
                    }
                }
            }
            measure = ApproximateNegativeScan.measureFrame(
                border: borderVec - flareVec, preview: planes, readsModel: negative.readsModel)
        } else if let explicitFlare {
            flareVec = SIMD3<Float>(explicitFlare[0], explicitFlare[1], explicitFlare[2])
        }

        let balance = negative.balance(
            stock: stock, border: borderVec,
            denseEnd: measure.denseEnd, average: measure.average, midtone: measure.midtone,
            source: captureSource, flare: flareVec, grid: measure.grid)
        let reading = try NegativeScanPrint.Reading(
            stock: stock, border: borderVec, balance: balance,
            flare: flareVec, holder: holderLimit,
            chromaDenoise: negative.resolvedChromaDenoise,
            lumaDenoise: negative.resolvedLumaDenoise,
            denoiseDetail: negative.resolvedDenoiseDetail,
            denoiseSize: negative.resolvedDenoiseSize)

        var baseOptions = try service.engine.options(webEdit, stock: stock, contentHeadroom: 1)
        let paper = baseOptions.paper(for: stock)
        // Mirror HostEngine.printNegative Vogel defaults for Stage 1 + Stage 2 delivery.
        if negative.readsModel,
           !stock.isReversal, !stock.isReflectionPrint,
           paper != .cineonLog,
           (paper == .screen || Enlarger.illuminates(stock: stock, paper: paper)
            || PrinterLights.applies(stock: stock, paper: paper)) {
            if negative.hasDensityWindow {
                baseOptions.printToneMode = .fixed
            } else if baseOptions.printToneMode == .off {
                baseOptions.printToneMode = .global
            }
            if baseOptions.deliveryIntent == .legacy {
                baseOptions.deliveryIntent = (baseOptions.printHDREnabled && paper.supportsPrintHDR) ? .hdr : .sdrBounded
            }
        }
        if baseOptions.printHDREnabled, paper.supportsPrintHDR {
            baseOptions.deliveryIntent = .hdr
        }
        let options = reading.printing(baseOptions, stock: stock)
        let calibration = reading.calibration

        let stockID = try resolveStockIDLocked(for: stock, ctx: ctx)
        let (medium, printOrPaperID) = try resolveMediumLocked(paper: options.paper(for: stock), stock: stock, ctx: ctx)
        guard medium != FF_MEDIUM_REFLECTION_PAPER_VC else {
            throw HostEngine.Failure(description: "Monochrome split-grade VC paper is not supported in live negative preview.")
        }

        let border = (
            calibration.border.count > 0 ? calibration.border[0] : 1.0,
            calibration.border.count > 1 ? calibration.border[1] : 1.0,
            calibration.border.count > 2 ? calibration.border[2] : 1.0
        )
        let flare = (
            calibration.flare.count > 0 ? calibration.flare[0] : 0.0,
            calibration.flare.count > 1 ? calibration.flare[1] : 0.0,
            calibration.flare.count > 2 ? calibration.flare[2] : 0.0
        )
        var gains = (
            calibration.gains.count > 0 ? calibration.gains[0] : 1.0,
            calibration.gains.count > 1 ? calibration.gains[1] : 1.0,
            calibration.gains.count > 2 ? calibration.gains[2] : 1.0
        )
        let minSample = (
            calibration.minimumSample.count > 0 ? calibration.minimumSample[0] : 0.0,
            calibration.minimumSample.count > 1 ? calibration.minimumSample[1] : 0.0,
            calibration.minimumSample.count > 2 ? calibration.minimumSample[2] : 0.0
        )
        let maxSample = (
            calibration.maximumSample.count > 0 ? calibration.maximumSample[0] : Float.greatestFiniteMagnitude,
            calibration.maximumSample.count > 1 ? calibration.maximumSample[1] : Float.greatestFiniteMagnitude,
            calibration.maximumSample.count > 2 ? calibration.maximumSample[2] : Float.greatestFiniteMagnitude
        )
        let dyePeaks: (Float, Float, Float) = {
            if stock.isMonochrome { return (1.0, 1.0, 1.0) }
            let dyes = stock.spectralProfile.imageDyeDensity
            func peak(_ ch: Int) -> Float {
                guard ch < dyes.count, let m = dyes[ch].max(), m.isFinite, m > 1e-6 else { return 1.0 }
                return m
            }
            return (peak(0), peak(1), peak(2))
        }()

        var customResp243: [Float]? = nil
        var customUnmix9: [Float]? = nil
        var balance3x65: [Float] = []
        var autoWindowTable: [Float]? = nil
        var useNonlinearSpectral = false
        var separation: Float = 1.0
        var unmixDensityScale: Float = 1.0

        if !stock.isMonochrome, let su = calibration.spectralUnmix,
           su.response.count == 3, su.response.allSatisfy({ $0.count == 81 }) {
            var flat = [Float]()
            flat.reserveCapacity(243)
            for row in su.response { flat.append(contentsOf: row) }
            customResp243 = flat
            useNonlinearSpectral = true
            separation = min(max(VogelMetalDeveloper.finite(su.separation, fallback: 1.0), 0.0), 1.0)
            unmixDensityScale = (su.scale.isFinite && su.scale > 0) ? su.scale : 1.0

            let ownW = su.ownWeights ?? calibration.weights
            if ownW.count == 3 {
                let invScale = unmixDensityScale > 1e-6 ? (1.0 / unmixDensityScale) : 1.0
                customUnmix9 = [
                    ownW[0].x * dyePeaks.0 * invScale, ownW[0].y * dyePeaks.0 * invScale, ownW[0].z * dyePeaks.0 * invScale,
                    ownW[1].x * dyePeaks.1 * invScale, ownW[1].y * dyePeaks.1 * invScale, ownW[1].z * dyePeaks.1 * invScale,
                    ownW[2].x * dyePeaks.2 * invScale, ownW[2].y * dyePeaks.2 * invScale, ownW[2].z * dyePeaks.2 * invScale,
                ]
            }

            if let solved = VogelMetalDeveloper.solveNegativeBalanceCore(
                ctx: ctx, stock: stock, stockID: stockID, calibration: calibration,
                su: su, flatResp: flat, respHash: VogelMetalDeveloper.hashFloatArray(flat),
                gridHash: VogelMetalDeveloper.hashGrid(su.grid),
                separation: separation, unmixDensityScale: unmixDensityScale,
                dyePeaks: dyePeaks, baseGains: gains,
                useAutoDensityWindow: false,
                gridCache: &unmixGridCache) {
                gains = (solved.solution.gains.x, solved.solution.gains.y, solved.solution.gains.z)
                balance3x65 = solved.table
                if su.densityWindow == nil, let autoWin = solved.solution.autoWindow {
                    let greyShare = max(0, 1 - separation)
                    let tbl = ApproximateNegativeScan.balanceTable(
                        stock: stock, gains: solved.solution.gains,
                        exposure: solved.solution.exposure,
                        grey: su.ownGrey, greyShare: greyShare,
                        densityWindow: autoWin)
                    if tbl.count == 3 && tbl.allSatisfy({ $0.count == 65 }) {
                        var flatTbl = [Float]()
                        flatTbl.reserveCapacity(195)
                        for row in tbl { flatTbl.append(contentsOf: row) }
                        autoWindowTable = flatTbl
                    }
                }
            } else if calibration.balance.count == 3 && calibration.balance.allSatisfy({ $0.count == 65 }) {
                balance3x65.reserveCapacity(195)
                for row in calibration.balance { balance3x65.append(contentsOf: row) }
            }
        } else {
            if !stock.isMonochrome && calibration.weights.count == 3 {
                customUnmix9 = [
                    calibration.weights[0].x, calibration.weights[0].y, calibration.weights[0].z,
                    calibration.weights[1].x, calibration.weights[1].y, calibration.weights[1].z,
                    calibration.weights[2].x, calibration.weights[2].y, calibration.weights[2].z,
                ]
            }
            if calibration.balance.count == 3 && calibration.balance.allSatisfy({ $0.count == 65 }) {
                balance3x65.reserveCapacity(195)
                for row in calibration.balance { balance3x65.append(contentsOf: row) }
            }
            if calibration.densityWindow == nil, let autoWin = calibration.autoDensityWindow {
                let tbl = ApproximateNegativeScan.balanceTable(
                    stock: stock, gains: SIMD3(gains.0, gains.1, gains.2),
                    exposure: .zero, densityWindow: autoWin)
                if tbl.count == 3 && tbl.allSatisfy({ $0.count == 65 }) {
                    var flatTbl = [Float]()
                    flatTbl.reserveCapacity(195)
                    for row in tbl { flatTbl.append(contentsOf: row) }
                    autoWindowTable = flatTbl
                }
            }
        }
        let hasNonZeroBalance = balance3x65.count == 195 && balance3x65.contains { $0 != 0.0 }

        return PreparedCalibration(
            stockID: stockID, stock: stock, options: options, calibration: calibration,
            border: border, flare: flare, gains: gains,
            minSample: minSample, maxSample: maxSample, dyePeaks: dyePeaks,
            customResp243: customResp243, customUnmix9: customUnmix9,
            balance3x65: balance3x65, hasNonZeroBalance: hasNonZeroBalance,
            autoWindowTable: autoWindowTable,
            hasExplicitDensityWindow: negative.hasDensityWindow,
            useNonlinearSpectral: useNonlinearSpectral, separation: separation,
            unmixDensityScale: unmixDensityScale,
            medium: medium, printOrPaperID: printOrPaperID,
            holderDetected: holderLimit != nil)
    }

    /// The part of `preview` inside the upright box around a picked picture area's corners
    /// (unit points of the picture): the live view is held square to its holder, so the box
    /// is the area but for a pixel at its edges.
    static func bounded(_ preview: ImageBuffer, by area: [[Double]]) -> ImageBuffer {
        guard preview.width > 0, preview.height > 0, area.count == 4,
              area.allSatisfy({ $0.count == 2 }) else { return preview }
        let xs = area.map { $0[0] }, ys = area.map { $0[1] }
        let left = min(max(Int((xs.min()! * Double(preview.width)).rounded(.up)), 0), preview.width - 1)
        let top = min(max(Int((ys.min()! * Double(preview.height)).rounded(.up)), 0), preview.height - 1)
        let right = min(max(Int((xs.max()! * Double(preview.width)).rounded(.down)), left + 1), preview.width)
        let bottom = min(max(Int((ys.max()! * Double(preview.height)).rounded(.down)), top + 1), preview.height)
        let width = right - left, height = bottom - top
        var part = ImageBuffer(width: width, height: height)
        for c in 0..<3 { for y in 0..<height {
            let from = (y + top) * preview.width + left
            part.planes[c].replaceSubrange(
                (y * width)..<((y + 1) * width), with: preview.planes[c][from..<(from + width)])
        } }
        return part
    }

    // MARK: - Per-Frame GPU Execution

    private func runLiveRenderLocked(cal: PreparedCalibration,
                                     width: Int,
                                     height: Int,
                                     colorSpace: OutputColorSpace,
                                     dither: Bool,
                                     emaAlpha: Float,
                                     effToneMode: ToneMode) throws
        -> (rgba: [UInt8], frameIndex: UInt32, gpuMs: Double, solvedEV: Float) {
        guard let session else {
            throw HostEngine.Failure(description: "Vogel live scan session is unavailable.")
        }

        let stock = cal.stock
        let options = cal.options
        let paper = options.paper(for: stock)
        let isCineonLog = (paper == .cineonLog)
        let medium = cal.medium

        var gdesc = ff_graph_desc_t()
        ff_graph_desc_init_default(&gdesc)
        gdesc.producer = FF_PRODUCER_SCAN
        gdesc.scanner_tier = FilmStock.isGenericNegative(id: cal.stockID) ? 3 : 2
        gdesc.scanner_backlight = 0
        gdesc.scanner_sensor = 0
        gdesc.scanner_anchor_mode = 0
        gdesc.scanner_clear_base_rgb = cal.border
        gdesc.scanner_stray_light_rgb = cal.flare
        gdesc.scanner_color_separation = cal.separation
        gdesc.scanner_force_linear = (!stock.isMonochrome && !cal.useNonlinearSpectral) ? 1 : 0
        gdesc.scanner_uniform_separation = cal.useNonlinearSpectral ? 1 : 0
        gdesc.scanner_unmix_density_scale = cal.unmixDensityScale
        gdesc.scanner_record_gains = cal.gains
        gdesc.scanner_dye_peaks = cal.dyePeaks
        gdesc.scanner_balance_max_d = ApproximateNegativeScan.balanceRange.upperBound
        gdesc.scanner_use_sample_bounds = 1
        gdesc.scanner_min_sample_rgb = cal.minSample
        gdesc.scanner_max_sample_rgb = cal.maxSample
        gdesc.scanner_opaque_density = ApproximateNegativeScan.opaqueDensity
        gdesc.scanner_chroma_denoise = cal.calibration.chromaDenoise
        gdesc.scanner_luma_denoise = cal.calibration.lumaDenoise
        gdesc.scanner_denoise_detail = cal.calibration.denoiseDetail
        gdesc.scanner_denoise_size = cal.calibration.denoiseSize

        gdesc.medium = medium
        gdesc.output_softness_scale = min(max(VogelMetalDeveloper.finite(options.outputSoftnessScale, fallback: 1.0), 0), 4)
        let safeScreenEV = VogelMetalDeveloper.finite(options.screenExposureEV)
        let safeExposureEV = VogelMetalDeveloper.finite(options.exposureEV)
        gdesc.print_correction = min(max(VogelMetalDeveloper.finite(options.printCorrection), -1.0), 1.0)

        let scanEnlarged = Enlarger.illuminates(stock: stock, paper: paper)
        let scanPrinter = scanEnlarged ? options.printer?.normalized : nil
        gdesc.printer_lights_rgb = (
            VogelMetalDeveloper.finite(options.printerLights.red, fallback: 25),
            VogelMetalDeveloper.finite(options.printerLights.green, fallback: 25),
            VogelMetalDeveloper.finite(options.printerLights.blue, fallback: 25)
        )
        let scanDigitalStyle = VogelMetalDeveloper.digitalReferenceStyle(paper: paper, style: options.digitalReference)

        if paper == .labScan && !stock.isReversal && !stock.isReflectionPrint {
            let setup = LabScanTiming.setup(
                for: stock, sceneHighlightStops: nil, sceneMedianStops: nil,
                exposureEV: safeExposureEV, scanExposure: safeScreenEV,
                keys: options.screenCMY, reexposesFilm: false)
            gdesc.lab_scan_look = min(max(VogelMetalDeveloper.finite(options.labScanLook, fallback: 1.0), 0.0), 1.0)
            gdesc.lab_scan_scale = (setup.scale.x, setup.scale.y, setup.scale.z)
            gdesc.lab_scan_shift = (setup.print.x, setup.print.y, setup.print.z)
            gdesc.print_exposure_ev = 0.0
            gdesc.dichroic_cmy = (0.0, 0.0, 0.0)
        } else if let pr = scanPrinter, medium == FF_MEDIUM_REFLECTION_PAPER_COLOR {
            gdesc.print_exposure_ev = safeScreenEV + pr.exposureEV
            gdesc.dichroic_cmy = (0.0, 0.0, 0.0)
            gdesc.printer_profile_enabled = 1
            gdesc.printer_magenta = pr.magenta
            gdesc.printer_yellow = pr.yellow
        } else if medium == FF_MEDIUM_REFLECTION_PAPER_COLOR {
            gdesc.print_exposure_ev = safeScreenEV
            gdesc.dichroic_cmy = (0.0, 0.0, 0.0)
        } else {
            gdesc.print_exposure_ev = safeScreenEV + (scanPrinter?.exposureEV ?? 0.0)
            gdesc.dichroic_cmy = (
                VogelMetalDeveloper.finite(options.screenCMY.x),
                VogelMetalDeveloper.finite(options.screenCMY.y),
                VogelMetalDeveloper.finite(options.screenCMY.z)
            )
        }
        gdesc.enlarger_kelvin = scanPrinter?.lampKelvin ?? 3200.0
        gdesc.callier_blend = (options.enlarger == .condenser && scanEnlarged) ? 1.0 : 0.0
        gdesc.print_viewing_kelvin = options.printViewingKelvin.flatMap {
            ($0.isFinite && $0 > 0) ? min(max($0, 1000), 25000) : nil
        } ?? 0.0
        gdesc.print_preflash = (medium == FF_MEDIUM_TRANSMISSION_PRINT
                                || medium == FF_MEDIUM_REFLECTION_PAPER_COLOR)
            ? min(max(VogelMetalDeveloper.finite(options.printerPreflash), 0), 0.10) : 0.0
        let resolvedSurface = options.printSurface.resolved(for: stock, paper: paper)
        gdesc.viewing_flare = resolvedSurface.surfaceReflectance
        gdesc.paper_use_substrate = (resolvedSurface != .clean) ? 1 : 0
        gdesc.shadow_detail = min(max(VogelMetalDeveloper.finite(options.shadowDetail), 0), 1)
        gdesc.highlight_detail = min(max(VogelMetalDeveloper.finite(options.highlightDetail), 0), 1)
        gdesc.negative_viewing_mode = (paper == .negative)
            ? ((options.negativeViewing ?? .lightBox) == .scanner ? 2 : 1) : 0

        let hasPrintFinish = !isCineonLog && !options.printFinish.isNeutral
        let scanGrade = VogelMetalDeveloper.packedColorGrade(options.grade, space: options.gradeSpace)
        if !isCineonLog {
            if hasPrintFinish {
                let pf = options.printFinish
                gdesc.print_finish_enable = 1
                gdesc.print_finish_gains = (
                    VogelMetalDeveloper.finite(pf.gains.x, fallback: 1),
                    VogelMetalDeveloper.finite(pf.gains.y, fallback: 1),
                    VogelMetalDeveloper.finite(pf.gains.z, fallback: 1)
                )
                gdesc.print_finish_highlights = VogelMetalDeveloper.finite(pf.highlights)
                gdesc.print_finish_shadows = VogelMetalDeveloper.finite(pf.shadows)
                gdesc.print_finish_saturation = VogelMetalDeveloper.finite(pf.saturation, fallback: 1)
                gdesc.print_finish_vibrance = VogelMetalDeveloper.finite(pf.vibrance)
            }
            gdesc.grade_mode = scanGrade.mode
            gdesc.grade_lift_rgb = scanGrade.lift
            gdesc.grade_gamma_rgb = scanGrade.gamma
            gdesc.grade_gain_rgb = scanGrade.gain
            gdesc.enable_output_grade = scanGrade.mode != 0 ? 1 : 0
        } else {
            gdesc.enable_output_grade = 0
        }

        gdesc.digital_reference_style = scanDigitalStyle
        gdesc.digital_paper_grade = (scanDigitalStyle == UInt32(FF_DIGITAL_STYLE_LEGACY.rawValue))
            ? max(0.25, VogelMetalDeveloper.finite(options.screenGrade, fallback: 2.0) / 2.0)
            : min(max(VogelMetalDeveloper.finite(options.screenGrade, fallback: 2.0), 0.0), 5.0)

        let scanPrintToneEligible = !isCineonLog && (
            medium == FF_MEDIUM_TRANSMISSION_PRINT
            || medium == FF_MEDIUM_REFLECTION_PAPER_COLOR
            || (medium == FF_MEDIUM_DIGITAL_OUTPUT && !stock.isReversal && !stock.isReflectionPrint)
        )
        let scanPrintToneActive = scanPrintToneEligible && (options.printToneMode != .off)
        let useAutoWindowForFrame = effToneMode == .frame
            && !cal.hasExplicitDensityWindow
            && scanPrintToneActive
            && !options.meterRectExplicit
            && cal.autoWindowTable != nil
        let activeBalance3x65 = useAutoWindowForFrame ? (cal.autoWindowTable ?? cal.balance3x65) : cal.balance3x65
        let activeHasNonZeroBalance = useAutoWindowForFrame ? true : cal.hasNonZeroBalance

        if paper == .screen && !stock.isReversal && !stock.isReflectionPrint {
            if stock.isMonochrome {
                let dMin = stock.curves.map(\.dMin).reduce(0, +) / Float(max(stock.curves.count, 1))
                let mid = stock.curves.map { $0.density(logExposure: 0) }.reduce(0, +) / Float(max(stock.curves.count, 1))
                gdesc.digital_base_read = max(mid - dMin, 0.05)
            } else if stock.curves.count >= 2 {
                gdesc.digital_base_read = max(stock.curves[1].density(logExposure: 0) - stock.curves[1].dMin, 0.05)
                let clampedBands = options.receiverBands.clamped
                if clampedBands != .paper {
                    gdesc.receiver_bands_nm = (clampedBands.red, clampedBands.green, clampedBands.blue)
                }
            }
            if options.digitalReference == .autoLevels && !scanPrintToneActive {
                let lv = DigitalReferenceStyle.autoLevels.receiverLevels(
                    for: stock, sceneHighlightStops: options.sceneHighlightStops, exposureEV: safeExposureEV)
                gdesc.digital_auto_shift = (lv.shift, lv.shift, lv.shift)
                gdesc.digital_has_external_auto = 1
            }
        }

        gdesc.auto_expose = 0
        gdesc.frame_seed = UInt32(truncatingIfNeeded: options.seed)
        gdesc.display_gamut = isCineonLog
            ? FF_GAMUT_REC2020
            : (colorSpace == .srgb ? FF_GAMUT_SRGB : FF_GAMUT_DISPLAY_P3)
        gdesc.display_transfer = FF_TRANSFER_SRGB
        gdesc.display_dither_bits = dither ? 8 : 0
        // Live negative feed delivers 8-bit SDR sRGB; never hard-clamp HDR linear at 1.0.
        let liveRequestedIntent: UInt32 = (options.deliveryIntent == .hdr || options.printHDREnabled)
            ? UInt32(FF_DELIVERY_SDR_BOUNDED.rawValue)
            : options.deliveryIntent.rawValue
        gdesc.delivery_intent = isCineonLog
            ? UInt32(FF_DELIVERY_LEGACY.rawValue)
            : liveRequestedIntent
        gdesc.delivery_limit_gamut = options.deliveryLimitGamut.rawValue
        gdesc.print_hdr_headroom_stops = 0.0
        gdesc.print_hdr_shoulder = min(max(VogelMetalDeveloper.finite(options.printHDRShoulder, fallback: 0.5), 0.0), 1.0)
        gdesc.print_hdr_specular_expand = min(max(VogelMetalDeveloper.finite(options.printHDRSpecularExpansion, fallback: 0.0), -1.0), 2.0)
        gdesc.print_hdr_highlight_chroma = min(max(VogelMetalDeveloper.finite(options.printHDRHighlightChroma, fallback: 0.65), 0.0), 1.0)
        let isSDRBounded = (gdesc.delivery_intent == UInt32(FF_DELIVERY_SDR_BOUNDED.rawValue))
        gdesc.display_shoulder_knee = (!isSDRBounded && paper.supportsHDRDelivery(for: stock))
            ? FilmSDRDelivery.transparencyShoulderKnee : 0.0

        if scanPrintToneEligible {
            let effectiveToneMode: FotufilmEngine.Options.PrintToneMode =
                useAutoWindowForFrame ? .fixed : options.printToneMode
            gdesc.print_tone_mode = effectiveToneMode.rawValue
            if effectiveToneMode != .off {
                gdesc.print_exposure_ev = 0.0
            }
            gdesc.print_tone_midtone_bias_ev = min(max(VogelMetalDeveloper.finite(options.printToneMidtoneBiasEV), -2.0), 2.0)
            gdesc.print_tone_shoulder_protect = min(max(VogelMetalDeveloper.finite(options.printToneShoulderProtect, fallback: 1.0), 0.0), 1.0)
            gdesc.print_tone_shadow_open = min(max(VogelMetalDeveloper.finite(options.printToneShadowOpen, fallback: 1.0), 0.0), 1.0)
            gdesc.print_tone_bpc_mode = options.printToneBPCMode.rawValue
            let scanPrinterTrimEV: Float = (options.printToneMode != .off && scanEnlarged)
                ? ((paper.isPositivePaper ? 1.0 : -1.0) * (scanPrinter?.exposureEV ?? 0.0)) : 0.0
            gdesc.print_user_trim_ev = min(max(
                VogelMetalDeveloper.finite(options.printUserTrimEV) + (options.printToneMode != .off ? (safeScreenEV + scanPrinterTrimEV) : 0.0),
                -6.0), 6.0)
            let (scanMeterPx, scanMeterExplicit) = VogelMetalDeveloper.resolvedMeterRectPx(
                options: options, width: width, height: height)
            gdesc.meter_rect_px = scanMeterPx
            gdesc.meter_rect_explicit = scanMeterExplicit
        } else {
            gdesc.print_tone_bpc_mode = options.printToneBPCMode.rawValue
        }

        let byteCount = width * height * 4
        var outRGBA = [UInt8](unsafeUninitializedCapacity: byteCount) { _, initialized in
            initialized = byteCount
        }
        var liveResult = ff_live_scan_result_t()

        let status: ff_status_t = cal.stockID.withCString { stockCStr in
            Self.withOptionalCString(cal.printOrPaperID) { printCStr in
                func invoke(_ respPtr: UnsafePointer<Float>?,
                            _ unmixPtr: UnsafePointer<Float>?,
                            _ balPtr: UnsafePointer<Float>?) -> ff_status_t {
                    gdesc.stock_id = stockCStr
                    gdesc.print_or_paper_id = printCStr
                    gdesc.scanner_custom_response_3x81 = respPtr
                    gdesc.scanner_custom_unmix_3x3 = unmixPtr
                    gdesc.scanner_balance_lut_3x65 = balPtr
                    let prepSt = ff_live_scan_prepare(
                        session, UInt32(width), UInt32(height),
                        FF_FMT_RGBA8_UNORM, FF_FMT_RGBA8_UNORM, &gdesc)
                    guard prepSt == FF_OK else { return prepSt }
                    return decodeRGBA8.withUnsafeBytes { srcRaw in
                        outRGBA.withUnsafeMutableBytes { dstRaw in
                            var srcView = ff_host_buffer_view_t()
                            srcView.data = UnsafeMutableRawPointer(mutating: srcRaw.baseAddress)
                            srcView.width = UInt32(width)
                            srcView.height = UInt32(height)
                            srcView.row_stride_bytes = UInt32(width * 4)
                            srcView.pixel_format = FF_FMT_RGBA8_UNORM
                            srcView.color_space = 1

                            var dstView = ff_host_buffer_view_t()
                            dstView.data = dstRaw.baseAddress
                            dstView.width = UInt32(width)
                            dstView.height = UInt32(height)
                            dstView.row_stride_bytes = UInt32(width * 4)
                            dstView.pixel_format = FF_FMT_RGBA8_UNORM
                            dstView.color_space = (colorSpace == .srgb) ? 1 : 2

                            return ff_live_scan_render_host(
                                session, &srcView, &gdesc, emaAlpha, &dstView, &liveResult)
                        }
                    }
                }
                let withBal: (UnsafePointer<Float>?, UnsafePointer<Float>?) -> ff_status_t = { rPtr, uPtr in
                    if activeHasNonZeroBalance {
                        return activeBalance3x65.withUnsafeBufferPointer { invoke(rPtr, uPtr, $0.baseAddress) }
                    }
                    return invoke(rPtr, uPtr, nil)
                }
                let withUnmix: (UnsafePointer<Float>?) -> ff_status_t = { rPtr in
                    if let unmix = cal.customUnmix9 {
                        return unmix.withUnsafeBufferPointer { withBal(rPtr, $0.baseAddress) }
                    }
                    return withBal(rPtr, nil)
                }
                if let resp = cal.customResp243 {
                    return resp.withUnsafeBufferPointer { withUnmix($0.baseAddress) }
                }
                return withUnmix(nil)
            }
        }
        guard status == FF_OK else {
            throw HostEngine.Failure(
                description: "Vogel live negative conversion failed: \(VogelMetalDeveloper.lastError(fallback: "status \(status.rawValue)"))"
            )
        }
        return (outRGBA, liveResult.frame_index, liveResult.gpu_ms, liveResult.solved_exposure_ev)
    }

    private func packageFrameAnswer(body: inout [String: Any],
                                    rgba: inout [UInt8],
                                    width: Int,
                                    height: Int,
                                    format: OutputFormat,
                                    colorSpace: OutputColorSpace,
                                    parameters: [String: Any],
                                    presenter: HostPresenter?) throws -> HostService.Answer {
        if let presenter, let req = HostPresentation.Request(parameters), colorSpace == .displayP3 {
            let info: [String: Any] = ["scope": req.scope, "dynamicRange": "sdr", "headroom": 1.0]
            if let frameID = HostPresentation.present(
                rgba, frameWidth: width, format: .rgba8DisplayP3,
                region: (0, 0, width, height), to: presenter, layer: req.slot, info: info) {
                body["presented"] = ["frame": frameID, "original": 0, "dynamicRange": "sdr", "headroom": 1.0]
                return HostService.Answer(json: try JSONSerialization.data(withJSONObject: body), payload: [])
            }
        }
        switch format {
        case .rgba8:
            body["payloads"] = ["frame": [0, rgba.count]]
            return HostService.Answer(json: try JSONSerialization.data(withJSONObject: body), payload: rgba)
        case .png:
            let png = rgba.withUnsafeBytes { raw in
                StoredPNG.encode(raw.baseAddress!, width: width, height: height,
                                 rowBytes: width * 4, displayP3: colorSpace == .displayP3)
            }
            body["payloads"] = ["frame": [0, png.count]]
            return HostService.Answer(json: try JSONSerialization.data(withJSONObject: body), payload: png)
        }
    }

    // MARK: - Fast JPEG / RGBA8 Decode & 512 px Calibration Preview

    private func decodeFrameLocked(parameters: [String: Any],
                                   payload: UnsafeRawBufferPointer) throws -> (width: Int, height: Int, decodeMs: Double) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let inputFmt = (parameters["inputFormat"] as? String) ?? "jpeg"
        if inputFmt == "rgba8" {
            guard let width = parameters["width"] as? Int,
                  let height = parameters["height"] as? Int,
                  width > 0, height > 0, width <= 16384, height <= 16384 else {
                throw HostEngine.Failure(description: "inputFormat 'rgba8' requires positive 'width' and 'height'.")
            }
            let needed = width * height * 4
            guard payload.count >= needed, let base = payload.baseAddress else {
                throw HostEngine.Failure(description: "RGBA8 payload is smaller than \(width)x\(height)x4 bytes.")
            }
            if decodeRGBA8.count != needed {
                decodeRGBA8 = [UInt8](unsafeUninitializedCapacity: needed) { _, initCount in
                    initCount = needed
                }
            }
            decodeRGBA8.withUnsafeMutableBytes { dst in
                dst.baseAddress!.copyMemory(from: base, byteCount: needed)
            }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
            return (width, height, ms)
        }

        // Decode JPEG directly into reusable tightly-packed RGBA8 sRGB buffer via ImageIO + CGContext.
        let cfData = CFDataCreateWithBytesNoCopy(
            kCFAllocatorDefault,
            payload.baseAddress?.assumingMemoryBound(to: UInt8.self),
            payload.count,
            kCFAllocatorNull)
        guard let cfData,
              let src = CGImageSourceCreateWithData(cfData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw HostEngine.Failure(description: "Could not decode live-view JPEG frame.")
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0, width <= 16384, height <= 16384 else {
            throw HostEngine.Failure(description: "Decoded live-view frame has invalid dimensions \(width)x\(height).")
        }
        let needed = width * height * 4
        if decodeRGBA8.count != needed {
            decodeRGBA8 = [UInt8](unsafeUninitializedCapacity: needed) { _, initCount in
                initCount = needed
            }
        }
        let drew = decodeRGBA8.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: Self.srgbColorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else {
            throw HostEngine.Failure(description: "Could not rasterize live-view JPEG frame.")
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        return (width, height, ms)
    }

    /// Converts an sRGB RGBA8 live-view frame directly to a <= 512 px linear Rec. 2020 `ImageBuffer`
    /// using box area averaging in linear space (used once during calibration).
    static func linearRec2020Preview512(fromSRGBRGBA8 rgba: [UInt8], width: Int, height: Int) -> ImageBuffer {
        let dstSize = AreaResample.size(width: width, height: height, maxEdge: 512)
        let dw = dstSize.width, dh = dstSize.height
        let count = dw * dh
        var planeR = [Float](repeating: 0, count: count)
        var planeG = [Float](repeating: 0, count: count)
        var planeB = [Float](repeating: 0, count: count)
        let sx = Float(width) / Float(dw)
        let sy = Float(height) / Float(dh)
        rgba.withUnsafeBufferPointer { src in
            srgbToLinearLUT.withUnsafeBufferPointer { lut in
                planeR.withUnsafeMutableBufferPointer { pr in
                    planeG.withUnsafeMutableBufferPointer { pg in
                        planeB.withUnsafeMutableBufferPointer { pb in
                            for dy in 0..<dh {
                                let y0 = min(height - 1, Int(Float(dy) * sy))
                                let y1 = min(height, max(y0 + 1, Int((Float(dy + 1) * sy).rounded(.up))))
                                for dx in 0..<dw {
                                    let x0 = min(width - 1, Int(Float(dx) * sx))
                                    let x1 = min(width, max(x0 + 1, Int((Float(dx + 1) * sx).rounded(.up))))
                                    var sr: Float = 0, sg: Float = 0, sb: Float = 0
                                    var n: Float = 0
                                    for y in y0..<y1 {
                                        var p = (y * width + x0) * 4
                                        for _ in x0..<x1 {
                                            sr += lut[Int(src[p])]
                                            sg += lut[Int(src[p + 1])]
                                            sb += lut[Int(src[p + 2])]
                                            p += 4
                                            n += 1
                                        }
                                    }
                                    let inv = 1.0 / max(n, 1.0)
                                    let r = sr * inv, g = sg * inv, b = sb * inv
                                    let i = dy * dw + dx
                                    pr[i] = 0.627403896 * r + 0.329283038 * g + 0.043313066 * b
                                    pg[i] = 0.069097289 * r + 0.919540395 * g + 0.011362316 * b
                                    pb[i] = 0.016391439 * r + 0.088013308 * g + 0.895595253 * b
                                }
                            }
                        }
                    }
                }
            }
        }
        var out = ImageBuffer(width: dw, height: dh)
        out.planes = [planeR, planeG, planeB]
        return out
    }

    // MARK: - Dedicated Vogel Context & Helpers

    private func ensureReadyLocked() throws {
        if ctx != nil && session != nil { return }
        guard let shaderDir = VogelMetalDeveloper.locateShaderDirectory() else {
            throw HostEngine.Failure(description: "Vogel shaders directory not found.")
        }
        guard let packPath = VogelMetalDeveloper.locatePackPath() else {
            throw HostEngine.Failure(description: "Vogel film catalog pack not found.")
        }
        var createdCtx: ff_context_t?
        let createSt: ff_status_t = shaderDir.withCString { sdir in
            packPath.withCString { ppath in
                var desc = ff_context_desc_t()
                desc.backend = FF_GPU_METAL
                desc.compiled_shader_dir = sdir
                desc.initial_pack_path = ppath
                desc.lut_cache_entries = 16
                desc.transient_pool_bytes = 32 * 1024 * 1024
                return ff_context_create(&desc, &createdCtx)
            }
        }
        guard createSt == FF_OK, let createdCtx else {
            throw HostEngine.Failure(
                description: "Vogel live context creation failed: \(VogelMetalDeveloper.lastError(fallback: "status \(createSt.rawValue)"))"
            )
        }
        if let priorPath = VogelMetalDeveloper.locateReflectancePriorPath() {
            let priorSt = priorPath.withCString { ff_context_load_reflectance_prior(createdCtx, $0) }
            guard priorSt == FF_OK else {
                ff_context_destroy(createdCtx)
                throw HostEngine.Failure(
                    description: "Vogel live reflectance prior load failed: \(VogelMetalDeveloper.lastError(fallback: "status \(priorSt.rawValue)"))"
                )
            }
        }
        var liveSess: ff_session_live_scan_t?
        let sessSt = ff_session_live_scan_create(createdCtx, &liveSess)
        guard sessSt == FF_OK, let liveSess else {
            ff_context_destroy(createdCtx)
            throw HostEngine.Failure(
                description: "Vogel LiveScanSession creation failed: \(VogelMetalDeveloper.lastError(fallback: "status \(sessSt.rawValue)"))"
            )
        }
        ctx = createdCtx
        session = liveSess
    }

    private func resolveStockIDLocked(for stock: FilmStock, ctx: ff_context_t) throws -> String {
        if nameToStockID.isEmpty || nameToStockID[stock.name] == nil {
            for (id, preset) in FilmStock.presets { nameToStockID[preset.name] = id }
            for (id, generic) in FilmStock.genericNegativeStocks { nameToStockID[generic.name] = id }
        }
        let candidate = nameToStockID[stock.name] ?? stock.name.lowercased()
        let exists = candidate.withCString { ff_pack_has_stock(ctx, $0) }
        guard exists != 0 else {
            throw HostEngine.Failure(description: "Film '\(stock.name)' (\(candidate)) is not in the Vogel film pack.")
        }
        return candidate
    }

    private func resolveMediumLocked(paper: PrintPaper, stock: FilmStock,
                                     ctx: ff_context_t) throws -> (ff_medium_kind_t, String?) {
        func requirePrint(_ id: String) throws -> (ff_medium_kind_t, String?) {
            guard id.withCString({ ff_pack_has_print(ctx, $0) }) != 0 else {
                throw HostEngine.Failure(description: "Print stock '\(id)' is not present in the Vogel film pack.")
            }
            return (FF_MEDIUM_TRANSMISSION_PRINT, id)
        }
        func requireColorPaper(_ id: String) throws -> (ff_medium_kind_t, String?) {
            guard id.withCString({ ff_pack_has_paper(ctx, $0) }) != 0 else {
                throw HostEngine.Failure(description: "Paper '\(id)' is not present in the Vogel film pack.")
            }
            return (FF_MEDIUM_REFLECTION_PAPER_COLOR, id)
        }
        switch paper {
        case .vision2383:     return try requirePrint("vision2383")
        case .vision2393:     return try requirePrint("vision2393")
        case .eternaCP:       return try requirePrint("eterna-cp")
        case .eternaCP3521XD: return try requirePrint("eterna-cp-3521xd")
        case .exr5386:        return try requirePrint("exr-5386")
        case .agfaCP30:       return try requirePrint("agfa-cp30")
        case .ektacolorEdge:  return stock.isMonochrome ? (FF_MEDIUM_REFLECTION_PAPER_VC, "vc_bw_multigrade") : try requireColorPaper("ektacolor-edge")
        case .enduraPremier:  return stock.isMonochrome ? (FF_MEDIUM_REFLECTION_PAPER_VC, "vc_bw_multigrade") : try requireColorPaper("endura-premier")
        case .crystalArchive: return stock.isMonochrome ? (FF_MEDIUM_REFLECTION_PAPER_VC, "vc_bw_multigrade") : try requireColorPaper("crystal-archive")
        case .ilfochromeCPS1K: return try requireColorPaper("ilfochrome-cps-1k")
        case .ilfochromeCLM1K: return try requireColorPaper("ilfochrome-clm-1k")
        case .screen, .cineonLog: return stock.isReversal ? (FF_MEDIUM_DIRECT_VIEW, nil) : (FF_MEDIUM_DIGITAL_OUTPUT, nil)
        case .labScan:        return stock.isReversal ? (FF_MEDIUM_DIRECT_VIEW, nil) : (FF_MEDIUM_LAB_SCAN, nil)
        case .telecine:       return stock.isReversal ? (FF_MEDIUM_DIRECT_VIEW, nil) : (FF_MEDIUM_TELECINE, nil)
        case .negative:       return (FF_MEDIUM_DIRECT_VIEW, nil)
        }
    }

    private func statusDictionaryLocked(calibrated: Bool) -> [String: Any] {
        var out: [String: Any] = [
            "configured": true,
            "calibrated": calibrated,
            "stock": prepared?.stockID ?? configuredStockID ?? (editJSON["stock"] as? String) ?? "portra400",
            "toneMode": toneMode.rawValue,
            "emaAlpha": Double(emaAlpha),
            "colorSpace": colorSpace.rawValue,
            "format": outputFormat.rawValue,
        ]
        if let p = prepared {
            out["border"] = [Double(p.border.0), Double(p.border.1), Double(p.border.2)]
            out["flare"] = [Double(p.flare.0), Double(p.flare.1), Double(p.flare.2)]
            out["holderDetected"] = p.holderDetected
        } else if let explicitBorder {
            out["border"] = explicitBorder.map(Double.init)
        }
        return out
    }

    private static func floatTriplet(_ raw: Any) -> [Float]? {
        if let arr = raw as? [Double], arr.count == 3, arr.allSatisfy(\.isFinite) {
            return arr.map(Float.init)
        }
        if let arr = raw as? [NSNumber], arr.count == 3 {
            let floats = arr.map(\.floatValue)
            return floats.allSatisfy(\.isFinite) ? floats : nil
        }
        return nil
    }

    private static func firstSuggestedStockID(from suggestions: [[String: Any]]) -> String? {
        guard let first = suggestions.first,
              let films = first["films"] as? [[String: Any]],
              let top = films.first,
              let id = top["id"] as? String, !id.isEmpty else { return nil }
        return id
    }

    private static func withOptionalCString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        if let string { return string.withCString(body) }
        return body(nil)
    }
    #else
    func close() {}
    func configure(parameters: [String: Any], service: HostService) throws -> [String: Any] {
        throw HostEngine.Failure(description: "Live negative conversion requires the Vogel Metal renderer.")
    }
    func calibrate(parameters: [String: Any], payload: UnsafeRawBufferPointer?, service: HostService) throws -> HostService.Answer {
        throw HostEngine.Failure(description: "Live negative conversion requires the Vogel Metal renderer.")
    }
    func convertFrame(parameters: [String: Any], payload: UnsafeRawBufferPointer?, service: HostService) throws -> HostService.Answer {
        throw HostEngine.Failure(description: "Live negative conversion requires the Vogel Metal renderer.")
    }
    #endif
}

extension HostService {
    static let liveNegativeMethods: Set<String> = [
        "negativeLiveConfigure",
        "negativeLiveCalibrate",
        "negativeLiveFrame",
        "negativeLiveClose",
    ]

    func liveNegativeCall(_ method: String,
                          parameters: [String: Any],
                          payload: UnsafeRawBufferPointer?) throws -> Answer {
        switch method {
        case "negativeLiveConfigure":
            return try answer(liveNegative.configure(parameters: parameters, service: self))
        case "negativeLiveCalibrate":
            return try liveNegative.calibrate(parameters: parameters, payload: payload, service: self)
        case "negativeLiveFrame":
            return try liveNegative.convertFrame(parameters: parameters, payload: payload, service: self)
        default:
            liveNegative.close()
            return try answer(["closed": true])
        }
    }
}
