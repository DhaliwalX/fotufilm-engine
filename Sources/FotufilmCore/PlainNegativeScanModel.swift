import Foundation

/// A scan read without a film, through the light and camera that made it. With no film to take
/// spectra from, the reading is fitted on a colour negative of the ordinary kind: its three dyes
/// over an orange mask. The scan's channels see that film as they see any (`NegativeScanSetup`),
/// and the weights are the least squares from their densities back to its dyes', as a known
/// film's are (`NegativeScanModel.weights`).
extension PlainNegativeScan {
    /// The ordinary film's clear base per `SpectralGrid` wavelength: an orange mask, which reads
    /// about 0.2 of density to red light, 0.6 to green and 0.85 to blue. A broad channel reads a
    /// dye through the mask's slope across it, so the fit needs the mask though the readings are
    /// over the clear film.
    static let mask: [Float] = {
        let dyes = NegativeScanCrosstalk.plainDyes
        return (0..<SpectralGrid.count).map { 0.2 + 0.4 * dyes[1][$0] + 0.65 * dyes[2][$0] }
    }()

    /// The dye densities the fit is made on: greys from thin to dense, and colours about each,
    /// one dye more or less than the others, each grey counting as much as the colours about it.
    private static let patches: [(amounts: SIMD3<Float>, weight: Float)] = {
        var shifts: [SIMD3<Float>] = []
        for amount in [Float(0.18), 0.36] {
            for sign in [Float(-1), 1] {
                shifts.append(SIMD3(sign * amount, 0, 0))
                shifts.append(SIMD3(0, sign * amount, 0))
                shifts.append(SIMD3(0, 0, sign * amount))
            }
        }
        var patches: [(amounts: SIMD3<Float>, weight: Float)] = []
        for level in stride(from: Float(0.05), through: 1.5, by: 0.1) {
            patches.append((SIMD3(repeating: level), Float(shifts.count)))
            for shift in shifts where level + shift.min() >= 0 {
                patches.append((SIMD3(repeating: level) + shift, 1))
            }
        }
        return patches
    }()

    /// What each channel reads of the scan through `setup`: rows the film's cyan, magenta and
    /// yellow dyes, which the scan's red, green and blue are read for, columns the scan's
    /// densities over the clear film. `separation` runs from each dye read from its own channel
    /// alone, scaled to keep the greys' densities (0), to the full fit across the channels (1).
    public static func weights(setup: NegativeScanSetup, separation: Float) -> [SIMD3<Float>] {
        let response = setup.response()
        let dyes = NegativeScanCrosstalk.plainDyes
        func read(_ amounts: SIMD3<Float>) -> SIMD3<Float> {
            var read = SIMD3<Float>.zero
            for i in 0..<SpectralGrid.count {
                let density = mask[i] + amounts.x * dyes[0][i] + amounts.y * dyes[1][i]
                    + amounts.z * dyes[2][i]
                read += pow(10, -density) * SIMD3(response[0][i], response[1][i], response[2][i])
            }
            return read
        }
        let clear = read(.zero)
        guard clear.min() > 0 else { return [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)] }
        let readings = patches.compactMap { patch -> NegativeScanModel.Reading? in
            let film = read(patch.amounts)
            // A camera's channel can read no light of a deep colour its matrix subtracts.
            guard film.min() > 0 else { return nil }
            return NegativeScanModel.Reading(
                scanner: SIMD3((0..<3).map { -log10(film[$0] / clear[$0]) }),
                target: patch.amounts, weight: patch.weight, isNeutral: patch.weight > 1)
        }
        return NegativeScanModel.weights(separation: separation, readings: readings)
    }

    /// Reads against `border` through `setup`, its weights across the channels at `separation`,
    /// along a negative's curve with its toe, balanced as `mode` says on the frame's neutral, one
    /// picked on it or else its average or its densest end, or on its roll's; or left as the
    /// film reads. With
    /// no film to say how steep its records are, red's and blue's densities are scaled onto
    /// green's at that neutral, which holds the greys between the clear film and the neutral
    /// whatever each record's contrast. A `roll` that measured its tonal steps says the
    /// contrast itself: red and blue are then made as steep as green by it, and the neutral is
    /// balanced by each channel's light, as an exposure. The frame's own densest end prints as
    /// `highlight` whichever it is balanced on. `tones` are net of the scan's stray light,
    /// `flare`, which `border` still carries. `strength` multiplies every density over the
    /// clear film, as a film's reading takes it (`ApproximateNegativeScan.strengthRange`).
    public init(border: SIMD3<Float>, setup: NegativeScanSetup, separation: Float,
                mode: ApproximateNegativeScan.BalanceMode, tones: ApproximateNegativeScan.Tones,
                roll: ApproximateNegativeScan.RollBalance? = nil, flare: SIMD3<Float> = .zero,
                strength: Float = 1, balanceStrength: Float = 1,
                timing: ApproximateNegativeScan.TimingMode = .standard,
                slopes manualSlopes: SIMD2<Float> = .one,
                dMin: Float? = nil, dMax: Float? = nil, dGamma: Float? = nil,
                dCurves: ApproximateNegativeScan.DensityWindow.Curves? = nil,
                chromaDenoise: Float = 0, lumaDenoise: Float = 0,
                denoiseDetail: Float = NegativeScanDenoise.defaultDetail,
                denoiseSize: Float = NegativeScanDenoise.defaultSize) {
        let range = ApproximateNegativeScan.strengthRange
        let scale = strength.isFinite ? min(max(strength, range.lowerBound), range.upperBound) : 1
        let amt = balanceStrength.isFinite ? min(max(balanceStrength, 0), 1) : 1
        let slopeRange = ApproximateNegativeScan.slopeRange
        let clampedSlopes = SIMD2<Float>(
            manualSlopes.x.isFinite ? min(max(manualSlopes.x, slopeRange.lowerBound), slopeRange.upperBound) : 1,
            manualSlopes.y.isFinite ? min(max(manualSlopes.y, slopeRange.lowerBound), slopeRange.upperBound) : 1
        )
        let weights = setup.weights(Self.weights(setup: setup, separation: separation),
                                    green: Self.weights(setup: setup, separation: 0)[1].y)
            .map { $0 * scale }
        let readable = { (density: SIMD3<Float>?) -> SIMD3<Float>? in
            density.flatMap { d in (0..<3).allSatisfy({ d[$0].isFinite }) ? d : nil }
        }
        let dense = readable(tones.denseEnd)
        var reference = Self.defaultReference
        if timing == .fixed {
            reference = Self.defaultReference
        } else if let dense, case let green = NegativeScanCrosstalk.apply(weights, dense).y, green > 0.05 {
            reference = timing == .night ? max(green, Self.defaultReference) : green
        }
        var autoGains = SIMD3<Float>.one
        let rollNeutral = mode == .roll ? roll?.neutral(green: dense?.y) : nil
        // 2-point crossover neutral or roll tonal slopes say how steep red and blue read against green.
        var steepened = false
        var chosenTwoPointHi: SIMD3<Float>? = nil
        if mode != .none, rollNeutral == nil, let a = readable(tones.picked), let b = readable(tones.shadowPicked) {
            let ra = NegativeScanCrosstalk.apply(weights, a)
            let rb = NegativeScanCrosstalk.apply(weights, b)
            let lo = ra.y <= rb.y ? ra : rb
            let hi = ra.y <= rb.y ? rb : ra
            let sep = hi.y - lo.y
            if lo.y >= ApproximateNegativeScan.crossoverMinShadowDensity,
               sep >= ApproximateNegativeScan.crossoverMinSeparation {
                let reliability = min(max((sep - 0.10) / 0.25, 0), 1)
                let cRange = ApproximateNegativeScan.contrastRange
                for channel in [0, 2] where hi[channel] - lo[channel] >= 0.10 {
                    let solved = min(max(sep / (hi[channel] - lo[channel]),
                                         cRange.lowerBound), cRange.upperBound)
                    autoGains[channel] = 1 + reliability * (solved - 1)
                }
                chosenTwoPointHi = ra.y >= rb.y ? a : b
                steepened = true
            }
        }
        if !steepened, mode != .none, let slopes = roll?.slopes, slopes.count == 2 {
            let read = NegativeScanCrosstalk.apply(weights, SIMD3(slopes[0], 1, slopes[1]))
            if read.y.isFinite, read.y > 0 {
                let cRange = ApproximateNegativeScan.contrastRange
                for channel in [0, 2] where read[channel].isFinite && read[channel] > 0 {
                    autoGains[channel] = min(max(read.y / read[channel], cRange.lowerBound),
                                             cRange.upperBound)
                }
                steepened = true
            }
        }
        var balance = SIMD3<Float>.one
        let toeLight = Self.modelToe * pow(10, -reference / Self.gamma)
        let neutrals = mode == .none ? [] : [
            rollNeutral,
            chosenTwoPointHi,
            readable(tones.picked), readable(tones.shadowPicked),
            readable(tones.average), dense,
        ]
        // Keep calibration slope gains intact across balanceStrength; only scale colour cast by amt.
        var gains = steepened ? autoGains : SIMD3<Float>.one
        if let neutral = neutrals.lazy.compactMap({ $0 }).map({
            NegativeScanCrosstalk.apply(weights, $0) }).first(where: { $0.y > 0.05 }) {
            if steepened {
                let exposure = { (channel: Int) -> Float in
                    pow(10, (gains[channel] * neutral[channel] - reference) / Self.gamma) - toeLight
                }
                let green = exposure(1)
                for channel in [0, 2] where neutral[channel] > 0.05 {
                    let own = exposure(channel)
                    guard green > 0, own > 0 else { continue }
                    let full = min(max(green / own, Self.balanceRange.lowerBound),
                                   Self.balanceRange.upperBound)
                    balance[channel] = pow(full, amt)
                }
            } else {
                for channel in [0, 2] where neutral[channel] > 0.05 {
                    let full = min(max(neutral.y / neutral[channel],
                                       ApproximateNegativeScan.gainRange.lowerBound),
                                   ApproximateNegativeScan.gainRange.upperBound)
                    gains[channel] = 1 + amt * (full - 1)
                }
            }
        }
        gains.x = min(max(gains.x * clampedSlopes.x, ApproximateNegativeScan.gainRange.lowerBound),
                      ApproximateNegativeScan.gainRange.upperBound)
        gains.z = min(max(gains.z * clampedSlopes.y, ApproximateNegativeScan.gainRange.lowerBound),
                      ApproximateNegativeScan.gainRange.upperBound)
        let measuredDMax = dense.map { NegativeScanCrosstalk.apply(weights, $0).y }
        let window = ApproximateNegativeScan.DensityWindow.resolve(
            dMin: dMin, dMax: dMax, gamma: dGamma, curves: dCurves, measuredDMax: measuredDMax,
            fallbackWhite: Self.defaultReference)
        var effectiveReference = reference
        var effectiveToe = Self.modelToe
        var effectiveGains = gains
        if let window {
            // For Plain (Normal, no-film) mode without a 3x65 LUT, approximate any master curve
            // via its effective midpoint gamma while preserving exact [dMin, dMax] endpoints.
            var effGamma = window.gamma
            if let master = window.curves?.master, !master.isIdentity {
                let yMid = min(max(master.evaluate(0.5), 0.08), 0.92)
                let curveGamma = log(0.5) / log(yMid)
                if curveGamma.isFinite {
                    effGamma = min(max(effGamma * curveGamma,
                                       ApproximateNegativeScan.DensityWindow.gammaRange.lowerBound),
                                   ApproximateNegativeScan.DensityWindow.gammaRange.upperBound)
                }
            }
            let invGamma = 1 / effGamma
            effectiveGains *= invGamma
            effectiveReference = window.dMax * invGamma
            effectiveToe = pow(10, (window.dMin * invGamma) / Self.gamma)
        }
        self.border = border
        self.gains = effectiveGains
        self.weights = weights
        self.reference = effectiveReference
        self.flare = flare
        self.toe = effectiveToe
        self.balance = balance
        self.chromaDenoise = chromaDenoise.isFinite ? min(max(chromaDenoise, 0), 1) : 0
        self.lumaDenoise = lumaDenoise.isFinite ? min(max(lumaDenoise, 0), 1) : 0
        self.denoiseDetail = denoiseDetail.isFinite ? min(max(denoiseDetail, 0), 1) : NegativeScanDenoise.defaultDetail
        self.denoiseSize = denoiseSize.isFinite ? min(max(denoiseSize, 0), 1) : NegativeScanDenoise.defaultSize
    }

    /// Computes live `ApproximateNegativeScan.Diagnostics` for a Plain (Normal, no-film) reading
    /// so every darkroom visual works identically with or without a film stock selected.
    public static func diagnostics(border: SIMD3<Float>, anchorRGB: SIMD3<Float>,
                                   anchor: ApproximateNegativeScan.BorderAnchor,
                                   anchorClipped: Bool = false,
                                   setup: NegativeScanSetup, separation: Float,
                                   mode: ApproximateNegativeScan.BalanceMode,
                                   tones: ApproximateNegativeScan.Tones,
                                   roll: ApproximateNegativeScan.RollBalance? = nil,
                                   flare: SIMD3<Float> = .zero,
                                   frameLight: SIMD3<Float>? = nil,
                                   holderDetected: Bool = false,
                                   strength: Float = 1, balanceStrength: Float = 1,
                                   timing: ApproximateNegativeScan.TimingMode = .standard,
                                   slopes manualSlopes: SIMD2<Float> = .one,
                                   dMin: Float? = nil, dMax: Float? = nil,
                                   dGamma: Float? = nil,
                                   dCurves: ApproximateNegativeScan.DensityWindow.Curves? = nil)
        -> ApproximateNegativeScan.Diagnostics
    {
        let plain = PlainNegativeScan(
            border: border, setup: setup, separation: separation, mode: mode, tones: tones,
            roll: roll, flare: flare, strength: strength, balanceStrength: balanceStrength,
            timing: timing, slopes: manualSlopes, dMin: dMin, dMax: dMax, dGamma: dGamma,
            dCurves: dCurves)
        let amt = balanceStrength.isFinite ? min(max(balanceStrength, 0), 1) : 1
        let slopeRange = ApproximateNegativeScan.slopeRange
        let clampedSlopes = SIMD2<Float>(
            manualSlopes.x.isFinite ? min(max(manualSlopes.x, slopeRange.lowerBound), slopeRange.upperBound) : 1,
            manualSlopes.y.isFinite ? min(max(manualSlopes.y, slopeRange.lowerBound), slopeRange.upperBound) : 1
        )
        let readable = { (d: SIMD3<Float>?) -> SIMD3<Float>? in
            d.flatMap { v in (0..<3).allSatisfy({ v[$0].isFinite }) ? v : nil }
        }
        let dense = readable(tones.denseEnd)
        let rollNeutral = mode == .roll ? roll?.neutral(green: dense?.y) : nil
        var crossoverLocked = false
        var crossoverClamped = false
        var crossoverRejected: String? = nil
        var neutralDensity: [Float]? = nil
        var shadowDensity: [Float]? = nil
        if mode != .none, rollNeutral == nil, let a = readable(tones.picked), let b = readable(tones.shadowPicked) {
            let ra = NegativeScanCrosstalk.apply(plain.weights, a)
            let rb = NegativeScanCrosstalk.apply(plain.weights, b)
            let lo = ra.y <= rb.y ? ra : rb
            let hi = ra.y <= rb.y ? rb : ra
            neutralDensity = [hi.x, hi.y, hi.z]
            shadowDensity = [lo.x, lo.y, lo.z]
            let sep = hi.y - lo.y
            if lo.y < ApproximateNegativeScan.crossoverMinShadowDensity {
                crossoverRejected = "tooThin"
            } else if sep < ApproximateNegativeScan.crossoverMinSeparation {
                crossoverRejected = "tooClose"
            } else {
                crossoverLocked = true
                let cRange = ApproximateNegativeScan.contrastRange
                for ch in [0, 2] where hi[ch] - lo[ch] >= 0.10 {
                    let raw = sep / (hi[ch] - lo[ch])
                    if raw <= cRange.lowerBound || raw >= cRange.upperBound { crossoverClamped = true }
                }
            }
        } else if mode != .none, let p = readable(tones.picked) {
            let rp = NegativeScanCrosstalk.apply(plain.weights, p)
            neutralDensity = [rp.x, rp.y, rp.z]
        }
        let stopsFromDensity: (Float) -> Float = { d in
            ApproximateNegativeScan.diffuseWhiteStops + (d - Self.defaultReference) / (Self.gamma * log10(2))
        }
        let hiStops = dense.flatMap { d -> Float? in
            let g = NegativeScanCrosstalk.apply(plain.weights, d).y
            return g > 0.05 ? stopsFromDensity(g) : nil
        }
        let midStops = readable(tones.midtone).flatMap { d -> Float? in
            let g = NegativeScanCrosstalk.apply(plain.weights, d).y
            return g > 0.01 ? stopsFromDensity(g) : nil
        }
        let timedStops = stopsFromDensity(plain.reference)
        let sampleCount = 17
        var curves = [[Float]](repeating: [Float](repeating: 0, count: sampleCount), count: 3)
        var refCurve = [Float](repeating: 0, count: sampleCount)
        var rawRes = [[Float]](repeating: [Float](repeating: 0, count: sampleCount), count: 2)
        var corrRes = [[Float]](repeating: [Float](repeating: 0, count: sampleCount), count: 2)
        let expShift = SIMD3<Float>(
            plain.balance.x > 0 ? Self.gamma * log10(plain.balance.x) : 0,
            0,
            plain.balance.z > 0 ? Self.gamma * log10(plain.balance.z) : 0
        )
        let autoGains = SIMD3<Float>(plain.gains.x / max(clampedSlopes.x, 0.25), 1,
                                     plain.gains.z / max(clampedSlopes.y, 0.25))
        let fullExp = amt > 1e-4 ? expShift / amt : .zero
        for i in 0..<sampleCount {
            let d = 2.0 * Float(i) / Float(sampleCount - 1)
            refCurve[i] = d
            for c in 0..<3 { curves[c][i] = max(0, plain.gains[c] * d + expShift[c]) }
            let dG = 1.8 * Float(i) / Float(sampleCount - 1)
            for (row, c) in [0, 2].enumerated() {
                let dRaw = (dG - fullExp[c]) / max(autoGains[c], 0.25)
                let dAfter = plain.gains[c] * dRaw + expShift[c]
                rawRes[row][i] = dRaw - dG
                corrRes[row][i] = dAfter - dG
            }
        }
        let flareShares: [Float] = (0..<3).map { c in
            if let fl = frameLight, fl[c] > 1e-6 { return max(0, flare[c] / fl[c]) }
            return border[c] > 1e-6 ? max(0, flare[c] / border[c]) : 0
        }
        let baseDensities: [Float] = (0..<3).map { c in
            if anchor == .backlight, anchorRGB[c] > 1e-6, border[c] > 1e-6, border[c] < anchorRGB[c] * 0.999 {
                return max(0, -log10(border[c] / anchorRGB[c]))
            }
            return [Float(0.20), 0.60, 0.85][c]
        }
        let histStats = ApproximateNegativeScan.densityHistogramStats(
            grid: tones.grid,
            unmix: { NegativeScanCrosstalk.apply(plain.weights, $0) },
            stock: nil)
        let measuredDMin = histStats?.p01
        let measuredDMax = histStats?.p99 ?? dense.map { NegativeScanCrosstalk.apply(plain.weights, $0).y }
        let activeWindow = ApproximateNegativeScan.DensityWindow.resolve(
            dMin: dMin, dMax: dMax, gamma: dGamma, curves: dCurves, measuredDMax: measuredDMax,
            fallbackWhite: Self.defaultReference)
        let autoPlain = PlainNegativeScan(
            border: border, setup: setup, separation: separation, mode: mode, tones: tones,
            roll: roll, flare: flare, strength: strength, balanceStrength: balanceStrength,
            timing: timing, slopes: manualSlopes)
        let plainAutoDMax = min(
            max(autoPlain.reference, ApproximateNegativeScan.DensityWindow.dMaxRange.lowerBound),
            ApproximateNegativeScan.DensityWindow.dMaxRange.upperBound)
        let invLog2 = 1 / log10(Float(2))
        return ApproximateNegativeScan.Diagnostics(
            effectiveBorder: [border.x, border.y, border.z],
            anchorRGB: [anchorRGB.x, anchorRGB.y, anchorRGB.z],
            anchor: anchor,
            anchorClipped: anchorClipped,
            baseDensities: baseDensities,
            flareSharesRGB: flareShares,
            holderDetected: holderDetected,
            gains: [plain.gains.x, plain.gains.y, plain.gains.z],
            exposureStops: [expShift.x / Self.gamma * invLog2, 0, expShift.z / Self.gamma * invLog2],
            balanceStrength: amt,
            crossoverLocked: crossoverLocked,
            crossoverClamped: crossoverClamped,
            crossoverRejected: crossoverRejected,
            neutralDensity: neutralDensity,
            shadowNeutralDensity: shadowDensity,
            midtoneStops: midStops,
            highlightStops: hiStops,
            timedHighlightStops: timedStops,
            timing: timing,
            rawResiduals: rawRes,
            correctedResiduals: corrRes,
            curveSamples: curves,
            referenceCurve: refCurve,
            measuredDMin: measuredDMin,
            measuredDMax: measuredDMax,
            autoDMin: 0,
            autoDMax: plainAutoDMax,
            activeDMin: activeWindow?.dMin,
            activeDMax: activeWindow?.dMax,
            activeDGamma: activeWindow?.gamma,
            targetWhiteDensity: Self.defaultReference,
            densityHistogram: histStats?.histogram,
            densityHistogramMaxD: histStats?.maxD
        )
    }
}
