import Foundation

/// A Nikon NEF's sensor samples as the camera recorded them: one value per photosite, behind its
/// colour filter, before any decoder has made a picture of them. A pixel shift series is merged
/// from these (`PixelShiftMerge`), which no decoded picture allows: a decoder has already filled
/// in the two colours each photosite did not record.
///
/// Read here are the files a Nikon Z camera writes as Lossless Compressed, 12 or 14 bits. High
/// Efficiency files are another codec and are refused by name.
public struct NikonRawFrame: Sendable {
    public enum Failure: LocalizedError, Equatable {
        case notNikonRaw
        case compression(String)
        case damaged

        public var errorDescription: String? {
            switch self {
            case .notNikonRaw:
                return "This is not a Nikon RAW file."
            case .compression(let name):
                return "This Nikon RAW file is saved as \(name), which cannot be merged. "
                    + "Set the camera's RAW recording to Lossless Compression."
            case .damaged:
                return "This Nikon RAW file is damaged or cut short."
            }
        }
    }

    /// A frame's place in a pixel shift series, as the camera wrote it.
    public struct Shift: Equatable, Sendable {
        /// What the frames of one series share.
        public var series: UInt32
        /// The frame's number in its series, from 1.
        public var frame: Int

        public init(series: UInt32, frame: Int) {
            self.series = series
            self.frame = frame
        }
    }

    /// A rectangle of photosites.
    public struct Area: Equatable, Sendable {
        public var x: Int, y: Int, width: Int, height: Int

        public init(x: Int, y: Int, width: Int, height: Int) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    /// What a file says of its samples without decoding them.
    public struct Header: Equatable, Sendable {
        public var make: String?
        public var model: String?
        /// The picture's orientation as EXIF numbers it, 1 where the file does not say.
        public var orientation: Int
        /// The mosaic's size in photosites.
        public var width: Int, height: Int
        public var bitsPerSample: Int
        /// The colour filters of the mosaic's first two rows and columns, by rows: 0 red,
        /// 1 green, 2 blue.
        public var pattern: [UInt8]
        /// What each of those four photosites reads in the dark.
        public var black: [UInt16]
        /// The photosites the camera's own pictures are made of.
        public var crop: Area
        /// Nil for a frame that is not of a pixel shift series.
        public var shift: Shift?

        fileprivate var strip: Range<Int>
        fileprivate var predictors: [UInt16]
    }

    public var header: Header
    /// `header.width * header.height` values by rows.
    public var samples: [UInt16]

    public init(header: Header, samples: [UInt16]) {
        self.header = header
        self.samples = samples
    }

    /// The header of `data`, read from its first few kilobytes' worth of directories.
    public static func header(of data: Data) throws -> Header {
        try data.withUnsafeBytes { try Parser(bytes: $0).header() }
    }

    /// The frame `data` holds.
    public static func read(_ data: Data) throws -> NikonRawFrame {
        try data.withUnsafeBytes { bytes in
            let header = try Parser(bytes: bytes).header()
            let strip = UnsafeRawBufferPointer(rebasing: bytes[header.strip])
            let samples = try decode(strip, width: header.width, height: header.height,
                                     bits: header.bitsPerSample, predictors: header.predictors)
            return NikonRawFrame(header: header, samples: samples)
        }
    }

    // MARK: - Lossless samples

    /// The codes a lossless file's differences are written in: how many codes there are of each
    /// length from one bit up, then what each stands for, shortest first: the number of bits of
    /// the difference that follow it.
    static func codes(bits: Int) -> (counts: [UInt8], lengths: [UInt8]) {
        bits == 14
            ? ([0, 1, 4, 2, 2, 3, 1, 2], [7, 6, 8, 5, 9, 4, 10, 3, 11, 12, 2, 0, 1, 13, 14])
            : ([0, 1, 4, 2, 3, 1, 2, 0], [5, 4, 6, 3, 7, 2, 8, 1, 9, 0, 10, 11, 12])
    }

    /// The samples a lossless strip holds. Each is written as its difference from the sample two
    /// to its left, which has the same colour filter, and a row's first two as theirs from the
    /// row two above; `predictors` stand in above the first two rows.
    static func decode(_ strip: UnsafeRawBufferPointer, width: Int, height: Int, bits: Int,
                       predictors: [UInt16]) throws -> [UInt16] {
        guard width >= 2, height >= 1, width * height <= 1 << 28, predictors.count == 4,
              bits == 12 || bits == 14 else { throw Failure.damaged }
        // Every eight bits to the code they begin with: its length above, its meaning below.
        var table = [UInt16](repeating: 0, count: 256)
        let (counts, lengths) = codes(bits: bits)
        var next = 0, symbol = 0
        for length in 1...8 {
            for _ in 0..<Int(counts[length - 1]) {
                for fill in 0..<(1 << (8 - length)) {
                    table[next + fill] = UInt16(length << 8) | UInt16(lengths[symbol])
                }
                next += 1 << (8 - length)
                symbol += 1
            }
        }
        guard let source = strip.baseAddress else { throw Failure.damaged }
        let end = strip.count
        let count = width * height
        var taken = 0
        let samples = [UInt16](unsafeUninitializedCapacity: count) { out, filled in
            let out = out.baseAddress!
            taken = table.withUnsafeBufferPointer { table -> Int in
                let table = table.baseAddress!
                // Bits wait at the top of `window`; `held` of them are the file's.
                var window: UInt64 = 0
                var held = 0
                var position = 0
                var above0 = Int(predictors[0]), above1 = Int(predictors[1])
                var above2 = Int(predictors[2]), above3 = Int(predictors[3])
                var index = 0
                for row in 0..<height {
                    var first = row & 1 == 0 ? above0 : above2
                    var second = row & 1 == 0 ? above1 : above3
                    var column = 0
                    while column < width {
                        // Two samples take at most 44 bits; the window is kept above that.
                        if held < 44 {
                            if position &+ 8 <= end {
                                let word = UInt64(bigEndian: (source + position)
                                    .loadUnaligned(as: UInt64.self))
                                window |= word &>> UInt64(held)
                                position &+= (63 &- held) &>> 3
                                held |= 56
                            } else {
                                while held <= 56 {
                                    // Past the end the file is read as zeros, and counted.
                                    let byte = position < end
                                        ? source.load(fromByteOffset: position, as: UInt8.self) : 0
                                    position &+= 1
                                    window |= UInt64(byte) &<< UInt64(56 &- held)
                                    held &+= 8
                                }
                            }
                        }
                        var code = Int(table[Int(window &>> 56)])
                        var wide = code & 15
                        window &<<= UInt64(code &>> 8)
                        held &-= (code &>> 8) &+ wide
                        if wide > 0 {
                            let read = Int(window &>> UInt64(64 &- wide))
                            window &<<= UInt64(wide)
                            // A difference whose first bit is clear is a negative one.
                            first &+= read &>> (wide &- 1) == 0 ? read &- (1 &<< wide) &+ 1 : read
                        }
                        first &= 0xFFFF
                        let one = Int(Int16(truncatingIfNeeded: first))
                        out[index &+ column] = UInt16(truncatingIfNeeded: min(max(one, 0), 0x3FFF))
                        guard column &+ 1 < width else {
                            column &+= 1
                            break
                        }
                        code = Int(table[Int(window &>> 56)])
                        wide = code & 15
                        window &<<= UInt64(code &>> 8)
                        held &-= (code &>> 8) &+ wide
                        if wide > 0 {
                            let read = Int(window &>> UInt64(64 &- wide))
                            window &<<= UInt64(wide)
                            second &+= read &>> (wide &- 1) == 0 ? read &- (1 &<< wide) &+ 1 : read
                        }
                        second &= 0xFFFF
                        let other = Int(Int16(truncatingIfNeeded: second))
                        out[index &+ column &+ 1] = UInt16(truncatingIfNeeded: min(max(other, 0), 0x3FFF))
                        // A row's first two samples are what the row two below counts from.
                        if column == 0 {
                            if row & 1 == 0 { above0 = first; above1 = second }
                            else { above2 = first; above3 = second }
                        }
                        column &+= 2
                    }
                    index &+= width
                }
                return position &* 8 &- held
            }
            filled = count
        }
        // More bits were taken than the strip holds: it stops short of its picture.
        if taken > end * 8 { throw Failure.damaged }
        return samples
    }

    // MARK: - Directories

    /// A TIFF's directories, read with every offset checked.
    private struct Parser {
        let bytes: UnsafeRawBufferPointer

        struct Directory {
            /// Where offsets count from, and the byte order they are written in.
            var base: Int
            var little: Bool
            /// Each entry's place, by tag.
            var entries: [Int: Int]
        }

        func byte(_ at: Int) throws -> Int {
            guard at >= 0, at < bytes.count else { throw Failure.damaged }
            return Int(bytes[at])
        }

        func short(_ at: Int, little: Bool) throws -> Int {
            let first = try byte(at), second = try byte(at + 1)
            return little ? first | second << 8 : first << 8 | second
        }

        func long(_ at: Int, little: Bool) throws -> Int {
            let low = try short(little ? at : at + 2, little: little)
            let high = try short(little ? at + 2 : at, little: little)
            return high << 16 | low
        }

        /// The byte order a TIFF header at `at` names.
        func order(_ at: Int) throws -> Bool {
            switch (try byte(at), try byte(at + 1)) {
            case (0x49, 0x49): return true
            case (0x4D, 0x4D): return false
            default: throw Failure.notNikonRaw
            }
        }

        func directory(at offset: Int, base: Int, little: Bool) throws -> Directory {
            let start = base + offset
            let count = try short(start, little: little)
            var entries: [Int: Int] = [:]
            for index in 0..<count {
                let entry = start + 2 + 12 * index
                entries[try short(entry, little: little)] = entry
            }
            return Directory(base: base, little: little, entries: entries)
        }

        /// Where a tag's values are and how many, with the size of one.
        func values(_ tag: Int, in directory: Directory) throws -> (at: Int, count: Int, size: Int)? {
            guard let entry = directory.entries[tag] else { return nil }
            let type = try short(entry + 2, little: directory.little)
            let count = try long(entry + 4, little: directory.little)
            let size: Int
            switch type {
            case 1, 2, 6, 7: size = 1
            case 3, 8: size = 2
            case 4, 9, 11, 13: size = 4
            case 5, 10, 12: size = 8
            default: throw Failure.damaged
            }
            guard count <= 1 << 24 else { throw Failure.damaged }
            let at = count * size <= 4
                ? entry + 8 : directory.base + (try long(entry + 8, little: directory.little))
            guard at >= 0, at + count * size <= bytes.count else { throw Failure.damaged }
            return (at, count, size)
        }

        /// A tag's whole numbers, shorts or longs.
        func numbers(_ tag: Int, in directory: Directory) throws -> [Int]? {
            guard let found = try values(tag, in: directory) else { return nil }
            return try (0..<found.count).map { index in
                switch found.size {
                case 1: return try byte(found.at + index)
                case 2: return try short(found.at + 2 * index, little: directory.little)
                case 4: return try long(found.at + 4 * index, little: directory.little)
                default: throw Failure.damaged
                }
            }
        }

        func text(_ tag: Int, in directory: Directory) throws -> String? {
            guard let found = try values(tag, in: directory), found.size == 1 else { return nil }
            let raw = (0..<found.count).map { bytes[found.at + $0] }.prefix { $0 != 0 }
            let text = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : text
        }

        func header() throws -> Header {
            guard bytes.count >= 16 else { throw Failure.notNikonRaw }
            let little = try order(0)
            guard try short(2, little: little) == 42 else { throw Failure.notNikonRaw }
            let first = try directory(at: try long(4, little: little), base: 0, little: little)
            let make = try text(0x010F, in: first)
            guard make?.uppercased().hasPrefix("NIKON") == true else { throw Failure.notNikonRaw }

            // The sensor's samples are one of the first directory's children, the others being
            // previews.
            var mosaic: Directory?
            for offset in try numbers(0x014A, in: first) ?? [] {
                let child = try directory(at: offset, base: 0, little: little)
                if try numbers(0x00FE, in: child)?.first == 0,
                   try numbers(0x0106, in: child)?.first == 32803 {
                    mosaic = child
                    break
                }
            }
            guard let mosaic,
                  let width = try numbers(0x0100, in: mosaic)?.first,
                  let height = try numbers(0x0101, in: mosaic)?.first,
                  let bits = try numbers(0x0102, in: mosaic)?.first,
                  let compression = try numbers(0x0103, in: mosaic)?.first,
                  let exif = try numbers(0x8769, in: first)?.first
            else { throw Failure.notNikonRaw }

            // The maker's own directories: a whole TIFF inside the EXIF record, after a name.
            let record = try directory(at: exif, base: 0, little: little)
            guard let note = try values(0x927C, in: record), note.count > 18,
                  (0..<6).map({ bytes[note.at + $0] }) == Array("Nikon".utf8) + [0]
            else { throw Failure.notNikonRaw }
            let noteBase = note.at + 10
            let noteLittle = try order(noteBase)
            let maker = try directory(at: try long(noteBase + 4, little: noteLittle),
                                      base: noteBase, little: noteLittle)

            // How the file is saved, which newer cameras write in another record.
            var saved = try numbers(0x0093, in: maker)?.first
            if saved == nil, let record = try values(0x0051, in: maker), record.count >= 12 {
                saved = try short(record.at + 10, little: noteLittle)
            }
            if saved == 13 { throw Failure.compression("High Efficiency") }
            if saved == 14 { throw Failure.compression("High Efficiency★") }
            guard compression == 34713 else {
                throw Failure.compression(compression == 1 ? "uncompressed" : "an unknown kind")
            }
            // The record of how the samples are written: its first byte says lossless.
            guard let written = try values(0x0096, in: maker), written.count >= 10 else {
                throw Failure.compression("an unknown kind")
            }
            guard try byte(written.at) == 0x46 else {
                throw Failure.compression("Lossy Compressed")
            }
            guard bits == 12 || bits == 14, width >= 2, height >= 2, width * height <= 1 << 28,
                  let offsets = try numbers(0x0111, in: mosaic), offsets.count == 1,
                  let lengths = try numbers(0x0117, in: mosaic), lengths.count == 1,
                  offsets[0] >= 0, lengths[0] > 0, offsets[0] + lengths[0] <= bytes.count
            else { throw Failure.damaged }
            let predictors = try (0..<4).map {
                UInt16(try short(written.at + 2 + 2 * $0, little: little))
            }

            var pattern: [UInt8] = [0, 1, 1, 2]
            if let filters = try numbers(0x828E, in: mosaic), filters.count == 4,
               filters.allSatisfy({ (0...2).contains($0) }) {
                pattern = filters.map(UInt8.init)
            }
            // The dark readings are written red, green, green, blue, on the scale of 14 bits.
            var black = [UInt16](repeating: 0, count: 4)
            if let dark = try numbers(0x003D, in: maker), dark.count == 4 {
                var green = [dark[1], dark[2]]
                black = pattern.map { filter in
                    let reading = filter == 0 ? dark[0] : filter == 2 ? dark[3] : green.removeFirst()
                    return UInt16(min(reading >> (14 - bits), 0x3FFF))
                }
            }
            var crop = Area(x: 0, y: 0, width: width, height: height)
            if let inset = try numbers(0x0045, in: maker), inset.count == 4,
               inset[2] > 0, inset[3] > 0, inset[0] + inset[2] <= width,
               inset[1] + inset[3] <= height {
                crop = Area(x: inset[0], y: inset[1], width: inset[2], height: inset[3])
            }
            var shift: Shift?
            if let series = try values(0x0056, in: maker), series.count == 16 {
                let at = series.at
                let frame = try long(at + 8, little: true)
                if frame > 0, frame <= 64 {
                    shift = Shift(series: UInt32(try long(at + 4, little: true)), frame: frame)
                }
            }
            return Header(make: make, model: try text(0x0110, in: first),
                          orientation: try numbers(0x0112, in: first)?.first ?? 1,
                          width: width, height: height, bitsPerSample: bits, pattern: pattern,
                          black: black, crop: crop, shift: shift,
                          strip: offsets[0]..<(offsets[0] + lengths[0]), predictors: predictors)
        }
    }
}
