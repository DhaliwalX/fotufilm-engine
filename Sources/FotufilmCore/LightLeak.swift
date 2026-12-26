import Foundation

/// Light reaching the film by a path other than the lens.
///
/// The leak is exposure, not an overlay: it adds to each record's exposure before development, so
/// the film's own curves decide what it looks like. A faint leak lifts the toe; a strong one runs
/// a record into its shoulder while the others are still climbing.
///
/// What sets its colour and shape:
///
/// - **The light is the light around the camera**: the scene illuminant integrated against the
///   stock's spectral sensitivities, as a white diffuser would be. It never passes the lens, so
///   filters, metering and the exposure control do not reach it.
/// - **The face it lands on.** From the back it crosses the support and the antihalation layer
///   and meets the stack from below, red-sensitive layer first. That is the path the base's
///   halation return travels twice, so each record's optical depth is solved from the stock's
///   return ratio through Judd's diffuse-reflection integral (`opticalDepth(forReturn:index:)`).
///   From the front it meets the emulsion as the image does.
/// - **The angle it arrives at.** Each ray loses its Fresnel reflection at the surface it enters,
///   and from the back its path through the absorbing layers lengthens as 1/cos of the refracted
///   angle, so grazing light is dimmer and — the green record's path being the denser — redder.
/// - **Where it gets in.** A camera gap is a slit by a frame edge, standing off the film plane,
///   integrated point by point with every ray's angle. Cassette lips expose the roll where it
///   passes the lips: a stripe across the film on the outer turn and again, weaker, on each turn
///   beneath it, at the decreasing circumference of the wound roll (Kodak O-3, lip fog).
/// - **The film's packaging** (`Packaging`, from the format): an integral pack's opaque back
///   admits nothing from behind; roll film's backing paper admits it only past the paper at the
///   film edges; only a 135 cassette has lips.
///
/// The host resolves the stock, the light and the frame into `MetalParameters`; a GPU stage then
/// evaluates the field exactly at every pixel. In this package that stage is Vogel's exposure
/// stage (`film-engine/shaders/UpstreamExpose.slang`), which takes the block as `ff_light_leak_t`.
/// `exposure(x:y:in:...)` is the same field on the CPU, the reference the stage is tested against.
public struct LightLeak: Codable, Sendable, Equatable {
    /// Where the light gets in.
    public enum Source: String, Codable, Sendable, CaseIterable {
        /// A gap behind the film: door seals, the hinge, the pressure-plate side.
        case cameraBack
        /// A gap in front of the film: a lens mount, a pinholed bellows, the mirror box.
        case cameraFront
        /// The felt lips of a 135 cassette, before the film was loaded.
        case cassetteLips
    }

    /// Light at the film surface where the leak is brightest — the frame edge in front of the
    /// gap, or the centre of the outer turn's lip stripe — in stops over the light a white
    /// diffuser receives at the metered exposure. Metered mid-grey is 0.18 of that light, so 0 EV
    /// is log2(1 / 0.18) ≈ 2.47 stops over metered mid-grey before the film's own losses
    /// (the Fresnel and absorption terms below). `nil` is a light-tight camera.
    public var exposureEV: Float?
    public var source: Source
    /// The gap's place, as a fraction of the frame's perimeter walked clockwise from the top-left
    /// corner.
    public var position: Float
    /// Length of the gap along the frame edge, in millimetres on the film.
    public var openingMM: Float
    /// How far the gap stands off the film, in millimetres: near throws a hard band, far a soft
    /// glow reaching deeper. For the lips, how far the light spreads from the lip channel.
    public var distanceMM: Float
    /// Which frame of the roll this picture is, counted from frame 1. Read by the cassette lips.
    public var frame: Int

    public init(exposureEV: Float? = nil, source: Source = .cameraBack, position: Float = 0.1,
                openingMM: Float = 8, distanceMM: Float = 3, frame: Int = 1) {
        self.exposureEV = exposureEV
        self.source = source
        self.position = position
        self.openingMM = openingMM
        self.distanceMM = distanceMM
        self.frame = frame
    }

    public static let openingRange: ClosedRange<Float> = 1...36
    public static let distanceRange: ClosedRange<Float> = 1...20
    public static let frameRange: ClosedRange<Int> = 1...36
    /// The stops the editor's track reaches: enough to burn every record of the densest stock
    /// through its shoulder.
    public static let maximumEV: Float = 8

    /// How the film is held, which decides what a leak can reach.
    public enum Packaging: Sendable, Equatable {
        case cassette135, backingPaperRoll, motionPictureRoll, integral, sheet

        public init(format: FilmFormat) {
            switch FilmFormat.presets.first(where: { $0.format == format })?.id {
            case "35mm": self = .cassette135
            case "120": self = .backingPaperRoll
            case "8mm", "super8", "16mm", "standard16", "academy35", "super35", "65mm": self = .motionPictureRoll
            case "instaxmini", "instaxsquare", "instaxwide": self = .integral
            default: self = .sheet
            }
        }
    }

    // MARK: - Optics

    /// Refractive index of the gelatin a front leak enters. Evans, Hanson and Brewer work the
    /// emulsion's internal reflection at 1.53 (Principles of Color Photography, p. 360).
    static let gelatinIndex: Float = 1.53

    /// Unpolarised Fresnel reflectance for light meeting an interface from index `n1` into `n2`
    /// at incidence cosine `cosIncidence`; 1 past the critical angle.
    static func fresnelReflectance(cosIncidence: Float, from n1: Float, to n2: Float) -> Float {
        let ci = min(max(cosIncidence, 0), 1)
        let st2 = (n1 / n2) * (n1 / n2) * (1 - ci * ci)
        guard st2 < 1 else { return 1 }
        let ct = (1 - st2).squareRoot()
        let rs = (n1 * ci - n2 * ct) / (n1 * ci + n2 * ct)
        let rp = (n1 * ct - n2 * ci) / (n1 * ct + n2 * ci)
        return (rs * rs + rp * rp) / 2
    }

    /// Judd's integral with absorption: the share of light scattered evenly (cosine-weighted)
    /// into the support that its rear surface sends back to a record whose path to that surface
    /// has natural-log optical depth `opticalDepth` at normal incidence. At depth 0 it is Judd's
    /// diffuse internal reflectance (Evans et al., Fig. 9·23): about 0.6 for a support of 1.5.
    public static func diffuseReturn(opticalDepth: Float, index: Float) -> Float {
        let samples = 512
        let step = Float.pi / 2 / Float(samples)
        var sum: Float = 0
        for i in 0..<samples {
            let theta = (Float(i) + 0.5) * step
            let c = cos(theta)
            sum += fresnelReflectance(cosIncidence: c, from: index, to: 1)
                * exp(-2 * opticalDepth / c) * 2 * sin(theta) * c
        }
        return sum * step
    }

    /// The optical depth whose diffuse return is `ratio`: 0 when the ratio reaches the clear
    /// support's own return, infinite when nothing returns.
    public static func opticalDepth(forReturn ratio: Float, index: Float) -> Float {
        guard ratio > 0 else { return .infinity }
        guard ratio < diffuseReturn(opticalDepth: 0, index: index) else { return 0 }
        var low: Float = 0, high: Float = 1
        while diffuseReturn(opticalDepth: high, index: index) > ratio && high < 64 { high *= 2 }
        for _ in 0..<40 {
            let middle = (low + high) / 2
            if diffuseReturn(opticalDepth: middle, index: index) > ratio { low = middle } else { high = middle }
        }
        return (low + high) / 2
    }

    /// Each record's optical depth from the back of the film, R, G, B: the antihalation layer,
    /// the support and the layers below the record, solved from the halation return the engine
    /// renders for this stock. The records are taken as optically thin.
    public static func backOpticalDepths(stock: FilmStock, base: FilmBase) -> [Float] {
        (0..<3).map { record in
            opticalDepth(forReturn: record < stock.halationStrength.count
                            ? stock.halationStrength[record] : 0,
                         index: base.refractiveIndex)
        }
    }

    /// Share of back-leak light arriving at incidence cosine `cosIncidence` that reaches a record
    /// of optical depth `depth`: what the rear surface admits, then the path lengthened by the
    /// refracted angle.
    static func backReach(cosIncidence: Float, depth: Float, index: Float) -> Float {
        guard depth.isFinite else { return 0 }
        let ci = min(max(cosIncidence, 0), 1)
        let admitted = 1 - fresnelReflectance(cosIncidence: ci, from: 1, to: index)
        let refracted = (1 - (1 - ci * ci) / (index * index)).squareRoot()
        return admitted * exp(-depth / refracted)
    }

    /// Share of front-leak light at incidence cosine `cosIncidence` that the emulsion admits,
    /// relative to the image light, which arrives near normal and is already in the calibration.
    static func frontReach(cosIncidence: Float) -> Float {
        (1 - fresnelReflectance(cosIncidence: cosIncidence, from: 1, to: gelatinIndex))
            / (1 - fresnelReflectance(cosIncidence: 1, from: 1, to: gelatinIndex))
    }

    // MARK: - Geometry

    /// Gauss–Legendre nodes and weights on [-1, 1], 16 points: exact for the bare slit, whose
    /// integrand is cos φ, to single precision, and smooth enough in angle for the attenuated one.
    private static let legendre: [(x: Float, w: Float)] = {
        let n = 16
        return (1...n).map { i -> (x: Float, w: Float) in
            var x = cos(Double.pi * (Double(i) - 0.25) / (Double(n) + 0.5))
            var derivative = 0.0
            for _ in 0..<32 {
                var p0 = 1.0, p1 = x
                for k in 2...n {
                    let p2 = ((2 * Double(k) - 1) * x * p1 - (Double(k) - 1) * p0) / Double(k)
                    p0 = p1; p1 = p2
                }
                derivative = Double(n) * (x * p1 - p0) / (x * x - 1)
                x -= p1 / derivative
            }
            return (Float(x), Float(2 / ((1 - x * x) * derivative * derivative)))
        }
    }()

    /// Irradiance of an isotropic slit at `distance` off the film, `depth` in from the edge it
    /// stands by and `lateral` along it from its centre, with each ray weighted by `reach` of its
    /// incidence cosine; relative to the bare irradiance at the edge in front of the slit's
    /// centre. Substituting u = ρ tan φ along the slit, with ρ² = depth² + distance²,
    /// `E = distance/ρ² ∫ cos φ · reach(distance/ρ · cos φ) dφ`.
    static func slit(depth: Float, lateral: Float, halfOpening: Float, distance: Float,
                     reach: (Float) -> Float) -> Float {
        let h = max(distance, 1e-4), a = max(halfOpening, 1e-4)
        let rho = (depth * depth + h * h).squareRoot()
        let lower = atan((-a - lateral) / rho), upper = atan((a - lateral) / rho)
        let middle = (upper + lower) / 2, half = (upper - lower) / 2
        var sum: Float = 0
        for node in legendre {
            let phi = middle + half * node.x
            sum += node.w * cos(phi) * reach(h / rho * cos(phi))
        }
        let edge = 2 * a / (h * (h * h + a * a).squareRoot())
        return h / (rho * rho) * half * sum / edge
    }

    /// The bare slit, `slit` with every ray admitted.
    public static func irradiance(depth: Float, lateral: Float, halfOpening: Float,
                                  distance: Float) -> Float {
        slit(depth: depth, lateral: lateral, halfOpening: halfOpening, distance: distance) { _ in 1 }
    }

    /// 135 film thickness, which sets how fast the wound roll's turns shrink.
    static let rollFilmThicknessMM: Float = 0.14
    /// Radius of the cassette spool's hub. An assumption: the stripes' spacing is set almost
    /// entirely by the wound film, `π(R² − r²) = length × thickness`, and barely by the hub.
    static let cassetteHubRadiusMM: Float = 5.5
    /// The 135 frame advance: eight perforations, 38.00 mm.
    static let cassetteFramePitchMM: Float = 38
    /// Film wound in a 36-exposure cassette past the lips: the frames and the spare before them.
    static let cassetteRollLengthMM: Float = 38 * cassetteFramePitchMM

    /// Where the lips expose the roll, as distances along the film from frame 1's leading edge:
    /// one stripe per turn, each turn's circumference shorter by 2π times the film thickness.
    public static func lipStripes(within length: Float) -> [Float] {
        let t = rollFilmThicknessMM, r = cassetteHubRadiusMM
        var radius = (r * r + cassetteRollLengthMM * t / .pi).squareRoot() - t / 2
        var at: Float = 0, stripes: [Float] = []
        while at <= length && radius > r {
            stripes.append(at)
            at += 2 * .pi * radius
            radius -= t
        }
        return stripes
    }

    // MARK: - The field

    /// A rendered frame, as the leak sees it: its size in millimetres on the film.
    struct Frame {
        var widthMM: Float
        var heightMM: Float
        /// Film runs along the frame's long side on 135 and roll film.
        var alongIsHorizontal: Bool { widthMM >= heightMM }
    }

    /// Exposure on each record at a point of the frame, in units where 1 is metered mid-grey,
    /// R, G, B. `weights` are the records' response to the surrounding light at the brightest
    /// point; `depths` their optical depths from the back.
    static func exposure(x: Float, y: Float, in frame: Frame, leak: LightLeak,
                         packaging: Packaging, index: Float,
                         weights: [Float], depths: [Float]) -> [Float] {
        switch leak.source {
        case .cameraBack, .cameraFront:
            guard let gap = leak.gap(in: frame, packaging: packaging) else { return [0, 0, 0] }
            let (depth, lateral) = gap.local(x: x, y: y, in: frame)
            let half = min(max(leak.openingMM, openingRange.lowerBound), openingRange.upperBound) / 2
            let distance = min(max(leak.distanceMM, distanceRange.lowerBound), distanceRange.upperBound)
            return (0..<3).map { record in
                let reach: (Float) -> Float = leak.source == .cameraBack
                    ? { backReach(cosIncidence: $0, depth: depths[record], index: index) }
                    : { frontReach(cosIncidence: $0) }
                return weights[record] * slit(depth: depth, lateral: lateral, halfOpening: half,
                                              distance: distance, reach: reach)
            }
        case .cassetteLips:
            guard packaging == .cassette135 else { return [0, 0, 0] }
            // The lips' slot spans the film's width: a slit long beside any frame.
            let spread = min(max(leak.distanceMM, distanceRange.lowerBound), distanceRange.upperBound)
            let along = frame.alongIsHorizontal ? x : y
            let start = Float(min(max(leak.frame, frameRange.lowerBound), frameRange.upperBound) - 1)
                * cassetteFramePitchMM
            let length = frame.alongIsHorizontal ? frame.widthMM : frame.heightMM
            var exposure: [Float] = [0, 0, 0]
            for (turn, stripe) in lipStripes(within: start + length + 20 * spread).enumerated() {
                let offset = along - (stripe - start)
                guard abs(offset) < 20 * spread else { continue }
                for record in 0..<3 {
                    // Wound emulsion-in: the outer turn takes the light on its base, and each
                    // turn beneath takes what crossed the ones above it.
                    let above = exp(-Float(turn) * depths[record])
                    guard above > 0 else { continue }
                    exposure[record] += weights[record] * above * slit(
                        depth: abs(offset), lateral: 0, halfOpening: 1000, distance: spread) {
                        backReach(cosIncidence: $0, depth: depths[record], index: index)
                    }
                }
            }
            return exposure
        }
    }

    /// The gap's side and centre on the frame.
    struct Gap {
        enum Side { case top, right, bottom, left }
        var side: Side
        /// Along the side, in millimetres from its start (left for top/bottom, top for sides).
        var centre: Float

        func local(x: Float, y: Float, in frame: Frame) -> (depth: Float, lateral: Float) {
            switch side {
            case .top: return (y, x - centre)
            case .bottom: return (frame.heightMM - y, x - centre)
            case .left: return (x, y - centre)
            case .right: return (frame.widthMM - x, y - centre)
            }
        }
    }

    /// Where the gap's light meets the frame, or nil where the packaging admits none.
    func gap(in frame: Frame, packaging: Packaging) -> Gap? {
        let w = frame.widthMM, h = frame.heightMM
        let walked = (position - position.rounded(.down)) * 2 * (w + h)
        let gap: Gap
        if walked < w { gap = Gap(side: .top, centre: walked) }
        else if walked < w + h { gap = Gap(side: .right, centre: walked - w) }
        else if walked < 2 * w + h { gap = Gap(side: .bottom, centre: 2 * w + h - walked) }
        else { gap = Gap(side: .left, centre: 2 * (w + h) - walked) }
        guard source == .cameraBack else { return gap }
        switch packaging {
        case .integral:
            return nil
        case .backingPaperRoll:
            // The paper is opaque; light from behind reaches the film only past its edges, the
            // film's own edges. A gap by a cross edge leaks in at the nearest film-edge corner.
            let filmEdges: [Gap.Side] = frame.alongIsHorizontal ? [.top, .bottom] : [.left, .right]
            guard !filmEdges.contains(gap.side) else { return gap }
            let across = frame.alongIsHorizontal ? h : w
            let end = frame.alongIsHorizontal ? (gap.side == .right ? w : 0)
                                              : (gap.side == .bottom ? h : 0)
            return Gap(side: gap.centre < across / 2 ? filmEdges[0] : filmEdges[1], centre: end)
        case .cassette135, .motionPictureRoll, .sheet:
            return gap
        }
    }

    /// Response of each record, R, G, B and the donor, to `illuminant` relative to the stock's
    /// reference light at equal luminance: what a white diffuser in that light gives each record.
    static func recordResponse(stock: FilmStock, illuminant: [Float]) -> SIMD4<Float> {
        let reference = SpectralRuntime.filmReferenceIlluminant(for: stock)
        let sceneY = Illuminant.luminance(illuminant)
        let referenceY = Illuminant.luminance(reference)
        func ratio(_ sensitivity: [Float]) -> Float {
            var scene: Float = 0, base: Float = 0
            for i in 0..<SpectralGrid.count {
                scene += illuminant[i] / sceneY * sensitivity[i]
                base += reference[i] / referenceY * sensitivity[i]
            }
            return scene / max(base, 1e-12)
        }
        let layers = stock.spectralProfile.layerSensitivity
        return SIMD4(ratio(layers[0]), ratio(layers[1]), ratio(layers[2]),
                     stock.donorLayers.first.map { ratio($0.sensitivity) } ?? 0)
    }

    /// The most lip stripes a frame can hold: the 1 mm spread's reach past a 36-exposure roll.
    public static let maximumStripes = 48

    /// Everything a GPU stage needs, laid out as `ff_light_leak_t` in Vogel's C API
    /// (`film-engine/include/film/capi/film_capi.h`). Positions are in millimetres on the film;
    /// `pitchMM` turns a whole-frame pixel into them. The name is from the first renderer to take
    /// the block; `Parameters` is the same type.
    public struct MetalParameters: Equatable, Sendable {
        /// Each record's exposure where the leak is brightest, R, G, B, donor.
        public var weights: SIMD4<Float>
        /// Each record's optical depth from the back, R, G, B, donor (the donor takes green's);
        /// negative where nothing reaches the record.
        public var depths: SIMD4<Float>
        /// Frame width and height in mm, mm per pixel, the support's refractive index.
        public var frame: SIMD4<Float>
        /// Gap side (0 top, 1 right, 2 bottom, 3 left), centre, half opening and distance, in mm.
        public var gap: SIMD4<Float>
        /// Source (0 back, 1 front, 2 lips), film runs horizontally (1/0), stripe count, unused.
        public var mode: SIMD4<UInt32>
        /// Where this frame starts along the roll and the lips' spread, both in mm; the turn of
        /// the roll the first stripe lies on (0 the outer turn); unused.
        public var lips: SIMD4<Float>
        /// Gauss–Legendre nodes and weights, (x, w) pairs.
        public var legendre: [SIMD2<Float>]
        /// Stripe positions along the roll, in mm from frame 1's leading edge.
        public var stripes: [Float]

        /// The block as 32-bit values in the layout of `ff_light_leak_t`; `mode` keeps its integer
        /// bit patterns.
        public var bytes: [Float] {
            var out: [Float] = []
            out.reserveCapacity(Self.floatCount)
            for v in [weights, depths, frame, gap] { out += [v.x, v.y, v.z, v.w] }
            out += [mode.x, mode.y, mode.z, mode.w].map { Float(bitPattern: $0) }
            out += [lips.x, lips.y, lips.z, lips.w]
            for node in legendre { out += [node.x, node.y] }
            out += stripes + [Float](repeating: 0, count: LightLeak.maximumStripes - stripes.count)
            return out
        }

        public static let floatCount = 6 * 4 + 2 * 16 + LightLeak.maximumStripes
    }

    /// The leak for a Vogel render, as the 108 32-bit values of `ff_light_leak_t` in Vogel's C API
    /// (`film-engine/include/film/capi/film_capi.h`): `metalParameters(stock:options:frameWidth:frameHeight:)`
    /// laid out by `MetalParameters.bytes`, with `mode` as integer bit patterns, then the window. Copy it
    /// into an `ff_light_leak_t` (432 bytes) and point the graph or stream descriptor's `light_leak` at it.
    /// `frameWidth` × `frameHeight` is the whole frame, in pixels, and `options` describe the whole frame.
    /// The engine places every pixel by its share of the frame, so tiles, regions and smaller previews of
    /// it all see the same field. An input that is only part of the frame, such as a zoomed-in view, gives
    /// its place in `window`: left, top, width and height as fractions of the frame; nil is the whole
    /// frame. The weights go in unchanged: Vogel's exposure unit is the model's (each layer's exposure
    /// from metered mid-grey is 1). Nil when the leak lays down nothing.
    public func vogelBlock(stock: FilmStock, options: FotufilmEngine.Options,
                           frameWidth: Int, frameHeight: Int, window: SIMD4<Float>? = nil) -> [Float]? {
        guard let bytes = metalParameters(stock: stock, options: options, frameWidth: frameWidth,
                                          frameHeight: frameHeight)?.bytes else { return nil }
        let window = window ?? .zero
        return bytes + [window.x, window.y, window.z, window.w]
    }

    /// The number of 32-bit values in a `vogelBlock`.
    public static let vogelBlockCount = MetalParameters.floatCount + 4

    /// `MetalParameters` under a renderer-neutral name.
    public typealias Parameters = MetalParameters

    /// `metalParameters` for a render: the scene light, gauge and crop the options carry. Only a
    /// render that exposes film in a camera takes a leak.
    public func metalParameters(stock: FilmStock, options: FotufilmEngine.Options,
                                frameWidth: Int, frameHeight: Int) -> MetalParameters? {
        guard options.stage == .full || options.stage == .negative else { return nil }
        // On a piece of film larger than the aperture the scale is the aperture's.
        let short = options.format.frameHeightMM * min(max(options.frameCoverage, 0.05), 1)
        return metalParameters(
            stock: stock,
            illuminant: options.resolvedSceneSpectrum(referenceKelvin: stock.referenceIlluminantKelvin),
            format: options.format,
            pitchMM: short / Float(options.frameShortEdgePixels(width: frameWidth, height: frameHeight)),
            frameWidth: frameWidth, frameHeight: frameHeight)
    }

    /// The leak resolved for one stock, light and frame, or nil when it lays down nothing.
    /// `frameCoverage` is the share of the format's short side the picture keeps, as the engine
    /// uses it for its own millimetre scale.
    public func metalParameters(stock: FilmStock, illuminant: [Float], format: FilmFormat,
                                frameCoverage: Float, frameWidth: Int,
                                frameHeight: Int) -> MetalParameters? {
        let short = format.frameHeightMM * min(max(frameCoverage, 0.05), 1)
        return metalParameters(stock: stock, illuminant: illuminant, format: format,
                               pitchMM: short / Float(min(frameWidth, frameHeight)),
                               frameWidth: frameWidth, frameHeight: frameHeight)
    }

    /// The leak on a frame of `frameWidth` × `frameHeight` pixels, each `pitchMM` of film.
    func metalParameters(stock: FilmStock, illuminant: [Float], format: FilmFormat,
                         pitchMM pitch: Float, frameWidth: Int,
                         frameHeight: Int) -> MetalParameters? {
        guard let exposureEV, exposureEV.isFinite, frameWidth > 0, frameHeight > 0,
              pitch.isFinite, pitch > 0 else { return nil }
        let packaging = Packaging(format: format)
        let film = Frame(widthMM: Float(frameWidth) * pitch, heightMM: Float(frameHeight) * pitch)
        let depths = Self.backOpticalDepths(stock: stock, base: format.base)
        let response = Self.recordResponse(stock: stock, illuminant: illuminant)
        let weights = response * (exp2(exposureEV) / 0.18)
        let index = format.base.refractiveIndex
        let legendre = Self.legendre.map { SIMD2($0.x, $0.w) }
        let stored = { (depth: Float) in depth.isFinite ? depth : -1 }
        let depthVector = SIMD4(stored(depths[0]), stored(depths[1]), stored(depths[2]),
                                stored(depths[1]))
        switch source {
        case .cameraBack, .cameraFront:
            guard let gap = gap(in: film, packaging: packaging) else { return nil }
            if source == .cameraBack, !depths[0...2].contains(where: \.isFinite) { return nil }
            let side: Float
            switch gap.side {
            case .top: side = 0
            case .right: side = 1
            case .bottom: side = 2
            case .left: side = 3
            }
            let half = min(max(openingMM, Self.openingRange.lowerBound), Self.openingRange.upperBound) / 2
            let distance = min(max(distanceMM, Self.distanceRange.lowerBound), Self.distanceRange.upperBound)
            return MetalParameters(
                weights: weights, depths: depthVector,
                frame: SIMD4(film.widthMM, film.heightMM, pitch, index),
                gap: SIMD4(side, gap.centre, half, distance),
                mode: SIMD4(source == .cameraBack ? 0 : 1, film.alongIsHorizontal ? 1 : 0, 0, 0),
                lips: .zero, legendre: legendre, stripes: [])
        case .cassetteLips:
            guard packaging == .cassette135, depths[0...2].contains(where: \.isFinite) else { return nil }
            let spread = min(max(distanceMM, Self.distanceRange.lowerBound), Self.distanceRange.upperBound)
            let start = Float(min(max(frame, Self.frameRange.lowerBound), Self.frameRange.upperBound) - 1)
                * Self.cassetteFramePitchMM
            let length = film.alongIsHorizontal ? film.widthMM : film.heightMM
            // Only the turns whose stripe reaches this frame; they are consecutive, so the first
            // one's turn number places the rest.
            let all = Self.lipStripes(within: start + length + 20 * spread)
            let reaching = all.indices.filter { abs(all[$0] - start - length / 2) < length / 2 + 20 * spread }
            let stripes = reaching.map { all[$0] }
            let firstTurn = reaching.first ?? 0
            return MetalParameters(
                weights: weights, depths: depthVector,
                frame: SIMD4(film.widthMM, film.heightMM, pitch, index),
                gap: .zero,
                mode: SIMD4(2, film.alongIsHorizontal ? 1 : 0, UInt32(min(stripes.count, Self.maximumStripes)), 0),
                lips: SIMD4(start, spread, Float(firstTurn), 0),
                legendre: legendre, stripes: Array(stripes.prefix(Self.maximumStripes)))
        }
    }
}
