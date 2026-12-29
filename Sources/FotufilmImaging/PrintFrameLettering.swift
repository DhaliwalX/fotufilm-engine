import Foundation
#if canImport(CoreText)
import CoreText
#endif
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// Outlines for the edge printer's lettering, the baseline at zero.
///
/// System vector lettering approximates the edge printer. No manufacturer font or scanned
/// asset is shipped. Paths avoid display-sized hinting at small physical sizes. A canvas without
/// Core Text letters in open fonts (`PrintFrameLetterforms`).
enum PrintFrameLettering {
    #if canImport(CoreText)
    /// The system's typefaces, 100 units to the em. `spacing` adds that many after each letter.
    static func systemPath(_ text: String, face: FilmEdgePrinting.Face?, spacing: Double) -> PrintFramePath {
        let name: String
        switch face {
        case nil: name = "Helvetica"
        case .medium: name = "HelveticaNeue-Medium"
        case .bold: name = "HelveticaNeue-Bold"
        case .geometric: name = "AvenirNext-Bold"
        case .light: name = "HelveticaNeue-Light"
        case .futura: name = "Futura-Medium"
        case .typewriter: name = "Menlo-Regular"
        case .dots: name = "HelveticaNeue-Medium" // Drawn from `Mark.dots` instead.
        }
        let font = CTFontCreateWithName(name as CFString, 100, nil)
        let attributes = [kCTFontAttributeName: font, kCTKernAttributeName: spacing] as CFDictionary
        let string = CFAttributedStringCreate(nil, text as CFString, attributes)!
        let line = CTLineCreateWithAttributedString(string)
        var path = PrintFramePath()
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
            let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
            for i in 0..<count {
                if let glyph = CTFontCreatePathForGlyph(runFont, glyphs[i], nil) {
                    path.add(PrintFramePath(glyph).placed(x: positions[i].x, y: positions[i].y))
                }
            }
        }
        return path
    }
    #endif

    /// The same from the open fonts. A character they lack leaves no mark.
    static func openPath(_ text: String, face: FilmEdgePrinting.Face?, spacing: Double) -> PrintFramePath {
        let letters: [Character: Letter]
        switch face {
        case nil, .light: letters = regular
        case .medium, .dots: letters = medium
        case .bold: letters = bold
        case .geometric: letters = geometric
        case .futura: letters = futura
        case .typewriter: letters = typewriter
        }
        var path = PrintFramePath(), x = 0.0
        for character in text {
            guard let letter = letters[character] else { continue }
            path.add(letter.path.placed(x: x, y: 0))
            x += letter.advance + spacing
        }
        return path
    }

    private struct Letter {
        let advance: Double
        let path: PrintFramePath
    }

    private static let regular = letters(PrintFrameLetterforms.regular)
    private static let medium = letters(PrintFrameLetterforms.medium)
    private static let bold = letters(PrintFrameLetterforms.bold)
    private static let geometric = letters(PrintFrameLetterforms.geometric)
    private static let futura = letters(PrintFrameLetterforms.futura)
    private static let typewriter = letters(PrintFrameLetterforms.typewriter)

    private static func letters(_ table: String) -> [Character: Letter] {
        var out: [Character: Letter] = [:]
        let scale = 100 / PrintFrameLetterforms.unitsPerEm
        for line in table.split(separator: "\n") {
            guard let character = line.first else { continue }
            let rest = Array(line.utf8.dropFirst(character.utf8.count))
            var at = 0
            func number() -> Double {
                while at < rest.count, rest[at] == 32 { at += 1 }
                var negative = false, value = 0.0
                if at < rest.count, rest[at] == 45 { (negative, at) = (true, at + 1) }
                while at < rest.count, (48...57).contains(rest[at]) {
                    value = value * 10 + Double(rest[at] - 48)
                    at += 1
                }
                return (negative ? -value : value) * scale
            }
            func point() -> CGPoint {
                let x = number()
                return CGPoint(x: x, y: number())
            }
            let advance = number()
            var path = PrintFramePath()
            while at < rest.count {
                let command = rest[at]
                at += 1
                switch command {
                case UInt8(ascii: "M"): path.append(.move(point()))
                case UInt8(ascii: "L"): path.append(.line(point()))
                case UInt8(ascii: "Q"):
                    let control = point()
                    path.append(.quadratic(control, to: point()))
                case UInt8(ascii: "C"):
                    let (a, b) = (point(), point())
                    path.append(.cubic(a, b, to: point()))
                case UInt8(ascii: "Z"): path.append(.close)
                default: break
                }
            }
            out[character] = Letter(advance: advance, path: path)
        }
        return out
    }
}
