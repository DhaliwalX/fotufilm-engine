#if canImport(CoreGraphics)
import Foundation
import CoreGraphics
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// A print frame drawn through Core Graphics.
final class CoreGraphicsFrameCanvas: PrintFrameCanvas {
    let context: CGContext

    init(_ context: CGContext) { self.context = context }

    func save() { context.saveGState() }
    func restore() { context.restoreGState() }
    func scale(by factor: Double) { context.scaleBy(x: factor, y: factor) }
    func translate(x: Double, y: Double) { context.translateBy(x: x, y: y) }
    func turn(clockwise: Bool) { context.rotate(by: clockwise ? -.pi / 2 : .pi / 2) }
    func clip(to rect: CGRect) { context.clip(to: rect) }
    func clip(to path: PrintFramePath) {
        context.addPath(path.cgPath)
        context.clip()
    }

    func setBlend(_ blend: PrintFrameBlend) {
        switch blend {
        case .normal: context.setBlendMode(.normal)
        case .multiply: context.setBlendMode(.multiply)
        case .screen: context.setBlendMode(.screen)
        case .darken: context.setBlendMode(.darken)
        case .lighten: context.setBlendMode(.lighten)
        }
    }

    func setInk(_ ink: PrintFrameInk) {
        switch ink {
        case let .light(rgb):
            context.setFillColor(CGColor(colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
                                         components: [CGFloat(rgb.x), CGFloat(rgb.y), CGFloat(rgb.z), 1])!)
        case let .shade(white, alpha): context.setFillColor(CGColor(gray: white, alpha: alpha))
        }
    }

    func setInk(cornerOf picture: CGImage) {
        guard let space = picture.colorSpace,
              let corner = picture.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1)) else { return }
        var pixel = [Float](repeating: 0, count: 4)
        let drawn = pixel.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 32,
                                          bytesPerRow: 16, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                            | CGBitmapInfo.floatComponents.rawValue
                                            | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            context.setBlendMode(.copy)
            context.draw(corner, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else { return }
        let alpha = max(pixel[3], 1e-6), linear = context.bitsPerComponent == 32
        let rgb = pixel[0..<3].map { CGFloat(linear ? min(max($0 / alpha, 0), 1) : $0 / alpha) }
        guard let color = CGColor(colorSpace: space, components: rgb + [1]) else { return }
        context.setFillColor(color)
    }

    func fill(_ rect: CGRect) { context.fill(rect) }

    func fill(_ path: PrintFramePath) {
        if path.elements.count == 1, case let .ellipse(rect) = path.elements[0] {
            context.fillEllipse(in: rect)
            return
        }
        context.addPath(path.cgPath)
        context.fillPath()
    }

    func plate(of path: PrintFramePath, in rect: CGRect, samplesPerMM: Double) -> PrintFramePlate? {
        let width = Int((rect.width * samplesPerMM).rounded()), height = Int((rect.height * samplesPerMM).rounded())
        guard let plate = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                    bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = plate.data else { return nil }
        plate.scaleBy(x: samplesPerMM, y: samplesPerMM)
        plate.translateBy(x: -rect.minX, y: -rect.minY)
        plate.setFillColor(gray: 1, alpha: 1)
        plate.addPath(path.cgPath)
        plate.fillPath()
        let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height)
        return PrintFramePlate(samples: Array(samples), width: width, height: height)
    }

    func fill(_ rect: CGRect, through plate: PrintFramePlate) {
        guard let provider = CGDataProvider(data: Data(plate.samples) as CFData),
              let mask = CGImage(width: plate.width, height: plate.height, bitsPerComponent: 8, bitsPerPixel: 8,
                                 bytesPerRow: plate.width, space: CGColorSpaceCreateDeviceGray(),
                                 bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                 provider: provider, decode: nil, shouldInterpolate: true,
                                 intent: .defaultIntent) else { return }
        context.saveGState()
        context.clip(to: rect, mask: mask)
        context.fill(rect)
        context.restoreGState()
    }

    func letters(_ text: String, face: FilmEdgePrinting.Face?, spacing: Double) -> PrintFramePath {
        PrintFrameLettering.systemPath(text, face: face, spacing: spacing)
    }

    /// Copies the picture at integer pixel coordinates. The original profile, 16-bit depth and every
    /// developed pixel survive, including P3 and HLG delivery.
    func place(_ picture: CGImage, x: Int, y: Int) {
        context.saveGState()
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(picture, in: CGRect(x: x, y: y, width: picture.width, height: picture.height))
        context.restoreGState()
    }

    func liftBlackPoint(by lift: SIMD3<Float>) {
        guard let data = context.data else { return }
        let row = context.bytesPerRow
        if context.bitsPerComponent == 32 {
            for y in 0..<context.height {
                let line = (data + y * row).assumingMemoryBound(to: Float.self)
                for x in 0..<context.width {
                    for channel in 0..<3 {
                        let light = max(line[x * 4 + channel], 0)
                        line[x * 4 + channel] = light + lift[channel] * max(0, 1 - light)
                    }
                }
            }
            return
        }
        guard context.bitsPerComponent == 16, context.bitsPerPixel == 64, let space = context.colorSpace,
              let table = Self.liftTable(space: space, lift: lift) else { return }
        table.withUnsafeBufferPointer { table in
            for y in 0..<context.height {
                let line = (data + y * row).assumingMemoryBound(to: UInt16.self)
                for x in 0..<context.width {
                    let pixel = line + x * 4
                    // Premultiplied samples: only an opaque one is its own colour.
                    guard UInt16(littleEndian: pixel[3]) == .max else { continue }
                    for channel in 0..<3 {
                        let level = Int(UInt16(littleEndian: pixel[channel]))
                        pixel[channel] = table[channel << 16 | level].littleEndian
                    }
                }
            }
        }
    }

    private struct LiftKey: Hashable {
        let space: CGColorSpace
        let lift: SIMD3<Float>
    }
    private static let liftLock = NSLock()
    nonisolated(unsafe) private static var liftTables: [LiftKey: [UInt16]] = [:]

    /// Each channel's 16-bit level in `space` mapped to its lifted level: three tables of 65536,
    /// read off greys converted to and from linear Display P3, where `lift` is stated.
    private static func liftTable(space: CGColorSpace, lift: SIMD3<Float>) -> [UInt16]? {
        let key = LiftKey(space: space, lift: lift)
        if let kept = liftLock.withLock({ liftTables[key] }) { return kept }
        guard let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { return nil }
        func convert(_ value: CGFloat, _ from: CGColorSpace, _ to: CGColorSpace) -> [CGFloat]? {
            CGColor(colorSpace: from, components: [value, value, value, 1])?
                .converted(to: to, intent: .relativeColorimetric, options: nil)?.components
        }
        let samples = 1024
        var knots = [[Float]](repeating: [Float](repeating: 0, count: samples + 1), count: 3)
        for i in 0...samples {
            guard let light = convert(CGFloat(i) / CGFloat(samples), space, linear) else { return nil }
            for channel in 0..<3 {
                let l = max(0, Float(light[channel]))
                let lifted = l + lift[channel] * max(0, 1 - l)
                guard let level = convert(CGFloat(lifted), linear, space) else { return nil }
                knots[channel][i] = min(1, max(0, Float(level[channel])))
            }
        }
        var table = [UInt16](repeating: 0, count: 3 << 16)
        for channel in 0..<3 {
            for level in 0..<65536 {
                let at = Float(level) * Float(samples) / 65535
                let i = min(samples - 1, Int(at))
                let value = knots[channel][i] + (knots[channel][i + 1] - knots[channel][i]) * (at - Float(i))
                table[channel << 16 | level] = UInt16((value * 65535).rounded())
            }
        }
        liftLock.withLock { liftTables[key] = table }
        return table
    }
}

extension PrintFramePath {
    init(_ path: CGPath) {
        self.init()
        var elements: [Element] = []
        path.applyWithBlock { pointer in
            let points = pointer.pointee.points
            switch pointer.pointee.type {
            case .moveToPoint: elements.append(.move(points[0]))
            case .addLineToPoint: elements.append(.line(points[0]))
            case .addQuadCurveToPoint: elements.append(.quadratic(points[0], to: points[1]))
            case .addCurveToPoint: elements.append(.cubic(points[0], points[1], to: points[2]))
            case .closeSubpath: elements.append(.close)
            @unknown default: break
            }
        }
        for element in elements { append(element) }
    }

    var cgPath: CGPath {
        let path = CGMutablePath()
        for element in elements {
            switch element {
            case let .move(p): path.move(to: p)
            case let .line(p): path.addLine(to: p)
            case let .quadratic(c, p): path.addQuadCurve(to: p, control: c)
            case let .cubic(a, b, p): path.addCurve(to: p, control1: a, control2: b)
            case .close: path.closeSubpath()
            case let .rect(r): path.addRect(r)
            case let .ellipse(r): path.addEllipse(in: r)
            case let .roundedRect(r, radius):
                path.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
            }
        }
        return path
    }
}
#endif
