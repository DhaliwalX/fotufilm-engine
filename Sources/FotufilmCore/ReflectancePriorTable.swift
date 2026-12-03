import Foundation

/// The reflectance prior over chromaticity and brightness (`RPR2`).
///
/// A colour is recovered as a passive reflectance, strictly between 0 and 1 as solved, at its own
/// brightness. The table's grid is the exposure table's: a face of the exposure-domain cube, the
/// two components that are not the largest, and a brightness coordinate. A node stores metameric
/// black coefficients; the colour's own fundamental carries them, so the recovered spectrum has
/// exactly the colour asked for, and a neutral is exactly flat.
///
/// A colour brighter than any reflecting surface of its chromaticity can be is not a reflectance.
/// What lies above that ceiling is light: each chromaticity holds a smooth spectrum that is flat
/// for a neutral and narrows towards the dominant wavelength as the colour saturates.
///
/// Nothing reads this table in rendering yet: `MeasuredReflectanceTable` is still the recovery
/// the engine uses.
struct ReflectancePriorTable: Sendable {
    static let faceDimension = 33
    static let brightnessDimension = 11

    /// The table rendering reads its exposure tables from, when there is one. For now that is
    /// only a file in `FOTUFILM_RESOURCES`: `rec2020-reflectance-prior-rpr2.coeff`, which can sit
    /// beside the table every other part of the engine still reads, or failing that an RPR2 file
    /// under that table's own name. Without either the engine recovers through
    /// `MeasuredReflectanceTable` as before. A table whose nodes are not where the kernels read
    /// them is not used.
    static let shared: ReflectancePriorTable? = {
        guard let directory = ProcessInfo.processInfo.environment["FOTUFILM_RESOURCES"] else {
            return nil
        }
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        for name in ["rec2020-reflectance-prior-rpr2.coeff", "rec2020-reflectance-prior.coeff"] {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let table = ReflectancePriorTable(data: data),
                  table.warpPower == 0.5, table.midGrey == 0.18 else { continue }
            return table
        }
        return nil
    }()
    /// The BT.2020 luminance weights the grid's brightness is measured with.
    static let luminanceWeights = SIMD3<Float>(0.2627002, 0.6779981, 0.0593017)

    let nullRank: Int
    let expertCount: Int
    let subspaceRank: Int
    let sourceCount: Int
    let midGrey: Float
    let passiveCeiling: Float
    let warpPower: Float
    let floorLuminance: Float
    /// Three rows of `SpectralGrid.count`: the observer's pseudo-inverse.
    let fundamental: [Float]
    /// `nullRank` rows of `SpectralGrid.count`: spectra the observer does not see.
    let blacks: [Float]
    /// `[face][v][u]`: the passive ceiling of each chromaticity node, 0 where no surface has it.
    let ceiling: [Float]
    /// Two rows of `SpectralGrid.count`: x and y of the spectral locus.
    let locus: [Float]
    /// `[face][v][u][3]`: the light of each chromaticity as `c1`, `c2` and `log k` of
    /// `exp(c1 x + c2 y + log k)`.
    let emission: [Float]
    /// `[face][brightness][v][u][k]`.
    let coefficients: [Float]
    /// The prior the table was solved from, for adapting recovery to a camera and capture light.
    let expertBlock: Data

    struct Recovery {
        /// Passive reflectance on `SpectralGrid`.
        var reflectance: [Float]
        /// Luminance above the chromaticity's passive ceiling, 0 for a colour a surface can have.
        var excessLuminance: Float
    }

    init?(data: Data) {
        let headerSize = 72
        guard data.count >= headerSize,
              String(data: data.prefix(4), encoding: .ascii) == "RPR2" else { return nil }
        func u32(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
        }
        func f32(_ offset: Int) -> Float { Float(bitPattern: u32(offset)) }
        let bands = SpectralGrid.count
        let face = Self.faceDimension, slices = Self.brightnessDimension
        guard u32(4) == 1, u32(8) == UInt32(face), u32(12) == UInt32(slices),
              u32(16) == UInt32(bands) else { return nil }
        let rank = Int(u32(20)), experts = Int(u32(24)), subspace = Int(u32(28))
        guard rank > 0, rank <= 64, experts <= 256, subspace <= bands else { return nil }
        let warp = f32(44), floor = f32(48)
        guard f32(36) > 0, f32(40) > 0, f32(40) <= 1, warp > 0, warp.isFinite,
              floor > 0, floor.isFinite else { return nil }

        var offset = headerSize
        func floats(_ count: Int) -> [Float]? {
            guard data.count >= offset + count * 4 else { return nil }
            let values = (0..<count).map { f32(offset + $0 * 4) }
            offset += count * 4
            return values.allSatisfy(\.isFinite) ? values : nil
        }
        guard let fundamental = floats(3 * bands),
              let blacks = floats(rank * bands),
              let ceiling = floats(3 * face * face),
              ceiling.allSatisfy({ $0 >= 0 }),
              let locus = floats(2 * bands),
              let emission = floats(3 * face * face * 3) else { return nil }
        let coefficientCount = 3 * slices * face * face * rank
        guard data.count >= offset + coefficientCount * 2 else { return nil }
        var coefficients = [Float](repeating: 0, count: coefficientCount)
        data.withUnsafeBytes { bytes in
            for index in 0..<coefficientCount {
                let half = UInt16(littleEndian: bytes.loadUnaligned(
                    fromByteOffset: offset + index * 2, as: UInt16.self))
                coefficients[index] = Self.float(half: half)
            }
        }
        guard coefficients.allSatisfy(\.isFinite) else { return nil }
        offset += coefficientCount * 2
        let lower = subspace * (subspace + 1) / 2
        let expertBytes = 4 * (bands + subspace * bands + experts * (1 + 2 + 3 + subspace + lower))
        guard data.count == offset + expertBytes else { return nil }

        nullRank = rank
        expertCount = experts
        subspaceRank = subspace
        sourceCount = Int(u32(32))
        midGrey = f32(36)
        passiveCeiling = f32(40)
        warpPower = warp
        floorLuminance = floor
        self.fundamental = fundamental
        self.blacks = blacks
        self.ceiling = ceiling
        self.locus = locus
        self.emission = emission
        self.coefficients = coefficients
        expertBlock = data.subdata(in: offset..<data.count)
    }

    /// IEEE 754 binary16 to `Float`, without relying on a platform `Float16`.
    static func float(half: UInt16) -> Float {
        let sign: Float = half & 0x8000 == 0 ? 1 : -1
        let exponent = Int((half >> 10) & 0x1f)
        let mantissa = Float(half & 0x3ff)
        switch exponent {
        case 0: return sign * mantissa * Float(sign: .plus, exponent: -24, significand: 1)
        case 0x1f: return mantissa == 0 ? sign * .infinity : .nan
        default: return sign * (1 + mantissa / 1024) * Float(sign: .plus, exponent: exponent - 15,
                                                               significand: 1)
        }
    }

    // MARK: - The grid

    /// Where a brightness sits on the table's third axis, 0 at black and 1 at unbounded light.
    static func brightnessCoordinate(luminance: Float, midGrey: Float) -> Float {
        let y = max(luminance, 0)
        return (y / (y + midGrey)).squareRoot()
    }

    /// The luminance a brightness slice stands for: the dark limit at 0, unbounded at the last.
    func sliceLuminance(_ index: Int) -> Float {
        if index == 0 { return floorLuminance }
        if index == Self.brightnessDimension - 1 { return .infinity }
        let s = Float(index) / Float(Self.brightnessDimension - 1)
        return midGrey * s * s / (1 - s * s)
    }

    static func nodeCoordinate(_ component: Float, warpPower: Float) -> Float {
        let rest = min(max(1 - component, 0), 1)
        if warpPower == 1 { return 1 - rest }
        return warpPower == 0.5 ? 1 - rest.squareRoot() : 1 - pow(rest, warpPower)
    }

    private func component(atNode coordinate: Float) -> Float {
        let rest = min(max(1 - coordinate, 0), 1)
        if warpPower == 1 { return 1 - rest }
        return warpPower == 0.5 ? 1 - rest * rest : 1 - pow(rest, 1 / warpPower)
    }

    /// Linear Rec.2020 of a chromaticity node at luminance 1, or `nil` where it is not a light.
    func nodeColour(face: Int, v: Int, u: Int) -> SIMD3<Float>? {
        let extent = Float(Self.faceDimension - 1)
        var point = SIMD3<Float>(repeating: 0)
        point[face] = 1
        point[(face + 1) % 3] = component(atNode: Float(u) / extent)
        point[(face + 2) % 3] = component(atNode: Float(v) / extent)
        let rgb = ColorScience.linearExposureDomainToRec2020(point)
        let luminance = (rgb * Self.luminanceWeights).sum()
        return luminance > 1e-6 ? rgb / luminance : nil
    }

    // MARK: - Recovering a colour

    /// The passive reflectance of a scene-linear Rec.2020 colour, or `nil` for a colour outside
    /// the exposure domain, which the caller projects before asking.
    func recover(linearRec2020 rgb: SIMD3<Float>) -> Recovery? {
        let bands = SpectralGrid.count
        let domain = ColorScience.linearRec2020ToExposureDomain(rgb)
        guard domain.min() >= -1e-9 else { return nil }
        let luminance = (rgb * Self.luminanceWeights).sum()
        guard luminance > 0 else {
            return Recovery(reflectance: [Float](repeating: 0, count: bands), excessLuminance: 0)
        }
        let point = SIMD3(max(domain.x, 0), max(domain.y, 0), max(domain.z, 0))
        var face = 0
        if point.y > point[face] { face = 1 }
        if point.z > point[face] { face = 2 }
        let scale = point[face]
        let extent = Float(Self.faceDimension - 1)
        let fu = Self.nodeCoordinate(point[(face + 1) % 3] / scale, warpPower: warpPower) * extent
        let fv = Self.nodeCoordinate(point[(face + 2) % 3] / scale, warpPower: warpPower) * extent
        let iu = min(Int(fu), Self.faceDimension - 2), iv = min(Int(fv), Self.faceDimension - 2)
        let tu = fu - Float(iu), tv = fv - Float(iv)
        let corners: [(v: Int, u: Int, weight: Float)] = [
            (iv, iu, (1 - tv) * (1 - tu)), (iv, iu + 1, (1 - tv) * tu),
            (iv + 1, iu, tv * (1 - tu)), (iv + 1, iu + 1, tv * tu),
        ]
        let dimension = Self.faceDimension
        var limit: Float = 0
        for corner in corners {
            limit += corner.weight * ceiling[(face * dimension + corner.v) * dimension + corner.u]
        }
        let passive = min(luminance, limit)
        let position = Self.brightnessCoordinate(luminance: luminance, midGrey: midGrey)
            * Float(Self.brightnessDimension - 1)
        let slice = min(Int(position), Self.brightnessDimension - 2)
        let ts = position - Float(slice)

        var alpha = [Float](repeating: 0, count: nullRank)
        for corner in corners {
            let lower = (((face * Self.brightnessDimension + slice) * dimension + corner.v)
                         * dimension + corner.u) * nullRank
            let upper = lower + dimension * dimension * nullRank
            for k in 0..<nullRank {
                alpha[k] += corner.weight
                    * ((1 - ts) * coefficients[lower + k] + ts * coefficients[upper + k])
            }
        }
        let colour = rgb / luminance - 1
        var reflectance = [Float](repeating: 0, count: bands)
        for band in 0..<bands {
            var value = 1 + colour.x * fundamental[band] + colour.y * fundamental[bands + band]
                + colour.z * fundamental[2 * bands + band]
            for k in 0..<nullRank { value += alpha[k] * blacks[k * bands + band] }
            reflectance[band] = value * passive
        }
        return Recovery(reflectance: reflectance, excessLuminance: luminance - passive)
    }

    // MARK: - The light a node stands for

    /// Effective reflectance per unit luminance of a node on `SpectralGrid`: its passive spectrum
    /// up to the chromaticity's ceiling and the chromaticity's own light for what lies above.
    /// Times the scene illuminant, it is the light the node stands for, per unit luminance.
    func nodeLight(face: Int, slice: Int, v: Int, u: Int) -> [Float] {
        let bands = SpectralGrid.count, dimension = Self.faceDimension
        var out = [Float](repeating: 0, count: bands)
        guard let colour = nodeColour(face: face, v: v, u: u) else { return out }
        let chromaticity = (face * dimension + v) * dimension + u
        let c1 = emission[chromaticity * 3], c2 = emission[chromaticity * 3 + 1]
        let logScale = emission[chromaticity * 3 + 2]
        let limit = ceiling[chromaticity]
        let luminance = sliceLuminance(slice)
        let share: Float = (limit <= 0 || !luminance.isFinite) ? 0 : min(luminance, limit) / luminance
        let node = (((face * Self.brightnessDimension + slice) * dimension + v) * dimension + u)
        let tint = colour - 1
        for band in 0..<bands {
            let light = exp(min(max(c1 * locus[band] + c2 * locus[bands + band] + logScale, -80), 80))
            var passive: Float = 0
            if share > 0 {
                passive = 1 + tint.x * fundamental[band] + tint.y * fundamental[bands + band]
                    + tint.z * fundamental[2 * bands + band]
                for k in 0..<nullRank { passive += coefficients[node * nullRank + k] * blacks[k * bands + band] }
            }
            out[band] = passive * share + light * (1 - share)
        }
        return out
    }

    // MARK: - The exposure table

    /// Exposure per unit luminance at every node, for up to four `records`: each a spectral
    /// sensitivity already multiplied by the scene illuminant and calibrated, on `SpectralGrid`.
    ///
    /// A node's light is its passive reflectance up to the chromaticity's ceiling and the
    /// chromaticity's own light for whatever lies above; the last slice is all light. The result
    /// is packed as the kernels' table: `z = face * 11 + slice`, `y = v`, `x = u`, four values a
    /// node, a record that was not given reading 1.
    func exposureTable(records: [[Float]]) -> SpectralLUT {
        precondition(!records.isEmpty && records.count <= 4)
        let bands = SpectralGrid.count
        precondition(records.allSatisfy { $0.count == bands })
        let dimension = Self.faceDimension, slices = Self.brightnessDimension
        // Each record against the flat spectrum, the fundamental's rows and the blacks, once.
        let flat = records.map { $0.reduce(0, +) }
        let base: [SIMD3<Float>] = records.map { record in
            var sum = SIMD3<Float>(repeating: 0)
            for band in 0..<bands {
                sum += record[band] * SIMD3(fundamental[band], fundamental[bands + band],
                                            fundamental[2 * bands + band])
            }
            return sum
        }
        let black: [[Float]] = records.map { record in
            (0..<nullRank).map { k in
                var sum: Float = 0
                for band in 0..<bands { sum += record[band] * blacks[k * bands + band] }
                return sum
            }
        }
        var values = [Float](repeating: 1, count: dimension * dimension * dimension * 4)
        let table = self
        values.withUnsafeMutableBufferPointer { buffer in
            ParallelWork.forEach(iterations: 3 * dimension) { row in
                let face = row / dimension, v = row % dimension
                for u in 0..<dimension {
                    let chromaticity = (face * dimension + v) * dimension + u
                    let colour = table.nodeColour(face: face, v: v, u: u)
                    var light = [Float](repeating: 0, count: records.count)
                    if colour != nil {
                        let c1 = table.emission[chromaticity * 3]
                        let c2 = table.emission[chromaticity * 3 + 1]
                        let logScale = table.emission[chromaticity * 3 + 2]
                        for band in 0..<bands {
                            let exponent = c1 * table.locus[band] + c2 * table.locus[bands + band]
                                + logScale
                            let h = exp(min(max(exponent, -80), 80))
                            for record in records.indices { light[record] += records[record][band] * h }
                        }
                    }
                    let limit = table.ceiling[chromaticity]
                    for slice in 0..<slices {
                        let node = (((face * slices + slice) * dimension + v) * dimension + u)
                        let luminance = table.sliceLuminance(slice)
                        for record in records.indices {
                            var value: Float = 0
                            if let colour {
                                if limit <= 0 || !luminance.isFinite {
                                    value = light[record]
                                } else {
                                    let share = min(luminance, limit) / luminance
                                    var passive = flat[record] + (base[record] * (colour - 1)).sum()
                                    for k in 0..<table.nullRank {
                                        passive += black[record][k]
                                            * table.coefficients[node * table.nullRank + k]
                                    }
                                    value = passive * share + light[record] * (1 - share)
                                }
                            }
                            buffer[node * 4 + record] = value
                        }
                    }
                }
            }
        }
        return SpectralLUT(dimension: dimension, values: values)
    }

    /// What a kernel reads from an exposure table for a scene-linear Rec.2020 colour: the table
    /// interpolated over the face and over the brightness of the colour after the exposure gain,
    /// times that brightness.
    ///
    /// A colour outside the exposure domain is first walked towards its own luminance until its
    /// negative component reaches zero. Interpolation never crosses from one face's slices into
    /// the next face's.
    static func sampleExposure(_ rgb: SIMD3<Float>, gain: Float, values: UnsafePointer<Float>,
                               warpPower: Float, midGrey: Float) -> SIMD4<Float> {
        let y = (rgb * luminanceWeights).sum()
        guard y > 0, rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite else { return .zero }
        let domain = ColorScience.linearRec2020ToExposureDomain(rgb)
        var projected = domain
        if domain.x < 0 || domain.y < 0 || domain.z < 0 {
            var s: Float = 1
            if domain.x < 0 { s = min(s, y / (y - domain.x)) }
            if domain.y < 0 { s = min(s, y / (y - domain.y)) }
            if domain.z < 0 { s = min(s, y / (y - domain.z)) }
            projected = SIMD3(y + s * (domain.x - y), y + s * (domain.y - y),
                              y + s * (domain.z - y))
        }
        let point = SIMD3<Float>(max(projected.x, 0), max(projected.y, 0), max(projected.z, 0))
        var face = 0
        if point.y > point[face] { face = 1 }
        if point.z > point[face] { face = 2 }
        let scale = max(point[face], 1e-6)
        let dimension = faceDimension, slices = brightnessDimension
        let extent = Float(dimension - 1)
        let fu = nodeCoordinate(point[(face + 1) % 3] / scale, warpPower: warpPower) * extent
        let fv = nodeCoordinate(point[(face + 2) % 3] / scale, warpPower: warpPower) * extent
        let iu = min(Int(fu), dimension - 2), iv = min(Int(fv), dimension - 2)
        let tu = fu - Float(iu), tv = fv - Float(iv)
        let exposed = y * gain
        let position = brightnessCoordinate(luminance: exposed, midGrey: midGrey) * Float(slices - 1)
        let slice = min(Int(position), slices - 2)
        let ts = position - Float(slice)
        func node(_ dv: Int, _ du: Int, _ ds: Int) -> SIMD4<Float> {
            let index = ((((face * slices + slice + ds) * dimension + iv + dv) * dimension
                          + iu + du) * 4)
            return SIMD4(values[index], values[index + 1], values[index + 2], values[index + 3])
        }
        func plane(_ ds: Int) -> SIMD4<Float> {
            let lower = node(0, 0, ds) * (1 - tu) + node(0, 1, ds) * tu
            let upper = node(1, 0, ds) * (1 - tu) + node(1, 1, ds) * tu
            return lower * (1 - tv) + upper * tv
        }
        let value = plane(0) * (1 - ts) + plane(1) * ts
        return simd_max(value, .zero) * exposed
    }
}

@inline(__always)
private func simd_max(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> SIMD4<Float> {
    a.replacing(with: b, where: a .< b)
}
