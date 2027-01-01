import Foundation

/// A file read a block at a time, its numbers in the order it states, from where its TIFF
/// record starts.
struct ExifReader {
    let file: FileHandle
    var base = 0, littleEndian = true
    private var block: [UInt8] = [], blockStart = 0

    init(file: FileHandle) { self.file = file }

    /// Goes to the file's TIFF record: its own, its Exif's in a JPEG, or that of the JPEG Fujifilm's
    /// RAW carries, whose Exif is the file's. The size is the JPEG's.
    mutating func begin() -> (isJPEG: Bool, size: (width: Int, height: Int)?)? {
        guard let head = bytes(at: 0, count: 92) else { return nil }
        var isJPEG = false, size: (width: Int, height: Int)?
        if head.starts(with: [0xFF, 0xD8]) {
            isJPEG = true
            size = self.size(ofJPEGAt: 0)
            guard let record = exif(inJPEGAt: 0) else { return nil }
            base = record
        } else if head.starts(with: Array("FUJIFILMCCD-RAW".utf8)) {
            littleEndian = false
            guard let preview = long(at: 84), let record = exif(inJPEGAt: preview) else { return nil }
            size = self.size(ofJPEGAt: preview)
            base = record
        }
        guard let order = bytes(at: 0, count: 2), order[0] == order[1], order[0] == 0x49 || order[0] == 0x4D
        else { return nil }
        littleEndian = order[0] == 0x49
        return (isJPEG, size)
    }

    mutating func bytes(at offset: Int, count: Int) -> ArraySlice<UInt8>? {
        let from = base + offset
        guard offset >= 0, count > 0 else { return nil }
        if from < blockStart || from + count > blockStart + block.count {
            guard (try? file.seek(toOffset: UInt64(from))) != nil,
                  let read = try? file.read(upToCount: max(count, 16384)), read.count >= count
            else { return nil }
            block = [UInt8](read)
            blockStart = from
        }
        return ArraySlice(block[(from - blockStart)..<(from - blockStart + count)].map { $0 })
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

    /// What a directory says under `tag`: how many of what type, and where they lie.
    private mutating func entry(_ tag: Int, in directory: Int) -> (type: Int, count: Int, at: Int)? {
        guard let count = short(at: directory), (1...512).contains(count) else { return nil }
        for i in 0..<count {
            let entry = directory + 2 + 12 * i
            guard let found = short(at: entry) else { return nil }
            guard found == tag else { continue }
            guard let type = short(at: entry + 2), let values = long(at: entry + 4), values > 0,
                  let width = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 9: 4, 10: 8, 13: 4][type] else { return nil }
            if values <= 4 / width { return (type, values, entry + 8) }
            guard let at = long(at: entry + 8) else { return nil }
            return (type, values, at)
        }
        return nil
    }

    mutating func text(_ tag: Int, in directory: Int) -> String? {
        guard let (type, count, at) = entry(tag, in: directory), type == 2, count <= 1024,
              let read = bytes(at: at, count: count) else { return nil }
        return String(decoding: read.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// The first number under a tag, whole or a fraction.
    mutating func number(_ tag: Int, in directory: Int) -> Double? {
        guard let (type, _, at) = entry(tag, in: directory) else { return nil }
        switch type {
        case 3: return short(at: at).map(Double.init)
        case 4: return long(at: at).map(Double.init)
        case 5:
            guard let over = long(at: at), let under = long(at: at + 4), under > 0 else { return nil }
            return Double(over) / Double(under)
        default: return nil
        }
    }

    /// The photograph's size as stored: by its Exif, by a directory below the file's first, as
    /// Nikon says it, or by the first itself; never that of a camera's small picture.
    mutating func size(inDirectoryAt directory: Int) -> (width: Int, height: Int)? {
        func largest(_ directories: [Int], _ width: Int, _ height: Int) -> (width: Int, height: Int)? {
            var size: (width: Int, height: Int)?
            for at in directories {
                guard let (tags, _) = self.directory(at: at), let w = tags[width], let h = tags[height],
                      h > 0, w > size?.width ?? CameraThumbnail.maxEdge else { continue }
                size = (w, h)
            }
            return size
        }
        let exif = self.directory(at: directory)?.tags[0x8769]
        return largest(exif.map { [$0] } ?? [], 0xA002, 0xA003)
            ?? largest(directories(below: directory), 0x0100, 0x0101)
            ?? largest([directory], 0x0100, 0x0101)
    }

    /// The directories a directory names as below it (SubIFDs).
    mutating func directories(below offset: Int) -> [Int] {
        guard let (_, count, first) = entry(0x014A, in: offset), count <= 8 else { return [] }
        var below: [Int] = []
        for k in 0..<count { if let at = long(at: first + 4 * k) { below.append(at) } }
        return below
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
