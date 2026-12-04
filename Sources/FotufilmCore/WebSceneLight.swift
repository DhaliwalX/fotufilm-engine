import Foundation

/// Build-time export of the native exposure-domain reconstruction. The browser integrates
/// these shared spectra under the capture light; no per-temperature film packs are needed.
public enum WebSceneLight {
    // Each cell carries a signed reconstructed spectrum, then two spectral-locus
    // band indices and their luminance weights. Clamp the integrated continuation,
    // not its individual bands, before adding the monochromatic contribution.
    public static let stride = SpectralGrid.count + 4

    public static func geometry() -> [Float]? {
        let bands = SpectralGrid.count
        let d = SpectralLUT.exposureDimension, slices = SpectralLUT.exposureSlices
        var values = [Float](repeating: 0, count: d * d * d * stride)
        if let prior = ReflectancePriorTable.shared {
            for face in 0..<SpectralLUT.exposureFaces {
                for slice in 0..<slices {
                    let z = face * slices + slice
                    for v in 0..<d {
                        for u in 0..<d {
                            let offset = ((z * d + v) * d + u) * stride
                            let light = prior.nodeLight(face: face, slice: slice, v: v, u: u)
                            values.replaceSubrange(offset..<(offset + bands), with: light)
                        }
                    }
                }
            }
            return values
        }
        guard let model = MeasuredReflectanceTable.shared else { return nil }
        func spectrum(_ rgb: SIMD3<Float>) -> [Float] {
            let peak = max(rgb.x, rgb.y, rgb.z)
            guard peak > 0 else { return [Float](repeating: 0, count: bands) }
            let radiance = peak / SpectralRuntime.reconstructionAnchor
            return model.reflectance(rgb / radiance).map { $0 * radiance }
        }
        var cell = [Float](repeating: 0, count: stride)
        for face in 0..<SpectralLUT.exposureFaces {
            for v in 0..<d {
                for u in 0..<d {
                    let point = SpectralLUT.exposureNodePoint(face: face, v: v, u: u)
                    let light = SpectralRuntime.sceneLight(ColorScience.linearExposureDomainToRec2020(point))
                    for index in cell.indices { cell[index] = 0 }
                    switch light {
                    case .none: break
                    case .reflectance(let rgb):
                        let s = spectrum(rgb)
                        for b in 0..<bands { cell[b] = s[b] }
                    case .extrapolated(let faceRGB, let mirror, let slopeScale):
                        let a = spectrum(faceRGB), b = spectrum(mirror)
                        for band in 0..<bands { cell[band] = a[band] + (a[band] - b[band]) * slopeScale }
                    case .locus(let mono):
                        let a = spectrum(mono.face), b = spectrum(mono.mirror)
                        for band in 0..<bands {
                            cell[band] = (1 - mono.share) * (a[band] + (a[band] - b[band]) * mono.slopeScale)
                        }
                        cell[bands] = Float(mono.lowerBand)
                        cell[bands + 1] = Float(mono.upperBand)
                        cell[bands + 2] = mono.share * mono.luminance * (1 - mono.upperShare)
                            / max(SpectralGrid.yBar[mono.lowerBand], 1e-12)
                        cell[bands + 3] = mono.share * mono.luminance * mono.upperShare
                            / max(SpectralGrid.yBar[mono.upperBand], 1e-12)
                    }
                    for slice in 0..<slices {
                        let z = face * slices + slice
                        let offset = ((z * d + v) * d + u) * stride
                        values.replaceSubrange(offset..<(offset + stride), with: cell)
                    }
                }
            }
        }
        return values
    }

    public static func catalog(stocks supplied: [(String, FilmStock)]) -> [String: Any] {
        let stocks: [[String: Any]] = supplied.map { id, stock in
            let rows = Array(stock.spectralProfile.layerSensitivity.prefix(3))
                + (stock.donorLayers.first.map { [$0.sensitivity] } ?? [])
            let reference = SpectralRuntime.filmReferenceIlluminant(for: stock)
            let referenceY = Illuminant.luminance(reference)
            let denominators = rows.map { row in
                (0..<SpectralGrid.count).reduce(Float(0)) {
                    $0 + reference[$1] / referenceY * row[$1]
                }
            }
            return ["id": id, "sensitivity": rows, "denominators": denominators]
        }
        return ["version": 2, "dimension": SpectralRuntime.lutDimension,
                "bands": SpectralGrid.count, "stride": stride,
                "wavelengths": SpectralGrid.wavelengths, "yBar": SpectralGrid.yBar,
                "daylight": [Illuminant.s0, Illuminant.s1, Illuminant.s2], "stocks": stocks]
    }
}
