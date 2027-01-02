import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(Dispatch)
import Dispatch
#endif

/// The saved edit's geometry, as the web editor writes it (`web/src/editor-state.js`), and the
/// single resample that applies it: the same inverse mapping as `web/src/raw-source.js`, so a
/// crop drawn in the editor lands on the same pixels natively.
struct SceneGeometry: Decodable, Equatable {
    /// `edit.lens` (web/src/lens-correction.js); the correction itself is a table the lens plan
    /// resolves, sampled here first in the chain, as the Mac app corrects before it orients.
    struct Lens: Decodable, Equatable {
        var enabled = false
        var amount: Double?
        var profileID: String?
        var distortion = 0.0, vignetting = 0.0, redCyan = 0.0, blueYellow = 0.0
        /// A scan evened under a light frame: the same lens dimmed that frame's corners, so its
        /// profile's vignetting is already divided out and only the slider's is left to correct.
        var evened = false
        /// A scan whose light was corrected before it was read without a film: only its lines and
        /// fringes are left, the positive's brightness being no longer the lens's light.
        var movesOnly = false

        private enum CodingKeys: String, CodingKey {
            case enabled, amount, profileID, distortion, vignetting, redCyan, blueYellow
        }
    }

    /// The film camera's lens on a scanned negative (`WebNativeEdit.Negative.filmLens`), resolved
    /// against its scan (`HostService.filmLens`). It is corrected about the middle of the picture
    /// it exposed, not of the scan, so the picture is taken from where this lens put it on the
    /// film, and that from where the scan's own lens put it on the sensor. The film around the
    /// picture and the holder never saw this lens, and stay as they are.
    struct FilmLens: Equatable, CustomStringConvertible {
        /// How the light the lens lost toward the corners is put back.
        enum Light: Equatable {
            /// On the scan: the exposure is read back from the film's density over its clear film
            /// (`border`), along a curve of `gamma` with a toe as `PlainNegativeScan` has, and
            /// the film given the density of the exposure put right.
            case density(border: SIMD3<Float>, gamma: SIMD3<Float>)
            /// On a positive already read as scene light, which it multiplies.
            case scene
            /// Left alone.
            case none
        }
        /// The exposed picture's four corners in turn, in pixels of a scan as large as `size`.
        let corners: [SIMD2<Double>]
        let size: SIMD2<Double>
        /// The picture's middle, and its half diagonal.
        let center: SIMD2<Double>
        let half: Double
        /// As `apply`'s `lensTable`, over the picture's half diagonal.
        let table: [Float]
        /// How much of the corrected picture the frame shows: as much as reaches its edges
        /// everywhere without reading past them, where there is film and no picture.
        let scale: Double
        var light: Light

        /// Nil for corners that bound too little to be a picture.
        init?(corners: [SIMD2<Double>], size: SIMD2<Double>, table: [Float], light: Light) {
            guard corners.count == 4 else { return nil }
            let center = corners.reduce(SIMD2<Double>.zero, +) / 4
            let half = corners.reduce(0) { $0 + hypot($1.x - center.x, $1.y - center.y) } / 4
            guard half > hypot(size.x, size.y) / 40 else { return nil }
            // The picture's edge by its distance from the middle. A lens moves a point along the
            // line to the middle, so one on the edge stays inside while it moves no farther out.
            let edge = (0..<4).flatMap { i in (0..<32).map { step -> Double in
                let point = corners[i] + (corners[(i + 1) % 4] - corners[i]) * (Double(step) / 32)
                return hypot(point.x - center.x, point.y - center.y) / half
            } }
            func fits(_ scale: Double) -> Bool {
                edge.allSatisfy { radius in
                    let row = SceneGeometry.lensRow(table, at: radius * scale)
                    return scale * max(row[0], row[1], row[2]) <= 1 + 1e-6
                }
            }
            var low = 0.5, high = 1.5
            for _ in 0..<24 {
                let middle = (low + high) / 2
                if fits(middle) { low = middle } else { high = middle }
            }
            self.corners = corners
            self.size = size
            self.center = center
            self.half = half
            self.table = table
            scale = low
            self.light = light
        }

        /// What names it in the caches, without its table's numbers.
        var description: String { "filmLens(\(corners), \(size), \(table.hashValue), \(light))" }

        /// Whether a point is on the picture, its corners turning either way round.
        @inline(__always)
        func holds(_ point: SIMD2<Double>) -> Bool {
            var left = false, right = false
            for i in 0..<4 {
                let a = corners[i], b = corners[(i + 1) & 3]
                let turn = (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x)
                if turn < 0 { left = true } else if turn > 0 { right = true }
            }
            return !(left && right)
        }

        @inline(__always)
        static func exposed(_ sample: Float, gain: Float, border: Float, gamma: Float) -> Float {
            guard sample > 0, sample < border else { return sample }
            let exposure = pow(border / sample, 1 / gamma) - 1
            return border * pow(1 + gain * exposure, -gamma)
        }
    }

    var rotation = 0
    var flip = false
    var straighten = 0.0
    var perspectiveV = 0.0
    var perspectiveH = 0.0
    var crop: [[Double]] = SceneGeometry.fullCrop
    var lens: Lens?
    var filmLens: FilmLens?
    /// RAW Corrections: false develops a camera RAW from its uncorrected decode
    /// (`HostImage.uncorrected`), whose frame the rest of the geometry then applies to.
    var rawCorrections = true
    /// Camera Brightness: true raises a camera RAW's scene to the level the camera showed the
    /// picture at (`HostImage.cameraBrightnessEV`). Omitted in legacy wire requests -> false.
    var cameraBrightness = false
    /// Portrait mode, taken into the picture before the rest of this applies (`HostPortraits`).
    var portrait: Portrait?

    static let fullCrop: [[Double]] = [[0, 0], [1, 0], [1, 1], [0, 1]]

    private enum CodingKeys: String, CodingKey {
        case rotation, flip, straighten, perspectiveV, perspectiveH, crop, lens, rawCorrections
        case cameraBrightness, portrait
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        rotation = try values.decodeIfPresent(Int.self, forKey: .rotation) ?? 0
        flip = try values.decodeIfPresent(Bool.self, forKey: .flip) ?? false
        straighten = try values.decodeIfPresent(Double.self, forKey: .straighten) ?? 0
        perspectiveV = try values.decodeIfPresent(Double.self, forKey: .perspectiveV) ?? 0
        perspectiveH = try values.decodeIfPresent(Double.self, forKey: .perspectiveH) ?? 0
        crop = try values.decodeIfPresent([[Double]].self, forKey: .crop) ?? Self.fullCrop
        lens = try values.decodeIfPresent(Lens.self, forKey: .lens).flatMap { $0.enabled ? $0 : nil }
        rawCorrections = try values.decodeIfPresent(Bool.self, forKey: .rawCorrections) ?? true
        cameraBrightness = try values.decodeIfPresent(Bool.self, forKey: .cameraBrightness) ?? false
        portrait = try values.decodeIfPresent(Portrait.self, forKey: .portrait).flatMap { $0.enabled ? $0 : nil }
        guard (0...3).contains(rotation), abs(straighten) <= 15, crop.count == 4,
              crop.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isFinite) }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Invalid geometry."))
        }
    }

    /// The geometry with the crop left out, which is how the crop tool shows the frame.
    func uncropped() -> SceneGeometry {
        var copy = self
        copy.crop = Self.fullCrop
        return copy
    }

    var perspectiveActive: Bool { abs(perspectiveV) > 0.001 || abs(perspectiveH) > 0.001 }
    var straightenActive: Bool { abs(straighten) > 0.001 }
    var isIdentity: Bool { showsWholeFrame && lens == nil && filmLens == nil }
    /// Whether the picture is the whole upright source, its lenses corrected or not.
    var showsWholeFrame: Bool {
        rotation == 0 && !flip && !straightenActive && !perspectiveActive && crop == Self.fullCrop
    }

    /// The geometry as one affine map, as `apply` samples: the upright source's u and v as
    /// `dot(row, (u, v, 1))` of the output's own, over a source `width` x `height`. Nil where a lens
    /// correction or a change of perspective bends it.
    func affine(width: Int, height: Int) -> (u: SIMD3<Float>, v: SIMD3<Float>)? {
        guard lens == nil, filmLens == nil, !perspectiveActive else { return nil }
        let matrix = Self.homography(crop)
        guard abs(matrix[6]) < 1e-9, abs(matrix[7]) < 1e-9 else { return nil }
        let turned = rotation % 2 != 0
        let w = Double(turned ? height : width), h = Double(turned ? width : height)
        let angle = straightenActive ? straighten * .pi / 180 : 0
        let cosine = cos(angle), sine = sin(angle)
        let cover = max((w * cosine + h * abs(sine)) / w, (h * cosine + w * abs(sine)) / h)
        func source(_ x: Double, _ y: Double) -> (Double, Double) {
            var (u, v) = Self.map(matrix, x, y)
            let px = (u - 0.5) * w / cover, py = (v - 0.5) * h / cover
            u = (cosine * px + sine * py) / w + 0.5
            v = (-sine * px + cosine * py) / h + 0.5
            if flip { u = 1 - u }
            switch rotation {
            case 1: return (1 - v, u)
            case 2: return (1 - u, 1 - v)
            case 3: return (v, 1 - u)
            default: return (u, v)
            }
        }
        let o = source(0, 0), x = source(1, 0), y = source(0, 1)
        return (SIMD3(Float(x.0 - o.0), Float(y.0 - o.0), Float(o.0)),
                SIMD3(Float(x.1 - o.1), Float(y.1 - o.1), Float(o.1)))
    }

    /// The oriented frame at `maxEdge` (0 or nil: full size) and the delivered size after the crop.
    /// An upright rectangular crop moved out to whole pixels of the oriented frame, as the Mac app
    /// cuts one (`CGRect.integral`); any other crop is sampled as drawn.
    func snapped(width: Int, height: Int) -> SceneGeometry {
        let (left, top, right, bottom) = (crop[0][0], crop[0][1], crop[2][0], crop[2][1])
        guard crop != Self.fullCrop, !straightenActive, !perspectiveActive,
              crop[1] == [right, top], crop[3] == [left, bottom], left < right, top < bottom
        else { return self }
        let (w, h) = rotation % 2 == 0 ? (Double(width), Double(height))
                                       : (Double(height), Double(width))
        func outward(_ low: Double, _ high: Double, _ size: Double) -> (Double, Double) {
            (max(0, (low * size + 1e-6).rounded(.down)) / size,
             min(size, (high * size - 1e-6).rounded(.up)) / size)
        }
        let (x0, x1) = outward(left, right, w), (y0, y1) = outward(top, bottom, h)
        var copy = self
        copy.crop = [[x0, y0], [x1, y0], [x1, y1], [x0, y1]]
        return copy
    }

    /// `maxEdge` bounds the delivered picture's long edge, as the Mac app's `FilmRender` reduces
    /// after the crop: a cropped photograph previews and exports as large as an uncropped one.
    /// A reduced size rounds outward, as Core Image's resampled extents do, and a limit within
    /// half a pixel of the picture leaves it at its own size.
    func sizes(width: Int, height: Int, maxEdge: Int?) -> (frame: (Int, Int), output: (Int, Int)) {
        let swapped = rotation % 2 != 0
        let orientedWidth = swapped ? height : width, orientedHeight = swapped ? width : height
        func distance(_ a: [Double], _ b: [Double]) -> Double {
            hypot((a[0] - b[0]) * Double(orientedWidth), (a[1] - b[1]) * Double(orientedHeight))
        }
        let cropped = ((distance(crop[0], crop[1]) + distance(crop[3], crop[2])) / 2,
                       (distance(crop[0], crop[3]) + distance(crop[1], crop[2])) / 2)
        let longest = max(cropped.0, cropped.1)
        guard let limit = maxEdge, limit > 0, Double(limit) < longest - 0.5 else {
            return ((orientedWidth, orientedHeight),
                    (max(1, Int(cropped.0.rounded())), max(1, Int(cropped.1.rounded()))))
        }
        let scale = Double(limit) / longest
        func outward(_ length: Double) -> Int { max(1, Int((length * scale - 1e-6).rounded(.up))) }
        return ((outward(Double(orientedWidth)), outward(Double(orientedHeight))),
                (outward(cropped.0), outward(cropped.1)))
    }

    /// Physical film coverage, before preview dimensions are rounded to whole pixels.
    func frameCoverage(width: Int, height: Int) -> Float {
        let w = Double(rotation % 2 == 0 ? width : height)
        let h = Double(rotation % 2 == 0 ? height : width)
        func distance(_ a: [Double], _ b: [Double]) -> Double {
            hypot((a[0] - b[0]) * w, (a[1] - b[1]) * h)
        }
        let croppedWidth = (distance(crop[0], crop[1]) + distance(crop[3], crop[2])) / 2
        let croppedHeight = (distance(crop[0], crop[3]) + distance(crop[1], crop[2])) / 2
        return Float(min(croppedWidth, croppedHeight) / max(1, min(w, h)))
    }

    /// Unit square to the crop quadrilateral (`homography` in web/src/geometry.js).
    static func homography(_ p: [[Double]]) -> [Double] {
        let (x0, y0, x1, y1) = (p[0][0], p[0][1], p[1][0], p[1][1])
        let (x2, y2, x3, y3) = (p[2][0], p[2][1], p[3][0], p[3][1])
        let dx1 = x1 - x2, dx2 = x3 - x2, sx = x0 - x1 + x2 - x3
        let dy1 = y1 - y2, dy2 = y3 - y2, sy = y0 - y1 + y2 - y3
        let determinant = dx1 * dy2 - dx2 * dy1
        let g = (sx * dy2 - dx2 * sy) / determinant
        let h = (dx1 * sy - sx * dy1) / determinant
        return [x1 - x0 + g * x1, x3 - x0 + h * x3, x0,
                y1 - y0 + g * y1, y3 - y0 + h * y3, y0, g, h]
    }

    @inline(__always)
    static func map(_ m: [Double], _ u: Double, _ v: Double) -> (Double, Double) {
        let denominator = m[6] * u + m[7] * v + 1
        return ((m[0] * u + m[1] * v + m[2]) / denominator,
                (m[3] * u + m[4] * v + m[5]) / denominator)
    }

    /// Exact inverse of an 8-element projective homography (`m[8] == 1`).
    static func inverseHomography(_ m: [Double]) -> [Double]? {
        guard m.count == 8 else { return nil }
        let (a, b, c) = (m[0], m[1], m[2])
        let (d, e, f) = (m[3], m[4], m[5])
        let (g, h) = (m[6], m[7])
        let A = e - f * h
        let B = c * h - b
        let C = b * f - c * e
        let D = f * g - d
        let E = a - c * g
        let F = c * d - a * f
        let G = d * h - e * g
        let H = b * g - a * h
        let I = a * e - b * d
        let det = a * A + b * D + c * G
        guard abs(det) > 1e-12, abs(I) > 1e-12 else { return nil }
        let invI = 1.0 / I
        return [A * invI, B * invI, C * invI,
                D * invI, E * invI, F * invI,
                G * invI, H * invI]
    }

    /// Maps a point `(u, v)` from raw unrotated scan coordinates (`0...1`, top-left origin)
    /// forward into normalized output coordinates (`0...1`, top-left origin), exactly inverting
    /// `apply`'s resampling transform.
    func mapSourcePoint(_ su: Double, _ sv: Double, orientedSize: (Int, Int)) -> (Double, Double)? {
        var u = su, v = sv
        switch rotation {
        case 1: (u, v) = (v, 1 - u)
        case 2: (u, v) = (1 - u, 1 - v)
        case 3: (u, v) = (1 - v, u)
        default: break
        }
        if flip { u = 1 - u }
        let (orientedWidth, orientedHeight) = (Double(orientedSize.0), Double(orientedSize.1))
        if straightenActive {
            let angle = straighten * .pi / 180
            let cosine = cos(angle), sine = sin(angle)
            let cover = max((orientedWidth * cosine + orientedHeight * abs(sine)) / orientedWidth,
                            (orientedHeight * cosine + orientedWidth * abs(sine)) / orientedHeight)
            let rx = (u - 0.5) * orientedWidth
            let ry = (v - 0.5) * orientedHeight
            let px = cosine * rx - sine * ry
            let py = sine * rx + cosine * ry
            u = px * cover / orientedWidth + 0.5
            v = py * cover / orientedHeight + 0.5
        }
        if perspectiveActive {
            let perspective = PerspectiveProjection.inverse(
                width: orientedWidth, height: orientedHeight,
                vertical: perspectiveV, horizontal: perspectiveH)
            guard let invP = Self.inverseHomography(perspective) else { return nil }
            (u, v) = Self.map(invP, u, v)
        }
        return mapCropSpacePoint(u, v)
    }

    /// The unit point of the upright source that `apply` reads for one of the frame the crop is
    /// drawn on (the space of `crop` and `negative.pictureArea`), before any lens.
    func uprightPoint(_ point: SIMD2<Double>, orientedSize: (Int, Int)) -> SIMD2<Double> {
        var (u, v) = (point.x, point.y)
        let (width, height) = (Double(orientedSize.0), Double(orientedSize.1))
        if perspectiveActive {
            (u, v) = Self.map(PerspectiveProjection.inverse(
                width: width, height: height, vertical: perspectiveV, horizontal: perspectiveH), u, v)
        }
        let angle = straightenActive ? straighten * .pi / 180 : 0
        let cosine = cos(angle), sine = sin(angle)
        let cover = max((width * cosine + height * abs(sine)) / width,
                        (height * cosine + width * abs(sine)) / height)
        let px = (u - 0.5) * width / cover, py = (v - 0.5) * height / cover
        u = (cosine * px + sine * py) / width + 0.5
        v = (-sine * px + cosine * py) / height + 0.5
        if flip { u = 1 - u }
        switch rotation {
        case 1: return SIMD2(1 - v, u)
        case 2: return SIMD2(1 - u, 1 - v)
        case 3: return SIMD2(v, 1 - u)
        default: return SIMD2(u, v)
        }
    }

    /// Maps a point `(u, v)` from oriented crop coordinates (the space of `geometry.crop` and
    /// `negative.pictureArea`) forward into normalized output coordinates (`0...1`).
    func mapCropSpacePoint(_ u: Double, _ v: Double) -> (Double, Double)? {
        if crop == Self.fullCrop { return (u, v) }
        guard let invCrop = Self.inverseHomography(Self.homography(crop)) else { return nil }
        let (ox, oy) = Self.map(invCrop, u, v)
        guard ox.isFinite && oy.isFinite else { return nil }
        return (ox, oy)
    }

    /// A lens table read at `radius`, held past its last row: each channel's radius ratio, then
    /// the gain.
    @inline(__always)
    static func lensRow(_ table: [Float], at radius: Double) -> SIMD4<Double> {
        let rows = table.count / 4
        let t = min(1, radius) * Double(rows - 1)
        let lo = Int(t), hi = min(lo + 1, rows - 1), f = Float(t - Double(lo))
        func at(_ c: Int) -> Double { Double(table[lo * 4 + c] * (1 - f) + table[hi * 4 + c] * f) }
        return SIMD4(at(0), at(1), at(2), at(3))
    }

    /// A lens table's gains by the radius on the scan they fall at, where the table has them by
    /// the corrected picture's; nil where it changes no brightness.
    static func sourceGains(_ lensTable: [Float]) -> [Float]? {
        let rows = lensTable.count / 4
        guard rows >= 2, (0..<rows).contains(where: { lensTable[$0 * 4 + 3] != 1 }) else { return nil }
        // Green's radius, which the vignetting is measured on (`LensCorrectionStack.sample`).
        func radius(_ row: Int) -> Float { Float(row) / Float(rows - 1) * lensTable[row * 4 + 1] }
        var row = 0
        return (0..<rows).map { entry in
            let wanted = Float(entry) / Float(rows - 1)
            while row < rows - 2, radius(row + 1) < wanted { row += 1 }
            let from = radius(row), span = radius(row + 1) - from
            let f = span > 0 ? min(max((wanted - from) / span, 0), 1) : 0
            return lensTable[row * 4 + 3] * (1 - f) + lensTable[row * 4 + 7] * f
        }
    }

    /// Multiplies RGBA pixels by `gains`, spread evenly over the half diagonal.
    static func applyGains(_ gains: [Float], to rgba: inout [Float], width: Int, height: Int) {
        let half = hypot(Float(width), Float(height)) / 2, last = gains.count - 1
        rgba.withUnsafeMutableBufferPointer { pixels in
            let pixels = pixels
            concurrent(height) { y in
                let dy = Float(y) + 0.5 - Float(height) / 2
                for x in 0..<width {
                    let t = min(1, hypot(Float(x) + 0.5 - Float(width) / 2, dy) / half) * Float(last)
                    let lo = Int(t), hi = min(lo + 1, last), f = t - Float(lo)
                    let gain = gains[lo] * (1 - f) + gains[hi] * f
                    let o = (y * width + x) * 4
                    for c in 0..<3 { pixels[o + c] *= gain }
                }
            }
        }
    }

    /// Resamples `source` (RGBA float, `width` x `height`, the photograph as decoded) through the
    /// geometry into `output` pixels. `source` may already be reduced; coordinates are unit ones.
    ///
    /// `lensTable` is the correction's radial resampling table (`WebLensRequest.Plan.table`):
    /// 1024 rows of a per-channel radius ratio and a gain, over the half diagonal.
    func apply(_ source: [Float], width: Int, height: Int,
               orientedSize: (Int, Int), output: (Int, Int), lensTable: [Float]? = nil,
               draft: Bool = false) -> [Float] {
        let (outputWidth, outputHeight) = output
        let (orientedWidth, orientedHeight) = (Double(orientedSize.0), Double(orientedSize.1))
        let matrix = Self.homography(crop)
        let perspective = perspectiveActive
            ? PerspectiveProjection.inverse(width: orientedWidth, height: orientedHeight,
                                            vertical: perspectiveV, horizontal: perspectiveH)
            : nil
        let angle = straightenActive ? straighten * .pi / 180 : 0
        let cosine = cos(angle), sine = sin(angle)
        let cover = max((orientedWidth * cosine + orientedHeight * abs(sine)) / orientedWidth,
                        (orientedHeight * cosine + orientedWidth * abs(sine)) / orientedHeight)
        let rotation = self.rotation, flip = self.flip
        let filmLens = self.filmLens
        let halfDiagonal = hypot(Double(width), Double(height)) / 2
        var result = [Float](repeating: 0, count: outputWidth * outputHeight * 4)
        source.withUnsafeBufferPointer { source in
            result.withUnsafeMutableBufferPointer { target in
                let target = target
                Self.concurrent(outputHeight) { y in
                    for x in 0..<outputWidth {
                        var (u, v) = Self.map(matrix, (Double(x) + 0.5) / Double(outputWidth),
                                              (Double(y) + 0.5) / Double(outputHeight))
                        if let perspective { (u, v) = Self.map(perspective, u, v) }
                        let px = (u - 0.5) * orientedWidth / cover
                        let py = (v - 0.5) * orientedHeight / cover
                        u = (cosine * px + sine * py) / orientedWidth + 0.5
                        v = (-sine * px + cosine * py) / orientedHeight + 0.5
                        if flip { u = 1 - u }
                        switch rotation {
                        case 1: (u, v) = (1 - v, u)
                        case 2: (u, v) = (1 - u, 1 - v)
                        case 3: (u, v) = (v, 1 - u)
                        default: break
                        }
                        let o = (y * outputWidth + x) * 4
                        if let filmLens, case let point = SIMD2(u, v) * filmLens.size,
                           filmLens.holds(point) {
                            let from = (point - filmLens.center) * filmLens.scale
                            let film = Self.lensRow(filmLens.table,
                                                    at: hypot(from.x, from.y) / filmLens.half)
                            for c in 0..<3 {
                                // Where this lens put the channel on the film, and the scan's own
                                // lens on the scan.
                                let landed = (filmLens.center + from * film[c]) / filmLens.size
                                var px = (landed.x - 0.5) * Double(width)
                                var py = (landed.y - 0.5) * Double(height)
                                var gain: Float = 1
                                if let lensTable {
                                    let scan = Self.lensRow(lensTable, at: hypot(px, py) / halfDiagonal)
                                    px *= scan[c]
                                    py *= scan[c]
                                    gain = Float(scan[3])
                                }
                                let sx = Double(width) / 2 + px - 0.5
                                let sy = Double(height) / 2 + py - 0.5
                                var sample = gain * (draft
                                    ? Self.bilinear(source, width, height, c, sx, sy)
                                    : Self.bicubic(source, width, height, c, sx, sy))
                                if film[3] != 1 {
                                    switch filmLens.light {
                                    case .density(let border, let gamma):
                                        sample = FilmLens.exposed(sample, gain: Float(film[3]),
                                                                  border: border[c], gamma: gamma[c])
                                    case .scene: sample *= Float(film[3])
                                    case .none: break
                                    }
                                }
                                target[o + c] = sample
                            }
                            target[o + 3] = 1
                            continue
                        }
                        guard let lensTable else {
                            let sx = u * Double(width) - 0.5
                            let sy = v * Double(height) - 0.5
                            if draft {
                                for c in 0..<4 {
                                    target[o + c] = Self.bilinear(source, width, height, c, sx, sy)
                                }
                            } else {
                                Self.bicubicRGBA(source, width, height, sx, sy, into: target, at: o)
                            }
                            continue
                        }
                        // Each channel from its own radius: lateral chroma is a per-channel scale.
                        let lx = (u - 0.5) * Double(width), ly = (v - 0.5) * Double(height)
                        let row = Self.lensRow(lensTable, at: hypot(lx, ly) / halfDiagonal)
                        let gain = Float(row[3])
                        for c in 0..<3 {
                            let ratio = row[c]
                            let sx = Double(width) / 2 + lx * ratio - 0.5
                            let sy = Double(height) / 2 + ly * ratio - 0.5
                            let sample = draft
                                ? Self.bilinear(source, width, height, c, sx, sy)
                                : Self.bicubic(source, width, height, c, sx, sy)
                            target[o + c] = sample * gain
                        }
                        target[o + 3] = 1
                    }
                }
            }
        }
        return result
    }

    @inline(__always)
    static func catmullRomWeights(_ t: Float) -> (Float, Float, Float, Float) {
        let t2 = t * t
        let t3 = t2 * t
        return (
            -0.5 * t3 + t2 - 0.5 * t,
             1.5 * t3 - 2.5 * t2 + 1.0,
            -1.5 * t3 + 2.0 * t2 + 0.5 * t,
             0.5 * t3 - 0.5 * t2
        )
    }

    /// 4×4 Catmull-Rom bicubic sampling for all 4 channels at once. Preserves micro-contrast and
    /// fine grain during crop, straighten, and perspective transforms, while remaining exact 1:1
    /// passthrough on integer pixel centers.
    @inline(__always)
    static func bicubicRGBA(_ source: UnsafeBufferPointer<Float>, _ width: Int, _ height: Int,
                            _ x: Double, _ y: Double,
                            into target: UnsafeMutableBufferPointer<Float>, at o: Int) {
        let sx = min(max(x, 0), Double(width - 1)), sy = min(max(y, 0), Double(height - 1))
        let ix = Int(sx), iy = Int(sy)
        let fx = Float(sx - Double(ix)), fy = Float(sy - Double(iy))
        if fx < 1e-6 && fy < 1e-6 {
            let src = (iy * width + ix) * 4
            target[o] = source[src]
            target[o + 1] = source[src + 1]
            target[o + 2] = source[src + 2]
            target[o + 3] = source[src + 3]
            return
        }
        let maxX = width - 1, maxY = height - 1
        let x0 = max(ix - 1, 0), x1 = ix, x2 = min(ix + 1, maxX), x3 = min(ix + 2, maxX)
        let y0 = max(iy - 1, 0), y1 = iy, y2 = min(iy + 1, maxY), y3 = min(iy + 2, maxY)
        let (wx0, wx1, wx2, wx3) = catmullRomWeights(fx)
        let (wy0, wy1, wy2, wy3) = catmullRomWeights(fy)
        let r0 = y0 * width, r1 = y1 * width, r2 = y2 * width, r3 = y3 * width
        let p00 = (r0 + x0) * 4, p01 = (r0 + x1) * 4, p02 = (r0 + x2) * 4, p03 = (r0 + x3) * 4
        let p10 = (r1 + x0) * 4, p11 = (r1 + x1) * 4, p12 = (r1 + x2) * 4, p13 = (r1 + x3) * 4
        let p20 = (r2 + x0) * 4, p21 = (r2 + x1) * 4, p22 = (r2 + x2) * 4, p23 = (r2 + x3) * 4
        let p30 = (r3 + x0) * 4, p31 = (r3 + x1) * 4, p32 = (r3 + x2) * 4, p33 = (r3 + x3) * 4
        for c in 0..<3 {
            let v0 = source[p00 + c] * wx0 + source[p01 + c] * wx1 + source[p02 + c] * wx2 + source[p03 + c] * wx3
            let v1 = source[p10 + c] * wx0 + source[p11 + c] * wx1 + source[p12 + c] * wx2 + source[p13 + c] * wx3
            let v2 = source[p20 + c] * wx0 + source[p21 + c] * wx1 + source[p22 + c] * wx2 + source[p23 + c] * wx3
            let v3 = source[p30 + c] * wx0 + source[p31 + c] * wx1 + source[p32 + c] * wx2 + source[p33 + c] * wx3
            var val = v0 * wy0 + v1 * wy1 + v2 * wy2 + v3 * wy3
            // Prevent negative-radiance ringing below 0 when the inner 2×2 neighborhood is non-negative.
            if val < 0 {
                let lo = min(min(source[p11 + c], source[p12 + c]), min(source[p21 + c], source[p22 + c]))
                if lo >= 0 { val = 0 }
            }
            target[o + c] = val
        }
        target[o + 3] = 1
    }

    @inline(__always)
    static func bicubic(_ source: UnsafeBufferPointer<Float>, _ width: Int, _ height: Int,
                        _ c: Int, _ x: Double, _ y: Double) -> Float {
        let sx = min(max(x, 0), Double(width - 1)), sy = min(max(y, 0), Double(height - 1))
        let ix = Int(sx), iy = Int(sy)
        let fx = Float(sx - Double(ix)), fy = Float(sy - Double(iy))
        if fx < 1e-6 && fy < 1e-6 { return source[(iy * width + ix) * 4 + c] }
        let maxX = width - 1, maxY = height - 1
        let x0 = max(ix - 1, 0), x1 = ix, x2 = min(ix + 1, maxX), x3 = min(ix + 2, maxX)
        let y0 = max(iy - 1, 0), y1 = iy, y2 = min(iy + 1, maxY), y3 = min(iy + 2, maxY)
        let (wx0, wx1, wx2, wx3) = catmullRomWeights(fx)
        let (wy0, wy1, wy2, wy3) = catmullRomWeights(fy)
        @inline(__always) func row(_ ry: Int) -> Float {
            let base = ry * width
            return source[(base + x0) * 4 + c] * wx0
                 + source[(base + x1) * 4 + c] * wx1
                 + source[(base + x2) * 4 + c] * wx2
                 + source[(base + x3) * 4 + c] * wx3
        }
        var val = row(y0) * wy0 + row(y1) * wy1 + row(y2) * wy2 + row(y3) * wy3
        if val < 0 {
            let r1 = y1 * width, r2 = y2 * width
            let lo = min(min(source[(r1 + x1) * 4 + c], source[(r1 + x2) * 4 + c]),
                         min(source[(r2 + x1) * 4 + c], source[(r2 + x2) * 4 + c]))
            if lo >= 0 { val = 0 }
        }
        return val
    }

    @inline(__always)
    static func bilinear(_ source: UnsafeBufferPointer<Float>, _ width: Int, _ height: Int,
                         _ c: Int, _ x: Double, _ y: Double) -> Float {
        let sx = min(max(x, 0), Double(width - 1)), sy = min(max(y, 0), Double(height - 1))
        let ix = Int(sx), iy = Int(sy)
        let fx = Float(sx - Double(ix)), fy = Float(sy - Double(iy))
        let nx = min(ix + 1, width - 1), ny = min(iy + 1, height - 1)
        let a = source[(iy * width + ix) * 4 + c], b = source[(iy * width + nx) * 4 + c]
        let d = source[(ny * width + ix) * 4 + c], e = source[(ny * width + nx) * 4 + c]
        return (a + (b - a) * fx) * (1 - fy) + (d + (e - d) * fx) * fy
    }

    static func concurrent(_ iterations: Int, _ body: (Int) -> Void) {
        #if canImport(Dispatch)
        DispatchQueue.concurrentPerform(iterations: iterations, execute: body)
        #else
        for index in 0..<iterations { body(index) }
        #endif
    }
}
