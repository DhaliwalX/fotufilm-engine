#if canImport(Metal) && FOTUFILM_SLANG_ENABLED
import Foundation
import Metal
import CFilmEngineSlang
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// Pure-Slang GPU developer backed by `FilmCAPI` on Metal.
///
/// Honors a strict no-fallback contract: whenever the Slang GPU engine is selected, initialization
/// errors, unsupported pipeline modes, missing film/print profiles, or GPU failures throw an
/// explicit `HostEngine.Failure` instead of silently falling back to Halide or CPU.
final class SlangMetalDeveloper: HostDeveloper {
    var kind: String { "slang-metal" }
    var name: String { "Slang/Metal" }

    private let lock = NSLock()
    private var ctx: ff_context_t?
    private var stillSession: ff_session_still_t?
    private var streamSession: ff_session_stream_t?

    // Reusable input GPU surface cached by (width, height, contentHash) so StillSession hits its
    // developed-film cache across print/grade edits without re-uploading identical frames (W12).
    private var inputSurface: ff_surface_t?
    private var inputWidth = 0
    private var inputHeight = 0
    private var inputHash: UInt64 = 0

    // Reusable output GPU surface + host readback buffer sized to the most recent frame.
    private var outputSurface: ff_surface_t?
    private var outputWidth = 0
    private var outputHeight = 0
    private var outputBuffer: [Float] = []

    // StreamSession prepared configuration cache.
    private var streamPreparedWidth = 0
    private var streamPreparedHeight = 0
    private var streamPreparedKey = ""

    // Reverse lookup from `FilmStock.name` -> preset stock ID in `full_catalog.ffpack`.
    private var nameToStockID: [String: String] = [:]

    deinit {
        if let surf = inputSurface, let ctx {
            ff_surface_destroy(ctx, surf)
        }
        if let surf = outputSurface, let ctx {
            ff_surface_destroy(ctx, surf)
        }
        if let streamSession {
            ff_session_stream_destroy(streamSession)
        }
        if let stillSession {
            ff_session_still_destroy(stillSession)
        }
        if let ctx {
            ff_context_destroy(ctx)
        }
    }

    /// Initializes the Slang Metal context, mounts `full_catalog.ffpack`, prewarms pipelines, and
    /// creates both still and streaming sessions. Throws immediately on any failure.
    func ensureReady() throws {
        lock.lock()
        defer { lock.unlock() }
        try ensureReadyLocked()
    }

    func prepare(stock: FilmStock, options: FotufilmEngine.Options, width: Int, height: Int) {
        // Prewarm pipelines/pack once lazily; never throw from background warmup.
        lock.lock()
        defer { lock.unlock() }
        _ = try? ensureReadyLocked()
    }

    func canDevelop(width: Int, height: Int, stock: FilmStock, options: FotufilmEngine.Options,
                    exactMath: Bool) -> Bool {
        // Slang Metal textures support up to 16384 per dimension and single-surface host uploads up to 2 GB (W13).
        guard width > 0 && height > 0 && width <= 16384 && height <= 16384 else { return false }
        return Int64(width) * Int64(height) * 16 <= Int64(2) * 1024 * 1024 * 1024
    }

    func develop(_ scene: [Float], width: Int, height: Int, stock: FilmStock, noFilm: Bool,
                 options: FotufilmEngine.Options, pace: HostDevelopPace, encode: Bool, knee: Float?,
                 shouldContinue: @escaping () -> Bool,
                 deliver: (UnsafeBufferPointer<Float>, Range<Int>, Bool) -> Void) throws {
        guard shouldContinue() else {
            throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
        }
        guard width > 0 && height > 0, scene.count >= width * height * 4 else {
            throw HostEngine.Failure(description: "Slang GPU received an invalid \(width)x\(height) scene buffer.")
        }

        // Handle no-film ("Normal") directly without touching Halide.
        if noFilm {
            try developNoFilm(scene, width: width, height: height, options: options,
                              encode: encode, knee: knee, shouldContinue: shouldContinue,
                              deliver: deliver)
            return
        }

        if options.stage != .full {
            throw HostEngine.Failure(
                description: "Slang GPU engine only supports full-pipeline rendering; switch to Halide in Settings for Pipeline Walk inspection."
            )
        }

        let paper = options.paper(for: stock)
        if paper == .cineonLog {
            throw HostEngine.Failure(
                description: "Slang GPU engine does not support Cineon Log code-value output yet; switch to Halide in Settings."
            )
        }

        lock.lock()
        defer { lock.unlock() }
        try ensureReadyLocked()
        guard let ctx, let stillSession, let streamSession else {
            throw HostEngine.Failure(description: "Slang GPU context is unavailable.")
        }

        let stockID = try resolveStockIDLocked(for: stock, ctx: ctx)
        let (medium, printOrPaperID) = try resolveMediumLocked(paper: paper, stock: stock, ctx: ctx)
        let outSurf = try ensureOutputSurfaceLocked(ctx: ctx, width: width, height: height)

        // Reuse GPU input surface when pixels haven't changed so StillSession developed cache hits (W12).
        let contentHash = Self.contentHash(scene, width: width, height: height, tag: 0x5CE0E001)
        let inSurf = try ensureInputSurfaceLocked(ctx: ctx, rgba: scene, width: width, height: height,
                                                  contentHash: contentHash)

        guard shouldContinue() else {
            throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
        }

        let safeExposureEV = Self.finite(options.exposureEV)
        let safeDevEV = Self.finite(options.developmentEV)
        let safeScreenEV = Self.finite(options.screenExposureEV)
        let safeLights = (Self.finite(options.printerLights.red, fallback: 25),
                          Self.finite(options.printerLights.green, fallback: 25),
                          Self.finite(options.printerLights.blue, fallback: 25))
        let safeBleach = Self.finite(options.bleachBypass)
        let safeGrain = max(Self.finite(options.grainScale, fallback: 1.0), 0)
        let safeHalation = max(Self.finite(options.halationScale, fallback: 1.0), 0)
        let safeCoupler = max(Self.finite(options.couplerScale, fallback: 1.0), 0)
        let safeFlare = max(Self.finite(options.flareScale), 0)
        let safeCameraPreflash = min(max(Self.finite(options.cameraPreflash), 0), 0.25)
        let safeHdrHeadroom = max(Self.finite(options.sceneHeadroom, fallback: 1.0), 1.0)
        let safeHdrRange = min(max(Self.finite(options.hdrRange, fallback: 1.0), 0), 1.0)
        let safeHdrRollOff = min(max(Self.finite(options.hdrRollOff, fallback: 1.0), 0), 2.0)

        let hasLensPass = !options.lensFilters.isEmpty || options.diffusionFilter != nil || safeFlare > 0
        // W10: Use StreamSession strictly for realtime playback so non-realtime video exports
        // use the identical StillSession path across frame 0 and frames 1..N.
        let useStream = pace.realtime
            && medium != FF_MEDIUM_REFLECTION_PAPER_VC
            && !hasLensPass

        // Scene light & white balance relative to the stock's calibrated reference illuminant.
        var wb = Self.sceneLightGains(for: stock, options: options)

        // Lens filter stack + optional diffusion glass transmittance & glare.
        let effectiveFilters = options.lensFilters.filters + (options.diffusionFilter.map { [$0.glass] } ?? [])
        let effectiveStack = LensFilterStack(
            effectiveFilters,
            compensation: options.lensFilters.compensation,
            lensFrontReflectance: options.lensFilters.lensFrontReflectance
        )
        if !options.lensFilters.isEmpty {
            let compGain = Self.finite(options.lensFilters.exposureGain(stock: stock), fallback: 1.0)
            wb = (wb.r * compGain, wb.g * compGain, wb.b * compGain)
        }

        let frameSeed = UInt32(truncatingIfNeeded: options.seed &+ pace.frameIndex &* 0x9E3779B97F4A7C15)
        // Compute physical pixel pitch from the camera aperture (frameShortEdgePixels), NOT the
        // border-expanded strip, so the overall input frame's physical mm dimensions increase
        // proportionally with any unexposed film border while keeping exact square pixels.
        let pxPerMM = max(Self.finite(options.pixelsPerMM(width: width, height: height),
                                      fallback: Float(min(width, height)) / 24.0), 1e-4)
        let gateWidthMM = max(Float(width) / pxPerMM, 1.0)
        let gateHeightMM = max(Float(height) / pxPerMM, 1.0)

        var gateRectPx: (Float, Float, Float, Float) = (0, 0, 0, 0)
        var gateRadiusPx: Float = -1.0
        var gateCornerPx: Float = 0.0
        var carrierRectPx: (Float, Float, Float, Float) = (0, 0, 0, 0)
        var carrierCornerPx: Float = 0.0
        var carrierShadowPx: Float = -1.0
        var carrierFilingPx: Float = 0.0
        var carrierCellPx: Float = 1.0
        if let edge = options.unexposedEdge {
            let m = edge.margins
            gateRectPx = (Float(m.left), Float(m.top), Float(width - m.right), Float(height - m.bottom))
            gateRadiusPx = UnexposedEdge.gateRadiusMM(fNumber: edge.fNumber) * pxPerMM
            gateCornerPx = min(UnexposedEdge.gateCornerRadiusMM * pxPerMM,
                               Float(options.frameShortEdgePixels(width: width, height: height)) / 2.0)
            if m.carrier > 0 {
                let reach = Float(m.carrier)
                let narrowest = Float(min(m.left, m.right, m.top, m.bottom)) - reach
                carrierRectPx = (reach, reach, Float(width) - reach, Float(height) - reach)
                carrierCornerPx = min(UnexposedEdge.carrierCornerRadiusMM * pxPerMM, max(narrowest, 0))
                carrierShadowPx = UnexposedEdge.carrierShadowRadiusMM * pxPerMM
                carrierFilingPx = min(UnexposedEdge.carrierFilingMM * pxPerMM, max(narrowest, 0) / 4.0)
                carrierCellPx = max(UnexposedEdge.carrierFilingCellMM * pxPerMM, 1.0)
            }
        }

        var diffusionBloomStrength: Float = 0.0
        var diffusionBloomSigmaPx: Float = 8.0
        if let diff = options.diffusionFilter {
            let focal = Self.finite(options.focalLengthMM ?? options.format.normalFocalLengthMM, fallback: 43.3)
            let halo = diff.halo(
                stock: stock,
                focalLengthMM: max(focal, 1.0),
                pixelPitchMM: 1.0 / max(pxPerMM, 1e-4),
                maximumSigmaPixels: max(Float(options.frameShortEdgePixels(width: width, height: height)) / 8.0, 4.0)
            )
            if !halo.isIdentity {
                var sumSigma: Float = 0
                var count = 0
                for row in halo.weights {
                    var ws: Float = 0
                    for (i, w) in row.enumerated() where i < halo.sigmasPixels.count {
                        ws += w * halo.sigmasPixels[i]
                    }
                    sumSigma += ws
                    count += 1
                }
                diffusionBloomStrength = min(max(Self.finite(diff.scatteredShare), 0), 1)
                diffusionBloomSigmaPx = max(count > 0 ? (sumSigma / Float(count)) : 8.0, 0.5)
            }
            let absorbMult = max(Self.finite(diff.directShare + diff.scatteredShare, fallback: 1.0), 0.1)
            wb = (wb.r * absorbMult, wb.g * absorbMult, wb.b * absorbMult)
        }
        let totalVeilingGlare = min(max(Self.finite(effectiveStack.addedVeilingGlare) + safeFlare * 0.02, 0), 0.5)

        // Ageing (expiredYears) & long-exposure reciprocity failure (shutterSeconds) curve shifts/fog.
        let (curveShift, curveFog, expiredGrainMult) = Self.curveShiftsAndFog(stock: stock, options: options)
        let safePrintCorrection = min(max(Self.finite(options.printCorrection), 0), 1)

        // Extended grain, mottle, and FilmGrain.Look controls.
        let mottleShareOverride: Float = options.grainMottleShare.map { min(max(Self.finite($0), 0), 0.9) } ?? -1.0
        let mottleRatioOverride: Float = options.grainMottleSizeRatio.map { min(max(Self.finite($0), 1), 8) } ?? 0.0
        var effGrainScale = safeGrain * expiredGrainMult
        var grainSizeScale: Float = 1.0
        var grainLumaCorrOverride: Float = -1.0
        var grainLayerWeightsScale: (Float, Float, Float) = (1.0, 1.0, 1.0)
        if options.grainModel == .film {
            let fgSize = min(max(Self.finite(options.filmGrain.size, fallback: 1.0), 0.5), 4.0)
            let fgSoft = min(max(Self.finite(options.filmGrain.softness, fallback: 1.0), 0.5), 4.0)
            let fgColour = min(max(Self.finite(options.filmGrain.colour, fallback: 1.0), 0.0), 1.0)
            effGrainScale = (safeGrain / fgSize) * expiredGrainMult
            grainSizeScale = fgSize * fgSoft
            grainLumaCorrOverride = min(max(1.0 - fgColour, 0.0), 0.999)
            grainLayerWeightsScale = (
                max(Self.finite(options.filmGrain.layers.x, fallback: 1.0), 0),
                max(Self.finite(options.filmGrain.layers.y, fallback: 1.0), 0),
                max(Self.finite(options.filmGrain.layers.z, fallback: 1.0), 0)
            )
        }

        // Extended halation controls.
        let halationReturnRatio: Float = options.halationReturnRatio.map { min(max(Self.finite($0), 0), 1) } ?? -1.0
        let halationSourceColour = min(max(Self.finite(options.halationSourceColour), 0), 1)
        let halationHazeMM: Float = options.halationHazeMM.map { max(Self.finite($0), 0) } ?? 0.0
        let halationRgbGain = Self.halationRgbGain(stock: stock, spectrumGain: options.halationReturnGain)
        let antiHalationScale = min(max(Self.finite(options.antiHalationScale, fallback: 1.0), 0), 2)
        let baseThicknessScale = min(max(Self.finite(options.baseThicknessScale, fallback: 1.0), 0.25), 4)
        let pressurePlateRefl = min(max(Self.finite(options.pressurePlateReflectance), 0), 1)

        // Extended DIR coupler & chromatic fringe controls.
        let couplerSelfScale = min(max(Self.finite(options.couplerSelfScale, fallback: 1.0), 0), 3)
        let couplerReachScale: Float
        let couplerRgScale: Float
        let couplerGbScale: Float
        if let gaps = options.couplerGapReachScales, gaps.count >= 2 {
            couplerReachScale = 1.0
            couplerRgScale = min(max(Self.finite(gaps[0], fallback: 1.0), 0), 3)
            couplerGbScale = min(max(Self.finite(gaps[1], fallback: 1.0), 0), 3)
        } else {
            couplerReachScale = min(max(Self.finite(options.couplerRangeScale, fallback: 1.0), 0), 3)
            couplerRgScale = 1.0
            couplerGbScale = 1.0
        }
        let fringeAmount: Float = options.chromaticFringeAmount.map { min(max(Self.finite($0), 0), 1) } ?? 0.0
        let fringeRadiusMM: Float = options.chromaticFringeRadiusMM.map { max(Self.finite($0), 0) } ?? 0.0

        // Enlarger, optical printer, viewing illuminant, print preflash, print surface, print detail, negative viewing.
        let enlarged = Enlarger.illuminates(stock: stock, paper: paper)
        let callierBlend: Float = (options.enlarger == .condenser && enlarged) ? 1.0 : 0.0
        let activePrinter: PrinterProfile? = enlarged ? options.printer?.normalized : nil
        let enlargerKelvin: Float = activePrinter?.lampKelvin ?? 3200.0
        let effPrintExposureEV: Float = safeScreenEV + (activePrinter?.exposureEV ?? 0.0)
        var effectiveCMY: (Float, Float, Float) = (medium == FF_MEDIUM_REFLECTION_PAPER_COLOR)
            ? (0.0, 0.0, 0.0)
            : (Self.finite(options.screenCMY.x), Self.finite(options.screenCMY.y), Self.finite(options.screenCMY.z))
        var vcMagenta: Float = 0.0
        var vcYellow: Float = 0.0
        if let pr = activePrinter {
            if medium == FF_MEDIUM_REFLECTION_PAPER_COLOR {
                effectiveCMY = (0.0, (pr.magenta - 0.4) / 0.003, (pr.yellow - 0.5) / 0.003)
            } else if medium == FF_MEDIUM_REFLECTION_PAPER_VC {
                vcMagenta = pr.magenta
                vcYellow = pr.yellow
            }
        }
        let printViewingKelvin: Float = options.printViewingKelvin.flatMap {
            ($0.isFinite && $0 > 0) ? min(max($0, 1000), 25000) : nil
        } ?? 0.0
        let printPreflash: Float = (medium == FF_MEDIUM_TRANSMISSION_PRINT
                                    || medium == FF_MEDIUM_REFLECTION_PAPER_COLOR
                                    || medium == FF_MEDIUM_REFLECTION_PAPER_VC)
            ? min(max(Self.finite(options.printerPreflash), 0), 0.10) : 0.0
        // W11: Resolve print surface strictly on reflection sheets (clean elsewhere).
        let resolvedSurface = options.printSurface.resolved(for: stock, paper: paper)
        let viewingFlare: Float = resolvedSurface.surfaceReflectance
        var shadowDetail = min(max(Self.finite(options.shadowDetail), 0), 1)
        var highlightDetail = min(max(Self.finite(options.highlightDetail), 0), 1)
        var labContrastDelta: Float = 0.0
        var labSatDelta: Float = 0.0
        if paper == .labScan {
            let dodging = min(max(Self.finite(options.labScanDodging, fallback: 1.0), 0), 2)
            let look = min(max(Self.finite(options.labScanLook, fallback: 1.0), 0), 1)
            shadowDetail = min(max(shadowDetail + (dodging - 1.0) * 0.25, 0), 1)
            highlightDetail = min(max(highlightDetail + (dodging - 1.0) * 0.15, 0), 1)
            labContrastDelta = (look - 1.0) * 0.14
            if !stock.isMonochrome {
                labSatDelta = (look - 1.0) * 0.12
            }
        }
        let negViewingMode: UInt32 = (paper == .negative)
            ? ((options.negativeViewing ?? .lightBox) == .scanner ? 2 : 1)
            : 0

        // W14: Highlights, shadows, saturation, and vibrance shape the scene BEFORE emulsion exposure
        // (matching Halide's creative_exposure), while ColorGrade and Lab Scan look act post-print.
        let sceneHighlights = min(max(Self.finite(options.highlights), -1.0), 1.0)
        let sceneShadows = min(max(Self.finite(options.shadows), -1.0), 1.0)
        let sceneSatOffset = min(max(Self.finite(options.saturation - 1.0), -1.0), 1.0)
        let sceneVibrance = min(max(Self.finite(options.vibrance), -1.0), 1.0)

        let gradeContrast = Self.finite(labContrastDelta)
        let gradeSat = Self.finite(labSatDelta)
        let packedGrade = Self.packedColorGrade(options.grade, space: options.gradeSpace)
        let enableGrade: Int32 = (packedGrade.mode != 0
            || abs(gradeContrast) > 1e-4
            || abs(gradeSat) > 1e-4) ? 1 : 0
        let transfer: ff_display_transfer_t = encode ? FF_TRANSFER_SRGB : FF_TRANSFER_LINEAR

        let digitalStyle: UInt32 = Self.digitalReferenceStyle(paper: paper, style: options.digitalReference)
        let safeScreenGrade = Self.finite(options.screenGrade, fallback: 2.0)
        let digitalPaperGrade: Float = (digitalStyle == UInt32(FF_DIGITAL_STYLE_LEGACY.rawValue))
            ? max(0.25, safeScreenGrade / 2.0)
            : min(max(safeScreenGrade, 0.0), 5.0)
        let isAutoLevels = (digitalStyle == UInt32(FF_DIGITAL_STYLE_AUTO_LEVELS.rawValue))

        if useStream {
            var sdesc = ff_stream_desc_t()
            ff_stream_desc_init_default(&sdesc)
            sdesc.medium = medium
            sdesc.exposure_ev = safeExposureEV
            sdesc.push_pull_stops = safeDevEV
            sdesc.print_exposure_ev = effPrintExposureEV
            sdesc.printer_lights_rgb = safeLights
            sdesc.dichroic_cmy = effectiveCMY
            sdesc.digital_paper_grade = digitalPaperGrade
            sdesc.digital_reference_style = digitalStyle
            sdesc.enable_mtf = 1
            sdesc.enable_halation = safeHalation > 0 ? 1 : 0
            sdesc.enable_dir = safeCoupler > 0 ? 1 : 0
            sdesc.enable_grain = effGrainScale > 0 ? 1 : 0
            sdesc.bleach_bypass = safeBleach
            sdesc.ring_depth = 2
            sdesc.base_frame_seed = frameSeed
            // W3: Host computes per-frame seed from options.seed + pace.frameIndex; keep engine
            // from advancing its internal counter so paused frames never reshuffle grain on edits.
            sdesc.freeze_grain = 1
            sdesc.enable_temporal_stats = isAutoLevels ? 1 : 0
            sdesc.apply_ema_auto_exposure = (isAutoLevels && stock.isReversal) ? 1 : 0
            sdesc.display_gamut = FF_GAMUT_DISPLAY_P3
            sdesc.display_transfer = transfer
            sdesc.gate_width_mm = gateWidthMM
            sdesc.gate_height_mm = gateHeightMM
            sdesc.wb_gains = (wb.r, wb.g, wb.b)
            sdesc.grain_scale = effGrainScale
            sdesc.halation_scale = safeHalation
            sdesc.dir_scale = safeCoupler
            sdesc.camera_preflash = safeCameraPreflash
            sdesc.hdr_headroom = safeHdrHeadroom
            sdesc.hdr_range = safeHdrRange
            sdesc.hdr_rolloff = safeHdrRollOff
            sdesc.grain_mottle_share_override = mottleShareOverride
            sdesc.grain_mottle_ratio_override = mottleRatioOverride
            sdesc.grain_size_scale = grainSizeScale
            sdesc.grain_luma_corr_override = grainLumaCorrOverride
            sdesc.grain_layer_weights_scale = grainLayerWeightsScale
            sdesc.halation_return_ratio = halationReturnRatio
            sdesc.halation_source_colour = halationSourceColour
            sdesc.halation_haze_mm = halationHazeMM
            sdesc.halation_rgb_gain = halationRgbGain
            sdesc.anti_halation_scale = antiHalationScale
            sdesc.base_thickness_scale = baseThicknessScale
            sdesc.pressure_plate_reflectance = pressurePlateRefl
            sdesc.coupler_self_scale = couplerSelfScale
            sdesc.coupler_reach_scale = couplerReachScale
            sdesc.coupler_rg_scale = couplerRgScale
            sdesc.coupler_gb_scale = couplerGbScale
            sdesc.chromatic_fringe_amount = fringeAmount
            sdesc.chromatic_fringe_radius_mm = fringeRadiusMM
            sdesc.curve_logh_shift = curveShift
            sdesc.curve_fog_d = curveFog
            sdesc.print_correction = safePrintCorrection
            sdesc.callier_blend = callierBlend
            sdesc.enlarger_kelvin = enlargerKelvin
            sdesc.print_viewing_kelvin = printViewingKelvin
            sdesc.print_preflash = printPreflash
            sdesc.viewing_flare = viewingFlare
            sdesc.shadow_detail = shadowDetail
            sdesc.highlight_detail = highlightDetail
            sdesc.negative_viewing_mode = negViewingMode
            sdesc.enable_output_grade = enableGrade
            sdesc.grade_exposure_ev = 0.0
            sdesc.grade_contrast = gradeContrast
            sdesc.grade_highlights = 0.0
            sdesc.grade_shadows = 0.0
            sdesc.grade_saturation = gradeSat
            sdesc.grade_vibrance = 0.0
            sdesc.grade_mode = packedGrade.mode
            sdesc.grade_lift_rgb = packedGrade.lift
            sdesc.grade_gamma_rgb = packedGrade.gamma
            sdesc.grade_gain_rgb = packedGrade.gain
            sdesc.scene_highlights = sceneHighlights
            sdesc.scene_shadows = sceneShadows
            sdesc.scene_saturation_offset = sceneSatOffset
            sdesc.scene_vibrance = sceneVibrance
            sdesc.gate_rect_px = gateRectPx
            sdesc.gate_radius_px = gateRadiusPx
            sdesc.gate_corner_px = gateCornerPx
            sdesc.carrier_rect_px = carrierRectPx
            sdesc.carrier_corner_px = carrierCornerPx
            sdesc.carrier_shadow_radius_px = carrierShadowPx
            sdesc.carrier_filing_depth_px = carrierFilingPx
            sdesc.carrier_filing_cell_px = carrierCellPx

            let prepKey = "\(stockID)|\(medium.rawValue)|\(printOrPaperID ?? "")|\(safeDevEV)|\(transfer.rawValue)|\(digitalStyle)|\(callierBlend)|\(enlargerKelvin)|\(printViewingKelvin)|\(negViewingMode)|\(curveShift.0),\(curveShift.1),\(curveShift.2)|\(curveFog.0),\(curveFog.1),\(curveFog.2)|\(safePrintCorrection)"
            var streamRes = ff_stream_frame_result_t()
            let renderStatus: ff_status_t = stockID.withCString { stockCStr in
                withOptionalCString(printOrPaperID) { printCStr in
                    sdesc.stock_id = stockCStr
                    sdesc.print_id = printCStr
                    if streamPreparedWidth != width || streamPreparedHeight != height || streamPreparedKey != prepKey {
                        // Clear cached key BEFORE prepare so a failed prepare never leaves a stale preparedKey.
                        streamPreparedWidth = 0
                        streamPreparedHeight = 0
                        streamPreparedKey = ""
                        let prepStatus = ff_stream_prepare(streamSession, UInt32(width), UInt32(height),
                                                           FF_FMT_RGBA32_FLOAT, &sdesc)
                        if prepStatus != FF_OK { return prepStatus }
                        streamPreparedWidth = width
                        streamPreparedHeight = height
                        streamPreparedKey = prepKey
                    }
                    return ff_stream_render(streamSession, inSurf, &sdesc, outSurf, &streamRes)
                }
            }
            guard renderStatus == FF_OK else {
                throw HostEngine.Failure(
                    description: "Slang GPU stream render failed: \(Self.lastError(fallback: "status \(renderStatus.rawValue)"))"
                )
            }
        } else {
            var gdesc = ff_graph_desc_t()
            ff_graph_desc_init_default(&gdesc)
            gdesc.producer = FF_PRODUCER_SIMULATE
            gdesc.exposure_ev = safeExposureEV
            gdesc.push_pull_stops = safeDevEV
            gdesc.enable_mtf = 1
            gdesc.enable_halation = safeHalation > 0 ? 1 : 0
            gdesc.enable_dir = safeCoupler > 0 ? 1 : 0
            gdesc.enable_grain = effGrainScale > 0 ? 1 : 0
            gdesc.bleach_bypass = safeBleach
            gdesc.frame_seed = frameSeed
            gdesc.medium = medium
            gdesc.print_exposure_ev = effPrintExposureEV
            gdesc.printer_lights_rgb = safeLights
            gdesc.dichroic_cmy = effectiveCMY
            gdesc.digital_paper_grade = digitalPaperGrade
            gdesc.digital_reference_style = digitalStyle
            gdesc.auto_expose = isAutoLevels ? 1 : 0
            gdesc.enable_output_grade = enableGrade
            gdesc.grade_exposure_ev = 0.0
            gdesc.grade_contrast = gradeContrast
            gdesc.grade_highlights = 0.0
            gdesc.grade_shadows = 0.0
            gdesc.grade_saturation = gradeSat
            gdesc.grade_vibrance = 0.0
            gdesc.grade_mode = packedGrade.mode
            gdesc.grade_lift_rgb = packedGrade.lift
            gdesc.grade_gamma_rgb = packedGrade.gamma
            gdesc.grade_gain_rgb = packedGrade.gain
            gdesc.scene_highlights = sceneHighlights
            gdesc.scene_shadows = sceneShadows
            gdesc.scene_saturation_offset = sceneSatOffset
            gdesc.scene_vibrance = sceneVibrance
            gdesc.display_gamut = FF_GAMUT_DISPLAY_P3
            gdesc.display_transfer = transfer
            gdesc.display_dither_bits = 0
            gdesc.gate_width_mm = gateWidthMM
            gdesc.gate_height_mm = gateHeightMM
            gdesc.wb_gains = (wb.r, wb.g, wb.b)
            gdesc.grain_scale = effGrainScale
            gdesc.halation_scale = safeHalation
            gdesc.dir_scale = safeCoupler
            gdesc.camera_preflash = safeCameraPreflash
            gdesc.hdr_headroom = safeHdrHeadroom
            gdesc.hdr_range = safeHdrRange
            gdesc.hdr_rolloff = safeHdrRollOff
            gdesc.grain_mottle_share_override = mottleShareOverride
            gdesc.grain_mottle_ratio_override = mottleRatioOverride
            gdesc.grain_size_scale = grainSizeScale
            gdesc.grain_luma_corr_override = grainLumaCorrOverride
            gdesc.grain_layer_weights_scale = grainLayerWeightsScale
            gdesc.halation_return_ratio = halationReturnRatio
            gdesc.halation_source_colour = halationSourceColour
            gdesc.halation_haze_mm = halationHazeMM
            gdesc.halation_rgb_gain = halationRgbGain
            gdesc.anti_halation_scale = antiHalationScale
            gdesc.base_thickness_scale = baseThicknessScale
            gdesc.pressure_plate_reflectance = pressurePlateRefl
            gdesc.coupler_self_scale = couplerSelfScale
            gdesc.coupler_reach_scale = couplerReachScale
            gdesc.coupler_rg_scale = couplerRgScale
            gdesc.coupler_gb_scale = couplerGbScale
            gdesc.chromatic_fringe_amount = fringeAmount
            gdesc.chromatic_fringe_radius_mm = fringeRadiusMM
            gdesc.curve_logh_shift = curveShift
            gdesc.curve_fog_d = curveFog
            gdesc.print_correction = safePrintCorrection
            gdesc.callier_blend = callierBlend
            gdesc.enlarger_kelvin = enlargerKelvin
            gdesc.print_viewing_kelvin = printViewingKelvin
            gdesc.print_preflash = printPreflash
            gdesc.viewing_flare = viewingFlare
            gdesc.shadow_detail = shadowDetail
            gdesc.highlight_detail = highlightDetail
            gdesc.negative_viewing_mode = negViewingMode
            gdesc.vc_magenta = vcMagenta
            gdesc.vc_yellow = vcYellow
            gdesc.gate_rect_px = gateRectPx
            gdesc.gate_radius_px = gateRadiusPx
            gdesc.gate_corner_px = gateCornerPx
            gdesc.carrier_rect_px = carrierRectPx
            gdesc.carrier_corner_px = carrierCornerPx
            gdesc.carrier_shadow_radius_px = carrierShadowPx
            gdesc.carrier_filing_depth_px = carrierFilingPx
            gdesc.carrier_filing_cell_px = carrierCellPx
            gdesc.lens_veiling_glare = totalVeilingGlare
            gdesc.lens_bloom_strength = diffusionBloomStrength
            gdesc.lens_bloom_sigma_px = diffusionBloomSigmaPx
            if !effectiveStack.isEmpty {
                gdesc.lens_use_custom_filter = 1
                gdesc.lens_compensate_filter_factor = 0
                let trans = effectiveStack.transmittance
                withUnsafeMutablePointer(to: &gdesc.lens_custom_filter_trans) { ptr in
                    ptr.withMemoryRebound(to: Float.self, capacity: 81) { buf in
                        for i in 0..<min(trans.count, 81) {
                            buf[i] = min(max(Self.finite(trans[i], fallback: 1.0), 0), 1)
                        }
                    }
                }
            }
            switch resolvedSurface {
            case .clean, .glossy: gdesc.finishing_surface = FF_FINISH_GLOSSY
            case .lustre:         gdesc.finishing_surface = FF_FINISH_LUSTRE
            case .matte:          gdesc.finishing_surface = FF_FINISH_MATTE_RAG
            }

            var stillRes = ff_still_render_result_t()
            let renderStatus: ff_status_t = stockID.withCString { stockCStr in
                withOptionalCString(printOrPaperID) { printCStr in
                    gdesc.stock_id = stockCStr
                    gdesc.print_or_paper_id = printCStr
                    return ff_still_render(stillSession, inSurf, contentHash, &gdesc, nil, outSurf, &stillRes)
                }
            }
            guard renderStatus == FF_OK else {
                throw HostEngine.Failure(
                    description: "Slang GPU still render failed: \(Self.lastError(fallback: "status \(renderStatus.rawValue)"))"
                )
            }
        }

        guard shouldContinue() else {
            throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
        }

        let needed = width * height * 4
        if outputBuffer.count < needed {
            outputBuffer = [Float](repeating: 0, count: needed)
        }
        let readStatus: ff_status_t = outputBuffer.withUnsafeMutableBytes { raw in
            var dst = ff_host_buffer_view_t()
            dst.data = raw.baseAddress
            dst.width = UInt32(width)
            dst.height = UInt32(height)
            dst.row_stride_bytes = UInt32(width * 16)
            dst.pixel_format = FF_FMT_RGBA32_FLOAT
            dst.color_space = 2
            return ff_surface_readback_host(ctx, outSurf, &dst)
        }
        guard readStatus == FF_OK else {
            throw HostEngine.Failure(
                description: "Slang GPU readback failed: \(Self.lastError(fallback: "status \(readStatus.rawValue)"))"
            )
        }

        guard shouldContinue() else {
            throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
        }

        outputBuffer.withUnsafeBufferPointer { ptr in
            deliver(UnsafeBufferPointer(start: ptr.baseAddress, count: needed), 0..<height, encode)
        }
    }

    func printScan(width: Int, height: Int, stock: FilmStock, options: FotufilmEngine.Options,
                   calibration: ApproximateNegativeScan, shouldContinue: @escaping () -> Bool,
                   readScan: (Range<Int>, UnsafeMutableBufferPointer<Float>) -> Void,
                   writeRows: (Range<Int>, UnsafeBufferPointer<Float>) -> Void) throws {
        guard shouldContinue() else {
            throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
        }
        let paper = options.paper(for: stock)
        if paper == .cineonLog {
            throw HostEngine.Failure(
                description: "Slang GPU engine does not support Cineon Log scan output yet; switch to Halide in Settings."
            )
        }

        let count = width * height
        var scanRGBA = [Float](repeating: 0, count: count * 4)
        scanRGBA.withUnsafeMutableBufferPointer { readScan(0..<height, $0) }

        // W8: Evaluate full ApproximateNegativeScan calibration (border, flare, crosstalk weights,
        // per-record gains, baseDensity, 65-sample balance curve, opaque holder vs invalid black).
        var calibratedNetD = [Float](repeating: 0, count: count * 4)
        var invalidBlack = [Bool](repeating: false, count: count)
        let baseD0 = calibration.baseDensity.count > 0 ? calibration.baseDensity[0] : 0
        let baseD1 = calibration.baseDensity.count > 1 ? calibration.baseDensity[1] : baseD0
        let baseD2 = calibration.baseDensity.count > 2 ? calibration.baseDensity[2] : baseD0
        let opqD = ApproximateNegativeScan.opaqueDensity
        for i in 0..<count {
            let sample = SIMD3<Float>(scanRGBA[i * 4], scanRGBA[i * 4 + 1], scanRGBA[i * 4 + 2])
            if let d = calibration.density(of: sample) {
                calibratedNetD[i * 4 + 0] = d.x - baseD0
                calibratedNetD[i * 4 + 1] = d.y - baseD1
                calibratedNetD[i * 4 + 2] = d.z - baseD2
                calibratedNetD[i * 4 + 3] = 1
            } else if calibration.isOpaque(sample) {
                // Opaque holder / dark sample: high density above base so the print renders paper white.
                calibratedNetD[i * 4 + 0] = opqD
                calibratedNetD[i * 4 + 1] = opqD
                calibratedNetD[i * 4 + 2] = opqD
                calibratedNetD[i * 4 + 3] = 1
            } else {
                // Non-finite or bare-light sample outside film bounds: painted black after print stage.
                invalidBlack[i] = true
                calibratedNetD[i * 4 + 3] = 1
            }
        }

        lock.lock()
        defer { lock.unlock() }
        try ensureReadyLocked()
        guard let ctx, let stillSession else {
            throw HostEngine.Failure(description: "Slang GPU context is unavailable.")
        }

        let stockID = try resolveStockIDLocked(for: stock, ctx: ctx)
        let (medium, printOrPaperID) = try resolveMediumLocked(paper: paper, stock: stock, ctx: ctx)
        let outSurf = try ensureOutputSurfaceLocked(ctx: ctx, width: width, height: height)

        let contentHash = Self.contentHash(calibratedNetD, width: width, height: height, tag: 0x5CA00002)
        let inSurf = try ensureInputSurfaceLocked(ctx: ctx, rgba: calibratedNetD, width: width, height: height,
                                                  contentHash: contentHash)

        var gdesc = ff_graph_desc_t()
        ff_graph_desc_init_default(&gdesc)
        gdesc.producer = FF_PRODUCER_SCAN
        gdesc.scanner_tier = 2
        gdesc.scanner_backlight = 0
        gdesc.scanner_sensor = 0
        gdesc.scanner_anchor_mode = 2 // PreCalibratedNetDensity
        gdesc.scanner_color_separation = 1.0
        gdesc.medium = medium
        let scanEnlarged = Enlarger.illuminates(stock: stock, paper: paper)
        let scanPrinter = scanEnlarged ? options.printer?.normalized : nil
        gdesc.print_exposure_ev = Self.finite(options.screenExposureEV) + (scanPrinter?.exposureEV ?? 0.0)
        gdesc.printer_lights_rgb = (Self.finite(options.printerLights.red, fallback: 25),
                                    Self.finite(options.printerLights.green, fallback: 25),
                                    Self.finite(options.printerLights.blue, fallback: 25))
        let scanDigitalStyle = Self.digitalReferenceStyle(paper: paper, style: options.digitalReference)
        if let pr = scanPrinter, medium == FF_MEDIUM_REFLECTION_PAPER_COLOR {
            gdesc.dichroic_cmy = (0.0, (pr.magenta - 0.4) / 0.003, (pr.yellow - 0.5) / 0.003)
        } else if medium == FF_MEDIUM_REFLECTION_PAPER_COLOR {
            gdesc.dichroic_cmy = (0.0, 0.0, 0.0)
        } else {
            gdesc.dichroic_cmy = (Self.finite(options.screenCMY.x),
                                  Self.finite(options.screenCMY.y),
                                  Self.finite(options.screenCMY.z))
        }
        if let pr = scanPrinter, medium == FF_MEDIUM_REFLECTION_PAPER_VC {
            gdesc.vc_magenta = pr.magenta
            gdesc.vc_yellow = pr.yellow
        }
        gdesc.enlarger_kelvin = scanPrinter?.lampKelvin ?? 3200.0
        gdesc.callier_blend = (options.enlarger == .condenser && scanEnlarged) ? 1.0 : 0.0
        gdesc.print_viewing_kelvin = options.printViewingKelvin.flatMap {
            ($0.isFinite && $0 > 0) ? min(max($0, 1000), 25000) : nil
        } ?? 0.0
        gdesc.print_preflash = (medium == FF_MEDIUM_TRANSMISSION_PRINT
                                || medium == FF_MEDIUM_REFLECTION_PAPER_COLOR
                                || medium == FF_MEDIUM_REFLECTION_PAPER_VC)
            ? min(max(Self.finite(options.printerPreflash), 0), 0.10) : 0.0
        let resolvedScanSurface = options.printSurface.resolved(for: stock, paper: paper)
        gdesc.viewing_flare = resolvedScanSurface.surfaceReflectance
        gdesc.shadow_detail = min(max(Self.finite(options.shadowDetail), 0), 1)
        gdesc.highlight_detail = min(max(Self.finite(options.highlightDetail), 0), 1)
        gdesc.negative_viewing_mode = (paper == .negative)
            ? ((options.negativeViewing ?? .lightBox) == .scanner ? 2 : 1)
            : 0

        // W8: NegativeScanPrint moves highlights/shadows/saturation/vibrance/fallback-gains into
        // options.printFinish, which runs on linear Display P3 BEFORE options.grade (matching Frame.h).
        let hasPrintFinish = !options.printFinish.isNeutral
        let scanGrade = Self.packedColorGrade(options.grade, space: options.gradeSpace)
        if !hasPrintFinish {
            gdesc.grade_mode = scanGrade.mode
            gdesc.grade_lift_rgb = scanGrade.lift
            gdesc.grade_gamma_rgb = scanGrade.gamma
            gdesc.grade_gain_rgb = scanGrade.gain
            gdesc.enable_output_grade = scanGrade.mode != 0 ? 1 : 0
        } else {
            gdesc.enable_output_grade = 0
        }
        switch resolvedScanSurface {
        case .clean, .glossy: gdesc.finishing_surface = FF_FINISH_GLOSSY
        case .lustre:         gdesc.finishing_surface = FF_FINISH_LUSTRE
        case .matte:          gdesc.finishing_surface = FF_FINISH_MATTE_RAG
        }
        gdesc.digital_reference_style = scanDigitalStyle
        gdesc.digital_paper_grade = (scanDigitalStyle == UInt32(FF_DIGITAL_STYLE_LEGACY.rawValue))
            ? max(0.25, Self.finite(options.screenGrade, fallback: 2.0) / 2.0)
            : min(max(Self.finite(options.screenGrade, fallback: 2.0), 0.0), 5.0)
        gdesc.auto_expose = (scanDigitalStyle == UInt32(FF_DIGITAL_STYLE_AUTO_LEVELS.rawValue)
                             || scanDigitalStyle == UInt32(FF_DIGITAL_STYLE_LEGACY.rawValue)) ? 1 : 0
        gdesc.display_gamut = FF_GAMUT_DISPLAY_P3
        gdesc.display_transfer = FF_TRANSFER_LINEAR

        var stillRes = ff_still_render_result_t()
        let renderStatus: ff_status_t = stockID.withCString { stockCStr in
            withOptionalCString(printOrPaperID) { printCStr in
                gdesc.stock_id = stockCStr
                gdesc.print_or_paper_id = printCStr
                return ff_still_render(stillSession, inSurf, contentHash, &gdesc, nil, outSurf, &stillRes)
            }
        }
        guard renderStatus == FF_OK else {
            throw HostEngine.Failure(
                description: "Slang GPU scan print failed: \(Self.lastError(fallback: "status \(renderStatus.rawValue)"))"
            )
        }

        guard shouldContinue() else {
            throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
        }

        let needed = count * 4
        if outputBuffer.count < needed {
            outputBuffer = [Float](repeating: 0, count: needed)
        }
        let readStatus: ff_status_t = outputBuffer.withUnsafeMutableBytes { raw in
            var dst = ff_host_buffer_view_t()
            dst.data = raw.baseAddress
            dst.width = UInt32(width)
            dst.height = UInt32(height)
            dst.row_stride_bytes = UInt32(width * 16)
            dst.pixel_format = FF_FMT_RGBA32_FLOAT
            dst.color_space = 2
            return ff_surface_readback_host(ctx, outSurf, &dst)
        }
        guard readStatus == FF_OK else {
            throw HostEngine.Failure(
                description: "Slang GPU scan readback failed: \(Self.lastError(fallback: "status \(readStatus.rawValue)"))"
            )
        }

        // Apply printFinish -> grade in exact Frame.h order on linear Display P3, and paint invalid samples black.
        let applyGradePost = hasPrintFinish && !options.grade.isNeutral
        if hasPrintFinish || invalidBlack.contains(true) {
            for i in 0..<count {
                if invalidBlack[i] {
                    outputBuffer[i * 4 + 0] = 0
                    outputBuffer[i * 4 + 1] = 0
                    outputBuffer[i * 4 + 2] = 0
                    outputBuffer[i * 4 + 3] = 1
                } else if hasPrintFinish {
                    var p3 = SIMD3<Float>(outputBuffer[i * 4], outputBuffer[i * 4 + 1], outputBuffer[i * 4 + 2])
                    p3 = options.printFinish.apply(p3)
                    if applyGradePost {
                        p3 = options.grade.apply(p3, in: options.gradeSpace)
                    }
                    outputBuffer[i * 4 + 0] = p3.x
                    outputBuffer[i * 4 + 1] = p3.y
                    outputBuffer[i * 4 + 2] = p3.z
                    outputBuffer[i * 4 + 3] = 1
                }
            }
        }

        outputBuffer.withUnsafeBufferPointer { ptr in
            writeRows(0..<height, UnsafeBufferPointer(start: ptr.baseAddress, count: needed))
        }
    }

    // MARK: - Internals

    private static func finite(_ value: Float, fallback: Float = 0) -> Float {
        value.isFinite ? value : fallback
    }

    private static func xyzToLinearRec2020(_ xy: SIMD2<Float>) -> SIMD3<Float> {
        guard xy.y > 1e-6 else { return SIMD3<Float>(1, 1, 1) }
        let x = xy.x / xy.y
        let y: Float = 1.0
        let z = (1.0 - xy.x - xy.y) / xy.y
        return SIMD3<Float>(
             1.7166511880 * x - 0.3556707838 * y - 0.2533662814 * z,
            -0.6666843518 * x + 1.6164812366 * y + 0.0157685458 * z,
             0.0176398574 * x - 0.0427706133 * y + 0.9421031212 * z
        )
    }

    /// Relative linear Rec.2020 scene-light multipliers for the user's Source Illuminant + Warmth/Tint
    /// relative to the film stock's calibrated reference illuminant.
    private static func sceneLightGains(for stock: FilmStock,
                                        options: FotufilmEngine.Options) -> (r: Float, g: Float, b: Float) {
        if options.sceneIlluminantSpectrum.isEmpty
            && options.sceneIlluminantChromaticity == nil
            && options.sceneIlluminantKelvin == nil
            && options.whiteBalance.isNeutral {
            return (1, 1, 1)
        }
        let refK = finite(stock.referenceIlluminantKelvin, fallback: WhiteBalance.neutralKelvin)
        let sceneSpec = options.resolvedSceneSpectrum(referenceKelvin: refK)
        let refSpec = Illuminant.atLocus(kelvin: refK)
        let srcRGB = xyzToLinearRec2020(Illuminant.chromaticity(sceneSpec))
        let refRGB = xyzToLinearRec2020(Illuminant.chromaticity(refSpec))
        let gR = srcRGB.x / max(refRGB.x, 1e-6)
        let gG = srcRGB.y / max(refRGB.y, 1e-6)
        let gB = srcRGB.z / max(refRGB.z, 1e-6)
        return (finite(gR, fallback: 1), finite(gG, fallback: 1), finite(gB, fallback: 1))
    }

    /// Reduces an 81-band halation return gain spectrum into per-layer RGB multipliers weighted by the
    /// stock's own spectral sensitivities under D65.
    private static func halationRgbGain(stock: FilmStock,
                                        spectrumGain: [Float]) -> (Float, Float, Float) {
        guard spectrumGain.count == SpectralGrid.count,
              stock.spectralProfile.layerSensitivity.count >= 3 else {
            return (1, 1, 1)
        }
        var out: [Float] = [1, 1, 1]
        for c in 0..<3 {
            let sens = stock.spectralProfile.layerSensitivity[c]
            guard sens.count == SpectralGrid.count else { continue }
            var num: Float = 0
            var den: Float = 0
            for i in 0..<SpectralGrid.count {
                let w = sens[i] * SpectralGrid.d65[i]
                let g = max(finite(spectrumGain[i], fallback: 1), 0)
                num += w * g
                den += w
            }
            if den > 1e-9 { out[c] = min(max(num / den, 0), 4) }
        }
        return (out[0], out[1], out[2])
    }

    /// Computes exact per-layer log10(H) shift, fog density, and grain multiplier for expired film
    /// (`ExpiredFilm.swift`) and long-exposure reciprocity failure (`Reciprocity.swift`).
    private static func curveShiftsAndFog(stock: FilmStock,
                                          options: FotufilmEngine.Options)
        -> (shift: (Float, Float, Float), fog: (Float, Float, Float), grainMult: Float) {
        var shift: [Float] = [0, 0, 0]
        var fog: [Float] = [0, 0, 0]
        var grainMult: Float = 1.0
        let perStop = Float(log10(2.0))

        let years = min(max(finite(options.expiredYears), 0), 100)
        if years > 0 {
            let decades = years / 10.0
            let weights: [Float] = [0.7, 1.0, 1.3]
            var fogSum: Float = 0
            for c in 0..<3 {
                let lostStops = decades * weights[c]
                let f = 0.08 * lostStops
                shift[c] += lostStops * perStop
                fog[c] += f
                fogSum += f
            }
            grainMult *= 1.0 + fogSum / 3.0
        }

        if let shutter = options.shutterSeconds, shutter.isFinite,
           let rec = stock.reciprocityFailure,
           shutter > rec.thresholdSeconds,
           rec.lostStopsPerDecade > 0 {
            let covered = min(shutter, rec.statedThroughSeconds ?? shutter)
            let decades = log10(covered / max(rec.thresholdSeconds, 1e-6))
            let defW: [Float] = stock.isMonochrome ? [1, 1, 1] : [1.2, 0.8, 1.0]
            for c in 0..<3 {
                let w = (rec.layerWeights != nil && c < rec.layerWeights!.count) ? rec.layerWeights![c] : defW[c]
                shift[c] += rec.lostStopsPerDecade * decades * w * perStop
            }
        }

        return ((shift[0], shift[1], shift[2]), (fog[0], fog[1], fog[2]), grainMult)
    }

    /// Packs `ColorGrade` + `ColorGrade.Space` into the exact levelled `(lift, gain, inverseGamma)`
    /// payload consumed by `applyPointwiseOutputGrade` when `grade_mode` is 1 (linear) or 2 (encoded).
    private static func packedColorGrade(_ grade: ColorGrade, space: ColorGrade.Space)
        -> (mode: UInt32, lift: (Float, Float, Float), gamma: (Float, Float, Float), gain: (Float, Float, Float)) {
        if grade.isNeutral {
            return (0, (0, 0, 0), (0, 0, 0), (0, 0, 0))
        }
        var lift = grade.lift
        var gain = grade.gain
        let invGamma = grade.inverseGamma
        let blackPt = min(max(finite(grade.blackPoint, fallback: 0), 0), 0.5)
        let whitePt = min(max(finite(grade.whitePoint, fallback: 1), 0.5), 1.0)
        if blackPt != 0 || whitePt != 1 {
            let bW = (space == .encoded) ? blackPt : ColorScience.gradingDecode(blackPt)
            let wW = (space == .encoded) ? whitePt : ColorScience.gradingDecode(whitePt)
            for c in 0..<3 {
                let root = 1.0 / max(invGamma[c], 1e-4)
                let lo = pow(max(bW, 0), root)
                let hi = pow(max(wW, 0), root)
                lift[c] = lo + (hi - lo) * lift[c]
                gain[c] = lo + (hi - lo) * gain[c]
            }
        }
        let mode: UInt32 = (space == .encoded) ? 2 : 1
        return (mode,
                (finite(lift.x), finite(lift.y), finite(lift.z)),
                (finite(invGamma.x, fallback: 1), finite(invGamma.y, fallback: 1), finite(invGamma.z, fallback: 1)),
                (finite(gain.x, fallback: 1), finite(gain.y, fallback: 1), finite(gain.z, fallback: 1)))
    }

    private static func digitalReferenceStyle(paper: PrintPaper, style: DigitalReferenceStyle) -> UInt32 {
        switch paper {
        case .screen:
            switch style {
            case .referenceExposure: return UInt32(FF_DIGITAL_STYLE_REFERENCE_EXPOSURE.rawValue)
            case .gradedPrint:       return UInt32(FF_DIGITAL_STYLE_GRADED_PRINT.rawValue)
            case .autoLevels:        return UInt32(FF_DIGITAL_STYLE_AUTO_LEVELS.rawValue)
            }
        case .labScan:
            return UInt32(FF_DIGITAL_STYLE_AUTO_LEVELS.rawValue)
        case .telecine:
            return UInt32(FF_DIGITAL_STYLE_GRADED_PRINT.rawValue)
        default:
            return UInt32(FF_DIGITAL_STYLE_LEGACY.rawValue)
        }
    }

    private func ensureReadyLocked() throws {
        if ctx != nil && stillSession != nil && streamSession != nil { return }

        guard let shaderDir = Self.locateShaderDirectory() else {
            throw HostEngine.Failure(
                description: "Slang GPU shaders directory not found (expected compiled Metal shaders under slang/shaders/metal or FOTUFILM_SLANG_SHADERS)."
            )
        }
        guard let packPath = Self.locatePackPath() else {
            throw HostEngine.Failure(
                description: "Slang GPU film catalog pack not found (expected slang/full_catalog.ffpack or FOTUFILM_SLANG_PACK)."
            )
        }

        var createdCtx: ff_context_t?
        let createStatus: ff_status_t = shaderDir.withCString { sdir in
            packPath.withCString { ppath in
                var desc = ff_context_desc_t()
                desc.backend = FF_GPU_METAL
                desc.compiled_shader_dir = sdir
                desc.initial_pack_path = ppath
                desc.lut_cache_entries = 64
                desc.transient_pool_bytes = 256 * 1024 * 1024
                return ff_context_create(&desc, &createdCtx)
            }
        }
        guard createStatus == FF_OK, let createdCtx else {
            throw HostEngine.Failure(
                description: "Slang GPU context creation failed: \(Self.lastError(fallback: "status \(createStatus.rawValue)"))"
            )
        }

        if let priorPath = Self.locateReflectancePriorPath() {
            let priorStatus = priorPath.withCString { ff_context_load_reflectance_prior(createdCtx, $0) }
            guard priorStatus == FF_OK else {
                ff_context_destroy(createdCtx)
                throw HostEngine.Failure(
                    description: "Slang GPU reflectance prior load failed: \(Self.lastError(fallback: "status \(priorStatus.rawValue)"))"
                )
            }
        }

        let warmStatus = ff_context_prewarm_pipelines(createdCtx, nil, 0)
        guard warmStatus == FF_OK else {
            ff_context_destroy(createdCtx)
            throw HostEngine.Failure(
                description: "Slang GPU Metal pipeline prewarm failed: \(Self.lastError(fallback: "status \(warmStatus.rawValue)"))"
            )
        }

        var still: ff_session_still_t?
        let stillStatus = ff_session_still_create(createdCtx, 1024, &still)
        guard stillStatus == FF_OK, let still else {
            ff_context_destroy(createdCtx)
            throw HostEngine.Failure(
                description: "Slang GPU StillSession creation failed: \(Self.lastError(fallback: "status \(stillStatus.rawValue)"))"
            )
        }

        var stream: ff_session_stream_t?
        let streamStatus = ff_session_stream_create(createdCtx, &stream)
        guard streamStatus == FF_OK, let stream else {
            ff_session_still_destroy(still)
            ff_context_destroy(createdCtx)
            throw HostEngine.Failure(
                description: "Slang GPU StreamSession creation failed: \(Self.lastError(fallback: "status \(streamStatus.rawValue)"))"
            )
        }

        self.ctx = createdCtx
        self.stillSession = still
        self.streamSession = stream
    }

    private func ensureInputSurfaceLocked(ctx: ff_context_t, rgba: [Float], width: Int, height: Int,
                                          contentHash: UInt64) throws -> ff_surface_t {
        if let surf = inputSurface, inputWidth == width, inputHeight == height, inputHash == contentHash {
            return surf
        }
        if let surf = inputSurface {
            ff_surface_destroy(ctx, surf)
            inputSurface = nil
            inputWidth = 0
            inputHeight = 0
            inputHash = 0
        }
        var uploaded: ff_surface_t?
        let st: ff_status_t = rgba.withUnsafeBytes { raw in
            var view = ff_host_buffer_view_t()
            view.data = UnsafeMutableRawPointer(mutating: raw.baseAddress)
            view.width = UInt32(width)
            view.height = UInt32(height)
            view.row_stride_bytes = UInt32(width * 16)
            view.pixel_format = FF_FMT_RGBA32_FLOAT
            view.color_space = 0
            return ff_surface_upload_host(ctx, &view, &uploaded)
        }
        guard st == FF_OK, let uploaded else {
            throw HostEngine.Failure(
                description: "Slang GPU upload failed: \(Self.lastError(fallback: "status \(st.rawValue)"))"
            )
        }
        inputSurface = uploaded
        inputWidth = width
        inputHeight = height
        inputHash = contentHash
        return uploaded
    }

    private func ensureOutputSurfaceLocked(ctx: ff_context_t, width: Int, height: Int) throws -> ff_surface_t {
        if let surf = outputSurface, outputWidth == width, outputHeight == height {
            return surf
        }
        if let surf = outputSurface {
            ff_surface_destroy(ctx, surf)
            outputSurface = nil
        }
        var surf: ff_surface_t?
        let usage = FF_USAGE_RENDER_TARGET.rawValue | FF_USAGE_COPY_SRC.rawValue | FF_USAGE_SAMPLED.rawValue
        let st = ff_surface_create(ctx, UInt32(width), UInt32(height), FF_FMT_RGBA32_FLOAT, usage, &surf)
        guard st == FF_OK, let surf else {
            throw HostEngine.Failure(
                description: "Slang GPU output surface (\(width)x\(height)) allocation failed: \(Self.lastError(fallback: "status \(st.rawValue)"))"
            )
        }
        outputSurface = surf
        outputWidth = width
        outputHeight = height
        return surf
    }

    private func resolveStockIDLocked(for stock: FilmStock, ctx: ff_context_t) throws -> String {
        if nameToStockID.isEmpty || nameToStockID[stock.name] == nil {
            for (id, preset) in FilmStock.presets {
                nameToStockID[preset.name] = id
            }
        }
        let candidate = nameToStockID[stock.name] ?? stock.name.lowercased()
        let exists = candidate.withCString { ff_pack_has_stock(ctx, $0) }
        guard exists != 0 else {
            throw HostEngine.Failure(
                description: "Film '\(stock.name)' (\(candidate)) is not in the Slang GPU film pack (no fallback to Halide)."
            )
        }
        return candidate
    }

    private func resolveMediumLocked(paper: PrintPaper, stock: FilmStock,
                                     ctx: ff_context_t) throws -> (ff_medium_kind_t, String?) {
        if optionsIndicatesNegative(paper: paper) {
            return (FF_MEDIUM_DIRECT_VIEW, nil)
        }
        switch paper {
        case .vision2383:
            return try requirePrint("vision2383", ctx: ctx)
        case .vision2393:
            return try requirePrint("vision2393", ctx: ctx)
        case .eternaCP:
            return try requirePrint("eterna-cp", ctx: ctx)
        case .eternaCP3521XD:
            return try requirePrint("eterna-cp-3521xd", ctx: ctx)
        case .exr5386:
            return try requirePrint("exr-5386", ctx: ctx)
        case .agfaCP30:
            return try requirePrint("agfa-cp30", ctx: ctx)
        case .ektacolorEdge:
            if stock.isMonochrome {
                return try requireVCPaper("vc_bw_multigrade", ctx: ctx)
            }
            return try requireColorPaper("ektacolor-edge", ctx: ctx)
        case .enduraPremier:
            if stock.isMonochrome {
                return try requireVCPaper("vc_bw_multigrade", ctx: ctx)
            }
            return try requireColorPaper("endura-premier", ctx: ctx)
        case .crystalArchive:
            if stock.isMonochrome {
                return try requireVCPaper("vc_bw_multigrade", ctx: ctx)
            }
            return try requireColorPaper("crystal-archive", ctx: ctx)
        case .ilfochromeCPS1K:
            return try requireColorPaper("ilfochrome-cps-1k", ctx: ctx)
        case .ilfochromeCLM1K:
            return try requireColorPaper("ilfochrome-clm-1k", ctx: ctx)
        case .screen, .labScan, .telecine:
            if stock.isReversal {
                return (FF_MEDIUM_DIRECT_VIEW, nil)
            }
            return (FF_MEDIUM_DIGITAL_OUTPUT, nil)
        case .negative:
            return (FF_MEDIUM_DIRECT_VIEW, nil)
        case .cineonLog:
            throw HostEngine.Failure(
                description: "Slang GPU engine does not support Cineon Log code-value output yet; switch to Halide in Settings."
            )
        }
    }

    private func optionsIndicatesNegative(paper: PrintPaper) -> Bool {
        paper == .negative
    }

    private func requirePrint(_ id: String, ctx: ff_context_t) throws -> (ff_medium_kind_t, String?) {
        let ok = id.withCString { ff_pack_has_print(ctx, $0) }
        guard ok != 0 else {
            throw HostEngine.Failure(
                description: "Print stock '\(id)' is not present in the Slang GPU film pack (no fallback to Halide)."
            )
        }
        return (FF_MEDIUM_TRANSMISSION_PRINT, id)
    }

    private func requireColorPaper(_ id: String, ctx: ff_context_t) throws -> (ff_medium_kind_t, String?) {
        let ok = id.withCString { ff_pack_has_paper(ctx, $0) }
        guard ok != 0 else {
            throw HostEngine.Failure(
                description: "Paper '\(id)' is not present in the Slang GPU film pack (no fallback to Halide)."
            )
        }
        return (FF_MEDIUM_REFLECTION_PAPER_COLOR, id)
    }

    private func requireVCPaper(_ id: String, ctx: ff_context_t) throws -> (ff_medium_kind_t, String?) {
        let ok = id.withCString { ff_pack_has_paper(ctx, $0) }
        guard ok != 0 else {
            throw HostEngine.Failure(
                description: "Monochrome paper '\(id)' is not present in the Slang GPU film pack (no fallback to Halide)."
            )
        }
        return (FF_MEDIUM_REFLECTION_PAPER_VC, id)
    }

    private func developNoFilm(_ scene: [Float], width: Int, height: Int,
                               options: FotufilmEngine.Options, encode: Bool, knee: Float?,
                               shouldContinue: @escaping () -> Bool,
                               deliver: (UnsafeBufferPointer<Float>, Range<Int>, Bool) -> Void) throws {
        let count = width * height
        let expGain = exp2(options.exposureEV)
        let wb = options.sceneLightGains
        let grade = options.grade
        let gradeNeutral = grade.isNeutral
        let shoulderKnee = knee ?? FilmSDRDelivery.boundedShoulderKnee
        let edge = options.unexposedEdge
        let pxPerMM = max(Self.finite(options.pixelsPerMM(width: width, height: height),
                                      fallback: Float(min(width, height)) / 24.0), 1e-4)
        let gateRadiusPx = edge.map { UnexposedEdge.gateRadiusMM(fNumber: $0.fNumber) * pxPerMM } ?? -1
        let gateCornerPx = edge != nil
            ? min(UnexposedEdge.gateCornerRadiusMM * pxPerMM,
                  Float(options.frameShortEdgePixels(width: width, height: height)) / 2.0)
            : 0
        let aperture = edge.map {
            (left: Float($0.margins.left), top: Float($0.margins.top),
             right: Float(width - $0.margins.right), bottom: Float(height - $0.margins.bottom))
        }
        var out = [Float](repeating: 1, count: count * 4)
        for i in 0..<count {
            var gatePass: Float = 1
            if let aperture, gateRadiusPx >= 0 {
                let x = Float(i % width) + 0.5
                let y = Float(i / width) + 0.5
                let dist = UnexposedEdge.gateDistance(x: x, y: y, aperture: aperture, corner: gateCornerPx)
                gatePass = UnexposedEdge.gateTransmission(beyondMM: dist / pxPerMM, fNumber: edge?.fNumber)
            }
            let r0 = scene[i * 4]
            let g0 = scene[i * 4 + 1]
            let b0 = scene[i * 4 + 2]
            let s = SIMD3<Float>(
                (r0.isFinite ? r0 : 0) * expGain * wb.r * gatePass,
                (g0.isFinite ? g0 : 0) * expGain * wb.g * gatePass,
                (b0.isFinite ? b0 : 0) * expGain * wb.b * gatePass
            )
            var p3 = ColorScience.linearRec2020ToDisplayP3(s)
            if !gradeNeutral {
                p3 = grade.apply(p3, in: options.gradeSpace)
            }
            if encode {
                p3 = SIMD3<Float>(
                    ColorScience.linearToSrgb(ColorScience.displayShoulder(max(p3.x, 0), knee: shoulderKnee)),
                    ColorScience.linearToSrgb(ColorScience.displayShoulder(max(p3.y, 0), knee: shoulderKnee)),
                    ColorScience.linearToSrgb(ColorScience.displayShoulder(max(p3.z, 0), knee: shoulderKnee))
                )
            }
            out[i * 4] = p3.x
            out[i * 4 + 1] = p3.y
            out[i * 4 + 2] = p3.z
            out[i * 4 + 3] = 1
        }
        guard shouldContinue() else {
            throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
        }
        out.withUnsafeBufferPointer { deliver($0, 0..<height, encode) }
    }

    private func withOptionalCString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        if let string {
            return string.withCString(body)
        }
        return body(nil)
    }

    private static func lastError(fallback: String) -> String {
        if let cstr = ff_last_error_message() {
            let msg = String(cString: cstr)
            if !msg.isEmpty { return msg }
        }
        return fallback
    }

    /// Dense 64-bit FNV-1a content hash (~4096 samples across rows, columns, and corners) so
    /// `StillSession` caches developed frames across print/grade tweaks while immediately
    /// invalidating on any new image, crop, local edit, or video frame (W12).
    private static func contentHash(_ rgba: [Float], width: Int, height: Int, tag: UInt64 = 0) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        func mix(_ v: UInt64) {
            h ^= v
            h &*= 1099511628211
        }
        mix(tag)
        mix(UInt64(bitPattern: Int64(width)))
        mix(UInt64(bitPattern: Int64(height)))
        let total = width * height * 4
        if total > 0 {
            let samples = min(total, 4096)
            let step = max(1, total / samples)
            var idx = 0
            while idx < total {
                mix(UInt64(rgba[idx].bitPattern))
                idx += step
            }
            // Also sample corners and center pixel explicitly.
            let corners = [
                0,
                max(0, (width - 1) * 4),
                max(0, ((height - 1) * width) * 4),
                max(0, total - 4),
                max(0, ((height / 2) * width + (width / 2)) * 4),
            ]
            for base in corners where base + 2 < total {
                mix(UInt64(rgba[base].bitPattern))
                mix(UInt64(rgba[base + 1].bitPattern))
                mix(UInt64(rgba[base + 2].bitPattern))
            }
        }
        return h == 0 ? 1 : h
    }

    // MARK: - Resource Discovery (zero hardcoded absolute paths)

    private static func candidateSearchRoots() -> [URL] {
        var roots: [URL] = []
        if let r = Bundle.main.resourceURL { roots.append(r) }
        if let r = Bundle(for: SlangMetalDeveloper.self).resourceURL { roots.append(r) }
        if let r = Bundle(for: HostEngine.self).resourceURL { roots.append(r) }

        // Walk up from the loaded image (dylib or test binary) to support SwiftPM and bundled apps.
        var info = Dl_info()
        if dladdr(unsafeBitCast(SlangMetalDeveloper.self, to: UnsafeRawPointer.self), &info) != 0,
           let fname = info.dli_fname {
            var dir = URL(fileURLWithPath: String(cString: fname)).deletingLastPathComponent()
            for _ in 0..<8 {
                roots.append(dir)
                roots.append(dir.appendingPathComponent("Resources", isDirectory: true))
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }

        // Also check current working directory and its ancestors.
        var cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for _ in 0..<5 {
            roots.append(cwd)
            let parent = cwd.deletingLastPathComponent()
            if parent.path == cwd.path { break }
            cwd = parent
        }
        return roots
    }

    static func locateShaderDirectory() -> String? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["FOTUFILM_SLANG_SHADERS"], !env.isEmpty {
            let probe = (env as NSString).appendingPathComponent("upstream_expose.metallib")
            return fm.fileExists(atPath: probe) ? env : nil
        }
        let relativeCandidates = [
            "slang/shaders/metal",
            "Resources/slang/shaders/metal",
            "film-engine/build/shaders/metal",
            "build/engine/Resources/slang/shaders/metal",
        ]
        for root in candidateSearchRoots() {
            for rel in relativeCandidates {
                let candidate = root.appendingPathComponent(rel, isDirectory: true)
                let probe = candidate.appendingPathComponent("upstream_expose.metallib").path
                if fm.fileExists(atPath: probe) {
                    return candidate.path
                }
            }
        }
        return nil
    }

    static func locatePackPath() -> String? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["FOTUFILM_SLANG_PACK"], !env.isEmpty {
            return fm.fileExists(atPath: env) ? env : nil
        }
        let relativeCandidates = [
            "slang/full_catalog.ffpack",
            "Resources/slang/full_catalog.ffpack",
            "film-engine/build/assets/full_catalog.ffpack",
            "build/engine/Resources/slang/full_catalog.ffpack",
        ]
        for root in candidateSearchRoots() {
            for rel in relativeCandidates {
                let candidate = root.appendingPathComponent(rel).path
                if fm.fileExists(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    static func locateReflectancePriorPath() -> String? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["FOTUFILM_RESOURCES"], !env.isEmpty {
            let candidate = (env as NSString).appendingPathComponent("rec2020-reflectance-prior.coeff")
            if fm.fileExists(atPath: candidate) { return candidate }
        }
        let relativeCandidates = [
            "rec2020-reflectance-prior.coeff",
            "Resources/rec2020-reflectance-prior.coeff",
            "Sources/FotufilmCore/Resources/rec2020-reflectance-prior.coeff",
        ]
        for root in candidateSearchRoots() {
            for rel in relativeCandidates {
                let candidate = root.appendingPathComponent(rel).path
                if fm.fileExists(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }
}
#endif
