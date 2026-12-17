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
        // A build without the scan kernels (-3) reads the scan with their Swift references.
        if status == -3 {
            prepareWithoutKernels(rgba, width: width, height: height, light: light, plain: plain)
            return
        }
        guard status == 0 else { throw Failure.unprepared }
    }

    /// `prepare` without the kernels, as their Swift references read the scan: the light source
    /// divided out in linear sRGB as `NegativeLightFrame.gain` interpolates it, then the plain
    /// reading `PlainNegativeScan.light(of:)`. Denoise is `prepare`'s and is not repeated here.
    public static func prepareWithoutKernels(_ rgba: UnsafeMutableBufferPointer<Float>,
                                             width: Int, height: Int,
                                             light: (width: Int, height: Int, gains: [Float])?,
                                             plain: PlainNegativeScan?) {
        guard width > 0, height > 0, rgba.count >= width * height * 4,
              let base = rgba.baseAddress else { return }
        let light = light.flatMap {
            $0.width > 0 && $0.height > 0 && $0.gains.count == $0.width * $0.height * 3 ? $0 : nil
        }
        guard light != nil || plain != nil else { return }
        let pixels = UncheckedPointer(base)
        DispatchQueue.concurrentPerform(iterations: height) { y in
            let row = pixels.base + y * width * 4
            for x in 0..<width {
                let p = row + x * 4
                var sample = SIMD3(p[0], p[1], p[2])
                if let light {
                    let gain = lightGain(light, x: (Float(x) + 0.5) / Float(width),
                                         y: (Float(y) + 0.5) / Float(height))
                    sample = ColorScience.linearSRGBToRec2020(
                        AutomaticNegativeScan.rec2020ToSRGB(sample) / gain)
                }
                if let plain { sample = plain.light(of: sample) }
                p[0] = sample.x; p[1] = sample.y; p[2] = sample.z
            }
        }
    }

    /// The light's gains at a unit point of the frame: bilinear between cell centres, the edges
    /// holding their outermost cell (`NegativeLightFrame.gain`).
    private static func lightGain(_ light: (width: Int, height: Int, gains: [Float]),
                                  x: Float, y: Float) -> SIMD3<Float> {
        let fx = min(max(x * Float(light.width) - 0.5, 0), Float(light.width - 1))
        let fy = min(max(y * Float(light.height) - 0.5, 0), Float(light.height - 1))
        let x0 = Int(fx), y0 = Int(fy)
        let x1 = min(x0 + 1, light.width - 1), y1 = min(y0 + 1, light.height - 1)
        let tx = fx - Float(x0), ty = fy - Float(y0)
        func cell(_ cx: Int, _ cy: Int) -> SIMD3<Float> {
            let i = (cy * light.width + cx) * 3
            return SIMD3(light.gains[i], light.gains[i + 1], light.gains[i + 2])
        }
        let top = cell(x0, y0) * (1 - tx) + cell(x1, y0) * tx
        let bottom = cell(x0, y1) * (1 - tx) + cell(x1, y1) * tx
        return top * (1 - ty) + bottom * ty
    }

    /// Rows written from concurrent iterations, each its own.
    private struct UncheckedPointer: @unchecked Sendable {
        let base: UnsafeMutablePointer<Float>
        init(_ base: UnsafeMutablePointer<Float>) { self.base = base }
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
