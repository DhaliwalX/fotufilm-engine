import Foundation

/// Density-space green-tint & tonal-crossover neutralization for scanned color negatives.
///
/// Operates upstream in unmixed negative density and inverse-H&D log-exposure space so every print
/// receiver (Digital Reference, optical RA-4 papers, Lab Scan, Cinema Print, CPU/Halide, and Vogel
/// GPU) receives neutral greys and matched channel slopes without print-stage hacks:
///
/// 1. **Hybrid Inverse-H&D Slope Calibration (`gains`)**: combines neutral-core IRLS regression and
///    local same-surface shading-edge gradients (`Δh_c / Δh_G`) in inverse-H&D log-exposure space
///    (where true neutrals have unit slope `1.0` regardless of H&D gamma differences), removing the
///    broadband Red/Cyan spectral-skirt slope deficit even on a single frame.
/// 2. **Orthogonal Planckian / `Duv` Decoupled Balance**: decomposes the neutral exposure shift along
///    each stock's exact orthonormal `(Warm–Cool, Green–Magenta)` basis derived from
///    `stock.spectralProfile.layerSensitivity`. Warm–Cool follows `balanceStrength` (preserving
///    golden hour, tungsten, and cool shade); Green–Magenta (`Duv`) neutralizes at
///    `1 - (1 - balanceStrength)^3` (~97% at 0.68) with a quantile-based foliage safety guard so
///    lush green scenes with neutral sky/highlights are never pushed magenta.
extension ApproximateNegativeScan {
    /// Compact area-averaged grid of net raw scanner densities (`[dR, dG, dB]`, `w = validShare`)
    /// over the central 80% picture area, captured once per framing inside `measureFrame`.
    public struct DensityGrid: Equatable, Sendable {
        public let width: Int
        public let height: Int
        /// Per-cell mean net scanner density over clear film in `xyz`, and valid pixel fraction in `w`.
        public let cells: [SIMD4<Float>]

        public init(width: Int, height: Int, cells: [SIMD4<Float>]) {
            self.width = width
            self.height = height
            self.cells = cells
        }
    }

    /// Result of density-space neutral-core + local-edge inverse-H&D analysis on a frame's `DensityGrid`.
    public struct GridAnalysis: Equatable, Sendable {
        /// Solved or supplied per-record density slope gains `[gR, 1, gB]`.
        public var gains: SIMD3<Float>
        /// Full log10 exposure shift `[ΔlogH_R, 0, ΔlogH_B]` neutralizing the post-gain neutral core.
        public var fullExposure: SIMD3<Float>
        /// 20th and 80th percentiles of per-cell green-magenta tint (in stops, positive = green cast).
        public var tintQuantiles: (q20: Float, q80: Float)?
        /// Reliability of the tonal slope estimate in `[0, 1]`.
        public var reliability: Float
        /// Post-gain unmixed neutral-core density centroid `[uR, uG, uB]` (for live UI diagnostics).
        public var neutralCentroid: SIMD3<Float>?

        public static func == (lhs: GridAnalysis, rhs: GridAnalysis) -> Bool {
            lhs.gains == rhs.gains
                && lhs.fullExposure == rhs.fullExposure
                && lhs.tintQuantiles?.q20 == rhs.tintQuantiles?.q20
                && lhs.tintQuantiles?.q80 == rhs.tintQuantiles?.q80
                && lhs.reliability == rhs.reliability
                && lhs.neutralCentroid == rhs.neutralCentroid
        }
    }

    /// Automatic single-frame density-slope clamp range (tighter than roll `contrastRange` so
    /// single-frame scenes with unusual color distributions stay physically bounded).
    public static let autoSlopeRange: ClosedRange<Float> = 0.78...1.30

    /// Downsamples the valid central-80% raw density arrays computed in `measureFrame` into a
    /// compact `<= 64`-wide `DensityGrid` in a single linear pass.
    static func buildDensityGrid(d0: [Float], d1: [Float], d2: [Float],
                                 width: Int, height: Int, maxEdge: Int = 64) -> DensityGrid? {
        guard width >= 2, height >= 2,
              d0.count == width * height, d1.count == width * height, d2.count == width * height
        else { return nil }
        let longEdge = max(width, height)
        let gw: Int, gh: Int
        if longEdge <= maxEdge {
            gw = width
            gh = height
        } else if width >= height {
            gw = maxEdge
            gh = max(2, Int((Float(height) * Float(maxEdge) / Float(width)).rounded()))
        } else {
            gh = maxEdge
            gw = max(2, Int((Float(width) * Float(maxEdge) / Float(height)).rounded()))
        }
        let cellCount = gw * gh
        var sumR = [Double](repeating: 0, count: cellCount)
        var sumG = [Double](repeating: 0, count: cellCount)
        var sumB = [Double](repeating: 0, count: cellCount)
        var validCount = [Int](repeating: 0, count: cellCount)
        var totalCount = [Int](repeating: 0, count: cellCount)

        for y in 0..<height {
            let gy = min(gh - 1, (y * gh) / height)
            let srcRow = y * width
            let dstRow = gy * gw
            for x in 0..<width {
                let gx = min(gw - 1, (x * gw) / width)
                let di = dstRow + gx
                totalCount[di] += 1
                let si = srcRow + x
                let r = d0[si], g = d1[si], b = d2[si]
                if r.isFinite && g.isFinite && b.isFinite {
                    sumR[di] += Double(r)
                    sumG[di] += Double(g)
                    sumB[di] += Double(b)
                    validCount[di] += 1
                }
            }
        }
        var cells = [SIMD4<Float>](repeating: .zero, count: cellCount)
        var anyValid = 0
        for i in 0..<cellCount {
            let vc = validCount[i]
            let tc = totalCount[i]
            if vc > 0 && tc > 0 {
                let inv = 1.0 / Double(vc)
                cells[i] = SIMD4(Float(sumR[i] * inv), Float(sumG[i] * inv), Float(sumB[i] * inv),
                                 Float(vc) / Float(tc))
                anyValid += 1
            }
        }
        return anyValid >= 16 ? DensityGrid(width: gw, height: gh, cells: cells) : nil
    }

    /// Exact orthonormal `(warm, tint)` basis vectors in `(ΔlogH_R, ΔlogH_B)` exposure space
    /// (relative to Green) derived from `stock`'s spectral layer sensitivities across Planckian
    /// illuminants `3200 K → 5500 K → 8000 K`.
    ///
    /// - `warm`: unit vector along natural Planckian temperature shifts (`+R, -B`).
    /// - `tint`: orthogonal unit vector along Green–Magenta / `Duv` shifts (`+R, +B`, where
    ///   positive projection neutralizes a green cast).
    public static func planckianBasis(for stock: FilmStock) -> (warm: SIMD2<Float>, tint: SIMD2<Float>) {
        let fallbackWarm = SIMD2<Float>(0.582, -0.813)
        let fallbackTint = SIMD2<Float>(0.813, 0.582)
        guard !stock.isMonochrome else { return (fallbackWarm, fallbackTint) }
        let sens = stock.spectralProfile.layerSensitivity
        guard sens.count >= 3, sens[0].count == SpectralGrid.count,
              sens[1].count == SpectralGrid.count, sens[2].count == SpectralGrid.count else {
            return (fallbackWarm, fallbackTint)
        }
        func planckLogE(_ kelvin: Double) -> SIMD3<Double> {
            let h = 6.62607015e-34
            let c = 2.99792458e8
            let k = 1.380649e-23
            var sum = SIMD3<Double>.zero
            for i in 0..<SpectralGrid.count {
                let wlNm = Double(SpectralGrid.wavelengths[i])
                let lm = wlNm * 1e-9
                let denom = exp(h * c / (lm * k * kelvin)) - 1.0
                let spd = denom > 0 ? (2.0 * h * c * c / pow(lm, 5.0)) / denom : 0.0
                sum.x += Double(max(sens[0][i], 0)) * spd
                sum.y += Double(max(sens[1][i], 0)) * spd
                sum.z += Double(max(sens[2][i], 0)) * spd
            }
            return SIMD3(log10(max(sum.x, 1e-30)), log10(max(sum.y, 1e-30)), log10(max(sum.z, 1e-30)))
        }
        let e32 = planckLogE(3200.0)
        let e55 = planckLogE(5500.0)
        let e80 = planckLogE(8000.0)
        let dw = (e32 - e55) - SIMD3(repeating: e32.y - e55.y)
        let dc = (e80 - e55) - SIMD3(repeating: e80.y - e55.y)
        let vx = Float(dw.x - dc.x)
        let vz = Float(dw.z - dc.z)
        let len = hypot(vx, vz)
        guard len.isFinite, len > 1e-4 else { return (fallbackWarm, fallbackTint) }
        var uWarm = SIMD2<Float>(vx / len, vz / len)
        if uWarm.x < 0 { uWarm = -uWarm }
        var uTint = SIMD2<Float>(-uWarm.y, uWarm.x)
        if uTint.x < 0 { uTint = -uTint }
        guard uWarm.x > 0.2, uWarm.y < -0.2, uTint.x > 0.2, uTint.y > 0.2 else {
            return (fallbackWarm, fallbackTint)
        }
        return (uWarm, uTint)
    }

    /// Scales a full log10 exposure shift `full` (`[ΔlogH_R, 0, ΔlogH_B]`) by decoupling natural
    /// Warm–Cool (Planckian) scene lighting from non-scene Green–Magenta (`Duv`) cast.
    ///
    /// - Warm–Cool scales linearly with `balanceStrength` (preserving golden hour, tungsten, shade).
    /// - Green–Magenta scales by `1 - (1 - balanceStrength)^3` (~97% at `0.68`, `0` at `0`, `1` at `1`).
    /// - When `tintQuantiles` `(q20, q80)` (in stops, positive = green) are supplied, the green
    ///   floor shared by even the least-green 20% of pixels (`max(0, q20)`) gets full tint removal,
    ///   while green excess above that floor damps smoothly toward `balanceStrength` on wide-spread
    ///   foliage+sky scenes so lush green foliage never shifts magenta.
    public static func decoupledExposure(full: SIMD3<Float>, stock: FilmStock,
                                         balanceStrength: Float,
                                         tintQuantiles: (q20: Float, q80: Float)? = nil) -> SIMD3<Float> {
        guard !stock.isMonochrome else { return .zero }
        let b = balanceStrength.isFinite ? min(max(balanceStrength, 0), 1) : 1
        if b <= 1e-5 { return .zero }
        if b >= 1 - 1e-5 { return full }

        let log2Ten = log10(Float(2))
        let invLog2 = 1 / log2Ten
        let eR = full.x * invLog2
        let eB = full.z * invLog2
        let (uWarm, uTint) = planckianBasis(for: stock)
        let eWarm = eR * uWarm.x + eB * uWarm.y
        let eTint = eR * uTint.x + eB * uTint.y

        let sWarm = b
        let oneMinusB = 1 - b
        let sTint = 1 - oneMinusB * oneMinusB * oneMinusB // 0 at 0, 0.967 at 0.68, 1 at 1

        let adjTint: Float
        if eTint > 0, let q = tintQuantiles {
            let tFloor = min(eTint, max(0, q.q20))
            let tExcess = max(0, eTint - tFloor)
            let spread = max(0, q.q80 - q.q20)
            let guardShare = smoothstep(0.35, 0.70, spread) * smoothstep(0.18, -0.05, q.q20)
            let sExcess = sTint + guardShare * (sWarm - sTint)
            adjTint = sTint * tFloor + sExcess * tExcess
        } else if eTint < 0, let q = tintQuantiles {
            // Symmetric subject-failure guard for red/orange/magenta-dominant scenes (e.g. torii
            // gates, brick, sunsets): when the least-magenta 20% of pixels (`q80`) sit near neutral
            // across a wide spread, damp excess negative Duv so saturated warm subjects never push
            // neutral stone or shadows cyan-green.
            let tFloor = max(eTint, min(0, q.q80))
            let tExcess = min(0, eTint - tFloor)
            let spread = max(0, q.q80 - q.q20)
            let guardShare = smoothstep(0.35, 0.70, spread) * smoothstep(-0.18, 0.05, q.q80)
            let sExcess = sTint + guardShare * (sWarm * 0.5 - sTint)
            adjTint = sTint * tFloor + sExcess * tExcess
        } else {
            adjTint = sTint * eTint
        }
        let adjWarm = sWarm * eWarm
        let outR = min(max((adjWarm * uWarm.x + adjTint * uTint.x) * log2Ten,
                           exposureRange.lowerBound), exposureRange.upperBound)
        let outB = min(max((adjWarm * uWarm.y + adjTint * uTint.y) * log2Ten,
                           exposureRange.lowerBound), exposureRange.upperBound)
        return SIMD3(outR, 0, outB)
    }

    /// Combines roll-wide decoupled exposure (`rollFullExposure`) with a bounded, foliage-guarded
    /// per-frame `Duv` trim from `frameAnalysis` so a roll keeps consistent scene warmth/coolness
    /// while clearing both the roll's systematic scanner green cast and mild per-frame fluorescent
    /// drift without pushing green foliage frames magenta.
    public static func rollDecoupledExposure(stock: FilmStock,
                                             rollFullExposure: SIMD3<Float>,
                                             frameAnalysis: GridAnalysis?,
                                             balanceStrength: Float) -> SIMD3<Float> {
        guard !stock.isMonochrome else { return .zero }
        let b = balanceStrength.isFinite ? min(max(balanceStrength, 0), 1) : 1
        if b <= 1e-5 { return .zero }
        if b >= 1 - 1e-5, frameAnalysis == nil { return rollFullExposure }

        let log2Ten = log10(Float(2))
        let invLog2 = 1 / log2Ten
        let (uWarm, uTint) = planckianBasis(for: stock)

        let rR = rollFullExposure.x * invLog2
        let rB = rollFullExposure.z * invLog2
        let eWarmRoll = rR * uWarm.x + rB * uWarm.y
        let eTintRoll = rR * uTint.x + rB * uTint.y

        let sWarm = b
        let oneMinusB = 1 - b
        let sTint = 1 - oneMinusB * oneMinusB * oneMinusB

        var adjTint = sTint * eTintRoll
        if let frame = frameAnalysis {
            let fR = frame.fullExposure.x * invLog2
            let fB = frame.fullExposure.z * invLog2
            let eTintFrame = fR * uTint.x + fB * uTint.y
            var deltaTint = min(max(eTintFrame - eTintRoll, -0.25), 0.25)
            if deltaTint > 0, let q = frame.tintQuantiles {
                let spread = max(0, q.q80 - q.q20)
                let foliageGuard = smoothstep(0.35, 0.70, spread) * smoothstep(0.18, -0.05, q.q20)
                deltaTint *= (1 - 0.85 * foliageGuard)
            }
            adjTint += sTint * 0.35 * deltaTint
        }
        let adjWarm = sWarm * eWarmRoll
        let outR = min(max((adjWarm * uWarm.x + adjTint * uTint.x) * log2Ten,
                           exposureRange.lowerBound), exposureRange.upperBound)
        let outB = min(max((adjWarm * uWarm.y + adjTint * uTint.y) * log2Ten,
                           exposureRange.lowerBound), exposureRange.upperBound)
        return SIMD3(outR, 0, outB)
    }

    /// Computes curve-aware, unmixer-consistent roll slope gains from measured raw roll slopes
    /// `[dR/dG, dB/dG]` using the active `unmix` transform (works identically for CPU linear and
    /// Vogel nonlinear unmixing).
    public static func rollSlopeGains(stock: FilmStock, slopes: SIMD2<Float>,
                                      anchor: SIMD3<Float>? = nil,
                                      unmix: (SIMD3<Float>) -> SIMD3<Float>) -> SIMD3<Float> {
        guard !stock.isMonochrome,
              slopes.x.isFinite, slopes.x > 0.1, slopes.y.isFinite, slopes.y > 0.1 else {
            return .one
        }
        let gLo: Float = 0.32
        let gHi: Float = 0.96
        let rawLo = SIMD3(slopes.x * gLo, gLo, slopes.y * gLo)
        let rawHi = SIMD3(slopes.x * gHi, gHi, slopes.y * gHi)
        let uLo = unmix(rawLo)
        let uHi = unmix(rawHi)
        let solve = crossoverSolve(stock: stock, first: uLo, second: uHi)
        return solve.locked ? solve.gains : .one
    }

    /// Analyzes a frame's `DensityGrid` through `unmix` and `stock`'s inverse H&D curves to solve
    /// hybrid neutral-core + local-edge tonal slopes (`gains`) and post-gain neutral-core cast +
    /// foliage-guard tint quantiles.
    public static func analyzeGrid(_ grid: DensityGrid, stock: FilmStock,
                                   unmix: (SIMD3<Float>) -> SIMD3<Float>,
                                   solveSlopes: Bool,
                                   fixedGains: SIMD3<Float> = .one) -> GridAnalysis? {
        analyzeGrid(grid, stock: stock, unmixCell: { _, raw in unmix(raw) },
                    solveSlopes: solveSlopes, fixedGains: fixedGains)
    }

    /// Cell-indexed overload of `analyzeGrid` so callers with pre-unmixed batch grids (such as
    /// Vogel's exact `ff_scanner_unmix_points` cache) can supply cell densities in O(1).
    public static func analyzeGrid(_ grid: DensityGrid, stock: FilmStock,
                                   unmixCell: (Int, SIMD3<Float>) -> SIMD3<Float>,
                                   solveSlopes: Bool,
                                   fixedGains: SIMD3<Float> = .one) -> GridAnalysis? {
        guard !stock.isMonochrome, grid.width >= 2, grid.height >= 2,
              grid.cells.count == grid.width * grid.height else { return nil }

        // Pre-unmix every valid cell once so slope refinement iterations only scale + invert H&D.
        let n = grid.cells.count
        var unmixed = [SIMD3<Float>](repeating: .zero, count: n)
        var weights = [Float](repeating: 0, count: n)
        var validCells = 0
        for i in 0..<n {
            let cell = grid.cells[i]
            guard cell.w >= 0.25,
                  cell.x.isFinite, cell.y.isFinite, cell.z.isFinite else { continue }
            let u = unmixCell(i, SIMD3(cell.x, cell.y, cell.z))
            guard u.x.isFinite, u.y.isFinite, u.z.isFinite else { continue }
            unmixed[i] = u
            weights[i] = cell.w
            validCells += 1
        }
        guard validCells >= 16 else { return nil }

        let c0 = stock.curves[0], c1 = stock.curves[1], c2 = stock.curves[2]
        let (uWarm, uTint) = planckianBasis(for: stock)
        let invLog2 = 1 / log10(Float(2))
        let gw = grid.width, gh = grid.height
        let step = max(1, max(gw, gh) / 52)

        struct Pass {
            var mR: Float
            var mB: Float
            var rel: Float
            var dR0: Float
            var dB0: Float
            var q20: Float
            var q80: Float
            var centroid: SIMD3<Float>?
        }

        func measure(gains: SIMD3<Float>) -> Pass? {
            var hBuf = [SIMD3<Float>](repeating: .zero, count: n)
            var isCast = [Bool](repeating: false, count: n)
            var isSlope = [Bool](repeating: false, count: n)
            var castIdx: [Int] = []
            castIdx.reserveCapacity(validCells)
            var slopeIdx: [Int] = []
            slopeIdx.reserveCapacity(validCells)

            for i in 0..<n where weights[i] > 0 {
                let u = unmixed[i] * gains
                guard u.y >= 0.08 && u.y <= 1.45 && u.x >= 0.04 && u.z >= 0.04 else { continue }
                let hR = c0.logExposure(density: c0.dMin + u.x)
                let hG = c1.logExposure(density: c1.dMin + u.y)
                let hB = c2.logExposure(density: c2.dMin + u.z)
                guard hR.isFinite, hG.isFinite, hB.isFinite else { continue }
                hBuf[i] = SIMD3(hR, hG, hB)
                isCast[i] = true
                castIdx.append(i)
                if u.y >= 0.10 && u.x >= 0.08 && u.z >= 0.08 {
                    isSlope[i] = true
                    slopeIdx.append(i)
                }
            }
            guard castIdx.count >= 16 else { return nil }

            // 1. Local same-surface shading edges
            var edgeR: [Float] = [], edgeB: [Float] = []
            edgeR.reserveCapacity(slopeIdx.count)
            edgeB.reserveCapacity(slopeIdx.count)
            @inline(__always)
            func collectEdge(_ a: Int, _ b: Int) {
                guard isSlope[a] && isSlope[b] else { return }
                let dh = hBuf[b] - hBuf[a]
                guard abs(dh.y) >= 0.06 else { return }
                let invG = 1 / dh.y
                let sr = dh.x * invG
                let sb = dh.z * invG
                if sr > 0.55 && sr < 1.55 && sb > 0.55 && sb < 1.55 {
                    edgeR.append(sr)
                    edgeB.append(sb)
                }
            }
            for y in 0..<gh {
                let row = y * gw
                let hasDown = y + step < gh
                let downRow = (y + step) * gw
                for x in 0..<gw {
                    let idx = row + x
                    if x + step < gw { collectEdge(idx, idx + step) }
                    if hasDown { collectEdge(idx, downRow + x) }
                }
            }
            let mREdge: Float, mBEdge: Float, relEdge: Float
            if edgeR.count >= 12 {
                mREdge = selectNth(&edgeR, edgeR.count / 2)
                mBEdge = selectNth(&edgeB, edgeB.count / 2)
                relEdge = smoothstep(24, 240, Float(edgeR.count))
            } else {
                mREdge = 1; mBEdge = 1; relEdge = 0
            }

            // 2. Multi-seed Bayesian neutral-core IRLS in inverse-H&D log-exposure space.
            // Seeding only at the global median suffers classic color subject failure whenever a
            // large saturated subject (e.g. vermilion torii gates, deep blue sky/ocean, lush
            // foliage) exceeds ~45% of the frame, locking IRLS onto the subject and shifting true
            // neutrals toward its complement. Evaluating three seeds (global median, film-base
            // origin, and Planckian-prior weighted centroid) and selecting the highest-posterior
            // mode lets real neutral clusters near the physical film base beat saturated subjects
            // while preserving genuine whole-frame casts (tungsten, fluorescent, expired green).
            var drVals = [Float](repeating: 0, count: castIdx.count)
            var dbVals = [Float](repeating: 0, count: castIdx.count)
            var tintVals = [Float](repeating: 0, count: castIdx.count)
            var totCastW = 0.0
            var priorWSum = 0.0, priorRSum = 0.0, priorBSum = 0.0
            for (k, i) in castIdx.enumerated() {
                let h = hBuf[i]
                let dr = h.x - h.y
                let db = h.z - h.y
                drVals[k] = dr
                dbVals[k] = db
                let eW = Double(-dr * uWarm.x - db * uWarm.y) * Double(invLog2)
                let eT = Double(-dr * uTint.x - db * uTint.y) * Double(invLog2)
                tintVals[k] = Float(eT)
                let cw = Double(weights[i])
                totCastW += cw
                let sigmaTSeed = eT >= 0 ? 1.00 : 0.35
                let pw = cw * exp(-0.5 * ((eW * eW) / (1.05 * 1.05) + (eT * eT) / (sigmaTSeed * sigmaTSeed)))
                priorWSum += pw
                priorRSum += pw * Double(dr)
                priorBSum += pw * Double(db)
            }
            var drCopy = drVals, dbCopy = dbVals
            let medR = Double(selectNth(&drCopy, drCopy.count / 2))
            let medB = Double(selectNth(&dbCopy, dbCopy.count / 2))
            let invTwoSigma2 = 1.0 / (2.0 * 0.09 * 0.09)

            func runIRLS(seedR: Double, seedB: Double) -> (r: Double, b: Double, mass: Double) {
                var cR = seedR, cB = seedB
                for _ in 0..<4 {
                    var wSum = 0.0, rSum = 0.0, bSum = 0.0
                    for (k, i) in castIdx.enumerated() {
                        let dr = Double(drVals[k])
                        let db = Double(dbVals[k])
                        let er = dr - cR
                        let eb = db - cB
                        let wn = Double(weights[i]) * exp(-(er * er + eb * eb) * invTwoSigma2)
                        wSum += wn
                        rSum += wn * dr
                        bSum += wn * db
                    }
                    guard wSum > 1e-9 else { return (cR, cB, 0) }
                    cR = rSum / wSum
                    cB = bSum / wSum
                }
                var finalW = 0.0
                for (k, i) in castIdx.enumerated() {
                    let er = Double(drVals[k]) - cR
                    let eb = Double(dbVals[k]) - cB
                    finalW += Double(weights[i]) * exp(-(er * er + eb * eb) * invTwoSigma2)
                }
                return (cR, cB, totCastW > 1e-9 ? finalW / totCastW : 0)
            }

            func modeScore(_ m: (r: Double, b: Double, mass: Double)) -> Double {
                guard m.mass >= 0.05 else { return -.infinity }
                let eW = (-m.r * Double(uWarm.x) - m.b * Double(uWarm.y)) * Double(invLog2)
                let eT = (-m.r * Double(uTint.x) - m.b * Double(uTint.y)) * Double(invLog2)
                let sigmaW = 1.05
                let sigmaT = eT >= 0 ? 1.20 : 0.35
                let prior = -0.5 * ((eW * eW) / (sigmaW * sigmaW) + (eT * eT) / (sigmaT * sigmaT))
                return log(m.mass) + prior
            }

            let medMode = runIRLS(seedR: medR, seedB: medB)
            var best = medMode
            var bestScore = modeScore(medMode)
            let originMode = runIRLS(seedR: 0, seedB: 0)
            let originScore = modeScore(originMode)
            if originScore > bestScore {
                best = originMode
                bestScore = originScore
            }
            if priorWSum > 1e-9 {
                let priorMode = runIRLS(seedR: priorRSum / priorWSum, seedB: priorBSum / priorWSum)
                if modeScore(priorMode) > bestScore {
                    best = priorMode
                }
            }
            let dR0 = best.r
            let dB0 = best.b

            // Compute weighted unmixed neutral-core centroid (for diagnostics)
            var uSum = SIMD3<Double>.zero
            var uWSum = 0.0
            for (k, i) in castIdx.enumerated() {
                let er = Double(drVals[k]) - dR0
                let eb = Double(dbVals[k]) - dB0
                let wn = Double(weights[i]) * exp(-(er * er + eb * eb) * invTwoSigma2)
                let u = unmixed[i]
                uSum.x += wn * Double(u.x)
                uSum.y += wn * Double(u.y)
                uSum.z += wn * Double(u.z)
                uWSum += wn
            }
            let centroid: SIMD3<Float>? = uWSum > 1e-6
                ? SIMD3(Float(uSum.x / uWSum), Float(uSum.y / uWSum), Float(uSum.z / uWSum))
                : nil

            // Neutral-core slope on pixels above toe
            var mRNeut: Float = 1, mBNeut: Float = 1, relNeut: Float = 0, stdG: Float = 0
            if slopeIdx.count >= 16 {
                var wSum = 0.0, totCellW = 0.0
                var rBar = 0.0, gBar = 0.0, bBar = 0.0
                var wns = [Double](repeating: 0, count: slopeIdx.count)
                for (k, i) in slopeIdx.enumerated() {
                    let h = hBuf[i]
                    let er = Double(h.x - h.y) - dR0
                    let eb = Double(h.z - h.y) - dB0
                    let cw = Double(weights[i])
                    totCellW += cw
                    let wn = cw * exp(-(er * er + eb * eb) * invTwoSigma2)
                    wns[k] = wn
                    wSum += wn
                    rBar += wn * Double(h.x)
                    gBar += wn * Double(h.y)
                    bBar += wn * Double(h.z)
                }
                if wSum > 1e-6 && totCellW > 1e-6 {
                    rBar /= wSum; gBar /= wSum; bBar /= wSum
                    var varG = 0.0, covRG = 0.0, covBG = 0.0
                    for (k, i) in slopeIdx.enumerated() {
                        let wn = wns[k]
                        let h = hBuf[i]
                        let dg = Double(h.y) - gBar
                        varG += wn * dg * dg
                        covRG += wn * (Double(h.x) - rBar) * dg
                        covBG += wn * (Double(h.z) - bBar) * dg
                    }
                    varG /= wSum; covRG /= wSum; covBG /= wSum
                    stdG = Float(sqrt(max(varG, 1e-9)))
                    if varG > 1e-6 {
                        mRNeut = min(max(Float(covRG / varG), 0.65), 1.45)
                        mBNeut = min(max(Float(covBG / varG), 0.65), 1.45)
                    }
                    relNeut = smoothstep(0.08, 0.22, stdG)
                        * smoothstep(0.05, 0.20, Float(wSum / totCellW))
                }
            }

            let wTot = 0.60 * relNeut + 0.40 * relEdge
            let mR: Float, mB: Float
            if wTot > 1e-4 {
                mR = (0.60 * relNeut * mRNeut + 0.40 * relEdge * mREdge) / wTot
                mB = (0.60 * relNeut * mBNeut + 0.40 * relEdge * mBEdge) / wTot
            } else {
                mR = 1; mB = 1
            }
            let rel = max(relNeut, 0.70 * relEdge) * smoothstep(0.06, 0.16, stdG)

            let k20 = min(tintVals.count - 1, max(0, Int(Float(tintVals.count - 1) * 0.20)))
            let k80 = min(tintVals.count - 1, max(0, Int(Float(tintVals.count - 1) * 0.80)))
            let q20 = selectNth(&tintVals, k20)
            let q80 = selectNth(&tintVals, k80)
            return Pass(mR: mR, mB: mB, rel: rel, dR0: Float(dR0), dB0: Float(dB0),
                        q20: q20, q80: q80, centroid: centroid)
        }

        var gains = fixedGains
        if solveSlopes {
            gains = .one
            for iter in 0..<2 {
                guard let pass = measure(gains: gains) else { return nil }
                let damp: Float = iter == 0 ? 0.90 : 0.75
                let stepR = 1 / (1 + damp * pass.rel * (pass.mR - 1))
                let stepB = 1 / (1 + damp * pass.rel * (pass.mB - 1))
                gains.x = min(max(gains.x * stepR, autoSlopeRange.lowerBound), autoSlopeRange.upperBound)
                gains.z = min(max(gains.z * stepB, autoSlopeRange.lowerBound), autoSlopeRange.upperBound)
            }
        }
        guard let finalPass = measure(gains: gains) else { return nil }
        let fullExp = SIMD3<Float>(
            min(max(-finalPass.dR0, exposureRange.lowerBound), exposureRange.upperBound),
            0,
            min(max(-finalPass.dB0, exposureRange.lowerBound), exposureRange.upperBound)
        )
        return GridAnalysis(
            gains: gains,
            fullExposure: fullExp,
            tintQuantiles: (finalPass.q20, finalPass.q80),
            reliability: finalPass.rel,
            neutralCentroid: finalPass.centroid
        )
    }

    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        guard edge0 != edge1 else { return x >= edge1 ? 1 : 0 }
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }
}
