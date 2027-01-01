import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

/// Print frames drawn without Core Graphics (`PixelFrameCanvas`).
struct PixelFrameCompositor: HostFrameCompositor {
    func frame(_ pixels: [UInt8], width: Int, height: Int, configuration: PrintFrameConfiguration,
               edge: UnexposedEdge.Margins?) -> (pixels: [UInt8], width: Int, height: Int)? {
        PrintFrameRenderer.render(pixels, width: width, height: height, configuration: configuration, edge: edge)
    }

    func frameExtendedLinear(_ linear: [Float], width: Int, height: Int,
                             configuration: PrintFrameConfiguration,
                             edge: UnexposedEdge.Margins?) -> (pixels: [Float], width: Int, height: Int)? {
        PrintFrameRenderer.renderPixels(extendedLinear: linear, width: width, height: height,
                                        configuration: configuration, edge: edge)
    }

    func compare(_ original: [UInt8], width: Int, height: Int,
                 in framed: [UInt8], framedWidth: Int, framedHeight: Int,
                 configuration: PrintFrameConfiguration,
                 edge: UnexposedEdge.Margins?) -> (pixels: [UInt8], width: Int, height: Int)? {
        PrintFrameRenderer.compare(original, width: width, height: height,
                                   in: framed, framedWidth: framedWidth, framedHeight: framedHeight,
                                   configuration: configuration, edge: edge)
            .map { ($0, framedWidth, framedHeight) }
    }

    /// The still with its frame drawn and none left to draw.
    static func framed(_ still: HostStill) throws -> HostStill {
        guard let frame = still.frame else { return still }
        var out = still
        (out.frame, out.frameEdge) = (nil, nil)
        let (width, height, edge) = (still.width, still.height, still.frameEdge)
        func drawn<Pixels>(_ picture: (pixels: Pixels, width: Int, height: Int)?) throws -> Pixels {
            guard let picture else {
                throw HostEngine.Failure(description: "The print frame could not be drawn at this size.")
            }
            (out.width, out.height) = (picture.width, picture.height)
            return picture.pixels
        }
        switch still.pixels {
        case let .display8(pixels):
            out.pixels = .display8(try drawn(PrintFrameRenderer.render(
                pixels, width: width, height: height, space: still.colorSpace,
                configuration: frame, edge: edge)))
        case let .display16(pixels):
            out.pixels = .display16(try drawn(PrintFrameRenderer.render(
                pixels, width: width, height: height, space: still.colorSpace,
                configuration: frame, edge: edge)))
        }
        if let linear = still.hdrLinear {
            out.hdrLinear = try drawn(PrintFrameRenderer.renderPixels(
                extendedLinear: linear, width: width, height: height, configuration: frame, edge: edge))
        }
        return out
    }
}
