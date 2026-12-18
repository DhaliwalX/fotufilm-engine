import Foundation

/// Converts the developed linear Display P3 print into a target output color space and transfer.
/// Values are normalized floats; quantization, ICC tagging and container writing belong to the
/// caller so the same converter works in Apple apps, command-line tools and other integrations.
public protocol FilmOutputConverter: Sendable {
    var colorSpace: FilmOutputColorSpace { get }

    func convert(
        _ developed: UnsafeBufferPointer<Float>,
        from sourceOffset: Int,
        count: Int,
        into destination: UnsafeMutableBufferPointer<Float>
    )
}

/// Runtime type erasure for output converters supplied by plug-ins or application configuration.
public struct AnyFilmOutputConverter: FilmOutputConverter {
    public let colorSpace: FilmOutputColorSpace
    private let conversion: @Sendable (
        UnsafeBufferPointer<Float>, Int, Int, UnsafeMutableBufferPointer<Float>
    ) -> Void

    public init<Converter: FilmOutputConverter>(_ converter: Converter) {
        colorSpace = converter.colorSpace
        conversion = { source, offset, count, destination in
            converter.convert(source, from: offset, count: count, into: destination)
        }
    }

    public init(
        colorSpace: FilmOutputColorSpace,
        conversion: @escaping @Sendable (
            UnsafeBufferPointer<Float>, Int, Int, UnsafeMutableBufferPointer<Float>
        ) -> Void
    ) {
        self.colorSpace = colorSpace
        self.conversion = conversion
    }

    public func convert(
        _ developed: UnsafeBufferPointer<Float>,
        from sourceOffset: Int,
        count: Int,
        into destination: UnsafeMutableBufferPointer<Float>
    ) {
        conversion(developed, sourceOffset, count, destination)
    }
}

/// Identifies the normalized pixel contract written by an output converter.
///
/// Known spaces have static values, while integrations can construct another identifier and map
/// it to their platform's ICC profile or color-space object at the container boundary.
public struct FilmOutputColorSpace: RawRepresentable, Hashable, Identifiable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        precondition(!rawValue.isEmpty, "an output color-space identifier cannot be empty")
        self.rawValue = rawValue
    }

    public var id: String { rawValue }

    public static let linearDisplayP3 = Self(rawValue: "linearDisplayP3")
    public static let displayP3 = Self(rawValue: "displayP3")
    public static let linearSRGB = Self(rawValue: "linearSRGB")
    public static let sRGB = Self(rawValue: "sRGB")
    public static let rec709 = Self(rawValue: "rec709")
    public static let linearRec2020 = Self(rawValue: "linearRec2020")
    public static let rec2020HLG = Self(rawValue: "rec2020HLG")
    /// ITU-R BT.2100 ST 2084 (PQ) in Rec.2020 primaries with BT.2408 diffuse white (`1.0 = 203 nits`).
    public static let rec2020PQ = Self(rawValue: "rec2020PQ")
    /// Cineon code values over 1023 (`CineonLog`): printing density, not a colour space.
    public static let cineonLog = Self(rawValue: "cineonLog")

    public static let builtIn: [Self] = [
        .linearDisplayP3, .displayP3, .linearSRGB, .sRGB, .rec709,
        .linearRec2020, .rec2020HLG, .rec2020PQ, .cineonLog,
    ]
}

/// Built-in conversions from the engine's developed linear Display P3 print.
public enum FilmOutputConversion: String, CaseIterable, Identifiable, FilmOutputConverter {
    /// Preserve the engine's output values and HDR relight alpha.
    case linearDisplayP3
    /// Clamp and encode Display P3 with its sRGB transfer, without an output shoulder.
    case displayP3
    /// Encode Display P3 with its sRGB transfer through a bounded material's SDR shoulder.
    case displayP3SDR
    /// Convert to linear-light sRGB without clipping out-of-gamut values.
    case linearSRGB
    /// Convert to sRGB, apply a bounded material's SDR shoulder and encode with the sRGB transfer.
    case sRGBSDR
    /// Relight HDR alpha, convert to Rec.709, apply a bounded material's SDR shoulder and the
    /// BT.709 OETF.
    case rec709SDR
    /// Convert to linear-light Rec. 2020 without clipping out-of-gamut values.
    case linearRec2020
    /// Relight HDR alpha, roll the print and encode BT.2100 HLG in Rec. 2020 primaries.
    case rec2020HLG
    /// Relight HDR alpha and encode BT.2100 ST 2084 (PQ) in Rec. 2020 primaries at BT.2408 203-nit white.
    case rec2020PQ
    /// Cineon Log's code values exactly as the medium wrote them: no primaries, shoulder or
    /// transfer, and nothing clipped (`PrintPaper.deliversCodeValues`).
    case cineonLog

    public var id: String { rawValue }

    public var colorSpace: FilmOutputColorSpace {
        switch self {
        case .linearDisplayP3: return .linearDisplayP3
        case .displayP3, .displayP3SDR: return .displayP3
        case .linearSRGB: return .linearSRGB
        case .sRGBSDR: return .sRGB
        case .rec709SDR: return .rec709
        case .linearRec2020: return .linearRec2020
        case .rec2020HLG: return .rec2020HLG
        case .rec2020PQ: return .rec2020PQ
        case .cineonLog: return .cineonLog
        }
    }

    public func convert(
        _ developed: UnsafeBufferPointer<Float>,
        from sourceOffset: Int,
        count: Int,
        into destination: UnsafeMutableBufferPointer<Float>
    ) {
        precondition(sourceOffset >= 0 && count >= 0 && count.isMultiple(of: 4))
        precondition(sourceOffset + count <= developed.count)
        precondition(count <= destination.count)
        for pixel in 0..<(count / 4) {
            let source = sourceOffset + pixel * 4
            let output = pixel * 4
            let rgb = SIMD3(developed[source], developed[source + 1],
                            developed[source + 2])
            let converted: SIMD3<Float>
            switch self {
            case .linearDisplayP3:
                converted = rgb
            case .displayP3:
                converted = encodeSRGB(rgb)
            case .displayP3SDR:
                converted = encodeSRGB(shoulder(rgb))
            case .linearSRGB:
                converted = ColorScience.linearDisplayP3ToSRGB(rgb)
            case .sRGBSDR:
                converted = encodeSRGB(shoulder(
                    ColorScience.linearDisplayP3ToSRGB(rgb)))
            case .rec709SDR:
                let relit = rgb * max(developed[source + 3], 1)
                let rec709 = ColorScience.linearDisplayP3ToSRGB(relit)
                converted = encodeRec709(shoulder(SIMD3(
                    max(rec709.x, 0), max(rec709.y, 0), max(rec709.z, 0))))
            case .linearRec2020:
                converted = displayP3ToRec2020(rgb)
            case .rec2020HLG:
                converted = encodeHLG(rgb * max(developed[source + 3], 1))
            case .rec2020PQ:
                converted = Self.encodePQFromDisplayP3(rgb * max(developed[source + 3], 1))
            case .cineonLog:
                converted = rgb
            }
            destination[output] = converted.x
            destination[output + 1] = converted.y
            destination[output + 2] = converted.z
            destination[output + 3] = self == .linearDisplayP3
                ? developed[source + 3] : 1
        }
    }

    /// ITU-R BT.2408 reference diffuse white (203 cd/m² over 10,000 cd/m² PQ ceiling).
    public static let bt2408DiffuseWhiteNits: Float = 203.0
    public static let pqPeakNits: Float = 10_000.0
    private static let pqM1: Float = 2610.0 / 16384.0
    private static let pqM2: Float = (2523.0 / 4096.0) * 128.0
    private static let pqC1: Float = 3424.0 / 4096.0
    private static let pqC2: Float = (2413.0 / 4096.0) * 32.0
    private static let pqC3: Float = (2392.0 / 4096.0) * 32.0

    /// Encodes a display-linear channel (`1.0` = 203 cd/m² diffuse white) to SMPTE ST 2084 PQ `[0, 1]`.
    public static func encodePQChannel(_ linear: Float) -> Float {
        let y = min(max(linear * (bt2408DiffuseWhiteNits / pqPeakNits), 0), 1)
        let ym1 = pow(y, pqM1)
        return pow((pqC1 + pqC2 * ym1) / (1 + pqC3 * ym1), pqM2)
    }

    /// Decodes a SMPTE ST 2084 PQ signal `[0, 1]` to display-linear (`1.0` = 203 cd/m² diffuse white).
    public static func decodePQChannel(_ pq: Float) -> Float {
        let e = min(max(pq, 0), 1)
        let ep = pow(e, 1 / pqM2)
        let num = max(ep - pqC1, 0)
        let den = max(pqC2 - pqC3 * ep, 1e-6)
        let y = pow(num / den, 1 / pqM1)
        return y * (pqPeakNits / bt2408DiffuseWhiteNits)
    }

    /// Encodes display-linear Display P3 RGB (`1.0` = 203 nits) into Rec.2020 ST 2084 PQ `[0, 1]`.
    public static func encodePQFromDisplayP3(_ displayP3: SIMD3<Float>) -> SIMD3<Float> {
        let rec2020 = ColorScience.linearDisplayP3ToRec2020(displayP3)
        return SIMD3(
            encodePQChannel(rec2020.x),
            encodePQChannel(rec2020.y),
            encodePQChannel(rec2020.z)
        )
    }

    /// Encodes display-linear Rec.2020 RGB (`1.0` = 203 nits) into ST 2084 PQ `[0, 1]`.
    public static func encodePQFromRec2020(_ rec2020: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(
            encodePQChannel(rec2020.x),
            encodePQChannel(rec2020.y),
            encodePQChannel(rec2020.z)
        )
    }

    /// Encodes display-linear Display P3 RGB (`1.0` = 203 nits) into BT.2100 HLG Rec.2020 `[0, 1]`
    /// with BT.2100 inverse OOTF (`gamma = 1.2`) so diffuse white `1.0` maps to HLG `0.75`.
    public static func encodeBT2100HLGFromDisplayP3(_ displayP3: SIMD3<Float>) -> SIMD3<Float> {
        let rec2020 = ColorScience.linearDisplayP3ToRec2020(displayP3)
        let wide = SIMD3(max(rec2020.x, 0), max(rec2020.y, 0), max(rec2020.z, 0))
        let lum = 0.2627 * wide.x + 0.6780 * wide.y + 0.0593 * wide.z
        guard lum > 1e-6 else { return .zero }
        let ootfScale = pow(lum, (1 - hlgSystemGamma) / hlgSystemGamma)
        let scene = wide * ootfScale / hlgHeadroom
        return SIMD3(hlg(scene.x), hlg(scene.y), hlg(scene.z))
    }

    private static let hlgA = HLGSceneTransfer.a
    private static let hlgB = HLGSceneTransfer.b
    private static let hlgC = HLGSceneTransfer.c
    private static let hlgSystemGamma: Float = 1.2
    private static let hlgHeadroom: Float = HLGSceneTransfer.headroom
    private static let hlgDisplayCeiling: Float = pow(hlgHeadroom, hlgSystemGamma)

    private func encodeSRGB(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(ColorScience.linearToSrgb(rgb.x),
              ColorScience.linearToSrgb(rgb.y),
              ColorScience.linearToSrgb(rgb.z))
    }

    private func encodeRec709(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        func channel(_ linear: Float) -> Float {
            let value = min(max(linear, 0), 1)
            return value < 0.018
                ? 4.5 * value
                : 1.099 * pow(value, 0.45) - 0.099
        }
        return SIMD3(channel(rgb.x), channel(rgb.y), channel(rgb.z))
    }

    /// The SDR shoulder of a material bounded by its own white: a print, a scan, a viewed
    /// negative. A transparency that carries headroom states its own knee through
    /// `FilmDisplayP3SDRConversion` and `Options.sdrShoulderKnee(for:)`.
    private func shoulder(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        let knee = FilmSDRDelivery.boundedShoulderKnee
        return SIMD3(ColorScience.displayShoulder(rgb.x, knee: knee),
                     ColorScience.displayShoulder(rgb.y, knee: knee),
                     ColorScience.displayShoulder(rgb.z, knee: knee))
    }

    /// `ColorScience`'s matrix, not a local copy of it: the six-place copy this replaces was a
    /// third spelling of the same step, and disagreed with both of the others.
    private func displayP3ToRec2020(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        ColorScience.linearDisplayP3ToRec2020(rgb)
    }

    private func encodeHLG(_ displayP3: SIMD3<Float>) -> SIMD3<Float> {
        // Roll the highlight peak in signed Display P3 so out-of-P3 print cyans/blues
        // survive the P3 -> Rec.2020 matrix before clamping at the Rec.2020 gamut floor.
        let peak = max(displayP3.x, max(displayP3.y, displayP3.z))
        let rolled: SIMD3<Float>
        if peak > 1e-6 {
            rolled = displayP3 * (Self.hdrShoulder(peak) / peak)
        } else {
            rolled = .zero
        }
        let rec2020 = displayP3ToRec2020(rolled)
        let wide = SIMD3(max(rec2020.x, 0), max(rec2020.y, 0), max(rec2020.z, 0))
        let luminance = 0.2627 * wide.x + 0.6780 * wide.y + 0.0593 * wide.z
        guard luminance > 1e-6 else { return .zero }
        let ootfScale = pow(luminance,
                            (1 - Self.hlgSystemGamma) / Self.hlgSystemGamma)
        let open = wide * ootfScale / Self.hlgHeadroom
        return SIMD3(Self.hlg(open.x), Self.hlg(open.y), Self.hlg(open.z))
    }

    private static func hlg(_ scene: Float) -> Float {
        let value = min(max(scene, 0), 1)
        return value <= 1 / 12
            ? (3 * value).squareRoot()
            : hlgA * log(12 * value - hlgB) + hlgC
    }

    /// The engine's one shoulder. The variant this replaces used a different denominator, which
    /// bought an exact fixed point at diffuse white at the cost of a slope break at the knee — and
    /// degenerated to a hard clip at `ceiling == 1`, where the SDR path lives. Diffuse white is
    /// deliberately bent a hair below reference white here, as it is on every other path.
    private static func hdrShoulder(_ value: Float) -> Float {
        ColorScience.highlightShoulder(value, ceiling: hlgDisplayCeiling)
    }
}

/// The kernel's spelling of a built-in delivery.
///
/// A `FilmOutputConverter` is a host walk over finished pixels; a `FilmOutputTransform` is the
/// same step named in the terms the `encodeOut` variants read, so the engine can take it in the
/// producing kernel and hand the caller pixels that are already delivered. Only the deliveries
/// that are a matrix, a shoulder and one of the three transfer shapes can be named this way —
/// which is why these are factories rather than a conformance, and why a caller that does not
/// find its delivery here keeps walking the frame itself.
extension FilmOutputTransform {
    /// Row-major identity: the delivery basis is already the print's own.
    public static let identityMatrix: [Float] = [1, 0, 0, 0, 1, 0, 0, 0, 1]

    /// The sRGB transfer as the power-law shape reads it:
    /// `|v| <= c4 ? |v| * c0 : c1 * pow(|v|, c2) + c3`. The same curve as
    /// `ColorScience.linearToSrgb`, which clamps its input where the kernel preserves signed
    /// components across the output matrix; both land on the same code value after quantization.
    public static let srgbCoefficients: [Float] = [
        12.92, 1.055, 1 / 2.4, -0.055, 0.0031308, 0,
    ]

    /// Display P3 with its sRGB transfer, optionally over the SDR print shoulder — the still
    /// delivery, and the one `FilmDisplayP3SDRConversion` and `FilmOutputConversion.displayP3`
    /// describe between them. `shoulderKnee` nil is the unshouldered encode.
    public static func displayP3(shoulderKnee: Float? = nil) -> FilmOutputTransform {
        FilmOutputTransform(matrix: identityMatrix, transfer: .powerLaw,
                            coefficients: srgbCoefficients,
                            premultiplied: false,
                            shoulderKnee: shoulderKnee)
    }

    /// Cineon code values as they leave the paper table: no matrix, no shoulder, no transfer.
    /// They are a signal already (`FilmOutputConversion.cineonLog`), not light to encode.
    public static let cineonLog = FilmOutputTransform(
        matrix: identityMatrix, transfer: .linear, coefficients: [1, 0, 0, 0, 0, 0],
        premultiplied: false)

    /// A still's delivery for `stock` under `options`: Display P3 over the material's SDR
    /// shoulder, or the code values themselves for a medium that delivers them.
    public static func still(_ options: FotufilmEngine.Options,
                             stock: FilmStock) -> FilmOutputTransform {
        options.paper(for: stock).deliversCodeValues ? .cineonLog
            : .displayP3(shoulderKnee: options.sdrShoulderKnee(for: stock))
    }
}

extension AnyFilmOutputConverter {
    /// The host-side counterpart of `FilmOutputTransform.still`, for rows the kernel handed
    /// back as display-linear light.
    public static func still(_ options: FotufilmEngine.Options,
                             stock: FilmStock) -> AnyFilmOutputConverter {
        options.paper(for: stock).deliversCodeValues
            ? AnyFilmOutputConverter(FilmOutputConversion.cineonLog)
            : AnyFilmOutputConverter(FilmDisplayP3SDRConversion(
                shoulderKnee: options.sdrShoulderKnee(for: stock)))
    }
}

/// Runs a built-in or client-supplied converter at the developed-print boundary.
public enum DevelopedPrintOutput {
    public static func convert<Converter: FilmOutputConverter>(
        _ developed: UnsafeBufferPointer<Float>,
        from sourceOffset: Int,
        count: Int,
        into destination: UnsafeMutableBufferPointer<Float>,
        using converter: Converter
    ) {
        converter.convert(developed, from: sourceOffset, count: count,
                          into: destination)
    }
}

/// Display-P3 SDR delivery with the material's own shoulder placement
/// (`Options.sdrShoulderKnee(for:)`), which is how FilmRender delivers every still.
public struct FilmDisplayP3SDRConversion: FilmOutputConverter {
    public let colorSpace = FilmOutputColorSpace.displayP3
    public let shoulderKnee: Float

    public init(shoulderKnee: Float) {
        self.shoulderKnee = shoulderKnee
    }

    public func convert(
        _ developed: UnsafeBufferPointer<Float>, from sourceOffset: Int,
        count: Int, into destination: UnsafeMutableBufferPointer<Float>
    ) {
        precondition(sourceOffset >= 0 && count >= 0 && count.isMultiple(of: 4))
        precondition(sourceOffset + count <= developed.count)
        precondition(count <= destination.count)
        for index in stride(from: 0, to: count, by: 4) {
            let source = sourceOffset + index
            for channel in 0..<3 {
                destination[index + channel] = ColorScience.linearToSrgb(
                    ColorScience.displayShoulder(
                        developed[source + channel], knee: shoulderKnee))
            }
            destination[index + 3] = 1
        }
    }
}
