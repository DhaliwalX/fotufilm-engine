import Foundation

/// The small picture a camera leaves in each file it writes, 160 × 120 as Exif has it, found by
/// reading a few kilobytes: a RAW's or JPEG's larger preview is megabytes to read and decode, too
/// slow for a library that shows hundreds of pictures at once.
struct CameraThumbnail {
    /// A JPEG of its own, stored as the sensor reads.
    let jpeg: Data
    /// The file's Exif orientation, 1 to 8.
    let orientation: Int
    /// The colours its codes are in, which the small picture itself does not say.
    let colours: Colours
    enum Colours { case sRGB, adobeRGB, displayP3 }
    /// The photograph's own width over its height, upright, which the small picture's need not be;
    /// nil where the file does not say.
    let shape: Double?

    /// The longest edge the stored picture is large enough for.
    static let maxEdge = 160

    /// The picture in the file, or nil where it holds none, or is a JPEG whose colours only its
    /// profile tells.
    init?(_ url: URL) {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        var reader = ExifReader(file: file)
        guard let (isJPEG, stored) = reader.begin() else { return nil }
        var size = stored

        var orientation = 1, colours = Colours.sRGB, found: (offset: Int, count: Int)?
        var directory = reader.long(at: 4) ?? 0
        for index in 0..<8 where directory > 0 {
            guard let (tags, next) = reader.directory(at: directory) else { break }
            if index == 0 {
                if let turned = tags[0x0112], (1...8).contains(turned) { orientation = turned }
                if let exif = tags[0x8769], let (own, _) = reader.directory(at: exif) {
                    // Anything but sRGB is only called uncalibrated: a phone's Display P3, or the
                    // one other space a camera offers.
                    if let space = own[0xA001], space != 1 {
                        colours = reader.text(0x010F, in: directory) == "Apple" ? .displayP3 : .adobeRGB
                    }
                }
                size = size ?? reader.size(inDirectoryAt: directory)
            }
            // The least of them; a full preview may be listed the same way.
            if let offset = tags[0x0201], let count = tags[0x0202], (64..<65536).contains(count),
               count < found?.count ?? .max { found = (offset, count) }
            directory = next
        }
        guard let found, !(isJPEG && colours == .adobeRGB),
              let jpeg = reader.bytes(at: found.offset, count: found.count),
              jpeg.starts(with: [0xFF, 0xD8]) else { return nil }
        self.jpeg = Data(jpeg)
        self.orientation = orientation
        self.colours = colours
        shape = size.map { size in
            let (w, h) = (Double(size.width), Double(size.height))
            return orientation >= 5 ? h / w : w / h
        }
    }
}

/// Small upright RGBA pictures.
enum ThumbnailPixels {
    typealias Picture = (pixels: [UInt8], width: Int, height: Int)

    /// Turned upright by an Exif orientation.
    static func upright(_ picture: Picture, orientation: Int) -> Picture {
        guard (2...8).contains(orientation) else { return picture }
        let (w, h) = (picture.width, picture.height), swaps = orientation >= 5
        let ow = swaps ? h : w, oh = swaps ? w : h
        var out = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<oh {
            for x in 0..<ow {
                let (u, v) = switch orientation {
                case 2: (w - 1 - x, y)
                case 3: (w - 1 - x, h - 1 - y)
                case 4: (x, h - 1 - y)
                case 5: (y, x)
                case 6: (y, h - 1 - x)
                case 7: (w - 1 - y, h - 1 - x)
                default: (w - 1 - y, x)
                }
                for c in 0..<4 { out[(y * ow + x) * 4 + c] = picture.pixels[(v * w + u) * 4 + c] }
            }
        }
        return (out, ow, oh)
    }

    /// Without the black bars a camera fills Exif's 4:3 with round a photograph of another `shape`;
    /// nil where the picture is of another shape without them, squeezed or cut to fit.
    static func withoutBars(_ picture: Picture, shape: Double?) -> Picture? {
        let (pixels, w, h) = picture
        guard let shape, abs(Double(w) / Double(h) / shape - 1) > 0.02 else { return picture }
        let wide = shape > Double(w) / Double(h)
        // Along the bars and across them: they lie above and below a wide picture.
        let extent = wide ? h : w, length = wide ? w : h
        let kept = wide ? Double(w) / shape : Double(h) * shape
        let bar = Int(((Double(extent) - kept) / 2).rounded(.up))
        guard bar > 0, extent - 2 * bar > 0 else { return picture }
        func dark(_ i: Int) -> Bool {
            (0..<length).allSatisfy { j in
                let at = ((wide ? i : j) * w + (wide ? j : i)) * 4
                return max(pixels[at], pixels[at + 1], pixels[at + 2]) <= 40
            }
        }
        // The line next to the picture has some of it.
        guard (0..<(bar - 1)).allSatisfy({ dark($0) && dark(extent - 1 - $0) }) else { return nil }
        // As much off the other way keeps the photograph's shape.
        let rest = max(0, (length - Int((Double(extent - 2 * bar) * (wide ? shape : 1 / shape)).rounded())) / 2)
        let xs = wide ? rest..<(w - rest) : bar..<(w - bar), ys = wide ? bar..<(h - bar) : rest..<(h - rest)
        var out: [UInt8] = []
        out.reserveCapacity(xs.count * ys.count * 4)
        for y in ys { out += pixels[((y * w + xs.lowerBound) * 4)..<((y * w + xs.upperBound) * 4)] }
        return (out, xs.count, ys.count)
    }
}
