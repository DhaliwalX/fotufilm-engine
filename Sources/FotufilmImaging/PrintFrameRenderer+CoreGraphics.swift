#if canImport(CoreGraphics)
import Foundation
import CoreGraphics
#if canImport(FotufilmCore)
import FotufilmCore
#endif

extension PrintFrameRenderer {
    /// The framed picture at 16 bits a channel in its own colour space. `edge` says how far a
    /// developed piece of film reaches beyond the photograph (`Composition`).
    public static func render(_ image: CGImage, configuration: PrintFrameConfiguration,
                              edge: UnexposedEdge.Margins? = nil) -> CGImage? {
        guard configuration.frame != .none else { return image }
        guard let composition = Composition(width: image.width, height: image.height,
                                            configuration: configuration, edge: edge),
              let space = image.colorSpace, space.model == .rgb,
              let context = CGContext(data: nil, width: composition.width, height: composition.height,
                                      bitsPerComponent: 16, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                        | CGBitmapInfo.byteOrder16Little.rawValue)
        else { return nil }
        draw(composition, around: image, on: CoreGraphicsFrameCanvas(context))
        return context.makeImage()
    }

    /// Extended-linear HDR version of `render`: keeps paper mats, slide mounts, and frame graphics
    /// cleanly anchored at SDR diffuse white (`<= 1.0` linear Display P3) while preserving unclamped
    /// HDR highlights (`> 1.0`) inside the photograph.
    public static func renderExtendedLinear(
        _ linearDisplayP3: [Float], width: Int, height: Int,
        configuration: PrintFrameConfiguration,
        edge: UnexposedEdge.Margins? = nil
    ) -> (pixels: [Float], width: Int, height: Int)? {
        guard configuration.frame != .none else { return (linearDisplayP3, width, height) }
        guard linearDisplayP3.count >= width * height * 4,
              let composition = Composition(width: width, height: height, configuration: configuration, edge: edge),
              let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { return nil }
        let floatInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        )
        let source = linearDisplayP3.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: source as CFData),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 32, bitsPerPixel: 128,
                bytesPerRow: width * 16, space: space, bitmapInfo: floatInfo,
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        var out = [Float](repeating: 1, count: composition.width * composition.height * 4)
        let drawn = out.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: composition.width, height: composition.height,
                bitsPerComponent: 32, bytesPerRow: composition.width * 16, space: space,
                bitmapInfo: floatInfo.rawValue) else { return false }
            draw(composition, around: image, on: CoreGraphicsFrameCanvas(context))
            return true
        }
        guard drawn else { return nil }
        keepFrameInStandardRange(&out, composition)
        return (out, composition.width, composition.height)
    }

    /// `framed` with `original` in the photograph's place (`drawComparison`).
    public static func compare(_ original: CGImage, in framed: CGImage,
                               configuration: PrintFrameConfiguration,
                               edge: UnexposedEdge.Margins? = nil) -> CGImage? {
        guard configuration.frame != .none else { return original }
        let placement = comparisonLayout(width: original.width, height: original.height,
                                         configuration: configuration, edge: edge)
        guard Int(placement.size.width) == framed.width,
              Int(placement.size.height) == framed.height,
              let space = framed.colorSpace, space.model == .rgb,
              let context = CGContext(data: nil, width: framed.width, height: framed.height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let canvas = CoreGraphicsFrameCanvas(context)
        canvas.place(framed, x: 0, y: 0)
        drawComparison(original, on: canvas, placement: placement, configuration: configuration)
        return context.makeImage()
    }
}
#endif
