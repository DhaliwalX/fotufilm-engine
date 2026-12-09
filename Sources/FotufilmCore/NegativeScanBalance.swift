import Foundation

/// How a reading fitted on the scan model (`NegativeScanModel.weights`) balances a frame. Two
/// things move a neutral off the film's grey scale. One is how steep each record reads, which
/// the film's age and development and the scan's own light and camera all set, and which the
/// model knows only as well as it knows them: a white lamp's red end alone moves red's by half.
/// The other is the scene's light and the film's drift, which a printer takes out with
/// filtration: the same exposure added to a record at every tone, moving it along the film's
/// own curve. One neutral cannot tell the two apart, and neither can one frame: its tonal steps
/// follow its picture, a sunset's reading red twice as steep as a meadow's on the same roll. A
/// roll that measured its tonal steps says the first (`contrast`); a frame without one keeps
/// the model's. The neutral then sets the exposure along each record's characteristic curve.
extension ApproximateNegativeScan {
    /// What a frame is balanced on.
    public enum BalanceMode: String, Codable, CaseIterable, Sendable {
        /// The frame's own neutral: one picked on it, else its average, else its densest end.
        case frame
        /// The neutral the roll's frames share, the same for each of them.
        case roll
        /// Nothing: the film as the scan model reads it.
        case none
    }

    /// What a framed picture's tones give its reading, each the scan channels' densities over
    /// the clear film.
    public struct Tones: Equatable, Sendable {
        /// The densest end, the highlights (`denseEnd(border:preview:)`), which times the print
        /// and stands for the neutral of a frame that has no average.
        public var denseEnd: SIMD3<Float>?
        /// A neutral picked on the frame, which takes the average's place.
        public var picked: SIMD3<Float>?
        /// An optional second (shadow) neutral picked on the frame for 2-point crossover solving.
        public var shadowPicked: SIMD3<Float>?
        /// The average (`average(border:preview:)`), which stands for the frame's neutral.
        public var average: SIMD3<Float>?
        /// The mid-tones (`midtone(border:preview:)`), which keep a small highlight far over
        /// them from timing the print (`timedHighlight`). Nil times it on the densest end.
        public var midtone: SIMD3<Float>?

        public init(denseEnd: SIMD3<Float>? = nil, picked: SIMD3<Float>? = nil,
                    shadowPicked: SIMD3<Float>? = nil, average: SIMD3<Float>? = nil,
                    midtone: SIMD3<Float>? = nil) {
            self.denseEnd = denseEnd
            self.picked = picked
            self.shadowPicked = shadowPicked
            self.average = average
            self.midtone = midtone
        }
    }

    /// How far a reading's density strength goes: half to half again of what the scan reads.
    public static let strengthRange: ClosedRange<Float> = 0.5...1.5

    /// Result of attempting a 2-point shadow + highlight crossover slope solve.
    public struct CrossoverSolve: Equatable, Sendable {
        /// Solved per-record density slope multipliers `[R, 1, B]`.
        public var gains: SIMD3<Float>
        /// True when both points met density & separation thresholds and solved a valid slope.
        public var locked: Bool
        /// True when either Red or Blue hit `contrastRange` limits during solving.
        public var clamped: Bool
        /// Short machine-readable rejection reason when `locked == false` (`"tooThin"`, `"tooClose"`, `"monochrome"`).
        public var rejected: String?

        public init(gains: SIMD3<Float> = .one, locked: Bool = false,
                    clamped: Bool = false, rejected: String? = nil) {
            self.gains = gains
            self.locked = locked
            self.clamped = clamped
            self.rejected = rejected
        }

        public static let none = CrossoverSolve()
    }

    /// Minimum green density over clear base for the darker crossover point (above border noise floor).
    public static let crossoverMinShadowDensity: Float = 0.08
    /// Minimum green density separation between the two crossover neutrals.
    public static let crossoverMinSeparation: Float = 0.20

    /// Live diagnostic snapshot of a negative scan's reading for explanatory visuals: before/after
    /// residual colour-error curves, tonal exposure meter, crossover/slope lock, anchor swatches,
    /// base optical densities, and RGB flare.
    public struct Diagnostics: Codable, Equatable, Sendable {
        /// Effective clear-film RGB border (after converting sampled bare backlight when `anchor == .backlight`).
        public var effectiveBorder: [Float]
        /// Raw sampled/estimated anchor RGB as picked (before backlight-to-film conversion).
        public var anchorRGB: [Float]
        /// Whether the anchor is clear unexposed film or unobstructed backlight.
        public var anchor: BorderAnchor
        /// True when a sampled bare backlight had one or more sensor-clipped channels (`>= 0.995`).
        public var anchorClipped: Bool
        /// Optical densities `[R, G, B]` of the clear film base (`-log10` transmittance).
        public var baseDensities: [Float]
        /// Active per-channel stray light subtracted as a share of `frameLight` (0…0.02+).
        public var flareSharesRGB: [Float]
        /// Whether the scan's opaque film holder was detected around the edge.
        public var holderDetected: Bool
        /// Active per-channel density slopes `[R, G, B]` relative to green.
        public var gains: [Float]
        /// Active per-channel exposure balance shift in stops `[R, G, B]`.
        public var exposureStops: [Float]
        /// Active balance strength in `0…1`.
        public var balanceStrength: Float
        /// True when 2-point shadow + highlight neutrals validly solved per-channel crossover slopes.
        public var crossoverLocked: Bool
        /// True when a 2-point crossover solve hit `contrastRange` bounds.
        public var crossoverClamped: Bool
        /// Non-nil reason (`"tooThin"` / `"tooClose"`) when two neutrals were picked but rejected.
        public var crossoverRejected: String?
        /// Unmixed net densities `[R, G, B]` of the primary picked/auto neutral, if any.
        public var neutralDensity: [Float]?
        /// Unmixed net densities `[R, G, B]` of the shadow neutral, if picked.
        public var shadowNeutralDensity: [Float]?
        /// Measured midtone stops relative to film mid-grey.
        public var midtoneStops: Float?
        /// Measured densest highlight stops relative to film mid-grey.
        public var highlightStops: Float?
        /// Final timed print white anchor stops relative to film mid-grey.
        public var timedHighlightStops: Float?
        /// Active auto-timing metering mode.
        public var timing: TimingMode
        /// 2×17 pre-correction colour residuals `[R−G, B−G]` in net density across `0…1.8 D` grey.
        public var rawResiduals: [[Float]]
        /// 2×17 post-correction colour residuals `[R−G, B−G]` in net density across `0…1.8 D` grey.
        public var correctedResiduals: [[Float]]
        /// 3×17 net output density curves across net input density `0…2.0` (`[R, G, B]`).
        public var curveSamples: [[Float]]
        /// Reference neutral grey curve (`17` samples across `0…2.0` matching `curveSamples[1]`).
        public var referenceCurve: [Float]

        public init(effectiveBorder: [Float], anchorRGB: [Float], anchor: BorderAnchor,
                    anchorClipped: Bool = false, baseDensities: [Float] = [0.20, 0.58, 0.85],
                    flareSharesRGB: [Float], holderDetected: Bool, gains: [Float],
                    exposureStops: [Float], balanceStrength: Float, crossoverLocked: Bool,
                    crossoverClamped: Bool = false, crossoverRejected: String? = nil,
                    neutralDensity: [Float]?, shadowNeutralDensity: [Float]?,
                    midtoneStops: Float?, highlightStops: Float?, timedHighlightStops: Float?,
                    timing: TimingMode,
                    rawResiduals: [[Float]] = [], correctedResiduals: [[Float]] = [],
                    curveSamples: [[Float]], referenceCurve: [Float]) {
            self.effectiveBorder = effectiveBorder
            self.anchorRGB = anchorRGB
            self.anchor = anchor
            self.anchorClipped = anchorClipped
            self.baseDensities = baseDensities
            self.flareSharesRGB = flareSharesRGB
            self.holderDetected = holderDetected
            self.gains = gains
            self.exposureStops = exposureStops
            self.balanceStrength = balanceStrength
            self.crossoverLocked = crossoverLocked
            self.crossoverClamped = crossoverClamped
            self.crossoverRejected = crossoverRejected
            self.neutralDensity = neutralDensity
            self.shadowNeutralDensity = shadowNeutralDensity
            self.midtoneStops = midtoneStops
            self.highlightStops = highlightStops
            self.timedHighlightStops = timedHighlightStops
            self.timing = timing
            self.rawResiduals = rawResiduals
            self.correctedResiduals = correctedResiduals
            self.curveSamples = curveSamples
            self.referenceCurve = referenceCurve
        }
    }

    /// Solves per-channel red/blue density slope gains (`gains.x`, `gains.z`, green held at 1)
    /// so two neutrals (`first` and `second`, already unmixed to record net densities over clear
    /// film) span the same log-exposure interval on every record's characteristic curve as green
    /// does, eliminating shadow/highlight crossover. Enforces a `0.08 D` floor over clear base and
    /// `0.20 D` separation, smoothly shrinking toward `1.0` when separation is modest (`0.20…0.35 D`).
    public static func crossoverSolve(stock: FilmStock, first: SIMD3<Float>,
                                      second: SIMD3<Float>) -> CrossoverSolve {
        guard !stock.isMonochrome else { return CrossoverSolve(rejected: "monochrome") }
        let lo = first.y <= second.y ? first : second
        let hi = first.y <= second.y ? second : first
        guard lo.y >= crossoverMinShadowDensity else { return CrossoverSolve(rejected: "tooThin") }
        let sep = hi.y - lo.y
        guard sep >= crossoverMinSeparation else { return CrossoverSolve(rejected: "tooClose") }
        let greenCurve = stock.curves[1]
        let hLo = greenCurve.logExposure(density: greenCurve.dMin + lo.y)
        let hHi = greenCurve.logExposure(density: greenCurve.dMin + hi.y)
        let targetSpan = hHi - hLo
        guard targetSpan.isFinite, targetSpan > 0.05 else { return CrossoverSolve(rejected: "tooClose") }

        // Smooth shrinkage toward 1.0 when tonal separation is narrow (0.20…0.35 D) so scan noise
        // cannot produce wild slopes; full weight above 0.35 D.
        let reliability = min(max((sep - 0.10) / 0.25, 0), 1)
        var gains = SIMD3<Float>.one
        var solvedAny = false
        var clamped = false
        for record in [0, 2] {
            let dLo = lo[record], dHi = hi[record]
            guard dLo >= 0.05, dHi - dLo >= 0.10 else { continue }
            let curve = stock.curves[record]
            let spanFor = { (g: Float) -> Float in
                let xHi = curve.logExposure(density: curve.dMin + g * dHi)
                let xLo = curve.logExposure(density: curve.dMin + g * dLo)
                return xHi - xLo
            }
            var loG = contrastRange.lowerBound
            var hiG = contrastRange.upperBound
            let spanLo = spanFor(loG)
            let spanHi = spanFor(hiG)
            let solved: Float
            if targetSpan <= spanLo {
                solved = loG
                clamped = true
            } else if targetSpan >= spanHi {
                solved = hiG
                clamped = true
            } else {
                for _ in 0..<24 {
                    let mid = (loG + hiG) * 0.5
                    if spanFor(mid) < targetSpan { loG = mid } else { hiG = mid }
                }
                solved = (loG + hiG) * 0.5
            }
            gains[record] = 1 + reliability * (solved - 1)
            solvedAny = true
        }
        guard solvedAny else { return CrossoverSolve(rejected: "tooClose") }
        return CrossoverSolve(gains: gains, locked: true, clamped: clamped, rejected: nil)
    }

    /// Convenience wrapper returning only the solved slope gains when a 2-point crossover solve
    /// succeeds, or `nil` when rejected.
    public static func crossoverGains(stock: FilmStock, first: SIMD3<Float>,
                                      second: SIMD3<Float>) -> SIMD3<Float>? {
        let solved = crossoverSolve(stock: stock, first: first, second: second)
        return solved.locked ? solved.gains : nil
    }

    /// The balance of a frame read by the scan model for `setup`, its weights across the
    /// channels at `separation` (`NegativeScanModel.weights`): a neutral moved onto the film's
    /// grey scale along each record's characteristic curve (`exposure`), and the print's timing
    /// from the densest end and the mid-tones (`meteredHighlight`). A `roll` that measured its
    /// tonal steps—or two picked neutrals (shadow + highlight) in frame mode—makes red and blue
    /// as steep against green as the film's (`gains`) before the neutral shifts each record's
    /// exposure.
    ///
    /// `strength` multiplies every density over the clear film; `balanceStrength` (`0…1`) scales
    /// ONLY the scene-cast exposure shift (leaving calibration slope gains intact so lowering
    /// balance strength preserves scene warmth without re-introducing colour crossover); `timing`
    /// chooses how the print white point is metered; `slopes` applies manual `[redSlope, blueSlope]`
    /// density slope trims relative to green.
    public static func balance(stock: FilmStock, setup: NegativeScanSetup, separation: Float,
                               mode: BalanceMode, tones: Tones,
                               roll: RollBalance? = nil, strength: Float = 1,
                               balanceStrength: Float = 1,
                               timing: TimingMode = .standard,
                               slopes manualSlopes: SIMD2<Float> = .one) -> Balance {
        let model = NegativeScanModel(stock: stock, setup: setup)
        let scale = strength.isFinite
            ? min(max(strength, strengthRange.lowerBound), strengthRange.upperBound) : 1
        let clampedSep = separation.isFinite
            ? min(max(separation, NegativeScanCrosstalk.range.lowerBound),
                  NegativeScanCrosstalk.range.upperBound) : 0
        let amt = balanceStrength.isFinite ? min(max(balanceStrength, 0), 1) : 1
        let clampedSlopes = SIMD2<Float>(
            manualSlopes.x.isFinite ? min(max(manualSlopes.x, slopeRange.lowerBound), slopeRange.upperBound) : 1,
            manualSlopes.y.isFinite ? min(max(manualSlopes.y, slopeRange.lowerBound), slopeRange.upperBound) : 1
        )
        let greenOwn = model.weights(separation: 0)[1].y
        let scaleFactor = scale / ((!setup.keepsFittedScale && greenOwn.isFinite && greenOwn > 0) ? greenOwn : 1)
        let weights = setup.weights(model.weights(separation: separation),
                                    green: greenOwn).map { $0 * scale }
        var balance = Balance(gains: .one, highlightStops: nil, weights: weights)
        // The reading's own scale against the fit's, which the greys' densities follow.
        let fitted = model.weights(separation: separation)
        balance.grey = model.greyScale(
            weights: fitted,
            scale: (fitted[1].y > 0 ? weights[1].y / fitted[1].y : scale))
        let grey = balance.grey
        let read = { (density: SIMD3<Float>) in
            straightened(NegativeScanCrosstalk.apply(weights, density), grey: grey)
        }
        let dense = readable(tones.denseEnd)
        if timing == .fixed {
            balance.highlightStops = diffuseWhiteStops
        } else if let dense {
            let green = read(dense).y
            if green > 0.05 {
                let curve = stock.curves[1]
                let stops = { (density: Float) in
                    curve.logExposure(density: curve.dMin + density) / log10(2)
                }
                let midStops = readable(tones.midtone).map {
                    stops(read($0).y)
                }
                balance.highlightStops = meteredHighlight(stops(green), midtone: midStops, mode: timing)
            }
        }
        // In Roll mode with a measured roll neutral, both CPU and Vogel balance strictly on the
        // roll's neutral & slopes so neither side mixes roll neutral with a single frame shadow pick.
        let rollNeutral = mode == .roll ? roll?.neutral(green: dense?.y) : nil
        var chosenNeutral: SIMD3<Float>? = nil
        var chosenShadow: SIMD3<Float>? = nil
        var autoGains = SIMD3<Float>.one
        if mode != .none {
            let pickedHi = readable(tones.picked)
            let pickedLo = readable(tones.shadowPicked)
            if !stock.isMonochrome, rollNeutral == nil, let a = pickedHi, let b = pickedLo {
                let ra = read(a)
                let rb = read(b)
                let solve = crossoverSolve(stock: stock, first: ra, second: rb)
                if solve.locked {
                    autoGains = solve.gains
                }
                if ra.y >= rb.y {
                    chosenNeutral = a
                    chosenShadow = b
                } else {
                    chosenNeutral = b
                    chosenShadow = a
                }
            } else if let rollSlopes = roll?.slopes, rollSlopes.count == 2 {
                autoGains = contrast(stock: stock, weights: weights,
                                     slopes: SIMD2(rollSlopes[0], rollSlopes[1]))
            }
        }
        // Keep calibration slope gains intact across balanceStrength; apply manual R/B slope trim.
        if !stock.isMonochrome {
            balance.gains = SIMD3<Float>(
                min(max(autoGains.x * clampedSlopes.x, gainRange.lowerBound), gainRange.upperBound),
                1,
                min(max(autoGains.z * clampedSlopes.y, gainRange.lowerBound), gainRange.upperBound)
            )
        }
        if mode != .none {
            // The roll's neutral when on roll; else brighter of 2-point neutral; else picked; else average; else denseEnd.
            let neutrals: [SIMD3<Float>?] = [
                rollNeutral,
                chosenNeutral,
                readable(tones.picked),
                readable(tones.shadowPicked),
                readable(tones.average),
                dense,
            ]
            if let neutral = neutrals.lazy.compactMap({ $0 }).first(
                where: { read($0).y > 0.05 }) {
                chosenNeutral = neutral
                balance.exposure = exposure(stock: stock, weights: weights, gains: balance.gains,
                                            neutral: neutral, grey: grey) * amt
            }
        }
        if !stock.isMonochrome {
            balance.spectralUnmix = SpectralUnmix(
                response: model.response, separation: clampedSep,
                scale: scaleFactor, neutral: chosenNeutral,
                shadowNeutral: rollNeutral == nil ? chosenShadow : nil,
                balanceStrength: amt,
                manualSlopes: clampedSlopes)
        }
        return balance
    }

    /// Computes a live `Diagnostics` snapshot for explanatory UI visuals (before/after colour
    /// residual curves, exposure timing meter, anchor swatches, base densities, and holder/flare).
    /// Vogel GPU callers pass their own nonlinearly solved `overrideGains`, `overrideExposure`,
    /// `overrideCrossover`, `overrideNeutral`, and `overrideShadow` so visuals match GPU truth.
    public static func diagnostics(stock: FilmStock, setup: NegativeScanSetup, separation: Float,
                                   mode: BalanceMode, tones: Tones,
                                   roll: RollBalance? = nil, strength: Float = 1,
                                   balanceStrength: Float = 1,
                                   timing: TimingMode = .standard,
                                   slopes manualSlopes: SIMD2<Float> = .one,
                                   effectiveBorder: SIMD3<Float>, anchorRGB: SIMD3<Float>,
                                   anchor: BorderAnchor, anchorClipped: Bool = false,
                                   flare: SIMD3<Float>,
                                   frameLight: SIMD3<Float>?, holderDetected: Bool,
                                   overrideGains: SIMD3<Float>? = nil,
                                   overrideExposure: SIMD3<Float>? = nil,
                                   overrideCrossover: CrossoverSolve? = nil,
                                   overrideNeutral: SIMD3<Float>? = nil,
                                   overrideShadow: SIMD3<Float>? = nil) -> Diagnostics {
        let model = NegativeScanModel(stock: stock, setup: setup)
        let bal = balance(stock: stock, setup: setup, separation: separation, mode: mode,
                          tones: tones, roll: roll, strength: strength,
                          balanceStrength: balanceStrength, timing: timing, slopes: manualSlopes)
        let weights = bal.weights ?? [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
        let greenCurve = stock.curves[1]
        let stopsOf = { (density: Float) -> Float in
            greenCurve.logExposure(density: greenCurve.dMin + density) / log10(2)
        }
        let readDiag = { (density: SIMD3<Float>) in
            straightened(NegativeScanCrosstalk.apply(weights, density), grey: bal.grey)
        }
        let rawHiStops: Float? = readable(tones.denseEnd).flatMap { d in
            let g = readDiag(d).y
            return g > 0.05 ? stopsOf(g) : nil
        }
        let midStops: Float? = readable(tones.midtone).flatMap { d in
            let g = readDiag(d).y
            return g > 0.01 ? stopsOf(g) : nil
        }
        let dense = readable(tones.denseEnd)
        let rollNeutral = mode == .roll ? roll?.neutral(green: dense?.y) : nil
        let cpuCrossover: CrossoverSolve = {
            guard mode != .none, !stock.isMonochrome, rollNeutral == nil,
                  let a = readable(tones.picked), let b = readable(tones.shadowPicked) else {
                return .none
            }
            return crossoverSolve(stock: stock,
                                  first: readDiag(a),
                                  second: readDiag(b))
        }()
        let crossover = overrideCrossover ?? cpuCrossover
        let effGains = overrideGains ?? bal.gains
        let effExposure = overrideExposure ?? bal.exposure
        let amt = balanceStrength.isFinite ? min(max(balanceStrength, 0), 1) : 1
        let clampedSlopes = SIMD2<Float>(
            manualSlopes.x.isFinite ? min(max(manualSlopes.x, slopeRange.lowerBound), slopeRange.upperBound) : 1,
            manualSlopes.y.isFinite ? min(max(manualSlopes.y, slopeRange.lowerBound), slopeRange.upperBound) : 1
        )
        // Separate calibration slope (autoGains) from manual slope trim for before/after residuals.
        let autoGains = SIMD3<Float>(
            effGains.x / max(clampedSlopes.x, 0.25),
            1,
            effGains.z / max(clampedSlopes.y, 0.25)
        )
        let fullExposure: SIMD3<Float> = {
            if amt > 1e-4 { return effExposure / amt }
            if mode != .none, let u = overrideNeutral ?? bal.spectralUnmix?.neutral.map({
                NegativeScanCrosstalk.apply(weights, $0)
            }) {
                return exposure(stock: stock, read: u * effGains)
            }
            return .zero
        }()

        let table = balanceTable(stock: stock, gains: effGains, exposure: effExposure)
        let sampleCount = 17
        let maxD: Float = 2.0
        var curves = [[Float]](repeating: [Float](repeating: 0, count: sampleCount), count: 3)
        var refCurve = [Float](repeating: 0, count: sampleCount)
        let span = balanceRange.upperBound - balanceRange.lowerBound
        func lutAt(_ channel: Int, _ d: Float) -> Float {
            let pos = min(max((d - balanceRange.lowerBound) / span * Float(balanceSamples - 1), 0),
                          Float(balanceSamples - 1))
            let idx = min(Int(pos), balanceSamples - 2)
            let frac = pos - Float(idx)
            return table[channel][idx] * (1 - frac) + table[channel][idx + 1] * frac
        }
        for i in 0..<sampleCount {
            let d = maxD * Float(i) / Float(sampleCount - 1)
            refCurve[i] = d
            for c in 0..<3 {
                curves[c][i] = max(0, effGains[c] * d + lutAt(c, d))
            }
        }
        // Before vs. after R−G and B−G colour residuals along a neutral grey wedge (0…1.8 D).
        let resMaxD: Float = 1.8
        var rawRes = [[Float]](repeating: [Float](repeating: 0, count: sampleCount), count: 2)
        var corrRes = [[Float]](repeating: [Float](repeating: 0, count: sampleCount), count: 2)
        if !stock.isMonochrome {
            let chPair = [0, 2]
            for i in 0..<sampleCount {
                let dG = resMaxD * Float(i) / Float(sampleCount - 1)
                let h = greenCurve.logExposure(density: greenCurve.dMin + dG)
                for (row, c) in chPair.enumerated() {
                    let cCurve = stock.curves[c]
                    let dFilm = max(0, cCurve.density(logExposure: h) - cCurve.dMin)
                    let dShifted = max(0, cCurve.density(logExposure: h - fullExposure[c]) - cCurve.dMin)
                    let dRaw = dShifted / max(autoGains[c], 0.25)
                    let dAfter = max(0, effGains[c] * dRaw + lutAt(c, dRaw))
                    rawRes[row][i] = dRaw - dFilm
                    corrRes[row][i] = dAfter - dFilm
                }
            }
        }
        let flareShares: [Float] = (0..<3).map { c in
            if let fl = frameLight, fl[c] > 1e-6 {
                return max(0, flare[c] / fl[c])
            }
            return effectiveBorder[c] > 1e-6 ? max(0, flare[c] / effectiveBorder[c]) : 0
        }
        let baseDensities: [Float] = (0..<3).map { c in
            if anchor == .backlight, anchorRGB[c] > 1e-6, effectiveBorder[c] > 1e-6,
               effectiveBorder[c] < anchorRGB[c] * 0.999 {
                return max(0, -log10(effectiveBorder[c] / anchorRGB[c]))
            }
            let t = model.clear[c]
            return t > 1e-4 ? max(0, -log10(t)) : stock.curves[c].dMin
        }
        let unmixedNeutral: [Float]? = (overrideNeutral ?? bal.spectralUnmix?.neutral.map {
            NegativeScanCrosstalk.apply(weights, $0)
        }).map { [$0.x, $0.y, $0.z] }
        let unmixedShadow: [Float]? = (overrideShadow ?? bal.spectralUnmix?.shadowNeutral.map {
            NegativeScanCrosstalk.apply(weights, $0)
        }).map { [$0.x, $0.y, $0.z] }
        let invLog2 = 1 / log10(Float(2))
        return Diagnostics(
            effectiveBorder: [effectiveBorder.x, effectiveBorder.y, effectiveBorder.z],
            anchorRGB: [anchorRGB.x, anchorRGB.y, anchorRGB.z],
            anchor: anchor,
            anchorClipped: anchorClipped,
            baseDensities: baseDensities,
            flareSharesRGB: flareShares,
            holderDetected: holderDetected,
            gains: [effGains.x, effGains.y, effGains.z],
            exposureStops: [effExposure.x * invLog2, effExposure.y * invLog2, effExposure.z * invLog2],
            balanceStrength: amt,
            crossoverLocked: crossover.locked,
            crossoverClamped: crossover.clamped,
            crossoverRejected: crossover.rejected,
            neutralDensity: unmixedNeutral,
            shadowNeutralDensity: unmixedShadow,
            midtoneStops: midStops,
            highlightStops: rawHiStops,
            timedHighlightStops: bal.highlightStops,
            timing: timing,
            rawResiduals: rawRes,
            correctedResiduals: corrRes,
            curveSamples: curves,
            referenceCurve: refCurve
        )
    }

    /// What red's and blue's densities over the clear film are multiplied by so `neutral`, the
    /// scan channels' densities of a grey over the clear film, reads as the film's grey of its
    /// green: the densities the film's other records give the exposure its green record reads,
    /// over the densities they read. Held inside `gainRange`; one for a record the neutral reads
    /// too thin to tell, or on a black-and-white film.
    static func gains(stock: FilmStock, weights: [SIMD3<Float>],
                      neutral: SIMD3<Float>) -> SIMD3<Float> {
        guard !stock.isMonochrome else { return .one }
        let read = NegativeScanCrosstalk.apply(weights, neutral)
        let green = stock.curves[1].logExposure(density: stock.curves[1].dMin + read.y)
        var gains = SIMD3<Float>.one
        for record in [0, 2] where read[record] > 0.05 {
            let expected = stock.curves[record].density(logExposure: green)
                - stock.curves[record].dMin
            gains[record] = min(max(expected / read[record], gainRange.lowerBound),
                                gainRange.upperBound)
        }
        return gains
    }

    /// The log exposure to add to red and blue so `neutral`, the scan channels' densities of a
    /// grey over the clear film, reads as the film's grey of its green: the exposure its green
    /// record reads, less the exposure each other record reads. It moves a record's straight
    /// line by no more density than the neutral is off its grey: a neutral on the shoulder,
    /// where the curve is flat, would otherwise ask for an exposure several times that, and
    /// tint every tone below it. Held inside `exposureRange`; none for a record the neutral
    /// reads too thin to place on its curve, or on a black-and-white film. `grey` is what the
    /// film's greys add to what the weights read (`Balance.grey`).
    static func exposure(stock: FilmStock, weights: [SIMD3<Float>], gains: SIMD3<Float>,
                         neutral: SIMD3<Float>, grey: [[Float]]? = nil) -> SIMD3<Float> {
        exposure(stock: stock,
                 read: straightened(NegativeScanCrosstalk.apply(weights, neutral), grey: grey)
                     * gains)
    }

    /// The log exposure shift putting a neutral already unmixed to record net density `read`
    /// (with gains applied) onto the film's grey scale along each record's characteristic curve.
    public static func exposure(stock: FilmStock, read: SIMD3<Float>) -> SIMD3<Float> {
        guard !stock.isMonochrome else { return .zero }
        let green = stock.curves[1].logExposure(density: stock.curves[1].dMin + read.y)
        let slopes = greySlopes(stock)
        var exposure = SIMD3<Float>.zero
        for record in [0, 2] where read[record] > 0.05 {
            let curve = stock.curves[record]
            var moved = green - curve.logExposure(density: curve.dMin + read[record])
            if let slopes {
                // On the straight line this is the exposure itself; past the knee it is less.
                let off = curve.density(logExposure: green) - curve.dMin - read[record]
                let limit = abs(off) / slopes[record]
                moved = min(max(moved, -limit), limit)
            }
            exposure[record] = min(max(moved, exposureRange.lowerBound),
                                   exposureRange.upperBound)
        }
        return exposure
    }

    /// Tabulates the 3×65 curve-based exposure balance LUT for `stock` given `gains` and `exposure`
    /// (identical to `ApproximateNegativeScan.balance`).
    public static func balanceTable(stock: FilmStock, gains: SIMD3<Float>,
                                    exposure: SIMD3<Float>) -> [[Float]] {
        let recordGains = stock.isMonochrome ? SIMD3<Float>.one : gains
        return (0..<3).map { record in
            let moved = stock.isMonochrome ? 0 : exposure[record]
            guard moved != 0 else { return [Float](repeating: 0, count: Self.balanceSamples) }
            let curve = stock.curves[record]
            return (0..<Self.balanceSamples).map { sample in
                let read = Self.balanceRange.lowerBound
                    + (Self.balanceRange.upperBound - Self.balanceRange.lowerBound)
                    * Float(sample) / Float(Self.balanceSamples - 1)
                let density = curve.dMin + recordGains[record] * read
                guard density > curve.dMin else { return 0 }
                let made = curve.logExposure(density: density)
                return curve.density(logExposure: made + moved) - curve.density(logExposure: made)
            }
        }
    }

    private static func readable(_ density: SIMD3<Float>?) -> SIMD3<Float>? {
        density.flatMap { d in (0..<3).allSatisfy({ d[$0].isFinite }) ? d : nil }
    }
}
