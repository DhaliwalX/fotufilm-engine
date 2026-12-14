import Foundation
@testable import FotufilmImaging

/// A Nikon NEF written for tests: the directories `NikonRawFrame` reads and a mosaic in the
/// camera's lossless coding, with nothing else a real file has.
///
/// The same file as `Tests/FotufilmImagingTests/NikonRawFile.swift`, kept here as a file of its
/// own: the host's capture tests need a camera's frames too, and a test target takes only the
/// sources in its own folder. Change the two together.
struct NikonRawFile {
    var width = 16, height = 12
    var bits = 14
    var samples: [UInt16] = []
    var make = "NIKON CORPORATION", model = "NIKON Z 0"
    var orientation = 1
    var pattern: [UInt8] = [0, 1, 1, 2]
    var black: [UInt16] = [1008, 1008, 1008, 1008]
    var crop: NikonRawFrame.Area?
    var shift: NikonRawFrame.Shift?
    /// How the file says it is saved: 3 lossless, 13 and 14 High Efficiency.
    var saved = 3
    var predictors: [UInt16] = [2048, 2048, 2048, 2048]
    /// How much of the mosaic's strip is written.
    var kept = 1.0

    /// One directory's bytes: its entries, then the values that do not fit in them. `at` is
    /// where it will stand, counted as its offsets are.
    private static func directory(_ entries: [(tag: Int, type: Int, count: Int, value: [UInt8])],
                                  at: Int) -> [UInt8] {
        var head: [UInt8] = short(entries.count), tail: [UInt8] = []
        let after = at + 2 + 12 * entries.count + 4
        for entry in entries.sorted(by: { $0.tag < $1.tag }) {
            head += short(entry.tag) + short(entry.type) + long(entry.count)
            if entry.value.count <= 4 {
                head += entry.value + [UInt8](repeating: 0, count: 4 - entry.value.count)
            } else {
                head += long(after + tail.count)
                tail += entry.value + (entry.value.count % 2 == 1 ? [0] : [])
            }
        }
        return head + long(0) + tail
    }

    private static func short(_ value: Int) -> [UInt8] { [UInt8(value & 255), UInt8(value >> 8 & 255)] }
    private static func long(_ value: Int) -> [UInt8] { short(value & 0xFFFF) + short(value >> 16 & 0xFFFF) }
    private static func shorts(_ values: [Int]) -> [UInt8] { values.flatMap(short) }
    private static func text(_ value: String) -> [UInt8] { Array(value.utf8) + [0] }

    var data: Data {
        // The maker's directories: a TIFF of their own after a name.
        var record = [UInt8](repeating: 0, count: 24)
        record.replaceSubrange(0..<8, with: Array("01020501".utf8))
        record.replaceSubrange(10..<12, with: Self.short(saved))
        var series = Array("0100".utf8) + [UInt8](repeating: 0, count: 12)
        if let shift {
            series.replaceSubrange(4..<8, with: Self.long(Int(shift.series)))
            series.replaceSubrange(8..<12, with: Self.long(shift.frame))
            series[12] = 1
        }
        let written: [UInt8] = [0x46, 0x30] + Self.shorts(predictors.map(Int.init)) + [0x22, 0]
        let area = crop ?? NikonRawFrame.Area(x: 0, y: 0, width: width, height: height)
        let maker = Self.directory([
            (0x003D, 3, 4, Self.shorts(black.map { Int($0) << (14 - bits) })),
            (0x0045, 3, 4, Self.shorts([area.x, area.y, area.width, area.height])),
            (0x0051, 7, record.count, record),
            (0x0056, 7, series.count, series),
            (0x0096, 7, written.count, written),
        ], at: 8)
        let note = Array("Nikon".utf8) + [0, 2, 0x11, 0, 0, 0x49, 0x49, 42, 0, 8, 0, 0, 0] + maker

        // The file: its first directory, the mosaic's, the EXIF record, then the strip.
        let first = 8
        func firstDirectory(mosaic: Int, exif: Int) -> [UInt8] {
            Self.directory([
                (0x010F, 2, make.utf8.count + 1, Self.text(make)),
                (0x0110, 2, model.utf8.count + 1, Self.text(model)),
                (0x0112, 3, 1, Self.short(orientation)),
                (0x014A, 4, 1, Self.long(mosaic)),
                (0x8769, 4, 1, Self.long(exif)),
            ], at: first)
        }
        let mosaicAt = first + firstDirectory(mosaic: 0, exif: 0).count
        let strip = Self.coded(samples, width: width, height: height, bits: bits,
                               predictors: predictors)
        let shown = Array(strip.prefix(Int(Double(strip.count) * kept)))
        func mosaicDirectory(strip offset: Int) -> [UInt8] {
            Self.directory([
                (0x00FE, 4, 1, Self.long(0)),
                (0x0100, 4, 1, Self.long(width)),
                (0x0101, 4, 1, Self.long(height)),
                (0x0102, 3, 1, Self.short(bits)),
                (0x0103, 3, 1, Self.short(34713)),
                (0x0106, 3, 1, Self.short(32803)),
                (0x0111, 4, 1, Self.long(offset)),
                (0x0117, 4, 1, Self.long(shown.count)),
                (0x828E, 1, 4, pattern),
            ], at: mosaicAt)
        }
        let exifAt = mosaicAt + mosaicDirectory(strip: 0).count
        let exif = Self.directory([(0x927C, 7, note.count, note)], at: exifAt)
        let stripAt = exifAt + exif.count
        // The maker's note is the EXIF record's only value that does not fit: it follows the
        // record's one entry, which is where `directory` put it.
        var bytes: [UInt8] = [0x49, 0x49, 42, 0] + Self.long(first)
        bytes += firstDirectory(mosaic: mosaicAt, exif: exifAt)
        bytes += mosaicDirectory(strip: stripAt)
        bytes += exif
        bytes += shown
        return Data(bytes)
    }

    /// A mosaic in the lossless coding `NikonRawFrame.decode` reads.
    static func coded(_ samples: [UInt16], width: Int, height: Int, bits: Int,
                      predictors: [UInt16]) -> [UInt8] {
        let (counts, lengths) = NikonRawFrame.codes(bits: bits)
        // Each difference's width to its code: codes count up, shortest first.
        var codes: [Int: (code: Int, length: Int)] = [:]
        var code = 0, symbol = 0
        for length in 1...8 {
            for _ in 0..<Int(counts[length - 1]) {
                codes[Int(lengths[symbol])] = (code, length)
                code += 1
                symbol += 1
            }
            code <<= 1
        }
        var out: [UInt8] = []
        var window = 0, held = 0
        func put(_ value: Int, _ count: Int) {
            guard count > 0 else { return }
            window = window << count | value
            held += count
            while held >= 8 {
                out.append(UInt8(window >> (held - 8) & 255))
                held -= 8
            }
            window &= (1 << held) - 1
        }
        var above = predictors.map(Int.init)
        for row in 0..<height {
            var beside = [0, 0]
            for column in 0..<width {
                let value = Int(samples[row * width + column])
                let from = column < 2 ? above[(row & 1) * 2 + column] : beside[column & 1]
                let difference = value - from
                let wide = difference == 0 ? 0 : Int.bitWidth - abs(difference).leadingZeroBitCount
                let (code, length) = codes[wide]!
                put(code, length)
                put(difference > 0 ? difference : difference + (1 << wide) - 1, wide)
                if column < 2 { above[(row & 1) * 2 + column] = value }
                beside[column & 1] = value
            }
        }
        put(0, 7)
        return out
    }
}
