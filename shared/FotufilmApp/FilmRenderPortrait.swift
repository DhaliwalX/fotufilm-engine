import CoreGraphics
import CoreImage
import Foundation

#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// Portrait mode: the photograph taken again through another lens, before the film is exposed. The
/// keys are the ones a desktop edit stores under `portrait`.
struct PortraitEdit: Codable, Equatable, Sendable {
    /// How closely the depth model looks.
    enum Effort: String, Codable, CaseIterable, Sendable { case fast, fine }

    var enabled = false
    /// A lens file's name without its extension; nil is the first.
    var lens: String?
    /// Nil is wide open.
    var aperture: Double?
    /// A unit point of the photograph as decoded, from its top left, before any geometry; nil finds
    /// the subject.
    var focus: [Double]?
    /// A depth model's `id`; nil is the default. This app has one, and keeps what a desktop chose.
    var model: String?
    /// Nil is the model's own default.
    var effort: Effort?
    /// The 35 mm equivalent the photograph was taken at, where its file does not say or is wrong.
    var focalLength: Double?
    /// How far around outlines the photograph's colours decide what belongs to the near side, 0 to 1;
    /// nil is the usual, halfway.
    var edges: Double?

    static let usualEdges = 0.5

    init() {}

    private enum CodingKeys: String, CodingKey { case enabled, lens, aperture, focus, model, effort, focalLength, edges }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        lens = try c.decodeIfPresent(String.self, forKey: .lens)
        aperture = try c.decodeIfPresent(Double.self, forKey: .aperture).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        focus = try c.decodeIfPresent([Double].self, forKey: .focus)
            .flatMap { $0.count == 2 && $0.allSatisfy { (0...1).contains($0) } ? $0 : nil }
        model = try c.decodeIfPresent(String.self, forKey: .model)
        effort = try c.decodeIfPresent(String.self, forKey: .effort).flatMap(Effort.init(rawValue:))
        focalLength = try c.decodeIfPresent(Double.self, forKey: .focalLength).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        edges = try c.decodeIfPresent(Double.self, forKey: .edges).flatMap { (0...1).contains($0) ? $0 : nil }
    }

    var focusPoint: CGPoint? {
        get { focus.map { CGPoint(x: $0[0], y: $0[1]) } }
        set { focus = newValue.map { [min(max($0.x, 0), 1), min(max($0.y, 0), 1)] } }
    }
}

/// What takes a photograph again through another lens. The app installs it where it has the lenses
/// and a depth model.
protocol FilmRenderPortrait: AnyObject, Sendable {
    /// `request.photograph` through the lens, over the same extent and filled at least where
    /// `request.wanted` asks. Nil when it was given up.
    func picture(_ request: FilmRender.PortraitRequest) throws -> CIImage?
    /// The distances instead, near light and far dark, with what the lens holds sharp in colour.
    func distances(_ request: FilmRender.PortraitRequest) throws -> CIImage?
}

extension FilmRender {
    /// A draft follows a hand on a control; the finished quality is a print's.
    enum PortraitQuality: Int, Sendable { case draft, preview, finished }

    struct PortraitRequest {
        /// Scene-linear, as decoded.
        let photograph: CIImage
        let source: PhotoSource
        /// Equal for two requests exactly when the photograph's pixels are, whatever size they were decoded at.
        let decode: SceneKey
        let settings: PortraitEdit
        /// Quarter turns to the right that stand the photograph upright.
        let turns: Int
        /// The part needed, in unit coordinates from the top left.
        let wanted: CGRect
        /// The long edge of the whole photograph at the size it will be seen at.
        let longEdge: Int
        let quality: PortraitQuality
        let context: CIContext
        let colorSpace: CGColorSpace
        let shouldContinue: () -> Bool
        /// Hears how far the picture has come, 0 to 1, and for a print what sets it apart.
        var advanced: (Double, PortraitPrintNote?) -> Void = { _, _ in }
    }

    /// How a print's portrait differs from the preview's, to say while it is made. In English, as
    /// `Stage.title` is.
    enum PortraitPrintNote: String, CaseIterable, Sendable {
        case moreDetail = "Rendering the lens blur in more detail than the preview"
        case smoother = "Rendering the lens blur more smoothly than the preview"
        case same = "Rendering the lens blur"
    }

    enum PortraitFailure: Error { case unavailable }

    private final class PortraitRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var step: (any FilmRenderPortrait)?
        var current: (any FilmRenderPortrait)? {
            get { lock.withLock { step } }
            set { lock.withLock { step = newValue } }
        }
    }
    private static let portraitRegistry = PortraitRegistry()

    /// Without one, a scene with a portrait fails rather than leaving the lens out.
    static func installPortrait(_ step: (any FilmRenderPortrait)?) { portraitRegistry.current = step }
    static var portrait: (any FilmRenderPortrait)? { portraitRegistry.current }

    /// Where each place in a picture comes from in the photograph it was framed from, read off by
    /// framing the photograph's own coordinates.
    struct PictureMap: Sendable {
        private static let cells = 64
        /// Unit coordinates of the photograph, from its top left, at the centres of a grid over the
        /// picture from its top left. Nil where the picture shows nothing.
        private let places: [CGPoint?]

        /// `frame` takes an image over `extent` to the picture's own lattice.
        init?(extent: CGRect, context: CIContext, frame: (CIImage) -> CIImage) {
            guard let coordinates = Self.coordinates(over: extent) else { return nil }
            let framed = frame(coordinates), n = Self.cells
            guard framed.extent.width >= 1, framed.extent.height >= 1, !framed.extent.isInfinite else { return nil }
            let grid = framed.transformed(by: CGAffineTransform(translationX: -framed.extent.minX, y: -framed.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: CGFloat(n) / framed.extent.width, y: CGFloat(n) / framed.extent.height))
            var pixels = [Float](repeating: 0, count: n * n * 4)
            context.render(grid, toBitmap: &pixels, rowBytes: n * 16, bounds: CGRect(x: 0, y: 0, width: n, height: n),
                           format: .RGBAf, colorSpace: nil)
            places = (0..<(n * n)).map { i in
                let weight = CGFloat(pixels[i * 4 + 3])
                return weight < 0.5 ? nil : CGPoint(x: CGFloat(pixels[i * 4]) / weight, y: CGFloat(pixels[i * 4 + 1]) / weight)
            }
            guard places.contains(where: { $0 != nil }) else { return nil }
        }

        /// Red runs along `extent` and green down it, both 0...1 at its edges.
        private static func coordinates(over extent: CGRect) -> CIImage? {
            let n = 32, side = n + 2
            var pixels = [Float16](repeating: 1, count: side * side * 4)
            for y in 0..<side {
                for x in 0..<side {
                    pixels[(y * side + x) * 4] = (Float16(x) - 0.5) / Float16(n)
                    pixels[(y * side + x) * 4 + 1] = (Float16(y) - 0.5) / Float16(n)
                    pixels[(y * side + x) * 4 + 2] = 0
                }
            }
            let data = pixels.withUnsafeBytes { Data($0) }
            let cell = CGSize(width: extent.width / CGFloat(n), height: extent.height / CGFloat(n))
            // Enlarged by the transform alone: `samplingLinear()` holds each cell flat.
            return CIImage(bitmapData: data, bytesPerRow: side * 8, size: CGSize(width: side, height: side),
                           format: .RGBAh, colorSpace: nil)
                .transformed(by: CGAffineTransform(scaleX: cell.width, y: cell.height))
                .transformed(by: CGAffineTransform(translationX: extent.minX - cell.width, y: extent.minY - cell.height))
                .cropped(to: extent)
        }

        private func place(_ x: Int, _ y: Int) -> CGPoint? { places[y * Self.cells + x] }

        /// The photograph's point seen at `point` of the picture, both in unit coordinates from the top left.
        func photograph(at point: CGPoint) -> CGPoint? {
            let n = Self.cells
            let x = point.x * CGFloat(n) - 0.5, y = point.y * CGFloat(n) - 0.5
            let i = min(max(Int(x.rounded(.down)), 0), n - 2), j = min(max(Int(y.rounded(.down)), 0), n - 2)
            guard let a = place(i, j), let b = place(i + 1, j), let c = place(i, j + 1), let d = place(i + 1, j + 1) else {
                return place(min(max(Int(point.x * CGFloat(n)), 0), n - 1), min(max(Int(point.y * CGFloat(n)), 0), n - 1))
            }
            let u = x - CGFloat(i), v = y - CGFloat(j)
            func mix(_ at: KeyPath<CGPoint, CGFloat>) -> CGFloat {
                (a[keyPath: at] * (1 - u) + b[keyPath: at] * u) * (1 - v) + (c[keyPath: at] * (1 - u) + d[keyPath: at] * u) * v
            }
            return CGPoint(x: min(max(mix(\.x), 0), 1), y: min(max(mix(\.y), 0), 1))
        }

        /// Where the picture shows the photograph's `point`; nil where that was cropped away.
        func picture(of point: CGPoint) -> CGPoint? {
            let n = Self.cells
            var best: (x: Int, y: Int, gap: CGFloat)?
            for y in 0..<n {
                for x in 0..<n {
                    guard let p = place(x, y) else { continue }
                    let gap = hypot(p.x - point.x, p.y - point.y)
                    if gap < best?.gap ?? .infinity { best = (x, y, gap) }
                }
            }
            guard let best, let here = place(best.x, best.y) else { return nil }
            // One step along the picture's own axes from the nearest place.
            let (i, j) = (min(max(best.x, 1), n - 2), min(max(best.y, 1), n - 2))
            guard let left = place(i - 1, best.y), let right = place(i + 1, best.y),
                  let above = place(best.x, j - 1), let below = place(best.x, j + 1) else { return nil }
            let a = (right.x - left.x) / 2, b = (below.x - above.x) / 2
            let c = (right.y - left.y) / 2, d = (below.y - above.y) / 2
            let size = a * d - b * c
            guard abs(size) > 1e-12 else { return nil }
            let (dx, dy) = (point.x - here.x, point.y - here.y)
            let x = (CGFloat(best.x) + 0.5 + (d * dx - b * dy) / size) / CGFloat(n)
            let y = (CGFloat(best.y) + 0.5 + (a * dy - c * dx) / size) / CGFloat(n)
            guard (-0.01...1.01).contains(x), (-0.01...1.01).contains(y) else { return nil }
            return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
        }

        /// The part of the photograph the picture shows, in unit coordinates.
        var shown: CGRect {
            let seen = places.compactMap { $0 }
            let xs = seen.map(\.x), ys = seen.map(\.y)
            // The grid's outer places stand half a cell inside the picture's edge.
            let edge = Self.spread(places)
            let box = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
            return box.insetBy(dx: -edge, dy: -edge).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        }

        /// The farthest two neighbouring places stand apart.
        private static func spread(_ places: [CGPoint?]) -> CGFloat {
            var most: CGFloat = 0
            for y in 0..<cells {
                for x in 0..<cells {
                    guard let p = places[y * cells + x] else { continue }
                    if x + 1 < cells, let q = places[y * cells + x + 1] { most = max(most, hypot(q.x - p.x, q.y - p.y)) }
                    if y + 1 < cells, let q = places[(y + 1) * cells + x] { most = max(most, hypot(q.x - p.x, q.y - p.y)) }
                }
            }
            return most
        }

        /// How many of the picture's pixels stand on one of the photograph's where they stand closest,
        /// for a photograph of `photograph` pixels shown in a picture of `picture`.
        func density(photograph: CGSize, picture: CGSize) -> CGFloat {
            let n = Self.cells
            var most: CGFloat = 0
            func add(_ p: CGPoint?, _ q: CGPoint?, _ pixels: CGFloat) {
                guard let p, let q else { return }
                let apart = hypot((q.x - p.x) * photograph.width, (q.y - p.y) * photograph.height)
                if apart > 1e-6 { most = max(most, pixels / apart) }
            }
            for y in 0..<n {
                for x in 0..<n {
                    if x + 1 < n { add(place(x, y), place(x + 1, y), picture.width / CGFloat(n)) }
                    if y + 1 < n { add(place(x, y), place(x, y + 1), picture.height / CGFloat(n)) }
                }
            }
            return most
        }
    }
}

extension FilmRender.Event {
    /// What a print's portrait says of itself while it is being made; nil for everything else.
    var portraitNote: FilmRender.PortraitPrintNote? {
        guard case .advanced(.portrait, _, let detail) = self else { return nil }
        return FilmRender.PortraitPrintNote(rawValue: detail)
    }
}
