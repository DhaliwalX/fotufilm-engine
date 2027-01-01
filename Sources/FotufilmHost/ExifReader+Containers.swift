import Foundation

/// Where a picture that is not itself a TIFF or a JPEG keeps its size and its Exif: Canon's CR3,
/// HEIF and AVIF, PNG, WebP and OpenEXR.
extension ExifReader {
    struct Contents {
        /// Upright where the container turns the picture itself.
        var size: (width: Int, height: Int)?
        /// Where each TIFF record starts.
        var records: [Int] = []
    }

    /// Nil where the file is none of these, or is damaged.
    mutating func contents() -> Contents? {
        base = 0
        guard let head = bytes(at: 0, count: 16).map(Array.init) else { return nil }
        if head[4..<8].elementsEqual("ftyp".utf8) {
            littleEndian = false
            return head[8..<12].elementsEqual("crx ".utf8) ? canonRAW() : heif()
        }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return png() }
        if head.starts(with: "RIFF".utf8), head[8..<12].elementsEqual("WEBP".utf8) { return webP() }
        if head.starts(with: [0x76, 0x2F, 0x31, 0x01]) { return openEXR() }
        if head.starts(with: [0xFF, 0xD8]) { return size(ofJPEGAt: 0).map { Contents(size: $0) } }
        return nil
    }

    /// A RAW's own size where neither its Exif nor its embedded JPEG says it: Fujifilm's, beside
    /// its picture, and Panasonic's, as borders on its sensor. Sideways as stored.
    /// `preview` is the size of the embedded JPEG, whose shape is the photograph's.
    mutating func makersSize(recordAt start: Int, preview: (width: Int, height: Int)?)
        -> (width: Int, height: Int)? {
        let (order, at) = (littleEndian, base)
        defer { (littleEndian, base) = (order, at) }
        base = 0
        if bytes(at: 0, count: 15)?.elementsEqual("FUJIFILMCCD-RAW".utf8) == true {
            littleEndian = false
            guard var entry = long(at: 92), let count = long(at: entry), count <= 512 else { return nil }
            entry += 4
            for _ in 0..<count {
                guard let tag = short(at: entry), let length = short(at: entry + 2) else { return nil }
                if tag == 0x0111, length == 4, let height = short(at: entry + 4),
                   let width = short(at: entry + 6), width > 0, height > 0 {
                    // The oldest sensors, turned by an eighth, state half of one side.
                    guard let preview, abs(Double(width * preview.height) / Double(height * preview.width) - 1) < 0.03
                    else { return nil }
                    return (width, height)
                }
                entry += 4 + length
            }
            return nil
        }
        base = start
        littleEndian = true
        guard bytes(at: 0, count: 4)?.elementsEqual([0x49, 0x49, 0x55, 0]) == true, let first = long(at: 4),
              let (tags, _) = directory(at: first) else { return nil }
        // Its borders by tag: the shape chosen on the camera, or else the whole sensor's.
        for (top, left, bottom, right) in [(0x2F, 0x30, 0x31, 0x32), (4, 5, 6, 7)] {
            if let top = tags[top], let left = tags[left], let bottom = tags[bottom], let right = tags[right],
               bottom > top, right > left { return (right - left, bottom - top) }
        }
        return nil
    }

    // MARK: Boxes of an ISO base media file

    private typealias Box = (kind: String, start: Int, end: Int)

    private mutating func boxes(from: Int, to: Int) -> [Box] {
        var at = from, found: [Box] = []
        while at + 8 <= to, found.count < 256, var length = long(at: at),
              let name = bytes(at: at + 4, count: 4) {
            var start = at + 8
            if length == 1 {
                guard let high = long(at: at + 8), let low = long(at: at + 12), high < 1 << 16 else { break }
                length = high << 32 | low
                start += 8
            } else if length == 0 {
                length = to - at
            }
            guard length >= start - at, at + length <= to else { break }
            found.append((String(decoding: name, as: UTF8.self), start, at + length))
            at += length
        }
        return found
    }

    private mutating func canonRAW() -> Contents? {
        guard let movie = boxes(from: 0, to: length).first(where: { $0.kind == "moov" }),
              // The first box in it is Canon's own, named by the 16 bytes before its boxes.
              let canon = boxes(from: movie.start, to: movie.end).first(where: { $0.kind == "uuid" })
        else { return nil }
        let own = boxes(from: canon.start + 16, to: canon.end)
        return Contents(records: ["CMT1", "CMT2"].compactMap { kind in
            own.first { $0.kind == kind }?.start
        })
    }

    private mutating func heif() -> Contents? {
        guard let meta = boxes(from: 0, to: length).first(where: { $0.kind == "meta" }) else { return nil }
        let parts = boxes(from: meta.start + 4, to: meta.end)
        var found = Contents()
        if let properties = parts.first(where: { $0.kind == "iprp" }),
           let all = boxes(from: properties.start, to: properties.end).first(where: { $0.kind == "ipco" }) {
            // The picture is the largest of its tiles, its small copy and itself.
            var turned = false
            for property in boxes(from: all.start, to: all.end) {
                if property.kind == "ispe", let width = long(at: property.start + 4),
                   let height = long(at: property.start + 8), max(width, height) < 1 << 24,
                   width * height > (found.size.map { $0.width * $0.height } ?? 0) {
                    found.size = (width, height)
                } else if property.kind == "irot", let turn = bytes(at: property.start, count: 1)?.first {
                    turned = turn & 1 == 1
                }
            }
            if turned, let size = found.size { found.size = (size.height, size.width) }
        }
        if let items = parts.first(where: { $0.kind == "iinf" }), let item = exifItem(in: items),
           let places = parts.first(where: { $0.kind == "iloc" }), let at = place(of: item, in: places),
           // The record follows the length of what comes before it.
           let lead = long(at: at), lead < 1024 {
            found.records = [at + 4 + lead]
        }
        return found
    }

    /// The number of the item that is the picture's Exif.
    private mutating func exifItem(in box: Box) -> Int? {
        guard let version = bytes(at: box.start, count: 1)?.first else { return nil }
        for entry in boxes(from: box.start + (version == 0 ? 6 : 8), to: box.end) where entry.kind == "infe" {
            guard let version = bytes(at: entry.start, count: 1)?.first, version >= 2 else { continue }
            let wide = version >= 3 ? 4 : 2
            guard let kind = bytes(at: entry.start + 4 + wide + 2, count: 4),
                  kind.elementsEqual("Exif".utf8) else { continue }
            return number(at: entry.start + 4, bytes: wide)
        }
        return nil
    }

    /// Where an item's bytes lie in the file.
    private mutating func place(of item: Int, in box: Box) -> Int? {
        guard let version = bytes(at: box.start, count: 1)?.first, version <= 2,
              let sizes = short(at: box.start + 4) else { return nil }
        let offset = sizes >> 12, length = sizes >> 8 & 15, before = sizes >> 4 & 15
        let index = version == 0 ? 0 : sizes & 15, wide = version < 2 ? 2 : 4
        guard let count = number(at: box.start + 6, bytes: wide) else { return nil }
        var at = box.start + 6 + wide
        for _ in 0..<min(count, 4096) {
            guard let id = number(at: at, bytes: wide) else { return nil }
            at += wide
            var inFile = true
            if version > 0 {
                guard let method = short(at: at) else { return nil }
                inFile = method & 15 == 0
                at += 2
            }
            at += 2
            guard let start = number(at: at, bytes: before), let extents = short(at: at + before)
            else { return nil }
            at += before + 2
            if id == item {
                guard inFile, let first = number(at: at + index, bytes: offset) else { return nil }
                return start + first
            }
            at += extents * (index + offset + length)
        }
        return nil
    }

    // MARK: Others

    private mutating func png() -> Contents? {
        littleEndian = false
        guard let width = long(at: 16), let height = long(at: 20) else { return nil }
        var found = Contents(size: (width, height)), at = 8
        for _ in 0..<4096 {
            guard let length = long(at: at), let kind = bytes(at: at + 4, count: 4) else { break }
            if kind.elementsEqual("eXIf".utf8) { found.records = [at + 8]; break }
            at += 12 + length
        }
        return found
    }

    private mutating func webP() -> Contents? {
        littleEndian = true
        var found = Contents(), at = 12
        for _ in 0..<4096 {
            guard let kind = bytes(at: at, count: 4), let length = long(at: at + 4) else { break }
            switch String(decoding: kind, as: UTF8.self) {
            case "VP8X":
                if let w = number(at: at + 12, bytes: 3), let h = number(at: at + 15, bytes: 3) {
                    found.size = (w + 1, h + 1)
                }
            case "VP8 " where found.size == nil:
                if let w = short(at: at + 14), let h = short(at: at + 16) { found.size = (w & 0x3FFF, h & 0x3FFF) }
            case "VP8L" where found.size == nil:
                if let packed = long(at: at + 9) { found.size = (packed & 0x3FFF + 1, packed >> 14 & 0x3FFF + 1) }
            case "EXIF":
                let named = bytes(at: at + 8, count: 6)?.elementsEqual([0x45, 0x78, 0x69, 0x66, 0, 0]) == true
                found.records = [at + 8 + (named ? 6 : 0)]
            default: break
            }
            at += 8 + length + length % 2
        }
        return found
    }

    private mutating func openEXR() -> Contents? {
        littleEndian = true
        var at = 8
        func word(_ reader: inout ExifReader) -> String? {
            var letters: [UInt8] = []
            while letters.count < 256, let letter = reader.bytes(at: at, count: 1)?.first {
                at += 1
                if letter == 0 { return String(decoding: letters, as: UTF8.self) }
                letters.append(letter)
            }
            return nil
        }
        for _ in 0..<512 {
            guard let name = word(&self), !name.isEmpty, word(&self) != nil, let length = long(at: at)
            else { return nil }
            at += 4
            if name == "dataWindow", length == 16 {
                let edge = (0..<4).compactMap { long(at: at + 4 * $0).map { Int(Int32(truncatingIfNeeded: $0)) } }
                return edge.count == 4 && edge[2] >= edge[0] && edge[3] >= edge[1]
                    ? Contents(size: (edge[2] - edge[0] + 1, edge[3] - edge[1] + 1)) : nil
            }
            at += length
        }
        return nil
    }

    /// A whole number of up to eight bytes; none reads as zero.
    private mutating func number(at offset: Int, bytes count: Int) -> Int? {
        guard count > 0 else { return 0 }
        guard count <= 8, let read = bytes(at: offset, count: count) else { return nil }
        let value = (littleEndian ? read.reversed() : Array(read)).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return value < 1 << 48 ? Int(value) : nil
    }

    private var length: Int {
        (try? file.seekToEnd()).flatMap { Int(exactly: $0) } ?? 0
    }
}
