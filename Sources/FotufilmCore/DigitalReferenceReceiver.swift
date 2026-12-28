import Foundation

/// How a developed film's tone is placed on Digital Reference. On a negative — colour or
/// monochrome — all three share the film-base black: the darkest exposure a negative can
/// deliver, its own base, renders as display black. They differ in the curve above it and in
/// whether the frame's own highlights set white. On a transparent positive there is no print
/// stage and no curve to choose: the reference exposure is the slide itself, mid-grey at 18%
/// with the clear base above display white, and the other two normalise it to SDR the way a
/// slide scanner does — the base to white, or the frame's brightest content to white.
public enum DigitalReferenceStyle: String, CaseIterable, Sendable, Identifiable, Codable {
    /// A print made at a standard, calibrated exposure: mid-grey at a fixed density, one fixed
    /// receiver curve for every stock. Deterministic and batch-consistent; the stock's own contrast
    /// and the scene's colour survive as they are.
    case referenceExposure = "reference-exposure"
    /// The same fixed anchoring with a graded paper's characteristic curve: a straight line at
    /// grade-2 contrast that rolls into paper white through a soft shoulder and into paper black
    /// through a firm toe. A uniform highlight roll-off across stocks.
    case gradedPrint = "graded-print"
    /// Per-frame timing on the graded curve, the way a minilab scanner re-times each frame: the
    /// whole frame shifts until its brightest content sits at white, at the stock's own contrast,
    /// with white held two and a half to three and a half stops over the frame's median so a lamp
    /// clips and a dusk stays dusk. A normal or dense negative keeps its base black; a thin one's
    /// base lifts toward a soft dark grey. A colour negative's red and blue are re-timed half way
    /// toward a neutral frame. On a positive, the frame's brightest content sets white and
    /// nothing else moves.
    case autoLevels = "auto-levels"

    public static let `default`: DigitalReferenceStyle = .autoLevels

    public var id: String { rawValue }

    /// Affine receiver placement for hosts that prepare their own packed configurations.
    /// The scene measurement is in stops over mid-grey, after input exposure.
    public func receiverLevels(for stock: FilmStock, sceneHighlightStops: Float? = nil,
                               exposureEV: Float = 0) -> (scale: Float, shift: Float) {
        DigitalReferenceReceiver.levels(for: stock, style: self,
                                       sceneHighlightStops: sceneHighlightStops,
                                       exposureEV: exposureEV)
    }

    /// The read Auto Levels balances a colour negative's records on, at a scene exposure `stops`
    /// over mid-grey and the graded contrast it prints at, for hosts that tabulate it. Nil where
    /// Auto Levels leaves the stock's colour alone.
    public static func autoLevelsColourRead(for stock: FilmStock, stops: Float) -> Float? {
        autoLevelsColourRead(for: stock, channel: 1, stops: stops)
    }

    /// Per-record read Auto Levels balances a colour negative on, evaluating `channel`'s own
    /// characteristic curve (0 = red, 1 = green, 2 = blue) at `stops` over mid-grey.
    public static func autoLevelsColourRead(for stock: FilmStock, channel: Int,
                                            stops: Float) -> Float? {
        guard DigitalReferenceReceiver.metersColour(stock), (0..<3).contains(channel) else {
            return nil
        }
        return DigitalReferenceReceiver.gradedBaseRead / DigitalReferenceReceiver.baseRead(for: stock)
            * DigitalReferenceReceiver.read(for: stock, channel: channel, stops: stops)
    }

    /// Auto Levels' metering rule, for hosts that meter it on their own GPU as
    /// `FilmEngineInvocation.setToneBase` does on the CPU.
    public enum AutoLevelsRule {
        /// White's span over the scene's median and the most a frame is lifted, in stops.
        public static let whiteSpan = DigitalReferenceReceiver.retimeWhiteSpan
        public static let liftLimit = DigitalReferenceReceiver.retimeLiftLimit
        /// The print's white over the stop it prints mid-grey, and its black with detail under
        /// white, in stops of scene light.
        public static let printWhiteOverGrey = DigitalReferenceReceiver.printWhiteOverGrey
        public static let printRange = DigitalReferenceReceiver.printRange
        public static let shadowLiftShare = DigitalReferenceReceiver.shadowLiftShare
        /// The share of a colour negative's cast taken out, the largest cast read, and the floor a
        /// lit cell clears, in stops.
        public static let colourShare = DigitalReferenceReceiver.autoColourShare
        public static let colourReach = DigitalReferenceReceiver.autoColourReach
        public static let litFloorStops = ToneBaseMeasurement.litFloorStops

        /// Whether the rule places a stock's film exposure and moves its tone.
        public static func placesFilm(_ stock: FilmStock) -> Bool {
            DigitalReferenceReceiver.keysTone(stock)
        }

        /// Whether the rule balances a stock's records.
        public static func metersColour(_ stock: FilmStock) -> Bool {
            DigitalReferenceReceiver.metersColour(stock)
        }
    }

    public var name: String {
        switch self {
        case .referenceExposure: return "Reference Exposure"
        case .gradedPrint: return "Graded Print"
        case .autoLevels: return "Auto Levels"
        }
    }

    public var detail: String {
        switch self {
        case .referenceExposure:
            return "Fixed calibrated exposure; mid-grey and contrast never depend on the frame."
        case .gradedPrint:
            return "Fixed exposure through a graded paper curve with a soft highlight shoulder; "
                + "a positive's clear base sets white."
        case .autoLevels:
            return "Re-times each frame like a lab scan: its brightest content sets white."
        }
    }

    /// Whether the tone curve lives in the output table rather than the kernel's paper curve.
    var usesGradedCurve: Bool { self != .referenceExposure }
}

/// The three bands Digital Reference reads a colour negative's dyes through, each named by the
/// wavelength it peaks at. The default is the measured RA-4 paper's own bands; another peak slides
/// that band's measured shape along the spectrum, keeping its width.
public struct ReceiverBands: Hashable, Sendable, Codable {
    public var red: Float
    public var green: Float
    public var blue: Float

    public init(red: Float, green: Float, blue: Float) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// Where the measured paper bands peak on the spectral grid.
    public static let paper: ReceiverBands = {
        let peaks = SpectralGrid.paperSensitivity.map { band in
            SpectralGrid.wavelengths[band.indices.max { band[$0] < band[$1] } ?? 0]
        }
        return ReceiverBands(red: peaks[0], green: peaks[1], blue: peaks[2])
    }()

    /// The peaks each band can be placed at, in nanometres, so every band stays in its own part
    /// of the spectrum.
    public static let ranges: [ClosedRange<Float>] = [600...740, 500...600, 400...500]

    public subscript(band: Int) -> Float {
        get { band == 0 ? red : band == 1 ? green : blue }
        set {
            switch band {
            case 0: red = newValue
            case 1: green = newValue
            default: blue = newValue
            }
        }
    }

    /// Each peak held inside its range; a non-finite one keeps the paper's.
    public var clamped: ReceiverBands {
        var result = self
        for band in 0..<3 {
            let range = Self.ranges[band]
            result[band] = self[band].isFinite
                ? min(max(self[band], range.lowerBound), range.upperBound) : Self.paper[band]
        }
        return result
    }

    /// The bands on the spectral grid, each normalised under D65 as the paper's are.
    var sensitivity: [[Float]] {
        guard self != .paper else { return SpectralGrid.paperSensitivity }
        return SpectralGrid.normalizeSensitivities((0..<3).map { band in
            let measured = SpectralGrid.paperSensitivity[band]
            let shift = self[band] - Self.paper[band]
            return SpectralGrid.wavelengths.map { wavelength in
                // Read the measured band `shift` nanometres back; nothing past the grid.
                let position = (wavelength - shift - SpectralGrid.wavelengths[0]) / SpectralGrid.stepNM
                guard position >= 0, position <= Float(SpectralGrid.count - 1) else { return 0 }
                let low = min(Int(position), SpectralGrid.count - 2)
                let fraction = position - Float(low)
                return measured[low] * (1 - fraction) + measured[low + 1] * fraction
            }
        })
    }
}

/// Fixed spectral receiver for color negatives on Digital Reference. Equal-energy illumination
/// reads the developed image dyes through broad RA-4 sensitivity bands, or the `ReceiverBands`
/// an edit places instead. A common density matrix
/// separates their overlap against the public synthetic negative dye basis, then a common curve
/// delivers the records directly in Display P3. These are explicit modeling choices, not
/// measurements of a scanner or display. No capture-stock inverse is applied.
///
/// Only the stock's reference exposure is balanced. Its layer contrast, toe/shoulder differences,
/// and spectral dye interactions survive at other exposures and for chromatic subjects.
///
/// A monochrome negative reads its own neutral curve directly (`PrintPaper.readsLayersDirectly`)
/// and develops along its legacy paper curve; the styles' film-base black, graded curve and
/// levels apply to that read exactly as they do to the colour receiver's. A transparent positive
/// on the graded styles is read as its own transmittance and levelled in the same slots
/// (`PrintPaper.levelsPositive`).
enum DigitalReferenceReceiver {
    /// Independent receiver offsets after automatic levels, on Digital Reference. One relative
    /// unit is 0.30 log10 receiver-exposure units, not a calibrated scanner step or optical filter
    /// density. Lab Scan takes the same keys on its film's exposure (`LabScanTiming`).
    static func colourShift(_ cmy: SIMD3<Float>, stock: FilmStock,
                            paper: PrintPaper) -> SIMD3<Float> {
        guard paper == .screen, !stock.isReversal, !stock.isMonochrome,
              !stock.isReflectionPrint else { return .zero }
        return SIMD3((0..<3).map { channel in
            let value = cmy[channel]
            return value.isFinite ? min(max(value, -1), 1) * 0.30 : 0
        })
    }

    static let illuminant = SpectralGrid.equalEnergy

    /// The receiver's mid-grey density above base, `PrintPaper.screen.midDensity`.
    static let anchorDensity: Float = 0.744

    /// Common digital density scale for `.referenceExposure`, independent of the selected
    /// negative's legacy paper curve. Retains the previous still-film display range without
    /// fitting away stock differences.
    static let referenceCurve = CharacteristicCurve(
        dMin: 0.07, gamma: 2.60, toe: -0.52, toeWidth: 0.16,
        shoulder: 0.42, shoulderWidth: 0.14)

    /// A straight line for the graded styles, so the kernel hands the output table the receiver's
    /// relative log exposure and the graded curve is applied there. Its range covers 0.8 above the
    /// anchor (4.6 stops on a gamma-0.6 negative, past where the graded shoulder is white) and 0.9
    /// below it (past every stock's base once the levels have placed it).
    static let straightCurve = CharacteristicCurve(
        dMin: 0, gamma: 1, toe: -0.8, toeWidth: 0.01,
        shoulder: 0.9, shoulderWidth: 0.01)

    /// The least density above base that still tells the straight curve's exposure. The line ends
    /// in a corner there, and a density of zero reads back as an exposure far past it.
    static let straightCurveFoot: Float = 0.005

    /// A straight line for a levelled positive. The film table hands over the slide's own density
    /// above mid-grey, so the anchor sits at `anchorDensity` and the range runs from display
    /// white — a base brought to it, or content brightened past it — down 3.5 D, past every
    /// slide's maximum density once the levels have placed it.
    static let positiveCurve = CharacteristicCurve(
        dMin: 0, gamma: 1, toe: -anchorDensity, toeWidth: 0.01,
        shoulder: 3.5 - anchorDensity, shoulderWidth: 0.01)

    /// The curve `.referenceExposure` develops a record along: the receiver's own for a colour
    /// negative, the stock's legacy paper curve for monochrome, which every monochrome pack
    /// publishes with the same shape.
    static func referenceCurve(for stock: FilmStock) -> CharacteristicCurve {
        stock.isMonochrome ? stock.paperCurve : referenceCurve
    }

    static func curve(for style: DigitalReferenceStyle, stock: FilmStock) -> CharacteristicCurve {
        if stock.isReversal { return positiveCurve }
        return style.usesGradedCurve ? straightCurve : referenceCurve(for: stock)
    }

    // MARK: Film-base black

    /// Receiver log exposure, relative to the anchor, where `.referenceExposure` places the film
    /// base: 0.03 D short of the curve's asymptote, so black-point compensation carries it to zero.
    static func referenceBaseTarget(for stock: FilmStock) -> Float {
        let curve = referenceCurve(for: stock)
        let anchor = curve.logExposure(density: curve.dMin + anchorDensity)
        return curve.logExposure(density: curve.dMax - 0.03) - anchor
    }

    /// Smooth shadow-side stretch from mid-grey (`v = 0`) to film base (`v = base`): C2 at the
    /// anchor (`f'(0) = 1`, `f''(0) = 0`, eliminating the abrupt contrast jump across mid-grey),
    /// converging to `scale * base` at the film base so blacks land on target.
    static func stretchShadows(_ v: Float, base: Float, scale: Float) -> Float {
        guard v > 0, base > 0, scale != 1 else { return v }
        if scale <= 0.4 { return v * scale }
        let width = 0.28 * base
        let norm = 1 - exp(-(base / width) * (base / width))
        let ratio = v / width
        return v + (scale - 1) * v * (1 - exp(-ratio * ratio)) / norm
    }

    /// The stock's base-to-mid-grey distance on the green record, which is what the receiver reads
    /// for a neutral wedge: its unmix holds an equal-channel exposure exactly on the neutral axis.
    /// Monochrome is read on its neutral curve, the mean of its records, as `screenReading` does.
    static func baseRead(for stock: FilmStock) -> Float {
        guard !stock.isMonochrome else {
            let dMin = stock.curves.map(\.dMin).reduce(0, +) / 3
            return max(SpectralRuntime.neutralDensity(stock, 0) - dMin, 0.05)
        }
        let green = stock.curves[1]
        return max(green.density(logExposure: 0) - green.dMin, 0.05)
    }

    /// Receiver read at a scene exposure `stops` over mid-grey: denser negative, less light.
    static func read(for stock: FilmStock, stops: Float) -> Float {
        read(for: stock, channel: 1, stops: stops)
    }

    /// Per-record receiver read at a scene exposure `stops` over mid-grey: denser negative, less
    /// light. Evaluates `channel`'s own curve so records with different gammas or toes balance on
    /// their own response.
    static func read(for stock: FilmStock, channel: Int, stops: Float) -> Float {
        guard !stock.isMonochrome else {
            return SpectralRuntime.neutralDensity(stock, 0)
                - SpectralRuntime.neutralDensity(stock, stops * log10(2))
        }
        let record = stock.curves[channel]
        return record.density(logExposure: 0) - record.density(logExposure: stops * log10(2))
    }

    // MARK: Graded curve

    /// Normalised log value the graded curve's anchor sits at; the unit stretch runs from the
    /// frame's dense end (0) to its thin end (1), and 0.46 is where a typical negative's mid-grey
    /// falls on it.
    static let gradedAnchorVal: Float = 0.46
    /// The film base on the unit stretch. The shadow half anchors this to display black.
    static let gradedBaseVal: Float = 1.0
    /// Where the frame's brightest content is placed by `.autoLevels`: just inside the dense end,
    /// so the very peak goes to white and the content below it keeps the shoulder's separation.
    static let gradedWhiteVal: Float = 0.02
    /// Receiver log exposure per unit of the stretch: a typical negative's base-to-mid distance
    /// spans the 0.54 between the anchor and the thin end.
    static let gradedReadPerVal: Float = 0.73 / 0.54

    /// Read units the graded styles place the base and the frame white at.
    static var gradedBaseRead: Float { (gradedBaseVal - gradedAnchorVal) * gradedReadPerVal }
    static var gradedWhiteRead: Float { (gradedWhiteVal - gradedAnchorVal) * gradedReadPerVal }

    /// The calibrated graded curve's paper grade — the public entry points' default, spelled out
    /// there as the literal 2 — and the range a variable-contrast paper offers.
    static let referenceGrade: Float = 2
    static let gradeRange: ClosedRange<Float> = 0...5

    /// The graded curve's straight-line slope at a paper grade. ISO(R) log-exposure ranges run
    /// from about 160 at grade 0 to 52 at grade 5, an even 0.225 per grade in the log, and the
    /// slope is their reciprocal about the calibrated 2.894 at grade 2.
    static func gradedSlope(grade: Float) -> Float {
        let grade = min(max(grade, gradeRange.lowerBound), gradeRange.upperBound)
        return 2.894 * exp(0.225 * (grade - referenceGrade))
    }

    /// A graded paper's H&D curve, per channel, from the unit stretch to display-linear
    /// transmittance. A straight line of slope `k` through the pivot, a slight midtone S, a soft
    /// softplus shoulder into paper white and a firmer softplus toe into paper black at 2.3 D,
    /// then black-point compensation so that paper black is display black. The pivot is solved so
    /// the anchor prints 18% after compensation at every grade: the anchor's own point on the
    /// line, `vStar`, is held and the pivot moves with the slope.
    static func gradedTransmittance(val: Float, grade: Float = referenceGrade) -> Float {
        func softplus(_ x: Float) -> Float { x > 0 ? x + log1p(exp(-x)) : log1p(exp(x)) }
        let k = gradedSlope(grade: grade), vStar: Float = 0.6955
        let pivot = gradedAnchorVal - vStar / k
        let dMinEff: Float = 0.004, dMaxEff: Float = 2.295, aHl: Float = 3.0, aSh: Float = 6.0
        var v = k * (val - pivot)
        v += 0.05 * 0.6 * tanh((v - vStar) / 0.6)
        let v1 = dMinEff + softplus(aHl * (v - dMinEff)) / aHl
        let d = dMaxEff - softplus(aSh * (dMaxEff - v1)) / aSh
        let black = pow(10, -2.3) as Float
        return min(max((pow(10, -d) - black) / (1 - black), 0), 1)
    }

    /// `.gradedPrint`'s highlight roll-off, on the levelled read relative to mid-grey: the read
    /// past mid-grey `p`, weighed as luminance, is drawn in by `share · p² / (p + knee)`. It leaves
    /// mid-grey at full slope and eases to `1 - share` of it, so a bright sky or a white wall
    /// prints under paper white instead of on it. Every record moves alike, as if the print had
    /// more light there, which keeps the colour a per-record shoulder would wash out. Mid-grey and
    /// darker are untouched. `.autoLevels` meters the frame's white and takes none. Mirrored by
    /// `digitalGradedRollOff` in film-engine's output_media.slang.
    static let gradedRollOffShare: Float = 0.35, gradedRollOffKnee: Float = 0.5

    static func gradedRollOff(_ relative: SIMD3<Float>) -> SIMD3<Float> {
        let past = max(-PrintDetail.paperKey(relative), 0)
        return relative + gradedRollOffShare * past * past / (past + gradedRollOffKnee)
    }

    /// The read the graded styles' shadow half develops at a paper grade, from the levelled read
    /// `relative` under mid-grey. Its slope at mid-grey scales with the grade as the highlight
    /// line's does, so the two halves keep one contrast through grey, and it bends back onto the
    /// read where the shadow half reaches black, `black`, so the film base still prints black at
    /// every grade: a soft grade holds the shadows open and drops into black near the base, a hard
    /// one darkens them sooner and settles onto black. Grade 2 is the read unchanged.
    static func gradedShadowRead(_ relative: Float, black: Float, grade: Float) -> Float {
        let ratio = gradedSlope(grade: grade) / gradedSlope(grade: referenceGrade)
        guard ratio != 1 else { return relative }
        guard relative > 0 else { return ratio * relative }
        guard relative < black, black > 0 else { return relative }
        let u = relative / black
        return black * ratio * u / (1 + (ratio - 1) * u)
    }

    /// Where Shadow and Highlight Detail place the highlights on the graded styles, as densities
    /// above base on the straight kernel curve: the knee where the output shows a stop above the
    /// anchor's grey, and the white where it reaches the brightness a paper's white
    /// (`PrintDetail.whiteDensity` over its D-min) shows. On a paper both are read off the
    /// paper's own curve; here the curve is the graded one, at the edit's grade, applied in the
    /// output table, so they are solved on the output itself. A soft grade, and Graded Print's
    /// roll-off, never show a paper's white inside the curve's range; the white is then the
    /// brightest the curve shows, a hair above base (`straightCurveFoot`). Nil for a style or film
    /// that does not print through it.
    static func detailDensities(style: DigitalReferenceStyle, stock: FilmStock,
                                grade: Float) -> (knee: Float, white: Float)? {
        guard style.usesGradedCurve, !stock.isReversal, !stock.isReflectionPrint else { return nil }
        let weights = ColorScience.displayP3LuminanceWeights
        func luminance(_ density: Float) -> Float {
            let rgb = rgb(density: SIMD3(repeating: density), style: style, stock: stock,
                          grade: grade)
            return weights.0 * rgb.x + weights.1 * rgb.y + weights.2 * rgb.z
        }
        // Output falls as density rises; bisect between clear and the anchor.
        func density(showing target: Float) -> Float {
            var low: Float = 0, high = anchorDensity
            for _ in 0..<40 {
                let mid = (low + high) / 2
                if luminance(mid) > target { low = mid } else { high = mid }
            }
            return (low + high) / 2
        }
        let grey = luminance(anchorDensity)
        let knee = density(showing: min(grey * exp2(PrintDetail.highlightKneeStops), 0.99))
        let paperWhite = pow(10, -PrintDetail.whiteDensity) as Float
        let white = luminance(0) > paperWhite
            ? max(density(showing: paperWhite), straightCurveFoot) : straightCurveFoot
        guard knee.isFinite, white.isFinite, knee > white else { return nil }
        return (knee, white)
    }

    // MARK: Levels

    /// The affine the kernel applies to the receiver's relative log exposure for the graded
    /// styles, in the paper mid-point and contrast slots: `read' = scale * read + shift`. Both
    /// graded styles print at the stock's graded contrast, the scale that puts its film base on
    /// `gradedBaseRead`. `.gradedPrint` holds the anchor. `.autoLevels` re-times the frame the way
    /// a lab scanner does, shifting every record alike so the metered highlight lands on
    /// `gradedWhiteRead`; the base then falls wherever the frame's exposure puts it. With no
    /// measurement it takes the graded print's levels.
    ///
    /// A transparent positive has no curve to grade, only a gain: its levels are a shift alone,
    /// `positiveLevels`. An integral print is already a print and takes none.
    ///
    /// `sceneHighlightStops` is metered after the edit's `exposureEV`, as hosts supply it. The
    /// re-time takes the frame as the camera made it, before that exposure, so the edit's
    /// exposure still brightens or darkens the result rather than being timed back out.
    static func levels(for stock: FilmStock, style: DigitalReferenceStyle,
                       sceneHighlightStops: Float?,
                       exposureEV: Float = 0) -> (scale: Float, shift: Float) {
        guard style.usesGradedCurve, !stock.isReflectionPrint else { return (1, 0) }
        let sceneHighlightStops = sceneHighlightStops.map { $0 - exposureEV }
        if stock.isReversal {
            return (1, positiveShift(for: stock, style: style,
                                     sceneHighlightStops: sceneHighlightStops))
        }
        let base = baseRead(for: stock)
        switch style {
        case .referenceExposure:
            return (1, 0)
        case .gradedPrint:
            return (gradedBaseRead / base, 0)
        case .autoLevels:
            let scale = gradedBaseRead / base
            guard let measured = sceneHighlightStops, measured.isFinite else { return (scale, 0) }
            return (scale, retimeShift(for: stock, highlightStops: measured))
        }
    }

    /// The shift that lands a highlight `highlightStops` over mid-grey on the graded white, at
    /// the stock's graded contrast.
    static func retimeShift(for stock: FilmStock, highlightStops: Float) -> Float {
        let scale = gradedBaseRead / baseRead(for: stock)
        return gradedWhiteRead - scale * read(for: stock, stops: min(max(highlightStops, -12), 12))
    }

    /// The print's room in stops of scene light: its white, where `.autoLevels` re-times a frame's
    /// highlight (L* 95), sits `printWhiteOverGrey` over the stop it prints mid-grey, and its
    /// black with detail `printRange` under that white, where the shadow toe reaches L* 5 on a
    /// typical negative, about 3.3 stops under grey.
    static let printWhiteOverGrey: Float = 3
    static let printRange: Float = 6.3
    /// Stops over the frame's median `.autoLevels` places white at: the frame's own highlight
    /// (its 99.5th percentile), held inside this span. The median prints within half a stop of
    /// mid-grey: lighter on a frame whose highlights sit close to it, a fog or a white flower,
    /// which keeps its lightness without being stretched to white, and darker on one whose
    /// highlights reach far, which keeps its shadows deep.
    static let retimeWhiteSpan: ClosedRange<Float> = 2.5...3.5
    /// The most `.autoLevels` brightens a frame over the exposure it was taken at, in stops: a
    /// night, a stage or a candle-lit room the photographer exposed for its lights stays dark, as
    /// a scanner's auto-exposure leaves a frame it cannot lift without plainly getting it wrong.
    static let retimeLiftLimit: Float = 2.5

    /// The highlight `.autoLevels` re-times a frame on, from the whole-frame measurement, which
    /// `exposureEV`, the edit's exposure, already brightened.
    static func retimeHighlight(_ scene: AutoAdjustment.SceneStops, exposureEV: Float = 0) -> Float {
        let white = min(max(scene.bright, scene.median + retimeWhiteSpan.lowerBound),
                        scene.median + retimeWhiteSpan.upperBound)
        return max(white, exposureEV + printWhiteOverGrey - retimeLiftLimit)
    }

    /// The scene stop `.autoLevels` prints mid-grey, for the highlight it re-times on. The
    /// highlight hold and the shadow lift are keyed on it.
    static func toneKey(white: Float) -> Float { white - printWhiteOverGrey }

    /// The film exposure `.autoLevels` gives a negative over the one it was taken at, in stops:
    /// what puts the stop it prints mid-grey on the film's own mid-grey, more for an under-exposed
    /// frame and less for an over-exposed one, and the print is re-timed to take it back out. A negative keeps a highlight many stops over, but its shadows end a few
    /// stops under, on the base; placed so, every frame's dark end lies on the film as its bright
    /// end does, and the shadow toe reads it the same way. `exposureEV` is the edit's, which the
    /// meter's reading holds.
    static func filmBoost(for stock: FilmStock, white: Float, exposureEV: Float = 0) -> Float {
        guard keysTone(stock) else { return 0 }
        return exposureEV - toneKey(white: white)
    }

    /// Whether `.autoLevels` keys the tone controls on its print grey: a negative's, whose print
    /// it places.
    static func keysTone(_ stock: FilmStock) -> Bool { !stock.isReversal && !stock.isReflectionPrint }

    /// The scene-referred highlight hold and shadow lift, 0...1, `.autoLevels` gives a negative
    /// whose ends reach past the print from `white`, the highlight it re-times on. Each end is
    /// treated alike, its control pulling it in by the stops it reaches past and the print's grey
    /// keeping its place; the shadows by `shadowLiftShare` of them. None for an end that fits.
    /// How much of its overflow the shadow end is lifted by. A print gives its shadows a firmer
    /// landing than its highlights and keeps its blacks rich; lifted the whole way, deep shade
    /// flattens into grey.
    static let shadowLiftShare: Float = 0.75

    static func toneCompression(for stock: FilmStock, _ scene: AutoAdjustment.SceneStops,
                                white: Float) -> (hold: Float, lift: Float) {
        guard keysTone(stock) else { return (0, 0) }
        // The tone masks move a pixel `reach` stops from the key by 3 · amount · smoothstep(reach / 6).
        func amount(overflow: Float, room: Float) -> Float {
            guard overflow > 0 else { return 0 }
            let t = min((room + overflow) / 6, 1)
            return min(overflow / (3 * t * t * (3 - 2 * t)), 1)
        }
        return (amount(overflow: scene.bright - white, room: printWhiteOverGrey),
                shadowLiftShare * amount(overflow: white - printRange - scene.dark,
                                         room: printRange - printWhiteOverGrey))
    }

    /// The share of a frame's cast `.autoLevels` takes out of a colour negative, re-timing red
    /// and blue toward where the frame's lit median prints neutral. Half the way, as a lab
    /// scanner's automatic colour leaves part of a sunset or a lamp-lit room, and the stock its
    /// own palette.
    static let autoColourShare: Float = 0.5
    /// The largest cast it reads, in stops of scene light per record.
    static let autoColourReach: Float = 2

    /// The per-record shifts added to the levels' own. `channelMedians` is
    /// `ToneBaseMeasurement.channelMedians`, in stops over mid-grey metered like the highlight.
    static func autoColourShift(for stock: FilmStock, channelMedians: SIMD3<Float>?,
                                exposureEV: Float = 0) -> SIMD3<Float> {
        guard metersColour(stock), let medians = channelMedians,
              medians.x.isFinite, medians.y.isFinite, medians.z.isFinite else { return .zero }
        let green = medians.y - exposureEV
        func shift(_ channel: Int, _ median: Float) -> Float {
            let read = {
                DigitalReferenceStyle.autoLevelsColourRead(for: stock, channel: channel, stops: $0)
                    ?? 0
            }
            let cast = min(max(median - exposureEV - green, -autoColourReach), autoColourReach)
            return read(green) - read(green + cast)
        }
        return autoColourShare * SIMD3(shift(0, medians.x), 0, shift(2, medians.z))
    }

    /// Whether `.autoLevels` balances this stock's colour, and so meters each record.
    static func metersColour(_ stock: FilmStock) -> Bool {
        !stock.isReversal && !stock.isMonochrome && !stock.isReflectionPrint
    }

    // MARK: Positive levels

    /// How far past the clear base `.autoLevels` may brighten a positive, in log exposure: three
    /// stops, the most a scanner's auto-exposure lifts a thin slide before it is plainly wrong.
    static let positiveLiftLimit: Float = 0.9

    /// The density the kernel adds to a positive's read for the graded styles. The film table
    /// carries the slide's density above its 18% mid-grey, so a shift of `s` scales the whole
    /// frame by `10^-s`. `.gradedPrint` brings the clear base's brightest channel to display
    /// white; `.autoLevels` brings the frame's metered highlight there instead, never darker than
    /// the base-white print and never more than `positiveLiftLimit` brighter, falling back to it
    /// when no measurement is available.
    static func positiveShift(for stock: FilmStock, style: DigitalReferenceStyle,
                              sceneHighlightStops: Float?) -> Float {
        let read = SpectralRuntime.positiveScreenRead(for: stock)
        let baseWhite = -read.base
        switch style {
        case .referenceExposure:
            return 0
        case .gradedPrint:
            return baseWhite
        case .autoLevels:
            guard let measured = sceneHighlightStops, measured.isFinite else { return baseWhite }
            let stops = min(max(measured, 0.5), 12)
            let highlight = -read.luminance(stops: stops)
            return min(max(highlight, baseWhite - positiveLiftLimit), baseWhite)
        }
    }

    /// A levelled positive's display value from its kernel-curve density: the slide's own
    /// transmittance, mid-grey at 18%, with the curve's floor at display white.
    static func positiveRGB(density: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(pow(10, -density.x), pow(10, -density.y), pow(10, -density.z))
    }

    /// Canonical negative image-dye partition and representative mid-mask passband weighting used
    /// to calibrate `DensityUnmix` once per `ReceiverBands`. Real negative stocks span clear-base
    /// aerial film (`aerocolor2460`), light motion-picture masks (`vision250d`, `vision500t`), and
    /// fuller C-41 masks (`portra400`, `gold200`); a 0.30 D blue-over-red step balances nonlinear
    /// Beer-Lambert cross-band decoupling across both masked and unmasked stocks.
    static let referenceDyes: [[Float]] = SpectralGrid.dyes(family: .kodakNegative)

    static let referenceIlluminant: [Float] = zip(SpectralGrid.wavelengths, illuminant).map { wavelength, light in
        let maskDensity = 0.20 + 0.30 / (1 + exp((wavelength - 535) / 18))
        return light * pow(10, -maskDensity)
    }

    /// Nonlinear broadband transmittance unmix against the canonical negative reference dyes.
    /// Equal dye amounts sum to unity at every wavelength, so factoring out the mean log energy
    /// holds the neutral axis exact at any exposure while damped Gauss-Newton removes broadband
    /// Beer-Lambert cross-band compression on saturated colours. Characterized once per band set,
    /// independent of the selected stock, so inter-stock spectral differences stay intact.
    struct DensityUnmix: Sendable {
        private typealias Rows = (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)

        private let rows: Rows
        private let dye: [SIMD3<Float>]
        private let band: [SIMD3<Float>]

        private static let log2Of10: Float = 3.321928

        init(bands: ReceiverBands) {
            let dyes = DigitalReferenceReceiver.referenceDyes
            let light = DigitalReferenceReceiver.referenceIlluminant
            let sensitivity = bands.sensitivity
            var normalized = [SIMD3<Float>](repeating: .zero, count: SpectralGrid.count)
            var totals = SIMD3<Float>.zero
            for i in 0..<SpectralGrid.count {
                let weight = SIMD3(light[i] * sensitivity[0][i],
                                   light[i] * sensitivity[1][i],
                                   light[i] * sensitivity[2][i])
                normalized[i] = weight
                totals += weight
            }
            let scale = SIMD3(1 / max(totals.x, 1e-12),
                              1 / max(totals.y, 1e-12),
                              1 / max(totals.z, 1e-12))
            for i in 0..<SpectralGrid.count { normalized[i] *= scale }
            self.band = normalized
            let packedDye = (0..<SpectralGrid.count).map { SIMD3(dyes[0][$0], dyes[1][$0], dyes[2][$0]) }
            self.dye = packedDye
            let response: [SIMD3<Float>] = (0..<3).map { b in
                var r = SIMD3<Float>.zero
                for i in 0..<SpectralGrid.count {
                    r += normalized[i][b] * packedDye[i]
                }
                return r
            }
            func cross(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> {
                SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z,
                      a.x * b.y - a.y * b.x)
            }
            let a = cross(response[1], response[2])
            let b = cross(response[2], response[0])
            let c = cross(response[0], response[1])
            // Transpose the cofactors into inverse rows. Normalizing their sums cancels the
            // common determinant and holds an equal-channel exposure exactly on the neutral axis.
            let r0 = SIMD3(a.x, b.x, c.x)
            let r1 = SIMD3(a.y, b.y, c.y)
            let r2 = SIMD3(a.z, b.z, c.z)
            rows = (r0 / (r0.x + r0.y + r0.z),
                    r1 / (r1.x + r1.y + r1.z),
                    r2 / (r2.x + r2.y + r2.z))
        }

        private func linearRead(_ v: SIMD3<Float>) -> SIMD3<Float> {
            let (r0, r1, r2) = rows
            return SIMD3(r0.x * v.x + r0.y * v.y + r0.z * v.z,
                         r1.x * v.x + r1.y * v.y + r1.z * v.z,
                         r2.x * v.x + r2.y * v.y + r2.z * v.z)
        }

        private func logEnergy(_ u: SIMD3<Float>) -> (value: SIMD3<Float>, jacobian: Rows) {
            var sum = SIMD3<Float>.zero
            var m0 = SIMD3<Float>.zero
            var m1 = SIMD3<Float>.zero
            var m2 = SIMD3<Float>.zero
            let k = Self.log2Of10
            dye.withUnsafeBufferPointer { dyePtr in
                band.withUnsafeBufferPointer { bandPtr in
                    for i in 0..<dyePtr.count {
                        let d = dyePtr[i]
                        let t = exp2(-(u.x * d.x + u.y * d.y + u.z * d.z) * k)
                        let w = bandPtr[i] * t
                        sum += w
                        m0 += d * w.x
                        m1 += d * w.y
                        m2 += d * w.z
                    }
                }
            }
            let sx = max(sum.x, 1e-20), sy = max(sum.y, 1e-20), sz = max(sum.z, 1e-20)
            return (
                SIMD3(log10(sx), log10(sy), log10(sz)),
                (-m0 / sx, -m1 / sy, -m2 / sz)
            )
        }

        private func dot(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
            a.x * b.x + a.y * b.y + a.z * b.z
        }

        private func solve3(n00: Float, n01: Float, n02: Float,
                            n11: Float, n12: Float, n22: Float,
                            rhs: SIMD3<Float>) -> SIMD3<Float>? {
            guard n00 > 1e-10 else { return nil }
            let f10 = n01 / n00
            let f20 = n02 / n00
            let a11 = n11 - f10 * n01
            let a12 = n12 - f10 * n02
            let b1 = rhs.y - f10 * rhs.x
            guard a11 > 1e-10 else { return nil }
            let f21 = a12 / a11
            let a22 = n22 - f20 * n02 - f21 * a12
            guard a22 > 1e-10 else { return nil }
            let z = (rhs.z - f20 * rhs.x - f21 * b1) / a22
            let y = (b1 - a12 * z) / a11
            let x = (rhs.x - n01 * y - n02 * z) / n00
            return SIMD3(x, y, z)
        }

        func read(_ relativeLogEnergy: SIMD3<Float>) -> SIMD3<Float> {
            guard relativeLogEnergy.x.isFinite, relativeLogEnergy.y.isFinite,
                  relativeLogEnergy.z.isFinite else {
                return linearRead(relativeLogEnergy)
            }
            let level = (relativeLogEnergy.x + relativeLogEnergy.y + relativeLogEnergy.z) / 3
            let chroma = relativeLogEnergy - SIMD3(repeating: level)
            if max(abs(chroma.x), max(abs(chroma.y), abs(chroma.z))) < 1e-6 {
                return relativeLogEnergy
            }
            func clampChroma(_ v: SIMD3<Float>) -> SIMD3<Float> {
                SIMD3(min(max(v.x, -6), 6), min(max(v.y, -6), 6), min(max(v.z, -6), 6))
            }
            var u = clampChroma(-linearRead(chroma))
            var (measured, jacobian) = logEnergy(u)
            for _ in 0..<8 {
                let f = measured - chroma
                if max(abs(f.x), max(abs(f.y), abs(f.z))) < 2e-7 { break }
                let (j0, j1, j2) = jacobian
                let reg: Float = 1e-7
                let c0 = SIMD3(j0.x, j1.x, j2.x)
                let c1 = SIMD3(j0.y, j1.y, j2.y)
                let c2 = SIMD3(j0.z, j1.z, j2.z)
                let rhs = -SIMD3(dot(c0, f), dot(c1, f), dot(c2, f))
                guard let step = solve3(
                    n00: dot(c0, c0) + reg, n01: dot(c0, c1), n02: dot(c0, c2),
                    n11: dot(c1, c1) + reg, n12: dot(c1, c2), n22: dot(c2, c2) + reg,
                    rhs: rhs) else { break }
                if max(abs(step.x), max(abs(step.y), abs(step.z))) < 2e-7 { break }
                let err = dot(f, f)
                var scale: Float = 1
                var accepted = false
                for _ in 0..<6 {
                    let candidate = clampChroma(u + scale * step)
                    let (nextVal, nextJac) = logEnergy(candidate)
                    let next = nextVal - chroma
                    if dot(next, next) < err {
                        u = candidate
                        measured = nextVal
                        jacobian = nextJac
                        accepted = true
                        break
                    }
                    scale *= 0.5
                }
                if !accepted { break }
            }
            return SIMD3(repeating: level) - u
        }
    }

    private static let paperUnmix = DensityUnmix(bands: .paper)

    static func unmix(_ bands: ReceiverBands) -> DensityUnmix {
        bands == .paper ? paperUnmix : DensityUnmix(bands: bands)
    }

    /// The log exposure the screen conversion's exposure adds to every read, in the paper
    /// mid-point slots, for a change of `stops` in what mid-grey displays at. A positive's
    /// levelled density is its own, so a stop is a stop. A negative's read is calibrated by a
    /// one-stop step around mid-grey on the active curve and scaled linearly in `stops`, so large
    /// lifts (e.g. re-timing an underexposed negative by +2 to +3 stops) roll naturally into the
    /// highlight shoulder instead of chasing an unreachable target past paper white. Graded Print
    /// is calibrated without its highlight roll-off, which would lift the shadows further to make
    /// up for the light held back above mid-grey. Lighter is less density.
    static func exposureShift(stops: Float, stock: FilmStock, style: DigitalReferenceStyle,
                              grade: Float) -> Float {
        guard stops != 0 else { return 0 }
        if stock.isReversal { return -stops * log10(2) }
        let curve = curve(for: style, stock: stock)
        let xMid = curve.logExposure(density: curve.dMin + anchorDensity)
        // Mid-grey's green output at a read shift, exactly as the kernel and output table place it.
        func output(_ shift: Float) -> Float {
            let density = curve.density(logExposure: xMid + shift) - curve.dMin
            return rgb(density: SIMD3(repeating: density), style: style, stock: stock,
                       grade: grade, rollsOff: false).y
        }
        func solve(target: Float) -> Float {
            // Output falls as the read rises; bisect the read for the target.
            var low: Float = -3, high: Float = 3
            for _ in 0..<40 {
                let mid = (low + high) / 2
                if output(mid) > target { low = mid } else { high = mid }
            }
            return (low + high) / 2
        }
        let midGrey = output(0)
        // Calibrate one stop in the requested direction where the curve is strictly interior,
        // then scale linearly so multi-stop lifts/pulls stay proportional and never collapse.
        let perStop = stops > 0 ? solve(target: midGrey * 2) : -solve(target: midGrey * 0.5)
        return stops * perStop
    }

    /// Pre-curve `screenCMY` filtration that shifts mid-grey chromaticity by `balance`
    /// (`1 / whiteBalance.gains`) on Digital Reference, leaving highlights to roll off smoothly
    /// through the receiver shoulder and keeping shadow blacks untinted.
    static func cmy(forWhiteBalanceGains balance: SIMD3<Float>, stock: FilmStock,
                    style: DigitalReferenceStyle, grade: Float) -> SIMD3<Float> {
        guard !stock.isMonochrome, !stock.isReversal, !stock.isReflectionPrint,
              balance != .one else { return .zero }
        let w = ColorScience.displayP3LuminanceWeights
        let luma = max(w.0 * balance.x + w.1 * balance.y + w.2 * balance.z, 1e-6)
        let chromatic = balance / luma
        let curve = curve(for: style, stock: stock)
        let xMid = curve.logExposure(density: curve.dMin + anchorDensity)
        let baseDensity = curve.density(logExposure: xMid) - curve.dMin
        let baseRGB = rgb(density: SIMD3(repeating: baseDensity), style: style, stock: stock,
                          grade: grade, rollsOff: false)
        return SIMD3((0..<3).map { channel in
            let target = baseRGB[channel] * chromatic[channel]
            func output(_ shift: Float) -> Float {
                var densities = SIMD3<Float>(repeating: baseDensity)
                densities[channel] = curve.density(logExposure: xMid + shift) - curve.dMin
                return rgb(density: densities, style: style, stock: stock, grade: grade,
                           rollsOff: false)[channel]
            }
            var low: Float = -0.30, high: Float = 0.30
            if target >= output(low) { return -1 }
            if target <= output(high) { return 1 }
            for _ in 0..<32 {
                let mid = (low + high) / 2
                if output(mid) > target { low = mid } else { high = mid }
            }
            return min(max(((low + high) / 2) / 0.30, -1), 1)
        })
    }

    /// Digital output has display primaries, not a second set of photographic paper dyes.
    /// `density` is each record's kernel-curve density above base. For `.referenceExposure` that
    /// is the reference curve's own density, carried to display black by black-point compensation
    /// of the curve's floor. For the graded styles the kernel curve is straight, so the density is
    /// the anchor plus the levelled relative log exposure, and the graded curve is applied here.
    /// A positive's density is its own, levelled, and is simply transmitted.
    /// `rollsOff: false` leaves out `gradedRollOff`, for solvers that need each record's output to
    /// depend on its own density alone.
    static func rgb(density: SIMD3<Float>, style: DigitalReferenceStyle,
                    stock: FilmStock, grade: Float = referenceGrade,
                    rollsOff: Bool = true) -> SIMD3<Float> {
        if stock.isReversal { return positiveRGB(density: density) }
        let referenceCurve = referenceCurve(for: stock)
        if style.usesGradedCurve {
            let read = density - anchorDensity
            let relative = rollsOff && style == .gradedPrint ? gradedRollOff(read) : read
            let val = relative / gradedReadPerVal + gradedAnchorVal
            let baseTarget = referenceBaseTarget(for: stock)
            let anchor = referenceCurve.logExposure(density: referenceCurve.dMin + anchorDensity)
            let floor = pow(10, -(referenceCurve.dMax - referenceCurve.dMin)) as Float
            func mixed(_ relative: Float, _ value: Float) -> Float {
                let highlight = gradedTransmittance(val: value, grade: grade)
                let graded = gradedShadowRead(relative, black: gradedBaseRead, grade: grade)
                let shadowRead = stretchShadows(graded, base: gradedBaseRead,
                                                scale: baseTarget / gradedBaseRead)
                let shadowDensity = referenceCurve.density(logExposure: anchor + shadowRead)
                    - referenceCurve.dMin
                let shadow = max((pow(10, -shadowDensity) - floor) / (1 - floor), 0)
                // C1 blend through mid-grey: the graded highlight shoulder over film-base blacks.
                let t = min(max((relative + 0.04) / 0.08, 0), 1)
                let blend = t * t * (3 - 2 * t)
                return highlight * (1 - blend) + shadow * blend
            }
            // Auto Levels' shadows fall along its log toe instead of the stretched reference
            // curve, joined to the graded highlights through mid-grey the same way. Both shadow
            // halves take the paper grade through `gradedShadowRead`.
            if style == .autoLevels {
                let toe = ScreenShadowToe.shared(for: stock)
                func logged(_ relative: Float, _ value: Float) -> Float {
                    let highlight = gradedTransmittance(val: value, grade: grade)
                    let shadow = toe.transmittance(relative: gradedShadowRead(
                        relative, black: toe.blackRead, grade: grade))
                    let t = min(max((relative + 0.04) / 0.08, 0), 1)
                    let blend = t * t * (3 - 2 * t)
                    return highlight * (1 - blend) + shadow * blend
                }
                return SIMD3(logged(relative.x, val.x), logged(relative.y, val.y),
                             logged(relative.z, val.z))
            }
            return SIMD3(mixed(relative.x, val.x), mixed(relative.y, val.y),
                         mixed(relative.z, val.z))
        }
        // Carry film-base shadows to display black after screen exposure and CMY filtration,
        // leaving re-timed underexposed midtones unstretched and highlights untouched.
        let range = referenceCurve.dMax - referenceCurve.dMin
        let floor = pow(10, -range) as Float
        let anchor = referenceCurve.logExposure(density: referenceCurve.dMin + anchorDensity)
        let base = baseRead(for: stock)
        let scale = referenceBaseTarget(for: stock) / base
        func referenceChannel(_ netDensity: Float) -> Float {
            var d = netDensity
            if d > anchorDensity, scale != 1 {
                if d >= range - 1e-5 { return 0 }
                let relative = referenceCurve.logExposure(density: referenceCurve.dMin + d) - anchor
                let stretched = stretchShadows(relative, base: base, scale: scale)
                d = referenceCurve.density(logExposure: anchor + stretched) - referenceCurve.dMin
            }
            return max((pow(10, -d) - floor) / (1 - floor), 0)
        }
        return SIMD3(referenceChannel(density.x), referenceChannel(density.y),
                     referenceChannel(density.z))
    }
}

/// Auto Levels' shadow half on the screen: a log curve in the stops of scene light under
/// mid-grey. Each stop down gives up a little less lightness than the one above it, so the
/// shadows keep their separation all the way down to where the negative stops recording, rather
/// than meeting black a few stops under grey, and black stays black. The output table is indexed
/// by the levelled read, so the toe reads it back through the stock's own curve, where every
/// screen negative is placed with its print grey on the film's grey, undoing the negative's toe
/// before laying its own.
struct ScreenShadowToe {
    /// The toe's slope at mid-grey, in L* per stop.
    static let greySlope: Float = 30
    /// The share of its base read past which a negative records no more shadow: the log curve
    /// would reach black there.
    static let recordedShare: Float = 0.9
    /// The lightness under which the toe finishes on the film's read instead of its stops,
    /// falling to black at the film base. The film packs its last stops into a sliver of read,
    /// so finished on stops the curve would reach black inside one cell of the print table and
    /// leave a corner there, a record clipping while the others carry on.
    static let finishLightness: Float = 6
    /// The share of its base read where the finish reaches black: a cell of the print table
    /// short of the base, so the base itself prints black.
    static let blackShare: Float = 0.92

    private static let stride: Float = 0.02
    private static let lowest: Float = -16
    /// The levelled read at each film stop from `lowest` up, which falls as the stops rise.
    private let reads: [Float]
    /// The film stop the print takes for mid-grey, where the levelled read is zero.
    private let anchorStops: Float
    /// Stops under mid-grey where the log curve would reach black, its width, and the L* it
    /// starts from.
    private let depth: Float
    private let width: Float
    private let grey: Float
    /// The finish: the levelled reads where it starts and where it reaches black, and the power
    /// it falls with, which matches the log curve's slope where they meet.
    private let finishRead: Float
    let blackRead: Float
    private let finishPower: Float

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache = BoundedCache<UInt64, ScreenShadowToe>(limit: 16)

    static func shared(for stock: FilmStock) -> ScreenShadowToe {
        let key = SpectralRuntime.cacheIdentifier(for: stock, paper: .screen)
        lock.lock()
        if let found = cache.value(for: key) {
            lock.unlock()
            return found
        }
        lock.unlock()
        let toe = ScreenShadowToe(stock: stock)
        lock.lock()
        cache.insert(toe, for: key)
        lock.unlock()
        return toe
    }

    private init(stock: FilmStock) {
        let base = DigitalReferenceReceiver.baseRead(for: stock)
        let scale = DigitalReferenceReceiver.gradedBaseRead / base
        let shift = DigitalReferenceReceiver.retimeShift(
            for: stock, highlightStops: DigitalReferenceReceiver.printWhiteOverGrey)
        let count = Int((6 - Self.lowest) / Self.stride) + 1
        let reads = (0..<count).map {
            scale * DigitalReferenceReceiver.read(for: stock,
                                                  stops: Self.lowest + Float($0) * Self.stride)
                + shift
        }
        self.reads = reads
        anchorStops = Self.stops(relative: 0, in: reads)
        depth = anchorStops - Self.stops(relative: scale * Self.recordedShare * base + shift,
                                         in: reads)
        let y = DigitalReferenceReceiver.gradedTransmittance(
            val: DigitalReferenceReceiver.gradedAnchorVal)
        let grey = 116 * cbrt(y) - 16
        // The width that gives the toe `greySlope` at mid-grey.
        var low: Float = 1e-3, high: Float = 20
        for _ in 0..<60 {
            let mid = (low + high) / 2
            if grey / (mid * log(1 + depth / mid)) > Self.greySlope { low = mid } else { high = mid }
        }
        let width = (low + high) / 2
        self.width = width
        self.grey = grey
        let span = log(1 + depth / width)
        let under = width * (exp((1 - Self.finishLightness / grey) * span) - 1)
        let stop = anchorStops - under
        func read(_ stop: Float) -> Float {
            let position = (stop - Self.lowest) / Self.stride
            let index = min(max(Int(position), 0), reads.count - 2)
            return reads[index] + (position - Float(index)) * (reads[index + 1] - reads[index])
        }
        finishRead = read(stop)
        blackRead = scale * Self.blackShare * base + shift
        let lightnessPerStop = grey / ((width + under) * span)
        let readPerStop = (read(stop - 0.01) - read(stop + 0.01)) / 0.02
        finishPower = max(lightnessPerStop / readPerStop * (blackRead - finishRead)
                            / Self.finishLightness, 1)
    }

    /// The film stop whose levelled read is `relative`, held at the ends of the table.
    private static func stops(relative: Float, in reads: [Float]) -> Float {
        guard relative < reads[0] else { return lowest }
        guard relative > reads[reads.count - 1] else {
            return lowest + Float(reads.count - 1) * stride
        }
        var low = 0, high = reads.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if reads[mid] > relative { low = mid } else { high = mid }
        }
        let span = reads[low] - reads[high]
        let fraction = span > 0 ? (reads[low] - relative) / span : 0
        return lowest + (Float(low) + fraction) * stride
    }

    /// Display-linear output for a levelled read on the shadow side of mid-grey.
    func transmittance(relative: Float) -> Float {
        let lightness: Float
        if relative >= finishRead {
            let toBlack = max(blackRead - relative, 0) / max(blackRead - finishRead, 1e-6)
            lightness = Self.finishLightness * pow(min(toBlack, 1), finishPower)
        } else {
            let under = max(anchorStops - Self.stops(relative: relative, in: reads), 0)
            lightness = grey * (1 - log(1 + under / width) / log(1 + depth / width))
        }
        return lightness > 8 ? pow((lightness + 16) / 116, 3) : lightness / (24389 / 27)
    }
}
