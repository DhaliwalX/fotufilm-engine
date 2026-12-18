import Foundation

/// The native scan importer's approximate RGB-density mapping. A sampled border
/// removes base/fog and the chosen film restores its model base. Optional per-record gains
/// scale each channel's density, for scanners whose channels do not read the dyes' own
/// densities, `weights` read each record from all three channels, undoing some of the
/// dyes' crosstalk (`NegativeScanCrosstalk`), `flare` takes the scan's stray light off before a
/// density is read, and an `exposure` moves each record along the film's own curve as a
/// printer's filtration moves a print. This does not fit a scanner profile or correct
/// illumination.
public struct ApproximateNegativeScan: Encodable, Equatable, Sendable {
    /// Clear film as linear scan RGB, as it was sampled.
    public let border: [Float]
    /// Stray light the scan carries in each channel, linear scan RGB like `border`: the lens's
    /// and the room's, which lifts every sample alike. The reading takes it off a sample and
    /// off the clear film before their densities, so a dense highlight is not read thinner.
    public let flare: [Float]
    /// What the clear film reads: the film's model base.
    public let baseDensity: [Float]
    /// The scan channel each record mostly reads, which sets the usable range.
    public let recordChannels: [Int]
    /// Record density per unit of scanner-channel density above the border.
    public let gains: [Float]
    /// What each record reads from the scan channels' densities over the border
    /// (`NegativeScanCrosstalk.weights`): its own channel alone without crosstalk correction.
    public let weights: [SIMD3<Float>]
    /// The usable samples, net of `flare`.
    public let minimumSample: [Float]
    public let maximumSample: [Float]
    /// The frame's balance, as the density each record gains over what the scan reads of it:
    /// `balanceSamples` values per record, across `balanceRange` of the record's weighted
    /// density over the clear film, read linearly between them and held past the ends. An
    /// exposure moves a record along the film's curve, so the gain is none at the clear film,
    /// grows through the toe and is one density on the straight line. It also carries what
    /// puts the film's greys on its own grey scale (`Balance.grey`). All zero for a reading
    /// that moves nothing.
    public let balance: [[Float]]

    /// Optional spectral camera+lamp+decoder response metadata for nonlinear 3D spectral unmixing
    /// (omitted from Encodable representation so serialized scan calibrations remain unchanged).
    public struct SpectralUnmix: Equatable, Sendable {
        /// Effective 3×81 signed channel spectral response (`NegativeScanSetup.response()`).
        public let response: [[Float]]
        /// Separation strength in `[0, 1]` (0 = diagonal grey-matched, 1 = full spectral unmix).
        public let separation: Float
        /// Scalar density scale (product of user strength and any `!setup.keepsFittedScale` factor).
        public let scale: Float
        /// Scan-channel net density over clear film of the frame/roll balancing neutral, or nil when unbalanced.
        public let neutral: SIMD3<Float>?
        /// Optional second (shadow) neutral scan-channel net density for 2-point crossover slope solving.
        public let shadowNeutral: SIMD3<Float>?
        /// Balance strength in `[0, 1]` scaling exposure shift & auto-slope blend (1 = full neutralization).
        public let balanceStrength: Float
        /// Manual per-channel density slope trims `[redSlope, blueSlope]` applied on top of auto/roll gains.
        public let manualSlopes: SIMD2<Float>
        /// Separation-0 diagonal grey-matched weights (scaled like `weights`) so GPU & CPU blend
        /// linearly from `ownWeights` (`sep = 0`) to nonlinear 33³ unmix (`sep = 1`) without double-blending.
        public let ownWeights: [SIMD3<Float>]?
        /// Separation-0 greyscale nonlinearity LUT (`NegativeScanModel.greyScale`), folded at
        /// `(1 - separation)` into the balance LUT so Vogel matches Halide at `sep < 1`.
        public let ownGrey: [[Float]]?
        /// Compact frame raw-density grid for density-space slope & neutral-core `Duv` solving.
        public let grid: DensityGrid?
        /// Measured roll tonal slopes `[dR/dG, dB/dG]`, if any (re-solved in Vogel's nonlinear space).
        public let rollSlopes: SIMD2<Float>?
        /// True when balancing in `.roll` mode (preserves roll warmth, trims only bounded per-frame `Duv`).
        public let isRollMode: Bool
        /// True when the user explicitly picked a neutral point with the eyedropper.
        public let isPickedNeutral: Bool
        /// True when colour balance is active (`mode != .none`); false skips colour neutralization
        /// while retaining `grid` for automatic luminance `DensityWindow` solving.
        public let isBalanceEnabled: Bool
        /// Optional user-selected linked luminance density window `[dMin, dMax]` over clear film.
        public var densityWindow: DensityWindow?

        public init(response: [[Float]], separation: Float = 1, scale: Float = 1,
                    neutral: SIMD3<Float>? = nil, shadowNeutral: SIMD3<Float>? = nil,
                    balanceStrength: Float = 1, manualSlopes: SIMD2<Float> = .one,
                    ownWeights: [SIMD3<Float>]? = nil, ownGrey: [[Float]]? = nil,
                    grid: DensityGrid? = nil, rollSlopes: SIMD2<Float>? = nil,
                    isRollMode: Bool = false, isPickedNeutral: Bool = false,
                    isBalanceEnabled: Bool = true,
                    densityWindow: DensityWindow? = nil) {
            self.response = response
            self.separation = separation
            self.scale = scale
            self.neutral = neutral
            self.shadowNeutral = shadowNeutral
            self.balanceStrength = balanceStrength
            self.manualSlopes = manualSlopes
            self.ownWeights = ownWeights
            self.ownGrey = ownGrey
            self.grid = grid
            self.rollSlopes = rollSlopes
            self.isRollMode = isRollMode
            self.isPickedNeutral = isPickedNeutral
            self.isBalanceEnabled = isBalanceEnabled
            self.densityWindow = densityWindow
        }
    }

    public let spectralUnmix: SpectralUnmix?
    /// Active user-selected linked luminance density window `[dMin, dMax]`, or `nil` when auto.
    public let densityWindow: DensityWindow?
    /// Automatic linked luminance density window `[dMin, dMax]` solved from the frame's
    /// `DensityGrid` (`dMin >= 0`), applied in Auto-Range on Vogel so tones map cleanly along
    /// the stock's characteristic curves with a zero-jump handoff to Manual mode.
    public let autoDensityWindow: DensityWindow?
    /// Density-space opponent-chroma noise reduction (`0...1`, forced `0` for monochrome stocks).
    public var chromaDenoise: Float
    /// Density-space edge-preserving luminance grain smoothing (`0...1`).
    public var lumaDenoise: Float
    /// Edge & texture protection (`0...1`, default `0.5`).
    public let denoiseDetail: Float
    /// Spatial grain/blotch reach (`0...1`, default `0.5`).
    public let denoiseSize: Float

    /// True when either density-space scan denoiser slider is active.
    public var needsDenoise: Bool { chromaDenoise > 0.001 || lumaDenoise > 0.001 }

    private enum CodingKeys: String, CodingKey {
        case border, flare, baseDensity, recordChannels, gains, weights,
             minimumSample, maximumSample, balance
    }

    public static let gainRange: ClosedRange<Float> = 0.5...2
    /// How far a manual red or blue slope trim moves a record's density slope relative to green.
    public static let slopeRange: ClosedRange<Float> = 0.7...1.3
    /// How far a balance can move a record, in log exposure.
    public static let exposureRange: ClosedRange<Float> = -1.5...1.5
    /// What the sampled border represents: clear unexposed film rebate, or the unobstructed
    /// backlight behind the carrier (with the stock's modeled base+mask subtracted spectrally).
    public enum BorderAnchor: String, Codable, CaseIterable, Sendable {
        case filmBase
        case backlight
    }
    /// How a scanned negative's print exposure is automatically timed from the frame's tones.
    public enum TimingMode: String, Codable, CaseIterable, Sendable {
        /// Balanced highlights and midtones (the default).
        case standard
        /// Anchor strictly on the densest highlights so skies, snow, and clouds never clip.
        case highlights
        /// Preserve dark/night scenes by never lifting print white below diffuse white.
        case night
        /// Lock reference print exposure across frames (0 EV auto-timing for panoramas/series).
        case fixed
    }
    /// How an untagged integer scan's sample values encode light:
    /// - `auto`: decodes untagged 8-bit scans as sRGB (γ2.2), and detects gamma-2.2 untagged
    ///   16-bit C-41 scans from their compressed orange-mask ratio and density span while keeping
    ///   linear scanner raws (VueScan / SilverFast 48-bit linear) at γ1.0.
    /// - `linear`: treats raw integer sample values directly as linear light (γ1.0).
    /// - `srgb`: decodes raw integer sample values through the sRGB transfer curve (γ2.2).
    public enum ScanEncoding: String, Codable, CaseIterable, Sendable {
        case auto
        case linear
        case srgb
    }

    /// Detects whether an untagged integer scan (currently decoded as linear sRGB -> linear
    /// Rec. 2020 when `bitDepth > 8`) holds linear light (γ1.0) or sRGB / gamma-2.2 values.
    ///
    /// - Untagged 8-bit scans always return `.srgb`: 8-bit linear cannot physically encode
    ///   1.5–2.0 D film densities without severe highlight quantization.
    /// - Untagged 16-bit scans check for the characteristic compressed C-41 orange mask
    ///   (`dRB ∈ [0.15, 0.39]`, `dRG ∈ [0.08, 0.26]`, `dGB ∈ [0.04, 0.18]` in raw sRGB code
    ///   values, bright clear base `R ≥ 0.35`, and compressed central-80% green density span
    ///   `∈ [0.10, 0.80]`). True linear C-41 scans exhibit `dRB ≥ 0.45–0.85` and `dRG ≥ 0.30–0.62`;
    ///   uniform patches and monochrome scans stay `.linear` to avoid false positives.
    public static func detectUntaggedEncoding(preview: ImageBuffer, bitDepth: Int) -> ScanEncoding {
        if bitDepth <= 8 { return .srgb }
        guard preview.width >= 16, preview.height >= 16,
              preview.planes.count == 3 else { return .linear }
        let base2020 = NegativeFrameBoundary.detect(preview: preview)?.estimatedBase
            ?? estimatedFilmBase(preview: preview)
            ?? estimatedBorder(preview: preview)
        guard let base2020 else { return .linear }
        let rawB = AutomaticNegativeScan.rec2020ToSRGB(base2020)
        guard rawB.x.isFinite, rawB.y.isFinite, rawB.z.isFinite,
              rawB.x >= 0.35, rawB.x <= 1.001,
              rawB.y <= 0.92, rawB.z <= 0.85,
              rawB.x > rawB.y, rawB.y > rawB.z, rawB.z > 0.05 else {
            return .linear
        }
        let dRB = log10(rawB.x / rawB.z)
        let dRG = log10(rawB.x / rawB.y)
        let dGB = log10(rawB.y / rawB.z)
        guard (0.15...0.39).contains(dRB),
              (0.08...0.26).contains(dRG),
              (0.04...0.18).contains(dGB) else {
            return .linear
        }
        // Verify non-uniform image content with gamma-compressed green density span in central 80%.
        let w = preview.width, h = preview.height
        let mx = w / 10, my = h / 10
        var greens: [Float] = []
        greens.reserveCapacity(max(64, (w - 2 * mx) * (h - 2 * my)))
        let pR = preview.planes[0], pG = preview.planes[1], pB = preview.planes[2]
        for y in my..<(h - my) {
            let row = y * w
            for x in mx..<(w - mx) {
                let idx = row + x
                let gRaw = -0.1245505 * pR[idx] + 1.1328999 * pG[idx] - 0.0083494 * pB[idx]
                if gRaw.isFinite && gRaw > 1e-4 {
                    greens.append(gRaw)
                }
            }
        }
        guard greens.count >= 64 else { return .linear }
        greens.sort()
        let p01 = greens[Int(Float(greens.count - 1) * 0.01)]
        let p99 = greens[Int(Float(greens.count - 1) * 0.99)]
        let spanG = log10(p99 / p01)
        return (0.10...0.80).contains(spanG) ? .srgb : .linear
    }

    /// Converts interleaved linear Rec. 2020 RGBA pixels of an untagged integer scan between
    /// linear-decoded raw sRGB code values and sRGB-decoded linear light in-place.
    /// - `srgbToLinear == true`: scan was decoded as linear (`linearSRGBToRec2020(raw)`), apply
    ///   `srgbToLinear` in sRGB space and return to linear Rec. 2020.
    /// - `srgbToLinear == false`: scan was decoded as sRGB (`linearSRGBToRec2020(srgbToLinear(raw))`),
    ///   recover raw code values via `linearToSrgb` and return to linear Rec. 2020.
    public static func convertUntaggedScanEncoding(
        _ rgba: inout [Float], width: Int, height: Int, srgbToLinear: Bool
    ) {
        let count = width * height
        guard width > 0, height > 0, rgba.count >= count * 4 else { return }
        rgba.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            ParallelWork.forEach(iterations: height) { y in
                let rowStart = y * width
                for x in 0..<width {
                    let i = (rowStart + x) * 4
                    let s = AutomaticNegativeScan.rec2020ToSRGB(
                        SIMD3(ptr[i], ptr[i + 1], ptr[i + 2]))
                    let t: SIMD3<Float>
                    if srgbToLinear {
                        t = SIMD3(
                            ColorScience.srgbToLinear(max(0, s.x)),
                            ColorScience.srgbToLinear(max(0, s.y)),
                            ColorScience.srgbToLinear(max(0, s.z)))
                    } else {
                        t = SIMD3(
                            ColorScience.linearToSrgb(s.x),
                            ColorScience.linearToSrgb(s.y),
                            ColorScience.linearToSrgb(s.z))
                    }
                    let out = ColorScience.linearSRGBToRec2020(t)
                    ptr[i] = out.x
                    ptr[i + 1] = out.y
                    ptr[i + 2] = out.z
                }
            }
        }
    }

    /// How much of a channel's clear film can be stray light.
    public static let flareLimit: Float = 0.5
    /// The samples of `balance` for each record, and the weighted densities over the clear film
    /// they span (FOTUFILM_SCAN_BALANCE_SAMPLES and FOTUFILM_SCAN_BALANCE_MAX).
    public static let balanceSamples = 65
    public static let balanceRange: ClosedRange<Float> = 0...4

    /// How far past where a scan's holder begins, in density, a channel still counts as film:
    /// the holder's limit is the mean of a pixel's channels, while a saturated highlight (such as
    /// a bright blue sky on orange-masked C-41 film) can sit ~0.5–0.6 D denser in its single peak
    /// dye channel than the 3-channel mean.
    public static let holderMargin: Float = 0.65

    /// Reads `stock` against `border` with the frame's `gains`, its balance as an `exposure`
    /// added to each record in log exposure, crosstalk `weights` (`Balance.weights`), each
    /// record from its own channel alone when nil, and the scan's `flare`. `holder` is where
    /// the scan's holder begins, a density over the clear film (`holder(border:preview:)`): a
    /// sample `holderMargin` past it in any channel is the holder's, which a print gets no
    /// light through and leaves white (`isOpaque`), as the paper under a negative carrier is;
    /// without it the holder's edge reads as film of whatever density its blur gives it.
    /// `grey` is what the film's greys add to each record's weighted density (`Balance.grey`),
    /// before the gains and the exposure: none when nil.
    public init(stock: FilmStock, border: SIMD3<Float>, gains: SIMD3<Float> = .one,
                exposure: SIMD3<Float> = .zero, weights: [SIMD3<Float>]? = nil,
                flare: SIMD3<Float> = .zero, holder: Float? = nil,
                spectralUnmix: SpectralUnmix? = nil, grey: [[Float]]? = nil,
                densityWindow: DensityWindow? = nil,
                autoDensityWindow: DensityWindow? = nil,
                chromaDenoise: Float = 0, lumaDenoise: Float = 0,
                denoiseDetail: Float = NegativeScanDenoise.defaultDetail,
                denoiseSize: Float = NegativeScanDenoise.defaultSize) throws {
        guard !stock.isReversal else { throw ScannedNegativeError.positiveOutputRequired }
        _ = try ScannedNegativeConverter(dark: .zero, light: border, reference: .filmBase)
        guard (0..<3).allSatisfy({ gains[$0].isFinite && Self.gainRange.contains(gains[$0]) }),
              (0..<3).allSatisfy({ exposure[$0].isFinite
                  && Self.exposureRange.contains(exposure[$0]) }),
              (0..<3).allSatisfy({ flare[$0].isFinite && flare[$0] >= 0
                  && flare[$0] <= Self.flareLimit * border[$0] }),
              weights.map({ $0.count == 3 && $0.allSatisfy { row in
                  (0..<3).allSatisfy { row[$0].isFinite } } }) ?? true,
              grey.map({ $0.count == 3 && $0.allSatisfy { record in
                  record.count == Self.balanceSamples && record.allSatisfy(\.isFinite) } })
                  ?? true else {
            throw ScannedNegativeError.invalidCalibration
        }
        self.border = [border.x, border.y, border.z]
        self.flare = [flare.x, flare.y, flare.z]
        let clear = border - flare
        let filmBase = (0..<3).map { stock.curves[$0].dMin }
        baseDensity = filmBase
        recordChannels = stock.isMonochrome ? [1, 1, 1] : [0, 1, 2]
        self.gains = stock.isMonochrome ? [1, 1, 1] : [gains.x, gains.y, gains.z]
        self.weights = stock.isMonochrome || weights == nil
            ? NegativeScanCrosstalk.weights(for: stock, correction: .none, neutral: nil)
            : weights!
        var minimum = [Float](repeating: 0, count: 3)
        var maximum = [Float](repeating: .greatestFiniteMagnitude, count: 3)
        for record in 0..<3 {
            let channel = recordChannels[record]
            let gain = self.gains[record]
            // Leave the same interior margin used by native scanned-negative import, about the
            // film's own base: a frame's balance does not move what counts as film.
            let low = clear[channel] * pow(10, (filmBase[record] - NegativeInterchange.range.upperBound) / gain + 0.0001)
            let high = clear[channel] * pow(10, (filmBase[record] - NegativeInterchange.range.lowerBound) / gain - 0.0001)
            minimum[channel] = max(minimum[channel], low)
            maximum[channel] = min(maximum[channel], high)
        }
        if let holder, holder.isFinite, holder > 0 {
            for channel in 0..<3 {
                minimum[channel] = max(minimum[channel],
                                       clear[channel] * pow(10, -(holder + Self.holderMargin)))
            }
        }
        minimumSample = minimum
        maximumSample = maximum
        let recordGains = SIMD3<Float>(self.gains[0], self.gains[1], self.gains[2])
        // A black-and-white film reads one channel by itself: nothing to straighten.
        let greys = stock.isMonochrome ? nil : grey
        balance = Self.balanceTable(
            stock: stock, gains: recordGains, exposure: exposure,
            grey: greys, greyShare: 1, densityWindow: densityWindow)
        self.densityWindow = densityWindow
        self.autoDensityWindow = autoDensityWindow
        self.spectralUnmix = stock.isMonochrome ? nil : spectralUnmix
        self.chromaDenoise = stock.isMonochrome ? 0
            : (chromaDenoise.isFinite ? min(max(chromaDenoise, 0), 1) : 0)
        self.lumaDenoise = lumaDenoise.isFinite ? min(max(lumaDenoise, 0), 1) : 0
        self.denoiseDetail = denoiseDetail.isFinite ? min(max(denoiseDetail, 0), 1) : NegativeScanDenoise.defaultDetail
        self.denoiseSize = denoiseSize.isFinite ? min(max(denoiseSize, 0), 1) : NegativeScanDenoise.defaultSize
    }

    /// `read`, each record's weighted density over the clear film, with what `grey` adds to
    /// put the film's greys on its own grey scale (`Balance.grey`), scaled by `share`: read as
    /// `balance` is.
    public static func straightened(_ read: SIMD3<Float>, grey: [[Float]]?,
                                    share: Float = 1) -> SIMD3<Float> {
        let gShare = share.isFinite ? min(max(share, 0), 1) : 0
        guard gShare > 1e-5, let grey, grey.count == 3,
              grey.allSatisfy({ $0.count == balanceSamples }) else { return read }
        let span = balanceRange.upperBound - balanceRange.lowerBound
        var result = read
        for record in 0..<3 {
            let position = min(max((read[record] - balanceRange.lowerBound) / span
                                   * Float(balanceSamples - 1), 0), Float(balanceSamples - 1))
            guard position.isFinite else { continue }
            let index = min(Int(position), balanceSamples - 2)
            let between = position - Float(index)
            result[record] += gShare * (grey[record][index] * (1 - between)
                + grey[record][index + 1] * between)
        }
        return result
    }

    /// The density `balance` adds to `record` where the scan reads `read` of it over the clear
    /// film.
    @inlinable
    public func balance(record: Int, read: Float) -> Float {
        let table = balance[record]
        let span = Self.balanceRange.upperBound - Self.balanceRange.lowerBound
        let position = min(max((read - Self.balanceRange.lowerBound) / span
                               * Float(Self.balanceSamples - 1), 0),
                           Float(Self.balanceSamples - 1))
        // A reading that is no number moves nothing.
        guard position.isFinite else { return 0 }
        let index = min(Int(position), Self.balanceSamples - 2)
        let between = position - Float(index)
        return table[index] * (1 - between) + table[index + 1] * between
    }

    /// How far over its base a record reads where the scan passes no light, the holder: past
    /// any film's densest, so every output prints it as its whitest, and no further, so the
    /// print's spatial steps meet no cliff at a holder's edge (kScanOpaqueDensity).
    public static let opaqueDensity: Float = 4

    /// Whether a sample the reading cannot place (`density(of:)` is nil) is too dark to be
    /// film in some channel and too bright in none: the scan's holder, or whatever else passes
    /// no light. The kernels print it white, `opaqueDensity` over each record's base, and
    /// every other sample they cannot place black: the bare light past the film, brighter than
    /// its clear base. Mirrors scan_film_opaque.
    public func isOpaque(_ sample: SIMD3<Float>) -> Bool {
        var dark = false
        for channel in 0..<3 {
            let value = sample[channel] - flare[channel]
            if !(value < maximumSample[channel]) { return false }
            if !(value > minimumSample[channel]) { dark = true }
        }
        return dark
    }

    /// One linear scan sample's record densities: the stray light taken off, the border's
    /// scanner density removed, each record read from the channels by its weights, the film's
    /// model base restored and the frame's balance added, inside `NegativeInterchange.range`.
    /// `nil` where `convert` would mark the pixel invalid.
    @inlinable
    public func density(of sample: SIMD3<Float>) -> SIMD3<Float>? {
        var net = SIMD3<Float>.zero
        for channel in 0..<3 {
            let value = sample[channel] - flare[channel]
            guard value.isFinite, value > minimumSample[channel],
                  value < maximumSample[channel] else { return nil }
            net[channel] = value
        }
        let scanner = SIMD3((0..<3).map { -log10(net[$0] / (border[$0] - flare[$0])) })
        var density = SIMD3<Float>.zero
        for record in 0..<3 {
            let weight = weights[record]
            let read = weight.x * scanner.x + weight.y * scanner.y + weight.z * scanner.z
            density[record] = min(max(baseDensity[record] + gains[record] * read
                                      + balance(record: record, read: read),
                                      NegativeInterchange.range.lowerBound),
                                  NegativeInterchange.range.upperBound)
        }
        return density
    }

    public struct Result {
        public let density: ImageBuffer
        public let invalid: [Bool]
    }

    /// Invalid pixels (often the holder) are excluded, not clipped to an invented
    /// density. Callers paint those pixels black after the shared print stage.
    public func convert(_ image: ImageBuffer) throws -> Result {
        guard image.width > 0, image.height > 0, image.planes.count == 3,
              image.planes.allSatisfy({ $0.count == image.pixelCount }) else {
            throw ScannedNegativeError.invalidImage
        }
        var densities = image
        var invalid = [Bool](repeating: false, count: image.pixelCount)
        let base = SIMD3(baseDensity[0], baseDensity[1], baseDensity[2])
        for pixel in 0..<image.pixelCount {
            let read = density(of: SIMD3((0..<3).map { image.planes[$0][pixel] }))
            invalid[pixel] = read == nil
            let value = read ?? base
            for record in 0..<3 { densities.planes[record][pixel] = value[record] }
        }
        return Result(density: densities, invalid: invalid)
    }

    /// A stand-in for the film border until one is sampled: the thinnest film in `preview`,
    /// linear scan RGB, read as the median of the percent that passes the most light across all
    /// three channels. An open holder in the frame passes more, which is why a sampled border
    /// replaces this. Nil when no pixel passes light in every channel.
    public static func estimatedBorder(preview: ImageBuffer) -> SIMD3<Float>? {
        clearest(preview: preview, share: 100)
    }

    /// The clearest film of an area picked for it, `preview`, linear scan RGB: the median of
    /// the tenth of it that passes the most light across all three channels. An area drawn
    /// over a rebate or the gap between two frames takes in some picture, edge print and
    /// dust with the clear film, which a tenth leaves out; a hundredth, as a whole scan's
    /// estimate takes, is the few pixels the light is brightest behind, a little over the
    /// film. A sprocket hole or the light past the film's edge is clearer than any film and
    /// has to stay outside the area. Nil when no pixel passes light in every channel.
    public static func clearestFilm(preview: ImageBuffer) -> SIMD3<Float>? {
        clearest(preview: preview, share: 10)
    }

    /// The median, channel by channel, of the one in `share` pixels of `preview` that pass the
    /// most light across all three channels.
    private static func clearest(preview: ImageBuffer, share: Int) -> SIMD3<Float>? {
        let n = preview.pixelCount
        guard n > 0 else { return nil }
        let p0 = preview.planes[0], p1 = preview.planes[1], p2 = preview.planes[2]
        var film: [(index: Int, key: Double)] = []
        film.reserveCapacity(n)
        for i in 0..<n {
            let r = p0[i], g = p1[i], b = p2[i]
            if r.isFinite && r > 0 && g.isFinite && g > 0 && b.isFinite && b > 0 {
                // Double product is strictly monotonic with log10(r) + log10(g) + log10(b)
                // and cannot overflow or underflow for any finite positive Float triple.
                film.append((i, Double(r) * Double(g) * Double(b)))
            }
        }
        guard !film.isEmpty else { return nil }
        let k = max(1, film.count / share)
        partitionTopK(&film, k: k, descending: true)
        var scratch = [Float](repeating: 0, count: k)
        var border = SIMD3<Float>()
        for c in 0..<3 {
            let plane = preview.planes[c]
            for j in 0..<k { scratch[j] = plane[film[j].index] }
            border[c] = selectNth(&scratch, k / 2)
        }
        return border
    }

    /// In-place 3-way quickselect returning the `k`-th smallest finite element (0-based).
    static func selectNth(_ values: inout [Float], _ k: Int) -> Float {
        precondition(k >= 0 && k < values.count)
        var lo = 0, hi = values.count - 1
        values.withUnsafeMutableBufferPointer { a in
            while hi - lo > 16 {
                let mid = lo + ((hi - lo) >> 1)
                if a[mid] < a[lo] { a.swapAt(lo, mid) }
                if a[hi] < a[lo] { a.swapAt(lo, hi) }
                if a[hi] < a[mid] { a.swapAt(mid, hi) }
                let pivot = a[mid]
                var lt = lo, i = lo, gt = hi
                while i <= gt {
                    let v = a[i]
                    if v < pivot {
                        a.swapAt(lt, i)
                        lt += 1
                        i += 1
                    } else if v > pivot {
                        a.swapAt(i, gt)
                        gt -= 1
                    } else {
                        i += 1
                    }
                }
                if k < lt {
                    hi = lt - 1
                } else if k > gt {
                    lo = gt + 1
                } else {
                    return
                }
            }
            if lo < hi {
                for i in (lo + 1)...hi {
                    let v = a[i]
                    var j = i - 1
                    while j >= lo && a[j] > v {
                        a[j + 1] = a[j]
                        j -= 1
                    }
                    a[j + 1] = v
                }
            }
        }
        return values[k]
    }

    /// Partitions `items` in-place so `items[0..<k]` holds the exact first `k` items under a
    /// stable key sort (ties broken by ascending `index`).
    static func partitionTopK(_ items: inout [(index: Int, key: Double)], k: Int, descending: Bool) {
        guard k > 0 && k < items.count else { return }
        let target = k - 1
        @inline(__always)
        func precedes(_ a: (index: Int, key: Double), _ b: (index: Int, key: Double)) -> Bool {
            if a.key != b.key { return descending ? (a.key > b.key) : (a.key < b.key) }
            return a.index < b.index
        }
        var lo = 0, hi = items.count - 1
        items.withUnsafeMutableBufferPointer { a in
            while hi - lo > 16 {
                let mid = lo + ((hi - lo) >> 1)
                if precedes(a[mid], a[lo]) { a.swapAt(lo, mid) }
                if precedes(a[hi], a[lo]) { a.swapAt(lo, hi) }
                if precedes(a[hi], a[mid]) { a.swapAt(mid, hi) }
                let pivot = a[mid]
                var lt = lo, i = lo, gt = hi
                while i <= gt {
                    let v = a[i]
                    if precedes(v, pivot) {
                        a.swapAt(lt, i)
                        lt += 1
                        i += 1
                    } else if precedes(pivot, v) {
                        a.swapAt(i, gt)
                        gt -= 1
                    } else {
                        i += 1
                    }
                }
                if target < lt {
                    hi = lt - 1
                } else if target > gt {
                    lo = gt + 1
                } else {
                    return
                }
            }
            if lo < hi {
                for i in (lo + 1)...hi {
                    let v = a[i]
                    var j = i - 1
                    while j >= lo && precedes(v, a[j]) {
                        a[j + 1] = a[j]
                        j -= 1
                    }
                    a[j + 1] = v
                }
            }
        }
    }

    /// The clear film a reading through the scan's light and camera is measured against until
    /// one is sampled: first isolates the clean film box and any clear film rebate via
    /// `NegativeFrameBoundary.detect` (stripping dark holders and one-sided bare-backlight slivers
    /// before sampling), falling back to `legacyEstimatedFilmBase` where no bare light was trimmed.
    public static func estimatedFilmBase(preview: ImageBuffer) -> SIMD3<Float>? {
        if let boundary = NegativeFrameBoundary.detect(preview: preview),
           let base = boundary.estimatedBase {
            return base
        }
        return legacyEstimatedFilmBase(preview: preview)
    }

    /// Previous whole-scan histogram-plateau film base estimator (retained for fallback and
    /// debug comparison against `NegativeFrameBoundary`).
    public static func legacyEstimatedFilmBase(preview: ImageBuffer) -> SIMD3<Float>? {
        guard let brightest = estimatedBorder(preview: preview) else { return nil }
        guard let read = NegativeFilmSuggestions.read(preview: preview) else { return brightest }
        if read.lamp != nil { return read.border }
        let base = read.border
        let baseD = SIMD3(-log10(base.x), -log10(base.y), -log10(base.z))
        let brightD = SIMD3(-log10(brightest.x), -log10(brightest.y), -log10(brightest.z))
        let light = NegativeFilmSuggestions.colour(brightest)
        let mask = NegativeFilmSuggestions.colour(base)
        guard max(abs(light.x), abs(light.y), abs(light.z)) < NegativeFilmSuggestions.neutral,
              mask.z - mask.x > NegativeFilmSuggestions.maskContrast,
              base.x < brightest.x && base.y < brightest.y && base.z < brightest.z,
              (baseD - brightD).sum() / 3 >= NegativeFilmSuggestions.lampGap
        else { return brightest }
        // How much of the scan passes more light than the base: holes and gaps, not a picture.
        let level = baseD.sum() / 3 - NegativeFilmSuggestions.plateauWidth
        let prodThreshold = pow(10.0, -3.0 * Double(level))
        var brighter = 0, film = 0
        let p0 = preview.planes[0], p1 = preview.planes[1], p2 = preview.planes[2]
        for i in 0..<preview.pixelCount {
            let r = p0[i], g = p1[i], b = p2[i]
            guard r.isFinite && r > 0 && g.isFinite && g > 0 && b.isFinite && b > 0 else { continue }
            film += 1
            if Double(r) * Double(g) * Double(b) > prodThreshold { brighter += 1 }
        }
        return brighter * Self.bareLightShare <= film ? base : brightest
    }

    /// The most of a scan that may pass more light than its base where the light is no plateau
    /// of its own, as one over this: a third. Holes, gaps and their blurred edges fill up to a
    /// fifth of real scans; a picture under a neutral clear film fills more than half.
    static let bareLightShare = 3

    /// What a frame's own tones say about reading it on a film: per-record gains and offsets, and
    /// where its highlights sit.
    public struct Balance: Equatable, Sendable {
        /// What each record's density over the clear film is multiplied by, green held as it
        /// is. A reading without the scan model makes the frame's densest end, its highlights,
        /// read as one exposure on every record this way: broadband scanners and cameras see a
        /// cyan dye through a red channel that also passes light the dye does not absorb, which
        /// otherwise leaves the highlights off colour at every tone. A reading on the model
        /// keeps gains for how steep a roll's records read against each other (`contrast`).
        public var gains: SIMD3<Float>
        /// Where the print is timed, in stops over the film's mid-grey, for
        /// `FotufilmEngine.Options.sceneHighlightStops`: the highlights' exposure, or less where
        /// they sit far over the frame's mid-tones (`timedHighlight`). Nil for a frame too flat
        /// to tell.
        public var highlightStops: Float?
        /// What each record reads from the scan channels, undoing the dyes' crosstalk on the
        /// frame's own grey (`NegativeScanCrosstalk.weights`); nil reads each from its own channel.
        public var weights: [SIMD3<Float>]? = nil
        /// Log exposure added to each record, green held as it is, which puts a neutral of the
        /// frame on the film's own grey scale as a printer's filtration would
        /// (`balance(stock:setup:separation:mode:tones:roll:)`). An exposure, not a density: the
        /// scene's light moved each record along its curve, so the clear film and the toe move
        /// less than the straight line does, and the straight line by no more than the neutral
        /// is off.
        public var exposure: SIMD3<Float> = .zero
        /// Optional spectral response metadata for GPU nonlinear 33³ signed-lobe unmixing.
        public var spectralUnmix: SpectralUnmix? = nil
        /// What puts the film's greys on its own grey scale: for each record, the density to
        /// add to its weighted density over the clear film, `balanceSamples` values across
        /// `balanceRange` of it (`NegativeScanModel.greyScale`). Added before the gains and the
        /// exposure. Nil adds nothing.
        public var grey: [[Float]]? = nil
        /// Optional user-selected linked luminance density window `[dMin, dMax]` over clear film.
        public var densityWindow: DensityWindow? = nil
        /// Automatic linked luminance density window `[dMin, dMax]` solved from the frame's
        /// `DensityGrid` (`dMin >= 0`).
        public var autoDensityWindow: DensityWindow? = nil

        public static let neutral = Balance(gains: .one, highlightStops: nil)
    }

    /// Reads `preview`, linear scan RGB of the framed picture, against `stock`. The central 80%
    /// keeps the holder out, as automatic conversion does; a monochrome film reads one channel.
    public static func balance(stock: FilmStock, border: SIMD3<Float>,
                               preview: ImageBuffer) -> Balance {
        channelEnds(border: border, preview: preview).map { balance(stock: stock, denseEnd: $0) }
            ?? .neutral
    }

    /// The densest end of the framed picture, its highlights, in the scan channels' densities
    /// over `border`: the densest hundredth of the central 80%, judged by each pixel's thinnest
    /// channel, and each channel's median over those pixels. One set of pixels gives all three
    /// channels, so the end is something the frame holds: a channel's own densest pixels may be
    /// a saturated colour, a yellow flower in the sun being as dense to red and green as a white
    /// wall and far thinner to blue, and three channels read from three objects are no neutral.
    /// The thinnest channel passes such a colour over for whatever is dense in all three. A
    /// frame whose densest pixels are a grey reads as each channel's 99.5th percentile. Nil for
    /// a frame too small to read.
    public static func denseEnd(border: SIMD3<Float>, preview: ImageBuffer) -> SIMD3<Float>? {
        guard let densities = framedDensities(border: border, preview: preview) else { return nil }
        return denseEnd(from: densities)
    }

    private static func denseEnd(from densities: [SIMD3<Float>]) -> SIMD3<Float> {
        let thinnest = densities.map { $0.min() }
        var copy = thinnest
        let level = selectNth(&copy, Int(Float(thinnest.count - 1) * 0.99))
        var vals0: [Float] = [], vals1: [Float] = [], vals2: [Float] = []
        let est = max(16, densities.count / 90)
        vals0.reserveCapacity(est); vals1.reserveCapacity(est); vals2.reserveCapacity(est)
        for i in 0..<densities.count where thinnest[i] >= level {
            let d = densities[i]
            vals0.append(d.x); vals1.append(d.y); vals2.append(d.z)
        }
        return SIMD3(
            selectNth(&vals0, vals0.count / 2),
            selectNth(&vals1, vals1.count / 2),
            selectNth(&vals2, vals2.count / 2)
        )
    }

    /// The densest end as the first reading takes it, which an edit made with it keeps: each
    /// channel's own density over `border` at the 99.5th percentile of the central 80%.
    public static func channelEnds(border: SIMD3<Float>, preview: ImageBuffer) -> SIMD3<Float>? {
        guard let densities = framedDensities(border: border, preview: preview) else { return nil }
        return channelEnds(from: densities)
    }

    private static func channelEnds(from densities: [SIMD3<Float>]) -> SIMD3<Float> {
        let k = Int(Float(densities.count - 1) * 0.995)
        var dense = SIMD3<Float>.zero
        var values = [Float](repeating: 0, count: densities.count)
        for c in 0..<3 {
            for i in 0..<densities.count { values[i] = densities[i][c] }
            dense[c] = selectNth(&values, k)
        }
        return dense
    }

    /// The framed picture's mid-tones in the scan channels' densities over `border`: each
    /// channel's mean over the central 80%, what a printer's integrating meter reads of a
    /// negative. It tells a frame whose highlights are most of the picture from one where they
    /// are a lamp or a window in a dark room (`timedHighlight`). Nil for a frame too small to
    /// read.
    public static func midtone(border: SIMD3<Float>, preview: ImageBuffer) -> SIMD3<Float>? {
        guard let densities = framedDensities(border: border, preview: preview) else { return nil }
        var sum = SIMD3<Float>.zero
        for d in densities { sum += d }
        return sum / Float(densities.count)
    }

    /// The green density over the clear film a pixel has to count toward a frame's average:
    /// past the toe, where the clear film's own error is most of what a pixel reads, and short
    /// of the densest highlights, a lamp or the sun, whose colour is their own.
    public static let averageRange: ClosedRange<Float> = 0.1...1.5

    /// The framed picture's average in the scan channels' densities over `border`: over the
    /// central 80%'s pixels whose green lies in `averageRange`, the median green, and red and
    /// blue that far from it as the medians of their differences from green. A picture's tones
    /// taken together lean to no colour far more often than its brightest thing is white, a
    /// sunlit wall at dusk or a yellow flower, so the average stands for the frame's neutral
    /// and, over a roll's frames, for the roll's (`RollBalance.average`). Nil where fewer than
    /// one pixel in 128 counts, a night with a few lamps.
    public static func average(border: SIMD3<Float>, preview: ImageBuffer) -> SIMD3<Float>? {
        guard let densities = framedDensities(border: border, preview: preview) else { return nil }
        return average(from: densities)
    }

    private static func average(from densities: [SIMD3<Float>]) -> SIMD3<Float>? {
        var gs: [Float] = [], rgs: [Float] = [], bgs: [Float] = []
        gs.reserveCapacity(densities.count)
        rgs.reserveCapacity(densities.count)
        bgs.reserveCapacity(densities.count)
        let lo = averageRange.lowerBound, hi = averageRange.upperBound
        for d in densities where d.y >= lo && d.y <= hi {
            gs.append(d.y)
            rgs.append(d.x - d.y)
            bgs.append(d.z - d.y)
        }
        guard gs.count >= max(16, densities.count / 128) else { return nil }
        let mid = gs.count / 2
        let green = selectNth(&gs, mid)
        return SIMD3(green + selectNth(&rgs, mid), green, green + selectNth(&bgs, mid))
    }

    /// Computes all frame measures (`denseEnd`/`channelEnds`, `tonalSlopes`, `midtone`, `average`)
    /// from a single log-density pass over the central 80% of `preview`.
    public static func measureFrame(border: SIMD3<Float>, preview: ImageBuffer,
                                    readsModel: Bool) -> RollBalance.Measure {
        guard preview.width >= 2, preview.height >= 2,
              border.x.isFinite && border.x > 0 && border.y.isFinite && border.y > 0
                  && border.z.isFinite && border.z > 0 else {
            return RollBalance.Measure()
        }
        let mx = preview.width / 10, my = preview.height / 10
        let width = preview.width - 2 * mx, height = preview.height - 2 * my
        let gridCount = width * height
        guard gridCount > 0 else { return RollBalance.Measure() }

        var d0 = [Float](repeating: .nan, count: gridCount)
        var d1 = [Float](repeating: .nan, count: gridCount)
        var d2 = [Float](repeating: .nan, count: gridCount)
        var densities: [SIMD3<Float>] = []
        densities.reserveCapacity(gridCount)
        var sum = SIMD3<Float>.zero

        let p0 = preview.planes[0], p1 = preview.planes[1], p2 = preview.planes[2]
        let invB0 = 1 / border.x, invB1 = 1 / border.y, invB2 = 1 / border.z
        let srcW = preview.width
        for y in 0..<height {
            let srcRow = (y + my) * srcW + mx
            let dstRow = y * width
            for x in 0..<width {
                let si = srcRow + x
                let r = p0[si], g = p1[si], b = p2[si]
                if r.isFinite && r > 0 && g.isFinite && g > 0 && b.isFinite && b > 0 {
                    let dr = -log10(r * invB0)
                    let dg = -log10(g * invB1)
                    let db = -log10(b * invB2)
                    let di = dstRow + x
                    d0[di] = dr; d1[di] = dg; d2[di] = db
                    let v = SIMD3(dr, dg, db)
                    densities.append(v)
                    sum += v
                }
            }
        }
        let slopes = tonalSlopesFromGrid(d0: d0, d1: d1, d2: d2, width: width, height: height,
                                         previewLongEdge: max(preview.width, preview.height))
        let grid = readsModel ? buildDensityGrid(d0: d0, d1: d1, d2: d2, width: width, height: height) : nil
        guard densities.count >= 16 else {
            return RollBalance.Measure(denseEnd: nil, slopes: slopes, midtone: nil, average: nil,
                                       grid: grid)
        }
        let end = readsModel ? denseEnd(from: densities) : channelEnds(from: densities)
        let mid = sum / Float(densities.count)
        let avg = average(from: densities)
        return RollBalance.Measure(denseEnd: end, slopes: slopes, midtone: mid, average: avg,
                                   grid: grid)
    }

    /// A picture area picked on the scan, for what a frame measures: `preview`, the area drawn
    /// as a picture of its own, set in the middle of a frame a quarter larger with nothing
    /// around it. The measures read a frame's central 80%, a margin that keeps a holder and a
    /// rebate out of a scan nobody framed; of a picked area that is then all of it, and no
    /// more. What surrounds it is no number, which every measure passes over.
    public static func pictureArea(_ preview: ImageBuffer) -> ImageBuffer {
        guard preview.width > 0, preview.height > 0 else { return preview }
        // The smallest frame whose central 80%, as the measures cut it, holds the area.
        func padded(_ size: Int) -> Int {
            var whole = size
            while whole - 2 * (whole / 10) < size { whole += 1 }
            return whole
        }
        let width = padded(preview.width), height = padded(preview.height)
        var frame = ImageBuffer(width: width, height: height, fill: .nan)
        let (left, top) = (width / 10, height / 10)
        for c in 0..<3 { for y in 0..<preview.height {
            let from = y * preview.width, to = (y + top) * width + left
            frame.planes[c].replaceSubrange(
                to..<(to + preview.width), with: preview.planes[c][from..<(from + preview.width)])
        } }
        return frame
    }

    /// The scan channels' densities over `border` of the central 80% of `preview`, which keeps
    /// the holder out, at the pixels that pass light in every channel. Nil with fewer than
    /// sixteen of them.
    private static func framedDensities(border: SIMD3<Float>,
                                        preview: ImageBuffer) -> [SIMD3<Float>]? {
        guard preview.width >= 2, preview.height >= 2 else { return nil }
        let mx = preview.width / 10, my = preview.height / 10
        let p0 = preview.planes[0], p1 = preview.planes[1], p2 = preview.planes[2]
        let invB0 = 1 / border.x, invB1 = 1 / border.y, invB2 = 1 / border.z
        var densities: [SIMD3<Float>] = []
        densities.reserveCapacity((preview.height - 2 * my) * (preview.width - 2 * mx))
        for y in my..<(preview.height - my) {
            let row = y * preview.width
            for x in mx..<(preview.width - mx) {
                let i = row + x
                let r = p0[i], g = p1[i], b = p2[i]
                guard r.isFinite && r > 0 && g.isFinite && g > 0 && b.isFinite && b > 0 else { continue }
                densities.append(SIMD3(-log10(r * invB0), -log10(g * invB1), -log10(b * invB2)))
            }
        }
        return densities.count >= 16 ? densities : nil
    }

    /// A diffuse white's exposure in stops over the film's mid-grey: a print is timed so the
    /// film's density there prints white.
    public static let diffuseWhiteStops: Float = log2(0.9 / 0.18)

    /// How far over a frame's mid-tones its highlights sit and still time the print, in stops:
    /// a diffuse white is two and a third stops over a mid-grey, and a backlit scene's sky
    /// another stop and more over its average. Real frames lit as a whole sit within it.
    public static let highlightSpan: Float = 4

    /// Where a frame's print is timed: its highlights, `highlight` stops over the film's
    /// mid-grey, which print as white, unless they sit far over its mid-tones, `midtone` stops
    /// over the mid-grey. A lamp, a window or the sun on water in a dark picture is a small
    /// part of it, and a print timed to hold it leaves everything else black; the print is then
    /// timed `highlightSpan` over the mid-tones, and no lighter than the film was exposed, a
    /// diffuse white printing as white, which keeps a night or a stage as dark as it was shot.
    /// Highlights under a diffuse white time the print as they are.
    public static func timedHighlight(_ highlight: Float, midtone: Float) -> Float {
        guard highlight > diffuseWhiteStops, midtone.isFinite else { return highlight }
        return min(highlight, max(diffuseWhiteStops, midtone + highlightSpan))
    }

    /// Times a frame's print white anchor under `mode` from its measured `highlight` and `midtone`
    /// stops over the film's mid-grey.
    public static func meteredHighlight(_ highlight: Float, midtone: Float?, mode: TimingMode) -> Float {
        switch mode {
        case .standard:
            return midtone.map { timedHighlight(highlight, midtone: $0) } ?? highlight
        case .highlights:
            return highlight
        case .night:
            let base = midtone.map { timedHighlight(highlight, midtone: $0) } ?? highlight
            return max(diffuseWhiteStops, base)
        case .fixed:
            return diffuseWhiteStops
        }
    }

    /// Threshold above which a sampled bare backlight channel is treated as sensor-clipped.
    public static let backlightClipThreshold: Float = 0.995

    /// Whether any channel in a sampled bare backlight RGB approaches or exceeds sensor saturation.
    public static func isClippedBacklight(_ sample: SIMD3<Float>) -> Bool {
        sample.x >= backlightClipThreshold || sample.y >= backlightClipThreshold
            || sample.z >= backlightClipThreshold
    }

    /// Converts a sample of the unobstructed `backlight` (linear Rec. 2020 scan RGB) into the
    /// equivalent clear unexposed film border for `stock` under `setup`, by multiplying the
    /// net backlight by the stock's broadband clear-film base+mask transmittance (`NegativeScanModel.clear`).
    public static func clearFilm(fromBacklight backlight: SIMD3<Float>, stock: FilmStock,
                                 setup: NegativeScanSetup,
                                 flare: SIMD3<Float> = .zero) -> SIMD3<Float> {
        let transmittance = NegativeScanModel(stock: stock, setup: setup).clear
        var border = SIMD3<Float>.zero
        for c in 0..<3 {
            let t = transmittance[c].isFinite ? min(max(transmittance[c], 1e-4), 1) : 1
            let net = max(backlight[c] - flare[c], 1e-6)
            border[c] = flare[c] + net * t
        }
        return border
    }

    /// Converts an unobstructed `backlight` sample into an equivalent clear C-41 orange-mask
    /// border for `PlainNegativeScan` (no film chosen).
    public static func plainClearFilm(fromBacklight backlight: SIMD3<Float>,
                                      setup: NegativeScanSetup,
                                      flare: SIMD3<Float> = .zero) -> SIMD3<Float> {
        let response = setup.response()
        let mask = PlainNegativeScan.mask
        var transmittance = SIMD3<Float>.zero
        for i in 0..<SpectralGrid.count {
            let t = pow(10, -mask[i])
            transmittance += t * SIMD3(response[0][i], response[1][i], response[2][i])
        }
        var border = SIMD3<Float>.zero
        for c in 0..<3 {
            let t = transmittance[c].isFinite ? min(max(transmittance[c], 1e-4), 1) : 1
            let net = max(backlight[c] - flare[c], 1e-6)
            border[c] = flare[c] + net * t
        }
        return border
    }

    /// What a roll's frames share: the colour of its clear film, the average its pictures
    /// come to, which stands for its neutral, and how steep its records read against each
    /// other. None of these changes along a roll, and one frame cannot tell any of them from
    /// its own picture: the film's, its development's and the scan's are one for the roll,
    /// where a frame's own densest end or tonal steps follow whatever it shows. The editor
    /// measures it over the roll's frames and keeps it with each frame's edit
    /// (web/src/negative-document.js `rollBalance` mirrors `init(measures:)`).
    public struct RollBalance: Codable, Equatable, Sendable {
        /// The densest end's red and blue over its green: the median over the frames whose
        /// densest ends can be read.
        public var colour: [Float]
        /// How many frames it was measured on.
        public var frames: Int
        /// The green of the frames' densest ends, their median, in the scan channel's density
        /// over the clear film. With `colour` it is the roll's neutral. Nil in a roll measured
        /// before it was kept.
        public var level: Float?
        /// How red and blue rise per unit of green across the frames' tonal steps
        /// (`tonalSlopes(border:preview:)`), the median over the frames that have enough. Nil
        /// with fewer than `contrastFrames` of them.
        public var slopes: [Float]?
        /// The roll's neutral in the scan channels' densities over the clear film: the median
        /// over the frames' averages (`average(border:preview:)`) of their green, with red and
        /// blue as far from it as the medians of theirs. A frame balanced on its roll is
        /// balanced on this. Nil in a roll measured before it was kept, which is balanced on
        /// the colour of its densest ends.
        public var average: [Float]?
        /// The clear film's red and blue over its green, linear scan RGB: the median over the
        /// frames' own clear film. A scan's exposure moves its clear film up and down and not
        /// its colour, and a frame that shows no unexposed film reads its own off its picture
        /// (`clearFilm(_:)`). Nil in a roll measured before it was kept.
        public var clear: [Float]?

        /// How many frames' tonal steps a roll's contrast takes: fewer leave it to one
        /// picture's colours.
        public static let contrastFrames = 6
        /// How far a frame's own clear film may be off its roll's colour, in density, and
        /// still take it: further is another film, or a scan under another light.
        public static let clearReach: Float = 0.15

        public init(colour: [Float], frames: Int, level: Float? = nil, slopes: [Float]? = nil,
                    average: [Float]? = nil, clear: [Float]? = nil) {
            self.colour = colour
            self.frames = frames
            self.level = level
            self.slopes = slopes
            self.average = average
            self.clear = clear
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            colour = try container.decode([Float].self, forKey: .colour)
            frames = try container.decode(Int.self, forKey: .frames)
            level = try container.decodeIfPresent(Float.self, forKey: .level)
            slopes = try container.decodeIfPresent([Float].self, forKey: .slopes)
            average = try container.decodeIfPresent([Float].self, forKey: .average)
            clear = try container.decodeIfPresent([Float].self, forKey: .clear)
            let pair = { (values: [Float]) in
                values.count == 2 && values.allSatisfy { $0.isFinite && $0 > 0 }
            }
            guard pair(colour), frames >= 2, level.map({ $0.isFinite && $0 > 0 }) ?? true,
                  slopes.map(pair) ?? true, clear.map(pair) ?? true,
                  average.map({ $0.count == 3 && $0.allSatisfy(\.isFinite) && $0[1] > 0 })
                      ?? true else {
                throw DecodingError.dataCorruptedError(
                    forKey: .colour, in: container, debugDescription: "Invalid roll balance.")
            }
        }

        /// What one frame gives its roll.
        public struct Measure: Equatable, Sendable {
            /// The frame's densest end (`denseEnd(border:preview:)`).
            public var denseEnd: SIMD3<Float>?
            /// The rises across its tonal steps (`tonalSlopes(border:preview:)`).
            public var slopes: SIMD2<Float>?
            /// Its mid-tones (`midtone(border:preview:)`), which its own print's timing takes;
            /// a roll takes nothing from them.
            public var midtone: SIMD3<Float>?
            /// Its average (`average(border:preview:)`).
            public var average: SIMD3<Float>?
            /// Its own clear film, linear scan RGB: as sampled on it, else as estimated from
            /// its scan, before any roll's colour.
            public var clear: SIMD3<Float>?
            /// The clear film its densities are over, where that is not its own: a frame
            /// measured again on a roll is read against the roll's colour of it.
            public var border: SIMD3<Float>?
            /// Compact area-averaged central-80% raw density grid for density-space slope & `Duv` solving.
            public var grid: DensityGrid?

            public init(denseEnd: SIMD3<Float>? = nil, slopes: SIMD2<Float>? = nil,
                        midtone: SIMD3<Float>? = nil, average: SIMD3<Float>? = nil,
                        clear: SIMD3<Float>? = nil, border: SIMD3<Float>? = nil,
                        grid: DensityGrid? = nil) {
                self.denseEnd = denseEnd
                self.slopes = slopes
                self.midtone = midtone
                self.average = average
                self.clear = clear
                self.border = border
                self.grid = grid
            }
        }

        /// The roll of the frames measured as `measures`. A frame filled by one colour moves a
        /// median little. Nil when fewer than two frames' densest ends can be read.
        public init?(measures: [Measure]) {
            let ends = measures.compactMap(\.denseEnd).filter { end in
                (0..<3).allSatisfy { end[$0].isFinite && end[$0] > 0.05 }
            }
            guard ends.count >= 2 else { return nil }
            let median = { (values: [Float]) -> Float in
                let sorted = values.sorted(), middle = sorted.count / 2
                return sorted.count % 2 == 1 ? sorted[middle]
                    : (sorted[middle - 1] + sorted[middle]) / 2
            }
            colour = [median(ends.map { $0.x / $0.y }), median(ends.map { $0.z / $0.y })]
            frames = ends.count
            level = median(ends.map(\.y))
            let stepped = measures.compactMap(\.slopes).filter { slope in
                (0..<2).allSatisfy { slope[$0].isFinite && slope[$0] > 0 }
            }
            slopes = stepped.count >= Self.contrastFrames
                ? [median(stepped.map(\.x)), median(stepped.map(\.y))] : nil
            let positive = { (light: SIMD3<Float>) in
                (0..<3).allSatisfy { light[$0].isFinite && light[$0] > 0 }
            }
            let films = measures.compactMap(\.clear).filter(positive)
            if films.count >= 2 {
                // Medians of the logarithms, so a frame twice too red counts as one half as red.
                clear = [pow(10, median(films.map { log10($0.x / $0.y) })),
                         pow(10, median(films.map { log10($0.z / $0.y) }))]
            }
            // Each frame's average over the clear film the roll gives it, whatever it was
            // measured over.
            let averages = measures.compactMap { measure -> SIMD3<Float>? in
                guard var average = measure.average,
                      (0..<3).allSatisfy({ average[$0].isFinite }), average.y > 0.05
                else { return nil }
                if let own = measure.clear, positive(own),
                   case let over = measure.border ?? own, positive(over) {
                    let film = clearFilm(own)
                    for c in 0..<3 { average[c] += log10(film[c] / over[c]) }
                }
                return average
            }
            if averages.count >= 2 {
                let green = median(averages.map(\.y))
                // Project each frame's average onto the roll's median green along measured tonal
                // slopes (defaulting to 1.0 when < contrastFrames measured slopes) so frames at
                // different exposures don't bias the roll's red/blue average when dR/dG != 1.
                let sR = slopes.map { min(max($0[0], 0.5), 1.8) } ?? 1
                let sB = slopes.map { min(max($0[1], 0.5), 1.8) } ?? 1
                average = [median(averages.map { $0.x + sR * (green - $0.y) }),
                           green,
                           median(averages.map { $0.z + sB * (green - $0.y) })]
            }
        }

        /// The roll's neutral in the scan channels' densities over the clear film: the average
        /// of its frames, or for a roll kept without one its densest ends' colour at their
        /// level, or at `green` where it kept no level either.
        func neutral(green: Float?) -> SIMD3<Float>? {
            if let average, average.count == 3, average[1] > 0.05 {
                return SIMD3(average[0], average[1], average[2])
            }
            guard let green = level ?? green, green.isFinite, green > 0.05 else { return nil }
            return SIMD3(colour[0] * green, green, colour[1] * green)
        }

        /// A frame's clear film on its roll: `own`, linear scan RGB as estimated from its scan,
        /// at its own green with red and blue in the roll's proportion to it. A frame that
        /// shows no unexposed film reads its clear film off the thinnest of its picture, close
        /// in level and off in colour, which then tints every tone of it; the roll's colour is
        /// the film's. `own` as it is for a roll kept without the colour, or one further from
        /// it than `clearReach`.
        public func clearFilm(_ own: SIMD3<Float>) -> SIMD3<Float> {
            guard let clear, clear.count == 2, own.y.isFinite, own.y > 0,
                  own.x.isFinite, own.x > 0, own.z.isFinite, own.z > 0,
                  abs(log10(own.x / own.y / clear[0])) <= Self.clearReach,
                  abs(log10(own.z / own.y / clear[1])) <= Self.clearReach
            else { return own }
            return SIMD3(clear[0] * own.y, own.y, clear[1] * own.y)
        }
    }

    /// A frame's densest end read on its roll's colour: its own green, which times its print,
    /// with red and blue in the roll's proportion to it. `dense` as it is without a roll, or one
    /// too thin to read. Mirrors web/src/negative-reading.js `rolledDenseEnd`.
    public static func denseEnd(_ dense: SIMD3<Float>?, roll: RollBalance?) -> SIMD3<Float>? {
        guard let dense, let roll, (0..<3).allSatisfy({ dense[$0].isFinite }), dense.y > 0.05
        else { return dense }
        return SIMD3(roll.colour[0] * dense.y, dense.y, roll.colour[1] * dense.y)
    }

    /// The balance of a frame whose densest end reads `dense` over the border, against `stock`,
    /// and its `correction` of the dyes' crosstalk, which keeps the densest end as it reads
    /// (`NegativeScanCrosstalk`). A frame too small or flat to read is unbalanced, its correction
    /// keeping equal densities.
    public static func balance(stock: FilmStock, denseEnd dense: SIMD3<Float>?,
                               correction: NegativeScanCrosstalk.Correction) -> Balance {
        let readable = dense.flatMap { d in (0..<3).allSatisfy({ d[$0].isFinite }) ? d : nil }
        let weights = correction.strength > 0
            ? NegativeScanCrosstalk.weights(for: stock, correction: correction, neutral: readable)
            : nil
        var measured = readable.map { Self.balance(stock: stock, denseEnd: $0, weights: weights) }
            ?? Balance.neutral
        measured.weights = weights
        return measured
    }

    /// The balance of a frame whose densest end reads `dense` over the border, against `stock`.
    public static func balance(stock: FilmStock, denseEnd dense: SIMD3<Float>) -> Balance {
        balance(stock: stock, denseEnd: dense, weights: nil)
    }

    private static func balance(stock: FilmStock, denseEnd raw: SIMD3<Float>,
                                weights: [SIMD3<Float>]?) -> Balance {
        guard (0..<3).allSatisfy({ raw[$0].isFinite }) else { return .neutral }
        let dense = weights.map { NegativeScanCrosstalk.apply($0, raw) } ?? raw
        guard dense[1] > 0.05 else { return .neutral }
        let exposure = stock.curves[1].logExposure(density: stock.curves[1].dMin + dense[1])
        var gains = SIMD3<Float>.one
        if !stock.isMonochrome {
            for record in [0, 2] where dense[record] > 0.05 {
                let expected = stock.curves[record].density(logExposure: exposure)
                    - stock.curves[record].dMin
                gains[record] = min(max(expected / dense[record], gainRange.lowerBound),
                                    gainRange.upperBound)
            }
        }
        return Balance(gains: gains, highlightStops: exposure / log10(2))
    }
}
