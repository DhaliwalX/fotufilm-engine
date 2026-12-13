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

        // The frames are read side by side, and beside them the first is decoded as a scan:
        // what the merged picture's colours follow.
        let first = order[0]
        let hint = UTType(filenameExtension: files[first].pathExtension)?.identifier
        var frames = [Result<NikonRawFrame, Error>?](repeating: nil, count: data.count)
        var decoded: Decoded?
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: data.count + 1) { index in
            if index == data.count {
                let scan = Self.decoded(data[first], identifierHint: hint)
                lock.lock()
                decoded = scan
                lock.unlock()
                return
            }
            let read = Result { try NikonRawFrame.read(data[index]) }
            lock.lock()
            frames[index] = read
            lock.unlock()
        }
        let picture = try merge(try frames.map { try $0!.get() })
        frames = []
        progress(0.5)

        guard let decoded, let matrix = colour(of: picture, decoded: decoded)
        else { throw SaveFailure.colour }
        progress(0.6)
        let pixels = rendered(picture, matrix: matrix)
        progress(0.75)
        try write(pixels, width: picture.width, height: picture.height, to: url,
                  describedBy: data[first], identifierHint: hint, make: headers[first].make,
                  model: headers[first].model, orientation: headers[first].orientation)
        progress(1)
    }

    /// A frame decoded as a scan (`NegativeScanImport.decode`), small and unturned: interleaved
    /// red, green, blue and alpha in the film space.
    struct Decoded {
        var rgba: [Float]
        var width: Int, height: Int
    }

    static func decoded(_ frame: Data, identifierHint: String?) -> Decoded? {
        guard let filter = NegativeScanImport.scanFilter(data: frame,
                                                         identifierHint: identifierHint)
        else { return nil }
        filter.orientation = .up
        filter.scaleFactor = matchScale
        guard var image = filter.outputImage else { return nil }
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX,
                                                        y: -image.extent.minY))
        let width = Int(image.extent.width), height = Int(image.extent.height)
        guard width >= 4 * matchCell, height >= 4 * matchCell, width * height <= 16_000_000
        else { return nil }
        var rgba = [Float](repeating: 0, count: width * height * 4)
        CIContext(options: [.workingColorSpace: NegativeScanImport.linearSpace,
                            .cacheIntermediates: false])
            .render(image, toBitmap: &rgba, rowBytes: width * 16,
                    bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBAf,
                    colorSpace: NegativeScanImport.filmSpace)
        return Decoded(rgba: rgba, width: width, height: height)
    }

    /// The matrix that takes a merged picture's camera values to the colours its first frame
    /// decodes to as a scan, found by comparing the two cell by cell. The decoder evens the
    /// lens's shading a little, which the merged picture does not follow: it keeps what the
    /// sensor read.
    static func colour(of picture: Picture, decoded: Decoded) -> [SIMD3<Double>]? {
        let width = decoded.width, height = decoded.height
        let columns = width / matchCell, rows = height / matchCell
        guard columns >= 4, rows >= 4 else { return nil }
        let (camera, clipped) = cells(of: picture, columns: columns, rows: rows)
        var seen: [SIMD3<Double>] = [], shown: [SIMD3<Double>] = []
        decoded.rgba.withUnsafeBufferPointer { rgba in
            for row in 0..<rows {
                let top = row * height / rows, bottom = (row + 1) * height / rows
                for column in 0..<columns where !clipped[row * columns + column] {
                    let left = column * width / columns, right = (column + 1) * width / columns
                    var sum = SIMD3<Float>(repeating: 0)
                    var peak: Float = 0
                    for y in top..<bottom {
                        for x in left..<right {
                            let at = (y * width + x) * 4
                            let pixel = SIMD3(rgba[at], rgba[at + 1], rgba[at + 2])
                            sum += pixel
                            peak = max(peak, pixel.max())
                        }
                    }
                    // A cell the decoder clipped says nothing of how it mixes.
                    guard peak < 0.98, sum.x.isFinite, sum.y.isFinite, sum.z.isFinite
                    else { continue }
                    seen.append(camera[row * columns + column])
                    shown.append(SIMD3<Double>(sum) / Double((bottom - top) * (right - left)))
                }
            }
        }
        return matrix(camera: seen, rendered: shown)
    }

    /// Saves interleaved 16-bit red, green and blue in `savedSpace` as a TIFF, with what the
    /// frame it was made from says of the camera and the exposure. The file is written here
    /// rather than by an encoder: the pixels go to it as they stand, which for a picture this
    /// size is most of what saving costs.
    static func write(_ pixels: [UInt16], width: Int, height: Int, to url: URL,
                      describedBy frame: Data? = nil, identifierHint: String? = nil,
                      make: String? = nil, model: String? = nil, orientation: Int = 1) throws {
        let name = url.lastPathComponent
        guard pixels.count == width * height * 3, width > 0, height > 0,
              pixels.count * 2 < 0xF000_0000, let profile = savedSpace.copyICCData() as Data?
        else { throw SaveFailure.write(name) }

        // What the frame says of itself, as its decoder reads it.
        var tiff: [CFString: Any] = [:], exif: [CFString: Any] = [:]
        let named = identifierHint.map { [kCGImageSourceTypeIdentifierHint: $0] as CFDictionary }
        if let frame, let source = CGImageSourceCreateWithData(frame as CFData, named),
           let described = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            tiff = described[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            exif = described[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        }
        func text(_ value: Any?) -> [UInt8]? {
            guard let value = value as? String, !value.isEmpty else { return nil }
            return Array(value.utf8) + [0]
        }
        func ratio(_ value: Any?) -> [UInt8]? {
            guard let value = (value as? NSNumber)?.doubleValue, value.isFinite, value > 0,
                  value < 1e6 else { return nil }
            // A short exposure is written as one over a whole number, as cameras write it.
            let parts = value < 0.3 ? (1, Int((1 / value).rounded())) : (Int((value * 10).rounded()), 10)
            return TIFFEntry.long(parts.0) + TIFFEntry.long(parts.1)
        }
        var taken: [TIFFEntry] = []
        func add(_ tag: Int, _ type: Int, _ value: [UInt8]?, to entries: inout [TIFFEntry]) {
            guard let value else { return }
            entries.append(TIFFEntry(tag: tag, type: type, value: value))
        }
        add(0x829A, 5, ratio(exif[kCGImagePropertyExifExposureTime]), to: &taken)
        add(0x829D, 5, ratio(exif[kCGImagePropertyExifFNumber]), to: &taken)
        if let speed = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first?.intValue,
           (1...65535).contains(speed) {
            add(0x8827, 3, TIFFEntry.short(speed), to: &taken)
        }
        add(0x9003, 2, text(exif[kCGImagePropertyExifDateTimeOriginal]), to: &taken)
        add(0x920A, 5, ratio(exif[kCGImagePropertyExifFocalLength]), to: &taken)
        add(0xA434, 2, text(exif[kCGImagePropertyExifLensModel]), to: &taken)

        // The pixels follow the header, and the directories follow them.
        let pixelBytes = pixels.count * 2
        let first = 8 + pixelBytes
        func directory(exifAt: Int) -> [UInt8] {
            var entries: [TIFFEntry] = [
                TIFFEntry(tag: 0x0100, type: 4, value: TIFFEntry.long(width)),
                TIFFEntry(tag: 0x0101, type: 4, value: TIFFEntry.long(height)),
                TIFFEntry(tag: 0x0102, type: 3, value: [16, 0, 16, 0, 16, 0]),
                TIFFEntry(tag: 0x0103, type: 3, value: TIFFEntry.short(1)),
                TIFFEntry(tag: 0x0106, type: 3, value: TIFFEntry.short(2)),
                TIFFEntry(tag: 0x0111, type: 4, value: TIFFEntry.long(8)),
                TIFFEntry(tag: 0x0112, type: 3, value: TIFFEntry.short((1...8).contains(orientation) ? orientation : 1)),
                TIFFEntry(tag: 0x0115, type: 3, value: TIFFEntry.short(3)),
                TIFFEntry(tag: 0x0116, type: 4, value: TIFFEntry.long(height)),
                TIFFEntry(tag: 0x0117, type: 4, value: TIFFEntry.long(pixelBytes)),
                TIFFEntry(tag: 0x011C, type: 3, value: TIFFEntry.short(1)),
                TIFFEntry(tag: 0x0131, type: 2, value: Array("Fotufilm".utf8) + [0]),
                TIFFEntry(tag: 0x8773, type: 7, value: [UInt8](profile)),
            ]
            add(0x010F, 2, text(make ?? tiff[kCGImagePropertyTIFFMake]), to: &entries)
            add(0x0110, 2, text(model ?? tiff[kCGImagePropertyTIFFModel]), to: &entries)
            add(0x0132, 2, text(tiff[kCGImagePropertyTIFFDateTime]), to: &entries)
            if !taken.isEmpty {
                entries.append(TIFFEntry(tag: 0x8769, type: 4, value: TIFFEntry.long(exifAt)))
            }
            return TIFFEntry.directory(entries, at: first)
        }
        let exifAt = first + directory(exifAt: 0).count
        var tail = directory(exifAt: exifAt)
        if !taken.isEmpty { tail += TIFFEntry.directory(taken, at: exifAt) }

        // Written beside where it goes and moved there whole; what is there already stays.
        let part = url.deletingLastPathComponent().appendingPathComponent(".\(name).part")
        let manager = FileManager.default
        try? manager.removeItem(at: part)
        do {
            guard manager.createFile(atPath: part.path, contents: nil) else {
                throw SaveFailure.write(name)
            }
            let file = try FileHandle(forWritingTo: part)
            defer { try? file.close() }
            try file.write(contentsOf: Data([0x49, 0x49, 42, 0] + TIFFEntry.long(first)))
            try pixels.withUnsafeBytes { bytes in
                try file.write(contentsOf: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes.baseAddress!),
                                                count: bytes.count, deallocator: .none))
            }
            try file.write(contentsOf: Data(tail))
            try file.close()
            try manager.moveItem(at: part, to: url)
        } catch {
            try? manager.removeItem(at: part)
            throw SaveFailure.write(name)
        }
    }

    /// One entry of a TIFF directory, its values in the file's byte order (Intel's).
    struct TIFFEntry {
        var tag: Int, type: Int
        var value: [UInt8]

        static func short(_ value: Int) -> [UInt8] { [UInt8(value & 255), UInt8(value >> 8 & 255)] }
        static func long(_ value: Int) -> [UInt8] { short(value & 0xFFFF) + short(value >> 16 & 0xFFFF) }

        /// A directory's bytes: its entries by tag, then the values that do not fit in them.
        /// `at` is where in the file it stands.
        static func directory(_ entries: [TIFFEntry], at: Int) -> [UInt8] {
            var head = short(entries.count), tail: [UInt8] = []
            let after = at + 2 + 12 * entries.count + 4
            for entry in entries.sorted(by: { $0.tag < $1.tag }) {
                let size = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1][entry.type] ?? 1
                head += short(entry.tag) + short(entry.type) + long(entry.value.count / size)
                if entry.value.count <= 4 {
                    head += entry.value + [UInt8](repeating: 0, count: 4 - entry.value.count)
                } else {
                    head += long(after + tail.count)
                    tail += entry.value + (entry.value.count % 2 == 1 ? [0] : [])
                }
            }
            return head + long(0) + tail
        }
    }
}
#endif
