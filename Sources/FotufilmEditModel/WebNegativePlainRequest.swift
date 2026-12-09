import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// Reads a scanned negative without a film, as Normal reads one (`PlainNegativeScan`), from what
/// its frame measures and what its edit says of the scan. The browser's scan preparation takes
/// the result as it is.
public struct WebNegativePlainRequest: Decodable {
    public let negative: WebProfileRequest.Negative

    /// The plain reading as the scan preparation's kernel takes it (`PlainNegativeScan`).
    struct Result: Codable, Equatable {
        /// Clear film net of the scan's stray light.
        let border: [Float]
        let gains: [Float]
        let reference: Float
        /// Rows the read channels, columns the scan's densities over the clear film.
        let weights: [[Float]]
        /// The scan's stray light, the toe's light and each channel's light scale
        /// (`NegativeScanPreparation.packedLight`).
        let flare: [Float]
        let toe: Float
        let scale: [Float]
        let chromaDenoise: Float?
        let lumaDenoise: Float?
        let denoiseDetail: Float?
        let denoiseSize: Float?
        let diagnostics: ApproximateNegativeScan.Diagnostics?

        init(_ plain: PlainNegativeScan, diagnostics: ApproximateNegativeScan.Diagnostics? = nil) {
            let values = { (v: SIMD3<Float>) in [v.x, v.y, v.z] }
            border = values(plain.border - plain.flare)
            gains = values(plain.gains)
            reference = plain.reference
            weights = plain.weights.map(values)
            flare = values(plain.flare)
            toe = plain.toeLight
            scale = values(plain.lightScales)
            chromaDenoise = plain.chromaDenoise > 0.001 ? plain.chromaDenoise : nil
            lumaDenoise = plain.lumaDenoise > 0.001 ? plain.lumaDenoise : nil
            denoiseDetail = plain.needsDenoise ? plain.denoiseDetail : nil
            denoiseSize = plain.needsDenoise ? plain.denoiseSize : nil
            self.diagnostics = diagnostics
        }
    }

    public func prepare() throws -> Data {
        let measured = try negative.measured()
        let preConverted = (negative.anchorRGB?.count == 3)
        let effBorder = preConverted
            ? measured.border
            : measured.edit.effectiveBorder(
                measured.border, stock: nil, source: negative.source, flare: measured.flare,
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
        let plain = measured.edit.plain(
            border: effBorder, denseEnd: shifted(measured.denseEnd),
            average: shifted(measured.average),
            source: negative.source, flare: measured.flare)
        let anchorVec: SIMD3<Float> = {
            if let a = negative.anchorRGB, a.count == 3, a.allSatisfy(\.isFinite) {
                return SIMD3(a[0], a[1], a[2])
            }
            return measured.border
        }()
        let frameLightVec: SIMD3<Float>? = {
            if let fl = negative.frameLight, fl.count == 3, fl.allSatisfy(\.isFinite) {
                return SIMD3(fl[0], fl[1], fl[2])
            }
            return nil
        }()
        let diag = measured.edit.plainDiagnostics(
            border: effBorder, anchorRGB: anchorVec,
            denseEnd: shifted(measured.denseEnd), average: shifted(measured.average),
            midtone: shifted(measured.midtone), source: negative.source,
            flare: measured.flare, frameLight: frameLightVec,
            holderDetected: negative.holder != nil)
        return try JSONEncoder().encode(Result(plain, diagnostics: diag))
    }
}
