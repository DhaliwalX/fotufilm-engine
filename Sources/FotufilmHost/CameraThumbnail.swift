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
        var reader = Reader(file: file)
        guard let head = reader.bytes(at: 0, count: 92) else { return nil }

        var isJPEG = false, size: (width: Int, height: Int)?
        if head.starts(with: [0xFF, 0xD8]) {
            isJPEG = true
            guard let base = reader.exif(inJPEGAt: 0) else { return nil }
            size = reader.size(ofJPEGAt: 0)
            reader.base = base
        } else if head.starts(with: Array("FUJIFILMCCD-RAW".utf8)) {
            // Fujifilm's RAW names the JPEG it carries, whose Exif is the file's.
            reader.littleEndian = false
            guard let preview = reader.long(at: 84), let base = reader.exif(inJPEGAt: preview)
            else { return nil }
            size = reader.size(ofJPEGAt: preview)
            reader.base = base
        }
        guard let order = reader.bytes(at: 0, count: 2), order[0] == order[1],
              order[0] == 0x49 || order[0] == 0x4D else { return nil }
        reader.littleEndian = order[0] == 0x49

        var orientation = 1, colours = Colours.sRGB, found: (offset: Int, count: Int)?
        var directory = reader.long(at: 4) ?? 0
        for index in 0..<8 where directory > 0 {
            guard let (tags, next) = reader.directory(at: directory) else { break }
            func larger(_ tags: [Int: Int], _ width: Int, _ height: Int) {
                if let w = tags[width], let h = tags[height], w > 0, h > 0,
                   w > size?.width ?? CameraThumbnail.maxEdge { size = (w, h) }
            }
            if index == 0 {
                if let turned = tags[0x0112], (1...8).contains(turned) { orientation = turned }
                if let exif = tags[0x8769], let (own, _) = reader.directory(at: exif) {
                    // Anything but sRGB is only called uncalibrated: a phone's Display P3, or the
                    // one other space a camera offers.
                    if let space = own[0xA001], space != 1 {
                        colours = reader.make(at: directory) == "Apple" ? .displayP3 : .adobeRGB
                    }
                    if size == nil { larger(own, 0xA002, 0xA003) }
                }
                // Nikon says the sensor picture's size in a directory below the first.
                if size == nil {
                    for below in reader.directories(below: directory) {
                        if let (own, _) = reader.directory(at: below) { larger(own, 0x0100, 0x0101) }
                    }
                }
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

    /// A file read a block at a time, its numbers in the order it states, from where its TIFF
    /// record starts.
    private struct Reader {
        let file: FileHandle
        var base = 0, littleEndian = true
        private var block: [UInt8] = [], start = 0

        init(file: FileHandle) { self.file = file }

        mutating func bytes(at offset: Int, count: Int) -> ArraySlice<UInt8>? {
            let from = base + offset
            guard offset >= 0, count > 0 else { return nil }
            if from < start || from + count > start + block.count {
                guard (try? file.seek(toOffset: UInt64(from))) != nil,
                      let read = try? file.read(upToCount: max(count, 16384)), read.count >= count
                else { return nil }
                block = [UInt8](read)
                start = from
            }
            return ArraySlice(block[(from - start)..<(from - start + count)].map { $0 })
        }

        mutating func short(at offset: Int) -> Int? {
            guard let b = bytes(at: offset, count: 2) else { return nil }
            return littleEndian ? Int(b[0]) | Int(b[1]) << 8 : Int(b[0]) << 8 | Int(b[1])
        }

        mutating func long(at offset: Int) -> Int? {
            guard let b = bytes(at: offset, count: 4) else { return nil }
            return (littleEndian ? [3, 2, 1, 0] : [0, 1, 2, 3]).reduce(0) { $0 << 8 | Int(b[$1]) }
        }

        /// A directory's single whole numbers by tag, and where the next one lies.
        mutating func directory(at offset: Int) -> (tags: [Int: Int], next: Int)? {
            guard let count = short(at: offset), (1...512).contains(count) else { return nil }
            var tags: [Int: Int] = [:]
            for i in 0..<count {
                let entry = offset + 2 + 12 * i
                guard let tag = short(at: entry), let type = short(at: entry + 2),
                      let values = long(at: entry + 4) else { return nil }
                guard values == 1 else { continue }
                tags[tag] = type == 3 ? short(at: entry + 8) : type == 4 || type == 13 ? long(at: entry + 8) : nil
            }
            return (tags, long(at: offset + 2 + 12 * count) ?? 0)
        }

        /// The camera's maker, as its first five letters.
        mutating func make(at offset: Int) -> String? {
            guard let count = short(at: offset), (1...512).contains(count) else { return nil }
            for i in 0..<count {
                let entry = offset + 2 + 12 * i
                guard short(at: entry) == 0x010F, let length = long(at: entry + 4), length > 5,
                      let at = long(at: entry + 8), let name = bytes(at: at, count: 5) else { continue }
                return String(decoding: name, as: UTF8.self)
            }
            return nil
        }

        /// The directories a directory names as below it (SubIFDs).
        mutating func directories(below offset: Int) -> [Int] {
            guard let count = short(at: offset), (1...512).contains(count) else { return [] }
            for i in 0..<count {
                let entry = offset + 2 + 12 * i
                guard short(at: entry) == 0x014A, let values = long(at: entry + 4),
                      (1...8).contains(values) else { continue }
                guard let first = values == 1 ? entry + 8 : long(at: entry + 8) else { return [] }
                var below: [Int] = []
                for k in 0..<values { if let at = long(at: first + 4 * k) { below.append(at) } }
                return below
            }
            return []
        }

        /// The size of the JPEG at `offset`, from its frame header.
        mutating func size(ofJPEGAt offset: Int) -> (width: Int, height: Int)? {
            let order = littleEndian
            littleEndian = false
            defer { littleEndian = order }
            var at = offset + 2
            for _ in 0..<64 {
                guard let marker = short(at: at), marker >> 8 == 0xFF, marker != 0xFFDA,
                      let length = short(at: at + 2) else { return nil }
                if (0xFFC0...0xFFCF).contains(marker), ![0xFFC4, 0xFFC8, 0xFFCC].contains(marker) {
                    guard let height = short(at: at + 5), let width = short(at: at + 7),
                          width > 0, height > 0 else { return nil }
                    return (width, height)
                }
                at += 2 + length
            }
            return nil
        }

        /// Where the TIFF record of the JPEG at `offset` starts.
        mutating func exif(inJPEGAt offset: Int) -> Int? {
            let order = littleEndian
            littleEndian = false
            defer { littleEndian = order }
            var at = offset + 2
            for _ in 0..<16 {
                guard let marker = short(at: at), marker >> 8 == 0xFF, marker != 0xFFDA,
                      let length = short(at: at + 2) else { return nil }
                if marker == 0xFFE1, let name = bytes(at: at + 4, count: 6), name.elementsEqual([0x45, 0x78, 0x69, 0x66, 0, 0]) {
                    return base + at + 10
                }
                at += 2 + length
            }
            return nil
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
