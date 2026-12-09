import Foundation
import FotufilmHalide

/// A scanned negative's scan made ready for the editor by the engine's kernels: the light
/// source's unevenness divided out, then, for a scan read without a film, its plain positive.
public enum NegativeScanPreparation {
    /// `rgba`, interleaved linear Rec. 2020, evened under `light`, cells of interleaved linear
    /// RGB gains (`NegativeLightFrame`), then read by `plain` when given. Alpha is kept.
    public static func prepare(_ rgba: inout [Float], width: Int, height: Int,
                               light: (width: Int, height: Int, gains: [Float])?,
                               plain: PlainNegativeScan?) throws {
        guard width > 0, height > 0, rgba.count == width * height * 4 else { throw Failure.unprepared }
        try rgba.withUnsafeMutableBufferPointer {
            try prepare($0, width: width, height: height, light: light, plain: plain)
        }
    }

    /// `prepare` on rows held elsewhere, in place: a band of a scene as it is laid down, read by
    /// `plain`, or a whole scan evened under `light`.
    public static func prepare(_ rgba: UnsafeMutableBufferPointer<Float>, width: Int, height: Int,
                               light: (width: Int, height: Int, gains: [Float])?,
                               plain: PlainNegativeScan?) throws {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { throw Failure.unprepared }
        let light = light.flatMap {
            $0.width > 0 && $0.height > 0 && $0.gains.count == $0.width * $0.height * 3 ? $0 : nil
        }
        guard light != nil || plain != nil else { return }
        if let plain, plain.needsDenoise {
            // Apply flat-field light correction first (if present) so the density-space denoiser
            // sees an even illumination field before the Plain positive conversion.
            if let light {
                try prepare(rgba, width: width, height: height, light: light, plain: nil)
            }
            NegativeScanDenoise.filterLinearScanRGBA(
                rgba, width: width, height: height,
                border: plain.border, flare: plain.flare,
                chroma: plain.chromaDenoise, luma: plain.lumaDenoise,
                detail: plain.denoiseDetail, size: plain.denoiseSize)
            var denoisedPlain = plain
            denoisedPlain.chromaDenoise = 0
            denoisedPlain.lumaDenoise = 0
            try prepare(rgba, width: width, height: height, light: nil, plain: denoisedPlain)
            return
        }
        var parameters: [Float] = [light == nil ? 0 : 1, plain == nil ? 0 : 1, 1, 1, 1, 1, 1, 1, 0,
                                   1, 0, 0, 0, 1, 0, 0, 0, 1]
        parameters += plain.map(Self.packedLight) ?? [0, 0, 0, 0, 1, 1, 1]
        if let plain {
            for c in 0..<3 {
                parameters[2 + c] = plain.border[c] - plain.flare[c]
                parameters[5 + c] = plain.gains[c]
                for k in 0..<3 { parameters[9 + 3 * c + k] = plain.weights[c][k] }
            }
            parameters[8] = plain.reference
        }
        let gains = light?.gains ?? [1, 1, 1]
        let status = gains.withUnsafeBufferPointer { gains in
            fotufilm_scan_prepare(rgba.baseAddress, rgba.baseAddress, Int32(width), Int32(height),
                                  gains.baseAddress, Int32(light?.width ?? 1),
                                  Int32(light?.height ?? 1), parameters)
        }
        guard status == 0 else { throw Failure.unprepared }
    }

    /// The last seven of the kernel's parameters for `plain`: the scan's stray light, the toe's
    /// light, and each channel's light scale.
    public static func packedLight(_ plain: PlainNegativeScan) -> [Float] {
        let scales = plain.lightScales
        return [plain.flare.x, plain.flare.y, plain.flare.z, plain.toeLight,
                scales.x, scales.y, scales.z]
    }

    public enum Failure: LocalizedError {
        case unprepared
        public var errorDescription: String? { "The scan could not be prepared." }
    }
}
