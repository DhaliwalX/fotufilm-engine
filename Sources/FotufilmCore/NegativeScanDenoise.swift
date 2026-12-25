import Foundation

/// Density-space à-trous luminance- and chroma-guided joint-bilateral denoiser for scanned negatives.
///
/// Mirrors `ScanDenoiseDensityU16.slang` and `ScanDenoiseDensityMonoR32F.slang` in
/// `film-engine/shaders` with consecutive power-of-2 octaves scaled to full-frame physical size,
/// a 5-tap median opponent-chroma center guide on the one-pixel octave (for speckle removal),
/// colour limits that narrow with each octave so small coloured detail survives, density-dependent
/// shadow + dense-highlight SNR weighting, explicit validity masking, and banded-with-halo
/// execution so 48 MP exports run in bounded memory with zero seams.
public enum NegativeScanDenoise {
    public static let range: ClosedRange<Float> = 0...1
    public static let defaultChroma: Float = 0.5
    public static let defaultDetail: Float = 0.5
    public static let defaultSize: Float = 0.5

    /// One consecutive à-trous octave pass.
    public struct PassSpec: Equatable, Sendable {
        public let step: Int
        public let chromaWeight: Float
        public let lumaWeight: Float
    }

    // Colour-noise tuning, mirrored from `film_scanner.cpp`. The first octave takes the speckle out
    // with wide colour limits; each later one, already cleaner, is held closer to the colour it is
    // centred on so small coloured detail is not averaged into its surroundings.
    private static let chromaReach: Float = 8 // px at a 2000 px long edge
    private static let chromaMaxStep: Float = 32
    private static let chromaFirstWidth: Float = 2
    private static let chromaWidthDecay: Float = 0.6
    private static let chromaMinWidth: Float = 0.15

    /// Share of the filtered colour used: 0 at 0%, 0.875 at 50%, 1 at 100%.
    private static func chromaBlend(_ strength: Float) -> Float {
        let rest = 1 - strength
        return 1 - rest * rest * rest
    }

    // 2048-entry lookup table for exp(-x) on [0, 12] (max linear-interp error < 1e-5, ~5x faster than scalar expf).
    private static let expMaxX: Float = 12.0
    private static let expTableCount = 2048
    private static let expScale: Float = Float(expTableCount - 1) / expMaxX
    private static let expNegTable: [Float] = (0..<expTableCount).map { i in
        exp(-Float(i) * (expMaxX / Float(expTableCount - 1)))
    }

    @inline(__always)
    private static func fastExpNeg(_ x: Float, table: UnsafePointer<Float>) -> Float {
        if x <= 0 { return 1 }
        if x >= expMaxX { return 0 }
        let pos = x * expScale
        let idx = Int(pos)
        let frac = pos - Float(idx)
        return table[idx] + frac * (table[idx + 1] - table[idx])
    }

    @inline(__always)
    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Exact 6-comparison median of 5 floats (matches `median5` in `ScanDenoiseDensityU16.slang`).
    @inline(__always)
    private static func median5(_ a0: Float, _ b0: Float, _ c0: Float, _ d0: Float, _ e0: Float) -> Float {
        var a = a0, b = b0, c = c0, d = d0, e = e0
        if a > b { swap(&a, &b) }
        if c > d { swap(&c, &d) }
        if a > c { swap(&a, &c); swap(&b, &d) }
        if b > e { swap(&b, &e) }
        return b < c ? min(e, c) : min(b, d)
    }

    /// Consecutive power-of-2 à-trous octave plan normalized continuously to full-frame physical size
    /// so fit previews, 100% ROI crops, and full exports filter the same film area with zero skipped octaves.
    public static func passes(fullWidth: Int, fullHeight: Int, size: Float,
                              chroma: Float, luma: Float, isMonochrome: Bool) -> [PassSpec] {
        let chromaNr = isMonochrome ? 0 : (chroma.isFinite ? min(max(chroma, 0), 1) : 0)
        let lumaNr = luma.isFinite ? min(max(luma, 0), 1) : 0
        guard chromaNr > 0.001 || lumaNr > 0.001 else { return [] }
        let safeSize = size.isFinite ? min(max(size, 0), 1) : defaultSize
        let sizeMult = exp2((safeSize - 0.5) * 2.0) // 0.5x .. 2.0x
        let fullLong = Float(max(max(fullWidth, fullHeight), 2000))
        let scale = fullLong / 2000.0
        let maxC: Float = chromaNr > 0.001 ? min(max(chromaReach * scale * sizeMult, 1.0), chromaMaxStep) : 0
        let maxL: Float = lumaNr > 0.001 ? min(max(2.0 * scale * sizeMult, 1.0), 8.0) : 0

        var result: [PassSpec] = []
        result.reserveCapacity(6)
        for step in [1, 2, 4, 8, 16, 32] {
            let sf = Float(step)
            let half = sf * 0.5
            let wc: Float = maxC <= 0 ? 0
                : (sf <= maxC ? 1 : (step > 1 ? max(0, (maxC - half) / half) : 1))
            let wl: Float = maxL <= 0 ? 0
                : (sf <= maxL ? 1 : (step > 1 ? max(0, (maxL - half) / half) : 1))
            if wc > 0.01 || wl > 0.01 {
                result.append(PassSpec(step: step, chromaWeight: wc, lumaWeight: wl))
            }
        }
        return result
    }

    /// Total spatial halo radius (sum of active octave strides) required for seam-free banded/tiled execution.
    public static func haloRadius(fullWidth: Int, fullHeight: Int, size: Float,
                                  chroma: Float, luma: Float, isMonochrome: Bool) -> Int {
        passes(fullWidth: fullWidth, fullHeight: fullHeight, size: size,
               chroma: chroma, luma: luma, isMonochrome: isMonochrome)
            .reduce(0) { $0 + $1.step }
    }

    /// Runs the consecutive-octave à-trous density-space filter in place on net analytical density planes.
    ///
    /// - Parameters:
    ///   - planes: `[C, M, Y]` for color or `[Ag]` for monochrome. Moved out before ping-ponging to
    ///     avoid copy-on-write buffer duplication.
    ///   - fullWidth / fullHeight: Full frame dimensions (used to scale physical octave reach consistently
    ///     across fit previews, bands, tiles, and full exports; defaults to `width` / `height`).
    ///   - validMask: Optional `1 = valid film`, `0 = opaque holder or bare light` mask (preferred over
    ///     threshold heuristics so stock dye peaks and negative unmix values never misfire).
    public static func filterNetDensities(
        _ planes: inout [[Float]], width: Int, height: Int,
        fullWidth: Int? = nil, fullHeight: Int? = nil,
        isMonochrome: Bool,
        chroma: Float, luma: Float,
        detail: Float = defaultDetail, size: Float = defaultSize,
        validMask: [UInt8]? = nil,
        opaqueLimit: Float = 3.6
    ) {
        let chromaNr = isMonochrome ? 0 : (chroma.isFinite ? min(max(chroma, 0), 1) : 0)
        let lumaNr = luma.isFinite ? min(max(luma, 0), 1) : 0
        let detailNr = detail.isFinite ? min(max(detail, 0), 1) : defaultDetail
        let sizeNr = size.isFinite ? min(max(size, 0), 1) : defaultSize
        guard width > 0, height > 0 else { return }
        let passList = passes(fullWidth: fullWidth ?? width, fullHeight: fullHeight ?? height,
                              size: sizeNr, chroma: chromaNr, luma: lumaNr, isMonochrome: isMonochrome)
        guard !passList.isEmpty else { return }
        let count = width * height
        guard !planes.isEmpty, planes[0].count >= count else { return }
        if !isMonochrome {
            guard planes.count >= 3, planes[1].count >= count, planes[2].count >= count else { return }
        }

        let detailMult = exp2((0.5 - detailNr) * 2.0)
        let safeOpaque = max(opaqueLimit, 1.5)
        let lumaBaseBlend: Float = lumaNr > 0.001 ? (0.85 * pow(lumaNr, 0.80)) : 0
        let hasMask = (validMask?.count ?? 0) >= count

        expNegTable.withUnsafeBufferPointer { expPtr in
            guard let expTbl = expPtr.baseAddress else { return }
            func runWithMask(_ planes: inout [[Float]], _ maskPtr: UnsafePointer<UInt8>?) {
                if isMonochrome {
                    // Move plane 0 out so ping-pong swap never triggers CoW copies.
                    var src = [Float]()
                    swap(&src, &planes[0])
                    var dst = [Float](repeating: 0, count: count)
                    let lCurve = sqrt(lumaNr)

                    for (pi, spec) in passList.enumerated() {
                        let lBlend = lumaBaseBlend * spec.lumaWeight
                        if lBlend <= 0.001 { continue }
                        let stride = max(spec.step, 1)
                        let passScale = max(0.45, pow(0.80, Float(pi)))
                        src.withUnsafeBufferPointer { srcPtr in
                            dst.withUnsafeMutableBufferPointer { dstPtr in
                                guard let sBase = srcPtr.baseAddress, let dBase = dstPtr.baseAddress else { return }
                                ParallelWork.forEach(iterations: height) { y in
                                    let rowOff = y * width
                                    let ny0 = max(0, min(height - 1, y - stride)) * width
                                    let ny1 = rowOff
                                    let ny2 = max(0, min(height - 1, y + stride)) * width
                                    for x in 0..<width {
                                        let idx = rowOff + x
                                        let d0 = sBase[idx]
                                        let valid0 = maskPtr != nil
                                            ? (maskPtr![idx] != 0)
                                            : (d0.isFinite && d0 > -5.0 && d0 < safeOpaque)
                                        if !valid0 {
                                            dBase[idx] = d0
                                            continue
                                        }
                                        let shadowBoost = 1.0 - smoothstep(0.05, 0.48, d0)
                                        let denseBoost = smoothstep(1.45, 2.45, d0)
                                        let snrL = 1.0 + 0.50 * shadowBoost + 0.35 * denseBoost
                                        let sigmaY = (0.028 + 0.068 * lCurve) * detailMult * snrL * passScale
                                        let inv2Y = 0.5 / (sigmaY * sigmaY)

                                        let nx0 = max(0, min(width - 1, x - stride))
                                        let nx1 = x
                                        let nx2 = max(0, min(width - 1, x + stride))

                                        var sumD: Float = 0
                                        var wSum: Float = 0
                                        for dy in 0..<3 {
                                            let rBase = dy == 0 ? ny0 : (dy == 1 ? ny1 : ny2)
                                            let wy: Float = dy == 1 ? 0.5 : 0.25
                                            for dx in 0..<3 {
                                                let nx = dx == 0 ? nx0 : (dx == 1 ? nx1 : nx2)
                                                let ni = rBase + nx
                                                let dn = sBase[ni]
                                                let validN = maskPtr != nil
                                                    ? (maskPtr![ni] != 0)
                                                    : (dn.isFinite && dn > -5.0 && dn < safeOpaque)
                                                if !validN { continue }
                                                let wSp = wy * (dx == 1 ? 0.5 : 0.25)
                                                let dd = dn - d0
                                                let wl = wSp * fastExpNeg(dd * dd * inv2Y, table: expTbl)
                                                sumD += wl * dn
                                                wSum += wl
                                            }
                                        }
                                        dBase[idx] = wSum > 1e-6 ? d0 + lBlend * (sumD / wSum - d0) : d0
                                    }
                                }
                            }
                        }
                        swap(&src, &dst)
                    }
                    swap(&planes[0], &src)
                    return
                }

                // Move all 3 planes out of `planes` so ping-ponging maintains refcount == 1 (zero CoW copy!).
                var srcC = [Float](), srcM = [Float](), srcY = [Float]()
                swap(&srcC, &planes[0])
                swap(&srcM, &planes[1])
                swap(&srcY, &planes[2])
                var dstC = [Float](repeating: 0, count: count)
                var dstM = [Float](repeating: 0, count: count)
                var dstY = [Float](repeating: 0, count: count)

                let cCurve = sqrt(chromaNr)
                let lCurve = sqrt(lumaNr)
                let sigmaYGuide = (0.065 + 0.085 * cCurve) * detailMult
                let inv2Guide = 0.5 / (sigmaYGuide * sigmaYGuide)

                for (pi, spec) in passList.enumerated() {
                    let cBlend = chromaBlend(chromaNr) * spec.chromaWeight
                    let chromaWidth = max(chromaMinWidth, chromaFirstWidth * pow(chromaWidthDecay, Float(pi)))
                    let lBlend = lumaBaseBlend * spec.lumaWeight
                    if cBlend <= 0.001 && lBlend <= 0.001 { continue }
                    let stride = max(spec.step, 1)
                    let passScale = max(0.45, pow(0.80, Float(pi)))

                    srcC.withUnsafeBufferPointer { sCPtr in
                        srcM.withUnsafeBufferPointer { sMPtr in
                            srcY.withUnsafeBufferPointer { sYPtr in
                                dstC.withUnsafeMutableBufferPointer { dCPtr in
                                    dstM.withUnsafeMutableBufferPointer { dMPtr in
                                        dstY.withUnsafeMutableBufferPointer { dYPtr in
                                            guard let sc = sCPtr.baseAddress, let sm = sMPtr.baseAddress,
                                                  let sy = sYPtr.baseAddress, let dc = dCPtr.baseAddress,
                                                  let dm = dMPtr.baseAddress, let dy = dYPtr.baseAddress else { return }
                                            ParallelWork.forEach(iterations: height) { y in
                                                let rowOff = y * width
                                                let ny0 = max(0, min(height - 1, y - stride)) * width
                                                let ny1 = rowOff
                                                let ny2 = max(0, min(height - 1, y + stride)) * width
                                                for x in 0..<width {
                                                    let idx = rowOff + x
                                                    let c0 = sc[idx], m0 = sm[idx], yv0 = sy[idx]
                                                    let valid0: Bool = {
                                                        if let maskPtr { return maskPtr[idx] != 0 }
                                                        let hi = max(c0, max(m0, yv0))
                                                        let lo = min(c0, min(m0, yv0))
                                                        return c0.isFinite && m0.isFinite && yv0.isFinite && hi < safeOpaque && lo > -0.34
                                                    }()
                                                    if !valid0 {
                                                        dc[idx] = c0; dm[idx] = m0; dy[idx] = yv0
                                                        continue
                                                    }
                                                    let l0 = 0.28 * c0 + 0.56 * m0 + 0.16 * yv0
                                                    let u0 = c0 - m0
                                                    let v0 = yv0 - m0

                                                    let shadowBoost = 1.0 - smoothstep(0.05, 0.48, l0)
                                                    let denseBoost = smoothstep(1.45, 2.45, l0)
                                                    let snrC = 1.0 + 0.70 * shadowBoost + 0.55 * denseBoost
                                                    let snrL = 1.0 + 0.50 * shadowBoost + 0.35 * denseBoost
                                                    let sigmaU = (0.055 + 0.125 * cCurve) * detailMult * snrC * chromaWidth
                                                    let sigmaV = (0.070 + 0.165 * cCurve) * detailMult * snrC * chromaWidth
                                                    let sigmaY = (0.028 + 0.068 * lCurve) * detailMult * snrL * passScale
                                                    let inv2U = 0.5 / (sigmaU * sigmaU)
                                                    let inv2V = 0.5 / (sigmaV * sigmaV)
                                                    let inv2Y = 0.5 / (sigmaY * sigmaY)

                                                    let nx0 = max(0, min(width - 1, x - stride))
                                                    let nx1 = x
                                                    let nx2 = max(0, min(width - 1, x + stride))

                                                    // 5-tap median (center, N, S, E, W) chroma reference, on the one-pixel
                                                    // octave only: further apart it votes small coloured detail out.
                                                    var uRef = u0
                                                    var vRef = v0
                                                    if cBlend > 0.001 && stride == 1 {
                                                        @inline(__always)
                                                        func cardinalUV(_ ni: Int) -> (Float, Float) {
                                                            let cn = sc[ni], mn = sm[ni], yn = sy[ni]
                                                            let ok: Bool = {
                                                                if let maskPtr { return maskPtr[ni] != 0 }
                                                                let hi = max(cn, max(mn, yn))
                                                                let lo = min(cn, min(mn, yn))
                                                                return cn.isFinite && mn.isFinite && yn.isFinite && hi < safeOpaque && lo > -0.34
                                                            }()
                                                            return ok ? (cn - mn, yn - mn) : (u0, v0)
                                                        }
                                                        let (uN, vN) = cardinalUV(ny0 + nx1)
                                                        let (uS, vS) = cardinalUV(ny2 + nx1)
                                                        let (uW, vW) = cardinalUV(ny1 + nx0)
                                                        let (uE, vE) = cardinalUV(ny1 + nx2)
                                                        uRef = median5(u0, uN, uS, uW, uE)
                                                        vRef = median5(v0, vN, vS, vW, vE)
                                                    }

                                                    var sumU: Float = 0, sumV: Float = 0, wSumC: Float = 0
                                                    var sumY: Float = 0, wSumL: Float = 0

                                                    for rowStep in 0..<3 {
                                                        let rBase = rowStep == 0 ? ny0 : (rowStep == 1 ? ny1 : ny2)
                                                        let wy: Float = rowStep == 1 ? 0.5 : 0.25
                                                        for colStep in 0..<3 {
                                                            let nx = colStep == 0 ? nx0 : (colStep == 1 ? nx1 : nx2)
                                                            let ni = rBase + nx
                                                            let cn = sc[ni], mn = sm[ni], yn = sy[ni]
                                                            let validN: Bool = {
                                                                if let maskPtr { return maskPtr[ni] != 0 }
                                                                let hi = max(cn, max(mn, yn))
                                                                let lo = min(cn, min(mn, yn))
                                                                return cn.isFinite && mn.isFinite && yn.isFinite && hi < safeOpaque && lo > -0.34
                                                            }()
                                                            if !validN { continue }
                                                            let wSp = wy * (colStep == 1 ? 0.5 : 0.25)
                                                            let ln = 0.28 * cn + 0.56 * mn + 0.16 * yn
                                                            let dL = ln - l0
                                                            if cBlend > 0.001 {
                                                                let un = cn - mn
                                                                let vn = yn - mn
                                                                let du = un - uRef
                                                                let dv = vn - vRef
                                                                let wc = wSp * fastExpNeg(
                                                                    dL * dL * inv2Guide + du * du * inv2U + dv * dv * inv2V,
                                                                    table: expTbl)
                                                                sumU += wc * un
                                                                sumV += wc * vn
                                                                wSumC += wc
                                                            }
                                                            if lBlend > 0.001 {
                                                                let wl = wSp * fastExpNeg(dL * dL * inv2Y, table: expTbl)
                                                                sumY += wl * ln
                                                                wSumL += wl
                                                            }
                                                        }
                                                    }

                                                    let lOut = (lBlend > 0.001 && wSumL > 1e-6) ? (l0 + lBlend * (sumY / wSumL - l0)) : l0
                                                    let uOut = (cBlend > 0.001 && wSumC > 1e-6) ? (u0 + cBlend * (sumU / wSumC - u0)) : u0
                                                    let vOut = (cBlend > 0.001 && wSumC > 1e-6) ? (v0 + cBlend * (sumV / wSumC - v0)) : v0
                                                    let mOut = lOut - 0.28 * uOut - 0.16 * vOut
                                                    dc[idx] = mOut + uOut
                                                    dm[idx] = mOut
                                                    dy[idx] = mOut + vOut
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    swap(&srcC, &dstC)
                    swap(&srcM, &dstM)
                    swap(&srcY, &dstY)
                }

                swap(&planes[0], &srcC)
                swap(&planes[1], &srcM)
                swap(&planes[2], &srcY)
            }

            if hasMask, let validMask {
                validMask.withUnsafeBufferPointer { runWithMask(&planes, $0.baseAddress) }
            } else {
                runWithMask(&planes, nil)
            }
        }
    }

    /// Output of converting + denoising a linear scan into gross film record densities ready for
    /// `options.stage = .print` (`options.scanReading = nil`).
    public struct GrossDensityResult: Sendable {
        /// Interleaved RGBA32F gross film record densities `[D_R, D_G, D_B, 1]`.
        public var grossRGBA: [Float]
        /// Optional mask of bare-light / unreadable pixels (non-holder) to paint black after print.
        public var bareLight: [Bool]?
    }

    /// Converts and denoises a horizontal band (with top/bottom halo rows included) into gross film
    /// record densities, writing ONLY the interior `cropRows` into `grossOut` so 48 MP streaming
    /// exports stay in ~60–100 MB peak RAM with exact whole-frame equivalence.
    public static func filterScanBandToGrossDensities(
        rgba: UnsafeBufferPointer<Float>, width: Int, bandHeight: Int,
        fullWidth: Int, fullHeight: Int,
        cropRows: Range<Int>,
        stock: FilmStock, calibration: ApproximateNegativeScan,
        into grossOut: UnsafeMutableBufferPointer<Float>,
        bareLightRow: ((_ localRow: Int, _ x: Int) -> Void)? = nil
    ) {
        let count = width * bandHeight
        guard width > 0, bandHeight > 0, rgba.count >= count * 4,
              let src = rgba.baseAddress, let dst = grossOut.baseAddress else { return }
        let isMono = stock.isMonochrome
        let chroma = isMono ? 0 : calibration.chromaDenoise
        let luma = calibration.lumaDenoise

        let border = SIMD3<Float>(calibration.border[0], calibration.border[1], calibration.border[2])
        let flare = SIMD3<Float>(calibration.flare[0], calibration.flare[1], calibration.flare[2])
        let clear = SIMD3<Float>(max(border.x - flare.x, 1e-6),
                                 max(border.y - flare.y, 1e-6),
                                 max(border.z - flare.z, 1e-6))
        let base = SIMD3<Float>(calibration.baseDensity[0], calibration.baseDensity[1], calibration.baseDensity[2])
        let gains = SIMD3<Float>(calibration.gains[0], calibration.gains[1], calibration.gains[2])
        let minS = SIMD3<Float>(calibration.minimumSample[0], calibration.minimumSample[1], calibration.minimumSample[2])
        let maxS = SIMD3<Float>(calibration.maximumSample[0], calibration.maximumSample[1], calibration.maximumSample[2])
        let w0 = calibration.weights[0], w1 = calibration.weights[1], w2 = calibration.weights[2]

        let dyePeaks: SIMD3<Float> = {
            if isMono { return .one }
            let dyes = stock.spectralProfile.imageDyeDensity
            func peak(_ ch: Int) -> Float {
                guard ch < dyes.count, let m = dyes[ch].max(), m.isFinite, m > 1e-6 else { return 1 }
                return m
            }
            return SIMD3<Float>(peak(0), peak(1), peak(2))
        }()
        let opaqueVal = ApproximateNegativeScan.opaqueDensity

        var plane0 = [Float](repeating: 0, count: count)
        var plane1 = isMono ? [Float]() : [Float](repeating: 0, count: count)
        var plane2 = isMono ? [Float]() : [Float](repeating: 0, count: count)
        var validMask = [UInt8](repeating: 0, count: count)
        var bareLightMask = [UInt8](repeating: 0, count: count)
        var opaqueMask = [UInt8](repeating: 0, count: count)

        let lower = NegativeInterchange.range.lowerBound
        let upper = NegativeInterchange.range.upperBound

        if isMono {
            plane0.withUnsafeMutableBufferPointer { p0Ptr in
                validMask.withUnsafeMutableBufferPointer { vPtr in
                    bareLightMask.withUnsafeMutableBufferPointer { bPtr in
                        opaqueMask.withUnsafeMutableBufferPointer { oPtr in
                            guard let p0 = p0Ptr.baseAddress, let vm = vPtr.baseAddress,
                                  let bm = bPtr.baseAddress, let om = oPtr.baseAddress else { return }
                            ParallelWork.forEach(iterations: bandHeight) { y in
                                let row = y * width
                                for x in 0..<width {
                                    let i = row + x
                                    let off = i * 4
                                    let nr = src[off] - flare.x
                                    let ng = src[off + 1] - flare.y
                                    let nb = src[off + 2] - flare.z
                                    let bright = !(nr < maxS.x) || !(ng < maxS.y) || !(nb < maxS.z)
                                        || !nr.isFinite || !ng.isFinite || !nb.isFinite
                                    let dark = !(nr > minS.x) || !(ng > minS.y) || !(nb > minS.z)
                                    if bright {
                                        bm[i] = 1
                                        vm[i] = 0
                                        p0[i] = 0
                                    } else if dark {
                                        om[i] = 1
                                        vm[i] = 0
                                        p0[i] = opaqueVal
                                    } else {
                                        let dg = -log10(ng / clear.y)
                                        let gross = min(max(base.y + dg, lower), upper)
                                        p0[i] = gross - base.y
                                        vm[i] = 1
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } else {
            plane0.withUnsafeMutableBufferPointer { p0Ptr in
                plane1.withUnsafeMutableBufferPointer { p1Ptr in
                    plane2.withUnsafeMutableBufferPointer { p2Ptr in
                        validMask.withUnsafeMutableBufferPointer { vPtr in
                            bareLightMask.withUnsafeMutableBufferPointer { bPtr in
                                opaqueMask.withUnsafeMutableBufferPointer { oPtr in
                                    guard let p0 = p0Ptr.baseAddress, let p1 = p1Ptr.baseAddress,
                                          let p2 = p2Ptr.baseAddress, let vm = vPtr.baseAddress,
                                          let bm = bPtr.baseAddress, let om = oPtr.baseAddress else { return }
                                    ParallelWork.forEach(iterations: bandHeight) { y in
                                        let row = y * width
                                        for x in 0..<width {
                                            let i = row + x
                                            let off = i * 4
                                            let nr = src[off] - flare.x
                                            let ng = src[off + 1] - flare.y
                                            let nb = src[off + 2] - flare.z
                                            let bright = !(nr < maxS.x) || !(ng < maxS.y) || !(nb < maxS.z)
                                                || !nr.isFinite || !ng.isFinite || !nb.isFinite
                                            let dark = !(nr > minS.x) && !(ng > minS.y) && !(nb > minS.z)
                                            if bright {
                                                bm[i] = 1
                                                vm[i] = 0
                                                p0[i] = 0; p1[i] = 0; p2[i] = 0
                                            } else if dark {
                                                om[i] = 1
                                                vm[i] = 0
                                                p0[i] = opaqueVal * dyePeaks.x
                                                p1[i] = opaqueVal * dyePeaks.y
                                                p2[i] = opaqueVal * dyePeaks.z
                                            } else {
                                                let s0 = -log10(max(nr, clear.x * 1e-6) / clear.x)
                                                let s1 = -log10(max(ng, clear.y * 1e-6) / clear.y)
                                                let s2 = -log10(max(nb, clear.z * 1e-6) / clear.z)
                                                let r0 = w0.x * s0 + w0.y * s1 + w0.z * s2
                                                let r1 = w1.x * s0 + w1.y * s1 + w1.z * s2
                                                let r2 = w2.x * s0 + w2.y * s1 + w2.z * s2
                                                let g0 = min(max(base.x + gains.x * r0 + calibration.balance(record: 0, read: r0), lower), upper)
                                                let g1 = min(max(base.y + gains.y * r1 + calibration.balance(record: 1, read: r1), lower), upper)
                                                let g2 = min(max(base.z + gains.z * r2 + calibration.balance(record: 2, read: r2), lower), upper)
                                                p0[i] = (g0 - base.x) * dyePeaks.x
                                                p1[i] = (g1 - base.y) * dyePeaks.y
                                                p2[i] = (g2 - base.z) * dyePeaks.z
                                                vm[i] = 1
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        var planes: [[Float]] = isMono ? [plane0] : [plane0, plane1, plane2]
        // Release local copies before filtering so `planes` uniquely owns each buffer (refcount == 1).
        plane0 = []; plane1 = []; plane2 = []

        filterNetDensities(&planes, width: width, height: bandHeight,
                           fullWidth: fullWidth, fullHeight: fullHeight,
                           isMonochrome: isMono,
                           chroma: chroma, luma: luma,
                           detail: calibration.denoiseDetail, size: calibration.denoiseSize,
                           validMask: validMask)

        let invPeak = SIMD3<Float>(1 / dyePeaks.x, 1 / dyePeaks.y, 1 / dyePeaks.z)
        let outHeight = cropRows.count
        if isMono {
            planes[0].withUnsafeBufferPointer { p0Ptr in
                guard let p0 = p0Ptr.baseAddress else { return }
                ParallelWork.forEach(iterations: outHeight) { localY in
                    let srcY = cropRows.lowerBound + localY
                    let srcRow = srcY * width
                    let dstRow = localY * width
                    for x in 0..<width {
                        let si = srcRow + x
                        let off = (dstRow + x) * 4
                        if bareLightMask[si] != 0 {
                            dst[off] = base.x; dst[off + 1] = base.y; dst[off + 2] = base.z
                        } else if opaqueMask[si] != 0 {
                            dst[off] = min(base.x + opaqueVal, upper)
                            dst[off + 1] = min(base.y + opaqueVal, upper)
                            dst[off + 2] = min(base.z + opaqueVal, upper)
                        } else {
                            let d = p0[si]
                            dst[off] = min(max(base.x + d, lower), upper)
                            dst[off + 1] = min(max(base.y + d, lower), upper)
                            dst[off + 2] = min(max(base.z + d, lower), upper)
                        }
                        dst[off + 3] = 1
                    }
                }
            }
        } else {
            planes[0].withUnsafeBufferPointer { p0Ptr in
                planes[1].withUnsafeBufferPointer { p1Ptr in
                    planes[2].withUnsafeBufferPointer { p2Ptr in
                        guard let p0 = p0Ptr.baseAddress, let p1 = p1Ptr.baseAddress,
                              let p2 = p2Ptr.baseAddress else { return }
                        ParallelWork.forEach(iterations: outHeight) { localY in
                            let srcY = cropRows.lowerBound + localY
                            let srcRow = srcY * width
                            let dstRow = localY * width
                            for x in 0..<width {
                                let si = srcRow + x
                                let off = (dstRow + x) * 4
                                if bareLightMask[si] != 0 {
                                    dst[off] = base.x; dst[off + 1] = base.y; dst[off + 2] = base.z
                                } else if opaqueMask[si] != 0 {
                                    dst[off] = min(base.x + opaqueVal, upper)
                                    dst[off + 1] = min(base.y + opaqueVal, upper)
                                    dst[off + 2] = min(base.z + opaqueVal, upper)
                                } else {
                                    dst[off] = min(max(base.x + p0[si] * invPeak.x, lower), upper)
                                    dst[off + 1] = min(max(base.y + p1[si] * invPeak.y, lower), upper)
                                    dst[off + 2] = min(max(base.z + p2[si] * invPeak.z, lower), upper)
                                }
                                dst[off + 3] = 1
                            }
                        }
                    }
                }
            }
        }

        if let bareLightRow {
            for localY in 0..<outHeight {
                let srcRow = (cropRows.lowerBound + localY) * width
                for x in 0..<width where bareLightMask[srcRow + x] != 0 {
                    bareLightRow(localY, x)
                }
            }
        }
    }

    /// Whole-frame convenience wrapper over `filterScanBandToGrossDensities`.
    public static func filterScanToGrossDensities(
        rgba: [Float], width: Int, height: Int,
        fullWidth: Int? = nil, fullHeight: Int? = nil,
        stock: FilmStock, calibration: ApproximateNegativeScan
    ) -> GrossDensityResult {
        let count = width * height
        var grossRGBA = [Float](repeating: 1, count: count * 4)
        var bareLight: [Bool]? = nil
        rgba.withUnsafeBufferPointer { src in
            grossRGBA.withUnsafeMutableBufferPointer { dst in
                filterScanBandToGrossDensities(
                    rgba: src, width: width, bandHeight: height,
                    fullWidth: fullWidth ?? width, fullHeight: fullHeight ?? height,
                    cropRows: 0..<height, stock: stock, calibration: calibration,
                    into: dst,
                    bareLightRow: { y, x in
                        if bareLight == nil { bareLight = [Bool](repeating: false, count: count) }
                        bareLight![y * width + x] = true
                    })
            }
        }
        return GrossDensityResult(grossRGBA: grossRGBA, bareLight: bareLight)
    }

    /// Seam-free, bounded-memory in-place denoiser for linear Rec. 2020 scan RGBA in net log-density
    /// space (`-log10((sample - flare) / (border - flare))`). Processes large buffers in 256-row bands
    /// with a rolling original-row halo so peak scratch memory stays bounded (~25 MB at 48 MP) while
    /// producing results bit-identical to whole-frame filtering.
    public static func filterLinearScanRGBA(
        _ rgba: UnsafeMutableBufferPointer<Float>, width: Int, height: Int,
        fullWidth: Int? = nil, fullHeight: Int? = nil,
        border: SIMD3<Float>, flare: SIMD3<Float> = .zero,
        chroma: Float, luma: Float,
        detail: Float = defaultDetail, size: Float = defaultSize,
        isMonochrome: Bool = false
    ) {
        let chromaNr = isMonochrome ? 0 : (chroma.isFinite ? min(max(chroma, 0), 1) : 0)
        let lumaNr = luma.isFinite ? min(max(luma, 0), 1) : 0
        let fw = fullWidth ?? width
        let fh = fullHeight ?? height
        let count = width * height
        guard width > 0, height > 0, rgba.count >= count * 4,
              (chromaNr > 0.001 || lumaNr > 0.001),
              let basePtr = rgba.baseAddress else { return }

        let clear = SIMD3<Float>(max(border.x - flare.x, 1e-6),
                                 max(border.y - flare.y, 1e-6),
                                 max(border.z - flare.z, 1e-6))
        let halo = haloRadius(fullWidth: fw, fullHeight: fh, size: size,
                              chroma: chromaNr, luma: lumaNr, isMonochrome: isMonochrome)
        guard halo > 0 else { return }

        let bandStep = 256
        let rowFloats = width * 4
        var prevTail = [Float]()
        var prevTailStartY = 0
        var prevTailRows = 0

        var y0 = 0
        while y0 < height {
            let y1 = min(height, y0 + bandStep)
            let srcY0 = max(0, y0 - halo)
            let srcY1 = min(height, y1 + halo)
            let bandH = srcY1 - srcY0
            let bandCount = width * bandH

            // Save original tail rows that the NEXT band will need as its top halo BEFORE writing y0..<y1.
            let nextTailStart = max(y0, y1 - halo)
            let nextTailRows = y1 < height ? (y1 - nextTailStart) : 0
            var nextTail = [Float]()
            if nextTailRows > 0 {
                nextTail = [Float](repeating: 0, count: nextTailRows * rowFloats)
                nextTail.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.update(from: basePtr + nextTailStart * rowFloats,
                                            count: nextTailRows * rowFloats)
                }
            }

            var plane0 = [Float](repeating: 0, count: bandCount)
            var plane1 = isMonochrome ? [Float]() : [Float](repeating: 0, count: bandCount)
            var plane2 = isMonochrome ? [Float]() : [Float](repeating: 0, count: bandCount)
            var valid = [UInt8](repeating: 0, count: bandCount)

            prevTail.withUnsafeBufferPointer { tailBuf in
                let tailPtr = tailBuf.baseAddress
                @inline(__always)
                func rowSource(_ absY: Int) -> UnsafePointer<Float> {
                    if prevTailRows > 0 && absY >= prevTailStartY && absY < prevTailStartY + prevTailRows,
                       let tailPtr {
                        return tailPtr + (absY - prevTailStartY) * rowFloats
                    }
                    return UnsafePointer(basePtr + absY * rowFloats)
                }

                if isMonochrome {
                    plane0.withUnsafeMutableBufferPointer { p0Ptr in
                        valid.withUnsafeMutableBufferPointer { vPtr in
                            guard let p0 = p0Ptr.baseAddress, let vm = vPtr.baseAddress else { return }
                            ParallelWork.forEach(iterations: bandH) { by in
                                let rowPtr = rowSource(srcY0 + by)
                                let row = by * width
                                for x in 0..<width {
                                    let off = x * 4
                                    let nr = rowPtr[off] - flare.x
                                    let ng = rowPtr[off + 1] - flare.y
                                    let nb = rowPtr[off + 2] - flare.z
                                    if nr.isFinite && ng.isFinite && nb.isFinite
                                        && nr > 0 && ng > 0 && nb > 0 {
                                        let dg = -log10(ng / clear.y)
                                        if dg.isFinite && dg < 3.6 && dg > -0.34 {
                                            p0[row + x] = dg
                                            vm[row + x] = 1
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else {
                    plane0.withUnsafeMutableBufferPointer { p0Ptr in
                        plane1.withUnsafeMutableBufferPointer { p1Ptr in
                            plane2.withUnsafeMutableBufferPointer { p2Ptr in
                                valid.withUnsafeMutableBufferPointer { vPtr in
                                    guard let p0 = p0Ptr.baseAddress, let p1 = p1Ptr.baseAddress,
                                          let p2 = p2Ptr.baseAddress, let vm = vPtr.baseAddress else { return }
                                    ParallelWork.forEach(iterations: bandH) { by in
                                        let rowPtr = rowSource(srcY0 + by)
                                        let row = by * width
                                        for x in 0..<width {
                                            let off = x * 4
                                            let nr = rowPtr[off] - flare.x
                                            let ng = rowPtr[off + 1] - flare.y
                                            let nb = rowPtr[off + 2] - flare.z
                                            if nr.isFinite && ng.isFinite && nb.isFinite
                                                && nr > 0 && ng > 0 && nb > 0 {
                                                let dc = -log10(nr / clear.x)
                                                let dm = -log10(ng / clear.y)
                                                let dy = -log10(nb / clear.z)
                                                let hi = max(dc, max(dm, dy))
                                                let lo = min(dc, min(dm, dy))
                                                if hi.isFinite && lo.isFinite && hi < 3.6 && lo > -0.34 {
                                                    p0[row + x] = dc
                                                    p1[row + x] = dm
                                                    p2[row + x] = dy
                                                    vm[row + x] = 1
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            var planes: [[Float]] = isMonochrome ? [plane0] : [plane0, plane1, plane2]
            plane0 = []; plane1 = []; plane2 = []

            filterNetDensities(&planes, width: width, height: bandH,
                               fullWidth: fw, fullHeight: fh,
                               isMonochrome: isMonochrome,
                               chroma: chromaNr, luma: lumaNr,
                               detail: detail, size: size,
                               validMask: valid)

            let cropStart = y0 - srcY0
            let outH = y1 - y0
            if isMonochrome {
                planes[0].withUnsafeBufferPointer { p0Ptr in
                    valid.withUnsafeBufferPointer { vPtr in
                        guard let p0 = p0Ptr.baseAddress, let vm = vPtr.baseAddress else { return }
                        ParallelWork.forEach(iterations: outH) { ly in
                            let siRow = (cropStart + ly) * width
                            let dstRow = basePtr + (y0 + ly) * rowFloats
                            for x in 0..<width where vm[siRow + x] != 0 {
                                dstRow[x * 4 + 1] = flare.y + clear.y * pow(10, -p0[siRow + x])
                            }
                        }
                    }
                }
            } else {
                planes[0].withUnsafeBufferPointer { p0Ptr in
                    planes[1].withUnsafeBufferPointer { p1Ptr in
                        planes[2].withUnsafeBufferPointer { p2Ptr in
                            valid.withUnsafeBufferPointer { vPtr in
                                guard let p0 = p0Ptr.baseAddress, let p1 = p1Ptr.baseAddress,
                                      let p2 = p2Ptr.baseAddress, let vm = vPtr.baseAddress else { return }
                                ParallelWork.forEach(iterations: outH) { ly in
                                    let siRow = (cropStart + ly) * width
                                    let dstRow = basePtr + (y0 + ly) * rowFloats
                                    for x in 0..<width where vm[siRow + x] != 0 {
                                        let si = siRow + x
                                        let off = x * 4
                                        dstRow[off] = flare.x + clear.x * pow(10, -p0[si])
                                        dstRow[off + 1] = flare.y + clear.y * pow(10, -p1[si])
                                        dstRow[off + 2] = flare.z + clear.z * pow(10, -p2[si])
                                    }
                                }
                            }
                        }
                    }
                }
            }

            prevTail = nextTail
            prevTailStartY = nextTailStart
            prevTailRows = nextTailRows
            y0 = y1
        }
    }
}
