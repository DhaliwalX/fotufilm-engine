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
/// The table returns the brightest passive spectrum it holds for that chromaticity and the
/// luminance left over; turning the remainder into light is the caller's emission model.
///
/// Nothing reads this table in rendering yet: `MeasuredReflectanceTable` is still the recovery
/// the engine uses.
struct ReflectancePriorTable: Sendable {
    static let faceDimension = 33
    static let brightnessDimension = 11
    /// The BT.2020 luminance weights the grid's brightness is measured with.
    static let luminanceWeights = SIMD3<Float>(0.2627002, 0.6779981, 0.0593017)

    let nullRank: Int
    let expertCount: Int
    let subspaceRank: Int
    let sourceCount: Int
    let midGrey: Float
    let passiveCeiling: Float
    let warpPower: Float
    /// Three rows of `SpectralGrid.count`: the observer's pseudo-inverse.
    let fundamental: [Float]
    /// `nullRank` rows of `SpectralGrid.count`: spectra the observer does not see.
    let blacks: [Float]
    /// `[face][v][u]`: the passive ceiling of each chromaticity node, 0 where no light has it.
    let ceiling: [Float]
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
        let warp = f32(44)
        guard f32(36) > 0, f32(40) > 0, f32(40) <= 1, warp > 0, warp.isFinite else { return nil }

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
              ceiling.allSatisfy({ $0 >= 0 }) else { return nil }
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
        self.fundamental = fundamental
        self.blacks = blacks
        self.ceiling = ceiling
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

    /// Where a brightness sits on the table's third axis, 0 at black and 1 at unbounded light.
    func brightnessCoordinate(luminance: Float) -> Float {
        let y = max(luminance, 0)
        return (y / (y + midGrey)).squareRoot()
    }

    private func nodeCoordinate(_ component: Float) -> Float {
        let rest = min(max(1 - component, 0), 1)
        return warpPower == 1 ? 1 - rest : 1 - pow(rest, warpPower)
    }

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
        let fu = nodeCoordinate(point[(face + 1) % 3] / scale) * extent
        let fv = nodeCoordinate(point[(face + 2) % 3] / scale) * extent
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
        let position = brightnessCoordinate(luminance: luminance)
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
}
