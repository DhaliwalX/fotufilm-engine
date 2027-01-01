import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

/// Which of the source's capture records an export carries, as the Mac app offers them
/// (`ExportMetadataPolicy`).
enum HostMetadataPolicy: String, CaseIterable {
    /// Camera, exposure, lens and location.
    case preserve
    /// Camera, exposure and lens; no location.
    case preserveWithoutLocation
    /// No source metadata.
    case strip

    /// The Mac app's default.
    static let `default` = HostMetadataPolicy.preserveWithoutLocation
}

/// A developed still ready for a file: the picture every format carries and, for HDR exports,
/// the extended-linear Display P3 HDR master (and optional legacy HLG companion).
struct HostStill {
    enum Pixels {
        /// Dithered 8 bits a channel in the still's colour space, RGBA.
        case display8([UInt8])
        /// 16 bits a channel in the still's colour space, RGBA.
        case display16([UInt16])
    }

    var pixels: Pixels
    var width: Int
    var height: Int
    /// What `pixels` are written in: Display P3 but for a standard-range export asked for in another.
    var colorSpace = StillColorSpace.displayP3
    /// Extended-linear Display P3 RGBA (`1.0` = 203-nit diffuse white, values > 1.0 = HDR headroom),
    /// bypassing HLG's 2.3-stop cap for ISO 21496-1 gain maps (HEIC/JPEG), 16-bit cICP PNG,
    /// AVIF, JXL, OpenEXR, and 32-bit float TIFF.
    var hdrLinear: [Float]?
    /// Legacy 16-bit BT.2100 HLG in Rec. 2020 primaries, RGBA (retained for backward compatibility).
    var hlg: [UInt16]?
    /// Transfer function for HDR PQ/HLG still containers (PNG cICP, AVIF, JXL).
    var hdrTransfer: HDRTransferFunction = .pq
    /// Floating-point storage depth for OpenEXR exports (16-bit HALF or 32-bit FLOAT).
    var exrDepth: HDREXRBitDepth = .half16
    /// Linear primary gamut for OpenEXR and 32-bit Float TIFF exports.
    var hdrGamut: HDRColorGamut = .rec2020
    /// Target HDR headroom in stops (used for ISO 21496-1 gain map capacity metadata).
    var hdrHeadroomStops: Float = 3.0
    /// A print frame drawn around the picture.
    var frame: PrintFrameConfiguration?
    /// Where the picture is a developed piece of film larger than the photograph, how far it
    /// reaches beyond it (`PrintFramePlacement.filmStrip`).
    var frameEdge: UnexposedEdge.Margins?
    /// The source file's capture records, in the decoder's own form; the encoder that read them
    /// knows how to write them back.
    var capture: [String: Any]?
    var metadata: HostMetadataPolicy = .default

    var isHDR: Bool { hdrLinear != nil || hlg != nil }
}

/// Writes stills to files; the platform supplies one (`HostPlatform.encoder`).
protocol HostStillEncoder {
    /// The MIME types this encoder writes.
    var types: [String] { get }
    /// Whether it can write an HDR HEIC.
    var writesHDR: Bool { get }
    /// Writes the still and returns the size written, which a print frame makes larger.
    func write(_ still: HostStill, type: String, quality: Double, to url: URL) throws
        -> (width: Int, height: Int)
}

enum HostExport {
    /// 16-bit Display P3 from display-linear light, through the same shoulder and transfer as the
    /// preview.
    static func display16(linear: [Float], width: Int, height: Int, knee: Float) -> [UInt16] {
        var encoded = [UInt16](repeating: 65535, count: width * height * 4)
        encoded.withUnsafeMutableBufferPointer { out in
            let out = out
            DispatchQueue.concurrentPerform(iterations: height) { y in
                for i in (y * width)..<((y + 1) * width) {
                    for c in 0..<3 {
                        let v = ColorScience.linearToSrgb(
                            ColorScience.displayShoulder(linear[i * 4 + c], knee: knee))
                        out[i * 4 + c] = UInt16(clamp(v * 65535 + 0.5, 0, 65535))
                    }
                }
            }
        }
        return encoded
    }

    /// Display-linear light through the preview's shoulder into another colour space's signals, at
    /// 16 bits a channel or dithered to 8.
    static func pixels(linear: [Float], width: Int, height: Int, knee: Float,
                       in space: StillColorSpace, deep: Bool, seed: UInt32) -> HostStill.Pixels {
        var signals = linear
        space.encode(linearDisplayP3: &signals, width: width, height: height, knee: knee)
        if deep { return .display16(signal16(signals, width: width, height: height)) }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        signals.withUnsafeBufferPointer { signals in
            pixels.withUnsafeMutableBytes {
                DisplayEncoding.quantize8(encoded: signals, rows: 0..<height, width: width,
                                          into: $0.baseAddress!, rowBytes: width * 4, seed: seed)
            }
        }
        return .display8(pixels)
    }

    /// 16 bits a channel of signals the engine has already encoded, as a Cineon Log scan's code
    /// values are: no shoulder and no transfer, so a 16-bit file shows the scan the viewer does.
    static func signal16(_ signals: [Float], width: Int, height: Int) -> [UInt16] {
        var encoded = [UInt16](repeating: 65535, count: width * height * 4)
        for i in 0..<(width * height) {
            for c in 0..<3 {
                encoded[i * 4 + c] = UInt16(clamp(signals[i * 4 + c] * 65535 + 0.5, 0, 65535))
            }
        }
        return encoded
    }

    /// BT.2100 HLG from the engine's developed linear Display P3, relight alpha included, with the
    /// conversion the Mac app writes its HDR stills through.
    static func hlg16(linear: [Float], width: Int, height: Int) -> [UInt16] {
        var encoded = [UInt16](repeating: 65535, count: width * height * 4)
        linear.withUnsafeBufferPointer { source in
            encoded.withUnsafeMutableBufferPointer { out in
                let out = out
                DispatchQueue.concurrentPerform(iterations: height) { y in
                    var row = [Float](repeating: 0, count: width * 4)
                    row.withUnsafeMutableBufferPointer { row in
                        FilmOutputConversion.rec2020HLG.convert(
                            source, from: y * width * 4, count: width * 4, into: row)
                        for x in 0..<width {
                            for c in 0..<3 {
                                out[(y * width + x) * 4 + c] = UInt16(
                                    clamp(row[x * 4 + c] * 65535 + 0.5, 0, 65535))
                            }
                        }
                    }
                }
            }
        }
        return encoded
    }
}
