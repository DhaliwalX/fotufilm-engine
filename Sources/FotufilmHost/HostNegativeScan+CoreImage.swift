#if canImport(CoreImage) && canImport(ImageIO)
import CoreImage
import Foundation
import UniformTypeIdentifiers
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

/// Scans read through `NegativeScanImport`, the apps' own importer: a camera RAW with every
/// rendering choice off, anything else through its colour profile, or as linear samples where it
/// has none: an untagged scan is the scanner's raw output.
struct CoreImageScanDecoder: HostScanDecoder {
    func decodeScan(_ url: URL) throws -> HostImage {
        try decodeScan(url, maxEdge: nil)
    }

    func decodeScan(_ url: URL, maxEdge: Int?) throws -> HostImage {
        let data = try Data(contentsOf: url)
        let hint = UTType(filenameExtension: url.pathExtension)?.identifier
        let (image, source) = try NegativeScanImport.decodeWithSource(
            data: data, identifierHint: hint,
            linearSamples: !NegativeScanImport.statesEncoding(data),
            targetLongEdge: maxEdge)
        let width = Int(image.extent.width), height = Int(image.extent.height)
        guard width > 0, height > 0, width <= 40000, height <= 40000,
              width * height <= 150_000_000 else { throw NegativeScanImport.Failure.unreadable }
        // A film reading wants every dense dye positive: the scan is held in the wide film space.
        var rgba = [Float](repeating: 1, count: width * height * 4)
        NegativeScanImport.withContext { context in
            context.render(image.clampedToExtent(), toBitmap: &rgba, rowBytes: width * 16,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBAf,
                           colorSpace: NegativeScanImport.filmSpace)
        }
        // Lanczos reads transparency past the extent edge when scaled; force opaque alpha as
        // `CoreImageResampler` does.
        if maxEdge != nil {
            rgba.withUnsafeMutableBufferPointer { buf in
                for i in 0..<(width * height) { buf[i * 4 + 3] = 1 }
            }
        }
        let scan = HostImage(rgba: rgba, width: width, height: height, contentHeadroom: 1)
        scan.scanSource = source
        return scan
    }

    func decodeExposure(_ url: URL) throws -> (rgba: [Float], width: Int, height: Int) {
        try NegativeScanImport.exposure(data: Data(contentsOf: url),
                                        identifierHint: UTType(filenameExtension: url.pathExtension)?.identifier)
    }

    func measureLight(_ url: URL) throws -> NegativeLightFrame {
        let data = try Data(contentsOf: url)
        let hint = UTType(filenameExtension: url.pathExtension)?.identifier
        return try NegativeLightFrame(photo: NegativeScanImport.decode(data: data,
                                                                       identifierHint: hint))
    }
}
#endif
