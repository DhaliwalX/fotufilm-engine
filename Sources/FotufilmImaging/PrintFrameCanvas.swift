import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// What `PrintFrameRenderer` draws on. Coordinates have their origin at the lower left, and the
/// developed picture is copied at whole pixels. Core Graphics draws on Apple's platforms
/// (`CoreGraphicsFrameCanvas`) and `PixelFrameCanvas` everywhere else.
protocol PrintFrameCanvas: AnyObject {
    associatedtype Picture

    func save()
    func restore()
    func scale(by factor: Double)
    func translate(x: Double, y: Double)
    /// Turns the axes a quarter: counterclockwise, or clockwise.
    func turn(clockwise: Bool)
    func clip(to rect: CGRect)
    func clip(to path: PrintFramePath)

    func setBlend(_ blend: PrintFrameBlend)
    func setInk(_ ink: PrintFrameInk)
    /// The colour of the picture's corner pixel. A canvas in linear light keeps it within
    /// display white.
    func setInk(cornerOf picture: Picture)
    func fill(_ rect: CGRect)
    func fill(_ path: PrintFramePath)
    /// Lays the ink through a plate of coverage samples, its first row at the top, filling `rect`.
    func fill(_ rect: CGRect, through plate: PrintFramePlate)
    /// A plate of `path` with `rect.origin` at its lower left corner.
    func plate(of path: PrintFramePath, in rect: CGRect, samplesPerMM: Double) -> PrintFramePlate?

    /// The letters of an inscription, 100 units to the em with their baseline at zero (`PrintFrameLettering`).
    func letters(_ text: String, face: FilmEdgePrinting.Face?, spacing: Double) -> PrintFramePath

    /// Replaces the pixels under the picture, its lower left corner at whole pixels.
    func place(_ picture: Picture, x: Int, y: Int)
    /// Raises every pixel by `lift` in linear light, screened so white stays white: the black point
    /// of an inverted scan set a little below its film.
    func liftBlackPoint(by lift: SIMD3<Float>)
}

enum PrintFrameBlend {
    case normal, multiply, screen, darken, lighten
}

enum PrintFrameInk {
    /// Linear Display P3.
    case light(SIMD3<Float>)
    /// An encoded grey laid at part strength.
    case shade(white: Double, alpha: Double)
}

/// 8-bit coverage samples, the first row at the top.
struct PrintFramePlate {
    var samples: [UInt8]
    let width: Int
    let height: Int
}

/// An outline to fill by the nonzero rule.
struct PrintFramePath {
    enum Element {
        case move(CGPoint)
        case line(CGPoint)
        case quadratic(CGPoint, to: CGPoint)
        case cubic(CGPoint, CGPoint, to: CGPoint)
        case close
        case rect(CGRect)
        case ellipse(CGRect)
        case roundedRect(CGRect, radius: Double)
    }
    private(set) var elements: [Element] = []

    init() {}

    init(polygon points: [CGPoint]) { add(polygon: points) }

    init(ellipse rect: CGRect) { elements = [.ellipse(rect)] }

    init(rect: CGRect, cornerRadius: Double) { elements = [.roundedRect(rect, radius: cornerRadius)] }

    mutating func append(_ element: Element) { elements.append(element) }

    mutating func add(polygon points: [CGPoint]) {
        guard let first = points.first else { return }
        elements.append(.move(first))
        for point in points.dropFirst() { elements.append(.line(point)) }
        elements.append(.close)
    }

    /// Each point scaled, then moved. The outlines a mark is made of stay upright.
    func placed(scaleX: Double = 1, scaleY: Double = 1, x: Double, y: Double) -> Self {
        func at(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * scaleX + x, y: p.y * scaleY + y) }
        func at(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX * scaleX + x, y: r.minY * scaleY + y,
                   width: r.width * scaleX, height: r.height * scaleY)
        }
        var out = Self()
        out.elements = elements.map {
            switch $0 {
            case let .move(p): return .move(at(p))
            case let .line(p): return .line(at(p))
            case let .quadratic(c, p): return .quadratic(at(c), to: at(p))
            case let .cubic(a, b, p): return .cubic(at(a), at(b), to: at(p))
            case .close: return .close
            case let .rect(r): return .rect(at(r))
            case let .ellipse(r): return .ellipse(at(r))
            case let .roundedRect(r, radius): return .roundedRect(at(r), radius: radius * scaleX)
            }
        }
        return out
    }

    mutating func add(_ path: Self) { elements += path.elements }

    /// The box the outline itself fills, its curves' control points left out. Nil when empty.
    var bounds: CGRect? {
        var low = CGPoint(x: Double.infinity, y: .infinity), high = CGPoint(x: -Double.infinity, y: -.infinity)
        var at = CGPoint.zero
        func take(_ p: CGPoint) {
            low = CGPoint(x: min(low.x, p.x), y: min(low.y, p.y))
            high = CGPoint(x: max(high.x, p.x), y: max(high.y, p.y))
        }
        for element in elements {
            switch element {
            case let .move(p), let .line(p):
                take(p)
                at = p
            case let .quadratic(c, p):
                take(p)
                for (a, b, d) in [(at.x, c.x, p.x), (at.y, c.y, p.y)] {
                    let bend = a - 2 * b + d
                    if bend != 0, (a - b) / bend > 0, (a - b) / bend < 1 {
                        take(Self.point((a - b) / bend, at, c, p))
                    }
                }
                at = p
            case let .cubic(a, b, p):
                take(p)
                for (p0, p1, p2, p3) in [(at.x, a.x, b.x, p.x), (at.y, a.y, b.y, p.y)] {
                    let q = -p0 + 3 * p1 - 3 * p2 + p3, r = 2 * (p0 - 2 * p1 + p2), s = p1 - p0
                    var roots: [CGFloat] = []
                    if abs(q) < 1e-9 {
                        if r != 0 { roots = [-s / r] }
                    } else if r * r - 4 * q * s >= 0 {
                        let root = (r * r - 4 * q * s).squareRoot()
                        roots = [(-r + root) / (2 * q), (-r - root) / (2 * q)]
                    }
                    for t in roots where t > 0 && t < 1 { take(Self.point(t, at, a, b, p)) }
                }
                at = p
            case .close: break
            case let .rect(r), let .ellipse(r), let .roundedRect(r, _):
                take(CGPoint(x: r.minX, y: r.minY))
                take(CGPoint(x: r.maxX, y: r.maxY))
            }
        }
        guard low.x <= high.x, low.y <= high.y else { return nil }
        return CGRect(x: low.x, y: low.y, width: high.x - low.x, height: high.y - low.y)
    }

    static func point(_ t: CGFloat, _ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> CGPoint {
        let u = 1 - t
        return CGPoint(x: u * u * a.x + 2 * u * t * b.x + t * t * c.x,
                       y: u * u * a.y + 2 * u * t * b.y + t * t * c.y)
    }

    static func point(_ t: CGFloat, _ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> CGPoint {
        let u = 1 - t
        let (i, j, k, l) = (u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t)
        return CGPoint(x: i * a.x + j * b.x + k * c.x + l * d.x, y: i * a.y + j * b.y + k * c.y + l * d.y)
    }
}
