import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// How an edit's negative is read from what its frame measures, the one way every surface reads
/// it: the desktop host, the browser's profile request and the command line. An edit saved with
/// the first reading keeps it, so it prints as it did.
extension WebNativeEdit.Negative {
    /// Whether the edit reads the film through the scan's light and camera (`NegativeScanModel`)
    /// and balances as `balance` says, or with the first reading.
    public var readsModel: Bool { (reading ?? 1) >= 2 }

    /// Whether the edit was made with the reading new scans are made with; one that was not
    /// keeps its own until it is updated.
    public var isCurrentReading: Bool { (reading ?? 1) >= Self.currentReading }

    /// The edit moved to the current reading, as Update Reading moves it: with the Colour
    /// Separation the edit had, whatever took the scan (`separates` no longer raises it), and a
    /// frame that was balanced on its roll still on it.
    public func updatedReading(separates: Bool) -> WebNativeEdit.Negative {
        var updated = self
        updated.reading = Self.currentReading
        // Unset reads as none on the first reading and as all the way on the current one.
        if crosstalk == nil { updated.crosstalk = 0 }
        if roll != nil { updated.balance = .roll }
        return updated
    }

    /// How far the reading separates the dyes: all the way where a reading through the scan's
    /// light and camera does not say, not at all where the first reading does not.
    public var separation: Float { crosstalk ?? (readsModel ? 1 : 0) }

    /// What the reading sees the film through: the edit's light and camera, the camera left to
    /// what the scan's file says of it (`NegativeScanCapture`).
    public func setup(source: NegativeScanCapture? = nil) -> NegativeScanSetup {
        (source ?? NegativeScanCapture()).setup(
            light: scanLight ?? .white, camera: camera.map(NegativeScanSetup.Camera.init(name:)))
    }

    /// The stray light the reading takes off the scan, linear scan RGB like `border`: per-channel
    /// `flareRGB` shares of `frameLight` when set, else scalar `flare` share of `frameLight`, or
    /// where the edit leaves both nil what the scan's `holder` shows (`ApproximateNegativeScan.strayLight`),
    /// none where it shows no holder. No more than `ApproximateNegativeScan.flareLimit`, and none on
    /// the first reading. web/src/negative-reading.js `readingFlare` mirrors this.
    public func strayLight(border: SIMD3<Float>, frameLight: SIMD3<Float>?,
                           holder: SIMD3<Float>?) -> SIMD3<Float> {
        guard readsModel else { return .zero }
        let shares = ApproximateNegativeScan.flareShares
        let stray: SIMD3<Float>
        if let rgb = flareRGB, rgb.count == 3 {
            let fl = frameLight ?? .zero
            stray = SIMD3<Float>(
                fl.x * min(max(rgb[0], shares.lowerBound), shares.upperBound),
                fl.y * min(max(rgb[1], shares.lowerBound), shares.upperBound),
                fl.z * min(max(rgb[2], shares.lowerBound), shares.upperBound)
            )
        } else if let flare {
            stray = (frameLight ?? .zero) * min(max(flare, shares.lowerBound), shares.upperBound)
        } else {
            stray = holder ?? .zero
        }
        var held = SIMD3<Float>.zero
        for c in 0..<3 where stray[c].isFinite && border[c].isFinite && border[c] > 0 {
            held[c] = min(max(stray[c], 0), ApproximateNegativeScan.flareLimit * border[c])
        }
        return held
    }

    /// Whether flare is left to auto-measurement from the scan's dark holder mask.
    public var measuresFlare: Bool { flare == nil && flareRGB == nil }

    /// The resolved border anchor mode (defaults to `.filmBase`).
    public var resolvedBorderAnchor: ApproximateNegativeScan.BorderAnchor {
        borderAnchor ?? .filmBase
    }

    /// The resolved auto-timing mode (defaults to `.standard`).
    public var resolvedTiming: ApproximateNegativeScan.TimingMode {
        timing ?? .standard
    }

    /// Resolved non-identity tone curves inside the density window, or `nil` when linear.
    public var resolvedDensityCurves: ApproximateNegativeScan.DensityWindow.Curves? {
        let curves = ApproximateNegativeScan.DensityWindow.Curves(
            master: dCurve.flatMap { ApproximateNegativeScan.DensityWindow.ToneCurve(pairs: $0) },
            red: dRedCurve.flatMap { ApproximateNegativeScan.DensityWindow.ToneCurve(pairs: $0) },
            green: dGreenCurve.flatMap { ApproximateNegativeScan.DensityWindow.ToneCurve(pairs: $0) },
            blue: dBlueCurve.flatMap { ApproximateNegativeScan.DensityWindow.ToneCurve(pairs: $0) })
        return curves.isEmpty ? nil : curves
    }

    /// True when the user has selected an explicit `dMin`, `dMax`, non-unit `dGamma`, or tone curve.
    public var hasDensityWindow: Bool {
        (dMin?.isFinite == true)
            || (dMax?.isFinite == true)
            || (dGamma.map { $0.isFinite && abs($0 - ApproximateNegativeScan.DensityWindow.defaultGamma) > 1e-4 } ?? false)
            || (resolvedDensityCurves != nil)
    }

    /// The resolved balance strength in `0…1` (defaults to `1`).
    public var resolvedBalanceStrength: Float {
        guard let v = balanceStrength, v.isFinite else { return 1 }
        return min(max(v, 0), 1)
    }

    /// The resolved manual `[redSlope, blueSlope]` density slope multipliers relative to green.
    public var resolvedSlopes: SIMD2<Float> {
        let r = ApproximateNegativeScan.slopeRange
        let rs = redSlope.map { $0.isFinite ? min(max($0, r.lowerBound), r.upperBound) : 1 } ?? 1
        let bs = blueSlope.map { $0.isFinite ? min(max($0, r.lowerBound), r.upperBound) : 1 } ?? 1
        return SIMD2(rs, bs)
    }

    /// The resolved density-space opponent-chroma noise reduction in `0…1` (defaults to `0`).
    public var resolvedChromaDenoise: Float {
        guard let v = chromaDenoise, v.isFinite else { return 0 }
        return min(max(v, 0), 1)
    }

    /// The resolved density-space luminance grain smoothing in `0…1` (defaults to `0`).
    public var resolvedLumaDenoise: Float {
        guard let v = lumaDenoise, v.isFinite else { return 0 }
        return min(max(v, 0), 1)
    }

    /// The resolved edge & texture protection for scan noise cleanup in `0…1` (defaults to `0.5`).
    public var resolvedDenoiseDetail: Float {
        guard let v = denoiseDetail, v.isFinite else { return NegativeScanDenoise.defaultDetail }
        return min(max(v, 0), 1)
    }

    /// The resolved spatial grain/blotch reach for scan noise cleanup in `0…1` (defaults to `0.5`).
    public var resolvedDenoiseSize: Float {
        guard let v = denoiseSize, v.isFinite else { return NegativeScanDenoise.defaultSize }
        return min(max(v, 0), 1)
    }

    /// Converts a sampled bare backlight `rawBorder` into effective clear-film RGB when
    /// `borderAnchor == .backlight`. Never converts an already-estimated film base
    /// (`fromEstimated == true`) so the orange mask is never subtracted twice.
    public func effectiveBorder(_ rawBorder: SIMD3<Float>, stock: FilmStock?,
                                source: NegativeScanCapture? = nil,
                                flare: SIMD3<Float> = .zero,
                                fromEstimated: Bool = false) -> SIMD3<Float> {
        guard !fromEstimated, readsModel, resolvedBorderAnchor == .backlight else { return rawBorder }
        let scanSetup = setup(source: source)
        if let stock {
            return ApproximateNegativeScan.clearFilm(fromBacklight: rawBorder, stock: stock,
                                                     setup: scanSetup, flare: flare)
        }
        return ApproximateNegativeScan.plainClearFilm(fromBacklight: rawBorder, setup: scanSetup,
                                                      flare: flare)
    }

    /// True when the user explicitly sampled a backlight anchor with at least one clipped channel.
    public func hasClippedBacklight(_ rawAnchor: SIMD3<Float>) -> Bool {
        readsModel && resolvedBorderAnchor == .backlight && border != nil
            && ApproximateNegativeScan.isClippedBacklight(rawAnchor)
    }

    /// The frame's tones over `border` net of the scan's stray light, `flare`: its densest end
    /// as measured, the neutral and optional shadow neutral picked on it, its average and its
    /// mid-tones, each in the scan channels' densities over the clear film.
    public func tones(border: SIMD3<Float>, denseEnd: SIMD3<Float>?,
                      average: SIMD3<Float>? = nil, midtone: SIMD3<Float>? = nil,
                      flare: SIMD3<Float> = .zero,
                      grid: ApproximateNegativeScan.DensityGrid? = nil) -> ApproximateNegativeScan.Tones {
        func sampleDensity(_ rgb: [Float]?) -> SIMD3<Float>? {
            rgb.flatMap { sample -> SIMD3<Float>? in
                guard sample.count == 3,
                      (0..<3).allSatisfy({ sample[$0].isFinite && sample[$0] > flare[$0]
                          && border[$0] > flare[$0] })
                else { return nil }
                var density = SIMD3<Float>.zero
                for c in 0..<3 {
                    let netSample: Float = sample[c] - flare[c]
                    let clear: Float = border[c] - flare[c]
                    density[c] = -log10(netSample / clear)
                }
                return density
            }
        }
        return .init(denseEnd: denseEnd, picked: sampleDensity(neutral),
                     shadowPicked: sampleDensity(shadowNeutral),
                     average: average, midtone: midtone, grid: grid)
    }

    /// What the frame is balanced on where its edit does not say: its roll, once one is
    /// measured with the average its frames come to, else the frame itself. A roll measured
    /// before it kept that average leaves a frame on itself, as it was.
    public var balanceMode: ApproximateNegativeScan.BalanceMode {
        balance ?? (roll?.average != nil ? .roll : .frame)
    }

    /// Whether the frame's clear film has its roll's colour: a scan made in one exposure does,
    /// which moves its clear film up and down and not its colour. One merged from an exposure
    /// under each LED has three, each its own, and so does not; nor does the first reading.
    public var sharesClearFilm: Bool { readsModel && (scanLight ?? .white) != .rgb }

    /// The clear film the frame is read against: as sampled on it, else `estimated` from its
    /// scan, in its roll's colour of clear film where the roll's frames share one
    /// (`sharesClearFilm`, `ApproximateNegativeScan.RollBalance.clearFilm`). Linear scan RGB.
    public func clearFilm(estimated: SIMD3<Float>) -> SIMD3<Float> {
        if let border, border.count == 3 { return SIMD3(border[0], border[1], border[2]) }
        guard sharesClearFilm, let roll else { return estimated }
        return roll.clearFilm(estimated)
    }

    /// The frame's balance read as `stock`: `denseEnd` is its own densest end over `border`
    /// (`ApproximateNegativeScan.denseEnd(border:preview:)`), before any roll's colour,
    /// `average` its average (`ApproximateNegativeScan.average(border:preview:)`) and
    /// `midtone` its mid-tones
    /// (`ApproximateNegativeScan.midtone(border:preview:)`), all net of the scan's stray light,
    /// `flare`, which `border` here still carries; `source` is what the scan's file says of its
    /// camera. The first reading times its print on the densest end alone.
    public func balance(stock: FilmStock, border: SIMD3<Float>, denseEnd: SIMD3<Float>?,
                        average: SIMD3<Float>? = nil, midtone: SIMD3<Float>? = nil,
                        source: NegativeScanCapture? = nil,
                        flare: SIMD3<Float> = .zero,
                        grid: ApproximateNegativeScan.DensityGrid? = nil) -> ApproximateNegativeScan.Balance {
        guard readsModel else {
            return ApproximateNegativeScan.balance(
                stock: stock, denseEnd: ApproximateNegativeScan.denseEnd(denseEnd, roll: roll),
                correction: correction)
        }
        return ApproximateNegativeScan.balance(
            stock: stock, setup: setup(source: source), separation: separation,
            mode: balanceMode,
            tones: tones(border: border, denseEnd: denseEnd, average: average, midtone: midtone,
                         flare: flare, grid: grid),
            roll: roll, strength: density ?? 1,
            balanceStrength: resolvedBalanceStrength,
            timing: resolvedTiming,
            slopes: resolvedSlopes,
            dMin: dMin, dMax: dMax, dGamma: dGamma, dCurves: resolvedDensityCurves)
    }

    /// Computes a live `ApproximateNegativeScan.Diagnostics` snapshot for explanatory UI visuals.
    public func diagnostics(stock: FilmStock, border: SIMD3<Float>, anchorRGB: SIMD3<Float>,
                            denseEnd: SIMD3<Float>?, average: SIMD3<Float>? = nil,
                            midtone: SIMD3<Float>? = nil, source: NegativeScanCapture? = nil,
                            flare: SIMD3<Float> = .zero, frameLight: SIMD3<Float>? = nil,
                            holderDetected: Bool = false,
                            grid: ApproximateNegativeScan.DensityGrid? = nil,
                            overrideGains: SIMD3<Float>? = nil,
                            overrideExposure: SIMD3<Float>? = nil,
                            overrideCrossover: ApproximateNegativeScan.CrossoverSolve? = nil,
                            overrideNeutral: SIMD3<Float>? = nil,
                            overrideShadow: SIMD3<Float>? = nil,
                            overrideAutoWindow: ApproximateNegativeScan.DensityWindow? = nil) -> ApproximateNegativeScan.Diagnostics {
        ApproximateNegativeScan.diagnostics(
            stock: stock, setup: setup(source: source), separation: separation,
            mode: balanceMode,
            tones: tones(border: border, denseEnd: denseEnd, average: average, midtone: midtone,
                         flare: flare, grid: grid),
            roll: roll, strength: density ?? 1,
            balanceStrength: resolvedBalanceStrength,
            timing: resolvedTiming,
            slopes: resolvedSlopes,
            dMin: dMin, dMax: dMax, dGamma: dGamma, dCurves: resolvedDensityCurves,
            effectiveBorder: border, anchorRGB: anchorRGB, anchor: resolvedBorderAnchor,
            anchorClipped: hasClippedBacklight(anchorRGB),
            flare: flare, frameLight: frameLight, holderDetected: holderDetected,
            overrideGains: overrideGains, overrideExposure: overrideExposure,
            overrideCrossover: overrideCrossover,
            overrideNeutral: overrideNeutral, overrideShadow: overrideShadow,
            overrideAutoWindow: overrideAutoWindow)
    }

    /// Computes live `ApproximateNegativeScan.Diagnostics` for a Plain (Normal) scan with no film.
    public func plainDiagnostics(border: SIMD3<Float>, anchorRGB: SIMD3<Float>,
                                 denseEnd: SIMD3<Float>?, average: SIMD3<Float>? = nil,
                                 midtone: SIMD3<Float>? = nil, source: NegativeScanCapture? = nil,
                                 flare: SIMD3<Float> = .zero, frameLight: SIMD3<Float>? = nil,
                                 holderDetected: Bool = false,
                                 grid: ApproximateNegativeScan.DensityGrid? = nil) -> ApproximateNegativeScan.Diagnostics {
        PlainNegativeScan.diagnostics(
            border: border, anchorRGB: anchorRGB, anchor: resolvedBorderAnchor,
            anchorClipped: hasClippedBacklight(anchorRGB),
            setup: setup(source: source), separation: separation, mode: balanceMode,
            tones: tones(border: border, denseEnd: denseEnd, average: average, midtone: midtone,
                         flare: flare, grid: grid),
            roll: roll, flare: flare, frameLight: frameLight, holderDetected: holderDetected,
            strength: density ?? 1, balanceStrength: resolvedBalanceStrength,
            timing: resolvedTiming, slopes: resolvedSlopes,
            dMin: dMin, dMax: dMax, dGamma: dGamma, dCurves: resolvedDensityCurves)
    }

    /// The frame read without a film, as Normal reads a negative. Arguments as
    /// `balance(stock:border:denseEnd:average:midtone:source:flare:)`.
    public func plain(border: SIMD3<Float>, denseEnd: SIMD3<Float>?,
                      average: SIMD3<Float>? = nil, source: NegativeScanCapture? = nil,
                      flare: SIMD3<Float> = .zero) -> PlainNegativeScan {
        guard readsModel else {
            var plain = PlainNegativeScan(
                border: border, denseEnd: ApproximateNegativeScan.denseEnd(denseEnd, roll: roll),
                correction: correction)
            plain.chromaDenoise = resolvedChromaDenoise
            plain.lumaDenoise = resolvedLumaDenoise
            plain.denoiseDetail = resolvedDenoiseDetail
            plain.denoiseSize = resolvedDenoiseSize
            return plain
        }
        return PlainNegativeScan(
            border: border, setup: setup(source: source), separation: separation,
            mode: balanceMode,
            tones: tones(border: border, denseEnd: denseEnd, average: average, flare: flare),
            roll: roll, flare: flare, strength: density ?? 1,
            balanceStrength: resolvedBalanceStrength,
            timing: resolvedTiming,
            slopes: resolvedSlopes,
            dMin: dMin, dMax: dMax, dGamma: dGamma, dCurves: resolvedDensityCurves,
            chromaDenoise: resolvedChromaDenoise,
            lumaDenoise: resolvedLumaDenoise,
            denoiseDetail: resolvedDenoiseDetail,
            denoiseSize: resolvedDenoiseSize)
    }

    /// Key covering everything that affects upstream measurement and colour balance (excluding
    /// density window, tone curves, and density-space denoise), used to reuse solved balance and
    /// diagnostics during interactive window, curve, and noise slider drags.
    public var baseReadingKey: String {
        let roll = roll.map { roll -> String in
            let level = roll.level.map { "\($0)" } ?? ""
            let slopes = roll.slopes ?? []
            let average = roll.average ?? []
            let clear = roll.clear ?? []
            return "\(roll.colour),\(level),\(slopes),\(average),\(clear)"
        }
        let readingPart = "\(reading ?? 1)"
        let balancePart: String = balance?.rawValue ?? ""
        let neutralPart = "\(neutral ?? [])"
        let shadowNeutralPart = "\(shadowNeutral ?? [])"
        let anchorPart: String = borderAnchor?.rawValue ?? ""
        let strengthPart: String = balanceStrength.map { "\($0)" } ?? ""
        let redSlopePart: String = redSlope.map { "\($0)" } ?? ""
        let blueSlopePart: String = blueSlope.map { "\($0)" } ?? ""
        let timingPart: String = timing?.rawValue ?? ""
        let crosstalkPart: String = crosstalk.map { "\($0)" } ?? ""
        let lightPart: String = scanLight?.rawValue ?? ""
        let encodingPart: String = scanEncoding?.rawValue ?? ""
        let flarePart: String = flare.map { "\($0)" } ?? ""
        let flareRGBPart = "\(flareRGB ?? [])"
        let areaPart = "\(pictureArea ?? [])"
        let densityPart: String = density.map { "\($0)" } ?? ""
        let parts: [String] = [
            readingPart, camera ?? "", balancePart, neutralPart, shadowNeutralPart, anchorPart,
            strengthPart, redSlopePart, blueSlopePart, timingPart,
            roll ?? "", crosstalkPart,
            lightPart, encodingPart, flarePart, flareRGBPart, areaPart, densityPart,
        ]
        return parts.joined(separator: "|")
    }

    /// Everything of the edit a reading turns on, for keeping one made before: two edits with
    /// the same key read the same frame of the same scan alike.
    public var readingKey: String {
        let dMinPart: String = dMin.map { "\($0)" } ?? ""
        let dMaxPart: String = dMax.map { "\($0)" } ?? ""
        let dGammaPart: String = dGamma.map { "\($0)" } ?? ""
        let dCurvePart = "\(dCurve ?? [])"
        let dRedCurvePart = "\(dRedCurve ?? [])"
        let dGreenCurvePart = "\(dGreenCurve ?? [])"
        let dBlueCurvePart = "\(dBlueCurve ?? [])"
        let chromaNrPart: String = chromaDenoise.map { "\($0)" } ?? ""
        let lumaNrPart: String = lumaDenoise.map { "\($0)" } ?? ""
        let denoiseDetailPart: String = denoiseDetail.map { "\($0)" } ?? ""
        let denoiseSizePart: String = denoiseSize.map { "\($0)" } ?? ""
        let windowParts: [String] = [
            baseReadingKey, dMinPart, dMaxPart, dGammaPart,
            dCurvePart, dRedCurvePart, dGreenCurvePart, dBlueCurvePart,
            chromaNrPart, lumaNrPart, denoiseDetailPart, denoiseSizePart,
        ]
        return windowParts.joined(separator: "|")
    }
}
