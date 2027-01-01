import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// Print frames without Core Graphics, over RGBA rows from the top in `space`.
extension PrintFrameRenderer {
    /// The framed picture, at the photograph's own depth: an 8-bit one is never widened, which would
    /// double what a full-size export holds. `edge` says how far a developed piece of film reaches
    /// beyond the photograph (`Composition`).
    public static func render(_ pixels: [UInt8], width: Int, height: Int, space: StillColorSpace = .displayP3,
                              configuration: PrintFrameConfiguration,
                              edge: UnexposedEdge.Margins? = nil) -> (pixels: [UInt8], width: Int, height: Int)? {
        renderPixels(pixels, width: width, height: height, space: space, configuration: configuration, edge: edge)
            .map { ($0.pixels, $0.composition.width, $0.composition.height) }
    }

    public static func render(_ pixels: [UInt16], width: Int, height: Int, space: StillColorSpace = .displayP3,
                              configuration: PrintFrameConfiguration,
                              edge: UnexposedEdge.Margins? = nil) -> (pixels: [UInt16], width: Int, height: Int)? {
        renderPixels(pixels, width: width, height: height, space: space, configuration: configuration, edge: edge)
            .map { ($0.pixels, $0.composition.width, $0.composition.height) }
    }

    /// The same in extended-linear light, everything but the photograph kept within display white.
    public static func renderPixels(extendedLinear pixels: [Float], width: Int, height: Int,
                             configuration: PrintFrameConfiguration,
                             edge: UnexposedEdge.Margins? = nil) -> (pixels: [Float], width: Int, height: Int)? {
        guard var framed = renderPixels(pixels, width: width, height: height, configuration: configuration, edge: edge)
        else { return nil }
        keepFrameInStandardRange(&framed.pixels, framed.composition)
        return (framed.pixels, framed.composition.width, framed.composition.height)
    }

    private static func renderPixels<Sample: PrintFrameSample>(
        _ pixels: [Sample], width: Int, height: Int, space: StillColorSpace = .displayP3,
        configuration: PrintFrameConfiguration,
        edge: UnexposedEdge.Margins?) -> (pixels: [Sample], composition: Composition)? {
        guard configuration.frame != .none, pixels.count == width * height * 4,
              let composition = Composition(width: width, height: height, configuration: configuration, edge: edge)
        else { return nil }
        let canvas = PixelFrameCanvas<Sample>(width: composition.width, height: composition.height, space: space)
        draw(composition, around: PixelPicture(pixels: pixels, width: width, height: height), on: canvas)
        return (canvas.pixels, composition)
    }

    /// `framed` with `original` in the photograph's place (`drawComparison`).
    public static func compare(_ original: [UInt8], width: Int, height: Int,
                               in framed: [UInt8], framedWidth: Int, framedHeight: Int,
                               configuration: PrintFrameConfiguration,
                               edge: UnexposedEdge.Margins? = nil) -> [UInt8]? {
        let placement = comparisonLayout(width: width, height: height, configuration: configuration, edge: edge)
        guard configuration.frame != .none, original.count == width * height * 4,
              framed.count == framedWidth * framedHeight * 4,
              Int(placement.size.width) == framedWidth, Int(placement.size.height) == framedHeight
        else { return nil }
        let canvas = PixelFrameCanvas<UInt8>(width: framedWidth, height: framedHeight)
        canvas.place(PixelPicture(pixels: framed, width: framedWidth, height: framedHeight), x: 0, y: 0)
        drawComparison(PixelPicture(pixels: original, width: width, height: height), on: canvas,
                       placement: placement, configuration: configuration)
        return canvas.pixels
    }

    static func comparisonLayout(width: Int, height: Int, configuration: PrintFrameConfiguration,
                                 edge: UnexposedEdge.Margins?) -> Layout {
        layout(width: width, height: height, configuration: configuration,
               edge: configuration.frame == .emulsion || configuration.frame.showsFilmStrip ? edge : nil)
    }

    /// Keeps the entire outer print frame (inverted negative film rebate, edge printing, DX barcodes,
    /// emulsion carrier band, paper margins, and mounts) strictly at SDR <= 1.0 while preserving full
    /// HDR headroom inside the photograph aperture.
    static func keepFrameInStandardRange(_ linearDisplayP3: inout [Float], _ composition: Composition) {
        let r = composition.placement.imageRect
        let x0 = Float(r.minX), x1 = Float(r.maxX)
        // The layout's origin is at the lower left, the pixels' at the top left.
        let y0 = Float(Double(composition.height) - Double(r.maxY))
        let y1 = Float(Double(composition.height) - Double(r.minY))
        HDRFilmicDelivery.clampOuterFrameToSDR(
            linearDisplayP3: &linearDisplayP3,
            width: composition.width, height: composition.height,
            pictureQuad: [SIMD2(x0, y0), SIMD2(x1, y0), SIMD2(x1, y1), SIMD2(x0, y1)],
            featherPixels: 0)
    }
}
