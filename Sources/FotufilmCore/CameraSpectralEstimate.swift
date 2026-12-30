import Foundation

/// Sensitivities for a camera nobody has measured, read out of the colour matrices its RAW files
/// are decoded with. A matrix is what the sensitivities do to reflectances, so a camera's two —
/// one under lamp light, one under daylight — say which mix of the measured cameras it behaves
/// like, and the mix is the estimate.
///
/// The measured cameras are the prior: a Gaussian on their mean and covariance. The two matrices
/// are the observation, with the scatter between decoders' matrices and this engine's own fits as
/// its noise. Were they linear in the sensitivities, the posterior mean would be a weighted sum of
/// the measured cameras, its weights one 12×12 solve. They nearly are, so it is solved twice: once
/// about the average camera, and once about the answer.
extension CameraSpectralProfile {
    /// Twelve numbers hold two white-preserving matrices: each row adds up to one, so its last
    /// value follows from the first two. Daylight first.
    private static let observationCount = 12

    /// What decoders' matrices differ by from `dualIlluminantMatrices()` of the same camera, over
    /// the measured cameras: their makers weigh saturated colours otherwise than this engine's fit.
    private static let decoderBias: [Double] = [
        -0.024, 0.021, -0.011, 0.043, -0.045, 0.135,
        0.167, -0.193, -0.025, 0.104, -0.075, 0.223,
    ]

    /// The covariance of that difference, lower triangle by rows, in units of 1e-5.
    private static let decoderCovariance: [Double] = [
        429,
        -462, 672,
        73, -46, 86,
        9, -17, -106, 331,
        47, -32, 36, -51, 49,
        -140, 162, -20, 9, -51, 187,
        335, -483, 25, 5, 1, -146, 533,
        -379, 617, -4, -20, 12, 136, -591, 767,
        141, -163, 87, -157, 43, -59, 154, -166, 166,
        60, -116, -112, 328, -60, -35, 165, -150, -140, 490,
        24, 16, 61, -106, 66, -70, -39, 68, 75, -140, 154,
        -217, 185, -60, 33, -84, 268, -202, 142, -109, -18, -134, 511,
    ]

    /// How unlike the measured cameras a pair of matrices may be, as a squared Mahalanobis
    /// distance. The measured cameras' own come to 6 at the median and phones' to 80; channels in
    /// another order, or a matrix that is no camera's, to hundreds.
    private static let farthest = 150.0

    private static func observation(_ matrices: DualIlluminantMatrices) -> [Double] {
        (matrices.daylight + matrices.tungsten).flatMap { [Double($0.x), Double($0.y)] }
    }

    /// The estimate for a camera whose RAW files are decoded with `matrices`: white-balanced
    /// camera RGB to linear Rec. 2020. Nil where they are no such matrices, or resemble no
    /// measured camera.
    public static func estimated(id: String, from matrices: DualIlluminantMatrices)
        -> CameraSpectralProfile? {
        estimated(id: id, from: matrices, among: CameraSpectralProfileStore.bundledProfiles)
    }

    static func estimated(id: String, from matrices: DualIlluminantMatrices,
                          among measured: [CameraSpectralProfile]) -> CameraSpectralProfile? {
        let rows = matrices.daylight + matrices.tungsten
        guard measured.count > observationCount,
              rows.allSatisfy({ abs($0.sum() - 1) < 0.05 }) else { return nil }
        let count = observationCount, scale = 1 / Double(measured.count - 1)

        // Only a channel's shape is in question: its level is the white balance's.
        var shapes = measured.map { profile in
            profile.sensitivity.flatMap { channel -> [Double] in
                let sum = max(Double(channel.reduce(0, +)), 1e-12)
                return channel.map { Double($0) / sum }
            }
        }
        let average = mean(shapes)
        for i in shapes.indices { for k in average.indices { shapes[i][k] -= average[k] } }

        func camera(_ weights: [Double]) -> CameraSpectralProfile {
            var mixed = average
            for (shape, weight) in zip(shapes, weights) where weight != 0 {
                for k in mixed.indices { mixed[k] += weight * shape[k] }
            }
            let sensitivity = (0..<3).map { channel -> [Float] in
                let values = mixed[(channel * SpectralGrid.count)...].prefix(SpectralGrid.count)
                let peak = max(values.max() ?? 0, 1e-12)
                return values.map { Float(max($0, 0) / peak) }
            }
            return CameraSpectralProfile(id: id, gridSensitivity: sensitivity)
        }
        let training = trainingReflectances()
        let light = Illuminant.daylight(kelvin: DualIlluminantMatrices.daylightKelvin)
        func seen(_ weights: [Double]) -> [Double] {
            let camera = camera(weights)
            return observation(DualIlluminantMatrices(
                tungsten: camera.matrixToRec2020(illuminant: Illuminant.a, training: training),
                daylight: camera.matrixToRec2020(illuminant: light, training: training)))
        }

        let observed = zip(observation(matrices), decoderBias).map { $0 - $1 }
        var weights = [Double](repeating: 0, count: measured.count)
        /// The weights, where the matrices are `expected` at the present ones and move by
        /// `response` with each; and how surprising the observation is there.
        func solved(expected: [Double], response: [[Double]]) -> (weights: [Double], surprise: Double)? {
            var covariance = [[Double]](repeating: [Double](repeating: 0, count: count), count: count)
            for i in 0..<count {
                for j in 0...i {
                    let value = response.reduce(0) { $0 + $1[i] * $1[j] } * scale
                        + decoderCovariance[i * (i + 1) / 2 + j] * 1e-5
                    covariance[i][j] = value
                    covariance[j][i] = value
                }
            }
            let residual = (0..<count).map { k in
                observed[k] - expected[k] + zip(response, weights).reduce(0) { $0 + $1.0[k] * $1.1 }
            }
            guard residual.allSatisfy(\.isFinite), let x = solve(covariance, residual) else { return nil }
            return (response.map { row in zip(row, x).reduce(0) { $0 + $1.0 * $1.1 } * scale },
                    zip(residual, x).reduce(0) { $0 + $1.0 * $1.1 })
        }

        let known = measured.map { observation(CameraProfileCorrection.matrices(for: $0)) }
        let middle = mean(known)
        guard let first = solved(expected: middle, response: known.map { zip($0, middle).map { $0 - $1 } }),
              first.surprise < farthest else { return nil }
        weights = first.weights

        let step = 0.05, here = seen(weights)
        let response = weights.indices.map { i -> [Double] in
            var moved = weights
            moved[i] += step
            return zip(seen(moved), here).map { ($0 - $1) / step }
        }
        guard let second = solved(expected: here, response: response) else { return nil }
        return camera(second.weights)
    }

    private static func mean(_ rows: [[Double]]) -> [Double] {
        rows[0].indices.map { k in rows.reduce(0) { $0 + $1[k] } / Double(rows.count) }
    }

    /// Cholesky solve of a symmetric positive definite system; nil when it is not one.
    private static func solve(_ matrix: [[Double]], _ rhs: [Double]) -> [Double]? {
        let n = rhs.count
        var l = matrix, x = rhs
        for i in 0..<n {
            for j in 0...i {
                var sum = l[i][j]
                for k in 0..<j { sum -= l[i][k] * l[j][k] }
                if i == j {
                    guard sum > 1e-12 else { return nil }
                    l[i][i] = sum.squareRoot()
                } else {
                    l[i][j] = sum / l[j][j]
                }
            }
        }
        for i in 0..<n {
            for k in 0..<i { x[i] -= l[i][k] * x[k] }
            x[i] /= l[i][i]
        }
        for i in (0..<n).reversed() {
            for k in (i + 1)..<n { x[i] -= l[k][i] * x[k] }
            x[i] /= l[i][i]
        }
        return x
    }
}

extension CameraSpectralProfileStore {
    /// The profile estimated from `matrices`. It is registered under an id made of them, which
    /// `profile(id:)` answers and `resolve` never does: a measurement of the camera comes first.
    static func estimatedProfile(from matrices: DualIlluminantMatrices) -> CameraSpectralProfile? {
        // Matrices this close are one sensor's, and a thousandth is far less than decoders differ by.
        let step: Float = 0.001
        let rows = matrices.daylight + matrices.tungsten
        guard rows.allSatisfy({ abs($0.x) < 100 && abs($0.y) < 100 && abs($0.sum() - 1) < 0.05 })
        else { return nil }
        let rounded = rows.map { row -> SIMD3<Float> in
            let x = (row.x / step).rounded() * step, y = (row.y / step).rounded() * step
            return SIMD3(x, y, 1 - x - y)
        }
        let id = "estimated:" + rounded.flatMap { [$0.x, $0.y] }
            .map { String(Int(($0 / step).rounded())) }.joined(separator: ",")
        if let known = profile(id: id) { return known }
        guard let estimate = CameraSpectralProfile.estimated(
            id: id, from: .init(tungsten: Array(rounded[3...]), daylight: Array(rounded[..<3])))
        else { return nil }
        registerIfAbsent(estimate)
        return estimate
    }
}
