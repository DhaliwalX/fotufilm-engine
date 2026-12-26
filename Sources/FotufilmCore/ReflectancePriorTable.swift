import Foundation

/// The reflectance prior over chromaticity and brightness (`RPR2` and `RPR3`).
///
/// A colour is recovered as a passive reflectance, strictly between 0 and 1 as solved, at its own
/// scene brightness. The table's grid is the exposure table's: a face of the exposure-domain cube,
/// the two components that are not the largest, and a scene-brightness coordinate (fixed luminance
/// slices in `RPR2`; relative-ceiling slices `sqrt(y_pass / ceiling)` with a C1 quadratic soft-min
/// emission blend and Catmull-Rom interpolation in `RPR3`). Each node stores metameric-black
/// coefficients normalised per unit exposure-domain peak (`domain[face] == 1`), so values stay
/// `O(1)` across the violet corner of Face 2 where photopic luminance vanishes; the colour's own
/// fundamental carries them, so the recovered spectrum has exactly the colour asked for, and a
/// neutral is exactly flat.
///
/// A colour brighter than any reflecting surface of its chromaticity can be is not a reflectance.
/// What lies above that ceiling is light: each chromaticity holds a smooth spectrum per unit peak
/// that is flat for a neutral and narrows towards the dominant wavelength as the colour saturates,
/// rolling off cleanly in the observer-blind UV and far-red tails.
struct ReflectancePriorTable: Sendable {
    static let faceDimension = 33
    static let brightnessDimension = 11

    /// The table rendering reads its exposure tables from, when there is one. Checks
    /// `FOTUFILM_RESOURCES` first (`rec2020-reflectance-prior-rpr2.coeff` or
    /// `rec2020-reflectance-prior.coeff`) and falls back to the bundled RPR3 resource.
    static let shared: ReflectancePriorTable? = {
        if let directory = ProcessInfo.processInfo.environment["FOTUFILM_RESOURCES"] {
            let folder = URL(fileURLWithPath: directory, isDirectory: true)
            for name in ["rec2020-reflectance-prior-rpr2.coeff", "rec2020-reflectance-prior.coeff"] {
                guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                      let table = ReflectancePriorTable(data: data),
                      table.isRPR3 || (table.warpPower == 1 && table.midGrey == 0.18) else { continue }
                return table
            }
        }
        let url: URL?
        #if SWIFT_PACKAGE
        url = Bundle.module.url(forResource: "rec2020-reflectance-prior", withExtension: "coeff")
        #else
        url = Bundle.main.url(forResource: "rec2020-reflectance-prior", withExtension: "coeff")
            ?? URL(fileURLWithPath: "Sources/FotufilmCore/Resources/rec2020-reflectance-prior.coeff")
        #endif
        guard let url, let data = try? Data(contentsOf: url),
              let table = ReflectancePriorTable(data: data), table.isRPR3 else {
            return nil
        }
        return table
    }()
    /// The BT.2020 luminance weights the grid's brightness is measured with.
    static let luminanceWeights = SIMD3<Float>(0.2627002, 0.6779981, 0.0593017)

    let formatVersion: UInt32
    let gridDimension: Int
    let albedoSlices: Int
    let passiveSlices: Int
    let nullRank: Int
    let expertCount: Int
    let subspaceRank: Int
    let sourceCount: Int
    let midGrey: Float
    let passiveCeiling: Float
    let warpPower: Float
    let floorLuminance: Float
    let floorFraction: Float
    let ceilingSoftBand: Float
    let emissionSpan: Float
    let outOfLocusSoftCap: Float
    /// Three rows of `SpectralGrid.count`: the observer's pseudo-inverse.
    let fundamental: [Float]
    /// `nullRank` rows of `SpectralGrid.count`: spectra the observer does not see.
    let blacks: [Float]
    /// `[face][v][u]`: the passive CIE luminance ceiling of each chromaticity node, 0 where no surface has it.
    let ceiling: [Float]
    /// Two rows of `SpectralGrid.count`: tapered locus statistic of each band.
    let locus: [Float]
    /// `[face][v][u][3]`: the unit-peak light of each chromaticity as `c1`, `c2` and `log k` of
    /// `exp(c1 x + c2 y + log k)`.
    let emission: [Float]
    /// `[face][brightness][v][u][k]`, normalised per unit exposure-domain peak.
    let coefficients: [Float]
    /// The prior the table was solved from, for adapting recovery to a camera and capture light.
    let expertBlock: Data

    var isRPR3: Bool { formatVersion == 3 }

    struct Recovery {
        /// Passive reflectance on `SpectralGrid`.
        var reflectance: [Float]
        /// Luminance above the chromaticity's passive ceiling, 0 for a colour a surface can have.
        var excessLuminance: Float
    }

    struct UnpackedExperts {
        var priorMean: [Float]
        var basis: [Float]
        var gateWeights: [Float]
        var gateCentres: [SIMD2<Float>]
        var gateCovariances: [SIMD3<Float>]
        var expertMeans: [[Float]]
        var expertCholeskyLower: [[Float]]
    }

    struct UnpackedRPR3Prior {
        var expertCount: Int
        var subspaceRank: Int
        var sharedBasis: [Float]
        var residualCovariance: [Float]
        var expertLogWeights: [Float]
        var expertResidualScales: [Float]
        var expertMeans: [[Float]]
        var expertSubspaceCovariances: [[Float]]
    }

    init?(data: Data) {
        let headerSize = 72
        guard data.count >= headerSize,
              let magic = String(data: data.prefix(4), encoding: .ascii),
              magic == "RPR2" || magic == "RPR3" else { return nil }
        func u32(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
        }
        func f32(_ offset: Int) -> Float { Float(bitPattern: u32(offset)) }
        let bands = SpectralGrid.count

        var offset = headerSize
        func floats(_ count: Int) -> [Float]? {
            guard data.count >= offset + count * 4 else { return nil }
            var values = [Float](repeating: 0, count: count)
            data.withUnsafeBytes { bytes in
                for index in 0..<count {
                    let bits = UInt32(littleEndian: bytes.loadUnaligned(
                        fromByteOffset: offset + index * 4, as: UInt32.self))
                    values[index] = Float(bitPattern: bits)
                }
            }
            offset += count * 4
            return values.allSatisfy(\.isFinite) ? values : nil
        }

        if magic == "RPR3" {
            let ver = u32(4)
            let face = Int(u32(8)), slices = Int(u32(12)), bandCount = Int(u32(16))
            let rank = Int(u32(20)), experts = Int(u32(24)), subspace = Int(u32(28))
            let sources = Int(u32(32))
            let passiveCeil = f32(40), floorFrac = f32(44), softBand = f32(48)
            let floorLum = f32(52), emSpan = f32(56), oolCap = f32(60)
            guard ver == 1, face >= 2, face <= 256, slices >= 3, slices <= 64,
                  bandCount == bands, rank > 0, rank <= 64,
                  experts > 0, experts <= 64, subspace > 0, subspace <= bands, sources > 0,
                  passiveCeil > 0, passiveCeil <= 1, passiveCeil.isFinite,
                  floorFrac > 0, floorFrac < 1, floorFrac.isFinite,
                  softBand >= 0, softBand < 0.5, softBand.isFinite,
                  floorLum > 0, floorLum.isFinite else { return nil }

            let pSlices = slices - 1
            let nResTril = bands * (bands + 1) / 2
            let nSubTril = experts * (subspace * (subspace + 1) / 2)
            let priorFloats = subspace * bands + nResTril + experts + experts + experts * bands + nSubTril

            guard let fundamental = floats(3 * bands),
                  let blacks = floats(rank * bands),
                  let ceiling = floats(3 * face * face),
                  ceiling.allSatisfy({ $0 >= 0 }),
                  let locus = floats(2 * bands),
                  let emission = floats(3 * face * face * 3) else { return nil }

            let coefficientCount = 3 * pSlices * face * face * rank
            guard data.count == offset + coefficientCount * 2 + priorFloats * 4 else { return nil }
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

            formatVersion = 3
            gridDimension = face
            albedoSlices = slices
            passiveSlices = pSlices
            nullRank = rank
            expertCount = experts
            subspaceRank = subspace
            sourceCount = sources
            midGrey = 0.18
            passiveCeiling = passiveCeil
            warpPower = 1
            floorLuminance = floorLum
            floorFraction = floorFrac
            ceilingSoftBand = softBand
            emissionSpan = emSpan
            outOfLocusSoftCap = oolCap
            self.fundamental = fundamental
            self.blacks = blacks
            self.ceiling = ceiling
            self.locus = locus
            self.emission = emission
            self.coefficients = coefficients
            expertBlock = data.subdata(in: offset..<data.count)
            return
        }

        // Legacy RPR2
        let face = Self.faceDimension, slices = Self.brightnessDimension
        guard u32(4) == 1, u32(8) == UInt32(face), u32(12) == UInt32(slices),
              u32(16) == UInt32(bands) else { return nil }
        let rank = Int(u32(20)), experts = Int(u32(24)), subspace = Int(u32(28))
        guard rank > 0, rank <= 64, experts <= 256, subspace <= bands else { return nil }
        let warp = f32(44), floor = f32(48)
        guard f32(36) > 0, f32(36).isFinite, f32(40) > 0, f32(40) <= 1, warp > 0, warp.isFinite,
              floor > 0, floor.isFinite else { return nil }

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

        formatVersion = 2
        gridDimension = face
        albedoSlices = slices
        passiveSlices = slices
        nullRank = rank
        expertCount = experts
        subspaceRank = subspace
        sourceCount = Int(u32(32))
        midGrey = f32(36)
        passiveCeiling = f32(40)
        warpPower = warp
        floorLuminance = floor
        floorFraction = 0
        ceilingSoftBand = 0
        emissionSpan = 0
        outOfLocusSoftCap = 0
        self.fundamental = fundamental
        self.blacks = blacks
        self.ceiling = ceiling
        self.locus = locus
        self.emission = emission
        self.coefficients = coefficients
        expertBlock = data.subdata(in: offset..<data.count)
    }

    /// Unpacks the trailing RPR3 Hierarchical Multi-Modal Bayes prior block (for Tier 1B camera inversion).
    func unpackRPR3Prior() -> UnpackedRPR3Prior? {
        guard isRPR3 else { return nil }
        let bands = SpectralGrid.count
        let nResTril = bands * (bands + 1) / 2
        let nSubTrilOne = subspaceRank * (subspaceRank + 1) / 2
        var offset = 0
        func floats(_ count: Int) -> [Float]? {
            guard expertBlock.count >= offset + count * 4 else { return nil }
            var values = [Float](repeating: 0, count: count)
            expertBlock.withUnsafeBytes { bytes in
                for index in 0..<count {
                    let bits = UInt32(littleEndian: bytes.loadUnaligned(
                        fromByteOffset: offset + index * 4, as: UInt32.self))
                    values[index] = Float(bitPattern: bits)
                }
            }
            offset += count * 4
            return values.allSatisfy(\.isFinite) ? values : nil
        }
        guard let sharedBasis = floats(subspaceRank * bands),
              let resTril = floats(nResTril),
              let logPi = floats(expertCount),
              let resScale = floats(expertCount),
              let rawMeans = floats(expertCount * bands),
              let subTril = floats(expertCount * nSubTrilOne),
              offset == expertBlock.count else { return nil }

        var resCov = [Float](repeating: 0, count: bands * bands)
        var k = 0
        for r in 0..<bands {
            for c in 0...r {
                let v = resTril[k]; k += 1
                resCov[r * bands + c] = v
                resCov[c * bands + r] = v
            }
        }
        let means = (0..<expertCount).map { m in
            Array(rawMeans[(m * bands)..<((m + 1) * bands)])
        }
        var covs: [[Float]] = []
        covs.reserveCapacity(expertCount)
        k = 0
        for _ in 0..<expertCount {
            var mat = [Float](repeating: 0, count: subspaceRank * subspaceRank)
            for r in 0..<subspaceRank {
                for c in 0...r {
                    let v = subTril[k]; k += 1
                    mat[r * subspaceRank + c] = v
                    mat[c * subspaceRank + r] = v
                }
            }
            covs.append(mat)
        }
        return UnpackedRPR3Prior(
            expertCount: expertCount,
            subspaceRank: subspaceRank,
            sharedBasis: sharedBasis,
            residualCovariance: resCov,
            expertLogWeights: logPi,
            expertResidualScales: resScale,
            expertMeans: means,
            expertSubspaceCovariances: covs)
    }

    /// Unpacks the trailing prior block for camera-profile adaptation and layout verification.
    func unpackExperts() -> UnpackedExperts? {
        let bands = SpectralGrid.count
        let lower = subspaceRank * (subspaceRank + 1) / 2
        var offset = 0
        func floats(_ count: Int) -> [Float]? {
            guard expertBlock.count >= offset + count * 4 else { return nil }
            var values = [Float](repeating: 0, count: count)
            expertBlock.withUnsafeBytes { bytes in
                for index in 0..<count {
                    let bits = UInt32(littleEndian: bytes.loadUnaligned(
                        fromByteOffset: offset + index * 4, as: UInt32.self))
                    values[index] = Float(bitPattern: bits)
                }
            }
            offset += count * 4
            return values.allSatisfy(\.isFinite) ? values : nil
        }
        guard let priorMean = floats(bands),
              let basis = floats(subspaceRank * bands),
              let gateWeights = floats(expertCount),
              let rawCentres = floats(expertCount * 2),
              let rawCovariances = floats(expertCount * 3),
              let rawMeans = floats(expertCount * subspaceRank),
              let rawCholesky = floats(expertCount * lower),
              offset == expertBlock.count else { return nil }
        let centres = (0..<expertCount).map { SIMD2(rawCentres[$0 * 2], rawCentres[$0 * 2 + 1]) }
        let covariances = (0..<expertCount).map {
            SIMD3(rawCovariances[$0 * 3], rawCovariances[$0 * 3 + 1], rawCovariances[$0 * 3 + 2])
        }
        let means = (0..<expertCount).map { m in
            Array(rawMeans[(m * subspaceRank)..<((m + 1) * subspaceRank)])
        }
        let cholesky = (0..<expertCount).map { m in
            Array(rawCholesky[(m * lower)..<((m + 1) * lower)])
        }
        return UnpackedExperts(priorMean: priorMean, basis: basis, gateWeights: gateWeights,
                               gateCentres: centres, gateCovariances: covariances,
                               expertMeans: means, expertCholeskyLower: cholesky)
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
        let clamped = min(max(component, 0), 1)
        if warpPower == 1 { return clamped }
        let rest = 1 - clamped
        return warpPower == 0.5 ? 1 - rest.squareRoot() : 1 - pow(rest, warpPower)
    }

    private func component(atNode coordinate: Float) -> Float {
        let clamped = min(max(coordinate, 0), 1)
        if warpPower == 1 { return clamped }
        let rest = 1 - clamped
        return warpPower == 0.5 ? 1 - rest * rest : 1 - pow(rest, 1 / warpPower)
    }

    /// Linear Rec.2020 of a chromaticity node at unit exposure-domain peak, or `nil` where it is not a light.
    func nodeColour(face: Int, v: Int, u: Int) -> SIMD3<Float>? {
        let extent = Float(Self.faceDimension - 1)
        var point = SIMD3<Float>(repeating: 0)
        point[face] = 1
        point[(face + 1) % 3] = component(atNode: Float(u) / extent)
        point[(face + 2) % 3] = component(atNode: Float(v) / extent)
        let rgb = ColorScience.linearExposureDomainToRec2020(point)
        let luminance = (rgb * Self.luminanceWeights).sum()
        return luminance > 1e-6 ? rgb : nil
    }

    // MARK: - RPR3 math helpers

    static func catmullWeights(_ t: Double) -> (Double, Double, Double, Double) {
        let t2 = t * t
        let t3 = t2 * t
        return (
            -0.5 * t + t2 - 0.5 * t3,
            1.0 - 2.5 * t2 + 1.5 * t3,
            0.5 * t + 2.0 * t2 - 1.5 * t3,
            -0.5 * t2 + 0.5 * t3
        )
    }

    static func softPassiveFraction(luminance: Double, limit: Double, band: Double) -> (yPassFrac: Double, passiveShare: Double) {
        guard limit > 1e-12, luminance > 0 else { return (0, 0) }
        let u = luminance / limit
        let b = min(max(band, 0), 0.45)
        if b <= 1e-6 {
            let yPass = min(luminance, limit)
            return (yPass / limit, yPass / luminance)
        }
        if u <= 1.0 - b { return (u, 1.0) }
        if u >= 1.0 + b { return (1.0, limit / luminance) }
        let z = 1.0 + b - u
        let f = 1.0 - (z * z) / (4.0 * b)
        return (f, f / u)
    }

    private static func rec2020ToAP0D65Double(_ rgb: SIMD3<Float>) -> (Double, Double, Double) {
        let r = Double(rgb.x), g = Double(rgb.y), b = Double(rgb.z)
        return (
            0.670231843 * r + 0.152168745 * g + 0.177599412 * b,
            0.044501114 * r + 0.854482372 * g + 0.101016514 * b,
            0.025777047 * g + 0.974222953 * b
        )
    }

    private func evalRPR3UnitPeak(face: Int, uCoord: Double, vCoord: Double,
                                  rgbUnitPeak: SIMD3<Float>, luminance: Double) -> (passive: [Float], emission: [Float], passiveShare: Double) {
        let bands = SpectralGrid.count
        let F = gridDimension
        let ext = Double(F - 1)
        let fu = min(max(uCoord, 0), 1) * ext
        let fv = min(max(vCoord, 0), 1) * ext
        let iu = min(Int(fu), F - 2)
        let iv = min(Int(fv), F - 2)
        let wu = Self.catmullWeights(fu - Double(iu))
        let wv = Self.catmullWeights(fv - Double(iv))
        let wU = [wu.0, wu.1, wu.2, wu.3]
        let wV = [wv.0, wv.1, wv.2, wv.3]
        func clampIdx(_ idx: Int) -> Int { min(max(idx, 0), F - 1) }
        let us = [clampIdx(iu - 1), iu, clampIdx(iu + 1), clampIdx(iu + 2)]
        let vs = [clampIdx(iv - 1), iv, clampIdx(iv + 1), clampIdx(iv + 2)]

        var lim = 0.0
        for kv in 0..<4 {
            var row = 0.0
            for ku in 0..<4 {
                row += wU[ku] * Double(ceiling[(face * F + vs[kv]) * F + us[ku]])
            }
            lim += wV[kv] * row
        }
        lim = max(lim, 0.0)

        let (yPassFrac, passiveShare): (Double, Double)
        if !luminance.isFinite {
            (yPassFrac, passiveShare) = (1.0, 0.0)
        } else {
            (yPassFrac, passiveShare) = Self.softPassiveFraction(
                luminance: luminance, limit: lim, band: Double(ceilingSoftBand))
        }

        var passiveSpec = [Float](repeating: 0, count: bands)
        if passiveShare > 0.0 {
            let P = passiveSlices
            let spos = sqrt(min(max(yPassFrac, 0.0), 1.0)) * Double(P - 1)
            let si = min(Int(spos), P - 2)
            let ts = spos - Double(si)
            var alpha = [Double](repeating: 0, count: nullRank)
            let sliceStride = F * F * nullRank
            for kv in 0..<4 {
                for ku in 0..<4 {
                    let w = wV[kv] * wU[ku]
                    let idx0 = (((face * P + si) * F + vs[kv]) * F + us[ku]) * nullRank
                    let idx1 = idx0 + sliceStride
                    for k in 0..<nullRank {
                        alpha[k] += w * ((1.0 - ts) * Double(coefficients[idx0 + k]) + ts * Double(coefficients[idx1 + k]))
                    }
                }
            }
            let rf = Double(rgbUnitPeak.x), gf = Double(rgbUnitPeak.y), bf = Double(rgbUnitPeak.z)
            let yf = 0.2627002 * rf + 0.6779981 * gf + 0.0593017 * bf
            let tr = rf - yf, tg = gf - yf, tb = bf - yf
            for band in 0..<bands {
                var val = yf
                    + tr * Double(fundamental[band])
                    + tg * Double(fundamental[bands + band])
                    + tb * Double(fundamental[2 * bands + band])
                for k in 0..<nullRank {
                    val += alpha[k] * Double(blacks[k * bands + band])
                }
                passiveSpec[band] = Float(max(val, 0.0))
            }
        }

        var emissionSpec = [Float](repeating: 0, count: bands)
        if passiveShare < 1.0 {
            let tu = fu - Double(iu)
            let tv = fv - Double(iv)
            let bu = [iu, min(iu + 1, F - 1)]
            let bv = [iv, min(iv + 1, F - 1)]
            let bwu = [1.0 - tu, tu]
            let bwv = [1.0 - tv, tv]
            var em0 = 0.0, em1 = 0.0, em2 = 0.0, wSum = 0.0
            for kv in 0..<2 {
                for ku in 0..<2 {
                    let eIdx = ((face * F + bv[kv]) * F + bu[ku]) * 3
                    let logk = Double(emission[eIdx + 2])
                    if logk <= -1e10 { continue }
                    let w = bwv[kv] * bwu[ku]
                    wSum += w
                    em0 += w * Double(emission[eIdx])
                    em1 += w * Double(emission[eIdx + 1])
                    em2 += w * logk
                }
            }
            if wSum <= 1e-12 {
                var bestD2 = 1e30
                for kv in 0..<4 {
                    for ku in 0..<4 {
                        let eIdx = ((face * F + vs[kv]) * F + us[ku]) * 3
                        let logk = Double(emission[eIdx + 2])
                        if logk <= -1e10 { continue }
                        let du = Double(us[ku]) - fu
                        let dv = Double(vs[kv]) - fv
                        let d2 = du * du + dv * dv
                        if d2 < bestD2 {
                            bestD2 = d2
                            em0 = Double(emission[eIdx])
                            em1 = Double(emission[eIdx + 1])
                            em2 = logk
                            wSum = 1.0
                        }
                    }
                }
            }
            if wSum > 1e-12 {
                let invW = 1.0 / wSum
                em0 *= invW; em1 *= invW; em2 *= invW
                for band in 0..<bands {
                    let ex = min(max(em0 * Double(locus[band]) + em1 * Double(locus[bands + band]) + em2, -80.0), 80.0)
                    emissionSpec[band] = Float(exp(ex))
                }
            }
        }
        return (passiveSpec, emissionSpec, passiveShare)
    }

    // MARK: - Recovering a colour

    /// Effective scene reflectance/emission spectrum on `SpectralGrid` for any non-negative linear
    /// Rec.2020 colour (clamping out-of-domain colours along constant luminance).
    func effectiveReflectance(linearRec2020 rgb: SIMD3<Float>) -> [Float] {
        let bands = SpectralGrid.count
        guard rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite else {
            return [Float](repeating: 0, count: bands)
        }
        let lum = 0.2627002 * Double(rgb.x) + 0.6779981 * Double(rgb.y) + 0.0593017 * Double(rgb.z)
        guard lum > 0 else { return [Float](repeating: 0, count: bands) }
        if !isRPR3 {
            guard let rec = recover(linearRec2020: rgb) else {
                return [Float](repeating: 0, count: bands)
            }
            return rec.reflectance
        }
        var (p0, p1, p2) = Self.rec2020ToAP0D65Double(rgb)
        if min(p0, min(p1, p2)) < 0 {
            var share = 1.0
            if p0 < 0 { share = min(share, lum / (lum - p0)) }
            if p1 < 0 { share = min(share, lum / (lum - p1)) }
            if p2 < 0 { share = min(share, lum / (lum - p2)) }
            p0 = max(lum + share * (p0 - lum), 0)
            p1 = max(lum + share * (p1 - lum), 0)
            p2 = max(lum + share * (p2 - lum), 0)
        }
        let pts = [p0, p1, p2]
        var face = 0
        if pts[1] > pts[face] { face = 1 }
        if pts[2] > pts[face] { face = 2 }
        let peak = pts[face]
        guard peak > 1e-12 else { return [Float](repeating: 0, count: bands) }
        let invPeak = Float(1.0 / peak)
        let eval = evalRPR3UnitPeak(
            face: face,
            uCoord: pts[(face + 1) % 3] / peak,
            vCoord: pts[(face + 2) % 3] / peak,
            rgbUnitPeak: rgb * invPeak,
            luminance: lum)
        let passivePeak = Float(eval.passiveShare * peak)
        let excessPeak = Float((1.0 - eval.passiveShare) * peak)
        var out = [Float](repeating: 0, count: bands)
        for b in 0..<bands {
            out[b] = eval.passive[b] * passivePeak + eval.emission[b] * excessPeak
        }
        return out
    }

    /// The passive reflectance of a scene-linear Rec.2020 colour, or `nil` for a colour outside
    /// the exposure domain, which the caller projects before asking.
    func recover(linearRec2020 rgb: SIMD3<Float>) -> Recovery? {
        let bands = SpectralGrid.count
        guard rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite else { return nil }
        let domain = ColorScience.linearRec2020ToExposureDomain(rgb)
        guard domain.min() >= -1e-9 else { return nil }
        let luminance = (rgb * Self.luminanceWeights).sum()
        guard luminance > 0 else {
            return Recovery(reflectance: [Float](repeating: 0, count: bands), excessLuminance: 0)
        }
        if isRPR3 {
            let (p0, p1, p2) = Self.rec2020ToAP0D65Double(rgb)
            let pts = [max(p0, 0), max(p1, 0), max(p2, 0)]
            var face = 0
            if pts[1] > pts[face] { face = 1 }
            if pts[2] > pts[face] { face = 2 }
            let peak = pts[face]
            guard peak > 1e-12 else {
                return Recovery(reflectance: [Float](repeating: 0, count: bands), excessLuminance: 0)
            }
            let lumD = 0.2627002 * Double(rgb.x) + 0.6779981 * Double(rgb.y) + 0.0593017 * Double(rgb.z)
            let eval = evalRPR3UnitPeak(
                face: face,
                uCoord: pts[(face + 1) % 3] / peak,
                vCoord: pts[(face + 2) % 3] / peak,
                rgbUnitPeak: rgb * Float(1.0 / peak),
                luminance: lumD)
            let passivePeak = Float(eval.passiveShare * peak)
            let passive = eval.passive.map { $0 * passivePeak }
            return Recovery(reflectance: passive, excessLuminance: Float(max(lumD * (1.0 - eval.passiveShare), 0.0)))
        }
        let point = SIMD3(max(domain.x, 0), max(domain.y, 0), max(domain.z, 0))
        var face = 0
        if point.y > point[face] { face = 1 }
        if point.z > point[face] { face = 2 }
        let peak = point[face]
        guard peak > 0 else {
            return Recovery(reflectance: [Float](repeating: 0, count: bands), excessLuminance: 0)
        }
        let extent = Float(Self.faceDimension - 1)
        let fu = Self.nodeCoordinate(point[(face + 1) % 3] / peak, warpPower: warpPower) * extent
        let fv = Self.nodeCoordinate(point[(face + 2) % 3] / peak, warpPower: warpPower) * extent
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
        let passivePeak = passive * (peak / luminance)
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
        let rgbFace = rgb / peak
        let yFace = luminance / peak
        let tint = rgbFace - yFace
        var reflectance = [Float](repeating: 0, count: bands)
        for band in 0..<bands {
            var value = yFace + tint.x * fundamental[band] + tint.y * fundamental[bands + band]
                + tint.z * fundamental[2 * bands + band]
            for k in 0..<nullRank { value += alpha[k] * blacks[k * bands + band] }
            reflectance[band] = value * passivePeak
        }
        return Recovery(reflectance: reflectance, excessLuminance: luminance - passive)
    }

    // MARK: - The light a node stands for

    /// Effective reflectance per unit exposure-domain peak of a node on `SpectralGrid`: its
    /// non-negative passive spectrum up to the chromaticity's ceiling and the chromaticity's own
    /// emission light for what lies above.
    func nodeLight(face: Int, slice: Int, v: Int, u: Int) -> [Float] {
        let bands = SpectralGrid.count, dimension = Self.faceDimension
        var out = [Float](repeating: 0, count: bands)
        guard let colour = nodeColour(face: face, v: v, u: u) else { return out }
        if isRPR3 {
            let extent = Double(dimension - 1)
            let lum = Double(sliceLuminance(slice))
            let eval = evalRPR3UnitPeak(
                face: face,
                uCoord: Double(u) / extent,
                vCoord: Double(v) / extent,
                rgbUnitPeak: colour,
                luminance: lum)
            let pShare = Float(eval.passiveShare)
            let eShare = Float(1.0 - eval.passiveShare)
            for b in 0..<bands {
                out[b] = eval.passive[b] * pShare + eval.emission[b] * eShare
            }
            return out
        }
        let chromaticity = (face * dimension + v) * dimension + u
        let c1 = emission[chromaticity * 3], c2 = emission[chromaticity * 3 + 1]
        let logScale = emission[chromaticity * 3 + 2]
        let limit = ceiling[chromaticity]
        let luminance = sliceLuminance(slice)
        let share: Float = (limit <= 0 || !luminance.isFinite) ? 0 : min(luminance, limit) / luminance
        let node = (((face * Self.brightnessDimension + slice) * dimension + v) * dimension + u)
        let yFace = (colour * Self.luminanceWeights).sum()
        let tint = colour - yFace
        for band in 0..<bands {
            let light = exp(min(max(c1 * locus[band] + c2 * locus[bands + band] + logScale, -80), 80))
            var passive: Float = 0
            if share > 0 {
                var sum = yFace + tint.x * fundamental[band] + tint.y * fundamental[bands + band]
                    + tint.z * fundamental[2 * bands + band]
                for k in 0..<nullRank { sum += coefficients[node * nullRank + k] * blacks[k * bands + band] }
                passive = max(sum, 0)
            }
            out[band] = passive * share + light * (1 - share)
        }
        return out
    }

    // MARK: - The exposure table

    /// Exposure per unit exposure-domain peak at every node, for up to four `records`: each a
    /// spectral sensitivity already multiplied by the scene illuminant and calibrated, on
    /// `SpectralGrid`.
    ///
    /// Each node's passive spectrum is clamped non-negative band-by-band before integrating so
    /// small truncated lobes cannot drive a narrow film record negative; the last slice is all
    /// emission light. Packed as `z = face * 11 + slice`, `y = v`, `x = u`, four values per node,
    /// a record that was not given reading 1.
    func exposureTable(records: [[Float]]) -> SpectralLUT {
        precondition(!records.isEmpty && records.count <= 4)
        let bands = SpectralGrid.count
        precondition(records.allSatisfy { $0.count == bands })
        let dimension = Self.faceDimension, slices = Self.brightnessDimension, rank = nullRank
        var values = [Float](repeating: 1, count: dimension * dimension * dimension * 4)
        let table = self
        if isRPR3 {
            values.withUnsafeMutableBufferPointer { buffer in
                ParallelWork.forEach(iterations: 3 * dimension) { row in
                    let face = row / dimension, v = row % dimension
                    for u in 0..<dimension {
                        guard table.nodeColour(face: face, v: v, u: u) != nil else {
                            for slice in 0..<slices {
                                let node = (((face * slices + slice) * dimension + v) * dimension + u)
                                for record in records.indices { buffer[node * 4 + record] = 0 }
                            }
                            continue
                        }
                        for slice in 0..<slices {
                            let node = (((face * slices + slice) * dimension + v) * dimension + u)
                            let spec = table.nodeLight(face: face, slice: slice, v: v, u: u)
                            for record in records.indices {
                                var sum: Float = 0
                                for band in 0..<bands { sum += records[record][band] * spec[band] }
                                buffer[node * 4 + record] = max(sum, 0)
                            }
                        }
                    }
                }
            }
            return SpectralLUT(dimension: dimension, values: values)
        }
        values.withUnsafeMutableBufferPointer { buffer in
            ParallelWork.forEach(iterations: 3 * dimension) { row in
                let face = row / dimension, v = row % dimension
                var baseSpectrum = [Float](repeating: 0, count: bands)
                var light = [Float](repeating: 0, count: records.count)
                var passiveIntegrals = [Float](repeating: 0, count: records.count)
                for u in 0..<dimension {
                    let chromaticity = (face * dimension + v) * dimension + u
                    guard let colour = table.nodeColour(face: face, v: v, u: u) else {
                        for slice in 0..<slices {
                            let node = (((face * slices + slice) * dimension + v) * dimension + u)
                            for record in records.indices { buffer[node * 4 + record] = 0 }
                        }
                        continue
                    }
                    let yFace = (colour * Self.luminanceWeights).sum()
                    let tint = colour - yFace
                    let c1 = table.emission[chromaticity * 3]
                    let c2 = table.emission[chromaticity * 3 + 1]
                    let logScale = table.emission[chromaticity * 3 + 2]
                    for record in records.indices { light[record] = 0 }
                    for band in 0..<bands {
                        baseSpectrum[band] = yFace + tint.x * table.fundamental[band]
                            + tint.y * table.fundamental[bands + band]
                            + tint.z * table.fundamental[2 * bands + band]
                        let exponent = c1 * table.locus[band] + c2 * table.locus[bands + band]
                            + logScale
                        let h = exp(min(max(exponent, -80), 80))
                        for record in records.indices { light[record] += records[record][band] * h }
                    }
                    let limit = table.ceiling[chromaticity]
                    for slice in 0..<slices {
                        let node = (((face * slices + slice) * dimension + v) * dimension + u)
                        let luminance = table.sliceLuminance(slice)
                        if limit <= 0 || !luminance.isFinite {
                            for record in records.indices { buffer[node * 4 + record] = light[record] }
                            continue
                        }
                        let share = min(luminance, limit) / luminance
                        for record in records.indices { passiveIntegrals[record] = 0 }
                        let coeffBase = node * rank
                        for band in 0..<bands {
                            var sum = baseSpectrum[band]
                            for k in 0..<rank {
                                sum += table.coefficients[coeffBase + k] * table.blacks[k * bands + band]
                            }
                            if sum > 0 {
                                for record in records.indices {
                                    passiveIntegrals[record] += records[record][band] * sum
                                }
                            }
                        }
                        for record in records.indices {
                            buffer[node * 4 + record] = passiveIntegrals[record] * share
                                + light[record] * (1 - share)
                        }
                    }
                }
            }
        }
        return SpectralLUT(dimension: dimension, values: values)
    }

    /// What a kernel reads from an exposure table for a scene-linear Rec.2020 colour. `gain` is
    /// the camera exposure control over mid-grey, as in `SpectralLUT.sampleExposure`, which does
    /// the read; this adds the steps the kernels take first, lifting a light too blue for its
    /// luminance and walking a colour outside the exposure domain towards its own luminance until
    /// its negative component reaches zero.
    static func sampleExposure(_ rgb: SIMD3<Float>, gain: Float,
                               values: UnsafePointer<Float>) -> SIMD4<Float> {
        guard rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite else { return .zero }
        let (domain, y) = ColorScience.liftToRealLight(
            ColorScience.linearRec2020ToExposureDomain(rgb),
            luminance: (rgb * luminanceWeights).sum())
        guard y > 0 else { return .zero }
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
        return SpectralLUT.sampleExposure(domain: point, luminance: y, gain: gain, values: values)
    }
}
