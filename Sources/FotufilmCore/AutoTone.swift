import Foundation

/// Auto tone read off the developed picture: exposure, highlights and shadows predicted from a
/// small render of the frame through the chosen film and output medium with those three at zero.
///
/// The measurement and the three linear fits are RAWmakase's (MIT, see THIRD_PARTY_NOTICES.md),
/// which fitted them to Lightroom's Auto. RAWmakase reads its own digital rendering; reading the
/// film's instead is what lets each stock and paper move the answer. `AutoAdjustment` is the other
/// solve: it places the scene inside the film's latitude without developing it.
public enum AutoTone {
    public struct Estimate: Equatable, Sendable {
        /// Exposure compensation, in stops, -5...5.
        public var exposureEV: Float
        /// -1...0.
        public var highlights: Float
        /// 0...1.
        public var shadows: Float
    }

    /// Long edge of the measured render, in pixels.
    public static let analysisEdge = 1024

    /// Develops a proxy of a scene-linear interleaved RGBA frame and reads the estimate from it.
    /// What the estimate sets is zeroed for the measurement, and so are grain and the finishing
    /// controls, which would otherwise be metered and cancelled: saturation, vibrance, Scan
    /// Exposure, highlight and shadow detail, the grade and the print finish. The film, medium
    /// and everything else apply.
    public static func solve(
        linearRGBA: [Float], width: Int, height: Int, stock: FilmStock,
        options: FotufilmEngine.Options
    ) throws -> Estimate {
        var neutral = options
        neutral.exposureEV = 0
        neutral.highlights = 0
        neutral.shadows = 0
        neutral.grainScale = 0
        neutral.saturation = 1
        neutral.vibrance = 0
        neutral.screenExposureEV = 0
        neutral.highlightDetail = 0
        neutral.shadowDetail = 0
        neutral.grade = .neutral
        neutral.printFinish = .neutral
        let scene = proxy(linearRGBA: linearRGBA, width: width, height: height)
        let engine = FotufilmEngine(stock: stock, options: neutral)
        let print = try engine.processChecked(
            linearRGB: scene,
            cpuMemoryBudget: engine.cpuMemoryBudget(width: scene.width, height: scene.height))
        return estimate(displayLinearP3: print)
    }

    /// The fits, on a render in linear Display P3 (the engine's output). Statistics are taken as
    /// RAWmakase takes them: on sRGB-encoded values clipped to 0...1.
    public static func estimate(displayLinearP3 image: ImageBuffer) -> Estimate {
        let count = image.pixelCount
        guard count > 0 else { return Estimate(exposureEV: 0, highlights: 0, shadows: 0) }
        var luma = [Float](repeating: 0, count: count)
        var peak = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let rgb = ColorScience.linearDisplayP3ToSRGB(
                SIMD3(image.planes[0][i], image.planes[1][i], image.planes[2][i]))
            func encoded(_ value: Float) -> Float {
                value.isFinite ? ColorScience.linearToSrgb(min(max(value, 0), 1)) : 0
            }
            let r = encoded(rgb.x), g = encoded(rgb.y), b = encoded(rgb.z)
            luma[i] = 0.2126 * r + 0.7152 * g + 0.0722 * b
            peak[i] = max(r, g, b)
        }
        luma.sort()
        peak.sort()
        func at(_ values: [Float], _ q: Float) -> Float {
            values[Int((Float(values.count - 1) * q).rounded())]
        }
        func rounded(_ value: Float, _ low: Float, _ high: Float, steps: Float = 1) -> Float {
            (min(max(value, low), high) * steps).rounded() / steps
        }
        return Estimate(
            exposureEV: rounded(2.22 - 2.13 * at(luma, 0.40) - 1.52 * at(luma, 0.99),
                                -5, 5, steps: 100),
            highlights: rounded(-36 - 51.9 * at(luma, 0.90) + 26.9 * at(peak, 0.25), -100, 0) / 100,
            shadows: rounded(54.4 - 41.5 * at(peak, 0.10), 0, 100) / 100)
    }

    /// Box average down to `analysisEdge`; a smaller frame is copied as it is.
    static func proxy(linearRGBA: [Float], width: Int, height: Int) -> ImageBuffer {
        let long = max(width, height)
        let scale = min(1, Float(analysisEdge) / Float(max(long, 1)))
        let outWidth = max(1, Int((Float(width) * scale).rounded()))
        let outHeight = max(1, Int((Float(height) * scale).rounded()))
        var result = ImageBuffer(width: outWidth, height: outHeight)
        for y in 0..<outHeight {
            let rows = (y * height / outHeight)..<max((y + 1) * height / outHeight,
                                                      y * height / outHeight + 1)
            for x in 0..<outWidth {
                let columns = (x * width / outWidth)..<max((x + 1) * width / outWidth,
                                                           x * width / outWidth + 1)
                var sum = SIMD3<Float>(repeating: 0)
                for row in rows {
                    for column in columns {
                        let i = (row * width + column) * 4
                        let sample = SIMD3(linearRGBA[i], linearRGBA[i + 1], linearRGBA[i + 2])
                        // A non-finite sample is darkness, as the full render treats it.
                        for c in 0..<3 where sample[c].isFinite { sum[c] += sample[c] }
                    }
                }
                let mean = sum / Float(rows.count * columns.count)
                for c in 0..<3 { result.planes[c][y * outWidth + x] = mean[c] }
            }
        }
        return result
    }
}
