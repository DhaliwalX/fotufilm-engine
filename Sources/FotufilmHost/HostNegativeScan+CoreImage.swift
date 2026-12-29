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
    /// Working-resolution ceiling for open scans: desktop keeps 3072 px (~100 MB for the single
    /// resident active frame; idle frames purge to 0 MB) so Retina viewports and cropped 35 mm
    /// frames stay razor-sharp without double-resampling, while full-resolution export and deep
    /// zoom decode transparently from disk via `decodeLarger`.
    #if os(macOS)
    static let workingLongEdge = 3072
    #else
    static let workingLongEdge = 2048
    #endif

    func decodeScan(_ url: URL) throws -> HostImage {
        try decodeScan(url, maxEdge: nil)
    }

    func decodeScan(_ url: URL, maxEdge: Int?) throws -> HostImage {
        // Explicit `maxEdge` (e.g. strip proxy) decodes directly to that bounded size with no
        // larger reload; `maxEdge == nil` decodes a 2560 px working copy while preserving true
        // natural dimensions and transparent full-resolution reload on demand.
        let targetEdge = maxEdge ?? Self.workingLongEdge
        let decoded = try Self.rasterize(url, targetLongEdge: targetEdge)
        let naturalWidth = decoded.naturalWidth
        let naturalHeight = decoded.naturalHeight
        let isWorking = (maxEdge == nil) && max(naturalWidth, naturalHeight) > targetEdge
        let scan: HostImage
        if isWorking {
            scan = HostImage(
                working: decoded.rgba, width: decoded.width, height: decoded.height,
                naturalWidth: naturalWidth, naturalHeight: naturalHeight,
                contentHeadroom: 1, alreadyOpaque: true)
            scan.allowsFullZoom = true
            scan.decodeLarger = { longEdge in
                let fullTarget = longEdge >= max(naturalWidth, naturalHeight) ? nil : longEdge
                let larger = try Self.rasterize(url, targetLongEdge: fullTarget)
                return (larger.rgba, larger.width, larger.height)
            }
        } else {
            scan = HostImage(
                rgba: decoded.rgba, width: decoded.width, height: decoded.height,
                contentHeadroom: 1, alreadyOpaque: true)
        }
        // Only full open scans (`maxEdge == nil`) are purgeable while idle; tiny strip proxies stay light.
        if maxEdge == nil {
            scan.reloadWorking = {
                let reloaded = try Self.rasterize(url, targetLongEdge: targetEdge)
                return (reloaded.rgba, reloaded.width, reloaded.height)
            }
        }
        scan.scanSource = decoded.source
        scan.lensShot = LensShot(contentsOf: url)
        // A strip proxy is developed small and describes nothing.
        if maxEdge == nil {
            scan.captureSummary = HostCaptureMetadata.read(url).map(HostCaptureSummary.init)
        }
        scan.untaggedScanBitDepth = decoded.untaggedBitDepth
        scan.scanDecodedAsLinear = decoded.decodedAsLinear
        return scan
    }

    private static func rasterize(_ url: URL, targetLongEdge: Int?) throws
        -> (rgba: [Float], width: Int, height: Int, naturalWidth: Int, naturalHeight: Int,
            source: NegativeScanCapture, untaggedBitDepth: Int?, decodedAsLinear: Bool) {
        try autoreleasepool {
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            let hint = UTType(filenameExtension: url.pathExtension)?.identifier
            let isRaw = RawDecode.isRaw(data: data, identifierHint: hint)
            let isFloat = !isRaw && NegativeScanImport.isFloatingPoint(data)
            let misleadingHDR = !isRaw && !isFloat
                && NegativeScanImport.hasMisleadingLinearScannerProfile(data)
            let untagged = (!isRaw && !isFloat && !NegativeScanImport.statesEncoding(data))
                || misleadingHDR
            let untaggedBitDepth = untagged ? (NegativeScanImport.bitsPerSample(data) ?? 16) : nil
            // Untagged 8-bit integer scans cannot physically store linear 1.5–2.0 D film densities
            // and always decode as sRGB (γ2.2). Untagged 16-bit integer scans decode as linear
            // initially so VueScan/SilverFast linear raws stay lossless while Auto-detection or
            // explicit Scan Encoding selection can linearize γ2.2 flatbed scans in-memory.
            let decodeLinear = untagged && (untaggedBitDepth ?? 16) > 8
            let (image, naturalWidth, naturalHeight, source) = try NegativeScanImport.decodeWithSourceAndNaturalSize(
                data: data, identifierHint: hint,
                linearSamples: decodeLinear,
                targetLongEdge: targetLongEdge)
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
            // Sanitize non-finite values & force opaque alpha in-place (zero Copy-on-Write duplication).
            rgba.withUnsafeMutableBufferPointer { buf in
                let pixels = width * height
                for i in 0..<pixels {
                    let base = i * 4
                    if !buf[base].isFinite { buf[base] = 0 }
                    if !buf[base + 1].isFinite { buf[base + 1] = 0 }
                    if !buf[base + 2].isFinite { buf[base + 2] = 0 }
                    buf[base + 3] = 1
                }
            }
            return (rgba, width, height, naturalWidth, naturalHeight, source,
                    untaggedBitDepth, decodeLinear)
        }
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
