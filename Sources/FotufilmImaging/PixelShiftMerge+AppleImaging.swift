import Foundation
#if canImport(CoreImage)
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// A merged series as a file: a 16-bit TIFF in the colours its frames decode to as scans, so
/// that the merged picture of a negative converts as any one of its frames would.
extension PixelShiftMerge {
    public enum SaveFailure: LocalizedError, Equatable {
        case colour, write(String)

        public var errorDescription: String? {
            switch self {
            case .colour:
                return "The merged picture's colours could not be matched to the camera's. "
                    + "The frames may be blank or overexposed."
            case .write(let name):
                return "The merged picture could not be saved as \(name)."
            }
        }
    }

    /// The space a merged picture is saved in: the film space's primaries, linear.
    public static let savedSpace = CGColorSpace(name: CGColorSpace.linearITUR_2020)!

    /// How much smaller than the sensor the decode the colours are matched on is, and how many
    /// of its pixels a cell is across. A cell much larger than the decoder's own resampling is
    /// the same patch of the picture in both.
    static let matchScale: Float = 0.25
    static let matchCell = 16

    /// The series `files` hold, merged and saved at `url`, which must not exist. `progress` is
    /// told how far along the merge is, 0 to 1.
    public static func save(series files: [URL], to url: URL,
                            progress: (Double) -> Void = { _ in }) throws {
        let data = try files.map { try Data(contentsOf: $0, options: .mappedIfSafe) }
        let headers = try data.map(NikonRawFrame.header(of:))
        let order = try series(headers, names: files.map(\.lastPathComponent))
        progress(0.05)

        var frames = [Result<NikonRawFrame, Error>?](repeating: nil, count: data.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: data.count) { index in
            let read = Result { try NikonRawFrame.read(data[index]) }
            lock.lock()
            frames[index] = read
            lock.unlock()
        }
        let picture = try merge(try frames.map { try $0!.get() })
        frames = []
        progress(0.5)

        // The first frame decoded as a scan is what the merged picture's colours follow.
        let first = order[0]
        guard let matrix = colour(of: picture, decoding: data[first],
                                  identifierHint: UTType(
                                      filenameExtension: files[first].pathExtension)?.identifier)
        else { throw SaveFailure.colour }
        progress(0.6)
        let pixels = rendered(picture, matrix: matrix)
        progress(0.75)
        try write(pixels, width: picture.width, height: picture.height, to: url,
                  describedBy: data[first], orientation: headers[first].orientation)
        progress(1)
    }

    /// The matrix that takes a merged picture's camera values to the colours `frame` decodes to
    /// as a scan (`NegativeScanImport.decode`), found by decoding it small and unturned and
    /// comparing the two cell by cell. The decoder evens the lens's shading a little, which the
    /// merged picture does not follow: it keeps what the sensor read.
    static func colour(of picture: Picture, decoding frame: Data,
                       identifierHint: String?) -> [SIMD3<Double>]? {
        guard let filter = NegativeScanImport.scanFilter(data: frame,
                                                         identifierHint: identifierHint)
        else { return nil }
        filter.orientation = .up
        filter.scaleFactor = matchScale
        guard var image = filter.outputImage else { return nil }
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX,
                                                        y: -image.extent.minY))
        let width = Int(image.extent.width), height = Int(image.extent.height)
        let columns = width / matchCell, rows = height / matchCell
        guard columns >= 4, rows >= 4, width * height <= 16_000_000 else { return nil }
        var rgba = [Float](repeating: 0, count: width * height * 4)
        CIContext(options: [.workingColorSpace: NegativeScanImport.linearSpace,
                            .cacheIntermediates: false])
            .render(image, toBitmap: &rgba, rowBytes: width * 16,
                    bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBAf,
                    colorSpace: NegativeScanImport.filmSpace)

        let (camera, clipped) = cells(of: picture, columns: columns, rows: rows)
        var seen: [SIMD3<Double>] = [], shown: [SIMD3<Double>] = []
        for row in 0..<rows {
            let top = row * height / rows, bottom = (row + 1) * height / rows
            for column in 0..<columns where !clipped[row * columns + column] {
                let left = column * width / columns, right = (column + 1) * width / columns
                var sum = SIMD3<Double>(repeating: 0)
                var peak: Float = 0
                for y in top..<bottom {
                    for x in left..<right {
                        let at = (y * width + x) * 4
                        let pixel = SIMD3(rgba[at], rgba[at + 1], rgba[at + 2])
                        sum += SIMD3<Double>(pixel)
                        peak = max(peak, pixel.max())
                    }
                }
                // A cell the decoder clipped says nothing of how it mixes.
                guard peak < 0.98, sum.x.isFinite, sum.y.isFinite, sum.z.isFinite else { continue }
                seen.append(camera[row * columns + column])
                shown.append(sum / Double((bottom - top) * (right - left)))
            }
        }
        return matrix(camera: seen, rendered: shown)
    }

    /// Saves interleaved 16-bit red, green and blue in `savedSpace` as a TIFF, with what the
    /// frame it was made from says of the camera and the exposure.
    static func write(_ pixels: [UInt16], width: Int, height: Int, to url: URL,
                      describedBy frame: Data? = nil, orientation: Int = 1) throws {
        let name = url.lastPathComponent
        guard pixels.count == width * height * 3, width > 0, height > 0,
              let provider = CGDataProvider(data: pixels.withUnsafeBytes { Data($0) } as CFData),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 48,
                bytesPerRow: width * 6, space: savedSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder16Little.rawValue
                                         | CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent)
        else { throw SaveFailure.write(name) }

        var properties: [CFString: Any] = [:]
        var tiff: [CFString: Any] = [:]
        if let frame, let source = CGImageSourceCreateWithData(frame as CFData, nil),
           let described = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            if let exif = described[kCGImagePropertyExifDictionary] {
                properties[kCGImagePropertyExifDictionary] = exif
            }
            let from = described[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            for key in [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel,
                        kCGImagePropertyTIFFDateTime] {
                tiff[key] = from[key]
            }
        }
        tiff[kCGImagePropertyTIFFSoftware] = "Fotufilm"
        tiff[kCGImagePropertyTIFFCompression] = 1
        tiff[kCGImagePropertyTIFFOrientation] = orientation
        properties[kCGImagePropertyTIFFDictionary] = tiff
        properties[kCGImagePropertyOrientation] = orientation
        properties[kCGImagePropertyDepth] = 16

        // Written beside where it goes and moved there whole; what is there already stays.
        let part = url.deletingLastPathComponent()
            .appendingPathComponent(".\(name).part")
        try? FileManager.default.removeItem(at: part)
        guard let destination = CGImageDestinationCreateWithURL(
            part as CFURL, UTType.tiff.identifier as CFString, 1, nil) else {
            throw SaveFailure.write(name)
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: part)
            throw SaveFailure.write(name)
        }
        do {
            try FileManager.default.moveItem(at: part, to: url)
        } catch {
            try? FileManager.default.removeItem(at: part)
            throw SaveFailure.write(name)
        }
    }
}
#endif
