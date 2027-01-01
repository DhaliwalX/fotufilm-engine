import Foundation

/// The library's pictures of files that take long to draw one from, kept in the user's caches so
/// that each is drawn once, under a name made of the file's path, size and date: the smallest as
/// their pixels are, and larger ones packed, where the host packs them.
struct ThumbnailCache {
    typealias Picture = ThumbnailPixels.Picture
    let directory: URL

    /// The longest edge kept as pixels, and how long drawing must take for a picture to be.
    static let maxEdge = 192, worthwhile = 0.02
    /// How many bytes are kept, the oldest going first.
    static let limit = 512 << 20

    static let shared: ThumbnailCache? = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask).first
        .map { ThumbnailCache(directory: $0.appendingPathComponent("Fotufilm/Thumbnails", isDirectory: true)) }

    /// The picture of `url` at `maxEdge`, kept or drawn now.
    func picture(of url: URL, maxEdge: Int, packing: HostThumbnailer? = nil,
                 draw: () throws -> Picture) throws -> Picture {
        let packer = maxEdge > Self.maxEdge ? packing : nil
        guard maxEdge <= Self.maxEdge || packer != nil, let entry = entry(url, maxEdge: maxEdge)
        else { return try draw() }
        if let picture = kept(entry, packer: packer) { return picture }
        let start = Date()
        let picture = try draw()
        guard Date().timeIntervalSince(start) >= Self.worthwhile else { return picture }
        if let packer {
            if let bytes = packer.packed(picture) {
                write(([UInt8](bytes), picture.width, picture.height), to: entry)
            }
        } else {
            write(picture, to: entry)
        }
        return picture
    }

    /// The picture of `url` at `maxEdge`, if it is kept; the file is not read.
    func kept(of url: URL, maxEdge: Int, packing: HostThumbnailer? = nil) -> Picture? {
        entry(url, maxEdge: maxEdge).flatMap {
            kept($0, packer: maxEdge > Self.maxEdge ? packing : nil)
        }
    }

    private func kept(_ entry: Entry, packer: HostThumbnailer?) -> Picture? {
        guard !entry.packed || packer != nil, let kept = read(entry) else { return nil }
        return packer.map { $0.unpacked(Data(kept.pixels)) } ?? kept
    }

    private struct Entry {
        let file: URL
        /// What the picture is of, written with it.
        let subject: [UInt8]
        let packed: Bool
    }

    private func entry(_ url: URL, maxEdge: Int) -> Entry? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber, let date = attributes[.modificationDate] as? Date
        else { return nil }
        let subject = Array("1|\(maxEdge)|\(size)|\(date.timeIntervalSince1970)|\(url.path)".utf8)
        let name = subject.reduce(UInt64(0xCBF2_9CE4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
        return Entry(file: directory.appendingPathComponent(String(name, radix: 16)), subject: subject,
                     packed: maxEdge > Self.maxEdge)
    }

    /// The width, the height and the subject's length, four bytes each, then the subject and the
    /// pixels, or what they are packed in.
    private func read(_ entry: Entry) -> Picture? {
        guard let data = try? Data(contentsOf: entry.file), data.count > 12 else { return nil }
        let bytes = [UInt8](data)
        func number(_ i: Int) -> Int { (0..<4).reduce(0) { $0 | Int(bytes[i * 4 + $1]) << (8 * $1) } }
        let width = number(0), height = number(1), length = number(2)
        guard (1...4096).contains(width), (1...4096).contains(height),
              length == entry.subject.count, bytes.count > 12 + length,
              entry.packed || bytes.count == 12 + length + width * height * 4,
              bytes[12..<(12 + length)].elementsEqual(entry.subject) else { return nil }
        return (Array(bytes[(12 + length)...]), width, height)
    }

    private func write(_ picture: Picture, to entry: Entry) {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(12 + entry.subject.count + picture.pixels.count)
        for value in [picture.width, picture.height, entry.subject.count] {
            for shift in [0, 8, 16, 24] { bytes.append(UInt8(value >> shift & 255)) }
        }
        bytes += entry.subject
        bytes += picture.pixels
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? Data(bytes).write(to: entry.file, options: .atomic)
    }

    /// Takes the oldest away until what is left is within `limit`.
    func trim(to limit: Int = ThumbnailCache.limit) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        var kept = files.compactMap { file -> (URL, Int, Date)? in
            guard let values = try? file.resourceValues(forKeys: keys) else { return nil }
            return (file, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = kept.reduce(0) { $0 + $1.1 }
        guard total > limit else { return }
        kept.sort { $0.2 < $1.2 }
        for (file, size, _) in kept where total > limit {
            try? FileManager.default.removeItem(at: file)
            total -= size
        }
    }
}
