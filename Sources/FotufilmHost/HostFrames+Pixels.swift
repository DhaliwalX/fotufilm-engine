import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

/// Print frames drawn without Core Graphics (`PixelFrameCanvas`), at 16 bits as on the Mac.
struct PixelFrameCompositor: HostFrameCompositor {
    func frame(_ pixels: [UInt8], width: Int, height: Int, configuration: PrintFrameConfiguration,
               edge: UnexposedEdge.Margins?) -> (pixels: [UInt8], width: Int, height: Int)? {
        PrintFrameRenderer.render(Self.deep(pixels), width: width, height: height,
                                  configuration: configuration, edge: edge)
            .map { (Self.shallow($0.pixels), $0.width, $0.height) }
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
        PrintFrameRenderer.compare(Self.deep(original), width: width, height: height,
                                   in: Self.deep(framed), framedWidth: framedWidth, framedHeight: framedHeight,
                                   configuration: configuration, edge: edge)
            .map { (Self.shallow($0), framedWidth, framedHeight) }
    }

    /// The still with its frame drawn and none left to draw.
    static func framed(_ still: HostStill) throws -> HostStill {
        guard let frame = still.frame else { return still }
        var out = still
        (out.frame, out.frameEdge) = (nil, nil)
        let deep: [UInt16], is8Bit: Bool
        switch still.pixels {
        case let .display8(pixels): (deep, is8Bit) = (Self.deep(pixels), true)
        case let .display16(pixels): (deep, is8Bit) = (pixels, false)
        }
        guard let picture = PrintFrameRenderer.render(deep, width: still.width, height: still.height,
                                                      configuration: frame, edge: still.frameEdge) else {
            throw HostEngine.Failure(description: "The print frame could not be drawn at this size.")
        }
        out.pixels = is8Bit ? .display8(shallow(picture.pixels)) : .display16(picture.pixels)
        (out.width, out.height) = (picture.width, picture.height)
        if let linear = still.hdrLinear {
            guard let picture = PrintFrameRenderer.renderPixels(
                extendedLinear: linear, width: still.width, height: still.height,
                configuration: frame, edge: still.frameEdge) else {
                throw HostEngine.Failure(description: "The print frame could not be drawn at this size.")
            }
            out.hdrLinear = picture.pixels
        }
        return out
    }

    private static func deep(_ pixels: [UInt8]) -> [UInt16] { pixels.map { UInt16($0) * 257 } }
    private static func shallow(_ pixels: [UInt16]) -> [UInt8] { pixels.map { UInt8((UInt32($0) + 128) / 257) } }
}
