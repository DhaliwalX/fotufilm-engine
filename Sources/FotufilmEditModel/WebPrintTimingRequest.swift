import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// Neutral-patch print colour balance for the browser's WASI settings worker (`kind: "print-balance"`).
/// Only the sampled linear Display P3 RGB triplet enters the worker, never photograph pixels.
public struct WebPrintBalanceRequest: Decodable {
    public var stock: FilmStockDefinition
    public var width: Int?
    public var height: Int?
    public var filters: [String]?
    public var filterMetering: String?
    public var format: String?
    public var medium: String?
    public var digitalReference: String?
    public var sceneKelvin: Float?
    public var sceneHighlightStops: Float?
    public var sceneChannelMedians: [Float]?
    public var sceneToneStops: [Float]?
    /// Optional neutral scene regional stops (for Lab Scan setup metering when the caller does not
    /// supply pre-computed `sceneHighlightStops` / `sceneToneStops`).
    public var regionStops: [Float]?
    public var exposureEV: Float?
    public var highlights: Float?
    public var shadows: Float?
    /// Web slider parameters (`edit.params` — exposure, tone, white balance, grade wheels, levels).
    public var params: [String: Double]?
    /// Grading space (`edit.gradeSpace`: `true` = encoded, `false` = linear).
    public var gradeSpace: Bool?
    public var controls: [String: WebProfileRequest.Value]?
    public var negative: WebProfileRequest.Negative?
    /// Grain-averaged linear Display P3 RGB `[r, g, b]` sampled from the rendered print.
    public var sampledRGB: [Float]

    public struct Result: Codable, Equatable {
        public var screenCyan: Double?
        public var screenMagenta: Double?
        public var screenYellow: Double?
        public var printerEnabled: Bool?
        public var printerLamp: Double?
        public var printerExposure: Double?
        public var printerMagenta: Double?
        public var printerYellow: Double?
        public var printerRed: Double?
        public var printerGreen: Double?
        public var printerBlue: Double?
        public var limited: Bool

        public init(from solution: PrintTiming.ColourSolution) {
            func clamped(_ v: Float, _ range: ClosedRange<Double>) -> Double {
                min(max(Double(v), range.lowerBound), range.upperBound)
            }
            if let cmy = solution.screenCMY {
                self.screenCyan = clamped(cmy.x, -1...1)
                self.screenMagenta = clamped(cmy.y, -1...1)
                self.screenYellow = clamped(cmy.z, -1...1)
            }
            if let printer = solution.printer {
                self.printerEnabled = true
                self.printerLamp = clamped(printer.lampKelvin, 2800...3600)
                self.printerExposure = clamped(printer.exposureEV, -6...6)
                self.printerMagenta = clamped(printer.magenta, 0...1.2)
                self.printerYellow = clamped(printer.yellow, 0...1.2)
            }
            if let lights = solution.printerLights {
                self.printerRed = clamped(lights.red, 1...50)
                self.printerGreen = clamped(lights.green, 1...50)
                self.printerBlue = clamped(lights.blue, 1...50)
            }
            self.limited = solution.limited
        }
    }

    public func prepare() throws -> Data {
        guard sampledRGB.count == 3, sampledRGB.allSatisfy(\.isFinite) else {
            throw WebProfileRequest.Failure(description: "Invalid colour sample.")
        }
        var cfg = try WebPrintTimingSupport.configured(
            stock: stock, width: width ?? 1600, height: height ?? 1067,
            filters: filters, filterMetering: filterMetering, format: format, medium: medium,
            digitalReference: digitalReference, sceneKelvin: sceneKelvin,
            sceneHighlightStops: sceneHighlightStops, sceneChannelMedians: sceneChannelMedians,
            sceneToneStops: sceneToneStops, exposureEV: exposureEV, highlights: highlights,
            shadows: shadows, params: params, gradeSpace: gradeSpace,
            controls: controls ?? [:], negative: negative)
        // Populate Lab Scan scene metering from neutral `regionStops` when not already supplied.
        if !cfg.isScanned, let regionStops, !regionStops.isEmpty,
           cfg.printedOptions.paper(for: cfg.stock) == .labScan,
           cfg.printedOptions.sceneHighlightStops == nil || cfg.printedOptions.sceneToneStops == nil {
            guard regionStops.count <= 4096,
                  regionStops.allSatisfy({ $0.isFinite && (-256...256).contains($0) }) else {
                throw WebProfileRequest.Failure(description: "Invalid scene exposure measurement.")
            }
            if let neutral = AutoAdjustment.SceneStops(regionStops: regionStops) {
                let ev = cfg.printedOptions.exposureEV
                let exposed = AutoAdjustment.SceneStops(
                    median: neutral.median + ev,
                    bright: neutral.bright + ev,
                    dark: neutral.dark + ev)
                if cfg.printedOptions.sceneToneStops == nil {
                    cfg.printedOptions.sceneToneStops = SIMD3(exposed.median, exposed.dark,
                                                              exposed.bright)
                }
                if cfg.printedOptions.sceneHighlightStops == nil {
                    cfg.printedOptions.sceneHighlightStops = LabScanTiming.highlight(exposed)
                }
            }
        }
        do {
            let raw = try PrintTiming.balanceNeutral(
                sampledRGB: SIMD3(sampledRGB[0], sampledRGB[1], sampledRGB[2]),
                stock: cfg.stock, options: cfg.printedOptions)
            let solution = cfg.isScanned
                ? PrintTiming.mapScannedColourSolution(raw, editOptions: cfg.editOptions,
                                                       printedOptions: cfg.printedOptions)
                : raw
            return try JSONEncoder().encode(Result(from: solution))
        } catch {
            throw WebProfileRequest.Failure(description: error.localizedDescription)
        }
    }
}

/// Print-stage auto-exposure for the browser's WASI settings worker (`kind: "print-auto-exposure"`).
/// Takes either neutral 64-cell scene `regionStops` (same as `WebAutoAdjustmentRequest`) or
/// regional linear Display P3 `printLuminances` (for scanned negatives without a scene).
public struct WebPrintAutoExposureRequest: Decodable {
    public var stock: FilmStockDefinition
    public var width: Int?
    public var height: Int?
    public var filters: [String]?
    public var filterMetering: String?
    public var format: String?
    public var medium: String?
    public var digitalReference: String?
    public var sceneKelvin: Float?
    public var exposureEV: Float?
    public var highlights: Float?
    public var shadows: Float?
    /// Web slider parameters (`edit.params` — exposure, tone, white balance, grade wheels, levels).
    public var params: [String: Double]?
    /// Grading space (`edit.gradeSpace`: `true` = encoded, `false` = linear).
    public var gradeSpace: Bool?
    public var controls: [String: WebProfileRequest.Value]?
    public var negative: WebProfileRequest.Negative?
    public var regionStops: [Float]?
    public var printLuminances: [Float]?

    public struct Result: Codable, Equatable {
        public var screenExposure: Double?
        public var printerEnabled: Bool?
        public var printerLamp: Double?
        public var printerExposure: Double?
        public var printerMagenta: Double?
        public var printerYellow: Double?
        public var printerRed: Double?
        public var printerGreen: Double?
        public var printerBlue: Double?
        public var limited: Bool

        public init(from solution: PrintTiming.ExposureSolution) {
            func clamped(_ v: Float, _ range: ClosedRange<Double>) -> Double {
                min(max(Double(v), range.lowerBound), range.upperBound)
            }
            if let ev = solution.screenExposureEV {
                self.screenExposure = clamped(ev, -3...3)
            }
            if let printer = solution.printer {
                self.printerEnabled = true
                self.printerLamp = clamped(printer.lampKelvin, 2800...3600)
                self.printerExposure = clamped(printer.exposureEV, -6...6)
                self.printerMagenta = clamped(printer.magenta, 0...1.2)
                self.printerYellow = clamped(printer.yellow, 0...1.2)
            }
            if let lights = solution.printerLights {
                self.printerRed = clamped(lights.red, 1...50)
                self.printerGreen = clamped(lights.green, 1...50)
                self.printerBlue = clamped(lights.blue, 1...50)
            }
            self.limited = solution.limited
        }
    }

    public func prepare() throws -> Data {
        let cfg = try WebPrintTimingSupport.configured(
            stock: stock, width: width ?? 1600, height: height ?? 1067,
            filters: filters, filterMetering: filterMetering, format: format, medium: medium,
            digitalReference: digitalReference, sceneKelvin: sceneKelvin,
            sceneHighlightStops: nil, sceneChannelMedians: nil, sceneToneStops: nil,
            exposureEV: exposureEV, highlights: highlights, shadows: shadows,
            params: params, gradeSpace: gradeSpace,
            controls: controls ?? [:], negative: negative)
        do {
            let raw: PrintTiming.ExposureSolution
            if let regionStops, !regionStops.isEmpty {
                guard regionStops.count <= 4096,
                      regionStops.allSatisfy({ $0.isFinite && (-256...256).contains($0) }),
                      let scene = AutoAdjustment.SceneStops(regionStops: regionStops) else {
                    throw WebProfileRequest.Failure(description: "Invalid scene exposure measurement.")
                }
                raw = try PrintTiming.autoExposure(scene: scene, stock: cfg.stock,
                                                   options: cfg.printedOptions)
            } else if let printLuminances, !printLuminances.isEmpty {
                guard printLuminances.count <= 4096,
                      printLuminances.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                    throw WebProfileRequest.Failure(description: "Invalid print luminance measurement.")
                }
                raw = try PrintTiming.autoExposure(printLuminances: printLuminances,
                                                   stock: cfg.stock, options: cfg.printedOptions)
            } else {
                throw PrintTiming.Error.emptyScene
            }
            let solution = cfg.isScanned
                ? PrintTiming.mapScannedExposureSolution(raw, editOptions: cfg.editOptions,
                                                         printedOptions: cfg.printedOptions)
                : raw
            return try JSONEncoder().encode(Result(from: solution))
        } catch let failure as WebProfileRequest.Failure {
            throw failure
        } catch {
            throw WebProfileRequest.Failure(description: error.localizedDescription)
        }
    }
}

private enum WebPrintTimingSupport {
    struct Configured {
        var stock: FilmStock
        var editOptions: FotufilmEngine.Options
        var printedOptions: FotufilmEngine.Options
        var isScanned: Bool
    }

    static func configured(
        stock: FilmStockDefinition,
        width: Int,
        height: Int,
        filters: [String]?,
        filterMetering: String?,
        format: String?,
        medium: String?,
        digitalReference: String?,
        sceneKelvin: Float?,
        sceneHighlightStops: Float?,
        sceneChannelMedians: [Float]?,
        sceneToneStops: [Float]?,
        exposureEV: Float?,
        highlights: Float?,
        shadows: Float?,
        params: [String: Double]?,
        gradeSpace: Bool?,
        controls: [String: WebProfileRequest.Value],
        negative: WebProfileRequest.Negative?
    ) throws -> Configured {
        var mergedControls = controls
        if let digitalReference, mergedControls["digitalReference"] == nil {
            mergedControls["digitalReference"] = .choice(digitalReference)
        }
        if let unknown = mergedControls.keys.first(where: { EditorControlField(rawValue: $0) == nil }) {
            throw WebProfileRequest.Failure(description: "Unsupported profile control: \(unknown)")
        }

        var resolvedStock = try stock.validated().stock
        var document = EditDocument(
            webControls: mergedControls, format: format, medium: medium,
            filters: filters, filterMetering: filterMetering, sceneKelvin: sceneKelvin)
        if let params {
            for (key, field, canonical) in WebNativeEdit.sliders {
                if let value = params[key], value.isFinite {
                    document[field] = .number(canonical(value))
                }
            }
        }
        if let gradeSpace {
            document[.gradeSpace] = .flag(gradeSpace)
        }
        if let light = negative?.light {
            guard light.keys.allSatisfy(WebProfileRequest.Negative.lightKeys.contains),
                  light.values.allSatisfy(\.isFinite) else {
                throw WebProfileRequest.Failure(description: "Invalid negative light.")
            }
            for (key, field, canonical) in WebNativeEdit.sliders {
                if let value = light[key] { document[field] = .number(canonical(value)) }
            }
        }
        var editOptions: FotufilmEngine.Options
        do {
            editOptions = try document.options(for: resolvedStock,
                                               nativeFormatID: stock.nativeFormatID)
        } catch let failure as EditDocument.Failure {
            throw WebProfileRequest.Failure(description: failure.description)
        }
        if params?["ev"] == nil, let exposureEV, exposureEV.isFinite {
            editOptions.exposureEV = min(max(exposureEV, -6), 6)
        }
        if params?["highlights"] == nil, let highlights, highlights.isFinite {
            editOptions.highlights = min(max(highlights, -1), 1)
        }
        if params?["shadows"] == nil, let shadows, shadows.isFinite {
            editOptions.shadows = min(max(shadows, -1), 1)
        }

        if let negative {
            resolvedStock = try NegativeScanPrint.film(resolvedStock)
            let measured = try negative.measured()
            let balance = measured.edit.balance(
                stock: resolvedStock, border: measured.border, denseEnd: measured.denseEnd,
                average: measured.average, midtone: measured.midtone, source: negative.source,
                flare: measured.flare)
            resolvedStock.layeredTransport = nil
            let printedOptions = try NegativeScanPrint.Reading(
                stock: resolvedStock, border: measured.border, balance: balance,
                flare: measured.flare, holder: measured.edit.readsModel ? negative.holder : nil)
                .printing(editOptions, stock: resolvedStock)
            return Configured(stock: resolvedStock, editOptions: editOptions,
                              printedOptions: printedOptions, isScanned: true)
        }

        var sceneOptions = editOptions
        if let sceneHighlightStops {
            guard sceneHighlightStops.isFinite, (-64...64).contains(sceneHighlightStops) else {
                throw WebProfileRequest.Failure(description: "Invalid scene measurement.")
            }
            sceneOptions.sceneHighlightStops = sceneHighlightStops
        }
        if let sceneChannelMedians {
            guard sceneChannelMedians.count == 3,
                  sceneChannelMedians.allSatisfy({ $0.isFinite && (-64...64).contains($0) }) else {
                throw WebProfileRequest.Failure(description: "Invalid scene measurement.")
            }
            sceneOptions.sceneChannelMedians = SIMD3(sceneChannelMedians[0],
                                                     sceneChannelMedians[1],
                                                     sceneChannelMedians[2])
        }
        if let sceneToneStops {
            guard sceneToneStops.count == 3,
                  sceneToneStops.allSatisfy({ $0.isFinite && (-64...64).contains($0) }) else {
                throw WebProfileRequest.Failure(description: "Invalid scene measurement.")
            }
            sceneOptions.sceneToneStops = SIMD3(sceneToneStops[0], sceneToneStops[1],
                                                sceneToneStops[2])
        }
        return Configured(stock: resolvedStock, editOptions: editOptions,
                          printedOptions: sceneOptions, isScanned: false)
    }
}
