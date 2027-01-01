import Foundation

/// What a file says of itself, for the photo library: its size, when and how it was taken, and a
/// movie's length, read without decoding its picture. What it does not say is nil.
struct HostPhotoInfo {
    /// Upright.
    var width: Int?, height: Int?
    /// The camera's own clock as Exif writes it, "2026:12:14 15:41:02".
    var taken: String?
    /// The colour space a still's profile names.
    var colorProfile: String?
    var capture: HostCaptureSummary?
    /// Seconds, and frames per second.
    var duration: Double?, frameRate: Double?

    var descriptor: [String: Any] {
        var fields: [String: Any] = [:]
        fields["width"] = width
        fields["height"] = height
        fields["taken"] = taken
        fields["colorProfile"] = colorProfile
        fields["capture"] = capture?.descriptor
        fields["duration"] = duration
        fields["frameRate"] = frameRate
        return fields
    }

    static func read(_ url: URL) throws -> HostPhotoInfo {
        if let videos = HostPlatform.current.videoSource, videos.isMovie(url) {
            let movie = try videos.open(url)
            return HostPhotoInfo(width: movie.width, height: movie.height,
                                 duration: movie.duration - movie.start, frameRate: movie.frameRate)
        }
        #if canImport(ImageIO)
        return HostPhotoInfo(imageIO: url) ?? HostPhotoInfo()
        #else
        return HostPhotoInfo(exif: url) ?? HostPhotoInfo()
        #endif
    }

    /// From the file's own records: the Exif of a JPEG, a TIFF or a RAW made like one, and what
    /// other containers state (`ExifReader.contents`).
    init?(exif url: URL) {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        var reader = ExifReader(file: file)
        if let (_, stored) = reader.begin() {
            read(&reader, recordAt: reader.base,
                 size: reader.makersSize(recordAt: reader.base, preview: stored) ?? stored)
        } else if let found = reader.contents() {
            (width, height) = (found.size?.width, found.size?.height)
            // What turns such a picture is in its container, not in its Exif.
            for record in found.records { read(&reader, recordAt: record, sized: found.size != nil) }
        } else {
            return nil
        }
    }

    /// Adds what the TIFF record at `start` says.
    private mutating func read(_ reader: inout ExifReader, recordAt start: Int,
                               size stored: (width: Int, height: Int)? = nil, sized: Bool = false) {
        reader.base = start
        guard let order = reader.bytes(at: 0, count: 2) else { return }
        reader.littleEndian = order.first == 0x49
        guard let first = reader.long(at: 4), let (tags, _) = reader.directory(at: first) else { return }
        if !sized, let size = stored ?? reader.size(inDirectoryAt: first) {
            let turned = (5...8).contains(tags[0x0112] ?? 1)
            (width, height) = turned ? (size.height, size.width) : (size.width, size.height)
        }
        // A CR3's Exif is a record of its own.
        let exif = tags[0x8769] ?? first
        var said = capture ?? HostCaptureSummary()
        said.make = said.make ?? reader.text(0x010F, in: first)
        said.model = said.model ?? reader.text(0x0110, in: first)
        said.lens = said.lens ?? reader.text(0xA434, in: exif)
        said.focalLength = said.focalLength ?? reader.number(0x920A, in: exif)
        said.focalLength35 = said.focalLength35 ?? reader.number(0xA405, in: exif)
        said.fNumber = said.fNumber ?? reader.number(0x829D, in: exif)
        said.exposureTime = said.exposureTime ?? reader.number(0x829A, in: exif)
        said.iso = said.iso ?? HostCaptureSummary.speed(
            // Panasonic's stands in the first directory.
            rating: reader.number(0x8827, in: exif) ?? reader.number(0x0017, in: first),
            index: reader.number(0x8832, in: exif), speed: reader.number(0x8833, in: exif))
        capture = said
        taken = taken ?? reader.text(0x9003, in: exif)
    }

    init(width: Int? = nil, height: Int? = nil, duration: Double? = nil, frameRate: Double? = nil) {
        self.width = width
        self.height = height
        self.duration = duration
        self.frameRate = frameRate
    }
}

#if canImport(ImageIO)
import ImageIO

extension HostPhotoInfo {
    init?(imageIO url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(
                source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [String: Any]
        else { return nil }
        func number(_ key: CFString) -> Int? { (properties[key as String] as? NSNumber)?.intValue }
        self.init(width: number(kCGImagePropertyPixelWidth), height: number(kCGImagePropertyPixelHeight))
        if (5...8).contains(number(kCGImagePropertyOrientation) ?? 1) { swap(&width, &height) }
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
        taken = exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String
        colorProfile = properties[kCGImagePropertyProfileName as String] as? String
        capture = HostCaptureSummary(properties)
    }
}
#endif

extension HostService {
    func photoInfo(_ parameters: [String: Any]) throws -> Answer {
        guard let path = parameters["path"] as? String, !path.isEmpty else {
            throw HostEngine.Failure(description: "No file was named.")
        }
        let url = URL(fileURLWithPath: path)
        // A failure, for the caller to ask again once the file is here.
        guard !HostFileReach.isAway(url) else {
            throw HostEngine.Failure(description: "\(url.lastPathComponent) is not downloaded.")
        }
        return try answer(HostPhotoInfo.read(url).descriptor)
    }
}
