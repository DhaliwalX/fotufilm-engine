import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// Prepares a complete, single-source Vogel GPU scanner & print descriptor plan for the browser's
/// WebGPU renderer (`web/src/vogel-webgpu-developer.js`), matching `HostDeveloper+Vogel.swift:printScan`
/// with zero duplicated negative-reading or receiver math in JS.
public struct WebNegativeVogelRequest: Decodable {
    public let profile: WebProfileRequest
    /// Optional 3-element analytical net density returned by `vogel_scanner_unmix_point` for
    /// `spectralUnmix.neutral`, so the builder computes the exact curve-based exposure shift and
    /// 3x65 balance LUT on Vogel's nonlinear unmixed neutral.
    public let unmixedNeutral: [Float]?
    /// Optional 3-element analytical net density returned by `vogel_scanner_unmix_point` for
    /// `spectralUnmix.shadowNeutral`, enabling exact nonlinear 2-point crossover slope solving.
    public let unmixedShadowNeutral: [Float]?

    private enum ExtraKeys: String, CodingKey { case unmixedNeutral, unmixedShadowNeutral }

    public init(from decoder: Decoder) throws {
        profile = try WebProfileRequest(from: decoder)
        let extra = try decoder.container(keyedBy: ExtraKeys.self)
        unmixedNeutral = try extra.decodeIfPresent([Float].self, forKey: .unmixedNeutral)
        unmixedShadowNeutral = try extra.decodeIfPresent([Float].self, forKey: .unmixedShadowNeutral)
    }

    public struct Plan: Encodable {
        public let paper: String
        public let isMonochrome: Bool
        public let isCineonLog: Bool

        // Scanner calibration
        public let border: [Float]
        public let flare: [Float]
        public let gains: [Float]
        public let dyePeaks: [Float]
        public let minSample: [Float]
        public let maxSample: [Float]
        public let opaqueDensity: Float
        public let balanceMaxD: Float
        public let useNonlinearSpectral: Bool
        public let separation: Float
        public let unmixDensityScale: Float
        public let chromaDenoise: Float
        public let lumaDenoise: Float
        public let denoiseDetail: Float
        public let denoiseSize: Float
        public let customResponse: [Float]?
        public let customUnmix: [Float]?
        public let balanceLut: [Float]?
        public let neutral: [Float]?
        public let shadowNeutral: [Float]?
        public let diagnostics: ApproximateNegativeScan.Diagnostics?

        // Print / receiver stage
        public let printExposureEV: Float
        public let dichroicCMY: [Float]
        public let printerLights: [Float]
        public let printCorrection: Float
        public let printerProfileEnabled: Bool
        public let printerMagenta: Float
        public let printerYellow: Float
        public let vcMagenta: Float
        public let vcYellow: Float
        public let enlargerKelvin: Float
        public let callierBlend: Float
        public let printViewingKelvin: Float
        public let printPreflash: Float
        public let viewingFlare: Float
        public let paperUseSubstrate: Bool
        public let shadowDetail: Float
        public let highlightDetail: Float
        public let negativeViewingMode: UInt32
        public let digitalReferenceStyle: UInt32
        public let digitalPaperGrade: Float
        public let labScanLook: Float
        public let labScanScale: [Float]
        public let labScanShift: [Float]
        public let digitalBaseRead: Float
        public let receiverBandsNm: [Float]
        public let digitalAutoShift: [Float]
        public let digitalHasExternalAuto: Bool

        // PrintFinish gains resolved for fallback media (live tone/chroma sliders come from controls).
        public let printFinishGains: [Float]

        // Stage 1 Lab-Grade Digital Reference v2 + Stage 2 SDRBounded / HDR delivery authority
        public let printToneMode: UInt32
        public let deliveryIntent: UInt32
        public let printUserTrimEV: Float
        public let printHDREnabled: Bool
        public let printHDRHeadroom: Float
        public let printHDRShoulder: Float
        public let printHDRSpecularExpansion: Float
        public let printHDRHighlightChroma: Float
        public let printHDRSDRRollOff: Float
        public let printHDRSDRTrimEV: Float

        // Fast-path data enabling the browser to rebake densityWindow / tone curves and live
        // exposure trim in JS (<0.02 ms) without re-invoking WASI Swift during slider drags.
        public struct DensityWindowBase: Encodable {
            public let targetBlack: Float
            public let targetWhite: Float
            public let topG: Float
            public let topC: [Float]
            public let baseBalanceLut: [Float]
            public let baseDEq: [Float]
            public let gToC: [Float]
            public let fallbackWhite: Float
        }
        public let useLabDigitalRefV2: Bool
        public let autoPrintToneMode: UInt32
        public let densityWindowBase: DensityWindowBase?
    }

    private static func finite(_ value: Float, fallback: Float = 0) -> Float {
        value.isFinite ? value : fallback
    }

    private static func digitalReferenceStyle(paper: PrintPaper,
                                              style: DigitalReferenceStyle) -> UInt32 {
        switch paper {
        case .cineonLog: return 4
        case .labScan:   return 3
        case .telecine:  return 2
        case .screen:
            switch style {
            case .referenceExposure: return 1
            case .gradedPrint:       return 2
            case .autoLevels:        return 3
            }
        default: return 0
        }
    }

    public func prepare() throws -> Data {
        guard profile.negative != nil else {
            throw WebProfileRequest.Failure(description: "Missing scanned negative reading.")
        }
        let (stock, options) = try profile.configured()
        guard let calibration = options.scanReading else {
            throw WebProfileRequest.Failure(description: "Missing scanned negative calibration.")
        }

        let border: [Float] = [
            calibration.border.count > 0 ? Self.finite(calibration.border[0], fallback: 1) : 1,
            calibration.border.count > 1 ? Self.finite(calibration.border[1], fallback: 1) : 1,
            calibration.border.count > 2 ? Self.finite(calibration.border[2], fallback: 1) : 1,
        ]
        let flare: [Float] = [
            calibration.flare.count > 0 ? Self.finite(calibration.flare[0]) : 0,
            calibration.flare.count > 1 ? Self.finite(calibration.flare[1]) : 0,
            calibration.flare.count > 2 ? Self.finite(calibration.flare[2]) : 0,
        ]
        var gains: [Float] = [
            calibration.gains.count > 0 ? Self.finite(calibration.gains[0], fallback: 1) : 1,
            calibration.gains.count > 1 ? Self.finite(calibration.gains[1], fallback: 1) : 1,
            calibration.gains.count > 2 ? Self.finite(calibration.gains[2], fallback: 1) : 1,
        ]
        let minSample: [Float] = [
            calibration.minimumSample.count > 0 ? Self.finite(calibration.minimumSample[0]) : 0,
            calibration.minimumSample.count > 1 ? Self.finite(calibration.minimumSample[1]) : 0,
            calibration.minimumSample.count > 2 ? Self.finite(calibration.minimumSample[2]) : 0,
        ]
        let capMax: (Float) -> Float = { v in (v.isFinite && v < 1e30) ? v : 1e30 }
        let maxSample: [Float] = [
            calibration.maximumSample.count > 0 ? capMax(calibration.maximumSample[0]) : 1e30,
            calibration.maximumSample.count > 1 ? capMax(calibration.maximumSample[1]) : 1e30,
            calibration.maximumSample.count > 2 ? capMax(calibration.maximumSample[2]) : 1e30,
        ]

        let dyePeaks: [Float] = {
            if stock.isMonochrome { return [1, 1, 1] }
            let dyes = stock.spectralProfile.imageDyeDensity
            func peak(_ ch: Int) -> Float {
                guard ch < dyes.count, let m = dyes[ch].max(), m.isFinite, m > 1e-6 else { return 1 }
                return m
            }
            return [peak(0), peak(1), peak(2)]
        }()

        var customResponse: [Float]? = nil
        var customUnmix: [Float]? = nil
        var useNonlinearSpectral = false
        var separation: Float = 1
        var unmixDensityScale: Float = 1
        var neutralOut: [Float]? = nil
        var shadowNeutralOut: [Float]? = nil
        var effectiveBalance = calibration.balance
        var baseBalance = calibration.balance
        var vogelSolvedGains: SIMD3<Float>? = nil
        var vogelSolvedExposure: SIMD3<Float>? = nil
        var vogelSolvedCrossover: ApproximateNegativeScan.CrossoverSolve? = nil
        var vogelSolvedNeutral: SIMD3<Float>? = nil
        var vogelSolvedShadow: SIMD3<Float>? = nil

        if !stock.isMonochrome, let su = calibration.spectralUnmix,
           su.response.count == 3, su.response.allSatisfy({ $0.count == 81 }) {
            var flat = [Float]()
            flat.reserveCapacity(243)
            for row in su.response { flat.append(contentsOf: row) }
            customResponse = flat
            useNonlinearSpectral = true
            separation = min(max(Self.finite(su.separation, fallback: 1), 0), 1)
            unmixDensityScale = (su.scale.isFinite && su.scale > 0) ? su.scale : 1

            let ownW = su.ownWeights ?? calibration.weights
            if ownW.count == 3 {
                // Pass exact separation-0 own-diagonal weights in Vogel analytical units so GPU
                // `dLin` matches CPU balance solving at every separation in [0, 1].
                let invScale = unmixDensityScale > 1e-6 ? (1 / unmixDensityScale) : 1
                customUnmix = [
                    ownW[0].x * dyePeaks[0] * invScale, ownW[0].y * dyePeaks[0] * invScale, ownW[0].z * dyePeaks[0] * invScale,
                    ownW[1].x * dyePeaks[1] * invScale, ownW[1].y * dyePeaks[1] * invScale, ownW[1].z * dyePeaks[1] * invScale,
                    ownW[2].x * dyePeaks[2] * invScale, ownW[2].y * dyePeaks[2] * invScale, ownW[2].z * dyePeaks[2] * invScale,
                ]
            }
            let greyShare = max(0, 1 - separation)
            if let shadow = su.shadowNeutral {
                shadowNeutralOut = [shadow.x, shadow.y, shadow.z]
            }
            if let neutral = su.neutral {
                neutralOut = [neutral.x, neutral.y, neutral.z]
                if let unmixed = unmixedNeutral, unmixed.count == 3, unmixed.allSatisfy(\.isFinite) {
                    let nlRead = SIMD3<Float>(
                        unmixed[0] * unmixDensityScale / dyePeaks[0],
                        unmixed[1] * unmixDensityScale / dyePeaks[1],
                        unmixed[2] * unmixDensityScale / dyePeaks[2]
                    )
                    let linRead = NegativeScanCrosstalk.apply(ownW, neutral)
                    let effRead = ApproximateNegativeScan.straightened(
                        linRead + separation * (nlRead - linRead), grey: su.ownGrey, share: greyShare)
                    vogelSolvedNeutral = effRead
                    var gainsVec = SIMD3<Float>(gains[0], gains[1], gains[2])
                    if let shadow = su.shadowNeutral,
                       let unmixedSh = unmixedShadowNeutral, unmixedSh.count == 3,
                       unmixedSh.allSatisfy(\.isFinite) {
                        let nlSh = SIMD3<Float>(
                            unmixedSh[0] * unmixDensityScale / dyePeaks[0],
                            unmixedSh[1] * unmixDensityScale / dyePeaks[1],
                            unmixedSh[2] * unmixDensityScale / dyePeaks[2]
                        )
                        let linSh = NegativeScanCrosstalk.apply(ownW, shadow)
                        let effSh = ApproximateNegativeScan.straightened(
                            linSh + separation * (nlSh - linSh), grey: su.ownGrey, share: greyShare)
                        vogelSolvedShadow = effSh
                        let solve = ApproximateNegativeScan.crossoverSolve(
                            stock: stock, first: effRead, second: effSh)
                        vogelSolvedCrossover = solve
                        let baseGains = solve.locked ? solve.gains : SIMD3<Float>.one
                        let gRange = ApproximateNegativeScan.gainRange
                        gainsVec = SIMD3<Float>(
                            min(max(baseGains.x * su.manualSlopes.x, gRange.lowerBound), gRange.upperBound),
                            1,
                            min(max(baseGains.z * su.manualSlopes.y, gRange.lowerBound), gRange.upperBound)
                        )
                        gains = [gainsVec.x, gainsVec.y, gainsVec.z]
                    }
                    let fullExp = ApproximateNegativeScan.exposure(stock: stock, read: effRead * gainsVec)
                    let expShift = su.isPickedNeutral
                        ? fullExp * su.balanceStrength
                        : ApproximateNegativeScan.decoupledExposure(
                            full: fullExp, stock: stock, balanceStrength: su.balanceStrength)
                    vogelSolvedGains = gainsVec
                    vogelSolvedExposure = expShift
                    baseBalance = ApproximateNegativeScan.balanceTable(
                        stock: stock, gains: gainsVec, exposure: expShift,
                        grey: su.ownGrey, greyShare: greyShare,
                        densityWindow: nil)
                    effectiveBalance = su.densityWindow == nil
                        ? baseBalance
                        : ApproximateNegativeScan.balanceTable(
                            stock: stock, gains: gainsVec, exposure: expShift,
                            grey: su.ownGrey, greyShare: greyShare,
                            densityWindow: su.densityWindow)
                }
            } else {
                baseBalance = ApproximateNegativeScan.balanceTable(
                    stock: stock,
                    gains: SIMD3<Float>(gains[0], gains[1], gains[2]),
                    exposure: .zero, grey: su.ownGrey, greyShare: greyShare,
                    densityWindow: nil)
                effectiveBalance = su.densityWindow == nil
                    ? baseBalance
                    : ApproximateNegativeScan.balanceTable(
                        stock: stock,
                        gains: SIMD3<Float>(gains[0], gains[1], gains[2]),
                        exposure: .zero, grey: su.ownGrey, greyShare: greyShare,
                        densityWindow: su.densityWindow)
            }
        } else {
            if !stock.isMonochrome && calibration.weights.count == 3 {
                customUnmix = [
                    calibration.weights[0].x, calibration.weights[0].y, calibration.weights[0].z,
                    calibration.weights[1].x, calibration.weights[1].y, calibration.weights[1].z,
                    calibration.weights[2].x, calibration.weights[2].y, calibration.weights[2].z,
                ]
            }
            if calibration.densityWindow != nil {
                baseBalance = ApproximateNegativeScan.balanceTable(
                    stock: stock,
                    gains: SIMD3<Float>(gains[0], gains[1], gains[2]),
                    exposure: .zero, grey: nil, greyShare: 1,
                    densityWindow: nil)
            }
        }

        var balanceLut: [Float]? = nil
        if effectiveBalance.count == 3 && effectiveBalance.allSatisfy({ $0.count == 65 }) {
            var flat = [Float]()
            flat.reserveCapacity(195)
            for row in effectiveBalance { flat.append(contentsOf: row) }
            if flat.contains(where: { $0 != 0 }) {
                balanceLut = flat
            }
        }

        let paper = options.paper(for: stock)
        let isCineonLog = (paper == .cineonLog)
        let safeScreenEV = Self.finite(options.screenExposureEV)
        let safeExposureEV = Self.finite(options.exposureEV)
        let safePrintCorrection = min(max(Self.finite(options.printCorrection), -1), 1)
        let scanEnlarged = Enlarger.illuminates(stock: stock, paper: paper)
        let isColorPaper = scanEnlarged && !stock.isMonochrome
        let isVcPaper = scanEnlarged && stock.isMonochrome
        let scanPrinter = scanEnlarged ? options.printer?.normalized : nil
        let printerLights: [Float] = [
            Self.finite(options.printerLights.red, fallback: 25),
            Self.finite(options.printerLights.green, fallback: 25),
            Self.finite(options.printerLights.blue, fallback: 25),
        ]
        let digitalStyle = Self.digitalReferenceStyle(paper: paper, style: options.digitalReference)

        var printExposureEV: Float = 0
        var dichroicCMY: [Float] = [0, 0, 0]
        var printerProfileEnabled = false
        var printerMagenta: Float = 0.4
        var printerYellow: Float = 0.5
        var vcMagenta: Float = 0
        var vcYellow: Float = 0
        var labScanLook: Float = 1
        var labScanScale: [Float] = [1, 1, 1]
        var labScanShift: [Float] = [0, 0, 0]

        if paper == .labScan && !stock.isReversal && !stock.isReflectionPrint {
            let setup = LabScanTiming.setup(
                for: stock,
                sceneHighlightStops: nil,
                sceneMedianStops: nil,
                exposureEV: safeExposureEV,
                scanExposure: safeScreenEV,
                keys: options.screenCMY,
                reexposesFilm: false)
            labScanLook = min(max(Self.finite(options.labScanLook, fallback: 1), 0), 1)
            labScanScale = [setup.scale.x, setup.scale.y, setup.scale.z]
            labScanShift = [setup.print.x, setup.print.y, setup.print.z]
        } else if let pr = scanPrinter, isColorPaper {
            printExposureEV = safeScreenEV + pr.exposureEV
            printerProfileEnabled = true
            printerMagenta = pr.magenta
            printerYellow = pr.yellow
        } else if isColorPaper {
            printExposureEV = safeScreenEV
        } else {
            printExposureEV = safeScreenEV + (scanPrinter?.exposureEV ?? 0)
            dichroicCMY = [
                Self.finite(options.screenCMY.x),
                Self.finite(options.screenCMY.y),
                Self.finite(options.screenCMY.z),
            ]
        }
        if let pr = scanPrinter, isVcPaper {
            vcMagenta = pr.magenta
            vcYellow = pr.yellow
        }

        let enlargerKelvin = scanPrinter?.lampKelvin ?? 3200
        let callierBlend: Float = (options.enlarger == .condenser && scanEnlarged) ? 1 : 0
        let printViewingKelvin = options.printViewingKelvin.flatMap {
            ($0.isFinite && $0 > 0) ? min(max($0, 1000), 25000) : nil
        } ?? 0
        let isPrintPaperOrFilm = scanEnlarged || PrinterLights.applies(stock: stock, paper: paper)
        let printPreflash: Float = isPrintPaperOrFilm
            ? min(max(Self.finite(options.printerPreflash), 0), 0.10) : 0
        let resolvedSurface = options.printSurface.resolved(for: stock, paper: paper)
        let viewingFlare = resolvedSurface.surfaceReflectance
        let paperUseSubstrate = (resolvedSurface != .clean)
        let shadowDetail = min(max(Self.finite(options.shadowDetail), 0), 1)
        let highlightDetail = min(max(Self.finite(options.highlightDetail), 0), 1)
        let negativeViewingMode: UInt32 = (paper == .negative)
            ? ((options.negativeViewing ?? .lightBox) == .scanner ? 2 : 1)
            : 0
        let digitalPaperGrade: Float = (digitalStyle == 0)
            ? max(0.25, Self.finite(options.screenGrade, fallback: 2) / 2)
            : min(max(Self.finite(options.screenGrade, fallback: 2), 0), 5)

        let negEdit = try? profile.negative?.measured().edit
        let hasDensityWindow = calibration.densityWindow != nil
        let useLabDigitalRefV2 = (paper == .screen && !stock.isReversal && !stock.isReflectionPrint
                                  && !isCineonLog && (negEdit?.readsModel == true))
        let autoPrintToneMode: UInt32 = useLabDigitalRefV2
            ? FotufilmEngine.Options.PrintToneMode.global.rawValue
            : options.printToneMode.rawValue
        let planPrintToneMode: UInt32 = useLabDigitalRefV2
            ? (hasDensityWindow
                ? FotufilmEngine.Options.PrintToneMode.fixed.rawValue
                : FotufilmEngine.Options.PrintToneMode.global.rawValue)
            : (hasDensityWindow && options.printToneMode != .off
                ? FotufilmEngine.Options.PrintToneMode.fixed.rawValue
                : options.printToneMode.rawValue)
        let printHDRActive = options.printHDREnabled && paper.supportsPrintHDR
        let planDeliveryIntent: UInt32 = printHDRActive
            ? FotufilmEngine.Options.DeliveryIntent.hdr.rawValue
            : (useLabDigitalRefV2
                ? FotufilmEngine.Options.DeliveryIntent.sdrBounded.rawValue
                : options.deliveryIntent.rawValue)
        let planPrintUserTrimEV: Float = useLabDigitalRefV2
            ? min(max(Self.finite(options.printUserTrimEV) + safeScreenEV, -4), 4)
            : min(max(Self.finite(options.printUserTrimEV), -4), 4)

        let densityWindowBase: Plan.DensityWindowBase? = {
            guard !stock.curves.isEmpty else { return nil }
            let resolvedBase: [[Float]] =
                (baseBalance.count == 3 && baseBalance.allSatisfy({ $0.count == 65 }))
                    ? baseBalance
                    : Array(repeating: Array(repeating: Float(0), count: 65), count: 3)
            let targetBlack = ApproximateNegativeScan.DensityWindow.targetBlackDensity(for: stock)
            let targetWhite = ApproximateNegativeScan.DensityWindow.targetWhiteDensity(for: stock)
            let hTop: Float = 7.0 * log10(2)
            let gCurve = stock.isMonochrome ? stock.curves[0] : stock.curves[min(1, stock.curves.count - 1)]
            let topG = max(gCurve.density(logExposure: hTop) - gCurve.dMin, 0.1)
            let topC: [Float] = (0..<3).map { r in
                if stock.isMonochrome || r == 1 || r >= stock.curves.count { return topG }
                let cCurve = stock.curves[r]
                return max(cCurve.density(logExposure: hTop) - cCurve.dMin, 0.1)
            }
            var flatBase = [Float]()
            flatBase.reserveCapacity(195)
            var flatDEq = [Float]()
            flatDEq.reserveCapacity(195)
            let maxD = ApproximateNegativeScan.balanceRange.upperBound
            for r in 0..<3 {
                let cCurve = stock.curves[min(r, stock.curves.count - 1)]
                for s in 0..<65 {
                    let delta = resolvedBase[r][s]
                    flatBase.append(delta)
                    let read = maxD * Float(s) / 64.0
                    let dPos = max(0, gains[r] * read + delta)
                    if stock.isMonochrome || r == 1 {
                        flatDEq.append(dPos)
                    } else if dPos <= 0 {
                        flatDEq.append(0)
                    } else if dPos <= topC[r] {
                        let h = cCurve.logExposure(density: cCurve.dMin + dPos)
                        flatDEq.append(max(0, gCurve.density(logExposure: h) - gCurve.dMin))
                    } else {
                        flatDEq.append(topG + (dPos - topC[r]) * (topG / topC[r]))
                    }
                }
            }
            let lutN = 129
            var gToC = [Float]()
            gToC.reserveCapacity(3 * lutN)
            for r in 0..<3 {
                let cCurve = stock.curves[min(r, stock.curves.count - 1)]
                for i in 0..<lutN {
                    let gVal = topG * Float(i) / Float(lutN - 1)
                    if stock.isMonochrome || r == 1 {
                        gToC.append(gVal)
                    } else if gVal <= 0 {
                        gToC.append(0)
                    } else {
                        let hOut = gCurve.logExposure(density: gCurve.dMin + gVal)
                        gToC.append(max(0, cCurve.density(logExposure: hOut) - cCurve.dMin))
                    }
                }
            }
            return Plan.DensityWindowBase(
                targetBlack: targetBlack,
                targetWhite: targetWhite,
                topG: topG,
                topC: topC,
                baseBalanceLut: flatBase,
                baseDEq: flatDEq,
                gToC: gToC,
                fallbackWhite: targetWhite
            )
        }()

        var digitalBaseRead: Float = 0
        var receiverBandsNm: [Float] = [0, 0, 0]
        var digitalAutoShift: [Float] = [0, 0, 0]
        var digitalHasExternalAuto = false

        if paper == .screen && !stock.isReversal && !stock.isReflectionPrint {
            if useLabDigitalRefV2 {
                printExposureEV = 0
            }
            if stock.isMonochrome {
                let dMin = stock.curves.map(\.dMin).reduce(0, +) / Float(max(stock.curves.count, 1))
                let mid = stock.curves.map { $0.density(logExposure: 0) }.reduce(0, +)
                    / Float(max(stock.curves.count, 1))
                digitalBaseRead = max(mid - dMin, 0.05)
            } else if stock.curves.count >= 2 {
                digitalBaseRead = max(stock.curves[1].density(logExposure: 0) - stock.curves[1].dMin, 0.05)
                let clampedBands = options.receiverBands.clamped
                if clampedBands != .paper {
                    receiverBandsNm = [clampedBands.red, clampedBands.green, clampedBands.blue]
                }
            }
            if options.digitalReference == .autoLevels && !useLabDigitalRefV2 {
                let lv = DigitalReferenceStyle.autoLevels.receiverLevels(
                    for: stock,
                    sceneHighlightStops: options.sceneHighlightStops,
                    exposureEV: safeExposureEV)
                digitalAutoShift = [lv.shift, lv.shift, lv.shift]
                digitalHasExternalAuto = true
            }
        }

        let diag: ApproximateNegativeScan.Diagnostics? = {
            guard let neg = profile.negative, let measured = try? neg.measured() else { return nil }
            let preConverted = (neg.anchorRGB?.count == 3)
            let effBorder = preConverted
                ? measured.border
                : measured.edit.effectiveBorder(
                    measured.border, stock: stock, source: neg.source, flare: measured.flare,
                    fromEstimated: measured.edit.border == nil)
            let densityShift: SIMD3<Float> = {
                guard !preConverted, measured.edit.border != nil,
                      measured.edit.resolvedBorderAnchor == .backlight else { return .zero }
                var s = SIMD3<Float>.zero
                for c in 0..<3 {
                    let num = max(effBorder[c] - measured.flare[c], 1e-6)
                    let den = max(measured.border[c] - measured.flare[c], 1e-6)
                    s[c] = log10(num / den)
                }
                return s
            }()
            let shifted: (SIMD3<Float>?) -> SIMD3<Float>? = { v in v.map { $0 + densityShift } }
            let anchorVec: SIMD3<Float> = {
                if let a = neg.anchorRGB, a.count == 3, a.allSatisfy(\.isFinite) {
                    return SIMD3(a[0], a[1], a[2])
                }
                return measured.border
            }()
            let frameLightVec: SIMD3<Float>? = {
                if let fl = neg.frameLight, fl.count == 3, fl.allSatisfy(\.isFinite) {
                    return SIMD3(fl[0], fl[1], fl[2])
                }
                return nil
            }()
            return measured.edit.diagnostics(
                stock: stock, border: effBorder, anchorRGB: anchorVec,
                denseEnd: shifted(measured.denseEnd), average: shifted(measured.average),
                midtone: shifted(measured.midtone), source: neg.source,
                flare: measured.flare, frameLight: frameLightVec, holderDetected: neg.holder != nil,
                overrideGains: vogelSolvedGains, overrideExposure: vogelSolvedExposure,
                overrideCrossover: vogelSolvedCrossover,
                overrideNeutral: vogelSolvedNeutral, overrideShadow: vogelSolvedShadow)
        }()

        let plan = Plan(
            paper: paper.rawValue,
            isMonochrome: stock.isMonochrome,
            isCineonLog: isCineonLog,
            border: border,
            flare: flare,
            gains: gains,
            dyePeaks: dyePeaks,
            minSample: minSample,
            maxSample: maxSample,
            opaqueDensity: ApproximateNegativeScan.opaqueDensity,
            balanceMaxD: ApproximateNegativeScan.balanceRange.upperBound,
            useNonlinearSpectral: useNonlinearSpectral,
            separation: separation,
            unmixDensityScale: unmixDensityScale,
            chromaDenoise: calibration.chromaDenoise,
            lumaDenoise: calibration.lumaDenoise,
            denoiseDetail: calibration.denoiseDetail,
            denoiseSize: calibration.denoiseSize,
            customResponse: customResponse,
            customUnmix: customUnmix,
            balanceLut: balanceLut,
            neutral: neutralOut,
            shadowNeutral: shadowNeutralOut,
            diagnostics: diag,
            printExposureEV: printExposureEV,
            dichroicCMY: dichroicCMY,
            printerLights: printerLights,
            printCorrection: safePrintCorrection,
            printerProfileEnabled: printerProfileEnabled,
            printerMagenta: printerMagenta,
            printerYellow: printerYellow,
            vcMagenta: vcMagenta,
            vcYellow: vcYellow,
            enlargerKelvin: enlargerKelvin,
            callierBlend: callierBlend,
            printViewingKelvin: printViewingKelvin,
            printPreflash: printPreflash,
            viewingFlare: viewingFlare,
            paperUseSubstrate: paperUseSubstrate,
            shadowDetail: shadowDetail,
            highlightDetail: highlightDetail,
            negativeViewingMode: negativeViewingMode,
            digitalReferenceStyle: digitalStyle,
            digitalPaperGrade: digitalPaperGrade,
            labScanLook: labScanLook,
            labScanScale: labScanScale,
            labScanShift: labScanShift,
            digitalBaseRead: digitalBaseRead,
            receiverBandsNm: receiverBandsNm,
            digitalAutoShift: digitalAutoShift,
            digitalHasExternalAuto: digitalHasExternalAuto,
            printFinishGains: [
                Self.finite(options.printFinish.gains.x, fallback: 1),
                Self.finite(options.printFinish.gains.y, fallback: 1),
                Self.finite(options.printFinish.gains.z, fallback: 1),
            ],
            printToneMode: planPrintToneMode,
            deliveryIntent: planDeliveryIntent,
            printUserTrimEV: planPrintUserTrimEV,
            printHDREnabled: printHDRActive,
            printHDRHeadroom: min(max(Self.finite(options.printHDRHeadroom, fallback: 3.0), 0.5), 4.0),
            printHDRShoulder: min(max(Self.finite(options.printHDRShoulder, fallback: 0.5), 0), 1),
            printHDRSpecularExpansion: min(max(Self.finite(options.printHDRSpecularExpansion, fallback: 0), -1), 2),
            printHDRHighlightChroma: min(max(Self.finite(options.printHDRHighlightChroma, fallback: 0.65), 0), 1),
            printHDRSDRRollOff: min(max(Self.finite(options.printHDRSDRRollOff, fallback: 0.5), 0), 1),
            printHDRSDRTrimEV: min(max(Self.finite(options.printHDRSDRTrimEV, fallback: 0), -1), 1),
            useLabDigitalRefV2: useLabDigitalRefV2,
            autoPrintToneMode: autoPrintToneMode,
            densityWindowBase: densityWindowBase
        )
        return try JSONEncoder().encode(plan)
    }
}
