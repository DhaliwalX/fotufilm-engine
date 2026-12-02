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
    public var exposureEV: Float?
    public var highlights: Float?
    public var shadows: Float?
    public var controls: [String: WebProfileRequest.Value]?
    public var negative: WebProfileRequest.Negative?
    /// Grain-averaged linear Display P3 RGB `[r, g, b]` sampled from the rendered print.
    public var sampledRGB: [Float]

    public struct Result: Codable, Equatable {
        public var screenCyan: Double?
        public var screenMagenta: Double?
        public var screenYellow: Double?
        public var printerEnabled: Bool?
        public var printerExposure: Double?
        public var printerMagenta: Double?
        public var printerYellow: Double?
        public var printerRed: Double?
        public var printerGreen: Double?
        public var printerBlue: Double?
        public var limited: Bool

        public init(from solution: PrintTiming.ColourSolution) {
            if let cmy = solution.screenCMY {
                self.screenCyan = Double(cmy.x)
                self.screenMagenta = Double(cmy.y)
                self.screenYellow = Double(cmy.z)
            }
            if let printer = solution.printer {
                self.printerEnabled = true
                self.printerExposure = Double(printer.exposureEV)
                self.printerMagenta = Double(printer.magenta)
                self.printerYellow = Double(printer.yellow)
            }
            if let lights = solution.printerLights {
                self.printerRed = Double(lights.red)
                self.printerGreen = Double(lights.green)
                self.printerBlue = Double(lights.blue)
            }
            self.limited = solution.limited
        }
    }

    public func prepare() throws -> Data {
        guard sampledRGB.count == 3, sampledRGB.allSatisfy(\.isFinite) else {
            throw WebProfileRequest.Failure(description: "Invalid colour sample.")
        }
        let (stock, options) = try WebPrintTimingSupport.configured(
            stock: stock, width: width ?? 1600, height: height ?? 1067,
            filters: filters, filterMetering: filterMetering, format: format, medium: medium,
            digitalReference: digitalReference, sceneKelvin: sceneKelvin,
            sceneHighlightStops: sceneHighlightStops, sceneChannelMedians: sceneChannelMedians,
            sceneToneStops: sceneToneStops, exposureEV: exposureEV, highlights: highlights,
            shadows: shadows, controls: controls ?? [:], negative: negative)
        do {
            let solution = try PrintTiming.balanceNeutral(
                sampledRGB: SIMD3(sampledRGB[0], sampledRGB[1], sampledRGB[2]),
                stock: stock, options: options)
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
    public var controls: [String: WebProfileRequest.Value]?
    public var negative: WebProfileRequest.Negative?
    public var regionStops: [Float]?
    public var printLuminances: [Float]?

    public struct Result: Codable, Equatable {
        public var screenExposure: Double?
        public var printerEnabled: Bool?
        public var printerExposure: Double?
        public var printerRed: Double?
        public var printerGreen: Double?
        public var printerBlue: Double?
        public var limited: Bool

        public init(from solution: PrintTiming.ExposureSolution) {
            if let ev = solution.screenExposureEV {
                self.screenExposure = Double(ev)
            }
            if let printer = solution.printer {
                self.printerEnabled = true
                self.printerExposure = Double(printer.exposureEV)
            }
            if let lights = solution.printerLights {
                self.printerRed = Double(lights.red)
                self.printerGreen = Double(lights.green)
                self.printerBlue = Double(lights.blue)
            }
            self.limited = solution.limited
        }
    }

    public func prepare() throws -> Data {
        let (stock, options) = try WebPrintTimingSupport.configured(
            stock: stock, width: width ?? 1600, height: height ?? 1067,
            filters: filters, filterMetering: filterMetering, format: format, medium: medium,
            digitalReference: digitalReference, sceneKelvin: sceneKelvin,
            sceneHighlightStops: nil, sceneChannelMedians: nil, sceneToneStops: nil,
            exposureEV: exposureEV, highlights: highlights, shadows: shadows,
            controls: controls ?? [:], negative: negative)
        do {
            let solution: PrintTiming.ExposureSolution
            if let regionStops, !regionStops.isEmpty {
                guard regionStops.count <= 4096,
                      regionStops.allSatisfy({ $0.isFinite && (-256...256).contains($0) }),
                      let scene = AutoAdjustment.SceneStops(regionStops: regionStops) else {
                    throw WebProfileRequest.Failure(description: "Invalid scene exposure measurement.")
                }
                solution = try PrintTiming.autoExposure(scene: scene, stock: stock, options: options)
            } else if let printLuminances, !printLuminances.isEmpty {
                guard printLuminances.count <= 4096,
                      printLuminances.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                    throw WebProfileRequest.Failure(description: "Invalid print luminance measurement.")
                }
                solution = try PrintTiming.autoExposure(printLuminances: printLuminances,
                                                        stock: stock, options: options)
            } else {
                throw PrintTiming.Error.emptyScene
            }
            return try JSONEncoder().encode(Result(from: solution))
        } catch let failure as WebProfileRequest.Failure {
            throw failure
        } catch {
            throw WebProfileRequest.Failure(description: error.localizedDescription)
        }
    }
}

private enum WebPrintTimingSupport {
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
        controls: [String: WebProfileRequest.Value],
        negative: WebProfileRequest.Negative?
    ) throws -> (FilmStock, FotufilmEngine.Options) {
        var mergedControls = controls
        if let digitalReference, mergedControls["digitalReference"] == nil {
            mergedControls["digitalReference"] = .choice(digitalReference)
        }
        let request = WebProfileRequest(
            stock: stock, width: max(width, 1), height: max(height, 1),
            filters: filters, filterMetering: filterMetering, format: format, medium: medium,
            sceneKelvin: sceneKelvin, sceneHighlightStops: sceneHighlightStops,
            sceneChannelMedians: sceneChannelMedians, sceneToneStops: sceneToneStops,
            controls: mergedControls, negative: negative, unexposedEdge: nil)
        var (resolvedStock, options) = try request.configured()
        if let exposureEV, exposureEV.isFinite {
            options.exposureEV = min(max(exposureEV, -6), 6)
        }
        if let highlights, highlights.isFinite {
            options.highlights = min(max(highlights, -1), 1)
        }
        if let shadows, shadows.isFinite {
            options.shadows = min(max(shadows, -1), 1)
        }
        // When printing a scanned negative, `NegativeScanPrint.printing` already folded camera
        // exposure into the print stage. Keep it untouched.
        if negative != nil {
            resolvedStock = try NegativeScanPrint.film(try stock.validated().stock)
        }
        return (resolvedStock, options)
    }
}
