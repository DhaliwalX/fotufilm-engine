import Foundation

/// A scanned negative's light controls, acting on its print: the developed film is already there,
/// so what the editor's light controls do to a photograph's scene they do to the picture the
/// print makes. Gains first, then highlights and shadows move the bright and the dark ends of the
/// print's luminance on their own, then saturation and vibrance, all on display-linear Display P3
/// before the grade. Tone scales the three channels together, so it never shifts a hue, and its
/// curve always rises, so no tone passes another.
///
/// Packed at FOTUFILM_CONFIG_PRINT_FINISH and read only by a print span with density input; the
/// Halide stage (`print_finish` in Graph/Frame.h) mirrors `apply` expression for expression.
public struct PrintFinish: Equatable, Sendable {
    /// Linear gains on the printed light.
    public var gains: SIMD3<Float>
    /// −1...1 each.
    public var highlights: Float
    public var shadows: Float
    /// Chroma multiplier about each pixel's luminance; 1 is untouched.
    public var saturation: Float
    /// Signed chroma boost weighted toward the least colourful pixels, −1...1.
    public var vibrance: Float

    public init(gains: SIMD3<Float> = .one, highlights: Float = 0, shadows: Float = 0,
                saturation: Float = 1, vibrance: Float = 0) {
        self.gains = gains
        self.highlights = highlights
        self.shadows = shadows
        self.saturation = saturation
        self.vibrance = vibrance
    }

    public static let neutral = PrintFinish()

    public var isNeutral: Bool { self == .neutral }

    /// FOTUFILM_CONFIG_PRINT_FINISH: every value as its offset from neutral, so a configuration
    /// that never wrote the slots leaves the print as it is.
    public var packed: [Float] {
        [gains.x - 1, gains.y - 1, gains.z - 1, highlights, shadows, saturation - 1, vibrance]
    }

    /// Mid-grey, about which the ends are measured.
    public static let pivot: Float = 0.18
    /// Highlights and shadows at full move their end by this many stops, easing in over the reach.
    public static let endStops: Float = 0.75
    /// Stops above mid-grey over which highlights ease in: diffuse white sits 2.3 stops up.
    public static let highlightReach: Float = 3
    /// Stops below mid-grey over which shadows ease in.
    public static let shadowReach: Float = 4
    /// Display P3 luminance.
    public static let luminance = SIMD3<Float>(0.2289746, 0.6917385, 0.0792869)

    /// 0 at and below 0, rising smoothly to 1 at 1.
    static func ease(_ t: Float) -> Float {
        let x = min(max(t, 0), 1)
        return x * x * (3 - 2 * x)
    }

    /// One display-linear Display P3 value finished.
    public func apply(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        var light = rgb * gains
        let y = (light * Self.luminance).sum()
        if y > 1e-6 {
            let stops = log2(y / Self.pivot)
            let moved = highlights * Self.endStops * Self.ease(stops / Self.highlightReach)
                + shadows * Self.endStops * Self.ease(-stops / Self.shadowReach)
            light *= pow(2, moved)
        }
        let luma = (light * Self.luminance).sum()
        let peak = light.max()
        let colourfulness = (peak - light.min()) / max(peak, 1e-6)
        let chroma = saturation * (1 + vibrance * (1 - colourfulness))
        return luma + chroma * (light - luma)
    }

    /// Exact inverse of `apply(_:)` on a display-linear Display P3 luminance scalar (for neutral
    /// prints where gains are uniform or luminance-only).
    public func invertLuminance(_ outputLuminance: Float) -> Float {
        guard !isNeutral, outputLuminance.isFinite, outputLuminance > 0 else {
            return max(outputLuminance, 0)
        }
        let gainLuma = max((gains * Self.luminance).sum(), 1e-4)
        var lo: Float = 0, hi: Float = max(outputLuminance / gainLuma * 4, 2)
        for _ in 0..<36 {
            let mid = (lo + hi) * 0.5
            let y = (apply(SIMD3(repeating: mid)) * Self.luminance).sum()
            if y < outputLuminance { lo = mid } else { hi = mid }
        }
        return (lo + hi) * 0.5
    }

    /// Inverse of `apply(_:)` on a display-linear Display P3 RGB triplet, recovering the pre-finish
    /// paper output before scanned-negative tone/chroma finish. Returns nil if saturation is zero
    /// (uninvertible chroma crush) or any gain is non-positive.
    public func invert(_ finished: SIMD3<Float>) -> SIMD3<Float>? {
        guard !isNeutral else { return finished }
        guard gains.x > 1e-5, gains.y > 1e-5, gains.z > 1e-5, saturation > 1e-3 else { return nil }
        let targetLuma = max((finished * Self.luminance).sum(), 1e-6)
        // 1. Invert chroma scaling (saturation + vibrance) about `targetLuma`:
        //    `finished = targetLuma + chroma(light) * (light - targetLuma)`, so `light` lies along
        //    the ray `targetLuma + k * (finished - targetLuma)` with `k > 0`.
        let diff = finished - SIMD3(repeating: targetLuma)
        let light: SIMD3<Float>
        if max(abs(diff.x), max(abs(diff.y), abs(diff.z))) < 1e-6 {
            light = SIMD3(repeating: targetLuma)
        } else {
            var lo: Float = 0, hi: Float = 1 / max(saturation * 0.1, 1e-3)
            // Keep `targetLuma + k * diff >= 0` on all channels.
            for c in 0..<3 where diff[c] < -1e-6 {
                hi = min(hi, -targetLuma / diff[c])
            }
            func scaleResidual(_ k: Float) -> Float {
                let cand = SIMD3(repeating: targetLuma) + k * diff
                let peak = cand.max()
                let col = (peak - cand.min()) / max(peak, 1e-6)
                let chroma = saturation * (1 + vibrance * (1 - col))
                return k * chroma - 1
            }
            for _ in 0..<32 {
                let mid = (lo + hi) * 0.5
                if scaleResidual(mid) < 0 { lo = mid } else { hi = mid }
            }
            light = SIMD3(repeating: targetLuma) + ((lo + hi) * 0.5) * diff
        }
        // 2. Invert highlights/shadows luminance curve via bisection on pre-tone luminance `y0`.
        let yAfter = max((light * Self.luminance).sum(), 1e-6)
        var loY: Float = 0, hiY: Float = max(yAfter * 4, 2)
        for _ in 0..<36 {
            let mid = (loY + hiY) * 0.5
            let stops = log2(max(mid, 1e-6) / Self.pivot)
            let moved = highlights * Self.endStops * Self.ease(stops / Self.highlightReach)
                + shadows * Self.endStops * Self.ease(-stops / Self.shadowReach)
            if mid * pow(2, moved) < yAfter { loY = mid } else { hiY = mid }
        }
        let y0 = (loY + hiY) * 0.5
        let preTone = light * (y0 / yAfter)
        // 3. Divide out linear gains.
        return SIMD3(preTone.x / gains.x, preTone.y / gains.y, preTone.z / gains.z)
    }
}
