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
        /// Compact central-80% raw density grid for density-space slope & neutral-core `Duv` solving.
        public var grid: DensityGrid?

        public init(denseEnd: SIMD3<Float>? = nil, picked: SIMD3<Float>? = nil,
                    shadowPicked: SIMD3<Float>? = nil, average: SIMD3<Float>? = nil,
                    midtone: SIMD3<Float>? = nil, grid: DensityGrid? = nil) {
            self.denseEnd = denseEnd
            self.picked = picked
            self.shadowPicked = shadowPicked
            self.average = average
            self.midtone = midtone
            self.grid = grid
        }
    }

    /// How far a reading's density strength goes: half to half again of what the scan reads.
    public static let strengthRange: ClosedRange<Float> = 0.5...1.5

    /// User-selected linked luminance density window `[dMin, dMax]` in net optical density (`D`)
    /// above the clear film base (`border`). Maps `[dMin, dMax]` onto the film stock's usable
    /// print tone span `[D(-3.35 EV), D(+3.0 EV)]` along each record's characteristic curve so
    /// neutral greys stay neutral, midpoint lands on 18% mid-grey, and colour balance remains
    /// completely decoupled from luminance range placement. Negative `dMin` lifts clear film
    /// shadows above print black (matching positive auto-exposure lift on thin scans).
    public struct DensityWindow: Codable, Equatable, Sendable {
        public var dMin: Float
        public var dMax: Float
        /// Midtone gamma shaping between `dMin` and `dMax` (`0.4…2.5`, default `1.0` = linear).
        /// Values `> 1.0` lift midtones brighter while keeping `dMin` pinned at print black and
        /// `dMax` pinned at print white; values `< 1.0` darken midtones.
        public var gamma: Float
        /// Optional Lightroom-style monotone cubic tone curves (`master` linked luminance plus
        /// optional per-channel `red` / `green` / `blue` curves on colour stocks).
        public var curves: Curves?

        /// A C¹ Fritsch–Carlson monotone cubic Hermite tone curve defined on `[0, 1] → [0, 1]`.
        /// Passes strictly through every control point with zero overshoot or ringing between
        /// handles, holding clipped horizontal endpoints flat and continuing smoothly outside
        /// `[0, 1]` when endpoints sit at `x = 0` / `x = 1`.
        public struct ToneCurve: Codable, Equatable, Sendable {
            public static let maxPoints = 16
            public static let minSeparation: Float = 0.015

            public let points: [SIMD2<Float>]
            private let slopes: [Float]

            public static let linear = ToneCurve(points: [SIMD2(0, 0), SIMD2(1, 1)])

            public init(points raw: [SIMD2<Float>]) {
                let sanitized = Self.sanitize(raw)
                self.points = sanitized
                self.slopes = Self.computeSlopes(sanitized)
            }

            public init?(pairs: [[Float]]) {
                guard pairs.count >= 2, pairs.count <= Self.maxPoints else { return nil }
                var parsed: [SIMD2<Float>] = []
                parsed.reserveCapacity(pairs.count)
                for p in pairs {
                    guard p.count == 2, p[0].isFinite, p[1].isFinite,
                          (0...1).contains(p[0]), (0...1).contains(p[1]) else { return nil }
                    parsed.append(SIMD2(p[0], p[1]))
                }
                let sanitized = Self.sanitize(parsed)
                guard sanitized.count >= 2 else { return nil }
                self.points = sanitized
                self.slopes = Self.computeSlopes(sanitized)
            }

            public var pairs: [[Float]] { points.map { [$0.x, $0.y] } }

            public var isIdentity: Bool {
                guard points.count >= 2 else { return true }
                guard abs(points[0].x) < 1e-4, abs(points[0].y) < 1e-4,
                      abs(points[points.count - 1].x - 1) < 1e-4,
                      abs(points[points.count - 1].y - 1) < 1e-4 else { return false }
                return points.allSatisfy { abs($0.y - $0.x) < 1e-4 }
            }

            public static func == (lhs: ToneCurve, rhs: ToneCurve) -> Bool {
                lhs.points == rhs.points
            }

            public init(from decoder: Decoder) throws {
                let c = try decoder.singleValueContainer()
                let raw = try c.decode([[Float]].self)
                guard let curve = ToneCurve(pairs: raw) else {
                    throw DecodingError.dataCorruptedError(
                        in: c, debugDescription: "Invalid tone curve control points.")
                }
                self = curve
            }

            public func encode(to encoder: Encoder) throws {
                var c = encoder.singleValueContainer()
                try c.encode(pairs)
            }

            private static func sanitize(_ raw: [SIMD2<Float>]) -> [SIMD2<Float>] {
                let clamped = raw.compactMap { p -> SIMD2<Float>? in
                    guard p.x.isFinite, p.y.isFinite else { return nil }
                    return SIMD2(min(max(p.x, 0), 1), min(max(p.y, 0), 1))
                }.sorted { $0.x < $1.x }
                guard clamped.count >= 2 else { return [SIMD2(0, 0), SIMD2(1, 1)] }
                var out: [SIMD2<Float>] = []
                out.reserveCapacity(min(clamped.count, maxPoints))
                for p in clamped {
                    if let last = out.last, p.x - last.x < minSeparation {
                        out[out.count - 1] = SIMD2(last.x, p.y)
                    } else {
                        out.append(p)
                    }
                    if out.count >= maxPoints { break }
                }
                guard out.count >= 2, out.last!.x - out.first!.x >= minSeparation else {
                    return [SIMD2(0, 0), SIMD2(1, 1)]
                }
                return out
            }

            private static func computeSlopes(_ pts: [SIMD2<Float>]) -> [Float] {
                let n = pts.count
                guard n >= 2 else { return [1] }
                var h = [Float](repeating: 0, count: n - 1)
                var delta = [Float](repeating: 0, count: n - 1)
                for i in 0..<(n - 1) {
                    h[i] = max(pts[i + 1].x - pts[i].x, 1e-6)
                    delta[i] = (pts[i + 1].y - pts[i].y) / h[i]
                }
                if n == 2 { return [delta[0], delta[0]] }
                var m = [Float](repeating: 0, count: n)
                // PCHIP one-sided 3-point endpoint tangents (smooth, overshoot-free).
                var d0 = ((2 * h[0] + h[1]) * delta[0] - h[0] * delta[1]) / (h[0] + h[1])
                if d0 * delta[0] <= 0 {
                    d0 = 0
                } else if abs(d0) > abs(3 * delta[0]) {
                    d0 = 3 * delta[0]
                }
                m[0] = d0
                var dn = ((2 * h[n - 2] + h[n - 3]) * delta[n - 2] - h[n - 2] * delta[n - 3])
                    / (h[n - 2] + h[n - 3])
                if dn * delta[n - 2] <= 0 {
                    dn = 0
                } else if abs(dn) > abs(3 * delta[n - 2]) {
                    dn = 3 * delta[n - 2]
                }
                m[n - 1] = dn
                for i in 1..<(n - 1) {
                    if delta[i - 1] * delta[i] <= 0 {
                        m[i] = 0
                    } else {
                        let w1 = 2 * h[i] + h[i - 1]
                        let w2 = h[i] + 2 * h[i - 1]
                        m[i] = (w1 + w2) / (w1 / delta[i - 1] + w2 / delta[i])
                    }
                }
                // Fritsch–Carlson circle guard guarantees zero overshoot on every monotonic span.
                for i in 0..<(n - 1) {
                    if abs(delta[i]) < 1e-6 {
                        m[i] = 0
                        m[i + 1] = 0
                    } else {
                        let a = m[i] / delta[i]
                        let b = m[i + 1] / delta[i]
                        let r2 = a * a + b * b
                        if r2 > 9 {
                            let tau = 3 / sqrt(r2)
                            m[i] = tau * a * delta[i]
                            m[i + 1] = tau * b * delta[i]
                        }
                    }
                }
                return m
            }

            /// Evaluates the monotone cubic curve at normalized window coordinate `u`.
            public func evaluate(_ u: Float) -> Float {
                guard u.isFinite else { return 0 }
                guard !isIdentity else { return u }
                let n = points.count
                let first = points[0]
                let last = points[n - 1]
                if u <= first.x {
                    if first.x > 1e-4 { return first.y }
                    let s0 = min(max(slopes[0], 0.15), 2.5)
                    return first.y + (u - first.x) * s0
                }
                if u >= last.x {
                    if last.x < 1 - 1e-4 { return last.y }
                    let s1 = min(max(slopes[n - 1], 0.15), 2.5)
                    return last.y + (u - last.x) * s1
                }
                var seg = 0
                while seg + 1 < n - 1 && u > points[seg + 1].x { seg += 1 }
                let p0 = points[seg]
                let p1 = points[seg + 1]
                let hi = max(p1.x - p0.x, 1e-6)
                let t = (u - p0.x) / hi
                let t2 = t * t
                let t3 = t2 * t
                let y = p0.y * (2 * t3 - 3 * t2 + 1)
                    + slopes[seg] * hi * (t3 - 2 * t2 + t)
                    + p1.y * (-2 * t3 + 3 * t2)
                    + slopes[seg + 1] * hi * (t3 - t2)
                return min(max(y, 0), 1)
            }
        }

        /// Optional master (linked luminance) and per-channel RGB curves inside the density window.
        public struct Curves: Codable, Equatable, Sendable {
            public var master: ToneCurve?
            public var red: ToneCurve?
            public var green: ToneCurve?
            public var blue: ToneCurve?

            public init(master: ToneCurve? = nil, red: ToneCurve? = nil,
                        green: ToneCurve? = nil, blue: ToneCurve? = nil) {
                self.master = master.flatMap { $0.isIdentity ? nil : $0 }
                self.red = red.flatMap { $0.isIdentity ? nil : $0 }
                self.green = green.flatMap { $0.isIdentity ? nil : $0 }
                self.blue = blue.flatMap { $0.isIdentity ? nil : $0 }
            }

            public var isEmpty: Bool {
                master == nil && red == nil && green == nil && blue == nil
            }

            public func channel(_ record: Int) -> ToneCurve? {
                switch record {
                case 0: return red
                case 1: return green
                case 2: return blue
                default: return nil
                }
            }

            public var fingerprint: UInt64 {
                var h: UInt64 = 14695981039346656037
                func mixCurve(_ c: ToneCurve?, tag: UInt64) {
                    h ^= tag; h &*= 1099511628211
                    guard let c else { return }
                    h ^= UInt64(c.points.count); h &*= 1099511628211
                    for p in c.points {
                        h ^= UInt64(p.x.bitPattern); h &*= 1099511628211
                        h ^= UInt64(p.y.bitPattern); h &*= 1099511628211
                    }
                }
                mixCurve(master, tag: 1)
                mixCurve(red, tag: 2)
                mixCurve(green, tag: 3)
                mixCurve(blue, tag: 4)
                return h
            }
        }

        public static let dMinRange: ClosedRange<Float> = -1.25...2.5
        public static let dMaxRange: ClosedRange<Float> = 0.05...3.5
        public static let gammaRange: ClosedRange<Float> = 0.4...2.5
        public static let defaultGamma: Float = 1.0
        public static let minimumSpan: Float = 0.15
        /// Target shadow black exposure in stops relative to mid-grey that `dMin` maps onto
        /// (matches Vogel Lab-Grade Digital Reference v2 `kPaperShStops = 3.35` EV).
        public static let targetBlackStops: Float = -3.35
        /// Target highlight exposure in stops over mid-grey that `dMax` maps onto (matches
        /// `DigitalReferenceReceiver.printWhiteOverGrey` = +3.0 EV, L* ~93–95 paper white).
        public static let targetWhiteStops: Float = DigitalReferenceReceiver.printWhiteOverGrey
        public static let histogramBins: Int = 48
        public static let histogramMaxD: Float = 3.0

        public init(dMin: Float, dMax: Float, gamma: Float = Self.defaultGamma,
                    curves: Curves? = nil) {
            let safeMin = dMin.isFinite
                ? min(max(dMin, Self.dMinRange.lowerBound), Self.dMinRange.upperBound)
                : 0
            let minMax = max(Self.dMaxRange.lowerBound, safeMin + Self.minimumSpan)
            let safeMax = dMax.isFinite
                ? min(max(dMax, minMax), Self.dMaxRange.upperBound)
                : max(minMax, 1.3)
            let safeGamma = gamma.isFinite
                ? min(max(gamma, Self.gammaRange.lowerBound), Self.gammaRange.upperBound)
                : Self.defaultGamma
            self.dMin = safeMin
            self.dMax = safeMax
            self.gamma = safeGamma
            self.curves = (curves?.isEmpty == false) ? curves : nil
        }

        private enum CodingKeys: String, CodingKey { case dMin, dMax, gamma, curves }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let lo = try c.decode(Float.self, forKey: .dMin)
            let hi = try c.decode(Float.self, forKey: .dMax)
            let g = try c.decodeIfPresent(Float.self, forKey: .gamma) ?? Self.defaultGamma
            let cv = try c.decodeIfPresent(Curves.self, forKey: .curves)
            self.init(dMin: lo, dMax: hi, gamma: g, curves: cv)
        }

        /// Resolves optional user-picked `dMin` / `dMax` / `gamma` / `curves` into a validated
        /// `DensityWindow`, returning `nil` when all controls are unset/default (auto mode).
        public static func resolve(dMin: Float?, dMax: Float?, gamma: Float? = nil,
                                   curves: Curves? = nil,
                                   measuredDMax: Float?, fallbackWhite: Float) -> DensityWindow? {
            let validMin = dMin.flatMap { $0.isFinite ? $0 : nil }
            let validMax = dMax.flatMap { $0.isFinite ? $0 : nil }
            let validGamma = gamma.flatMap { $0.isFinite ? $0 : nil }
            let hasGamma = validGamma.map { abs($0 - Self.defaultGamma) > 1e-4 } ?? false
            let hasCurves = curves?.isEmpty == false
            guard validMin != nil || validMax != nil || hasGamma || hasCurves else { return nil }
            var lo = validMin.map { min(max($0, Self.dMinRange.lowerBound), Self.dMinRange.upperBound) } ?? 0
            let autoHi = max((measuredDMax?.isFinite == true ? measuredDMax! : fallbackWhite),
                             max(Self.dMaxRange.lowerBound, lo + Self.minimumSpan))
            var hi = validMax.map { min(max($0, Self.dMaxRange.lowerBound), Self.dMaxRange.upperBound) } ?? autoHi
            if hi < lo + Self.minimumSpan {
                if validMax != nil && validMin == nil {
                    lo = max(Self.dMinRange.lowerBound, hi - Self.minimumSpan)
                } else {
                    hi = min(Self.dMaxRange.upperBound, max(Self.dMaxRange.lowerBound, lo + Self.minimumSpan))
                    lo = min(lo, hi - Self.minimumSpan)
                }
            }
            return DensityWindow(dMin: lo, dMax: hi, gamma: validGamma ?? Self.defaultGamma,
                                 curves: hasCurves ? curves : nil)
        }

        /// C1-smooth midtone gamma curve on normalized window position `u = (d - dMin) / (dMax - dMin)`:
        /// exact identity at `gamma == 1`, pinned at `0` (`dMin`) and `1` (`dMax`), brightening
        /// midtones for `gamma > 1` and darkening for `gamma < 1`, with smooth finite-slope
        /// continuations below `0` (toe) and above `1` (shoulder).
        public func shapeGamma(_ u: Float) -> Float {
            guard u.isFinite else { return 0 }
            guard abs(gamma - 1.0) > 1e-4 else { return u }
            let eps: Float = 0.02
            let p = 1.0 / gamma
            let e0 = pow(eps, p)
            let e1 = pow(1.0 + eps, p)
            let denom = max(e1 - e0, 1e-6)
            if u <= 0 {
                let s0 = p * pow(eps, p - 1.0) / denom
                return u * s0
            }
            if u >= 1 {
                let s1 = p * pow(1.0 + eps, p - 1.0) / denom
                return 1.0 + (u - 1.0) * s1
            }
            return (pow(u + eps, p) - e0) / denom
        }

        /// The stock's net luminance density above `dMin` at `targetBlackStops` (-3.35 EV).
        public static func targetBlackDensity(for stock: FilmStock) -> Float {
            let hBlack = Self.targetBlackStops * log10(Float(2))
            if stock.isMonochrome {
                let net = stock.curves.map { $0.density(logExposure: hBlack) - $0.dMin }.reduce(0, +)
                    / Float(max(stock.curves.count, 1))
                return max(net.isFinite ? net : 0.14, 0.02)
            }
            let green = stock.curves[1]
            let net = green.density(logExposure: hBlack) - green.dMin
            return max(net.isFinite ? net : 0.16, 0.02)
        }

        /// The stock's net luminance density above `dMin` at `targetWhiteStops` (+3.0 EV).
        public static func targetWhiteDensity(for stock: FilmStock) -> Float {
            let hWhite = Self.targetWhiteStops * log10(Float(2))
            let black = Self.targetBlackDensity(for: stock)
            if stock.isMonochrome {
                let net = stock.curves.map { $0.density(logExposure: hWhite) - $0.dMin }.reduce(0, +)
                    / Float(max(stock.curves.count, 1))
                return max(net.isFinite ? net : 1.25, black + 0.25)
            }
            let green = stock.curves[1]
            let net = green.density(logExposure: hWhite) - green.dMin
            return max(net.isFinite ? net : 1.25, black + 0.25)
        }

        /// Computes the `[dMin, dMax]` density window that reproduces an automatic print-tone
        /// shift (`shiftEV`, plus optional shadow anchor slope `shadowSlope`) on `stock`, fitted
        /// across the frame's active shadow/highlight stops (`p01Stops`…`p995Stops`) so switching
        /// from Auto to Manual starts seamlessly at the exact same look with values reachable on
        /// the sliders.
        public static func equivalentWindow(
            for stock: FilmStock,
            shiftEV: Float,
            shadowSlope: Float = 1.0,
            keyStops: Float? = nil,
            p01Stops: Float? = nil,
            p995Stops: Float? = nil
        ) -> DensityWindow {
            let dBlack = Self.targetBlackDensity(for: stock)
            let dWhite = Self.targetWhiteDensity(for: stock)
            let dSpan = max(dWhite - dBlack, 0.20)
            let stopSpan = Self.targetWhiteStops - Self.targetBlackStops
            let dPerStop = dSpan / stopSpan
            let safeShift = shiftEV.isFinite ? min(max(shiftEV, -6.0), 6.5) : 0
            let safeSlope = shadowSlope.isFinite ? min(max(shadowSlope, 0.5), 2.5) : 1.0

            func netDensity(stops s: Float) -> Float {
                let h = s * log10(Float(2))
                if stock.isMonochrome {
                    let d = stock.curves.map { $0.density(logExposure: h) - $0.dMin }.reduce(0, +)
                        / Float(max(stock.curves.count, 1))
                    return d.isFinite ? max(0, d) : 0
                }
                let g = stock.curves[1]
                let d = g.density(logExposure: h) - g.dMin
                return d.isFinite ? max(0, d) : 0
            }

            func shiftedStops(_ s: Float) -> Float {
                let shifted = s + safeShift
                return shifted < 0 ? shifted * safeSlope : shifted
            }

            func outDensity(stops s: Float) -> Float {
                let o = shiftedStops(s)
                return o >= Self.targetBlackStops
                    ? netDensity(stops: o)
                    : dBlack + (o - Self.targetBlackStops) * dPerStop
            }

            // Fit through the frame's midtone key (always exact so p50 has zero jump!) and
            // highlight (or shadow on high-key frames), avoiding piecewise shSlopeG bias on p50.
            let rawMin: Float
            let rawMax: Float
            if let sKey = keyStops, sKey.isFinite {
                let sAnchor = max(sKey, -5.0)
                let dInK = netDensity(stops: sAnchor)
                let dOutK = outDensity(stops: sAnchor)
                var solved: (Float, Float)? = nil
                if let p995 = p995Stops, p995.isFinite {
                    let sHi = min(p995, max(sAnchor + 1.0, Self.targetWhiteStops - safeShift))
                    if sHi - sAnchor >= 0.6 {
                        let dInH = netDensity(stops: sHi)
                        let dOutH = outDensity(stops: sHi)
                        if dInH - dInK >= 0.08 && dOutH - dOutK >= 0.08 {
                            let slope = (dOutH - dOutK) / (dInH - dInK)
                            solved = (dInK + (dBlack - dOutK) / slope,
                                      dInK + (dWhite - dOutK) / slope)
                        }
                    }
                }
                if solved == nil, let p01 = p01Stops, p01.isFinite {
                    let sLo = max(p01, -5.0)
                    if sAnchor - sLo >= 0.6 {
                        let dInL = netDensity(stops: sLo)
                        let dOutL = outDensity(stops: sLo)
                        if dInK - dInL >= 0.08 && dOutK - dOutL >= 0.08 {
                            let slope = (dOutK - dOutL) / (dInK - dInL)
                            solved = (dInK + (dBlack - dOutK) / slope,
                                      dInK + (dWhite - dOutK) / slope)
                        }
                    }
                }
                if let (lo, hi) = solved {
                    rawMin = lo
                    rawMax = hi
                } else {
                    rawMin = dInK + (dBlack - dOutK)
                    rawMax = dInK + (dWhite - dOutK)
                }
            } else {
                let blackIn = Self.targetBlackStops - safeShift
                let whiteIn = Self.targetWhiteStops - safeShift
                rawMin = dBlack + (blackIn - Self.targetBlackStops) * dPerStop
                rawMax = dBlack + (whiteIn - Self.targetBlackStops) * dPerStop
            }
            let clampedMin = min(max(rawMin, Self.dMinRange.lowerBound), Self.dMinRange.upperBound)
            let clampedMax = min(
                max(rawMax, max(Self.dMaxRange.lowerBound, clampedMin + Self.minimumSpan)),
                Self.dMaxRange.upperBound)
            return DensityWindow(dMin: clampedMin, dMax: clampedMax)
        }

        /// Solves the automatic linked-luminance `[dMin, dMax]` density window directly from a
        /// frame's interior `DensityGrid` after unmixing and colour balancing (`balancedCell`),
        /// strictly bounding `dMin >= 0` (`max(autoDMin, 0)`) so clear film base stays anchored
        /// at print black, protecting backlit foregrounds via the subject key, and guarding
        /// minimum and maximum tonal span for blank and high-key frames.
        public static func autoWindow(
            grid: DensityGrid?,
            stock: FilmStock,
            balancedCell: (Int, SIMD3<Float>) -> SIMD3<Float>
        ) -> DensityWindow? {
            guard let grid else { return nil }
            var samples: [(d: Float, w: Float)] = []
            samples.reserveCapacity(grid.cells.count)
            for (idx, cell) in grid.cells.enumerated()
            where cell.w >= 0.25 && cell.x.isFinite && cell.y.isFinite && cell.z.isFinite {
                let u = balancedCell(idx, SIMD3(cell.x, cell.y, cell.z))
                let dLum = ApproximateNegativeScan.luminanceNetDensity(u, stock: stock)
                guard dLum.isFinite else { continue }
                samples.append((max(0, dLum), cell.w))
            }
            guard samples.count >= 8 else { return nil }
            samples.sort { $0.d < $1.d }
            var totalW: Float = 0
            for s in samples { totalW += s.w }
            guard totalW > 1e-6 else { return nil }

            func weightedPercentile(_ q: Float) -> Float {
                let target = min(max(q, 0), 1) * totalW
                var acc: Float = 0
                for i in 0..<samples.count {
                    let next = acc + samples[i].w
                    if next >= target {
                        if i == 0 || samples[i].w <= 1e-6 { return samples[i].d }
                        let frac = min(max((target - acc) / samples[i].w, 0), 1)
                        return samples[i - 1].d + frac * (samples[i].d - samples[i - 1].d)
                    }
                    acc = next
                }
                return samples[samples.count - 1].d
            }

            let targetBlack = Self.targetBlackDensity(for: stock)
            let targetWhite = Self.targetWhiteDensity(for: stock)
            let targetSpan = max(Float(0.30), targetWhite - targetBlack)

            let d01 = weightedPercentile(0.01)
            let d25 = weightedPercentile(0.25)
            let d50 = weightedPercentile(0.50)
            let d75 = weightedPercentile(0.75)
            let d90 = weightedPercentile(0.90)
            let d99 = weightedPercentile(0.99)

            // Robust subject key (70% median + 30% clamped IQR midpoint).
            let iqrMid = min(max(0.5 * (d25 + d75), d50 - 0.25 * targetSpan), d50 + 0.25 * targetSpan)
            let dKey = 0.70 * d50 + 0.30 * iqrMid

            // 1. Black floor: gentle shadow cushion below d01, strictly bounded >= 0.00 D so
            //    clear film base is never lifted into grey shadows.
            let dMinBlack = max(Float(0), d01 - 0.07 * targetSpan)

            // 2. Highlight ceiling: follow d99 + small shoulder headroom while smoothly capping
            //    backlit spikes relative to dKey when dKey sits in real subject midtones (above
            //    clear film); on dark backlit corridors (dKey near d01), let d99 anchor highlights.
            let dMaxHi = d99 + 0.04 * targetSpan
            let tKey = min(max((dKey - (d01 + 0.08 * targetSpan)) / max(0.20 * targetSpan, 1e-5), 0), 1)
            let keyAboveBase = tKey * tKey * (3 - 2 * tKey)
            let dMaxKey = max(d90 + 0.06 * targetSpan, dKey + 0.54 * targetSpan)
            var dMax = dMaxHi > dMaxKey ? (dMaxHi + keyAboveBase * (dMaxKey - dMaxHi)) : dMaxHi

            // 3. Minimum & maximum span guards (keep blank frames black and high-key scenes airy).
            let minSpan = 0.68 * targetSpan
            let maxSpan = 1.25 * targetSpan
            let dMin: Float
            if dMax - dMinBlack < minSpan {
                dMin = max(Float(0), dMax - minSpan)
                dMax = max(dMax, dMin + minSpan)
            } else if dMax - dMinBlack > maxSpan {
                dMin = dMinBlack
                dMax = dMin + maxSpan
            } else {
                dMin = dMinBlack
            }

            let clampedMin = min(max(dMin, 0), Self.dMinRange.upperBound)
            let clampedMax = min(
                max(dMax, max(Self.dMaxRange.lowerBound, clampedMin + Self.minimumSpan)),
                Self.dMaxRange.upperBound)
            return DensityWindow(dMin: clampedMin, dMax: clampedMax)
        }

        /// Applies scalar `gamma` followed by optional master linked-luminance and per-channel
        /// monotone cubic curves in normalized `[0, 1]` density-window space.
        public func shapeTone(_ u: Float, record: Int = 1, isMonochrome: Bool = false) -> Float {
            var v = shapeGamma(u)
            if let master = curves?.master { v = master.evaluate(v) }
            if !isMonochrome, let ch = curves?.channel(record) { v = ch.evaluate(v) }
            return v
        }

        /// Maps a single record's post-balance net density `dBalanced` (above `curve.dMin`)
        /// through the linked luminance density window onto `stock`'s usable print tone span
        /// `[D(-3.35 EV), D(+3.0 EV)]`. Neutral greys remain exact neutrals on `stock`'s curves
        /// across every tone (including clear film when `dMin < 0`) whenever only the linked
        /// luminance curve/gamma is edited, and `[targetBlackDensity, targetWhiteDensity]` is
        /// an exact identity.
        public func mapRecordDensity(_ dBalanced: Float, record: Int, stock: FilmStock) -> Float {
            guard dBalanced.isFinite else { return 0 }
            let dPos = max(0, dBalanced)
            let targetBlack = Self.targetBlackDensity(for: stock)
            let targetWhite = Self.targetWhiteDensity(for: stock)
            let span = max(dMax - dMin, Self.minimumSpan)
            let targetSpan = targetWhite - targetBlack
            if stock.isMonochrome || record == 1 {
                let u = shapeTone((dPos - dMin) / span, record: record, isMonochrome: stock.isMonochrome)
                let mapped = targetBlack + u * targetSpan
                return min(max(mapped, 0), ApproximateNegativeScan.balanceRange.upperBound)
            }
            let cCurve = stock.curves[record]
            let gCurve = stock.curves[1]
            let hTop: Float = 7.0 * log10(2)
            let topC = max(cCurve.density(logExposure: hTop) - cCurve.dMin, 0.1)
            let topG = max(gCurve.density(logExposure: hTop) - gCurve.dMin, 0.1)
            let dEq: Float
            if dPos <= 0 {
                dEq = 0
            } else if dPos <= topC {
                let h = cCurve.logExposure(density: cCurve.dMin + dPos)
                dEq = max(0, gCurve.density(logExposure: h) - gCurve.dMin)
            } else {
                dEq = topG + (dPos - topC) * (topG / topC)
            }
            let dEqOut = targetBlack
                + shapeTone((dEq - dMin) / span, record: record, isMonochrome: false) * targetSpan
            guard dEqOut > 0 else { return 0 }
            let dOut: Float
            if dEqOut <= topG {
                let hOut = gCurve.logExposure(density: gCurve.dMin + dEqOut)
                dOut = max(0, cCurve.density(logExposure: hOut) - cCurve.dMin)
            } else {
                dOut = topC + (dEqOut - topG) * (topC / topG)
            }
            return min(max(dOut, 0), ApproximateNegativeScan.balanceRange.upperBound)
        }
    }

    /// Applies active colour-balance `gains` and log-`exposure` shifts to an already-unmixed
    /// record net density vector `unmixed` along each record's characteristic curve (pre-window).
    public static func applyBalance(unmixed: SIMD3<Float>, gains: SIMD3<Float>,
                                    exposure: SIMD3<Float>, stock: FilmStock) -> SIMD3<Float> {
        if stock.isMonochrome {
            let g = unmixed.y.isFinite ? max(0, unmixed.y) : 0
            return SIMD3(g, g, g)
        }
        var out = SIMD3<Float>.zero
        for c in 0..<3 {
            let u = unmixed[c]
            let d0 = u.isFinite ? max(0, gains[c] * u) : 0
            let curve = stock.curves[c]
            if exposure[c] != 0 && d0 > 0 {
                let h = curve.logExposure(density: curve.dMin + d0)
                out[c] = max(0, curve.density(logExposure: h + exposure[c]) - curve.dMin)
            } else {
                out[c] = d0
            }
        }
        return out
    }

    /// Equivalent green-curve luminance net density (in `D` over clear film base) for an unmixed
    /// record density vector `read` (`0.25·R + 0.65·G + 0.10·B` after mapping R/B to green's curve,
    /// or `read.y` on monochrome stocks). Identical to `read.y` for every neutral pixel.
    public static func luminanceNetDensity(_ read: SIMD3<Float>, stock: FilmStock) -> Float {
        if stock.isMonochrome {
            return read.y.isFinite ? max(0, read.y) : 0
        }
        let gCurve = stock.curves[1]
        let hTop: Float = 7.0 * log10(2)
        let topG = max(gCurve.density(logExposure: hTop) - gCurve.dMin, 0.1)
        func eqGreen(_ d: Float, channel: Int) -> Float {
            guard d.isFinite, d > 0 else { return 0 }
            if channel == 1 { return d }
            let cCurve = stock.curves[channel]
            let topC = max(cCurve.density(logExposure: hTop) - cCurve.dMin, 0.1)
            if d <= topC {
                let h = cCurve.logExposure(density: cCurve.dMin + d)
                return max(0, gCurve.density(logExposure: h) - gCurve.dMin)
            }
            return topG + (d - topC) * (topG / topC)
        }
        return max(0, 0.25 * eqGreen(read.x, channel: 0)
                    + 0.65 * eqGreen(read.y, channel: 1)
                    + 0.10 * eqGreen(read.z, channel: 2))
    }

    /// Computes `[p01, p99]` luminance net density bounds, a normalized 48-bin histogram, and the
    /// histogram's upper density bound `maxD` (`D`) from `grid`, using `unmix` to convert raw scan
    /// net density to record density. When `maxD` is `nil`, chooses a clean `0.5 D`-stepped upper
    /// bound in `1.5…3.5 D` tailored to the frame's measured highlights so real negative scans use
    /// the full width of the histogram.
    public static func densityHistogramStats(
        grid: DensityGrid?,
        unmix: (SIMD3<Float>) -> SIMD3<Float>,
        stock: FilmStock?,
        bins: Int = DensityWindow.histogramBins,
        maxD: Float? = nil
    ) -> (p01: Float, p99: Float, histogram: [Float], maxD: Float)? {
        guard let grid, bins >= 8 else { return nil }
        if let fixedMax = maxD, !(fixedMax.isFinite && fixedMax > 0.1) { return nil }
        var samples: [(d: Float, w: Float)] = []
        samples.reserveCapacity(grid.cells.count)
        for cell in grid.cells where cell.w >= 0.25
            && cell.x.isFinite && cell.y.isFinite && cell.z.isFinite {
            let u = unmix(SIMD3(cell.x, cell.y, cell.z))
            let dLum: Float
            if let stock {
                dLum = luminanceNetDensity(u, stock: stock)
            } else {
                dLum = max(0, 0.25 * max(0, u.x) + 0.65 * max(0, u.y) + 0.10 * max(0, u.z))
            }
            guard dLum.isFinite else { continue }
            samples.append((dLum, cell.w))
        }
        guard samples.count >= 8 else { return nil }
        var values = samples.map(\.d)
        values.sort()
        let p01 = values[min(values.count - 1, max(0, Int(Float(values.count - 1) * 0.01)))]
        let p99 = values[min(values.count - 1, max(0, Int(Float(values.count - 1) * 0.99)))]
        let usedMaxD: Float
        if let fixedMax = maxD {
            usedMaxD = fixedMax
        } else {
            let desired = max(p99 * 1.45, (values.last ?? p99) * 1.05)
            let snapped = ceil(desired * 2) * 0.5
            usedMaxD = min(max(snapped, 1.5), DensityWindow.dMaxRange.upperBound)
        }
        var counts = [Float](repeating: 0, count: bins)
        for s in samples {
            let pos = min(max(Int(s.d / usedMaxD * Float(bins)), 0), bins - 1)
            counts[pos] += s.w
        }
        let peak = counts.max() ?? 0
        let norm = peak > 1e-6 ? counts.map { $0 / peak } : counts
        return (p01, p99, norm, usedMaxD)
    }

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
        /// Auto-measured 1st-percentile luminance net density over clear film base (`D`).
        public var measuredDMin: Float?
        /// Auto-measured 99th-percentile luminance net density over clear film base (`D`).
        public var measuredDMax: Float?
        /// Effective `Dmin` bound (`D`) reproducing the active automatic print-tone timing.
        public var autoDMin: Float?
        /// Effective `Dmax` bound (`D`) reproducing the active automatic print-tone timing.
        public var autoDMax: Float?
        /// Active user-selected `Dmin` bound (`D`), or `nil` when auto.
        public var activeDMin: Float?
        /// Active user-selected `Dmax` bound (`D`), or `nil` when auto.
        public var activeDMax: Float?
        /// Active user-selected midtone gamma (`0.4…2.5`), or `nil` when auto.
        public var activeDGamma: Float?
        /// Stock's default target white net density (`D` at +3.0 EV).
        public var targetWhiteDensity: Float?
        /// Normalized 48-bin frame luminance net-density histogram across `0…densityHistogramMaxD`.
        public var densityHistogram: [Float]?
        /// Upper density bound (`D`) of `densityHistogram` (default `3.0 D`).
        public var densityHistogramMaxD: Float?

        public init(effectiveBorder: [Float], anchorRGB: [Float], anchor: BorderAnchor,
                    anchorClipped: Bool = false, baseDensities: [Float] = [0.20, 0.58, 0.85],
                    flareSharesRGB: [Float], holderDetected: Bool, gains: [Float],
                    exposureStops: [Float], balanceStrength: Float, crossoverLocked: Bool,
                    crossoverClamped: Bool = false, crossoverRejected: String? = nil,
                    neutralDensity: [Float]?, shadowNeutralDensity: [Float]?,
                    midtoneStops: Float?, highlightStops: Float?, timedHighlightStops: Float?,
                    timing: TimingMode,
                    rawResiduals: [[Float]] = [], correctedResiduals: [[Float]] = [],
                    curveSamples: [[Float]], referenceCurve: [Float],
                    measuredDMin: Float? = nil, measuredDMax: Float? = nil,
                    autoDMin: Float? = nil, autoDMax: Float? = nil,
                    activeDMin: Float? = nil, activeDMax: Float? = nil,
                    activeDGamma: Float? = nil,
                    targetWhiteDensity: Float? = nil,
                    densityHistogram: [Float]? = nil,
                    densityHistogramMaxD: Float? = nil) {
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
            self.measuredDMin = measuredDMin
            self.measuredDMax = measuredDMax
            self.autoDMin = autoDMin
            self.autoDMax = autoDMax
            self.activeDMin = activeDMin
            self.activeDMax = activeDMax
            self.activeDGamma = activeDGamma
            self.targetWhiteDensity = targetWhiteDensity
            self.densityHistogram = densityHistogram
            self.densityHistogramMaxD = densityHistogramMaxD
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
                               slopes manualSlopes: SIMD2<Float> = .one,
                               dMin: Float? = nil, dMax: Float? = nil,
                               dGamma: Float? = nil,
                               dCurves: DensityWindow.Curves? = nil) -> Balance {
        let clampedSep = separation.isFinite
            ? min(max(separation, NegativeScanCrosstalk.range.lowerBound),
                  NegativeScanCrosstalk.range.upperBound) : 0
        let amt = balanceStrength.isFinite ? min(max(balanceStrength, 0), 1) : 1
        let clampedSlopes = SIMD2<Float>(
            manualSlopes.x.isFinite ? min(max(manualSlopes.x, slopeRange.lowerBound), slopeRange.upperBound) : 1,
            manualSlopes.y.isFinite ? min(max(manualSlopes.y, slopeRange.lowerBound), slopeRange.upperBound) : 1
        )
        let fit = NegativeScanModel.fitted(stock: stock, setup: setup,
                                           separation: clampedSep, strength: strength)
        let model = fit.model
        let scaleFactor = fit.scaleFactor
        let ownWeights = fit.ownWeights
        let weights = fit.weights
        var balance = Balance(gains: .one, highlightStops: nil, weights: weights)
        balance.grey = fit.grey
        let ownGrey = fit.ownGrey
        let grey = balance.grey
        let read = { (density: SIMD3<Float>) in
            stock.isMonochrome ? density : straightened(NegativeScanCrosstalk.apply(weights, density), grey: grey)
        }
        let dense = readable(tones.denseEnd)
        let hasGamma = dGamma.map { $0.isFinite && abs($0 - DensityWindow.defaultGamma) > 1e-4 } ?? false
        let hasCurves = dCurves?.isEmpty == false
        let measuredDMaxForWindow: Float? = ((dMin != nil || hasGamma || hasCurves) && dMax == nil) ? {
            if let stats = densityHistogramStats(grid: tones.grid, unmix: read, stock: stock) {
                return stats.p99
            }
            return dense.map { luminanceNetDensity(read($0), stock: stock) }
        }() : nil
        let densityWindow = DensityWindow.resolve(
            dMin: dMin, dMax: dMax, gamma: dGamma, curves: dCurves,
            measuredDMax: measuredDMaxForWindow,
            fallbackWhite: DensityWindow.targetWhiteDensity(for: stock))
        balance.densityWindow = densityWindow
        if densityWindow != nil {
            balance.highlightStops = DensityWindow.targetWhiteStops
        } else if timing == .fixed {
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
        // In Roll mode with a measured roll neutral, both CPU and Vogel balance on the roll's
        // neutral & slopes so neither side mixes roll neutral with a single frame shadow pick.
        let rollNeutral = mode == .roll ? roll?.neutral(green: dense?.y) : nil
        let rollSlopesVec: SIMD2<Float>? = (roll?.slopes.flatMap { $0.count == 2 ? SIMD2($0[0], $0[1]) : nil })
        var chosenNeutral: SIMD3<Float>? = nil
        var chosenShadow: SIMD3<Float>? = nil
        var autoGains = SIMD3<Float>.one
        var isPickedNeutral = false
        var gridAnalysis: GridAnalysis? = nil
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
                isPickedNeutral = true
            } else if !stock.isMonochrome, let rs = rollSlopesVec {
                autoGains = rollSlopeGains(stock: stock, slopes: rs,
                                           anchor: rollNeutral ?? readable(tones.average),
                                           unmix: read)
            } else if !stock.isMonochrome, amt > 1e-4, let grid = tones.grid,
                      let analysis = analyzeGrid(grid, stock: stock, unmix: read, solveSlopes: true) {
                let ramp = min(max(amt / 0.15, 0), 1)
                let slopeBlend = ramp * ramp * (3 - 2 * ramp)
                autoGains = SIMD3<Float>(
                    1 + slopeBlend * (analysis.gains.x - 1),
                    1,
                    1 + slopeBlend * (analysis.gains.z - 1)
                )
                gridAnalysis = analysis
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
            let pickedSingle = rollNeutral == nil ? (readable(tones.picked) ?? readable(tones.shadowPicked)) : nil
            if pickedSingle != nil { isPickedNeutral = true }
            let neutrals: [SIMD3<Float>?] = [
                rollNeutral,
                chosenNeutral,
                pickedSingle,
                readable(tones.average),
                dense,
            ]
            if let neutral = neutrals.lazy.compactMap({ $0 }).first(
                where: { read($0).y > 0.05 }) {
                chosenNeutral = neutral
            }
            if !stock.isMonochrome {
                if let rollNeutral, read(rollNeutral).y > 0.05 {
                    let fullRoll = exposure(stock: stock, weights: weights, gains: balance.gains,
                                            neutral: rollNeutral, grey: grey)
                    let frameGrid: GridAnalysis?
                    if let grid = tones.grid {
                        frameGrid = analyzeGrid(grid, stock: stock, unmix: read,
                                                solveSlopes: false, fixedGains: balance.gains)
                    } else {
                        frameGrid = nil
                    }
                    balance.exposure = rollDecoupledExposure(
                        stock: stock, rollFullExposure: fullRoll,
                        frameAnalysis: frameGrid, balanceStrength: amt)
                } else if isPickedNeutral, let neutral = chosenNeutral {
                    // Explicit user eyedropper pick: scale linearly with balanceStrength.
                    balance.exposure = exposure(stock: stock, weights: weights, gains: balance.gains,
                                                neutral: neutral, grey: grey) * amt
                } else if let grid = tones.grid {
                    // Automatic single-frame density-space neutral-core + decoupled Duv balance.
                    let analysis: GridAnalysis?
                    if let existing = gridAnalysis, balance.gains == existing.gains {
                        analysis = existing
                    } else {
                        analysis = analyzeGrid(grid, stock: stock, unmix: read,
                                               solveSlopes: false, fixedGains: balance.gains)
                    }
                    if let analysis {
                        balance.exposure = decoupledExposure(
                            full: analysis.fullExposure, stock: stock,
                            balanceStrength: amt, tintQuantiles: analysis.tintQuantiles)
                    } else if let neutral = chosenNeutral {
                        let full = exposure(stock: stock, weights: weights, gains: balance.gains,
                                            neutral: neutral, grey: grey)
                        balance.exposure = decoupledExposure(full: full, stock: stock, balanceStrength: amt)
                    }
                } else if let neutral = chosenNeutral {
                    let full = exposure(stock: stock, weights: weights, gains: balance.gains,
                                        neutral: neutral, grey: grey)
                    balance.exposure = decoupledExposure(full: full, stock: stock, balanceStrength: amt)
                }
            }
        }
        balance.autoDensityWindow = DensityWindow.autoWindow(grid: tones.grid, stock: stock) { _, raw in
            applyBalance(unmixed: read(raw), gains: balance.gains, exposure: balance.exposure, stock: stock)
        }
        if !stock.isMonochrome {
            balance.spectralUnmix = SpectralUnmix(
                response: model.response, separation: clampedSep,
                scale: scaleFactor, neutral: chosenNeutral,
                shadowNeutral: rollNeutral == nil ? chosenShadow : nil,
                balanceStrength: amt,
                manualSlopes: clampedSlopes,
                ownWeights: ownWeights,
                ownGrey: ownGrey,
                grid: tones.grid,
                rollSlopes: rollSlopesVec,
                isRollMode: rollNeutral != nil,
                isPickedNeutral: isPickedNeutral,
                isBalanceEnabled: mode != .none,
                densityWindow: densityWindow)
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
                                   dMin: Float? = nil, dMax: Float? = nil,
                                   dGamma: Float? = nil,
                                   dCurves: DensityWindow.Curves? = nil,
                                   effectiveBorder: SIMD3<Float>, anchorRGB: SIMD3<Float>,
                                   anchor: BorderAnchor, anchorClipped: Bool = false,
                                   flare: SIMD3<Float>,
                                   frameLight: SIMD3<Float>?, holderDetected: Bool,
                                   overrideGains: SIMD3<Float>? = nil,
                                   overrideExposure: SIMD3<Float>? = nil,
                                   overrideCrossover: CrossoverSolve? = nil,
                                   overrideNeutral: SIMD3<Float>? = nil,
                                   overrideShadow: SIMD3<Float>? = nil,
                                   overrideAutoWindow: DensityWindow? = nil) -> Diagnostics {
        let fit = NegativeScanModel.fitted(stock: stock, setup: setup,
                                           separation: separation, strength: strength)
        let model = fit.model
        let bal = balance(stock: stock, setup: setup, separation: separation, mode: mode,
                          tones: tones, roll: roll, strength: strength,
                          balanceStrength: balanceStrength, timing: timing, slopes: manualSlopes,
                          dMin: dMin, dMax: dMax, dGamma: dGamma, dCurves: dCurves)
        let weights = bal.weights ?? [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
        let greenCurve = stock.curves[1]
        let stopsOf = { (density: Float) -> Float in
            greenCurve.logExposure(density: greenCurve.dMin + density) / log10(2)
        }
        let readDiag = { (density: SIMD3<Float>) in
            stock.isMonochrome ? density : straightened(NegativeScanCrosstalk.apply(weights, density), grey: bal.grey)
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
        let histStats = densityHistogramStats(grid: tones.grid, unmix: readDiag, stock: stock)
        let measuredDMin = histStats?.p01
        let measuredDMax = histStats?.p99 ?? dense.map { luminanceNetDensity(readDiag($0), stock: stock) }
        let targetWhite = DensityWindow.targetWhiteDensity(for: stock)
        let defaultAutoWin = DensityWindow.equivalentWindow(
            for: stock,
            shiftEV: DensityWindow.targetWhiteStops - (bal.highlightStops ?? DensityWindow.targetWhiteStops),
            shadowSlope: 1.0)
        let resolvedAutoWin: DensityWindow = overrideAutoWindow ?? bal.autoDensityWindow ?? {
            let flooredMin = max(Float(0), defaultAutoWin.dMin)
            let flooredMax = max(defaultAutoWin.dMax, flooredMin + DensityWindow.minimumSpan)
            return DensityWindow(dMin: flooredMin, dMax: flooredMax)
        }()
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
            referenceCurve: refCurve,
            measuredDMin: measuredDMin,
            measuredDMax: measuredDMax,
            autoDMin: resolvedAutoWin.dMin,
            autoDMax: resolvedAutoWin.dMax,
            activeDMin: bal.densityWindow?.dMin,
            activeDMax: bal.densityWindow?.dMax,
            activeDGamma: bal.densityWindow?.gamma,
            targetWhiteDensity: targetWhite,
            densityHistogram: histStats?.histogram,
            densityHistogramMaxD: histStats?.maxD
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

    /// Tabulates the 3×65 curve-based exposure balance LUT for `stock` given `gains`, `exposure`,
    /// optional greyscale nonlinearity correction `grey` (scaled by `greyShare`, e.g. `1 - sep`
    /// when blending linear `ownWeights` with nonlinear spectral unmixing), and optional linked
    /// luminance `densityWindow` `[dMin, dMax]`.
    public static func balanceTable(stock: FilmStock, gains: SIMD3<Float>,
                                    exposure: SIMD3<Float>,
                                    grey: [[Float]]? = nil,
                                    greyShare: Float = 1,
                                    densityWindow: DensityWindow? = nil) -> [[Float]] {
        let recordGains = stock.isMonochrome ? SIMD3<Float>.one : gains
        let gShare = greyShare.isFinite ? min(max(greyShare, 0), 1) : 0
        let greys: [[Float]]? = (!stock.isMonochrome && gShare > 1e-5
            && grey?.count == 3 && grey?.allSatisfy({ $0.count == Self.balanceSamples }) == true)
            ? grey : nil
        return (0..<3).map { record in
            let moved = stock.isMonochrome ? 0 : exposure[record]
            guard moved != 0 || greys != nil || densityWindow != nil else {
                return [Float](repeating: 0, count: Self.balanceSamples)
            }
            let curve = stock.curves[record]
            return (0..<Self.balanceSamples).map { sample in
                let read = Self.balanceRange.lowerBound
                    + (Self.balanceRange.upperBound - Self.balanceRange.lowerBound)
                    * Float(sample) / Float(Self.balanceSamples - 1)
                let baseD = recordGains[record] * read
                let straightened = recordGains[record] * gShare * (greys?[record][sample] ?? 0)
                let density = curve.dMin + baseD + straightened
                let balanceDelta: Float
                if moved != 0 && density > curve.dMin {
                    let made = curve.logExposure(density: density)
                    balanceDelta = straightened
                        + curve.density(logExposure: made + moved) - curve.density(logExposure: made)
                } else {
                    balanceDelta = straightened
                }
                guard let densityWindow else { return balanceDelta }
                let dBalanced = max(0, baseD + balanceDelta)
                let dMapped = densityWindow.mapRecordDensity(dBalanced, record: record, stock: stock)
                return dMapped - baseD
            }
        }
    }

    private static func readable(_ density: SIMD3<Float>?) -> SIMD3<Float>? {
        density.flatMap { d in (0..<3).allSatisfy({ d[$0].isFinite }) ? d : nil }
    }
}
