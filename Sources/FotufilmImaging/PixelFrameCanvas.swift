import Dispatch
import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// A sample of a picture `PixelFrameCanvas` draws on.
protocol PrintFrameSample {
    static var isLinear: Bool { get }
    var level: Float { get }
    init(level: Float)
}

/// A still colour space's signals, at 8 bits and at 16.
extension UInt8: PrintFrameSample {
    static let isLinear = false
    @inline(__always) var level: Float { Float(self) / 255 }
    @inline(__always) init(level: Float) { self = UInt8(clamp(level, 0, 1) * 255 + 0.5) }
}
extension UInt16: PrintFrameSample {
    static let isLinear = false
    @inline(__always) var level: Float { Float(self) / 65535 }
    @inline(__always) init(level: Float) { self = UInt16(clamp(level, 0, 1) * 65535 + 0.5) }
}

/// Extended-linear Display P3, 1 at display white.
extension Float: PrintFrameSample {
    static let isLinear = true
    @inline(__always) var level: Float { self }
    @inline(__always) init(level: Float) { self = level }
}

/// Opaque RGBA in the canvas's colour space, its first row at the top.
struct PixelPicture<Sample: PrintFrameSample> {
    var pixels: [Sample]
    let width: Int
    let height: Int
}

/// A print frame drawn in Swift alone, for platforms without Core Graphics: antialiased fills,
/// rectangular and outline clips and the few blends `PrintFrameRenderer` lays its marks with.
final class PixelFrameCanvas<Sample: PrintFrameSample>: PrintFrameCanvas {
    let width: Int
    let height: Int
    /// What encoded samples are written in; linear ones are always Display P3.
    let space: StillColorSpace
    private(set) var pixels: [Sample]

    /// The axes, in pixels from the top left. Turns are quarters, so each stays on a pixel axis.
    private struct State {
        var a = 1.0, b = 0.0, c = 0.0, d = 1.0, tx = 0.0, ty = 0.0
        var clip: PixelBox
        var outline: PixelOutline?
        var blend = PrintFrameBlend.normal
        var ink = SIMD3<Float>(repeating: 0)
        var strength: Float = 1
    }
    private var state: State
    private var saved: [State] = []

    init(width: Int, height: Int, space: StillColorSpace = .displayP3) {
        (self.width, self.height, self.space) = (width, height, space)
        pixels = [Sample](repeating: Sample(level: 1), count: width * height * 4)
        // User space starts at the lower left.
        state = State(d: -1, ty: Double(height),
                      clip: PixelBox(left: 0, top: 0, right: Double(width), bottom: Double(height)))
    }

    // MARK: State

    func save() { saved.append(state) }
    func restore() { state = saved.removeLast() }

    func scale(by factor: Double) {
        state.a *= factor
        state.b *= factor
        state.c *= factor
        state.d *= factor
    }

    func translate(x: Double, y: Double) {
        state.tx += state.a * x + state.c * y
        state.ty += state.b * x + state.d * y
    }

    func turn(clockwise: Bool) {
        let (a, b, c, d) = (state.a, state.b, state.c, state.d)
        if clockwise {
            (state.a, state.b, state.c, state.d) = (-c, -d, a, b)
        } else {
            (state.a, state.b, state.c, state.d) = (c, d, -a, -b)
        }
    }

    func clip(to rect: CGRect) { state.clip = state.clip.intersection(device(rect)) }
    func clip(to path: PrintFramePath) { state.outline = PixelOutline(path, device) }

    func setBlend(_ blend: PrintFrameBlend) { state.blend = blend }

    func setInk(_ ink: PrintFrameInk) {
        switch ink {
        case let .light(rgb):
            state.ink = Sample.isLinear ? rgb : space.signal(displayP3: rgb)
            state.strength = 1
        case let .shade(white, alpha):
            state.ink = SIMD3(repeating: Sample.isLinear ? Float(pow(white, 2.2))
                : space == .displayP3 ? Float(white)
                : space.transfer(ColorScience.srgbToLinear(Float(white))))
            state.strength = Float(alpha)
        }
    }

    func setInk(cornerOf picture: PixelPicture<Sample>) {
        let corner = SIMD3(picture.pixels[0].level, picture.pixels[1].level, picture.pixels[2].level)
        state.ink = corner.clamped(lowerBound: .zero, upperBound: .one)
        state.strength = 1
    }

    // MARK: Drawing

    func fill(_ rect: CGRect) {
        let box = state.clip.intersection(device(rect))
        paint(box) { rows, columns, coverage in
            for row in rows {
                let down = box.down(row), line = coverage + (row - rows.lowerBound) * columns.count
                for x in columns { line[x - columns.lowerBound] = down * box.across(x) }
            }
        }
    }

    func fill(_ path: PrintFramePath) {
        let shape = PixelOutline(path, device)
        paint(shape.bounds) { shape.cover(rows: $0, columns: $1, into: $2) }
    }

    func plate(of path: PrintFramePath, in rect: CGRect, samplesPerMM: Double) -> PrintFramePlate? {
        let width = Int((rect.width * samplesPerMM).rounded()), height = Int((rect.height * samplesPerMM).rounded())
        guard width > 0, height > 0 else { return nil }
        let shape = PixelOutline(path) {
            CGPoint(x: ($0.x - rect.minX) * samplesPerMM, y: Double(height) - ($0.y - rect.minY) * samplesPerMM)
        }
        var coverage = [Float](repeating: 0, count: width * height)
        coverage.withUnsafeMutableBufferPointer {
            shape.cover(rows: 0..<height, columns: 0..<width, into: $0.baseAddress!)
        }
        return PrintFramePlate(samples: coverage.map { UInt8($0 * 255 + 0.5) }, width: width, height: height)
    }

    func fill(_ rect: CGRect, through plate: PrintFramePlate) {
        // Each pixel's footprint on the plate, whose own first row is the top of `rect`.
        let state = state, determinant = state.a * state.d - state.b * state.c
        let across = Double(plate.width) / rect.width, down = Double(plate.height) / rect.height
        func onPlate(_ x: Int, _ y: Int) -> (x: Double, y: Double) {
            let (dx, dy) = (Double(x) - state.tx, Double(y) - state.ty)
            return (((state.d * dx - state.c * dy) / determinant - rect.minX) * across,
                    (rect.maxY - (state.a * dy - state.b * dx) / determinant) * down)
        }
        plate.samples.withUnsafeBufferPointer { samples in
            let samples = samples
            paint(device(rect)) { rows, columns, coverage in
                for row in rows {
                    let line = coverage + (row - rows.lowerBound) * columns.count
                    for x in columns {
                        let p = onPlate(x, row), q = onPlate(x + 1, row + 1)
                        line[x - columns.lowerBound] = Self.mean(
                            samples, plate.width, plate.height,
                            PixelBox(left: min(p.x, q.x), top: min(p.y, q.y), right: max(p.x, q.x), bottom: max(p.y, q.y)))
                    }
                }
            }
        }
    }

    /// The plate's mean over a footprint, or between its samples where the footprint is smaller
    /// than one: at least a sample wide about the same centre, the mean interpolates.
    private static func mean(_ samples: UnsafeBufferPointer<UInt8>, _ width: Int, _ height: Int,
                             _ footprint: PixelBox) -> Float {
        let growX = max(0, 1 - (footprint.right - footprint.left)) / 2
        let growY = max(0, 1 - (footprint.bottom - footprint.top)) / 2
        let box = PixelBox(left: footprint.left - growX, top: footprint.top - growY,
                           right: footprint.right + growX, bottom: footprint.bottom + growY)
        let inside = box.intersection(PixelBox(left: 0, top: 0, right: Double(width), bottom: Double(height)))
        guard !inside.isEmpty else { return 0 }
        var sum: Float = 0
        for row in inside.rows {
            var line: Float = 0
            for x in inside.columns { line += inside.across(x) * Float(samples[row * width + x]) }
            sum += line * inside.down(row)
        }
        return sum / Float((box.right - box.left) * (box.bottom - box.top) * 255)
    }

    func letters(_ text: String, face: FilmEdgePrinting.Face?, spacing: Double) -> PrintFramePath {
        PrintFrameLettering.openPath(text, face: face, spacing: spacing)
    }

    func place(_ picture: PixelPicture<Sample>, x: Int, y: Int) {
        if x == 0, y == 0, picture.width == width, picture.height == height {
            pixels = picture.pixels
            return
        }
        let top = height - y - picture.height, (width, height) = (width, height)
        let columns = max(0, -x)..<max(max(0, -x), min(picture.width, width - x))
        pixels.withUnsafeMutableBufferPointer { pixels in
            picture.pixels.withUnsafeBufferPointer { source in
                for row in 0..<picture.height where (0..<height).contains(row + top) && !columns.isEmpty {
                    (pixels.baseAddress! + ((row + top) * width + x + columns.lowerBound) * 4).update(
                        from: source.baseAddress! + (row * picture.width + columns.lowerBound) * 4,
                        count: columns.count * 4)
                }
            }
        }
    }

    func liftBlackPoint(by lift: SIMD3<Float>) {
        let lift = Sample.isLinear ? lift : space.linear(displayP3: lift), space = space
        func lifted(_ light: Float, _ channel: Int) -> Float { light + lift[channel] * max(0, 1 - light) }
        // Encoded levels are few enough to look up.
        let table: [Sample] = Sample.isLinear ? [] : (0..<(3 << 16)).map {
            Sample(level: space.transfer(lifted(space.light(Float($0 & 0xFFFF) / 65535), $0 >> 16)))
        }
        let width = width
        pixels.withUnsafeMutableBufferPointer { pixels in
            let base = pixels.baseAddress!
            Self.bands(0..<height) { rows in
                for i in (rows.lowerBound * width)..<(rows.upperBound * width) {
                    for channel in 0..<3 {
                        let sample = base + i * 4 + channel
                        sample.pointee = Sample.isLinear
                            ? Sample(level: lifted(max(sample.pointee.level, 0), channel))
                            : table[channel << 16 | Int(sample.pointee.level * 65535 + 0.5)]
                    }
                }
            }
        }
    }

    // MARK: Pixels

    private func device(_ p: CGPoint) -> CGPoint {
        CGPoint(x: state.a * p.x + state.c * p.y + state.tx, y: state.b * p.x + state.d * p.y + state.ty)
    }

    private func device(_ r: CGRect) -> PixelBox {
        let p = device(CGPoint(x: r.minX, y: r.minY)), q = device(CGPoint(x: r.maxX, y: r.maxY))
        return PixelBox(left: min(p.x, q.x), top: min(p.y, q.y), right: max(p.x, q.x), bottom: max(p.y, q.y))
    }

    /// Runs `body` over runs of rows, side by side where there are many.
    private static func bands(_ rows: Range<Int>, _ body: (Range<Int>) -> Void) {
        let size = 64, count = (rows.count + size - 1) / size
        guard count > 1 else { return body(rows) }
        DispatchQueue.concurrentPerform(iterations: count) { band in
            let first = rows.lowerBound + band * size
            body(first..<min(first + size, rows.upperBound))
        }
    }

    /// Lays the ink inside the clip, at the coverage `cover` writes for a run of rows and columns.
    private func paint(_ bounds: PixelBox,
                       _ cover: (Range<Int>, Range<Int>, UnsafeMutablePointer<Float>) -> Void) {
        let area = state.clip.intersection(bounds)
        guard !area.isEmpty else { return }
        let state = state, columns = area.columns, width = width
        pixels.withUnsafeMutableBufferPointer { pixels in
            let base = pixels.baseAddress!
            Self.bands(area.rows) { rows in
                let count = rows.count * columns.count
                let coverage = UnsafeMutablePointer<Float>.allocate(capacity: count)
                defer { coverage.deallocate() }
                cover(rows, columns, coverage)
                if let outline = state.outline {
                    let opening = UnsafeMutablePointer<Float>.allocate(capacity: count)
                    defer { opening.deallocate() }
                    outline.cover(rows: rows, columns: columns, into: opening)
                    for i in 0..<count { coverage[i] *= opening[i] }
                }
                for row in rows {
                    Self.lay(coverage + (row - rows.lowerBound) * columns.count, columns, down: state.clip.down(row),
                             state, on: base + row * width * 4)
                }
            }
        }
    }

    @inline(__always)
    private static func lay(_ coverage: UnsafePointer<Float>, _ columns: Range<Int>, down: Float,
                            _ state: State, on line: UnsafeMutablePointer<Sample>) {
        let ink = state.ink, blend = state.blend, strength = state.strength * down
        for x in columns {
            let covered = coverage[x - columns.lowerBound]
            guard covered > 0 else { continue }
            let share = min(covered, 1) * strength * state.clip.across(x)
            for channel in 0..<3 {
                let under = line[x * 4 + channel].level, over = ink[channel]
                let laid: Float
                switch blend {
                case .normal: laid = over
                case .multiply: laid = under * over
                case .screen: laid = under + over - under * over
                case .darken: laid = min(under, over)
                case .lighten: laid = max(under, over)
                }
                line[x * 4 + channel] = Sample(level: under + (laid - under) * share)
            }
        }
    }
}

/// A rectangle of pixels, its edges anywhere within them.
struct PixelBox {
    var left: Double, top: Double, right: Double, bottom: Double

    var isEmpty: Bool { !(left < right && top < bottom) }
    var rows: Range<Int> { Int(top.rounded(.down))..<Int(bottom.rounded(.up)) }
    var columns: Range<Int> { Int(left.rounded(.down))..<Int(right.rounded(.up)) }
    func intersection(_ other: Self) -> Self {
        Self(left: max(left, other.left), top: max(top, other.top),
             right: min(right, other.right), bottom: min(bottom, other.bottom))
    }
    /// How much of a row or a column stands inside.
    @inline(__always) func down(_ row: Int) -> Float {
        Float(max(0, min(bottom, Double(row + 1)) - max(top, Double(row))))
    }
    @inline(__always) func across(_ x: Int) -> Float {
        Float(max(0, min(right, Double(x + 1)) - max(left, Double(x))))
    }
}

/// An outline in pixels from the top left, its curves in lines too short to tell from them.
struct PixelOutline {
    private struct Line {
        var from: SIMD2<Double>, to: SIMD2<Double>
    }
    private var lines: [Line] = []
    private(set) var bounds = PixelBox(left: .infinity, top: .infinity, right: -.infinity, bottom: -.infinity)

    init(_ path: PrintFramePath, _ device: (CGPoint) -> CGPoint) {
        var start = SIMD2<Double>.zero, at = SIMD2<Double>.zero
        func pixel(_ p: CGPoint) -> SIMD2<Double> {
            let q = device(p)
            return SIMD2(q.x, q.y)
        }
        /// How many lines stay within a twentieth of a pixel of a curve bending by `bend`.
        func steps(_ bend: SIMD2<Double>) -> Int {
            min(256, max(1, Int(((bend * bend).sum().squareRoot() / 0.2).squareRoot().rounded(.up))))
        }
        func line(to p: SIMD2<Double>) {
            add(at, p)
            at = p
        }
        func move(to p: SIMD2<Double>) {
            line(to: start)
            (start, at) = (p, p)
        }
        func cubic(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ p: SIMD2<Double>) {
            let from = at, bendA = from - 2 * a + b, bendB = a - 2 * b + p
            let count = steps(3 * SIMD2(max(abs(bendA.x), abs(bendB.x)), max(abs(bendA.y), abs(bendB.y))))
            for i in 1...count {
                let t = Double(i) / Double(count), u = 1 - t
                line(to: u * u * u * from + 3 * u * u * t * a + 3 * u * t * t * b + t * t * t * p)
            }
        }
        /// A quarter ellipse from the current point to `p`, about the corner `corner`.
        func quarter(_ corner: SIMD2<Double>, _ p: SIMD2<Double>) {
            let k = 0.5522847498307936
            cubic(at + (corner - at) * k, p + (corner - p) * k, p)
        }
        func rounded(_ r: CGRect, _ rx: Double, _ ry: Double) {
            func p(_ x: Double, _ y: Double) -> SIMD2<Double> { pixel(CGPoint(x: x, y: y)) }
            let (x0, y0, x1, y1) = (Double(r.minX), Double(r.minY), Double(r.maxX), Double(r.maxY))
            move(to: p(x0 + rx, y0))
            line(to: p(x1 - rx, y0))
            quarter(p(x1, y0), p(x1, y0 + ry))
            line(to: p(x1, y1 - ry))
            quarter(p(x1, y1), p(x1 - rx, y1))
            line(to: p(x0 + rx, y1))
            quarter(p(x0, y1), p(x0, y1 - ry))
            line(to: p(x0, y0 + ry))
            quarter(p(x0, y0), p(x0 + rx, y0))
        }
        for element in path.elements {
            switch element {
            case let .move(p): move(to: pixel(p))
            case let .line(p): line(to: pixel(p))
            case let .quadratic(c, p):
                let from = at, c = pixel(c), p = pixel(p), count = steps(from - 2 * c + p)
                for i in 1...count {
                    let t = Double(i) / Double(count), u = 1 - t
                    line(to: u * u * from + 2 * u * t * c + t * t * p)
                }
            case let .cubic(a, b, p): cubic(pixel(a), pixel(b), pixel(p))
            case .close: line(to: start)
            case let .rect(r): rounded(r, 0, 0)
            case let .ellipse(r): rounded(r, r.width / 2, r.height / 2)
            case let .roundedRect(r, radius): rounded(r, radius, radius)
            }
        }
        line(to: start)
    }

    private mutating func add(_ from: SIMD2<Double>, _ to: SIMD2<Double>) {
        guard from != to else { return }
        bounds.left = min(bounds.left, from.x, to.x)
        bounds.right = max(bounds.right, from.x, to.x)
        bounds.top = min(bounds.top, from.y, to.y)
        bounds.bottom = max(bounds.bottom, from.y, to.y)
        if from.y != to.y { lines.append(Line(from: from, to: to)) }
    }

    /// Writes how much of each pixel the outline covers, `columns.count` to a row. Each line adds the
    /// area to its right, signed by its direction; a running sum along the row is the winding.
    func cover(rows: Range<Int>, columns: Range<Int>, into coverage: UnsafeMutablePointer<Float>) {
        let width = columns.count, right = Double(width)
        coverage.update(repeating: 0, count: rows.count * width)
        func add(_ row: Int, _ x: Int, _ area: Double) {
            if x < width { coverage[row * width + x] += Float(area) }
        }
        let origin = SIMD2(Double(columns.lowerBound), Double(rows.lowerBound))
        for line in lines {
            var (from, to, sign) = (line.from - origin, line.to - origin, 1.0)
            if from.y > to.y { (from, to, sign) = (to, from, -1) }
            guard to.y > 0, from.y < Double(rows.count) else { continue }
            let slope = (to.x - from.x) / (to.y - from.y)
            for row in max(0, Int(from.y))..<min(rows.count, Int(to.y.rounded(.up))) {
                let top = max(from.y, Double(row)), bottom = min(to.y, Double(row + 1))
                guard top < bottom else { continue }
                let xTop = from.x + (top - from.y) * slope, xBottom = from.x + (bottom - from.y) * slope
                let low = min(xTop, xBottom), high = max(xTop, xBottom), rise = (bottom - top) * sign
                if high <= 0 {
                    add(row, 0, rise)
                } else if low >= right {
                    continue
                } else if Int(low.rounded(.down)) == Int(high.rounded(.down)), low >= 0 {
                    // Within one column: what is right of the line's middle, and all of the next ones.
                    let x = Int(low), past = (low + high) / 2 - Double(x)
                    add(row, x, rise * (1 - past))
                    add(row, x + 1, rise * past)
                } else {
                    // Across several: a share of the line in each column.
                    let perColumn = rise / (high - low)
                    if low < 0 { add(row, 0, -low * perColumn) }
                    var x = max(0, Int(low.rounded(.down)))
                    var at = max(low, 0)
                    while at < high, x < width {
                        let end = min(high, Double(x + 1)), part = (end - at) * perColumn
                        let past = (at + end) / 2 - Double(x)
                        add(row, x, part * (1 - past))
                        add(row, x + 1, part * past)
                        (at, x) = (end, x + 1)
                    }
                }
            }
        }
        for row in 0..<rows.count {
            var winding: Float = 0
            let line = coverage + row * width
            for x in 0..<width {
                winding += line[x]
                let covered = abs(winding)
                // Rounding along a row leaves a trace where nothing or everything is covered.
                line[x] = covered < 0.0005 ? 0 : covered > 0.9995 ? 1 : covered
            }
        }
    }
}
