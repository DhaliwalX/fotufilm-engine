import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if FOTUFILM_VOGEL_ENABLED
import CFilmEngineVogel
#endif

/// What an edit asks of the Vogel engine: one reading of the film, the print and the lens, shared by the
/// app's developer and the plugin hosts.
enum VogelFilm {
    /// What Vogel prints an edit with where the edit itself leaves the print's tone alone.
    static func applyPrintToneDefaults(_ options: inout FotufilmEngine.Options,
                                       film: FilmStock) {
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

#if FOTUFILM_VOGEL_ENABLED
    /// The output medium a paper is rendered on for a stock, and the pack's name for its print stock or paper.
    static func medium(paper: PrintPaper, stock: FilmStock) -> (kind: ff_medium_kind_t, id: String?) {
        func paperColor(_ id: String) -> (ff_medium_kind_t, String?) {
            stock.isMonochrome ? (FF_MEDIUM_REFLECTION_PAPER_VC, "vc_bw_multigrade")
                : (FF_MEDIUM_REFLECTION_PAPER_COLOR, id)
        }
        switch paper {
        case .vision2383:     return (FF_MEDIUM_TRANSMISSION_PRINT, "vision2383")
        case .vision2393:     return (FF_MEDIUM_TRANSMISSION_PRINT, "vision2393")
        case .eternaCP:       return (FF_MEDIUM_TRANSMISSION_PRINT, "eterna-cp")
        case .eternaCP3521XD: return (FF_MEDIUM_TRANSMISSION_PRINT, "eterna-cp-3521xd")
        case .exr5386:        return (FF_MEDIUM_TRANSMISSION_PRINT, "exr-5386")
        case .agfaCP30:       return (FF_MEDIUM_TRANSMISSION_PRINT, "agfa-cp30")
        case .kodak2302:      return (FF_MEDIUM_TRANSMISSION_PRINT, "kodak-2302")
        case .ektacolorEdge:  return paperColor("ektacolor-edge")
        case .enduraPremier:  return paperColor("endura-premier")
        case .crystalArchive: return paperColor("crystal-archive")
        case .ilfochromeCPS1K: return (FF_MEDIUM_REFLECTION_PAPER_COLOR, "ilfochrome-cps-1k")
        case .ilfochromeCLM1K: return (FF_MEDIUM_REFLECTION_PAPER_COLOR, "ilfochrome-clm-1k")
        case .screen, .cineonLog: return (stock.isReversal ? FF_MEDIUM_DIRECT_VIEW : FF_MEDIUM_DIGITAL_OUTPUT, nil)
        case .labScan:        return (stock.isReversal ? FF_MEDIUM_DIRECT_VIEW : FF_MEDIUM_LAB_SCAN, nil)
        case .telecine:       return (stock.isReversal ? FF_MEDIUM_DIRECT_VIEW : FF_MEDIUM_TELECINE, nil)
        case .negative:       return (FF_MEDIUM_DIRECT_VIEW, nil)
        }
    }

    /// Whether the edit puts a filter, a diffusion, flare or a lens's own softness in front of the film.
    static func hasLens(_ options: FotufilmEngine.Options) -> Bool {
        !options.lensFilters.isEmpty || options.diffusionFilter != nil || finite(options.flareScale) > 0
            || options.lensSoftness != .none
    }

    /// The engine's description of one frame, everything but the caller's own stock and print names, session
    /// settings and camera sensor. `encode` is set where the target holds display codes, which stop at white.
    /// `measure` gives the frame's linear scene light, whole or reduced, and is called only where the print is
    /// timed on the scene; a reduced scene must come from a frame without an unexposed edge.
    static func describe(stock: FilmStock, paper: PrintPaper, options: FotufilmEngine.Options,
                         width: Int, height: Int, seed: UInt32, encode: Bool,
                         measure: () throws -> (scene: [Float], width: Int, height: Int)) rethrows
        -> ff_stream_desc_t {
        let stage = options.stage
        let medium = medium(paper: paper, stock: stock).kind
        let isCineonLog = (paper == .cineonLog)
        let printToneEligible = !isCineonLog && (
            medium == FF_MEDIUM_TRANSMISSION_PRINT
            || medium == FF_MEDIUM_REFLECTION_PAPER_COLOR
            || (medium == FF_MEDIUM_DIGITAL_OUTPUT && !stock.isReversal && !stock.isReflectionPrint)
        )
        // The print's own exposure rides what times this medium's print, as Halide carries it;
        // where Stage 1 print tone times the print it is a trim on the solved print instead.
        let options = printToneEligible && options.printToneMode != .off
            ? options.printTrimmed(for: stock) : options.printTimed(for: stock)
        let safeExposureEV = finite(options.exposureEV)
        let safeDevEV = finite(options.developmentEV)
        let developedStock: FilmStock = (abs(safeDevEV) > 1e-4)
            ? ((try? stock.pushed(stops: safeDevEV)) ?? stock)
            : stock
        let safeScreenEV = finite(options.screenExposureEV)
        let safeLights = (finite(options.printerLights.red, fallback: 25),
                          finite(options.printerLights.green, fallback: 25),
                          finite(options.printerLights.blue, fallback: 25))
        let safeBleach = finite(options.bleachBypass)
        let safeGrain = max(finite(options.grainScale, fallback: 1.0), 0)
        let safeHalation = max(finite(options.halationScale, fallback: 1.0), 0)
        let safeCoupler = max(finite(options.couplerScale, fallback: 1.0), 0)
        let safeFlare = max(finite(options.flareScale), 0)
        let safeCameraPreflash = min(max(finite(options.cameraPreflash), 0), 0.25)
        let safeHdrHeadroom = max(finite(options.sceneHeadroom, fallback: 1.0), 1.0)
        let safeHdrRange = min(max(finite(options.hdrRange, fallback: 1.0), 0), 1.0)
        let safeHdrRollOff = min(max(finite(options.hdrRollOff, fallback: 1.0), 0), 2.0)

        let emulsionGlowScale = min(max(finite(options.emulsionGlowScale, fallback: 1.0), 0), 2)
        let outputSoftnessScale = min(max(finite(options.outputSoftnessScale, fallback: 1.0), 0), 4)
        let lensOpticsPreset = UInt32(options.lensSoftness.rawValue)

        // Scene light & white balance relative to the stock's calibrated reference illuminant.
        var wb = sceneLightGains(for: stock, options: options)

        // Lens filter stack + optional diffusion glass transmittance & glare.
        let effectiveFilters = options.lensFilters.filters + (options.diffusionFilter.map { [$0.glass] } ?? [])
        let effectiveStack = LensFilterStack(
            effectiveFilters,
            compensation: options.lensFilters.compensation,
            lensFrontReflectance: options.lensFilters.lensFrontReflectance
        )

        // Compute physical pixel pitch from the camera aperture (frameShortEdgePixels), NOT the
        // border-expanded strip, so the overall input frame's physical mm dimensions increase
        // proportionally with any unexposed film border while keeping exact square pixels.
        let pxPerMM = max(finite(options.pixelsPerMM(width: width, height: height),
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
            let focal = finite(options.focalLengthMM ?? options.format.normalFocalLengthMM, fallback: 43.3)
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
                diffusionBloomStrength = min(max(finite(diff.scatteredShare), 0), 1)
                diffusionBloomSigmaPx = max(count > 0 ? (sumSigma / Float(count)) : 8.0, 0.5)
            }
            let absorbMult = max(finite(diff.directShare + diff.scatteredShare, fallback: 1.0), 0.1)
            wb = (wb.r * absorbMult, wb.g * absorbMult, wb.b * absorbMult)
        }
        let totalVeilingGlare = min(max(finite(effectiveStack.addedVeilingGlare) + safeFlare * 0.02, 0), 0.5)

        // Ageing (expiredYears) & long-exposure reciprocity failure (shutterSeconds) curve shifts/fog.
        let (curveShift, curveFog, expiredGrainMult) = curveShiftsAndFog(stock: developedStock, options: options)
        let safePrintCorrection: Float = isCineonLog ? 0.0 : min(max(finite(options.printCorrection), 0), 1)

        // Extended grain, mottle, and physical micro-emulsion controls (Vogel always runs the physical emulsion model).
        let mottleShareOverride: Float = options.grainMottleShare.map { min(max(finite($0), 0), 0.9) } ?? -1.0
        let mottleRatioOverride: Float = options.grainMottleSizeRatio.map { min(max(finite($0), 1), 8) } ?? 0.0
        let effGrainScale = safeGrain * expiredGrainMult
        let grainSizeScale = min(max(finite(options.filmGrain.size, fallback: 1.0), 0.25), 4.0)
        let grainSoftness = min(max(finite(options.filmGrain.softness, fallback: 1.0), 0.0), 3.0)
        let grainColourScale = min(max(finite(options.filmGrain.colour, fallback: 1.0), 0.0), 1.0)
        let grainLumaCorrOverride: Float = -1.0
        let grainLayerWeightsScale: (Float, Float, Float) = (
            max(finite(options.filmGrain.layers.x, fallback: 1.0), 0),
            max(finite(options.filmGrain.layers.y, fallback: 1.0), 0),
            max(finite(options.filmGrain.layers.z, fallback: 1.0), 0)
        )

        // Extended halation controls.
        let halationReturnRatio: Float = options.halationReturnRatio.map { min(max(finite($0), 0), 1) } ?? -1.0
        let halationSourceColour = min(max(finite(options.halationSourceColour), 0), 1)
        let halationHazeMM: Float = options.halationHazeMM.map { max(finite($0), 0) } ?? 0.0
        let halationRgbGain = halationRgbGain(stock: stock, spectrumGain: options.halationReturnGain)
        let antiHalationScale = min(max(finite(options.antiHalationScale, fallback: 1.0), 0), 4)
        let baseThicknessScale = min(max(finite(options.baseThicknessScale, fallback: 1.0), 0.25), 4)
        let pressurePlateRefl = min(max(finite(options.pressurePlateReflectance), 0), 1)

        // Extended DIR coupler & chromatic fringe controls.
        let couplerSelfScale = min(max(finite(options.couplerSelfScale, fallback: 1.0), 0), 3)
        let couplerReachScale: Float
        let couplerRgScale: Float
        let couplerGbScale: Float
        if let gaps = options.couplerGapReachScales, gaps.count >= 2 {
            couplerReachScale = 1.0
            couplerRgScale = min(max(finite(gaps[0], fallback: 1.0), 0), 3)
            couplerGbScale = min(max(finite(gaps[1], fallback: 1.0), 0), 3)
        } else {
            couplerReachScale = min(max(finite(options.couplerRangeScale, fallback: 1.0), 0), 3)
            couplerRgScale = 1.0
            couplerGbScale = 1.0
        }
        let fringeAmount = min(max(finite(options.chromaticFringeAmount ?? stock.chromaticFringeAmount), 0), 1)
        let fringeRadiusMM = max(finite(options.chromaticFringeRadiusMM ?? stock.chromaticFringeRadiusMM), 0)

        // Enlarger, optical printer, viewing illuminant, print preflash, print surface, print detail, negative viewing.
        let enlarged = Enlarger.illuminates(stock: stock, paper: paper)
        let callierBlend: Float = (options.enlarger == .condenser && enlarged) ? 1.0 : 0.0
        let activePrinter: PrinterProfile? = enlarged ? options.printer?.normalized : nil
        let enlargerKelvin: Float = activePrinter?.lampKelvin ?? 3200.0
        // A simulated printer's exposure, or without one the paper's own (`paperExposureEV`).
        let effPrintExposureEV: Float = safeScreenEV + (activePrinter?.exposureEV
            ?? options.resolvedPaperExposureEV(stock: stock, paper: paper))
        let effectiveCMY: (Float, Float, Float) = (medium == FF_MEDIUM_REFLECTION_PAPER_COLOR)
            ? (0.0, 0.0, 0.0)
            : (finite(options.screenCMY.x), finite(options.screenCMY.y), finite(options.screenCMY.z))
        var vcMagenta: Float = 0.0
        var vcYellow: Float = 0.0
        var printerEnabled: Int32 = 0
        var printerMagenta: Float = 0.4
        var printerYellow: Float = 0.5
        if let pr = activePrinter {
            if medium == FF_MEDIUM_REFLECTION_PAPER_COLOR {
                printerEnabled = 1
                printerMagenta = pr.magenta
                printerYellow = pr.yellow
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
            ? min(max(finite(options.printerPreflash), 0), 0.10) : 0.0
        // W11: Resolve print surface strictly on reflection sheets (clean elsewhere).
        let resolvedSurface = options.printSurface.resolved(for: stock, paper: paper)
        let viewingFlare: Float = resolvedSurface.surfaceReflectance
        let paperUseSubstrate: Int32 = (resolvedSurface != .clean) ? 1 : 0
        let shadowDetail = min(max(finite(options.shadowDetail), 0), 1)
        let highlightDetail = min(max(finite(options.highlightDetail), 0), 1)
        let labScanLook: Float = (paper == .labScan) ? min(max(finite(options.labScanLook, fallback: 1.0), 0), 1) : 1.0
        var labScanScale: (Float, Float, Float) = (1.0, 1.0, 1.0)
        var labScanShift: (Float, Float, Float) = (0.0, 0.0, 0.0)
        var effCurveShift = curveShift
        let negViewingMode: UInt32 = (paper == .negative)
            ? ((options.negativeViewing ?? .lightBox) == .scanner ? 2 : 1)
            : 0

        // W14: Highlights, shadows, saturation, and vibrance shape the scene BEFORE emulsion exposure
        // (matching Halide's creative_exposure), while ColorGrade acts post-print.
        var sceneHighlights = min(max(finite(options.highlights), -1.0), 1.0)
        var sceneShadows = min(max(finite(options.shadows), -1.0), 1.0)
        let sceneSatOffset = min(max(finite(options.saturation - 1.0), -1.0), 1.0)
        let sceneVibrance = min(max(finite(options.vibrance), -1.0), 1.0)
        var sceneToneKey: Float = 0.0
        var effExposureEV: Float = safeExposureEV

        let digitalStyle: UInt32 = digitalReferenceStyle(paper: paper, style: options.digitalReference)
        let safeScreenGrade = finite(options.screenGrade, fallback: 2.0)
        let digitalPaperGrade: Float = (digitalStyle == UInt32(FF_DIGITAL_STYLE_LEGACY.rawValue))
            ? max(0.25, safeScreenGrade / 2.0)
            : min(max(safeScreenGrade, 0.0), 5.0)
        let isAutoLevels = (digitalStyle == UInt32(FF_DIGITAL_STYLE_AUTO_LEVELS.rawValue))

        let digitalBaseRead: Float = {
            guard paper == .screen, !stock.isReversal, !stock.isReflectionPrint else { return 0.0 }
            if stock.isMonochrome {
                let dMin = stock.curves.map(\.dMin).reduce(0, +) / Float(max(stock.curves.count, 1))
                let mid = stock.curves.map { $0.density(logExposure: 0) }.reduce(0, +) / Float(max(stock.curves.count, 1))
                return max(mid - dMin, 0.05)
            }
            guard stock.curves.count >= 2 else { return 0.0 }
            return max(stock.curves[1].density(logExposure: 0) - stock.curves[1].dMin, 0.05)
        }()
        let receiverBandsNm: (Float, Float, Float) = {
            guard paper == .screen, !stock.isReversal, !stock.isMonochrome else { return (0, 0, 0) }
            let clamped = options.receiverBands.clamped
            guard clamped != .paper else { return (0, 0, 0) }
            return (clamped.red, clamped.green, clamped.blue)
        }()
        // 8-bit SDR targets (`encode == true`) cannot represent values > 1.0, so never run
        // extended-linear HDR delivery into `FF_TRANSFER_SRGB` (which would hard-clamp at 1.0).
        let printHDRActive = !encode && !isCineonLog && options.printHDREnabled && paper.supportsPrintHDR
        let requestedIntent: UInt32 = (encode && options.deliveryIntent == .hdr)
            ? UInt32(FF_DELIVERY_SDR_BOUNDED.rawValue)
            : options.deliveryIntent.rawValue
        let deliveryIntent: UInt32 = isCineonLog
            ? UInt32(FF_DELIVERY_LEGACY.rawValue)
            : (printHDRActive ? UInt32(FF_DELIVERY_HDR.rawValue) : requestedIntent)
        let deliveryLimitGamut: UInt32 = options.deliveryLimitGamut.rawValue
        let printHDRHeadroomStops: Float = printHDRActive
            ? min(max(finite(options.printHDRHeadroom, fallback: 3.0), 0.5), 4.0) : 0.0
        let printHDRShoulder: Float = min(max(finite(options.printHDRShoulder, fallback: 0.5), 0.0), 1.0)
        let printHDRSpecularExpand: Float = min(max(finite(options.printHDRSpecularExpansion, fallback: 0.0), -1.0), 2.0)
        let printHDRHighlightChroma: Float = min(max(finite(options.printHDRHighlightChroma, fallback: 0.65), 0.0), 1.0)
        let isSDRBounded = (deliveryIntent == UInt32(FF_DELIVERY_SDR_BOUNDED.rawValue))
        let displayShoulderKnee: Float = (encode && !isSDRBounded && !printHDRActive && paper.supportsHDRDelivery(for: stock))
            ? FilmSDRDelivery.transparencyShoulderKnee : 0.0
        let printToneMode: UInt32 = printToneEligible
            ? options.printToneMode.rawValue : UInt32(FF_PRINT_TONE_OFF.rawValue)
        let printToneMidtoneBias: Float = min(max(finite(options.printToneMidtoneBiasEV), -2.0), 2.0)
        let printToneShoulderProtect: Float = min(max(finite(options.printToneShoulderProtect, fallback: 1.0), 0.0), 1.0)
        let printToneShadowOpen: Float = min(max(finite(options.printToneShadowOpen, fallback: 1.0), 0.0), 1.0)
        let printToneBpcMode: Int32 = options.printToneBPCMode.rawValue
        // Timing authority: when Stage 1 print tone is active, drop static printer timing and carry only
        // explicit user trim (printUserTrimEV + manual screenExposureEV + manual Paper Exposure slider).
        let isPrintToneActive = (printToneMode != UInt32(FF_PRINT_TONE_OFF.rawValue))
        let paperLightEV: Float = activePrinter?.exposureEV
            ?? options.resolvedPaperExposureEV(stock: stock, paper: paper)
        let printerTrimEV: Float = (isPrintToneActive && enlarged)
            ? ((paper.isPositivePaper ? 1.0 : -1.0) * paperLightEV) : 0.0
        let printUserTrimEV: Float = min(max(
            finite(options.printUserTrimEV) + (isPrintToneActive ? (safeScreenEV + printerTrimEV) : 0.0),
            -6.0), 6.0)
        let (meterRectPx, meterRectExplicit) = resolvedMeterRectPx(
            options: options, width: width, height: height)

        var digitalAutoShift: (Float, Float, Float) = (0.0, 0.0, 0.0)
        var digitalHasExternalAuto: Int32 = 0

        let wantsLabScanMeter = (paper == .labScan && !stock.isReversal && !stock.isReflectionPrint)
        let wantsAutoLevelsMeter = (paper == .screen && options.digitalReference == .autoLevels
                                    && !isPrintToneActive
                                    && !stock.isReversal && !stock.isReflectionPrint)
        if stage == .print, wantsLabScanMeter {
            // The negative is already developed: the scan's own controls ride the print, and no scene sets it up.
            let setup = LabScanTiming.setup(
                for: developedStock, sceneHighlightStops: nil, sceneMedianStops: nil, exposureEV: safeExposureEV,
                scanExposure: safeScreenEV, keys: options.screenCMY, reexposesFilm: false)
            labScanScale = (setup.scale.x, setup.scale.y, setup.scale.z)
            labScanShift = (setup.print.x, setup.print.y, setup.print.z)
        } else if stage == .print, wantsAutoLevelsMeter {
            // Auto Levels exposed the negative to put the stop it prints mid-grey on the film's own, so the
            // frame's white lies one distance over it whatever the scene was.
            if DigitalReferenceStyle.AutoLevelsRule.placesFilm(stock) {
                let shift = DigitalReferenceStyle.autoLevels.receiverLevels(
                    for: developedStock,
                    sceneHighlightStops: DigitalReferenceStyle.AutoLevelsRule.printWhiteOverGrey).shift
                digitalAutoShift = (shift, shift, shift)
            }
            digitalHasExternalAuto = 1
        } else if stage == .full || stage == .negative, wantsLabScanMeter || wantsAutoLevelsMeter {
            var measuredScene: AutoAdjustment.SceneStops? = nil
            var measuredChMedians: SIMD3<Float>? = nil
            let needMeasure = (options.sceneHighlightStops == nil)
                || (options.sceneToneStops == nil)
                || (wantsAutoLevelsMeter && !stock.isMonochrome && options.sceneChannelMedians == nil)
            if needMeasure {
                let (scene, width, height) = try measure()
                let mLeft = options.unexposedEdge?.margins.left ?? 0
                let mRight = options.unexposedEdge?.margins.right ?? 0
                let mTop = options.unexposedEdge?.margins.top ?? 0
                let mBottom = options.unexposedEdge?.margins.bottom ?? 0
                let hasInnerCrop = (mLeft > 0 || mRight > 0 || mTop > 0 || mBottom > 0)
                    && (mLeft + mRight < width) && (mTop + mBottom < height)
                let meterW = hasInnerCrop ? (width - mLeft - mRight) : width
                let meterH = hasInnerCrop ? (height - mTop - mBottom) : height
                var tb = ToneBaseMeasurement(
                    frameWidth: meterW, frameHeight: meterH,
                    balance: SIMD3(wb.r, wb.g, wb.b),
                    exposureGain: exp2(safeExposureEV),
                    metersColour: wantsAutoLevelsMeter && DigitalReferenceStyle.AutoLevelsRule.metersColour(stock))
                if hasInnerCrop {
                    var inner = [Float](repeating: 0, count: meterW * meterH * 4)
                    for y in 0..<meterH {
                        let srcRow = ((y + mTop) * width + mLeft) * 4
                        let dstRow = y * meterW * 4
                        inner.replaceSubrange(dstRow..<(dstRow + meterW * 4),
                                              with: scene[srcRow..<(srcRow + meterW * 4)])
                    }
                    inner.withUnsafeBufferPointer { rows in
                        if let base = rows.baseAddress {
                            tb.add(linearRGBA: base, rows: 0..<meterH)
                        }
                    }
                } else {
                    scene.withUnsafeBufferPointer { rows in
                        if let base = rows.baseAddress {
                            tb.add(linearRGBA: base, rows: 0..<height)
                        }
                    }
                }
                measuredScene = AutoAdjustment.SceneStops(regionStops: tb.regionStops())
                measuredChMedians = tb.channelMedians()
            }

            if wantsLabScanMeter {
                let toneStops: AutoAdjustment.SceneStops? = options.sceneToneStops.map {
                    AutoAdjustment.SceneStops(median: $0.x, bright: $0.z, dark: $0.y)
                } ?? measuredScene
                let effHighlight: Float? = options.sceneHighlightStops ?? toneStops.map(LabScanTiming.highlight)
                let effMedian: Float? = toneStops?.median
                let setup = LabScanTiming.setup(
                    for: developedStock,
                    sceneHighlightStops: effHighlight,
                    sceneMedianStops: effMedian,
                    exposureEV: safeExposureEV,
                    scanExposure: stage == .full ? safeScreenEV : 0,  // a split negative leaves these to its print
                    keys: stage == .full ? options.screenCMY : .zero,
                    reexposesFilm: true)
                labScanScale = (setup.scale.x, setup.scale.y, setup.scale.z)
                labScanShift = (setup.print.x, setup.print.y, setup.print.z)
                effCurveShift = (
                    curveShift.0 - (setup.shift + setup.keys.x),
                    curveShift.1 - (setup.shift + setup.keys.y),
                    curveShift.2 - (setup.shift + setup.keys.z)
                )
                if effHighlight != nil, let tone = toneStops {
                    let dodge = LabScanTiming.dodge(
                        tone,
                        strength: finite(options.labScanDodging, fallback: 1.0))
                    let shLift = min(dodge.lift, max(1.0 - sceneShadows, 0.0))
                    sceneHighlights = max(sceneHighlights - dodge.hold, -1.0)
                    sceneShadows = min(sceneShadows + shLift, 1.0)
                    sceneToneKey = dodge.key
                }
            } else if wantsAutoLevelsMeter {
                let rule = DigitalReferenceStyle.AutoLevelsRule.self
                let toneStops: AutoAdjustment.SceneStops? = options.sceneToneStops.map {
                    AutoAdjustment.SceneStops(median: $0.x, bright: $0.z, dark: $0.y)
                } ?? measuredScene
                let white: Float? = options.sceneHighlightStops ?? toneStops.map { sc in
                    let clamped = min(max(sc.bright, sc.median + rule.whiteSpan.lowerBound),
                                      sc.median + rule.whiteSpan.upperBound)
                    return max(clamped, safeExposureEV + rule.printWhiteOverGrey - rule.liftLimit)
                }
                if let w = white, w.isFinite {
                    let toneKey = w - rule.printWhiteOverGrey
                    let boost = rule.placesFilm(stock) ? (safeExposureEV - toneKey) : 0.0
                    effExposureEV = safeExposureEV + boost
                    let lv = DigitalReferenceStyle.autoLevels.receiverLevels(
                        for: developedStock, sceneHighlightStops: w + boost, exposureEV: safeExposureEV)
                    var autoCol = SIMD3<Float>.zero
                    if rule.metersColour(developedStock), let meds = options.sceneChannelMedians ?? measuredChMedians,
                       meds.x.isFinite, meds.y.isFinite, meds.z.isFinite {
                        let boostedMeds = meds + SIMD3(repeating: boost)
                        let green = boostedMeds.y - safeExposureEV
                        func colShift(_ ch: Int, _ med: Float) -> Float {
                            let cast = min(max(med - safeExposureEV - green, -rule.colourReach), rule.colourReach)
                            let r0 = DigitalReferenceStyle.autoLevelsColourRead(for: developedStock, channel: ch, stops: green) ?? 0
                            let r1 = DigitalReferenceStyle.autoLevelsColourRead(for: developedStock, channel: ch, stops: green + cast) ?? 0
                            return r0 - r1
                        }
                        autoCol = rule.colourShare * SIMD3(colShift(0, boostedMeds.x), 0, colShift(2, boostedMeds.z))
                    }
                    digitalAutoShift = (lv.shift + autoCol.x, lv.shift + autoCol.y, lv.shift + autoCol.z)
                    digitalHasExternalAuto = 1
                    sceneToneKey = toneKey + boost
                    if let sc = toneStops, rule.placesFilm(stock) {
                        func compAmount(overflow: Float, room: Float) -> Float {
                            guard overflow > 0 else { return 0 }
                            let t = min((room + overflow) / 6.0, 1.0)
                            return min(overflow / (3.0 * t * t * (3.0 - 2.0 * t)), 1.0)
                        }
                        let hold = compAmount(overflow: sc.bright - w, room: rule.printWhiteOverGrey)
                        let lift = rule.shadowLiftShare * compAmount(
                            overflow: w - rule.printRange - sc.dark,
                            room: rule.printRange - rule.printWhiteOverGrey)
                        let shLift = min(lift, max(1.0 - sceneShadows, 0.0))
                        sceneHighlights = max(sceneHighlights - hold, -1.0)
                        sceneShadows = min(sceneShadows + shLift, 1.0)
                    }
                }
            }
        }

        let packedGrade = packedColorGrade(options.grade, space: options.gradeSpace)
        let enableGrade: Int32 = isCineonLog ? 0 : (packedGrade.mode != 0 ? 1 : 0)
        let displayGamut: ff_display_gamut_t = isCineonLog ? FF_GAMUT_REC2020 : FF_GAMUT_DISPLAY_P3
        let transfer: ff_display_transfer_t = (encode && !isCineonLog) ? FF_TRANSFER_SRGB : FF_TRANSFER_LINEAR

        var film = ff_stream_desc_t()
        ff_stream_desc_init_default(&film)
        film.medium = medium
        film.exposure_ev = effExposureEV
        film.push_pull_stops = safeDevEV
        film.print_exposure_ev = isPrintToneActive ? 0.0 : effPrintExposureEV
        film.printer_lights_rgb = safeLights
        film.dichroic_cmy = effectiveCMY
        film.digital_paper_grade = digitalPaperGrade
        film.digital_reference_style = digitalStyle
        film.enable_mtf = 1
        film.emulsion_glow_scale = emulsionGlowScale
        film.output_softness_scale = outputSoftnessScale
        film.enable_halation = safeHalation > 0 ? 1 : 0
        film.enable_dir = safeCoupler > 0 ? 1 : 0
        film.enable_grain = effGrainScale > 0 ? 1 : 0
        film.bleach_bypass = safeBleach
        film.ring_depth = 2
        film.base_frame_seed = seed
        // W3: Host computes per-frame seed from options.seed + pace.frameIndex; keep engine
        // from advancing its internal counter so paused frames never reshuffle grain on edits.
        film.freeze_grain = 1
        film.enable_temporal_stats = (isAutoLevels && digitalHasExternalAuto == 0 && !isCineonLog) ? 1 : 0
        film.apply_ema_auto_exposure = (isAutoLevels && stock.isReversal && !isCineonLog) ? 1 : 0
        film.display_gamut = displayGamut
        film.display_transfer = transfer
        film.gate_width_mm = gateWidthMM
        film.gate_height_mm = gateHeightMM
        film.wb_gains = (wb.r, wb.g, wb.b)
        film.grain_scale = effGrainScale
        film.halation_scale = safeHalation
        film.dir_scale = safeCoupler
        film.camera_preflash = safeCameraPreflash
        film.hdr_headroom = safeHdrHeadroom
        film.hdr_range = safeHdrRange
        film.hdr_rolloff = safeHdrRollOff
        film.grain_mottle_share_override = mottleShareOverride
        film.grain_mottle_ratio_override = mottleRatioOverride
        film.grain_size_scale = grainSizeScale
        film.grain_luma_corr_override = grainLumaCorrOverride
        film.grain_layer_weights_scale = grainLayerWeightsScale
        film.grain_softness = grainSoftness
        film.grain_colour_scale = grainColourScale
        film.halation_return_ratio = halationReturnRatio
        film.halation_source_colour = halationSourceColour
        film.halation_haze_mm = halationHazeMM
        film.halation_rgb_gain = halationRgbGain
        film.anti_halation_scale = antiHalationScale
        film.base_thickness_scale = baseThicknessScale
        let support = options.format.vogelSupportOverrides(for: stock)
        film.base_thickness_um_override = support.thicknessUM
        film.base_refractive_index_override = support.refractiveIndex
        film.base_support_mode = support.supportMode
        film.pressure_plate_reflectance = pressurePlateRefl
        film.coupler_self_scale = couplerSelfScale
        film.coupler_reach_scale = couplerReachScale
        film.coupler_rg_scale = couplerRgScale
        film.coupler_gb_scale = couplerGbScale
        film.chromatic_fringe_amount = fringeAmount
        film.chromatic_fringe_radius_mm = fringeRadiusMM
        film.curve_logh_shift = effCurveShift
        film.curve_fog_d = curveFog
        film.print_correction = safePrintCorrection
        film.callier_blend = callierBlend
        film.enlarger_kelvin = enlargerKelvin
        film.print_viewing_kelvin = printViewingKelvin
        film.print_preflash = printPreflash
        film.viewing_flare = viewingFlare
        film.printer_profile_enabled = printerEnabled
        film.printer_magenta = printerMagenta
        film.printer_yellow = printerYellow
        film.paper_use_substrate = paperUseSubstrate
        film.lab_scan_look = labScanLook
        film.lab_scan_scale = labScanScale
        film.lab_scan_shift = labScanShift
        film.scene_tone_key = sceneToneKey
        film.digital_base_read = digitalBaseRead
        film.digital_auto_shift = digitalAutoShift
        film.digital_has_external_auto = digitalHasExternalAuto
        film.receiver_bands_nm = receiverBandsNm
        film.display_shoulder_knee = displayShoulderKnee
        film.shadow_detail = shadowDetail
        film.highlight_detail = highlightDetail
        film.negative_viewing_mode = negViewingMode
        film.enable_output_grade = enableGrade
        film.grade_exposure_ev = 0.0
        film.grade_contrast = 0.0
        film.grade_highlights = 0.0
        film.grade_shadows = 0.0
        film.grade_saturation = 0.0
        film.grade_vibrance = 0.0
        film.grade_mode = packedGrade.mode
        film.grade_lift_rgb = packedGrade.lift
        film.grade_gamma_rgb = packedGrade.gamma
        film.grade_gain_rgb = packedGrade.gain
        film.scene_highlights = sceneHighlights
        film.scene_shadows = sceneShadows
        film.scene_saturation_offset = sceneSatOffset
        film.scene_vibrance = sceneVibrance
        film.gate_rect_px = gateRectPx
        film.gate_radius_px = gateRadiusPx
        film.gate_corner_px = gateCornerPx
        film.carrier_rect_px = carrierRectPx
        film.carrier_corner_px = carrierCornerPx
        film.carrier_shadow_radius_px = carrierShadowPx
        film.carrier_filing_depth_px = carrierFilingPx
        film.carrier_filing_cell_px = carrierCellPx
        film.print_tone_mode = printToneMode
        film.print_tone_midtone_bias_ev = printToneMidtoneBias
        film.print_tone_shoulder_protect = printToneShoulderProtect
        film.print_tone_shadow_open = printToneShadowOpen
        film.print_tone_bpc_mode = printToneBpcMode
        film.print_user_trim_ev = printUserTrimEV
        film.meter_rect_px = meterRectPx
        film.meter_rect_explicit = meterRectExplicit
        film.delivery_intent = deliveryIntent
        film.delivery_limit_gamut = deliveryLimitGamut
        film.print_hdr_headroom_stops = printHDRHeadroomStops
        film.print_hdr_shoulder = printHDRShoulder
        film.print_hdr_specular_expand = printHDRSpecularExpand
        film.print_hdr_highlight_chroma = printHDRHighlightChroma
        film.vc_magenta = vcMagenta
        film.vc_yellow = vcYellow
        film.pipeline_stage = ff_pipeline_stage_t(rawValue: UInt32(stage.ordinal))
        film.texture_stages = UInt32(options.textureStages.rawValue)
        // `NegativeInterchange` counts the clear film's density, which the engine's own film leaves out.
        if let record = developedStock.curves.first {
            let base = (0..<3).map { finite((developedStock.curves.count > $0 ? developedStock.curves[$0] : record).dMin) }
            film.interchange_base_d = (base[0], base[1], base[2])
        }
        film.lens_optics_preset = lensOpticsPreset
        film.lens_veiling_glare = totalVeilingGlare
        film.lens_bloom_strength = diffusionBloomStrength
        film.lens_bloom_sigma_px = diffusionBloomSigmaPx
        if !effectiveStack.isEmpty {
            film.lens_use_custom_filter = 1
            // Diffusion glass on its own is not metered for.
            film.lens_filter_metering = options.lensFilters.isEmpty ? 0 : effectiveStack.compensation.vogelMetering
            let trans = effectiveStack.transmittance
            withUnsafeMutableBytes(of: &film.lens_custom_filter_trans) { raw in
                let bands = raw.bindMemory(to: Float.self)
                for i in 0..<min(trans.count, bands.count) {
                    bands[i] = min(max(finite(trans[i], fallback: 1.0), 0), 1)
                }
            }
        }
        return film
    }

    /// What of a frame's description a stream session takes at prepare: a change in it asks for a new prepare.
    static func prepareKey(_ film: ff_stream_desc_t, stockID: String, printID: String?) -> String {
        "\(stockID)|\(film.medium.rawValue)|\(printID ?? "")|\(film.push_pull_stops)|"
            + "\(film.display_transfer.rawValue)|\(film.digital_reference_style)|\(film.callier_blend)|"
            + "\(film.enlarger_kelvin)|\(film.print_viewing_kelvin)|\(film.negative_viewing_mode)|"
            + "\(film.curve_logh_shift.0),\(film.curve_logh_shift.1),\(film.curve_logh_shift.2)|"
            + "\(film.curve_fog_d.0),\(film.curve_fog_d.1),\(film.curve_fog_d.2)|\(film.print_correction)|"
            + "\(film.printer_profile_enabled),\(film.printer_magenta),\(film.printer_yellow)|"
            + "\(film.paper_use_substrate),\(film.viewing_flare)|"
            + "\(film.lab_scan_look),\(film.lab_scan_scale.0),\(film.lab_scan_scale.1),\(film.lab_scan_scale.2)|"
            + "\(film.receiver_bands_nm.0),\(film.receiver_bands_nm.1),\(film.receiver_bands_nm.2)|"
            + "\(film.vc_magenta),\(film.vc_yellow)|"
            + "\(film.print_tone_mode),\(film.delivery_intent),\(film.delivery_limit_gamut),\(film.print_hdr_headroom_stops)|"
            + "\(film.output_softness_scale > 0),\(film.pipeline_stage.rawValue)"
            + lensFilterKey(film)
    }

    private static func lensFilterKey(_ film: ff_stream_desc_t) -> String {
        guard film.lens_use_custom_filter != 0 else { return "" }
        return withUnsafeBytes(of: film.lens_custom_filter_trans) {
            "|\(film.lens_filter_metering),\(Array($0.bindMemory(to: Float.self)))"
        }
    }

    static func finite(_ value: Float, fallback: Float = 0) -> Float {
        value.isFinite ? value : fallback
    }

    static func xyzToLinearRec2020(_ xy: SIMD2<Float>) -> SIMD3<Float> {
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
    static func sceneLightGains(for stock: FilmStock,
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
    static func halationRgbGain(stock: FilmStock,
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
    static func curveShiftsAndFog(stock: FilmStock,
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
    static func packedColorGrade(_ grade: ColorGrade, space: ColorGrade.Space)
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

    static func digitalReferenceStyle(paper: PrintPaper, style: DigitalReferenceStyle) -> UInt32 {
        switch paper {
        case .screen:
            switch style {
            case .referenceExposure: return UInt32(FF_DIGITAL_STYLE_REFERENCE_EXPOSURE.rawValue)
            case .gradedPrint:       return UInt32(FF_DIGITAL_STYLE_GRADED_PRINT.rawValue)
            case .autoLevels:        return UInt32(FF_DIGITAL_STYLE_AUTO_LEVELS.rawValue)
            }
        case .cineonLog:
            return UInt32(FF_DIGITAL_STYLE_CINEON_LOG.rawValue)
        case .labScan, .telecine:
            return UInt32(FF_DIGITAL_STYLE_LEGACY.rawValue)
        default:
            return UInt32(FF_DIGITAL_STYLE_LEGACY.rawValue)
        }
    }

    /// Resolves `options.meterRegion` (normalized `[x, y, w, h]` inside the framed picture, excluding
    /// any `unexposedEdge` border margins) or falls back to explicit pixel `options.meterRectPx`.
    static func resolvedMeterRectPx(options: FotufilmEngine.Options,
                                    width: Int,
                                    height: Int)
        -> ((Float, Float, Float, Float), Int32)
    {
        if let r = options.meterRegion,
           r.x.isFinite, r.y.isFinite, r.z.isFinite, r.w.isFinite,
           r.z >= 0.01, r.w >= 0.01 {
            let mLeft = options.unexposedEdge?.margins.left ?? 0
            let mRight = options.unexposedEdge?.margins.right ?? 0
            let mTop = options.unexposedEdge?.margins.top ?? 0
            let mBottom = options.unexposedEdge?.margins.bottom ?? 0
            let hasInner = (mLeft > 0 || mRight > 0 || mTop > 0 || mBottom > 0)
                && (mLeft + mRight < width) && (mTop + mBottom < height)
            let baseX = Float(hasInner ? mLeft : 0)
            let baseY = Float(hasInner ? mTop : 0)
            let spanW = Float(max(hasInner ? (width - mLeft - mRight) : width, 1))
            let spanH = Float(max(hasInner ? (height - mTop - mBottom) : height, 1))
            let nx = min(max(r.x, 0), 1)
            let ny = min(max(r.y, 0), 1)
            let nw = min(max(r.z, 0.01), 1 - nx)
            let nh = min(max(r.w, 0.01), 1 - ny)
            return ((baseX + nx * spanW, baseY + ny * spanH, nw * spanW, nh * spanH),
                    options.meterRectExplicit ? 1 : 0)
        }
        let px = (
            finite(options.meterRectPx.x), finite(options.meterRectPx.y),
            finite(options.meterRectPx.z), finite(options.meterRectPx.w)
        )
        let hasPx = px.2 > 1.0 && px.3 > 1.0
        return (px, (hasPx && options.meterRectExplicit) ? 1 : 0)
    }
#endif
}

#if FOTUFILM_VOGEL_ENABLED
extension LensFilterCompensation {
    /// The same rule as `ff_lens_filter_metering_t` names it.
    var vogelMetering: UInt32 {
        switch self {
        case .none: return FF_FILTER_METERING_NONE.rawValue
        case .throughTheLens: return FF_FILTER_METERING_THROUGH_THE_LENS.rawValue
        case .filmSpeed: return FF_FILTER_METERING_FILM_SPEED.rawValue
        }
    }
}
#endif
