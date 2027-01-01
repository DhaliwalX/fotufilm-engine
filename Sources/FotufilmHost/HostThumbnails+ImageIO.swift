#if canImport(ImageIO) && canImport(CoreGraphics)
import CoreGraphics
import Foundation
import ImageIO
#if canImport(QuickLookThumbnailing)
import QuickLookThumbnailing
#endif

/// Thumbnails read by ImageIO: the small picture a camera left in the file where that is large
/// enough, else a RAW's or JPEG's embedded preview, else the image reduced while it is read; turned
/// upright by the file's orientation.
struct ImageIOThumbnailer: HostThumbnailer {
    func thumbnail(_ url: URL, maxEdge: Int) throws -> (pixels: [UInt8], width: Int, height: Int) {
        if maxEdge <= CameraThumbnail.maxEdge, let small = CameraThumbnail(url),
           let source = CGImageSourceCreateWithData(small.jpeg as CFData, nil),
           var image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            if small.colours != .sRGB, image.colorSpace?.model == .rgb {
                let name = small.colours == .displayP3 ? CGColorSpace.displayP3 : CGColorSpace.adobeRGB1998
                image = CGColorSpace(name: name).flatMap(image.copy(colorSpace:)) ?? image
            }
            if let drawn = drawn(image, maxEdge: maxEdge),
               let picture = ThumbnailPixels.withoutBars(
                ThumbnailPixels.upright(drawn, orientation: small.orientation), shape: small.shape) {
                return picture
            }
        }
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            // Never as small as the camera's own, for that to be told from a larger one reduced.
            kCGImageSourceThumbnailMaxPixelSize: max(maxEdge, CameraThumbnail.maxEdge + 32),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              var image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else {
            throw HostEngine.Failure(description: "\(url.lastPathComponent) has no picture to show.")
        }
        // A JPEG's embedded picture is Exif's small one, too small for this size and not always of
        // the photograph's shape.
        if max(image.width, image.height) <= CameraThumbnail.maxEdge {
            options[kCGImageSourceCreateThumbnailFromImageAlways] = true
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) ?? image
        }
        guard let picture = drawn(image, maxEdge: maxEdge) else {
            throw HostEngine.Failure(description: "\(url.lastPathComponent) has no picture to show.")
        }
        return picture
    }

    #if canImport(QuickLookThumbnailing)
    /// The system's own picture of the file, which a cloud disk supplies for one it has not
    /// downloaded.
    func thumbnail(ofAway url: URL, maxEdge: Int) throws -> ThumbnailPixels.Picture {
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: maxEdge, height: maxEdge), scale: 1,
            representationTypes: [.lowQualityThumbnail, .thumbnail])
        let answer = SystemThumbnail(), answered = DispatchSemaphore(value: 0)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
            answer.image = representation?.cgImage
            answered.signal()
        }
        guard answered.wait(timeout: .now() + 15) == .success else {
            QLThumbnailGenerator.shared.cancel(request)
            throw HostEngine.Failure(description: "No picture of \(url.lastPathComponent) came.")
        }
        guard let picture = answer.image.flatMap({ drawn($0, maxEdge: maxEdge) }) else {
            throw HostEngine.Failure(description: "\(url.lastPathComponent) is not downloaded.")
        }
        return picture
    }

    /// Written before its semaphore is signalled and read after.
    private final class SystemThumbnail: @unchecked Sendable { var image: CGImage? }
    #endif

    func packed(_ picture: ThumbnailPixels.Picture) -> Data? {
        let data = NSMutableData()
        guard let provider = CGDataProvider(data: Data(picture.pixels) as CFData),
              let image = CGImage(
                width: picture.width, height: picture.height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: picture.width * 4, space: CGColorSpace(name: CGColorSpace.displayP3)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    func unpacked(_ data: Data) -> ThumbnailPixels.Picture? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return drawn(image, maxEdge: max(image.width, image.height))
    }

    /// The image in Display P3 codes, reduced to `maxEdge` where it is larger, as an embedded
    /// preview may be.
    private func drawn(_ image: CGImage, maxEdge: Int) -> (pixels: [UInt8], width: Int, height: Int)? {
        let scale = min(1, Double(maxEdge) / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.displayP3)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? (pixels, width, height) : nil
    }
}
#endif
