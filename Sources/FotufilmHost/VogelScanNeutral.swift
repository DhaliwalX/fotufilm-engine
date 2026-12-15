import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmEditModel)
import FotufilmEditModel
#endif

/// Measure residual green in a positive made with the chosen paper. Work in
/// CIE L*a*b* so the correction leaves lightness and the yellow/blue axis alone.
enum VogelScanNeutral {
    static func applies(to negative: WebNativeEdit.Negative, paper: PrintPaper) -> Bool {
        negative.readsModel && negative.balanceMode == .frame
            && negative.neutral == nil && negative.shadowNeutral == nil
            && negative.resolvedBalanceStrength > 0
            && (paper == .screen || paper == .ektacolorEdge)
    }

    typealias ReadScan = (Range<Int>, UnsafeMutableBufferPointer<Float>) -> Void

    /// A bounded, nonrecursive render through the same developer as the final print.
    static func measure(_ scan: [Float], width: Int, height: Int, strength: Float,
                        render: (Int, Int, ReadScan, UnsafeMutableRawPointer) throws -> Bool)
        rethrows -> SIMD3<Float> {
        let step = max(1, (max(width, height) + 383) / 384)
        let w = width / step, h = height / step
        guard min(w, h) >= 8 else { return .zero }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let metered = try pixels.withUnsafeMutableBytes { bytes in
            try render(w, h, { rows, dst in
                for (j, y) in rows.enumerated() {
                    let offset = (y * step + step / 2) * width + step / 2
                    for x in 0..<w {
                        let source = 4 * (offset + x * step)
                        let dest = 4 * (j * w + x)
                        for c in 0..<4 { dst[dest + c] = scan[source + c] }
                    }
                }
            }, bytes.baseAddress!)
        }
        return metered ? estimate(pixels, width: w, height: h, strength: strength) : .zero
    }

    // Keep the existing C ABI. The three high bytes of delivery_flags hold
    // tenths of a* in increasing lightness order. Zero is an exact bypass.
    static func deliveryFlags(_ correction: SIMD3<Float>) -> UInt32 {
        var flags: UInt32 = 0
        for i in 0..<3 where correction[i].isFinite {
            let code = UInt32((min(6, max(0, correction[i])) * 10).rounded())
            flags |= code << (8 * (i + 1))
        }
        return flags == 0 ? 0 : flags | (1 << 7)
    }

    private static let linear: [Double] = (0...255).map { i in
        let c = Double(i) / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    /// Display P3, RGBA8. Each of the 8 × 8 tiles can contribute one median
    /// per band. Require broad spatial support before adjusting any band.
    static func estimate(_ rgba: [UInt8], width: Int, height: Int, strength: Float) -> SIMD3<Float> {
        guard width > 0, height > 0, rgba.count == width * height * 4, strength > 0 else { return .zero }
        func f(_ t: Double) -> Double { t > 0.008856452 ? cbrt(t) : 7.787037 * t + 16.0 / 116.0 }
        let tiles = 64
        var groups = Array(repeating: [Double](), count: 3 * tiles)
        for y in 0..<height {
            for x in 0..<width {
                let p = 4 * (y * width + x)
                let r = linear[Int(rgba[p])], g = linear[Int(rgba[p+1])], b = linear[Int(rgba[p+2])]
                let fy = f(0.2289746*r + 0.6917385*g + 0.0792869*b)
                let light = 116*fy - 16
                guard light > 7, light < 72 else { continue }
                let a = 500 * (f((0.4865709*r + 0.2656677*g + 0.1982173*b) / 0.95045593) - fy)
                let yellow = 200 * (fy - f((0.0451134*g + 1.0439444*b) / 1.08905775))
                guard abs(a) < 10, abs(yellow) < 7 else { continue }
                let band = light < 23 ? 0 : (light < 45 ? 1 : 2)
                groups[band * tiles + y * 8 / height * 8 + x * 8 / width].append(a)
            }
        }
        var corrections = SIMD3<Float>.zero
        for band in 0..<3 {
            var representatives = [Double]()
            let threshold = max(6, width * height / (tiles * 40))
            for t in 0..<tiles {
                let values = groups[band * tiles + t]
                if values.count >= threshold { representatives.append(values.sorted()[values.count / 2]) }
            }
            let n = representatives.count
            guard n >= 5 else { continue }
            representatives.sort()
            let center = representatives[n / 2]
            let support = Double(representatives.filter { $0 < -0.5 }.count) / Double(n)
            let confidence = min(1, Double(n - 4) / 7) * min(1, max(0, (support - 0.50) / 0.30))
            let amount = min(6, max(0, -center - 0.35)) * confidence * min(1, Double(strength) / 0.75)
            corrections[band] = Float(amount)
        }
        return corrections
    }
}
