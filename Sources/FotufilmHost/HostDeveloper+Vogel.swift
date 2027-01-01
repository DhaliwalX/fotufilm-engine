#if FOTUFILM_VOGEL_ENABLED
import Foundation
import CFilmEngineVogel
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// Vogel GPU developer backed by `FilmCAPI`: on Metal on Apple platforms, on Vulkan everywhere else.
///
/// Honors a strict no-fallback contract: whenever the Vogel engine is selected, initialization
/// errors, unsupported pipeline modes, missing film/print profiles, or GPU failures throw an
/// explicit `HostEngine.Failure` instead of silently falling back to Halide or CPU.
final class VogelDeveloper: HostDeveloper {
    #if canImport(Metal)
    static let gpuAPI = "Metal"
    private static let gpuBackend = FF_GPU_METAL
    private static let shaderFolder = "metal"
    private static let shaderExtension = "metallib"
    #else
    static let gpuAPI = "Vulkan"
    private static let gpuBackend = FF_GPU_VULKAN
    private static let shaderFolder = "spirv"
    private static let shaderExtension = "spv"
    #endif

    var kind: String { "vogel-\(Self.gpuAPI.lowercased())" }
    var name: String { "Vogel/\(Self.gpuAPI)" }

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

    // Reusable output GPU surfaces + host readback buffers sized to the most recent frame.
    private var outputSurface: ff_surface_t?
    private var outputWidth = 0
    private var outputHeight = 0
    private var outputBuffer: [Float] = []

    private var outputSurface8: ff_surface_t?
    private var outputWidth8 = 0
    private var outputHeight8 = 0
    private var outputFormat8 = FF_FMT_RGBA8_UNORM
    private var outputBuffer8: [UInt8] = []

    /// The scene a movie's frame is read into, and how many have been.
    private var movieScene: ff_surface_t?
    private var movieSize = (width: 0, height: 0)
    private var movieFrames: UInt64 = 0
    /// The light a playing film delivers past display white, before its tone.
    private var movieLight: ff_surface_t?
    private var movieLightSize = (width: 0, height: 0)
    /// The last table a movie's light was shown through.
    private var movieTable: (key: String, table: [Float])?

    // Reusable scan input scratch buffer + cached bare-light invalid pixel mask & solved negative balance.
    private var scanScratchBuffer: [Float] = []

    struct VogelPrintToneTelemetry {
        let shiftEV: Float
        let shadowSlope: Float
        let keyStops: Float
        let p01Stops: Float
        let p995Stops: Float
    }
    private var lastScanPrintTone: VogelPrintToneTelemetry?

    var latestScanPrintTone: VogelPrintToneTelemetry? {
        lock.lock()
        defer { lock.unlock() }
        return lastScanPrintTone
    }
    private struct ScanInvalidMaskKey: Equatable {
        let contentHash: UInt64
        let width: Int
        let height: Int
        let flare0: UInt32, flare1: UInt32, flare2: UInt32
        let max0: UInt32, max1: UInt32, max2: UInt32
    }
    private var scanInvalidMaskKey: ScanInvalidMaskKey?
    private var scanInvalidMask: [Bool]?

    /// Level-1 cache key for Vogel's colour balance solution (independent of `densityWindow`, so
    /// dragging Dmin/Dmax/Gamma/Curves never re-runs grid unmixing or crossover solving).
    private struct NegSolutionCacheKey: Equatable {
        let stockID: String
        let stockCurvesHash: UInt64
        let respHash: UInt64
        let weightsHash: UInt64
        let ownGreyHash: UInt64
        let gridHash: UInt64
        let separation: UInt32
        let scale: UInt32
        let balanceStrength: UInt32
        let manualSlopeX: UInt32, manualSlopeY: UInt32
        let hasNeutral: Bool
        let neutral: (UInt32, UInt32, UInt32)
        let hasShadow: Bool
        let shadow: (UInt32, UInt32, UInt32)
        let hasRollSlopes: Bool
        let rollSlopes: (UInt32, UInt32)
        let isRollMode: Bool
        let isPickedNeutral: Bool
        let isBalanceEnabled: Bool
        let gains: (UInt32, UInt32, UInt32)
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.stockID == rhs.stockID
                && lhs.stockCurvesHash == rhs.stockCurvesHash
                && lhs.respHash == rhs.respHash
                && lhs.weightsHash == rhs.weightsHash
                && lhs.ownGreyHash == rhs.ownGreyHash
                && lhs.gridHash == rhs.gridHash
                && lhs.separation == rhs.separation
                && lhs.scale == rhs.scale
                && lhs.balanceStrength == rhs.balanceStrength
                && lhs.manualSlopeX == rhs.manualSlopeX
                && lhs.manualSlopeY == rhs.manualSlopeY
                && lhs.hasNeutral == rhs.hasNeutral
                && lhs.neutral == rhs.neutral
                && lhs.hasShadow == rhs.hasShadow
                && lhs.shadow == rhs.shadow
                && lhs.hasRollSlopes == rhs.hasRollSlopes
                && lhs.rollSlopes == rhs.rollSlopes
                && lhs.isRollMode == rhs.isRollMode
                && lhs.isPickedNeutral == rhs.isPickedNeutral
                && lhs.isBalanceEnabled == rhs.isBalanceEnabled
                && lhs.gains == rhs.gains
        }
    }

    /// Level-2 cache key for the tabulated 3×65 balance LUT (includes `densityWindow` & curves).
    private struct NegBalanceCacheKey: Equatable {
        let solutionKey: NegSolutionCacheKey
        let useAutoDensityWindow: Bool
        let hasDensityWindow: Bool
        let dMin: UInt32, dMax: UInt32, dGamma: UInt32
        let curvesHash: UInt64
    }
    private var negSolutionCacheKey: NegSolutionCacheKey?
    private var negSolutionCacheValue: VogelNegativeSolution?
    private var negBalanceCacheKey: NegBalanceCacheKey?
    private var negBalanceCacheSolution: VogelNegativeSolution?
    private var negBalanceCacheTable: [Float] = []

    struct UnmixGridKey: Hashable {
        let stockID: String
        let respHash: UInt64
        let gridHash: UInt64
    }
    private var unmixGridCache: [UnmixGridKey: [SIMD3<Float>]] = [:]

    // StreamSession prepared configuration cache.
    private var streamPreparedWidth = 0
    private var streamPreparedHeight = 0
    private var streamPreparedKey = ""

    // Reverse lookup from `FilmStock.name` -> preset stock ID in `full_catalog.ffpack`.
    private var nameToStockID: [String: String] = [:]
    /// Films the open pack was found to hold. It resolves a film whole to answer, which is too long
    /// for every frame of a movie.
    private var packedStocks: Set<String> = []

    deinit {
        if let surf = inputSurface, let ctx {
            ff_surface_destroy(ctx, surf)
        }
        if let surf = outputSurface, let ctx {
            ff_surface_destroy(ctx, surf)
        }
        if let surf = outputSurface8, let ctx {
            ff_surface_destroy(ctx, surf)
        }
        if let surf = movieScene, let ctx {
            ff_surface_destroy(ctx, surf)
        }
        if let surf = movieLight, let ctx {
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

    /// Initializes the Vogel context, mounts `full_catalog.ffpack`, prewarms pipelines, and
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
        // Vogel textures support up to 16384 per dimension and single-surface host uploads up to 2 GB (W13).
        guard width > 0 && height > 0 && width <= 16384 && height <= 16384 else { return false }
        return Int64(width) * Int64(height) * 16 <= Int64(2) * 1024 * 1024 * 1024
    }

    /// What a develop reads: light, or a movie's frame as its decoder left it.
    private enum Input {
        case scene([Float])
        case movie(HostMovieFrame)
    }

    func develop(_ scene: [Float], width: Int, height: Int, stock: FilmStock, noFilm: Bool,
                 options: FotufilmEngine.Options, pace: HostDevelopPace, encode: Bool, knee: Float?,
                 shouldContinue: @escaping () -> Bool,
                 deliver: (UnsafeBufferPointer<Float>, Range<Int>, Bool) -> Void) throws {
        guard width > 0 && height > 0, scene.count >= width * height * 4 else {
            throw HostEngine.Failure(description: "Vogel received an invalid \(width)x\(height) scene buffer.")
        }
        // Handle no-film ("Normal") directly without touching Halide.
        if noFilm {
            guard shouldContinue() else {
                throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
            }
            try developNoFilm(scene, width: width, height: height, options: options,
                              encode: encode, knee: knee, shouldContinue: shouldContinue,
                              deliver: deliver)
            return
        }
        try develop(.scene(scene), width: width, height: height, stock: stock, options: options,
                    pace: pace, encode: encode, shouldContinue: shouldContinue, codes: nil,
                    deliver: deliver)
    }

    func developMovie(_ frame: HostMovieFrame, width: Int, height: Int, stock: FilmStock, noFilm: Bool,
                      options: FotufilmEngine.Options, frameIndex: UInt64, knee: Float?, tone: HostMovieTone?,
                      shouldContinue: @escaping () -> Bool,
                      into pixels: UnsafeMutableRawPointer) throws -> Bool {
        guard width > 0, height > 0, options.unexposedEdge == nil else { return false }
        if noFilm {
            try developMovieNoFilm(frame, width: width, height: height, options: options, knee: knee,
                                   tone: tone, into: pixels)
            return true
        }
        try develop(.movie(frame), width: width, height: height, stock: stock, options: options,
                    pace: HostDevelopPace(frameIndex: frameIndex, realtime: true),
                    encode: tone == nil && !options.paper(for: stock).deliversCodeValues,
                    shouldContinue: shouldContinue, codes: pixels, tone: tone, deliver: { _, _, _ in })
        return true
    }

    func developDisplay8(_ codes: HostVideoCodes, width: Int, height: Int, stock: FilmStock,
                         options: FotufilmEngine.Options, frameIndex: UInt64,
                         keepsCodes: Bool) -> (developed: [UInt8], original: [UInt8]?)? {
        guard codes.count == width * height * 4 else { return nil }
        let frame = HostMovieFrame(HostVideoPlanes(codes: codes, width: width, height: height))
        var pixels = [UInt8](repeating: 0, count: codes.count)
        let developed = pixels.withUnsafeMutableBytes {
            (try? developMovie(frame, width: width, height: height, stock: stock, noFilm: false,
                               options: options, frameIndex: frameIndex, knee: nil, tone: nil,
                               shouldContinue: { true }, into: $0.baseAddress!)) ?? false
        }
        return developed ? (pixels, keepsCodes ? codes.bytes : nil) : nil
    }

    private func develop(_ input: Input, width: Int, height: Int, stock: FilmStock,
                         options: FotufilmEngine.Options, pace: HostDevelopPace, encode: Bool,
                         shouldContinue: @escaping () -> Bool, codes: UnsafeMutableRawPointer?,
                         tone: HostMovieTone? = nil,
                         deliver: (UnsafeBufferPointer<Float>, Range<Int>, Bool) -> Void) throws {
        guard shouldContinue() else {
            throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
        }

        if options.stage != .full {
            throw HostEngine.Failure(
                description: "Vogel engine only supports full-pipeline rendering; switch to Halide in Settings for Pipeline Walk inspection."
            )
        }

        let paper = options.paper(for: stock)
        let isCineonLog = (paper == .cineonLog)

        lock.lock()
        defer { lock.unlock() }
        try ensureReadyLocked()
        guard let ctx, let stillSession else {
            throw HostEngine.Failure(description: "Vogel context is unavailable.")
        }
        defer { releaseOversizedBuffersLocked(pixelCount: width * height) }

        let stockID = try resolveStockIDLocked(for: stock, ctx: ctx)
        let (medium, printOrPaperID) = try resolveMediumLocked(paper: paper, stock: stock, ctx: ctx)
        let contentHash: UInt64
        let inSurf: ff_surface_t
        switch input {
        case .scene(let scene):
            // Reuse GPU input surface when pixels haven't changed so StillSession developed cache hits (W12).
            contentHash = Self.contentHash(scene, width: width, height: height, tag: 0x5CE0E001)
            inSurf = try ensureInputSurfaceLocked(ctx: ctx, rgba: scene, width: width, height: height,
                                                  contentHash: contentHash)
        case .movie(let frame):
            // Every frame is a new picture, so none is looked for in the still session's caches.
            movieFrames &+= 1
            contentHash = 0x5CE0E002 ^ (movieFrames &* 0x9E3779B97F4A7C15)
            inSurf = try writeMovieFrameLocked(ctx: ctx, frame, width: width, height: height)
        }

        guard shouldContinue() else {
            throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
        }

        // A taking lens is laid in front of the film by the still path's lens stage.
        let hasLensPass = VogelFilm.hasLens(options)
        // W10: Use StreamSession strictly for realtime playback so non-realtime video exports
        // use the identical StillSession path across frame 0 and frames 1..N.
        let useStream = pace.realtime
            && medium != FF_MEDIUM_REFLECTION_PAPER_VC
            && !hasLensPass
        // A playing movie is drawn linear and encoded by its target, which leaves the film's tables to the
        // stream: they hold linear light only.
        let targetEncodes = useStream && codes != nil && encode && !isCineonLog
        let targetFormat = codes == nil ? FF_FMT_RGBA32_FLOAT : tone != nil ? FF_FMT_RGBA16_FLOAT : targetEncodes ? FF_FMT_RGBA8_SRGB : FF_FMT_RGBA8_UNORM
        let outSurf = codes == nil
            ? try ensureOutputSurfaceLocked(ctx: ctx, width: width, height: height)
            : tone != nil ? try ensureMovieLightLocked(ctx: ctx, width: width, height: height)
            : try ensureOutputSurface8Locked(ctx: ctx, width: width, height: height, format: targetFormat)

        let frameSeed = UInt32(truncatingIfNeeded: options.seed &+ pace.frameIndex &* 0x9E3779B97F4A7C15)
        // The frame as the engine takes it, whichever session draws it.
        let film = try VogelFilm.describe(stock: stock, paper: paper, options: options,
                                          width: width, height: height, seed: frameSeed, encode: encode) {
            switch input {
            case .scene(let light): return (light, width, height)
            case .movie: return (try readMovieSceneLocked(ctx: ctx, width: width, height: height), width, height)
            }
        }

        // Tier 1B camera-native Bayesian spectral upsampling: when the frame carries a measured
        // CameraSensorObservation (and FOTUFILM_PROFILE_OFF is not set), pass its 3x81 camera SSFs,
        // capture CCT, domain flag, and camera->Rec.2020 matrix so Vogel builds and caches the GPU
        // Bayesian exposure LUT conditioned on the camera's measured spectral sensitivities.
        var cameraSsfFlat: [Float]? = nil
        var cameraMatrixFlat: [Float]? = nil
        var captureKelvin: Float = 0.0
        var inputIsCameraLinear: Int32 = 0
        var sensorKey = ""
        if !CameraProfileCorrection.isDisabled,
           let obs = options.cameraSensor,
           let profile = CameraSpectralProfileStore.profile(id: obs.profileID),
           profile.sensitivity.count == 3,
           profile.sensitivity[0].count == 81,
           profile.sensitivity[1].count == 81,
           profile.sensitivity[2].count == 81 {
            var flat = [Float](repeating: 0, count: 243)
            for ch in 0..<3 {
                for i in 0..<81 {
                    flat[ch * 81 + i] = max(Self.finite(profile.sensitivity[ch][i], fallback: 0), 0)
                }
            }
            cameraSsfFlat = flat
            let safeKelvin = Self.finite(obs.captureKelvin, fallback: DualIlluminantMatrices.daylightKelvin)
            captureKelvin = (safeKelvin >= 1000 && safeKelvin <= 25000)
                ? safeKelvin
                : DualIlluminantMatrices.daylightKelvin
            inputIsCameraLinear = obs.inputIsCameraLinear ? 1 : 0
            if !obs.inputIsCameraLinear {
                if let m = obs.cameraToRec2020, m.count == 9, m.allSatisfy(\.isFinite) {
                    cameraMatrixFlat = m
                } else if let m = CameraProfileCorrection.cameraToRec2020Matrix(
                    profileID: obs.profileID, cct: captureKelvin) {
                    cameraMatrixFlat = m
                }
            }
            let mKey = cameraMatrixFlat?.map { String(format: "%.5f", $0) }.joined(separator: ",") ?? ""
            sensorKey = "\(obs.profileID)|\(Int(captureKelvin.rounded()))|\(inputIsCameraLinear)|\(mKey)"
        }

        if useStream {
            var sdesc = film
            sdesc.realtime = 1
            if targetEncodes { sdesc.display_transfer = FF_TRANSFER_LINEAR }

            let streamSession = try ensureStreamSessionLocked(ctx: ctx)
            let prepKey = "\(targetFormat.rawValue)|\(VogelFilm.prepareKey(sdesc, stockID: stockID, printID: printOrPaperID))|\(sensorKey)"
            var streamRes = ff_stream_frame_result_t()
            let renderStatus: ff_status_t = stockID.withCString { stockCStr in
                withOptionalCString(printOrPaperID) { printCStr in
                    withOptionalFloatBuffer(cameraSsfFlat) { ssfPtr in
                        withOptionalFloatBuffer(cameraMatrixFlat) { camMatPtr in
                            sdesc.stock_id = stockCStr
                            sdesc.print_id = printCStr
                            sdesc.camera_ssf_3x81 = ssfPtr
                            sdesc.capture_illuminant_kelvin = captureKelvin
                            sdesc.input_is_camera_linear = inputIsCameraLinear
                            sdesc.camera_to_rec2020_3x3 = camMatPtr
                            if streamPreparedWidth != width || streamPreparedHeight != height || streamPreparedKey != prepKey {
                                // Clear cached key BEFORE prepare so a failed prepare never leaves a stale preparedKey.
                                streamPreparedWidth = 0
                                streamPreparedHeight = 0
                                streamPreparedKey = ""
                                let prepStatus = ff_stream_prepare(streamSession, UInt32(width), UInt32(height),
                                                                   targetFormat, &sdesc)
                                if prepStatus != FF_OK { return prepStatus }
                                streamPreparedWidth = width
                                streamPreparedHeight = height
                                streamPreparedKey = prepKey
                            }
                            return ff_stream_render(streamSession, inSurf, &sdesc, outSurf, &streamRes)
                        }
                    }
                }
            }
            guard renderStatus == FF_OK else {
                throw HostEngine.Failure(
                    description: "Vogel stream render failed: \(Self.lastError(fallback: "status \(renderStatus.rawValue)"))"
                )
            }
        } else {
            var gdesc = ff_graph_desc_t()
            ff_graph_desc_init_default(&gdesc)
            gdesc.producer = FF_PRODUCER_SIMULATE
            gdesc.exposure_ev = film.exposure_ev
            gdesc.push_pull_stops = film.push_pull_stops
            gdesc.enable_mtf = film.enable_mtf
            gdesc.emulsion_glow_scale = film.emulsion_glow_scale
            gdesc.output_softness_scale = film.output_softness_scale
            gdesc.lens_optics_preset = film.lens_optics_preset
            gdesc.enable_halation = film.enable_halation
            gdesc.enable_dir = film.enable_dir
            gdesc.enable_grain = film.enable_grain
            gdesc.bleach_bypass = film.bleach_bypass
            gdesc.frame_seed = film.base_frame_seed
            gdesc.medium = film.medium
            gdesc.print_exposure_ev = film.print_exposure_ev
            gdesc.printer_lights_rgb = film.printer_lights_rgb
            gdesc.dichroic_cmy = film.dichroic_cmy
            gdesc.digital_paper_grade = film.digital_paper_grade
            gdesc.digital_reference_style = film.digital_reference_style
            gdesc.auto_expose = film.enable_temporal_stats
            gdesc.enable_output_grade = film.enable_output_grade
            gdesc.grade_exposure_ev = film.grade_exposure_ev
            gdesc.grade_contrast = film.grade_contrast
            gdesc.grade_highlights = film.grade_highlights
            gdesc.grade_shadows = film.grade_shadows
            gdesc.grade_saturation = film.grade_saturation
            gdesc.grade_vibrance = film.grade_vibrance
            gdesc.grade_mode = film.grade_mode
            gdesc.grade_lift_rgb = film.grade_lift_rgb
            gdesc.grade_gamma_rgb = film.grade_gamma_rgb
            gdesc.grade_gain_rgb = film.grade_gain_rgb
            gdesc.scene_highlights = film.scene_highlights
            gdesc.scene_shadows = film.scene_shadows
            gdesc.scene_saturation_offset = film.scene_saturation_offset
            gdesc.scene_vibrance = film.scene_vibrance
            gdesc.display_gamut = film.display_gamut
            gdesc.display_transfer = film.display_transfer
            gdesc.gate_width_mm = film.gate_width_mm
            gdesc.gate_height_mm = film.gate_height_mm
            gdesc.wb_gains = film.wb_gains
            gdesc.grain_scale = film.grain_scale
            gdesc.halation_scale = film.halation_scale
            gdesc.dir_scale = film.dir_scale
            gdesc.camera_preflash = film.camera_preflash
            gdesc.hdr_headroom = film.hdr_headroom
            gdesc.hdr_range = film.hdr_range
            gdesc.hdr_rolloff = film.hdr_rolloff
            gdesc.grain_mottle_share_override = film.grain_mottle_share_override
            gdesc.grain_mottle_ratio_override = film.grain_mottle_ratio_override
            gdesc.grain_size_scale = film.grain_size_scale
            gdesc.grain_luma_corr_override = film.grain_luma_corr_override
            gdesc.grain_layer_weights_scale = film.grain_layer_weights_scale
            gdesc.grain_softness = film.grain_softness
            gdesc.grain_colour_scale = film.grain_colour_scale
            gdesc.halation_return_ratio = film.halation_return_ratio
            gdesc.halation_source_colour = film.halation_source_colour
            gdesc.halation_haze_mm = film.halation_haze_mm
            gdesc.halation_rgb_gain = film.halation_rgb_gain
            gdesc.anti_halation_scale = film.anti_halation_scale
            gdesc.base_thickness_scale = film.base_thickness_scale
            gdesc.pressure_plate_reflectance = film.pressure_plate_reflectance
            gdesc.coupler_self_scale = film.coupler_self_scale
            gdesc.coupler_reach_scale = film.coupler_reach_scale
            gdesc.coupler_rg_scale = film.coupler_rg_scale
            gdesc.coupler_gb_scale = film.coupler_gb_scale
            gdesc.chromatic_fringe_amount = film.chromatic_fringe_amount
            gdesc.chromatic_fringe_radius_mm = film.chromatic_fringe_radius_mm
            gdesc.curve_logh_shift = film.curve_logh_shift
            gdesc.curve_fog_d = film.curve_fog_d
            gdesc.print_correction = film.print_correction
            gdesc.callier_blend = film.callier_blend
            gdesc.enlarger_kelvin = film.enlarger_kelvin
            gdesc.print_viewing_kelvin = film.print_viewing_kelvin
            gdesc.print_preflash = film.print_preflash
            gdesc.viewing_flare = film.viewing_flare
            gdesc.printer_profile_enabled = film.printer_profile_enabled
            gdesc.printer_magenta = film.printer_magenta
            gdesc.printer_yellow = film.printer_yellow
            gdesc.paper_use_substrate = film.paper_use_substrate
            gdesc.lab_scan_look = film.lab_scan_look
            gdesc.lab_scan_scale = film.lab_scan_scale
            gdesc.lab_scan_shift = film.lab_scan_shift
            gdesc.scene_tone_key = film.scene_tone_key
            gdesc.digital_base_read = film.digital_base_read
            gdesc.digital_auto_shift = film.digital_auto_shift
            gdesc.digital_has_external_auto = film.digital_has_external_auto
            gdesc.receiver_bands_nm = film.receiver_bands_nm
            gdesc.display_shoulder_knee = film.display_shoulder_knee
            gdesc.shadow_detail = film.shadow_detail
            gdesc.highlight_detail = film.highlight_detail
            gdesc.negative_viewing_mode = film.negative_viewing_mode
            gdesc.vc_magenta = film.vc_magenta
            gdesc.vc_yellow = film.vc_yellow
            gdesc.gate_rect_px = film.gate_rect_px
            gdesc.gate_radius_px = film.gate_radius_px
            gdesc.gate_corner_px = film.gate_corner_px
            gdesc.carrier_rect_px = film.carrier_rect_px
            gdesc.carrier_corner_px = film.carrier_corner_px
            gdesc.carrier_shadow_radius_px = film.carrier_shadow_radius_px
            gdesc.carrier_filing_depth_px = film.carrier_filing_depth_px
            gdesc.carrier_filing_cell_px = film.carrier_filing_cell_px
            gdesc.print_tone_mode = film.print_tone_mode
            gdesc.print_tone_midtone_bias_ev = film.print_tone_midtone_bias_ev
            gdesc.print_tone_shoulder_protect = film.print_tone_shoulder_protect
            gdesc.print_tone_shadow_open = film.print_tone_shadow_open
            gdesc.print_tone_bpc_mode = film.print_tone_bpc_mode
            gdesc.print_user_trim_ev = film.print_user_trim_ev
            gdesc.meter_rect_px = film.meter_rect_px
            gdesc.meter_rect_explicit = film.meter_rect_explicit
            gdesc.delivery_intent = film.delivery_intent
            gdesc.delivery_limit_gamut = film.delivery_limit_gamut
            gdesc.print_hdr_headroom_stops = film.print_hdr_headroom_stops
            gdesc.print_hdr_shoulder = film.print_hdr_shoulder
            gdesc.print_hdr_specular_expand = film.print_hdr_specular_expand
            gdesc.print_hdr_highlight_chroma = film.print_hdr_highlight_chroma
            gdesc.lens_veiling_glare = film.lens_veiling_glare
            gdesc.lens_bloom_strength = film.lens_bloom_strength
            gdesc.lens_bloom_sigma_px = film.lens_bloom_sigma_px
            gdesc.lens_use_custom_filter = film.lens_use_custom_filter
            gdesc.lens_custom_filter_trans = film.lens_custom_filter_trans
            gdesc.lens_filter_metering = film.lens_filter_metering
            switch options.printSurface.resolved(for: stock, paper: paper) {
            case .clean, .glossy: gdesc.finishing_surface = FF_FINISH_GLOSSY
            case .lustre:         gdesc.finishing_surface = FF_FINISH_LUSTRE
            case .matte:          gdesc.finishing_surface = FF_FINISH_MATTE_RAG
            }

            var stillRes = ff_still_render_result_t()
            let renderStatus: ff_status_t = stockID.withCString { stockCStr in
                withOptionalCString(printOrPaperID) { printCStr in
                    withOptionalFloatBuffer(cameraSsfFlat) { ssfPtr in
                        withOptionalFloatBuffer(cameraMatrixFlat) { camMatPtr in
                            gdesc.stock_id = stockCStr
                            gdesc.print_or_paper_id = printCStr
                            gdesc.camera_ssf_3x81 = ssfPtr
                            gdesc.capture_illuminant_kelvin = captureKelvin
                            gdesc.input_is_camera_linear = inputIsCameraLinear
                            gdesc.camera_to_rec2020_3x3 = camMatPtr
                            return ff_still_render(stillSession, inSurf, contentHash, &gdesc, nil, outSurf, &stillRes)
                        }
                    }
                }
            }
            guard renderStatus == FF_OK else {
                throw HostEngine.Failure(
                    description: "Vogel still render failed: \(Self.lastError(fallback: "status \(renderStatus.rawValue)"))"
                )
            }
        }

        guard shouldContinue() else {
            throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
        }

        if let codes, let tone {
            try showMovieLocked(ctx: ctx, outSurf, width: width, height: height, matrix: HostVideoReading.identity,
                                key: tone.key, extended: tone.extended, into: codes, tone: tone.display)
            return
        }
        if let codes {
            try readCodesLocked(ctx: ctx, outSurf, width: width, height: height, into: codes)
            return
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
                description: "Vogel readback failed: \(Self.lastError(fallback: "status \(readStatus.rawValue)"))"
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
        try printScanCore(
            width: width, height: height, stock: stock, options: options,
            calibration: calibration, shouldContinue: shouldContinue,
            readScan: readScan, encode8: false,
            deliverFloat: writeRows, deliverEncoded8: nil
        )
    }

    func printScanEncoded8(width: Int, height: Int, stock: FilmStock, options: FotufilmEngine.Options,
                           calibration: ApproximateNegativeScan, shouldContinue: @escaping () -> Bool,
                           readScan: (Range<Int>, UnsafeMutableBufferPointer<Float>) -> Void,
                           targetPixels: UnsafeMutableRawPointer, targetRowBytes: Int) throws -> Bool {
        let paper = options.paper(for: stock)
        if paper == .cineonLog { return false }
        try printScanCore(
            width: width, height: height, stock: stock, options: options,
            calibration: calibration, shouldContinue: shouldContinue,
            readScan: readScan, encode8: true,
            deliverFloat: { _, _ in },
            deliverEncoded8: (targetPixels, targetRowBytes)
        )
        return true
    }

    private func printScanCore(width: Int, height: Int, stock: FilmStock, options: FotufilmEngine.Options,
                               calibration: ApproximateNegativeScan, shouldContinue: @escaping () -> Bool,
                               readScan: (Range<Int>, UnsafeMutableBufferPointer<Float>) -> Void,
                               encode8: Bool,
                               deliverFloat: (Range<Int>, UnsafeBufferPointer<Float>) -> Void,
                               deliverEncoded8: (pixels: UnsafeMutableRawPointer, rowBytes: Int)?) throws {
        guard shouldContinue() else {
            throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
        }
        let paper = options.paper(for: stock)
        let isCineonLog = (paper == .cineonLog)

        let count = width * height
        let needed = count * 4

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

        // Convert Halide record density scale into Vogel unit-peak analytical dye density scale.
        // For color negatives: unit_dyes[c] = raw_dyes[c] / peak[c], so d_vogel[c] = d_halide[c] * peak[c].
        // For monochrome negatives: unit_dyes[0] = [1.0]*81, so peak = 1.0.
        let dyePeaks: (Float, Float, Float) = {
            if stock.isMonochrome { return (1.0, 1.0, 1.0) }
            let dyes = stock.spectralProfile.imageDyeDensity
            func peak(_ ch: Int) -> Float {
                guard ch < dyes.count, let m = dyes[ch].max(), m.isFinite, m > 1e-6 else { return 1.0 }
                return m
            }
            return (peak(0), peak(1), peak(2))
        }()

        lock.lock()
        defer { lock.unlock() }
        try ensureReadyLocked()
        guard let ctx, let stillSession else {
            throw HostEngine.Failure(description: "Vogel context is unavailable.")
        }
        defer { releaseOversizedBuffersLocked(pixelCount: count) }

        // Reuse scan staging buffer across Print slider drags instead of re-allocating 16-32 MB per tick.
        if scanScratchBuffer.count < needed {
            scanScratchBuffer = [Float](repeating: 0, count: needed)
        }
        scanScratchBuffer.withUnsafeMutableBufferPointer { buf in
            readScan(0..<height, UnsafeMutableBufferPointer(start: buf.baseAddress, count: needed))
        }

        // Upload raw linear Rec.2020 scan directly to GPU (zero CPU pixel unmix loop; cached by contentHash!).
        let contentHash = Self.contentHash(scanScratchBuffer, width: width, height: height, tag: 0x5CA00003)

        // Cache bare-light / non-finite pixel mask across Print slider drags so we skip scanning 2M-6M pixels on CPU.
        let maskKey = ScanInvalidMaskKey(
            contentHash: contentHash, width: width, height: height,
            flare0: flare.0.bitPattern, flare1: flare.1.bitPattern, flare2: flare.2.bitPattern,
            max0: maxSample.0.bitPattern, max1: maxSample.1.bitPattern, max2: maxSample.2.bitPattern
        )
        let invalidBlack: [Bool]?
        if scanInvalidMaskKey == maskKey {
            invalidBlack = scanInvalidMask
        } else {
            var computedMask: [Bool]? = nil
            scanScratchBuffer.withUnsafeBufferPointer { buf in
                for i in 0..<count {
                    let r = buf[i * 4 + 0] - flare.0
                    let g = buf[i * 4 + 1] - flare.1
                    let b = buf[i * 4 + 2] - flare.2
                    let bareOrInvalid = !(r < maxSample.0) || !(g < maxSample.1) || !(b < maxSample.2)
                        || !r.isFinite || !g.isFinite || !b.isFinite
                    if bareOrInvalid {
                        if computedMask == nil {
                            computedMask = [Bool](repeating: false, count: count)
                        }
                        computedMask![i] = true
                    }
                }
            }
            scanInvalidMaskKey = maskKey
            scanInvalidMask = computedMask
            invalidBlack = computedMask
        }

        let stockID = try resolveStockIDLocked(for: stock, ctx: ctx)
        let safeDevEV = Self.finite(options.developmentEV)
        let developedStock: FilmStock = (abs(safeDevEV) > 1e-4 ? (try? stock.pushed(stops: safeDevEV)) : nil) ?? stock
        let (medium, printOrPaperID) = try resolveMediumLocked(paper: paper, stock: developedStock, ctx: ctx)
        let outSurf: ff_surface_t = encode8
            ? try ensureOutputSurface8Locked(ctx: ctx, width: width, height: height)
            : try ensureOutputSurfaceLocked(ctx: ctx, width: width, height: height)
        let inSurf = try ensureInputSurfaceLocked(ctx: ctx, rgba: scanScratchBuffer, width: width, height: height,
                                                  contentHash: contentHash)

        let scanPrintToneEligible = !isCineonLog && (
            medium == FF_MEDIUM_TRANSMISSION_PRINT
            || medium == FF_MEDIUM_REFLECTION_PAPER_COLOR
            || (medium == FF_MEDIUM_DIGITAL_OUTPUT && !stock.isReversal && !stock.isReflectionPrint)
        )
        let scanPrintToneActive = scanPrintToneEligible && (options.printToneMode != .off)
        let scanAutoWindowEligible = !isCineonLog && options.printToneMode != .off
            && !options.meterRectExplicit
            && (scanPrintToneEligible || medium == FF_MEDIUM_REFLECTION_PAPER_VC)

        // Determine nonlinear 33^3 signed-lobe spectral unmix vs exact 3x3 linear GPU unmix.
        var customResp243: [Float]? = nil
        var customUnmix9: [Float]? = nil
        var balance3x65: [Float] = []
        var useNonlinearSpectral = false
        var separation: Float = 1.0
        var unmixDensityScale: Float = 1.0
        var appliedAutoWindow = false

        if !stock.isMonochrome, let su = calibration.spectralUnmix,
           su.response.count == 3, su.response.allSatisfy({ $0.count == 81 }) {
            var flat = [Float]()
            flat.reserveCapacity(243)
            for row in su.response { flat.append(contentsOf: row) }
            customResp243 = flat
            useNonlinearSpectral = true
            separation = min(max(Self.finite(su.separation, fallback: 1.0), 0.0), 1.0)
            unmixDensityScale = (su.scale.isFinite && su.scale > 0) ? su.scale : 1.0

            let ownW = su.ownWeights ?? calibration.weights
            if ownW.count == 3 {
                // Pass exact separation-0 own-diagonal weights in Vogel analytical density units so
                // GPU `dLin` matches CPU balance solving at every separation in [0, 1].
                let invScale = unmixDensityScale > 1e-6 ? (1.0 / unmixDensityScale) : 1.0
                customUnmix9 = [
                    ownW[0].x * dyePeaks.0 * invScale, ownW[0].y * dyePeaks.0 * invScale, ownW[0].z * dyePeaks.0 * invScale,
                    ownW[1].x * dyePeaks.1 * invScale, ownW[1].y * dyePeaks.1 * invScale, ownW[1].z * dyePeaks.1 * invScale,
                    ownW[2].x * dyePeaks.2 * invScale, ownW[2].y * dyePeaks.2 * invScale, ownW[2].z * dyePeaks.2 * invScale,
                ]
            }

            // Compute (and cache) density-space slope gains, decoupled exposure shift,
            // `(1 - separation) * ownGrey` linearization, and automatic/manual DensityWindow
            // on Vogel's exact unmixed space.
            if let cached = resolveNegativeBalanceLocked(
                ctx: ctx, stock: developedStock, stockID: stockID, calibration: calibration,
                su: su, flatResp: flat, separation: separation,
                unmixDensityScale: unmixDensityScale, dyePeaks: dyePeaks,
                baseGains: gains, useAutoDensityWindow: scanAutoWindowEligible) {
                gains = (cached.solution.gains.x, cached.solution.gains.y, cached.solution.gains.z)
                balance3x65 = cached.table
                if su.densityWindow == nil && scanAutoWindowEligible && cached.solution.autoWindow != nil {
                    appliedAutoWindow = true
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
            if calibration.densityWindow == nil && scanAutoWindowEligible,
               let autoWin = calibration.autoDensityWindow {
                let tbl = ApproximateNegativeScan.balanceTable(
                    stock: developedStock, gains: SIMD3(gains.0, gains.1, gains.2),
                    exposure: .zero, densityWindow: autoWin)
                if tbl.count == 3 && tbl.allSatisfy({ $0.count == 65 }) {
                    balance3x65.reserveCapacity(195)
                    for row in tbl { balance3x65.append(contentsOf: row) }
                    appliedAutoWindow = true
                }
            } else if calibration.balance.count == 3 && calibration.balance.allSatisfy({ $0.count == 65 }) {
                balance3x65.reserveCapacity(195)
                for row in calibration.balance { balance3x65.append(contentsOf: row) }
            }
        }
        let hasNonZeroBalance = balance3x65.count == 195 && balance3x65.contains { $0 != 0.0 }

        var gdesc = ff_graph_desc_t()
        ff_graph_desc_init_default(&gdesc)
        gdesc.producer = FF_PRODUCER_SCAN
        gdesc.scanner_tier = FilmStock.isGenericNegative(id: stockID) ? 3 : 2
        gdesc.scanner_backlight = 0
        gdesc.scanner_sensor = 0
        gdesc.scanner_anchor_mode = 0 // FilmBorderRebate (raw linear Rec.2020 scan on GPU!)
        gdesc.scanner_clear_base_rgb = border
        gdesc.scanner_stray_light_rgb = flare
        gdesc.scanner_color_separation = separation
        gdesc.scanner_force_linear = (!stock.isMonochrome && !useNonlinearSpectral) ? 1 : 0
        gdesc.scanner_uniform_separation = useNonlinearSpectral ? 1 : 0
        gdesc.scanner_unmix_density_scale = unmixDensityScale
        gdesc.scanner_record_gains = gains
        gdesc.scanner_dye_peaks = dyePeaks
        gdesc.scanner_balance_max_d = ApproximateNegativeScan.balanceRange.upperBound
        gdesc.scanner_use_sample_bounds = 1
        gdesc.scanner_min_sample_rgb = minSample
        gdesc.scanner_max_sample_rgb = maxSample
        gdesc.scanner_opaque_density = ApproximateNegativeScan.opaqueDensity
        gdesc.scanner_chroma_denoise = calibration.chromaDenoise
        gdesc.scanner_luma_denoise = calibration.lumaDenoise
        gdesc.scanner_denoise_detail = calibration.denoiseDetail
        gdesc.scanner_denoise_size = calibration.denoiseSize

        gdesc.medium = medium
        gdesc.output_softness_scale = min(max(Self.finite(options.outputSoftnessScale, fallback: 1.0), 0), 4)
        let safeScreenEV = Self.finite(options.screenExposureEV)
        let safeExposureEV = Self.finite(options.exposureEV)
        let safePrintCorrection = min(max(Self.finite(options.printCorrection), -1.0), 1.0)
        gdesc.print_correction = safePrintCorrection

        let scanEnlarged = Enlarger.illuminates(stock: stock, paper: paper)
        let scanPrinter = scanEnlarged ? options.printer?.normalized : nil
        gdesc.printer_lights_rgb = (Self.finite(options.printerLights.red, fallback: 25),
                                    Self.finite(options.printerLights.green, fallback: 25),
                                    Self.finite(options.printerLights.blue, fallback: 25))
        let scanDigitalStyle = VogelFilm.digitalReferenceStyle(paper: paper, style: options.digitalReference)

        if paper == .labScan && !developedStock.isReversal && !developedStock.isReflectionPrint {
            let setup = LabScanTiming.setup(
                for: developedStock,
                sceneHighlightStops: nil,
                sceneMedianStops: nil,
                exposureEV: safeExposureEV,
                scanExposure: safeScreenEV,
                keys: options.screenCMY,
                reexposesFilm: false)
            gdesc.lab_scan_look = min(max(Self.finite(options.labScanLook, fallback: 1.0), 0.0), 1.0)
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
        gdesc.paper_use_substrate = (resolvedScanSurface != .clean) ? 1 : 0
        gdesc.shadow_detail = min(max(Self.finite(options.shadowDetail), 0), 1)
        gdesc.highlight_detail = min(max(Self.finite(options.highlightDetail), 0), 1)
        gdesc.negative_viewing_mode = (paper == .negative)
            ? ((options.negativeViewing ?? .lightBox) == .scanner ? 2 : 1)
            : 0

        // Move scanned-negative PrintFinish + ColorGrade onto Vogel GPU strictly BEFORE Stage 2 delivery!
        // Cineon Log delivers ungraded code values, so printFinish and grade must never touch it.
        let hasPrintFinish = !isCineonLog && !options.printFinish.isNeutral
        let scanGrade = VogelFilm.packedColorGrade(options.grade, space: options.gradeSpace)
        if !isCineonLog {
            if hasPrintFinish {
                let pf = options.printFinish
                gdesc.print_finish_enable = 1
                gdesc.print_finish_gains = (Self.finite(pf.gains.x, fallback: 1),
                                            Self.finite(pf.gains.y, fallback: 1),
                                            Self.finite(pf.gains.z, fallback: 1))
                gdesc.print_finish_highlights = Self.finite(pf.highlights)
                gdesc.print_finish_shadows = Self.finite(pf.shadows)
                gdesc.print_finish_saturation = Self.finite(pf.saturation, fallback: 1)
                gdesc.print_finish_vibrance = Self.finite(pf.vibrance)
            }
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

        let effectivePrintToneMode: FotufilmEngine.Options.PrintToneMode =
            (appliedAutoWindow && options.printToneMode != .off) ? .fixed : options.printToneMode

        if paper == .screen && !developedStock.isReversal && !developedStock.isReflectionPrint {
            if developedStock.isMonochrome {
                let dMin = developedStock.curves.map(\.dMin).reduce(0, +) / Float(max(developedStock.curves.count, 1))
                let mid = developedStock.curves.map { $0.density(logExposure: 0) }.reduce(0, +) / Float(max(developedStock.curves.count, 1))
                gdesc.digital_base_read = max(mid - dMin, 0.05)
            } else if developedStock.curves.count >= 2 {
                gdesc.digital_base_read = max(developedStock.curves[1].density(logExposure: 0) - developedStock.curves[1].dMin, 0.05)
                let clampedBands = options.receiverBands.clamped
                if clampedBands != .paper {
                    gdesc.receiver_bands_nm = (clampedBands.red, clampedBands.green, clampedBands.blue)
                }
            }
            if options.digitalReference == .autoLevels && !scanPrintToneActive {
                let lv = DigitalReferenceStyle.autoLevels.receiverLevels(
                    for: developedStock,
                    sceneHighlightStops: options.sceneHighlightStops,
                    exposureEV: safeExposureEV)
                gdesc.digital_auto_shift = (lv.shift, lv.shift, lv.shift)
                gdesc.digital_has_external_auto = 1
            }
        }
        // Scanned negatives are timed explicitly by NegativeScanPrint / calibration unless Stage 1 print tone is enabled.
        gdesc.auto_expose = 0
        gdesc.frame_seed = UInt32(truncatingIfNeeded: options.seed)
        gdesc.display_gamut = isCineonLog ? FF_GAMUT_REC2020 : FF_GAMUT_DISPLAY_P3
        gdesc.display_transfer = encode8 ? FF_TRANSFER_SRGB : FF_TRANSFER_LINEAR
        gdesc.display_dither_bits = encode8 ? 8 : 0
        // 8-bit SDR targets (`encode8 == true`) cannot carry values > 1.0, so route HDR edits
        // through smooth Stage 2 SDR bounded delivery instead of hard-clamping at `linearToSRGB`.
        let scanPrintHDRActive = !encode8 && !isCineonLog && options.printHDREnabled && paper.supportsPrintHDR
        let scanRequestedIntent: UInt32 = (encode8 && options.deliveryIntent == .hdr)
            ? UInt32(FF_DELIVERY_SDR_BOUNDED.rawValue)
            : options.deliveryIntent.rawValue
        gdesc.delivery_intent = isCineonLog
            ? UInt32(FF_DELIVERY_LEGACY.rawValue)
            : (scanPrintHDRActive ? UInt32(FF_DELIVERY_HDR.rawValue) : scanRequestedIntent)
        gdesc.delivery_limit_gamut = options.deliveryLimitGamut.rawValue
        gdesc.print_hdr_headroom_stops = scanPrintHDRActive
            ? min(max(Self.finite(options.printHDRHeadroom, fallback: 3.0), 0.5), 4.0) : 0.0
        gdesc.print_hdr_shoulder = min(max(Self.finite(options.printHDRShoulder, fallback: 0.5), 0.0), 1.0)
        gdesc.print_hdr_specular_expand = min(max(Self.finite(options.printHDRSpecularExpansion, fallback: 0.0), -1.0), 2.0)
        gdesc.print_hdr_highlight_chroma = min(max(Self.finite(options.printHDRHighlightChroma, fallback: 0.65), 0.0), 1.0)
        let isScanSDRBounded = (gdesc.delivery_intent == UInt32(FF_DELIVERY_SDR_BOUNDED.rawValue))
        gdesc.display_shoulder_knee = (encode8 && !isScanSDRBounded && !scanPrintHDRActive && paper.supportsHDRDelivery(for: stock))
            ? FilmSDRDelivery.transparencyShoulderKnee : 0.0
        if scanPrintToneEligible {
            gdesc.print_tone_mode = effectivePrintToneMode.rawValue
            if effectivePrintToneMode != .off {
                gdesc.print_exposure_ev = 0.0
            }
            gdesc.print_tone_midtone_bias_ev = min(max(Self.finite(options.printToneMidtoneBiasEV), -2.0), 2.0)
            gdesc.print_tone_shoulder_protect = min(max(Self.finite(options.printToneShoulderProtect, fallback: 1.0), 0.0), 1.0)
            gdesc.print_tone_shadow_open = min(max(Self.finite(options.printToneShadowOpen, fallback: 1.0), 0.0), 1.0)
            gdesc.print_tone_bpc_mode = options.printToneBPCMode.rawValue
            let scanPrinterTrimEV: Float = (options.printToneMode != .off && scanEnlarged)
                ? ((paper.isPositivePaper ? 1.0 : -1.0) * (scanPrinter?.exposureEV ?? 0.0)) : 0.0
            gdesc.print_user_trim_ev = min(max(
                Self.finite(options.printUserTrimEV) + (options.printToneMode != .off ? (safeScreenEV + scanPrinterTrimEV) : 0.0),
                -6.0), 6.0)
            let (scanMeterPx, scanMeterExplicit) = VogelFilm.resolvedMeterRectPx(
                options: options, width: width, height: height)
            gdesc.meter_rect_px = scanMeterPx
            gdesc.meter_rect_explicit = scanMeterExplicit
        } else {
            gdesc.print_tone_bpc_mode = options.printToneBPCMode.rawValue
        }

        var stillRes = ff_still_render_result_t()
        let renderStatus: ff_status_t = stockID.withCString { stockCStr in
            withOptionalCString(printOrPaperID) { printCStr in
                func invoke(_ respPtr: UnsafePointer<Float>?,
                            _ unmixPtr: UnsafePointer<Float>?,
                            _ balPtr: UnsafePointer<Float>?) -> ff_status_t {
                    gdesc.stock_id = stockCStr
                    gdesc.print_or_paper_id = printCStr
                    gdesc.scanner_custom_response_3x81 = respPtr
                    gdesc.scanner_custom_unmix_3x3 = unmixPtr
                    gdesc.scanner_balance_lut_3x65 = balPtr
                    return ff_still_render(stillSession, inSurf, contentHash, &gdesc, nil, outSurf, &stillRes)
                }
                let withBal: (UnsafePointer<Float>?, UnsafePointer<Float>?) -> ff_status_t = { rPtr, uPtr in
                    if hasNonZeroBalance {
                        return balance3x65.withUnsafeBufferPointer { invoke(rPtr, uPtr, $0.baseAddress) }
                    }
                    return invoke(rPtr, uPtr, nil)
                }
                let withUnmix: (UnsafePointer<Float>?) -> ff_status_t = { rPtr in
                    if let unmix = customUnmix9 {
                        return unmix.withUnsafeBufferPointer { withBal(rPtr, $0.baseAddress) }
                    }
                    return withBal(rPtr, nil)
                }
                if let resp = customResp243 {
                    return resp.withUnsafeBufferPointer { withUnmix($0.baseAddress) }
                }
                return withUnmix(nil)
            }
        }
        guard renderStatus == FF_OK else {
            throw HostEngine.Failure(
                description: "Vogel scan print failed: \(Self.lastError(fallback: "status \(renderStatus.rawValue)"))"
            )
        }

        if scanPrintToneActive && effectivePrintToneMode != .fixed {
            var toneState = ff_print_tone_state_t()
            if ff_still_get_print_tone_state(stillSession, &toneState) == FF_OK,
               toneState.valid != 0 {
                lastScanPrintTone = VogelPrintToneTelemetry(
                    shiftEV: toneState.solved_shift_ev,
                    shadowSlope: max(toneState.sh_slope_g, 0.5),
                    keyStops: toneState.scene_key_stops,
                    p01Stops: toneState.scene_p01_stops,
                    p995Stops: toneState.scene_p995_stops)
            } else {
                lastScanPrintTone = nil
            }
        } else {
            lastScanPrintTone = nil
        }

        guard shouldContinue() else {
            throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
        }

        if encode8, let target = deliverEncoded8 {
            let packedRowBytes = width * 4
            if target.rowBytes == packedRowBytes {
                var dst = ff_host_buffer_view_t()
                dst.data = target.pixels
                dst.width = UInt32(width)
                dst.height = UInt32(height)
                dst.row_stride_bytes = UInt32(packedRowBytes)
                dst.pixel_format = FF_FMT_RGBA8_UNORM
                dst.color_space = 2
                let readStatus = ff_surface_readback_host(ctx, outSurf, &dst)
                guard readStatus == FF_OK else {
                    throw HostEngine.Failure(
                        description: "Vogel scan readback8 failed: \(Self.lastError(fallback: "status \(readStatus.rawValue)"))"
                    )
                }
                if let invalidMask = invalidBlack {
                    let bytes = target.pixels.assumingMemoryBound(to: UInt8.self)
                    for i in 0..<count where invalidMask[i] {
                        bytes[i * 4 + 0] = 0
                        bytes[i * 4 + 1] = 0
                        bytes[i * 4 + 2] = 0
                        bytes[i * 4 + 3] = 255
                    }
                }
            } else {
                let neededBytes = count * 4
                if outputBuffer8.count < neededBytes {
                    outputBuffer8 = [UInt8](repeating: 0, count: neededBytes)
                }
                let readStatus: ff_status_t = outputBuffer8.withUnsafeMutableBytes { raw in
                    var dst = ff_host_buffer_view_t()
                    dst.data = raw.baseAddress
                    dst.width = UInt32(width)
                    dst.height = UInt32(height)
                    dst.row_stride_bytes = UInt32(packedRowBytes)
                    dst.pixel_format = FF_FMT_RGBA8_UNORM
                    dst.color_space = 2
                    return ff_surface_readback_host(ctx, outSurf, &dst)
                }
                guard readStatus == FF_OK else {
                    throw HostEngine.Failure(
                        description: "Vogel scan readback8 failed: \(Self.lastError(fallback: "status \(readStatus.rawValue)"))"
                    )
                }
                if let invalidMask = invalidBlack {
                    for i in 0..<count where invalidMask[i] {
                        outputBuffer8[i * 4 + 0] = 0
                        outputBuffer8[i * 4 + 1] = 0
                        outputBuffer8[i * 4 + 2] = 0
                        outputBuffer8[i * 4 + 3] = 255
                    }
                }
                outputBuffer8.withUnsafeBytes { src in
                    let base = src.baseAddress!
                    for y in 0..<height {
                        memcpy(target.pixels + y * target.rowBytes, base + y * packedRowBytes, packedRowBytes)
                    }
                }
            }
            return
        }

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
                description: "Vogel scan readback failed: \(Self.lastError(fallback: "status \(readStatus.rawValue)"))"
            )
        }

        // Paint explicit bare-light mask samples black (PrintFinish -> ColorGrade already ran on Vogel GPU!).
        if let invalidMask = invalidBlack {
            for i in 0..<count where invalidMask[i] {
                outputBuffer[i * 4 + 0] = 0
                outputBuffer[i * 4 + 1] = 0
                outputBuffer[i * 4 + 2] = 0
                outputBuffer[i * 4 + 3] = 1
            }
        }

        outputBuffer.withUnsafeBufferPointer { ptr in
            deliverFloat(0..<height, UnsafeBufferPointer(start: ptr.baseAddress, count: needed))
        }
    }

    // MARK: - Internals

    static func finite(_ value: Float, fallback: Float = 0) -> Float {
        VogelFilm.finite(value, fallback: fallback)
    }

    private func ensureReadyLocked() throws {
        if ctx != nil && stillSession != nil { return }

        guard let shaderDir = Self.locateShaderDirectory() else {
            throw HostEngine.Failure(
                description: "Vogel shaders directory not found (expected compiled \(Self.gpuAPI) shaders under vogel/shaders/\(Self.shaderFolder) or FOTUFILM_VOGEL_SHADERS)."
            )
        }
        guard let packPath = Self.locatePackPath() else {
            throw HostEngine.Failure(
                description: "Vogel film catalog pack not found (expected vogel/full_catalog.ffpack or FOTUFILM_VOGEL_PACK)."
            )
        }

        var createdCtx: ff_context_t?
        let createStatus: ff_status_t = shaderDir.withCString { sdir in
            packPath.withCString { ppath in
                var desc = ff_context_desc_t()
                desc.backend = Self.gpuBackend
                desc.compiled_shader_dir = sdir
                desc.initial_pack_path = ppath
                desc.lut_cache_entries = 64
                desc.transient_pool_bytes = 96 * 1024 * 1024
                return ff_context_create(&desc, &createdCtx)
            }
        }
        guard createStatus == FF_OK, let createdCtx else {
            throw HostEngine.Failure(
                description: "Vogel context creation failed: \(Self.lastError(fallback: "status \(createStatus.rawValue)"))"
            )
        }

        if let priorPath = Self.locateReflectancePriorPath() {
            let priorStatus = priorPath.withCString { ff_context_load_reflectance_prior(createdCtx, $0) }
            guard priorStatus == FF_OK else {
                ff_context_destroy(createdCtx)
                throw HostEngine.Failure(
                    description: "Vogel reflectance prior load failed: \(Self.lastError(fallback: "status \(priorStatus.rawValue)"))"
                )
            }
        }

        let warmStatus = Self.prewarmPipelines(createdCtx)
        guard warmStatus == FF_OK else {
            ff_context_destroy(createdCtx)
            throw HostEngine.Failure(
                description: "Vogel pipeline prewarm failed: \(Self.lastError(fallback: "status \(warmStatus.rawValue)"))"
            )
        }

        var still: ff_session_still_t?
        let stillStatus = ff_session_still_create(createdCtx, 1024, &still)
        guard stillStatus == FF_OK, let still else {
            ff_context_destroy(createdCtx)
            throw HostEngine.Failure(
                description: "Vogel StillSession creation failed: \(Self.lastError(fallback: "status \(stillStatus.rawValue)"))"
            )
        }

        self.ctx = createdCtx
        self.stillSession = still
    }

    /// Compiles every pipeline, or reads them back where an earlier start on this GPU and driver
    /// kept them. Metal keeps its own; a Vulkan driver may keep nothing, and compiling them all
    /// takes seconds.
    private static func prewarmPipelines(_ ctx: ff_context_t) -> ff_status_t {
        #if canImport(Metal)
        return ff_context_prewarm_pipelines(ctx, nil, 0)
        #else
        guard let kept = pipelineArchivePath() else { return ff_context_prewarm_pipelines(ctx, nil, 0) }
        if FileManager.default.fileExists(atPath: kept),
           ff_context_prewarm_pipelines(ctx, kept, 1) == FF_OK {
            return FF_OK
        }
        let status = ff_context_prewarm_pipelines(ctx, nil, 0)
        // Without the file the next start only takes longer.
        if status == FF_OK { _ = ff_context_save_binary_archive(ctx, kept) }
        return status
        #endif
    }

    #if !canImport(Metal)
    private static func pipelineArchivePath() -> String? {
        let fm = FileManager.default
        #if os(Windows)
        // Foundation's caches folder is the temporary one there, which Windows may clear.
        let local = ProcessInfo.processInfo.environment["LOCALAPPDATA"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        #else
        let local = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
        #endif
        guard let caches = local else { return nil }
        let folder = caches.appendingPathComponent("fotufilm", isDirectory: true)
        guard (try? fm.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else {
            return nil
        }
        return folder.appendingPathComponent("vogel-pipelines.bin").path
    }
    #endif

    /// Lazily creates the video streaming session only when realtime playback actually runs.
    private func ensureStreamSessionLocked(ctx: ff_context_t) throws -> ff_session_stream_t {
        if let streamSession { return streamSession }
        var stream: ff_session_stream_t?
        let streamStatus = ff_session_stream_create(ctx, &stream)
        guard streamStatus == FF_OK, let stream else {
            throw HostEngine.Failure(
                description: "Vogel StreamSession creation failed: \(Self.lastError(fallback: "status \(streamStatus.rawValue)"))"
            )
        }
        self.streamSession = stream
        return stream
    }

    /// Pixel threshold above which host readback/scratch buffers and GPU surfaces are treated as
    /// export/deep-zoom transients and released immediately after delivery (~6.5 MP = 2560²).
    private static let retainedBufferPixelLimit = 2560 * 2560

    private func releaseOversizedBuffersLocked(pixelCount: Int) {
        guard pixelCount > Self.retainedBufferPixelLimit else { return }
        if let ctx {
            if let surf = inputSurface, inputWidth * inputHeight > Self.retainedBufferPixelLimit {
                ff_surface_destroy(ctx, surf)
                inputSurface = nil
                inputWidth = 0
                inputHeight = 0
                inputHash = 0
            }
            if let surf = outputSurface, outputWidth * outputHeight > Self.retainedBufferPixelLimit {
                ff_surface_destroy(ctx, surf)
                outputSurface = nil
                outputWidth = 0
                outputHeight = 0
            }
            if let surf = outputSurface8, outputWidth8 * outputHeight8 > Self.retainedBufferPixelLimit {
                ff_surface_destroy(ctx, surf)
                outputSurface8 = nil
                outputWidth8 = 0
                outputHeight8 = 0
            }
        }
        if outputBuffer.count > Self.retainedBufferPixelLimit * 4 {
            outputBuffer.removeAll(keepingCapacity: false)
        }
        if outputBuffer8.count > Self.retainedBufferPixelLimit * 4 {
            outputBuffer8.removeAll(keepingCapacity: false)
        }
        if scanScratchBuffer.count > Self.retainedBufferPixelLimit * 4 {
            scanScratchBuffer.removeAll(keepingCapacity: false)
        }
        if (scanInvalidMask?.count ?? 0) > Self.retainedBufferPixelLimit {
            scanInvalidMask = nil
            scanInvalidMaskKey = nil
        }
    }

    /// Releases idle GPU surfaces and host staging buffers when all documents are closed.
    func trimMemory() {
        lock.lock()
        defer { lock.unlock() }
        if let ctx {
            if let surf = inputSurface {
                ff_surface_destroy(ctx, surf)
                inputSurface = nil
                inputWidth = 0
                inputHeight = 0
                inputHash = 0
            }
            if let surf = outputSurface {
                ff_surface_destroy(ctx, surf)
                outputSurface = nil
                outputWidth = 0
                outputHeight = 0
            }
            if let surf = outputSurface8 {
                ff_surface_destroy(ctx, surf)
                outputSurface8 = nil
                outputWidth8 = 0
                outputHeight8 = 0
            }
            if let surf = movieScene {
                ff_surface_destroy(ctx, surf)
                movieScene = nil
                movieSize = (0, 0)
            }
            if let surf = movieLight {
                ff_surface_destroy(ctx, surf)
                movieLight = nil
                movieLightSize = (0, 0)
            }
            ff_context_trim_memory(ctx)
        }
        outputBuffer.removeAll(keepingCapacity: false)
        outputBuffer8.removeAll(keepingCapacity: false)
        scanScratchBuffer.removeAll(keepingCapacity: false)
        scanInvalidMask = nil
        scanInvalidMaskKey = nil
        unmixGridCache.removeAll(keepingCapacity: false)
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
                description: "Vogel upload failed: \(Self.lastError(fallback: "status \(st.rawValue)"))"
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
        // C enums are signed on Windows and unsigned elsewhere.
        let usage = UInt32(FF_USAGE_RENDER_TARGET.rawValue | FF_USAGE_COPY_SRC.rawValue
            | FF_USAGE_SAMPLED.rawValue)
        let st = ff_surface_create(ctx, UInt32(width), UInt32(height), FF_FMT_RGBA32_FLOAT, usage, &surf)
        guard st == FF_OK, let surf else {
            throw HostEngine.Failure(
                description: "Vogel output surface (\(width)x\(height)) allocation failed: \(Self.lastError(fallback: "status \(st.rawValue)"))"
            )
        }
        outputSurface = surf
        outputWidth = width
        outputHeight = height
        return surf
    }

    private func ensureOutputSurface8Locked(ctx: ff_context_t, width: Int, height: Int,
                                            format: ff_pixel_format_t = FF_FMT_RGBA8_UNORM) throws -> ff_surface_t {
        if let surf = outputSurface8, outputWidth8 == width, outputHeight8 == height, outputFormat8 == format {
            return surf
        }
        if let surf = outputSurface8 {
            ff_surface_destroy(ctx, surf)
            outputSurface8 = nil
        }
        var surf: ff_surface_t?
        // No shader can write an sRGB texture; it is only drawn into. C enums are signed on Windows
        // and unsigned elsewhere.
        let usage = UInt32(FF_USAGE_RENDER_TARGET.rawValue | FF_USAGE_COPY_SRC.rawValue
            | FF_USAGE_SAMPLED.rawValue
            | (format == FF_FMT_RGBA8_SRGB ? 0 : FF_USAGE_STORAGE.rawValue))
        let st = ff_surface_create(ctx, UInt32(width), UInt32(height), format, usage, &surf)
        guard st == FF_OK, let surf else {
            throw HostEngine.Failure(
                description: "Vogel 8-bit output surface (\(width)x\(height)) allocation failed: \(Self.lastError(fallback: "status \(st.rawValue)"))"
            )
        }
        outputSurface8 = surf
        outputWidth8 = width
        outputHeight8 = height
        outputFormat8 = format
        return surf
    }

    static func hashFloatArray(_ arr: [Float], seed: UInt64 = 0xcbf29ce484222325) -> UInt64 {
        var h = seed
        for v in arr {
            h ^= UInt64(v.bitPattern)
            h &*= 0x100000001b3
        }
        return h
    }

    static func hashGrid(_ grid: ApproximateNegativeScan.DensityGrid?) -> UInt64 {
        guard let grid else { return 0 }
        var h: UInt64 = 0xcbf29ce484222325
        h ^= UInt64(bitPattern: Int64(grid.width))
        h &*= 0x100000001b3
        h ^= UInt64(bitPattern: Int64(grid.height))
        h &*= 0x100000001b3
        for cell in grid.cells {
            h ^= UInt64(cell.x.bitPattern); h &*= 0x100000001b3
            h ^= UInt64(cell.y.bitPattern); h &*= 0x100000001b3
            h ^= UInt64(cell.z.bitPattern); h &*= 0x100000001b3
            h ^= UInt64(cell.w.bitPattern); h &*= 0x100000001b3
        }
        return h
    }

    private static func hashGrey(_ grey: [[Float]]?) -> UInt64 {
        guard let grey else { return 0 }
        var h: UInt64 = 0xcbf29ce484222325
        for row in grey {
            h = hashFloatArray(row, seed: h)
        }
        return h
    }

    /// Batch-unmixes all valid cells of `grid` once through Vogel's exact FP64 `BaseAwareDyeUnmixer`
    /// (`ff_scanner_unmix_points`), returning analytical densities aligned by cell index.
    static func batchUnmixGrid(ctx: ff_context_t, stockID: String, flatResp: [Float],
                               grid: ApproximateNegativeScan.DensityGrid) -> [SIMD3<Float>]? {
        let n = grid.cells.count
        var validIndices: [Int] = []
        validIndices.reserveCapacity(n)
        var rawFlat: [Float] = []
        rawFlat.reserveCapacity(n * 3)
        for i in 0..<n {
            let cell = grid.cells[i]
            guard cell.w >= 0.25,
                  cell.x.isFinite, cell.y.isFinite, cell.z.isFinite else { continue }
            validIndices.append(i)
            rawFlat.append(cell.x)
            rawFlat.append(cell.y)
            rawFlat.append(cell.z)
        }
        guard !validIndices.isEmpty else { return nil }
        var analFlat = [Float](repeating: 0, count: validIndices.count * 3)
        let st: ff_status_t = stockID.withCString { sPtr in
            flatResp.withUnsafeBufferPointer { rPtr in
                rawFlat.withUnsafeBufferPointer { inPtr in
                    analFlat.withUnsafeMutableBufferPointer { outPtr in
                        ff_scanner_unmix_points(
                            ctx, sPtr, rPtr.baseAddress,
                            inPtr.baseAddress, outPtr.baseAddress,
                            UInt32(validIndices.count))
                    }
                }
            }
        }
        guard st == FF_OK else { return nil }
        var out = [SIMD3<Float>](repeating: .zero, count: n)
        for (k, cellIdx) in validIndices.enumerated() {
            let b = k * 3
            out[cellIdx] = SIMD3(analFlat[b], analFlat[b + 1], analFlat[b + 2])
        }
        return out
    }

    static func solveNegativeBalanceCore(
        ctx: ff_context_t,
        stock: FilmStock,
        stockID: String,
        calibration: ApproximateNegativeScan,
        su: ApproximateNegativeScan.SpectralUnmix,
        flatResp: [Float],
        respHash: UInt64,
        gridHash: UInt64,
        separation: Float,
        unmixDensityScale: Float,
        dyePeaks: (Float, Float, Float),
        baseGains: (Float, Float, Float),
        useAutoDensityWindow: Bool = false,
        gridCache: inout [UnmixGridKey: [SIMD3<Float>]]
    ) -> (solution: VogelNegativeSolution, table: [Float])? {
        let ownW = su.ownWeights ?? calibration.weights
        let greyShare = max(0, 1 - separation)
        let gRange = ApproximateNegativeScan.gainRange
        let amt = su.balanceStrength.isFinite ? min(max(su.balanceStrength, 0), 1) : 1
        let hasBalanceAuthority = su.isBalanceEnabled && ((su.neutral != nil) || (su.grid != nil))

        func unmixExact(_ raw: SIMD3<Float>) -> SIMD3<Float>? {
            let linRead = NegativeScanCrosstalk.apply(ownW, raw)
            if separation <= 1e-5 {
                return ApproximateNegativeScan.straightened(linRead, grey: su.ownGrey, share: 1)
            }
            var rawArr: [Float] = [raw.x, raw.y, raw.z]
            var analArr: [Float] = [0, 0, 0]
            let st: ff_status_t = stockID.withCString { sPtr in
                flatResp.withUnsafeBufferPointer { rPtr in
                    ff_scanner_unmix_point(ctx, sPtr, rPtr.baseAddress, &rawArr, &analArr)
                }
            }
            guard st == FF_OK else { return nil }
            let nlRead = SIMD3<Float>(
                analArr[0] * unmixDensityScale / dyePeaks.0,
                analArr[1] * unmixDensityScale / dyePeaks.1,
                analArr[2] * unmixDensityScale / dyePeaks.2
            )
            return ApproximateNegativeScan.straightened(
                linRead + separation * (nlRead - linRead), grey: su.ownGrey, share: greyShare)
        }

        var analGrid: [SIMD3<Float>]? = nil
        if separation > 1e-5, let grid = su.grid {
            let gKey = UnmixGridKey(stockID: stockID, respHash: respHash, gridHash: gridHash)
            if let cached = gridCache[gKey] {
                analGrid = cached
            } else if let built = batchUnmixGrid(ctx: ctx, stockID: stockID, flatResp: flatResp, grid: grid) {
                if gridCache.count >= 8 { gridCache.removeAll() }
                gridCache[gKey] = built
                analGrid = built
            }
        }

        let unmixCell: (Int, SIMD3<Float>) -> SIMD3<Float> = { idx, raw in
            let linRead = NegativeScanCrosstalk.apply(ownW, raw)
            if separation <= 1e-5 {
                return ApproximateNegativeScan.straightened(linRead, grey: su.ownGrey, share: 1)
            }
            if let anal = analGrid, idx < anal.count {
                let a = anal[idx]
                let nlRead = SIMD3<Float>(
                    a.x * unmixDensityScale / dyePeaks.0,
                    a.y * unmixDensityScale / dyePeaks.1,
                    a.z * unmixDensityScale / dyePeaks.2
                )
                return ApproximateNegativeScan.straightened(
                    linRead + separation * (nlRead - linRead), grey: su.ownGrey, share: greyShare)
            }
            return unmixExact(raw)
                ?? ApproximateNegativeScan.straightened(linRead, grey: su.ownGrey, share: greyShare)
        }

        func finish(_ gainsVec: SIMD3<Float>, _ expShift: SIMD3<Float>,
                    _ crossover: ApproximateNegativeScan.CrossoverSolve?,
                    _ effNeutral: SIMD3<Float>?, _ effShadow: SIMD3<Float>?)
            -> (solution: VogelNegativeSolution, table: [Float]) {
            let autoWin: ApproximateNegativeScan.DensityWindow? = su.grid.flatMap { grid in
                ApproximateNegativeScan.DensityWindow.autoWindow(grid: grid, stock: stock) { idx, raw in
                    ApproximateNegativeScan.applyBalance(
                        unmixed: unmixCell(idx, raw), gains: gainsVec, exposure: expShift, stock: stock)
                }
            }
            let effectiveWindow = su.densityWindow ?? (useAutoDensityWindow ? autoWin : nil)
            let effectiveBalance = ApproximateNegativeScan.balanceTable(
                stock: stock, gains: gainsVec, exposure: expShift,
                grey: su.ownGrey, greyShare: greyShare,
                densityWindow: effectiveWindow)
            var table: [Float] = []
            if effectiveBalance.count == 3 && effectiveBalance.allSatisfy({ $0.count == 65 }) {
                table.reserveCapacity(195)
                for row in effectiveBalance { table.append(contentsOf: row) }
            }
            let sol = VogelNegativeSolution(gains: gainsVec, exposure: expShift,
                                            crossover: crossover, neutral: effNeutral, shadow: effShadow,
                                            autoWindow: autoWin)
            return (sol, table)
        }

        guard hasBalanceAuthority else {
            let gainsVec = SIMD3<Float>(baseGains.0, baseGains.1, baseGains.2)
            return finish(gainsVec, .zero, nil, nil, nil)
        }

        // 1. Two-point picked shadow + highlight crossover authority (frame mode).
        if !su.isRollMode, let neutral = su.neutral, let shadow = su.shadowNeutral,
           let effRead = unmixExact(neutral), let effSh = unmixExact(shadow) {
            let solve = ApproximateNegativeScan.crossoverSolve(stock: stock, first: effRead, second: effSh)
            let solvedBase = solve.locked ? solve.gains : SIMD3<Float>.one
            let gainsVec = SIMD3<Float>(
                min(max(solvedBase.x * su.manualSlopes.x, gRange.lowerBound), gRange.upperBound),
                1,
                min(max(solvedBase.z * su.manualSlopes.y, gRange.lowerBound), gRange.upperBound)
            )
            let expShift = ApproximateNegativeScan.exposure(stock: stock, read: effRead * gainsVec) * amt
            return finish(gainsVec, expShift, solve, effRead, effSh)
        }

        // 2. Roll mode authority: unmixer-consistent roll slopes + roll warmth + bounded frame Duv trim.
        if su.isRollMode, let rollNeutral = su.neutral, let effRoll = unmixExact(rollNeutral) {
            let autoGains: SIMD3<Float>
            if let rs = su.rollSlopes {
                autoGains = ApproximateNegativeScan.rollSlopeGains(
                    stock: stock, slopes: rs, anchor: rollNeutral,
                    unmix: { unmixExact($0) ?? ApproximateNegativeScan.straightened(
                        NegativeScanCrosstalk.apply(ownW, $0), grey: su.ownGrey, share: greyShare) })
            } else {
                autoGains = .one
            }
            let gainsVec = SIMD3<Float>(
                min(max(autoGains.x * su.manualSlopes.x, gRange.lowerBound), gRange.upperBound),
                1,
                min(max(autoGains.z * su.manualSlopes.y, gRange.lowerBound), gRange.upperBound)
            )
            let fullRoll = ApproximateNegativeScan.exposure(stock: stock, read: effRoll * gainsVec)
            let frameGrid: ApproximateNegativeScan.GridAnalysis? = su.grid.flatMap {
                ApproximateNegativeScan.analyzeGrid($0, stock: stock, unmixCell: unmixCell,
                                                    solveSlopes: false, fixedGains: gainsVec)
            }
            let expShift = ApproximateNegativeScan.rollDecoupledExposure(
                stock: stock, rollFullExposure: fullRoll,
                frameAnalysis: frameGrid, balanceStrength: amt)
            return finish(gainsVec, expShift, nil, effRoll, nil)
        }

        // 3. Single-frame mode (explicit eyedropper pick OR automatic density-space neutralization).
        var autoGains = SIMD3<Float>.one
        var gridAnalysis: ApproximateNegativeScan.GridAnalysis? = nil
        if let rs = su.rollSlopes {
            autoGains = ApproximateNegativeScan.rollSlopeGains(
                stock: stock, slopes: rs, anchor: su.neutral,
                unmix: { unmixExact($0) ?? ApproximateNegativeScan.straightened(
                    NegativeScanCrosstalk.apply(ownW, $0), grey: su.ownGrey, share: greyShare) })
        } else if amt > 1e-4, let grid = su.grid,
                  let analysis = ApproximateNegativeScan.analyzeGrid(
                    grid, stock: stock, unmixCell: unmixCell, solveSlopes: true) {
            let ramp = min(max(amt / 0.15, 0), 1)
            let slopeBlend = ramp * ramp * (3 - 2 * ramp)
            autoGains = SIMD3<Float>(
                1 + slopeBlend * (analysis.gains.x - 1),
                1,
                1 + slopeBlend * (analysis.gains.z - 1)
            )
            gridAnalysis = analysis
        }
        let gainsVec = SIMD3<Float>(
            min(max(autoGains.x * su.manualSlopes.x, gRange.lowerBound), gRange.upperBound),
            1,
            min(max(autoGains.z * su.manualSlopes.y, gRange.lowerBound), gRange.upperBound)
        )

        if su.isPickedNeutral, let neutral = su.neutral, let effRead = unmixExact(neutral) {
            let expShift = ApproximateNegativeScan.exposure(stock: stock, read: effRead * gainsVec) * amt
            return finish(gainsVec, expShift, nil, effRead, nil)
        }

        if let grid = su.grid {
            let analysis: ApproximateNegativeScan.GridAnalysis?
            if let existing = gridAnalysis, gainsVec == existing.gains {
                analysis = existing
            } else {
                analysis = ApproximateNegativeScan.analyzeGrid(
                    grid, stock: stock, unmixCell: unmixCell, solveSlopes: false, fixedGains: gainsVec)
            }
            if let analysis {
                let expShift = ApproximateNegativeScan.decoupledExposure(
                    full: analysis.fullExposure, stock: stock,
                    balanceStrength: amt, tintQuantiles: analysis.tintQuantiles)
                let effNeutral = analysis.neutralCentroid ?? su.neutral.flatMap(unmixExact)
                return finish(gainsVec, expShift, nil, effNeutral, nil)
            }
        }

        if let neutral = su.neutral, let effRead = unmixExact(neutral) {
            let full = ApproximateNegativeScan.exposure(stock: stock, read: effRead * gainsVec)
            let expShift = ApproximateNegativeScan.decoupledExposure(
                full: full, stock: stock, balanceStrength: amt)
            return finish(gainsVec, expShift, nil, effRead, nil)
        }

        return finish(gainsVec, .zero, nil, nil, nil)
    }

    private func resolveNegativeBalanceLocked(
        ctx: ff_context_t,
        stock: FilmStock,
        stockID: String,
        calibration: ApproximateNegativeScan,
        su: ApproximateNegativeScan.SpectralUnmix,
        flatResp: [Float],
        separation: Float,
        unmixDensityScale: Float,
        dyePeaks: (Float, Float, Float),
        baseGains: (Float, Float, Float),
        useAutoDensityWindow: Bool = false
    ) -> (solution: VogelNegativeSolution, table: [Float])? {
        let ownW = su.ownWeights ?? calibration.weights
        var wHash: UInt64 = 0xcbf29ce484222325
        for row in ownW {
            for v in [row.x, row.y, row.z] {
                wHash ^= UInt64(v.bitPattern)
                wHash &*= 0x100000001b3
            }
        }
        let respHash = Self.hashFloatArray(flatResp)
        let gridHash = Self.hashGrid(su.grid)
        let neutral = su.neutral
        let shadow = su.shadowNeutral
        let rs = su.rollSlopes
        var curvesHash: UInt64 = 0xcbf29ce484222325
        for c in stock.curves {
            for v in [c.dMin, c.density(logExposure: -0.6), c.density(logExposure: 0.0), c.density(logExposure: 0.6)] {
                curvesHash ^= UInt64(v.bitPattern)
                curvesHash &*= 0x100000001b3
            }
        }
        let solKey = NegSolutionCacheKey(
            stockID: stockID,
            stockCurvesHash: curvesHash,
            respHash: respHash,
            weightsHash: wHash,
            ownGreyHash: Self.hashGrey(su.ownGrey),
            gridHash: gridHash,
            separation: separation.bitPattern,
            scale: unmixDensityScale.bitPattern,
            balanceStrength: su.balanceStrength.bitPattern,
            manualSlopeX: su.manualSlopes.x.bitPattern,
            manualSlopeY: su.manualSlopes.y.bitPattern,
            hasNeutral: neutral != nil,
            neutral: (neutral?.x.bitPattern ?? 0, neutral?.y.bitPattern ?? 0, neutral?.z.bitPattern ?? 0),
            hasShadow: shadow != nil,
            shadow: (shadow?.x.bitPattern ?? 0, shadow?.y.bitPattern ?? 0, shadow?.z.bitPattern ?? 0),
            hasRollSlopes: rs != nil,
            rollSlopes: (rs?.x.bitPattern ?? 0, rs?.y.bitPattern ?? 0),
            isRollMode: su.isRollMode,
            isPickedNeutral: su.isPickedNeutral,
            isBalanceEnabled: su.isBalanceEnabled,
            gains: (baseGains.0.bitPattern, baseGains.1.bitPattern, baseGains.2.bitPattern)
        )
        let key = NegBalanceCacheKey(
            solutionKey: solKey,
            useAutoDensityWindow: useAutoDensityWindow,
            hasDensityWindow: su.densityWindow != nil,
            dMin: su.densityWindow?.dMin.bitPattern ?? 0,
            dMax: su.densityWindow?.dMax.bitPattern ?? 0,
            dGamma: su.densityWindow?.gamma.bitPattern ?? 0,
            curvesHash: su.densityWindow?.curves?.fingerprint ?? 0
        )
        if negBalanceCacheKey == key, let sol = negBalanceCacheSolution {
            return (sol, negBalanceCacheTable)
        }
        // Fast path when only densityWindow / curves / auto-window eligibility changed: reuse
        // cached Vogel colour balance solution and only re-tabulate the 3x65 LUT (~0.03 ms).
        if negSolutionCacheKey == solKey, let cachedSol = negSolutionCacheValue {
            let greyShare = max(0, 1 - separation)
            let effectiveWindow = su.densityWindow ?? (useAutoDensityWindow ? cachedSol.autoWindow : nil)
            let effectiveBalance = ApproximateNegativeScan.balanceTable(
                stock: stock, gains: cachedSol.gains, exposure: cachedSol.exposure,
                grey: su.ownGrey, greyShare: greyShare,
                densityWindow: effectiveWindow)
            var table: [Float] = []
            if effectiveBalance.count == 3 && effectiveBalance.allSatisfy({ $0.count == 65 }) {
                table.reserveCapacity(195)
                for row in effectiveBalance { table.append(contentsOf: row) }
            }
            negBalanceCacheKey = key
            negBalanceCacheSolution = cachedSol
            negBalanceCacheTable = table
            return (cachedSol, table)
        }
        guard let solved = Self.solveNegativeBalanceCore(
            ctx: ctx, stock: stock, stockID: stockID, calibration: calibration,
            su: su, flatResp: flatResp, respHash: respHash, gridHash: gridHash,
            separation: separation, unmixDensityScale: unmixDensityScale,
            dyePeaks: dyePeaks, baseGains: baseGains,
            useAutoDensityWindow: useAutoDensityWindow,
            gridCache: &unmixGridCache) else {
            return nil
        }
        negSolutionCacheKey = solKey
        negSolutionCacheValue = solved.solution
        negBalanceCacheKey = key
        negBalanceCacheSolution = solved.solution
        negBalanceCacheTable = solved.table
        return solved
    }

    /// Vogel's own nonlinearly solved negative balance (gains, exposure, crossover solve, unmixed
    /// neutral/shadow, and auto luminance density window) for live UI diagnostics so Vogel GPU
    /// reports its own solution, not CPU linear.
    struct VogelNegativeSolution: Sendable {
        let gains: SIMD3<Float>
        let exposure: SIMD3<Float>
        let crossover: ApproximateNegativeScan.CrossoverSolve?
        let neutral: SIMD3<Float>?
        let shadow: SIMD3<Float>?
        let autoWindow: ApproximateNegativeScan.DensityWindow?
    }

    func solveNegativeBalance(stock: FilmStock,
                              calibration: ApproximateNegativeScan) -> VogelNegativeSolution? {
        guard !stock.isMonochrome, let su = calibration.spectralUnmix,
              su.response.count == 3, su.response.allSatisfy({ $0.count == 81 }) else { return nil }
        return lock.withLock {
            guard (try? ensureReadyLocked()) != nil, let ctx,
                  let stockID = try? resolveStockIDLocked(for: stock, ctx: ctx) else { return nil }
            var flat = [Float]()
            flat.reserveCapacity(243)
            for row in su.response { flat.append(contentsOf: row) }
            let separation = min(max(Self.finite(su.separation, fallback: 1.0), 0.0), 1.0)
            let unmixDensityScale = (su.scale.isFinite && su.scale > 0) ? su.scale : 1.0
            let dyes = stock.spectralProfile.imageDyeDensity
            func peak(_ ch: Int) -> Float {
                guard ch < dyes.count, let m = dyes[ch].max(), m.isFinite, m > 1e-6 else { return 1.0 }
                return m
            }
            let dyePeaks = (peak(0), peak(1), peak(2))
            let baseGains = (
                calibration.gains.count > 0 ? Self.finite(calibration.gains[0], fallback: 1) : 1,
                calibration.gains.count > 1 ? Self.finite(calibration.gains[1], fallback: 1) : 1,
                calibration.gains.count > 2 ? Self.finite(calibration.gains[2], fallback: 1) : 1
            )
            return resolveNegativeBalanceLocked(
                ctx: ctx, stock: stock, stockID: stockID, calibration: calibration,
                su: su, flatResp: flat, separation: separation,
                unmixDensityScale: unmixDensityScale, dyePeaks: dyePeaks,
                baseGains: baseGains
            )?.solution
        }
    }

    /// Unmixes a single raw scan net-density vector (`-log10((rgb - flare) / (border - flare))`)
    /// through Vogel's exact nonlinear spectral unmixer and active colour balance (WITHOUT
    /// applying any `densityWindow`) so eyedropper `Dmin`/`Dmax` picks always report the pixel's
    /// true physical pre-window record density.
    func unmixNegativePoint(stock: FilmStock,
                            calibration: ApproximateNegativeScan,
                            rawNetDensity: SIMD3<Float>) -> SIMD3<Float>? {
        guard !stock.isMonochrome, let su = calibration.spectralUnmix,
              su.response.count == 3, su.response.allSatisfy({ $0.count == 81 }) else { return nil }
        return lock.withLock {
            guard (try? ensureReadyLocked()) != nil, let ctx,
                  let stockID = try? resolveStockIDLocked(for: stock, ctx: ctx) else { return nil }
            var flat = [Float]()
            flat.reserveCapacity(243)
            for row in su.response { flat.append(contentsOf: row) }
            let separation = min(max(Self.finite(su.separation, fallback: 1.0), 0.0), 1.0)
            let unmixDensityScale = (su.scale.isFinite && su.scale > 0) ? su.scale : 1.0
            let dyes = stock.spectralProfile.imageDyeDensity
            func peak(_ ch: Int) -> Float {
                guard ch < dyes.count, let m = dyes[ch].max(), m.isFinite, m > 1e-6 else { return 1.0 }
                return m
            }
            let dyePeaks = (peak(0), peak(1), peak(2))
            let baseGains = (
                calibration.gains.count > 0 ? Self.finite(calibration.gains[0], fallback: 1) : 1,
                calibration.gains.count > 1 ? Self.finite(calibration.gains[1], fallback: 1) : 1,
                calibration.gains.count > 2 ? Self.finite(calibration.gains[2], fallback: 1) : 1
            )
            let ownW = su.ownWeights ?? calibration.weights
            let greyShare = max(0, 1 - separation)
            let linRead = NegativeScanCrosstalk.apply(ownW, rawNetDensity)
            let unmixed: SIMD3<Float>
            if separation <= 1e-5 {
                unmixed = ApproximateNegativeScan.straightened(linRead, grey: su.ownGrey, share: 1)
            } else {
                var rawArr: [Float] = [rawNetDensity.x, rawNetDensity.y, rawNetDensity.z]
                var analArr: [Float] = [0, 0, 0]
                let st: ff_status_t = stockID.withCString { sPtr in
                    flat.withUnsafeBufferPointer { rPtr in
                        ff_scanner_unmix_point(ctx, sPtr, rPtr.baseAddress, &rawArr, &analArr)
                    }
                }
                guard st == FF_OK else { return nil }
                let nlRead = SIMD3<Float>(
                    analArr[0] * unmixDensityScale / dyePeaks.0,
                    analArr[1] * unmixDensityScale / dyePeaks.1,
                    analArr[2] * unmixDensityScale / dyePeaks.2
                )
                unmixed = ApproximateNegativeScan.straightened(
                    linRead + separation * (nlRead - linRead), grey: su.ownGrey, share: greyShare)
            }
            let sol = resolveNegativeBalanceLocked(
                ctx: ctx, stock: stock, stockID: stockID, calibration: calibration,
                su: su, flatResp: flat, separation: separation,
                unmixDensityScale: unmixDensityScale, dyePeaks: dyePeaks,
                baseGains: baseGains)?.solution
            let gains = sol?.gains ?? SIMD3<Float>(baseGains.0, baseGains.1, baseGains.2)
            let expShift = sol?.exposure ?? .zero
            return ApproximateNegativeScan.applyBalance(
                unmixed: unmixed, gains: gains, exposure: expShift, stock: stock)
        }
    }

    private func resolveStockIDLocked(for stock: FilmStock, ctx: ff_context_t) throws -> String {
        if nameToStockID.isEmpty || nameToStockID[stock.name] == nil {
            for (id, preset) in FilmStock.presets {
                nameToStockID[preset.name] = id
            }
            for (id, generic) in FilmStock.genericNegativeStocks {
                nameToStockID[generic.name] = id
            }
        }
        let candidate = nameToStockID[stock.name] ?? stock.name.lowercased()
        guard packedStocks.contains(candidate) || candidate.withCString({ ff_pack_has_stock(ctx, $0) }) != 0 else {
            throw HostEngine.Failure(
                description: "Film '\(stock.name)' (\(candidate)) is not in the Vogel film pack."
            )
        }
        packedStocks.insert(candidate)
        return candidate
    }

    private func resolveMediumLocked(paper: PrintPaper, stock: FilmStock,
                                     ctx: ff_context_t) throws -> (ff_medium_kind_t, String?) {
        let (kind, id) = VogelFilm.medium(paper: paper, stock: stock)
        if let id {
            let isPrint = kind == FF_MEDIUM_TRANSMISSION_PRINT
            guard id.withCString({ isPrint ? ff_pack_has_print(ctx, $0) : ff_pack_has_paper(ctx, $0) }) != 0 else {
                throw HostEngine.Failure(
                    description: "\(isPrint ? "Print stock" : "Paper") '\(id)' is not present in the Vogel film pack.")
            }
        }
        return (kind, id)
    }

    /// Reads a movie's frame into the scene surface; the GPU's work runs ahead of the develop's.
    private func writeMovieFrameLocked(ctx: ff_context_t, _ frame: HostMovieFrame, width: Int,
                                       height: Int) throws -> ff_surface_t {
        if movieScene == nil || movieSize != (width, height) {
            if let surf = movieScene { ff_surface_destroy(ctx, surf) }
            movieScene = nil
            var surf: ff_surface_t?
            let st = ff_surface_create(ctx, UInt32(width), UInt32(height), FF_FMT_RGBA16_FLOAT,
                                       UInt32(FF_USAGE_SAMPLED.rawValue | FF_USAGE_STORAGE.rawValue
                                           | FF_USAGE_COPY_SRC.rawValue), &surf)
            guard st == FF_OK, let surf else {
                throw HostEngine.Failure(
                    description: "Vogel movie surface (\(width)x\(height)) allocation failed: \(Self.lastError(fallback: "status \(st.rawValue)"))")
            }
            movieScene = surf
            movieSize = (width, height)
        }
        let planes = frame.planes, reading = planes.reading
        var f = ff_movie_frame_t()
        func at(_ i: Int) -> UnsafeRawPointer? { i < planes.planes.count ? planes.planes[i] : nil }
        f.planes = (at(0), at(1), at(2))
        func row(_ i: Int) -> UInt32 { i < planes.planes.count ? UInt32(planes.rowBytes[i]) : 0 }
        f.row_stride_bytes = (row(0), row(1), row(2))
        (f.width, f.height) = (UInt32(planes.width), UInt32(planes.height))
        (f.chroma_width, f.chroma_height) = (UInt32(planes.chromaWidth), UInt32(planes.chromaHeight))
        f.bytes_per_sample = UInt32(planes.bytesPerSample)
        f.chroma_centred_x = planes.chromaCentred.x ? 1 : 0
        f.chroma_centred_y = planes.chromaCentred.y ? 1 : 0
        f.uv_x = (frame.u.x, frame.u.y, frame.u.z)
        f.uv_y = (frame.v.x, frame.v.y, frame.v.z)
        withUnsafeMutableBytes(of: &f.to_signal) { $0.copyBytes(from: planes.toSignal.withUnsafeBytes { Array($0) }) }
        withUnsafeMutableBytes(of: &f.to_linear) { $0.copyBytes(from: reading.toLinear.withUnsafeBytes { Array($0) }) }
        withUnsafeMutableBytes(of: &f.to_scene) { $0.copyBytes(from: reading.toScene.withUnsafeBytes { Array($0) }) }
        f.clip = reading.clips ? 1 : 0
        f.ootf_exponent = reading.ootfExponent
        (f.curve_first, f.curve_last) = (reading.first, reading.last)
        f.curve_entries = UInt32(reading.curve.count)
        let status = reading.curve.withUnsafeBufferPointer {
            f.curve = $0.baseAddress
            return ff_surface_write_movie_frame(ctx, &f, movieScene)
        }
        guard status == FF_OK, let movieScene else {
            throw HostEngine.Failure(
                description: "Vogel could not read the movie: \(Self.lastError(fallback: "status \(status.rawValue)"))")
        }
        return movieScene
    }

    /// The light in every half float.
    private static let halfLight: [Float] = (0..<65536).map { bits in
        let exponent = (bits >> 10) & 31, mantissa = Float(bits & 1023)
        let magnitude = exponent == 0 ? mantissa * 0x1p-24
            : (1 + mantissa / 1024) * Float(sign: .plus, exponent: exponent - 15, significand: 1)
        return bits & 0x8000 != 0 ? -magnitude : magnitude
    }

    /// The movie's frame as the light it was read into, for what is still metered on the CPU.
    private func readMovieSceneLocked(ctx: ff_context_t, width: Int, height: Int) throws -> [Float] {
        var halves = [UInt16](repeating: 0, count: width * height * 4)
        let status = halves.withUnsafeMutableBytes { raw in
            var dst = ff_host_buffer_view_t()
            dst.data = raw.baseAddress
            (dst.width, dst.height) = (UInt32(width), UInt32(height))
            dst.row_stride_bytes = UInt32(width * 8)
            dst.pixel_format = FF_FMT_RGBA16_FLOAT
            return ff_surface_readback_host(ctx, movieScene, &dst)
        }
        guard status == FF_OK else {
            throw HostEngine.Failure(
                description: "Vogel readback failed: \(Self.lastError(fallback: "status \(status.rawValue)"))")
        }
        return Self.halfLight.withUnsafeBufferPointer { light in halves.map { light[Int($0)] } }
    }

    /// Reads the 8-bit surface back into packed pixels of its format.
    private func readCodesLocked(ctx: ff_context_t, _ surface: ff_surface_t, width: Int, height: Int,
                                 into pixels: UnsafeMutableRawPointer) throws {
        var dst = ff_host_buffer_view_t()
        dst.data = pixels
        (dst.width, dst.height) = (UInt32(width), UInt32(height))
        dst.row_stride_bytes = UInt32(width * (outputFormat8 == FF_FMT_RGBA16_FLOAT ? 8 : 4))
        dst.pixel_format = outputFormat8
        dst.color_space = 2
        let status = ff_surface_readback_host(ctx, surface, &dst)
        guard status == FF_OK else {
            throw HostEngine.Failure(
                description: "Vogel readback failed: \(Self.lastError(fallback: "status \(status.rawValue)"))")
        }
    }

    /// `developNoFilm` for a movie's frame: the same exposure, balance, grade and shoulder, the last
    /// two as one table a channel.
    private func developMovieNoFilm(_ frame: HostMovieFrame, width: Int, height: Int,
                                    options: FotufilmEngine.Options, knee: Float?, tone: HostMovieTone?,
                                    into pixels: UnsafeMutableRawPointer) throws {
        let gain = exp2(Self.finite(options.exposureEV)), wb = options.sceneLightGains
        let matrix = HostVideoReading.matrix {
            ColorScience.linearRec2020ToDisplayP3($0 * SIMD3(wb.r, wb.g, wb.b) * gain)
        }
        let shoulder = knee ?? FilmSDRDelivery.boundedShoulderKnee
        let grade = options.grade, space = options.gradeSpace

        lock.lock()
        defer { lock.unlock() }
        try ensureReadyLocked()
        guard let ctx else { throw HostEngine.Failure(description: "Vogel context is unavailable.") }
        let scene = try writeMovieFrameLocked(ctx: ctx, frame, width: width, height: height)
        try showMovieLocked(ctx: ctx, scene, width: width, height: height, matrix: matrix,
                            key: "\(grade)|\(space)|\(tone?.key ?? "\(shoulder)")",
                            extended: tone?.extended ?? false, into: pixels) { light in
            let graded = grade.isNeutral ? light : grade.apply(light, in: space)
            if let tone { return tone.display(graded) }
            func code(_ light: Float) -> Float {
                min(1, ColorScience.linearToSrgb(ColorScience.displayShoulder(max(light, 0), knee: shoulder)))
            }
            return SIMD3(code(graded.x), code(graded.y), code(graded.z))
        }
    }

    /// `light` through `matrix` and `tone`, which takes grey light and is known by `key`, read back as
    /// 8-bit display codes or, `extended`, as linear half floats.
    private func showMovieLocked(ctx: ff_context_t, _ light: ff_surface_t, width: Int, height: Int,
                                 matrix: [Float], key: String, extended: Bool,
                                 into pixels: UnsafeMutableRawPointer,
                                 tone: (SIMD3<Float>) -> SIMD3<Float>) throws {
        let key = "\(key)|\(extended)"
        let peak: Float = 64
        if movieTable?.key != key {
            let entries = HostVideoReading.entries
            var table = [Float](repeating: 0, count: entries * 3)
            for i in 0..<entries {
                let t = Float(i) / Float(entries - 1)
                let shown = tone(SIMD3(repeating: t * t * peak))
                for c in 0..<3 { table[i * 3 + c] = shown[c] }
            }
            movieTable = (key, table)
        }
        let table = movieTable!.table
        let target = try ensureOutputSurface8Locked(ctx: ctx, width: width, height: height,
                                                    format: extended ? FF_FMT_RGBA16_FLOAT : FF_FMT_RGBA8_UNORM)
        let status = ff_surface_write_display(ctx, light, matrix, table, UInt32(table.count / 3), peak, target)
        guard status == FF_OK else {
            throw HostEngine.Failure(
                description: "Vogel could not show the movie: \(Self.lastError(fallback: "status \(status.rawValue)"))")
        }
        try readCodesLocked(ctx: ctx, target, width: width, height: height, into: pixels)
    }

    private func ensureMovieLightLocked(ctx: ff_context_t, width: Int, height: Int) throws -> ff_surface_t {
        if let movieLight, movieLightSize == (width, height) { return movieLight }
        if let movieLight { ff_surface_destroy(ctx, movieLight) }
        movieLight = nil
        var surf: ff_surface_t?
        let st = ff_surface_create(ctx, UInt32(width), UInt32(height), FF_FMT_RGBA16_FLOAT,
                                   UInt32(FF_USAGE_RENDER_TARGET.rawValue | FF_USAGE_SAMPLED.rawValue
                                       | FF_USAGE_STORAGE.rawValue | FF_USAGE_COPY_SRC.rawValue), &surf)
        guard st == FF_OK, let surf else {
            throw HostEngine.Failure(
                description: "Vogel movie surface (\(width)x\(height)) allocation failed: \(Self.lastError(fallback: "status \(st.rawValue)"))")
        }
        movieLight = surf
        movieLightSize = (width, height)
        return surf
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

    private func withOptionalFloatBuffer<R>(_ values: [Float]?, _ body: (UnsafePointer<Float>?) -> R) -> R {
        guard let values, !values.isEmpty else { return body(nil) }
        return values.withUnsafeBufferPointer { buf in
            body(buf.baseAddress)
        }
    }

    static func lastError(fallback: String) -> String {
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
        // Where the Linux and Android apps keep the engine's resources.
        if let configured = ProcessInfo.processInfo.environment["FOTUFILM_RESOURCES"],
           !configured.isEmpty {
            roots.append(URL(fileURLWithPath: configured, isDirectory: true))
        }
        if let r = Bundle.main.resourceURL { roots.append(r) }

        // Not on Linux: `Bundle(for:)` crashes in a library that carries Foundation inside it.
        #if canImport(Darwin)
        if let r = Bundle(for: VogelDeveloper.self).resourceURL { roots.append(r) }
        if let r = Bundle(for: HostEngine.self).resourceURL { roots.append(r) }

        // Walk up from the loaded image (dylib or test binary) to support SwiftPM and bundled apps.
        var info = Dl_info()
        if dladdr(unsafeBitCast(VogelDeveloper.self, to: UnsafeRawPointer.self), &info) != 0,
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
        #endif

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

    private static let requiredPrewarmShaderProbes: [String] = [
        "upstream_expose",
        "separable_blur_v16_mix",
        "hdr_histogram_reduce",
        "hdr_preview_composite",
        "fused_direct_view_frag",
        "display_pack_frag",
        "emulsion_deposit_dye",
        "print_expose_color",
        "scan_unmix_color_u16",
        "lens_pre_gate",
        "print_finishing_frag",
    ]

    private static func hasAllShaderProbes(in directory: URL, fm: FileManager) -> Bool {
        for name in requiredPrewarmShaderProbes {
            let file = "\(name).\(shaderExtension)"
            if !fm.fileExists(atPath: directory.appendingPathComponent(file).path) {
                return false
            }
        }
        return true
    }

    static func locateShaderDirectory() -> String? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["FOTUFILM_VOGEL_SHADERS"], !env.isEmpty {
            let probe = (env as NSString).appendingPathComponent("upstream_expose.\(shaderExtension)")
            return fm.fileExists(atPath: probe) ? env : nil
        }
        let relativeCandidates = [
            "vogel/shaders/\(shaderFolder)",
            "Resources/vogel/shaders/\(shaderFolder)",
            "film-engine/build/shaders/\(shaderFolder)",
            "build/engine/Resources/vogel/shaders/\(shaderFolder)",
        ]
        var partialFallback: String?
        for root in candidateSearchRoots() {
            for rel in relativeCandidates {
                let candidate = root.appendingPathComponent(rel, isDirectory: true)
                if hasAllShaderProbes(in: candidate, fm: fm) {
                    return candidate.path
                }
                if partialFallback == nil {
                    let probe = candidate.appendingPathComponent("upstream_expose.\(shaderExtension)").path
                    if fm.fileExists(atPath: probe) {
                        partialFallback = candidate.path
                    }
                }
            }
        }
        return partialFallback
    }

    static func locatePackPath() -> String? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["FOTUFILM_VOGEL_PACK"], !env.isEmpty {
            return fm.fileExists(atPath: env) ? env : nil
        }
        let relativeCandidates = [
            "vogel/full_catalog.ffpack",
            "Resources/vogel/full_catalog.ffpack",
            "film-engine/build/assets/full_catalog.ffpack",
            "build/engine/Resources/vogel/full_catalog.ffpack",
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

    /// Runs Vogel's GPU Lightroom-style 384-bin SDR+HDR float histogram directly on the GPU.
    func computeHdrHistogram(
        linearDisplayP3: [Float],
        width: Int,
        height: Int,
        targetHeadroomStops: Float,
        displayHeadroomStops: Float,
        hdrActive: Bool
    ) -> HostHdrHistogram? {
        guard width > 0, height > 0, linearDisplayP3.count >= width * height * 4 else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard (try? ensureReadyLocked()) != nil, let ctx else { return nil }
        var uploaded: ff_surface_t?
        let st: ff_status_t = linearDisplayP3.withUnsafeBytes { raw in
            var view = ff_host_buffer_view_t()
            view.data = UnsafeMutableRawPointer(mutating: raw.baseAddress)
            view.width = UInt32(width)
            view.height = UInt32(height)
            view.row_stride_bytes = UInt32(width * 16)
            view.pixel_format = FF_FMT_RGBA32_FLOAT
            view.color_space = 2
            return ff_surface_upload_host(ctx, &view, &uploaded)
        }
        guard st == FF_OK, let surf = uploaded else { return nil }
        defer { ff_surface_destroy(ctx, surf) }
        var hist = ff_hdr_histogram_t()
        let status = ff_hdr_compute_histogram(
            ctx, surf, FF_GAMUT_DISPLAY_P3,
            targetHeadroomStops, displayHeadroomStops,
            hdrActive ? 1 : 0, 1024, &hist)
        guard status == FF_OK else { return nil }
        func tupleToArray<T>(_ tuple: T, count: Int) -> [UInt32] {
            withUnsafeBytes(of: tuple) { raw in
                let ptr = raw.bindMemory(to: UInt32.self)
                return Array(ptr.prefix(count))
            }
        }
        let sdrClip = tupleToArray(hist.sdr_clip_rgb, count: 3)
        let shClip = tupleToArray(hist.shadow_clip_rgb, count: 3)
        let tgtClip = tupleToArray(hist.hdr_target_clip_rgb, count: 3)
        let dspClip = tupleToArray(hist.display_clip_rgb, count: 3)
        return HostHdrHistogram(
            red: tupleToArray(hist.red, count: 384),
            green: tupleToArray(hist.green, count: 384),
            blue: tupleToArray(hist.blue, count: 384),
            luma: tupleToArray(hist.luma, count: 384),
            cb: tupleToArray(hist.chroma_cb, count: 256),
            cr: tupleToArray(hist.chroma_cr, count: 256),
            oklabL: tupleToArray(hist.oklab_l, count: 256),
            oklabA: tupleToArray(hist.oklab_a, count: 256),
            oklabB: tupleToArray(hist.oklab_b, count: 256),
            validPixelCount: hist.valid_pixel_count,
            shadowClipRGB: (shClip[0], shClip[1], shClip[2]),
            sdrClipRGB: (sdrClip[0], sdrClip[1], sdrClip[2]),
            hdrTargetClipRGB: (tgtClip[0], tgtClip[1], tgtClip[2]),
            displayClipRGB: (dspClip[0], dspClip[1], dspClip[2]),
            hdrPixelCount: hist.hdr_pixel_count,
            peakLinear: hist.max_peak_linear,
            targetHeadroomStops: targetHeadroomStops,
            displayHeadroomStops: displayHeadroomStops,
            hdrActive: hdrActive
        )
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
