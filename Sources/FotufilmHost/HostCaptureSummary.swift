import Foundation

/// How a photograph was taken, as the editor's histogram states it: the camera, the lens and the
/// exposure the file records. What a file does not say is nil.
struct HostCaptureSummary: Equatable {
    var make: String?, model: String?, lens: String?
    /// The focal length on the camera, and its 35 mm equivalent, in mm.
    var focalLength: Double?, focalLength35: Double?
    var fNumber: Double?
    /// Seconds.
    var exposureTime: Double?
    var iso: Double?

    /// The speed a file states. The rating is 65535 where the speed is above what it can hold, and
    /// ImageIO reads none of a CR3's; it is then in the records Exif 2.3 added.
    static func speed(rating: Double?, index: Double?, speed: Double?) -> Double? {
        rating.flatMap { $0 < 65535 ? $0 : nil } ?? index ?? speed
    }

    /// The fields the descriptor carries (`image.capture`), nil for a file that says nothing.
    var descriptor: [String: Any]? {
        var fields: [String: Any] = [:]
        for (key, value) in [("make", make), ("model", model), ("lens", lens)] {
            let text = value?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
            if let text, !text.isEmpty { fields[key] = text }
        }
        for (key, value) in [("focalLength", focalLength), ("focalLength35", focalLength35),
                             ("fNumber", fNumber), ("exposureTime", exposureTime), ("iso", iso)] {
            if let value, value.isFinite, value > 0 { fields[key] = value }
        }
        return fields.isEmpty ? nil : fields
    }
}

#if canImport(ImageIO)
import ImageIO

extension HostCaptureSummary {
    /// From the records `HostCaptureMetadata` keeps of a file.
    init(_ records: [String: Any]) {
        let exif = records[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let aux = records[kCGImagePropertyExifAuxDictionary as String] as? [String: Any] ?? [:]
        let tiff = records[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        func number(_ key: CFString) -> Double? { (exif[key as String] as? NSNumber)?.doubleValue }
        make = tiff[kCGImagePropertyTIFFMake as String] as? String
        model = tiff[kCGImagePropertyTIFFModel as String] as? String
        lens = exif[kCGImagePropertyExifLensModel as String] as? String
            ?? aux[kCGImagePropertyExifAuxLensModel as String] as? String
        focalLength = number(kCGImagePropertyExifFocalLength)
        focalLength35 = number(kCGImagePropertyExifFocalLenIn35mmFilm)
        fNumber = number(kCGImagePropertyExifFNumber)
        exposureTime = number(kCGImagePropertyExifExposureTime)
        iso = Self.speed(
            rating: (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue,
            index: number(kCGImagePropertyExifRecommendedExposureIndex),
            speed: number(kCGImagePropertyExifISOSpeed))
    }
}
#endif
