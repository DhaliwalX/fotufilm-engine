import Foundation

/// The film just outside the camera gate, which the Emulsion Border prints around the photograph.
///
/// Nothing about the band is drawn. The photograph's light falls on a piece of film larger than
/// the camera's aperture, and the whole piece is developed and printed as one frame. The lens forms
/// its image — with a diffusion filter's halo, veiling glare, a preflash — over the whole plane;
/// the gate passes it only inside the aperture, softened at the edge by the shadow the lens pupil
/// casts of it. Beyond, the film saw no light, so it prints as whatever the chosen medium makes of
/// unexposed film — base plus fog on a negative, maximum density on a slide — with the stock's own
/// grain; and the frame's light spreads into it through the film's halation and emulsion scatter,
/// as far and in the colour that stock's layers return it.
public enum UnexposedEdge {
    /// Set on the options of a develop of that larger piece of film.
    public struct Develop: Sendable, Equatable {
        /// The unexposed film around the aperture, in pixels of the buffer: the aperture — the
        /// photograph — is the buffer less these, and the film's scale is reckoned from it.
        public var margins: Margins
        /// The photograph's Auto Levels reading, so the frame prints on the photograph's levels
        /// rather than on levels metered over film the gate shaded.
        public var sceneHighlightStops: Float?
        /// The photograph's Auto Levels colour reading, for the same reason.
        public var sceneChannelMedians: SIMD3<Float>?
        /// The photograph's Auto Levels tone reading, for the same reason.
        public var sceneToneStops: SIMD3<Float>?
        /// The lens's f-number on this gauge (`TakingAperture.equivalent(on:)`), which sizes the
        /// gate's shadow. Nil when the picture does not say; the shadow is then drawn at
        /// `referenceFNumber`.
        public var fNumber: Float?

        public init(margins: Margins, sceneHighlightStops: Float? = nil,
                    sceneChannelMedians: SIMD3<Float>? = nil,
                    sceneToneStops: SIMD3<Float>? = nil, fNumber: Float? = nil) {
            self.margins = margins
            self.sceneHighlightStops = sceneHighlightStops
            self.sceneChannelMedians = sceneChannelMedians
            self.sceneToneStops = sceneToneStops
            self.fNumber = fNumber
        }
    }

    /// Distance from the gate edge to the camera's aperture plate, where the gate's shadow forms.
    /// Chosen so the edge is as soft as on developed 135 frames, whose picture edges take 0.11 to
    /// 0.16 mm from 10% to 90%; not a measurement of any one camera. See docs/print-frame-model.md.
    public static let gateSeparationMM: Float = 0.3
    /// The taking aperture the gate's penumbra is drawn for when the picture does not record one.
    /// Each point of the lens's exit pupil casts the gate edge at a different place, so the
    /// shadow's blur is the pupil's cone over the separation: about `gateSeparationMM / fNumber`
    /// across.
    public static let referenceFNumber: Float = 2
    /// The wavelength the gate edge's diffraction is reckoned at, mid-green.
    public static let gateWavelengthMM: Float = 0.000_55

    /// Radius of the pupil's shadow of the gate edge on the film, for a lens at `fNumber` on this
    /// gauge (nil is `referenceFNumber`). A lens wide open throws a soft shadow of the gate and one
    /// stopped down a sharp one, but never sharper than the edge's own Fresnel fringe, about
    /// `sqrt(λ z)` across at the separation `z`. The two widths are added in quadrature, which
    /// approximates convolving the two profiles. At f/2 the fringe widens the shadow by under 1%;
    /// at f/16 it is most of it.
    public static func gateRadiusMM(fNumber: Float? = nil) -> Float {
        let cone = gateSeparationMM / (2 * (fNumber ?? referenceFNumber))
        let fringe = (gateWavelengthMM * gateSeparationMM).squareRoot() / 2
        return (cone * cone + fringe * fringe).squareRoot()
    }

    /// The lens's aperture as the picture's file records it, and the frame it was recorded on.
    public struct TakingAperture: Sendable, Equatable {
        /// The f-number the file records.
        public let fNumber: Float
        /// The frame the camera exposed, where the file measured it.
        public let sensor: SensorFrame?

        /// F-numbers a photographic lens can have. EXIF writes 0 for unknown, and a value outside
        /// this range is a record about something else.
        static let plausibleFNumber: ClosedRange<Float> = 0.7...128

        /// Fails on a missing or implausible f-number, so a file that says nothing believable
        /// leaves the shadow at `referenceFNumber`.
        public init?(fNumber: Float?, sensor: SensorFrame?) {
            guard let fNumber, fNumber.isFinite, Self.plausibleFNumber.contains(fNumber) else { return nil }
            self.fNumber = fNumber
            self.sensor = sensor
        }

        /// The f-number that takes the same picture on `format`, with the same angle of view and
        /// depth of field. That is the cone of light reaching that gauge's gate: the recorded
        /// f-number scaled by the gauge's diagonal over the sensor's. A phone's f/1.8 on a 12 mm
        /// sensor is about f/6.3 on 135. Without a measured sensor the picture is taken to have
        /// been exposed on the gauge itself.
        public func equivalent(on format: FilmFormat) -> Float {
            guard let sensor else { return fNumber }
            let diagonal = (sensor.longSideMM * sensor.longSideMM
                + sensor.shortSideMM * sensor.shortSideMM).squareRoot()
            return fNumber * format.normalFocalLengthMM / diagonal
        }
    }

    /// Radius of the aperture's corners. A camera gate is milled or stamped, not cut with a
    /// square punch, so its corners print rounded. A representative figure read from full-frame
    /// prints, not a measurement of any one camera; see docs/print-frame-model.md.
    public static let gateCornerRadiusMM: Float = 0.15

    /// The enlarger's negative carrier the developed film is printed in. Its opening is filed out
    /// to the film's outer edge, where the band ends; its corners are rounded and its sides worked
    /// by hand a little inside. The carrier stands a step in front of the film, so its edge casts
    /// the shadow of the enlarger's cone of light. Beyond it the paper sees no light and develops
    /// to its own white, in whatever colours the paper's records take there. Representative
    /// figures, read from full-frame prints; see docs/print-frame-model.md.
    public static let carrierCornerRadiusMM: Float = 0.3
    /// Radius of the disc whose shadow the carrier's edge casts.
    public static let carrierShadowRadiusMM: Float = 0.15
    /// How far inside the film's outer edge the filed opening wanders, at most.
    public static let carrierFilingMM: Float = 0.025
    /// The length over which the filing wanders from one way to the other.
    public static let carrierFilingCellMM: Float = 2
    /// Film developed beyond the carrier's opening, so its shadow runs out to the paper's white
    /// inside the developed piece.
    public static var carrierReachMM: Float { carrierShadowRadiusMM + 0.07 }

    /// Displacement into the picture, in pixels. The gate stays fixed on the camera, so the
    /// coordinate runs along each rail from the aperture, independent of crop padding, tile,
    /// grain seed and resolution. One unit is the nominal 0.15 mm corner radius. Full-frame
    /// prints show rails straight to about 0.02 mm with no visible tooth, so it only wanders
    /// slowly and by about 0.01 mm. Keep in sync with gate_rail in Exposure.h
    /// and gateRail in spectral_math.slang.
    private static func gateRail(_ along: Float, corner: Float, side: UInt32) -> Float {
        guard corner > 0 else { return 0 }
        let t = max(along, 0) / max(corner, 1e-6)
        func noise(_ frequency: Float, _ salt: UInt32) -> Float {
            let u = t * frequency
            let cell = u.rounded(.down)
            let f = u - cell
            let key = (side &+ salt) &* 0x9E3779B9
            func sample(_ i: UInt32) -> Float {
                Float(pcgHash(i ^ key) >> 8) * (2 / 16777216) - 1
            }
            let i = UInt32(truncatingIfNeeded: Int64(cell))
            let a = sample(i)
            return a + (sample(i &+ 1) - a) * (f * f * (3 - 2 * f))
        }
        return corner * (0.05 * noise(0.05, 0) + 0.02 * noise(0.35, 4))
    }

    /// Signed distance projected to the nominal pupil shadow, positive outside. A slight
    /// angular misregistration moves opposing rails together. Each bows gently and eases into the
    /// picture over its last millimetre, as the edges of developed 135 frames do, while the
    /// film's varying separation from the gate broadens the shadow towards the middle.
    /// Bound the tilt on panoramic gates. Round the intersection after moving both rails.
    public static func gateDistance(x: Float, y: Float, aperture: (left: Float, top: Float, right: Float,
                                                                    bottom: Float),
                                    corner: Float) -> Float {
        let left = aperture.left - x, right = x - aperture.right
        let top = aperture.top - y, bottom = y - aperture.bottom
        let width = max(aperture.right - aperture.left, 1)
        let height = max(aperture.bottom - aperture.top, 1)
        let u = min(max((right - left) / width, -1), 1)
        let v = min(max((bottom - top) / height, -1), 1)
        let tilt = min(0.0011, 0.32 * corner / max(width, height))
        // Over the last millimetre of each rail the edge eases into the picture by up to about
        // 0.1 mm, a little differently at every corner, before the corner itself turns.
        func ease(_ position: Float, _ length: Float, _ depth: Float) -> Float {
            let near = max(0, 1 - (1 - abs(position)) * length / max(13 * corner, 1e-6))
            return corner * depth * near * near
        }
        let across: Float = u < 0 ? -1 : 1, down: Float = v < 0 ? -1 : 1
        let dx = max(left, right) + (left > right ? 1 : -1) * tilt * height * v
            + corner * (0.10 * v * v - 0.04)
            + ease(v, height, 0.60 + 0.14 * across - 0.10 * down + 0.08 * across * down)
            + gateRail(-top, corner: corner, side: left > right ? 0 : 1)
        let dy = max(top, bottom) + (top > bottom ? -1 : 1) * tilt * width * u
            + corner * (0.15 * u * u - 0.06)
            + ease(u, width, 0.55 - 0.09 * across + 0.12 * down + 0.10 * across * down)
            + gateRail(-left, corner: corner, side: top > bottom ? 2 : 3)
        let separation = 1.21 + 0.13 * u + 0.09 * v - 0.15 * u * u
        return roundedDistance(dx: dx, dy: dy, corner: corner) / separation
    }

    static func roundedDistance(dx: Float, dy: Float, corner: Float) -> Float {
        let qx = dx + corner, qy = dy + corner
        let ox = max(qx, 0), oy = max(qy, 0)
        return (ox * ox + oy * oy).squareRoot() + min(max(qx, qy), 0) - corner
    }

    /// Share of the lens's light that passes the gate edge at `distanceMM` beyond it (negative
    /// inside the aperture), for a lens at `fNumber`. The pupil is a uniform disc, so the edge's shadow is the fraction of
    /// that disc on the open side of a straight line, `(acos(v) - v sqrt(1 - v^2)) / pi` for `v`
    /// the distance in radii. The renderers apply the same law at `gateDistance` (`gate_transmission`),
    /// with acos by Abramowitz and Stegun 4.4.45 so that all of them compute it in the same exact
    /// arithmetic; this is that computation.
    public static func gateTransmission(beyondMM distanceMM: Float, fNumber: Float? = nil) -> Float {
        let u = min(max(distanceMM / gateRadiusMM(fNumber: fNumber), -1), 1)
        let v = abs(u)
        let arc = (1 - v).squareRoot()
            * (1.5707288 + v * (-0.2121144 + v * (0.0742610 + v * -0.0187293)))
        let shaded = max(0, (arc - v * (1 - v * v).squareRoot()) * 0.318309886)
        return u >= 0 ? shaded : 1 - shaded
    }

    /// Unexposed emulsion on each side of the aperture, in millimetres of film, up to the first
    /// thing that is not continuous emulsion: a perforation row, the film's cut edge, or halfway to
    /// the next frame on the roll. In `FilmBorderGeometry` coordinates, x across the film's width
    /// and y along its length.
    public struct Geometry: Equatable, Sendable {
        public let left: Double
        public let right: Double
        public let bottom: Double
        public let top: Double
        public let apertureWidth: Double
        public let apertureHeight: Double

        /// Nil for integral instant film: its white mask covers the emulsion beyond the image.
        public static func preset(_ formatID: String, motionPictureStock: Bool = false) -> Self? {
            guard let film = FilmBorderGeometry.preset(formatID, motionPictureStock: motionPictureStock),
                  !film.isInstant else { return nil }
            var left = film.apertureX
            var right = film.widthMM - film.apertureX - film.apertureWidth
            var bottom = film.apertureY
            var top = film.heightMM - film.apertureY - film.apertureHeight
            // Perforations run along the film's length; the band stops at their inner edge.
            if let hole = film.perforation?.dimensions {
                let perforated = hole.edge + hole.width
                if film.horizontalTransport {
                    bottom -= perforated
                    if film.rows == 2 { top -= perforated }
                } else {
                    // An 8 mm hole reaches into the picture: the film beside it is what is left.
                    left = max(left - perforated, 0.1)
                    if film.rows == 2 { right -= perforated }
                }
            }
            return Self(left: max(left, 0), right: max(right, 0),
                        bottom: max(bottom, 0), top: max(top, 0),
                        apertureWidth: film.apertureWidth, apertureHeight: film.apertureHeight)
        }

        /// The band in whole pixels around a photograph of this size. A photograph standing the
        /// other way from the aperture was taken with the camera turned, so the film turns with it.
        /// The band, and with `carrier` the film beyond the enlarger carrier's opening, which a
        /// negative is printed in: `carrier` pixels past the band on every side. A transparency
        /// is seen whole, with no carrier.
        public func margins(photoWidth: Int, photoHeight: Int, pixelsPerMM: Float,
                            carrier printed: Bool) -> Margins {
            let turned = apertureWidth != apertureHeight && photoWidth != photoHeight
                && (photoWidth > photoHeight) != (apertureWidth > apertureHeight)
            let carrier = printed
                ? max(1, Int((UnexposedEdge.carrierReachMM * pixelsPerMM).rounded(.up))) : 0
            func pixels(_ mm: Double) -> Int { Int((mm * Double(pixelsPerMM)).rounded()) + carrier }
            return turned
                ? Margins(left: pixels(bottom), right: pixels(top), top: pixels(left), bottom: pixels(right),
                          carrier: carrier)
                : Margins(left: pixels(left), right: pixels(right), top: pixels(top), bottom: pixels(bottom),
                          carrier: carrier)
        }
    }

    /// The film's width on each side of the photograph, in pixels: the band, then `carrier` more
    /// beyond the carrier's opening, which is filed out to the band's outer edge. No carrier is 0.
    public struct Margins: Codable, Equatable, Sendable {
        public let left: Int
        public let right: Int
        public let top: Int
        public let bottom: Int
        public let carrier: Int

        public init(left: Int, right: Int, top: Int, bottom: Int, carrier: Int = 0) {
            self.left = left; self.right = right; self.top = top; self.bottom = bottom
            self.carrier = carrier
        }

        /// A request may leave out the carrier, which is then none.
        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(left: try values.decode(Int.self, forKey: .left),
                      right: try values.decode(Int.self, forKey: .right),
                      top: try values.decode(Int.self, forKey: .top),
                      bottom: try values.decode(Int.self, forKey: .bottom),
                      carrier: try values.decodeIfPresent(Int.self, forKey: .carrier) ?? 0)
        }
    }

    /// The lens's image over the larger piece of film: `photo`, interleaved RGBA, in the middle,
    /// continued outward past its edges as the scene beyond them would have been. The world does
    /// not stop at the frame edge — the gate does — so a diffusion filter's halo and the glare
    /// meter near the edge see what they see in the photograph's own develop, and the gate then
    /// shades all of it. `extended` holds `(width + left + right) * (height + top + bottom) * 4`.
    public static func extend(_ photo: UnsafeBufferPointer<Float>, width: Int, height: Int,
                              margins: Margins, into extended: UnsafeMutableBufferPointer<Float>) {
        let outerWidth = width + margins.left + margins.right
        let outerHeight = height + margins.top + margins.bottom
        precondition(photo.count >= width * height * 4
                     && extended.count >= outerWidth * outerHeight * 4)
        ParallelWork.forEach(iterations: outerHeight) { row in
            let source = min(max(row - margins.top, 0), height - 1) * width * 4
            let target = row * outerWidth * 4
            for column in 0..<outerWidth {
                let from = source + min(max(column - margins.left, 0), width - 1) * 4
                let to = target + column * 4
                extended[to] = photo[from]
                extended[to + 1] = photo[from + 1]
                extended[to + 2] = photo[from + 2]
                extended[to + 3] = photo[from + 3]
            }
        }
    }
}

extension UnexposedEdge.Develop {
    /// The develop of a larger piece of film around `photo`, interleaved linear RGBA of
    /// `width` × `height`, for `stock` under `options`: the photograph's own Auto Levels readings,
    /// metered on the photograph alone as its own develop meters it, so the film beyond the gate
    /// does not move them.
    public static func metering(_ photo: UnsafeBufferPointer<Float>, width: Int, height: Int,
                                margins: UnexposedEdge.Margins, stock: FilmStock,
                                options: FotufilmEngine.Options, fNumber: Float? = nil) throws -> Self {
        var stops = options.sceneHighlightStops
        var medians = options.sceneChannelMedians
        var tone = options.sceneToneStops
        let invocation = try FilmEngineInvocation(validating: stock, options: options,
                                                  width: width, height: height, bindsFilmGrain: false)
        if stops == nil, invocation.sceneMeteringActive, let base = photo.baseAddress {
            var measurement = invocation.toneBaseMeasurement()
            measurement.add(linearRGBA: base, rows: 0..<height)
            stops = invocation.sceneHighlightStops(measurement)
            medians = invocation.sceneChannelMedians(measurement)
            tone = invocation.sceneToneStops(measurement)
        }
        return Self(margins: margins, sceneHighlightStops: stops, sceneChannelMedians: medians,
                    sceneToneStops: tone, fNumber: fNumber)
    }
}

extension UnexposedEdge {
    /// `photo` continued past its edges over a larger piece of film (`extend`), as a new buffer.
    public static func extended(_ photo: [Float], width: Int, height: Int, margins: Margins) -> [Float] {
        var film = [Float](repeating: 0, count: (width + margins.left + margins.right)
                                               * (height + margins.top + margins.bottom) * 4)
        photo.withUnsafeBufferPointer { source in
            film.withUnsafeMutableBufferPointer { extend(source, width: width, height: height,
                                                         margins: margins, into: $0) }
        }
        return film
    }
}

extension FotufilmEngine.Options {
    /// Pixels per millimetre of film for a buffer of this size — the one scale every
    /// millimetre-sized stage and backend is sized from. A crop keeps only `frameCoverage` of the
    /// frame's short edge, so the same buffer spans fewer millimetres of emulsion; the floor keeps
    /// a degenerate sliver from asking for unbounded radii.
    public func pixelsPerMM(width: Int, height: Int) -> Float {
        let coverage = min(max(frameCoverage, 0.05), 1)
        return Float(frameShortEdgePixels(width: width, height: height))
            / (format.frameHeightMM * coverage)
    }

    /// Millimetres of film per pixel, in double precision for the layered transport's kernels.
    public func pixelPitchMM(width: Int, height: Int) -> Double {
        Double(format.frameHeightMM * min(max(frameCoverage, 0.05), 1))
            / Double(frameShortEdgePixels(width: width, height: height))
    }

    /// The short edge, in pixels, of the photograph in a buffer of this size: the buffer's own,
    /// or on a larger piece of film the aperture's.
    public func frameShortEdgePixels(width: Int, height: Int) -> Int {
        guard let margins = unexposedEdge?.margins else { return min(width, height) }
        return max(1, min(width - margins.left - margins.right, height - margins.top - margins.bottom))
    }

    /// FOTUFILM_CONFIG_GATE for a buffer of this size: on a larger piece of film, the aperture's
    /// edges in frame pixels and the radius of the pupil's shadow of them in pixels, at the
    /// picture's own aperture; otherwise no gate.
    func gateConfiguration(width: Int, height: Int) -> [Float] {
        guard let edge = unexposedEdge else { return [0, 0, 0, 0, -1] }
        let margins = edge.margins
        return [Float(margins.left), Float(margins.top),
                Float(width - margins.right), Float(height - margins.bottom),
                UnexposedEdge.gateRadiusMM(fNumber: edge.fNumber) * pixelsPerMM(width: width, height: height)]
    }

    /// FOTUFILM_CONFIG_CARRIER for a buffer of this size: on a larger piece of film with a
    /// carrier, its opening, corner, shadow and filing in pixels; otherwise no carrier.
    func carrierConfiguration(width: Int, height: Int) -> [Float] {
        guard let margins = unexposedEdge?.margins, margins.carrier > 0 else {
            return [0, 0, 0, 0, 0, -1, 0, 1]
        }
        let scale = pixelsPerMM(width: width, height: height)
        let reach = Float(margins.carrier)
        let narrowest = Float(min(margins.left, margins.right, margins.top, margins.bottom)) - reach
        return [reach, reach, Float(width) - reach, Float(height) - reach,
                min(UnexposedEdge.carrierCornerRadiusMM * scale, max(narrowest, 0)),
                UnexposedEdge.carrierShadowRadiusMM * scale,
                min(UnexposedEdge.carrierFilingMM * scale, max(narrowest, 0) / 4),
                UnexposedEdge.carrierFilingCellMM * scale]
    }

    /// FOTUFILM_CONFIG_GATE_CORNER: the aperture's corner radius in pixels, no more than half its
    /// short side.
    func gateCornerConfiguration(width: Int, height: Int) -> Float {
        guard unexposedEdge != nil else { return 0 }
        return min(UnexposedEdge.gateCornerRadiusMM * pixelsPerMM(width: width, height: height),
                   Float(frameShortEdgePixels(width: width, height: height)) / 2)
    }
}

extension FilmFormat {
    /// The preset identifier this format was made from, for the gauge's physical geometry.
    public var presetID: String? {
        Self.presets.first { $0.format == self }?.id
    }
}
