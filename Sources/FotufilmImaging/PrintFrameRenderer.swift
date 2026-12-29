import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// One finishing pass for CPU/Metal developments, canvas, thumbnails and export.
/// Physical geometry stays fixed; a different crop is fitted into the aperture without resampling.
/// It draws on any `PrintFrameCanvas`: Core Graphics on Apple's platforms, plain pixels elsewhere.
public enum PrintFrameRenderer {
    public struct Layout {
        public let size: CGSize
        /// With the origin at the lower left.
        public let imageRect: CGRect
        public let pixelsPerMM: CGFloat
        public let rotated: Bool
    }

    public static func layout(width: Int, height: Int,
                              configuration: PrintFrameConfiguration,
                              edge: UnexposedEdge.Margins? = nil) -> Layout {
        let p = PrintFramePlacement.layout(width: width, height: height, configuration: configuration,
                                           edge: edge)
        return Layout(size: CGSize(width: p.size.width, height: p.size.height),
                      imageRect: CGRect(x: p.image.x, y: p.image.y, width: p.image.width, height: p.image.height),
                      pixelsPerMM: p.scale, rotated: p.rotated)
    }

    /// Where the parts of a frame go around a developed picture of `width` × `height`.
    struct Composition {
        let configuration: PrintFrameConfiguration
        let placement: Layout
        /// How far the developed picture reaches beyond the photograph.
        let film: UnexposedEdge.Margins
        /// Whether the developed picture is a Film Border's whole strip, the frame's canvas.
        let isStrip: Bool
        var width: Int { Int(placement.size.width) }
        var height: Int { Int(placement.size.height) }
        /// 135 exposed to its edges in a medium-format camera: the picture lies under the edge
        /// printing and is punched with the perforations, so it goes down first.
        var exposed: Bool { configuration.geometry?.exposesEdges == true }

        /// Every frame takes the developed photograph, or a developed piece of film larger than the
        /// aperture (`UnexposedEdge`) and how far it reaches beyond the photograph on each side,
        /// `edge`. The Emulsion Border requires that piece. A Film Border given one takes its whole
        /// developed strip (`PrintFramePlacement.filmStrip`) and punches and letters it; without one
        /// it draws the rebate in the stock's colours.
        init?(width: Int, height: Int, configuration: PrintFrameConfiguration, edge: UnexposedEdge.Margins?) {
            let band = configuration.frame == .emulsion || configuration.frame.showsFilmStrip ? edge : nil
            if configuration.frame == .emulsion, band == nil { return nil }
            film = band ?? UnexposedEdge.Margins(left: 0, right: 0, top: 0, bottom: 0)
            isStrip = band != nil && configuration.frame.showsFilmStrip
            let photoWidth = width - film.left - film.right, photoHeight = height - film.top - film.bottom
            guard photoWidth > 0, photoHeight > 0 else { return nil }
            self.configuration = configuration
            placement = layout(width: photoWidth, height: photoHeight, configuration: configuration, edge: band)
            if isStrip, width != self.width || height != self.height { return nil }
        }
    }

    /// Draws the frame around `picture`, developed as the composition was laid out for.
    static func draw<Canvas: PrintFrameCanvas>(_ composition: Composition, around picture: Canvas.Picture,
                                               on canvas: Canvas) {
        let configuration = composition.configuration, placement = composition.placement
        let film = composition.film, isStrip = composition.isStrip, exposed = composition.exposed
        func place() {
            canvas.place(picture, x: Int(placement.imageRect.minX) - film.left,
                         y: Int(placement.imageRect.minY) - film.bottom)
        }
        let material = materialGeometry(configuration)
        // The card of a slide mount covers the whole canvas, including any sub-pixel sliver
        // outside the rotated millimetre rectangle; its aperture is cut to the base below. The
        // Emulsion Border's film reaches past its carrier, where the paper saw no light: the
        // margin is that paper, as developed.
        canvas.setInk(configuration.slideMount == nil ? .light(configuration.baseRGB) : card)
        if film.carrier > 0 { canvas.setInk(cornerOf: picture) }
        canvas.fill(CGRect(origin: .zero, size: placement.size))
        if isStrip || exposed { place() }
        if isStrip, configuration.frame == .filmPositive {
            // The inverted scan's black point sits just past the developed base, so the film
            // stands a little above the open holes, its grain kept. The scan sets it once for
            // the whole strip: film that saw no light reads as the rebate inside the gate too,
            // and the gate's own soft, rounded edge stays the only edge.
            canvas.liftBlackPoint(by: configuration.baseRGB)
        }
        canvas.save()
        enterMaterial(canvas, placement, material.size)
        if configuration.frame == .emulsion || configuration.frame.isPlainMount
            || configuration.canvas != nil {
            // The base fill is the whole mount or canvas; the Emulsion Border's band is part of
            // the film that goes down below.
        } else if let mount = configuration.slideMount {
            drawSlideMount(on: canvas, mount: mount, base: .light(configuration.baseRGB))
        } else if let sheet = configuration.sheet {
            let photo = photoRect(placement, material: material.size)
            if sheet.rebateMM > 0 {
                drawCarrierRebate(on: canvas, around: photo, width: sheet.rebateMM,
                                  ink: .light(configuration.rebateRGB))
            }
            if configuration.hasLustre {
                drawLustre(on: canvas, size: material.size,
                           excluding: photo.insetBy(dx: -sheet.rebateMM, dy: -sheet.rebateMM))
            }
        } else if let geometry = configuration.geometry {
            drawMarkings(on: canvas, configuration, geometry, isStrip: isStrip)
            let cutout = PrintFrameInk.light(configuration.cutoutRGB)
            drawPerforations(on: canvas, geometry: geometry, cutout: cutout)
            if geometry.isSheet, let code = configuration.sheetNotches {
                drawNotches(on: canvas, size: material.size, code: code, cutout: cutout)
            }
        }
        canvas.restore()
        if !isStrip, !exposed {
            place()
            punchPicture(on: canvas, placement: placement, configuration: configuration)
        }
    }

    /// Lays `original` in the photograph's aperture of the finished frame on `canvas` for
    /// press-to-compare, keeping the finished border, developed emulsion strip, paper texture and
    /// markings steady so only the picture transitions.
    static func drawComparison<Canvas: PrintFrameCanvas>(_ original: Canvas.Picture, on canvas: Canvas,
                                                         placement: Layout,
                                                         configuration: PrintFrameConfiguration) {
        canvas.place(original, x: Int(placement.imageRect.minX), y: Int(placement.imageRect.minY))
        // When the picture runs under the perforations and edge lettering, punch and letter them
        // back over `original` so they stay steady across the transition too.
        if let geometry = configuration.geometry, geometry.exposesEdges {
            canvas.save()
            enterMaterial(canvas, placement, materialGeometry(configuration).size)
            drawMarkings(on: canvas, configuration, geometry, isStrip: false)
            drawPerforations(on: canvas, geometry: geometry, cutout: .light(configuration.cutoutRGB))
            canvas.restore()
        }
        punchPicture(on: canvas, placement: placement, configuration: configuration)
    }

    /// Turns the canvas's pixels into the unrotated material's millimetres.
    private static func enterMaterial(_ canvas: some PrintFrameCanvas, _ placement: Layout, _ size: CGSize) {
        canvas.scale(by: Double(placement.pixelsPerMM))
        if placement.rotated {
            canvas.translate(x: Double(size.height), y: 0)
            canvas.turn(clockwise: false)
        }
    }

    /// The edge printing and the DX barcode. On a developed strip a negative's letters pass a share
    /// of the rebate's light, grain and glow included; lighter letters are laid over the dark
    /// rebate. Over a picture exposed to the edges the edge printer's exposure adds to the camera's,
    /// and the denser of the two develops, nearly: a negative's letters darken it, lighter letters
    /// lighten.
    private static func drawMarkings(on canvas: some PrintFrameCanvas, _ configuration: PrintFrameConfiguration,
                                     _ geometry: FilmBorderGeometry, isStrip: Bool) {
        func marking(_ rgb: SIMD3<Float>, _ transmission: SIMD3<Float>?) -> (PrintFrameInk, PrintFrameBlend) {
            if geometry.exposesEdges { return (.light(rgb), transmission == nil ? .lighten : .darken) }
            let shared = isStrip ? transmission : nil
            return (.light(shared ?? rgb), !isStrip ? .normal : shared == nil ? .screen : .multiply)
        }
        if let printing = configuration.edgePrinting {
            let (ink, blend) = marking(configuration.edgeRGB, configuration.edgeTransmission)
            onStrip(canvas, geometry, blend) {
                for mark in printing.marks {
                    if let letters = markPath(mark, on: canvas) { exposeMark(letters, on: canvas, ink: ink) }
                }
            }
        }
        if !configuration.edgeBars.isEmpty {
            let (ink, blend) = marking(configuration.barcodeRGB, configuration.barcodeTransmission)
            onStrip(canvas, geometry, blend) {
                var path = PrintFramePath()
                for bar in configuration.edgeBars {
                    path.append(.rect(CGRect(x: bar.xMM, y: bar.yMM, width: bar.widthMM, height: bar.heightMM)))
                }
                exposeMark(path, on: canvas, ink: ink)
            }
        }
    }

    /// Cuts the perforations into a picture laid over a drawn strip, where they reach into it.
    private static func punchPicture(on canvas: some PrintFrameCanvas, placement: Layout,
                                     configuration: PrintFrameConfiguration) {
        guard configuration.frame.showsFilmStrip, let geometry = configuration.geometry,
              geometry.perforationsCutPicture else { return }
        canvas.save()
        canvas.clip(to: placement.imageRect)
        enterMaterial(canvas, placement, materialGeometry(configuration).size)
        drawPerforations(on: canvas, geometry: geometry, cutout: .light(configuration.cutoutRGB))
        canvas.restore()
    }

    private static func materialGeometry(_ configuration: PrintFrameConfiguration)
        -> (size: CGSize, aperture: CGRect) {
        let m = PrintFramePlacement.materialGeometry(configuration)
        return (CGSize(width: m.size.width, height: m.size.height),
                CGRect(x: m.aperture.x, y: m.aperture.y, width: m.aperture.width, height: m.aperture.height))
    }

    /// The photograph in unrotated material millimetres.
    private static func photoRect(_ placement: Layout, material size: CGSize) -> CGRect {
        let scale = placement.pixelsPerMM, image = placement.imageRect
        return placement.rotated
            ? CGRect(x: image.minY / scale, y: size.height - image.maxX / scale,
                     width: image.height / scale, height: image.width / scale)
            : CGRect(x: image.minX * (1 / scale), y: image.minY * (1 / scale),
                     width: image.width * (1 / scale), height: image.height * (1 / scale))
    }

    /// A mark's outline in film millimetres, its box filled by the inscription. A frame number's
    /// box is cut for zeros and its digits stand at its right edge, so a 1 stays as narrow as the
    /// printer's instead of stretching to the box.
    static func markPath(_ mark: FilmEdgePrinting.Mark, on canvas: some PrintFrameCanvas) -> PrintFramePath? {
        let box = CGRect(x: mark.xMM, y: mark.yMM, width: mark.widthMM, height: mark.heightMM)
        if mark.text == FilmEdgePrinting.arrow {
            // A thin shaft and a long head, along transport.
            let head = box.maxX - box.height * 3, shaft = box.height * 0.21
            return PrintFramePath(polygon: [
                CGPoint(x: box.minX, y: box.midY - shaft), CGPoint(x: head, y: box.midY - shaft),
                CGPoint(x: head, y: box.minY), CGPoint(x: box.maxX, y: box.midY),
                CGPoint(x: head, y: box.maxY), CGPoint(x: head, y: box.midY + shaft),
                CGPoint(x: box.minX, y: box.midY + shaft)])
        }
        if let dots = mark.dots {
            var path = PrintFramePath()
            let radius = FilmEdgePrinting.dotRadiusMM(heightMM: mark.heightMM)
            for i in stride(from: 0, to: dots.count - 1, by: 2) {
                path.append(.ellipse(CGRect(x: dots[i] - radius, y: dots[i + 1] - radius,
                                            width: 2 * radius, height: 2 * radius)))
            }
            return path
        }
        let wedge: [CGPoint]? = switch mark.text {
        case FilmEdgePrinting.wedgeRight:
            [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.midY), CGPoint(x: box.minX, y: box.maxY)]
        case FilmEdgePrinting.wedgeLeft:
            [CGPoint(x: box.maxX, y: box.minY), CGPoint(x: box.minX, y: box.midY), CGPoint(x: box.maxX, y: box.maxY)]
        case FilmEdgePrinting.barb:
            [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.midY), CGPoint(x: box.minX, y: box.maxY),
             CGPoint(x: box.minX + box.width * 0.25, y: box.midY)]
        default: nil
        }
        if let wedge { return PrintFramePath(polygon: wedge) }
        var path = canvas.letters(mark.text, face: mark.face, spacing: 0)
        guard var bounds = path.bounds else { return nil }
        if mark.spaced == true, mark.text.count > 1, bounds.height > 0 {
            let room = box.width * bounds.height / (box.height * FilmEdgePrinting.spacedLetterWidth) - bounds.width
            path = canvas.letters(mark.text, face: mark.face,
                                  spacing: Double(room) / Double(mark.text.count - 1))
            bounds = path.bounds ?? bounds
        }
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let isNumber = mark.text.range(of: "^[0-9]{1,2}A?$", options: .regularExpression) != nil
        let full = isNumber
            ? canvas.letters(
                mark.text.replacingOccurrences(of: "[0-9]", with: "0", options: .regularExpression),
                face: mark.face, spacing: 0).bounds ?? bounds
            : bounds
        let across = box.width / full.width, down = box.height / bounds.height
        return path.placed(scaleX: Double(across), scaleY: Double(down),
                           x: Double(box.maxX - bounds.width * across + across * -bounds.minX),
                           y: Double(box.minY + down * -bounds.minY))
    }

    /// Draws in the reference strip's coordinates, x along transport and y across it, cut to the
    /// strip. It turns with the perforations when the camera transports vertically; portrait
    /// rotation is outside. Blending in the delivery's encoding stands in for blending light: for a
    /// power-law transfer a product of encoded values is the encoded product of the light.
    private static func onStrip(_ canvas: some PrintFrameCanvas, _ g: FilmBorderGeometry, _ blend: PrintFrameBlend,
                                _ draw: () -> Void) {
        canvas.save()
        canvas.setBlend(blend)
        if !g.horizontalTransport {
            canvas.translate(x: g.widthMM, y: 0)
            canvas.turn(clockwise: false)
        }
        canvas.clip(to: CGRect(x: 0, y: 0, width: g.horizontalTransport ? g.widthMM : g.heightMM,
                               height: g.horizontalTransport ? g.heightMM : g.widthMM))
        draw()
        canvas.restore()
    }

    /// Expose just the mark at a fixed film pitch. A 3 × 3 binomial filter softens its
    /// edges before compositing, without blurring the developed grain or the rest of the strip.
    private static func exposeMark(_ path: PrintFramePath, on canvas: some PrintFrameCanvas, ink: PrintFrameInk) {
        guard let bounds = path.bounds?.insetBy(dx: -0.05, dy: -0.05) else { return }
        let scale: CGFloat = 64 // samples per mm
        let width = Int((bounds.width * scale).rounded(.up)), height = Int((bounds.height * scale).rounded(.up))
        let rect = CGRect(x: bounds.minX, y: bounds.minY, width: CGFloat(width) / scale,
                          height: CGFloat(height) / scale)
        canvas.setInk(ink)
        guard var plate = canvas.plate(of: path, in: rect, samplesPerMM: Double(scale)) else {
            canvas.fill(path)
            return
        }
        let source = plate.samples
        let seed = pcgHash(UInt32(truncatingIfNeeded: Int(rect.midX * scale)))
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                func row(_ j: Int) -> Int {
                    Int(source[j - 1]) + 2 * Int(source[j]) + Int(source[j + 1])
                }
                let sum = row(i - width) + 2 * row(i) + row(i + width)
                // The stock's grain at the print's density, about 0.05 D: the rebate under it is
                // base plus fog and carries almost none.
                let grain = Float(pcgHash(UInt32(i) ^ seed) >> 24) / 255
                plate.samples[i] = UInt8(Float(sum) * (min(1, 0.92 + 0.14 * grain) / 16))
            }
        }
        canvas.fill(rect, through: plate)
    }

    private static func drawPerforations(on canvas: some PrintFrameCanvas, geometry g: FilmBorderGeometry,
                                         cutout: PrintFrameInk) {
        guard let type = g.perforation else { return }
        let hole = type.dimensions
        canvas.save()
        // Put both still and motion perforations in coordinates across/along film transport.
        if g.horizontalTransport {
            canvas.translate(x: 0, y: g.heightMM)
            canvas.turn(clockwise: true)
        }
        let across = g.horizontalTransport ? g.heightMM : g.widthMM
        let along = g.horizontalTransport ? g.widthMM : g.heightMM
        canvas.clip(to: CGRect(x: 0, y: 0, width: across, height: along))
        // 16 mm holes align with the frame line; Super 8 holes align with the frame centre.
        let first = type == .sixteen ? 0 : g.pitchMM / 2
        canvas.setInk(cutout)
        for x in g.rows == 2 ? [hole.edge, across - hole.edge - hole.width] : [hole.edge] {
            var centre = first
            while centre <= along {
                canvas.fill(PrintFramePath(polygon: perforationOutline(
                    x: x, centre: centre, width: hole.width, height: hole.height, radius: hole.radius,
                    bellHowell: type == .bellHowell).map { CGPoint(x: $0.x, y: $0.y) }))
                centre += g.pitchMM
            }
        }
        canvas.restore()
    }

    /// Nominal die in millimetres across and along the film. The browser traces this same
    /// KS rounded rectangle or BH circle with two flats, sampled every 0.04 mm.
    public static func perforationOutline(x: Double, centre: Double, width: Double, height: Double,
                                          radius: Double, bellHowell: Bool) -> [SIMD2<Double>] {
        enum Piece {
            case line(SIMD2<Double>, SIMD2<Double>)
            case arc(SIMD2<Double>, radius: Double, from: Double, to: Double)
            var length: Double {
                switch self {
                case let .line(a, b): return ((b - a) * (b - a)).sum().squareRoot()
                case let .arc(_, r, a0, a1): return r * abs(a1 - a0)
                }
            }
            func point(_ t: Double) -> SIMD2<Double> {
                switch self {
                case let .line(a, b): return a + (b - a) * t
                case let .arc(c, r, a0, a1):
                    let angle = a0 + (a1 - a0) * t
                    return c + SIMD2(cos(angle), sin(angle)) * r
                }
            }
        }
        let y = centre - height / 2
        var pieces: [Piece]
        if bellHowell {
            let r = width / 2, half = height / 2
            let c = SIMD2(x + r, centre)
            let flat = asin(min(1, half / r)), run = r * cos(flat)
            pieces = [.line(SIMD2(c.x - run, c.y - half), SIMD2(c.x + run, c.y - half)),
                      .arc(c, radius: r, from: -flat, to: flat),
                      .line(SIMD2(c.x + run, c.y + half), SIMD2(c.x - run, c.y + half)),
                      .arc(c, radius: r, from: .pi - flat, to: .pi + flat)]
        } else {
            let r = min(radius, width / 2, height / 2)
            pieces = [.line(SIMD2(x + r, y), SIMD2(x + width - r, y)),
                      .arc(SIMD2(x + width - r, y + r), radius: r, from: -.pi / 2, to: 0),
                      .line(SIMD2(x + width, y + r), SIMD2(x + width, y + height - r)),
                      .arc(SIMD2(x + width - r, y + height - r), radius: r, from: 0, to: .pi / 2),
                      .line(SIMD2(x + width - r, y + height), SIMD2(x + r, y + height)),
                      .arc(SIMD2(x + r, y + height - r), radius: r, from: .pi / 2, to: .pi),
                      .line(SIMD2(x, y + height - r), SIMD2(x, y + r)),
                      .arc(SIMD2(x + r, y + r), radius: r, from: .pi, to: 3 * .pi / 2)]
        }
        var outline: [SIMD2<Double>] = []
        for piece in pieces where piece.length > 0 {
            let steps = max(1, Int((piece.length / 0.04).rounded(.up)))
            for step in 0..<steps { outline.append(piece.point(Double(step) / Double(steps))) }
        }
        return outline
    }

    private static func drawNotches(on canvas: some PrintFrameCanvas, size: CGSize, code: SheetFilmNotchCode,
                                    cutout: PrintFrameInk) {
        // The code occupies the upper right edge when the sheet is upright, emulsion facing us.
        // Manufacturer diagrams specify shapes/order, not absolute dimensions: a 20 mm code
        // span and 10 mm corner setback are presentation conventions, documented as such.
        let span: CGFloat = 20
        let start = size.width - 10 - span
        canvas.setInk(cutout)
        for notch in code.notches {
            canvas.fill(PrintFramePath(ellipse: CGRect(
                x: start + CGFloat(notch.position) * span, y: size.height - CGFloat(notch.depth) * span,
                width: CGFloat(notch.width) * span, height: CGFloat(notch.depth) * span * 2)))
        }
    }

    /// The clear rebate of the negative, exposed through a carrier filed wider than its
    /// aperture. Hand filing leaves a slightly uneven outer edge; the inner edge is the
    /// camera gate and stays straight. The line prints at the paper's maximum density.
    private static func drawCarrierRebate(on canvas: some PrintFrameCanvas, around photo: CGRect,
                                          width: Double, ink: PrintFrameInk) {
        let outer = photo.insetBy(dx: -width, dy: -width), width = CGFloat(width)
        let corners = [CGPoint(x: outer.minX, y: outer.minY), CGPoint(x: outer.maxX, y: outer.minY),
                       CGPoint(x: outer.maxX, y: outer.maxY), CGPoint(x: outer.minX, y: outer.maxY)]
        let normals = [CGPoint(x: 0, y: -1), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: -1, y: 0)]
        let step: CGFloat = 0.5
        var points: [CGPoint] = []
        for side in 0..<4 {
            let from = corners[side], to = corners[(side + 1) % 4], normal = normals[side]
            let length = abs(to.x - from.x) + abs(to.y - from.y)
            let count = max(2, Int((length / step).rounded(.up)))
            for i in 0...count {
                let t = CGFloat(i) / CGFloat(count)
                // Displacement is normal to the side, in millimetres, bounded to a quarter
                // of the rebate so the line never closes over the photograph.
                let along = Float(length * t)
                let wobble = CGFloat(filingNoise(along * 0.35, Float(side) * 7.3, seed: 409)
                                     + 0.4 * filingNoise(along * 1.6, Float(side) * 3.1, seed: 613))
                let amount = min(max(wobble * 0.22, -width * 0.25), width * 0.25)
                points.append(CGPoint(x: from.x + (to.x - from.x) * t + normal.x * amount,
                                      y: from.y + (to.y - from.y) * t + normal.y * amount))
            }
        }
        canvas.setInk(ink)
        canvas.fill(PrintFramePath(polygon: points))
    }

    /// Smooth value noise in about -1...1 for the filed carrier's hand-worked edge.
    private static func filingNoise(_ x: Float, _ y: Float, seed: UInt32) -> Float {
        let ix = Int32(floor(x)), iy = Int32(floor(y))
        let fx = x - Float(ix), fy = y - Float(iy)
        let u = fx * fx * (3 - 2 * fx), v = fy * fy * (3 - 2 * fy)
        func sample(_ a: Int32, _ b: Int32) -> Float {
            var n = UInt32(bitPattern: a) &* 374_761_393
                &+ UInt32(bitPattern: b) &* 668_265_263 &+ seed &* 1_013_904_223
            n = (n ^ (n >> 13)) &* 1_274_126_177
            n ^= n >> 16
            return Float(n & 0xFFFF) / 32767.5 - 1
        }
        let a = sample(ix, iy), b = sample(ix &+ 1, iy)
        let c = sample(ix, iy &+ 1), d = sample(ix &+ 1, iy &+ 1)
        return (a + (b - a) * u) * (1 - v) + (c + (d - c) * u) * v
    }

    /// The rounded aperture cut through a plain white card mount. The transparency's rebate
    /// shows through it around a nonmatching crop.
    private static func drawSlideMount(on canvas: some PrintFrameCanvas, mount: SlideMountGeometry,
                                       base: PrintFrameInk) {
        let aperture = CGRect(x: (mount.mountMM - mount.apertureWidth) / 2,
                              y: (mount.mountMM - mount.apertureHeight) / 2,
                              width: mount.apertureWidth, height: mount.apertureHeight)
        canvas.save()
        canvas.clip(to: PrintFramePath(rect: aperture, cornerRadius: mount.cornerRadiusMM))
        canvas.setInk(base)
        canvas.fill(aperture)
        // The aperture is die-cut through card of finite thickness: a faint shadow on the
        // film along the upper and left edges. A presentation choice, not a measured mount.
        canvas.setInk(.shade(white: 0, alpha: 0.18))
        canvas.fill(CGRect(x: aperture.minX, y: aperture.maxY - 0.35, width: aperture.width, height: 0.35))
        canvas.fill(CGRect(x: aperture.minX, y: aperture.minY, width: 0.35, height: aperture.height))
        canvas.restore()
    }

    /// A neutral white card, the common colour of cardboard and plastic mounts.
    private static let card = PrintFrameInk.light(SIMD3(repeating: 0.86))

    private static func drawLustre(on canvas: some PrintFrameCanvas, size: CGSize, excluding photo: CGRect) {
        // Fine resin-coated stipple, never cotton fibres or deckled paper. The visible finish
        // is a restrained procedural approximation, not measured surface microtopography.
        var random = MaterialRandom()
        canvas.setInk(.shade(white: 0.12, alpha: 0.035))
        let pitch: CGFloat = 0.17
        var y: CGFloat = 0
        while y < size.height {
            var x: CGFloat = 0
            while x < size.width {
                let point = CGPoint(x: x + random.next() * pitch, y: y + random.next() * pitch)
                if !photo.contains(point) {
                    canvas.fill(PrintFramePath(ellipse: CGRect(x: point.x, y: point.y, width: 0.065, height: 0.065)))
                }
                x += pitch
            }
            y += pitch
        }
    }

    private struct MaterialRandom {
        var state: UInt64 = 0x5052494E54534854
        mutating func next() -> CGFloat {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat(state >> 40) / CGFloat(1 << 24)
        }
    }
}
