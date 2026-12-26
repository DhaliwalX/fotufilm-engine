import Foundation

/// Physical film/paper finishing, mounts, and the film's unexposed edge printed with the picture.
public enum PrintFrame: String, CaseIterable, Codable, Sendable, Identifiable {
    case none, film, filmPositive, slideMount, paper, paper5x7, paper8x10, paper5x5, carrier, emulsion, mount, darkMount,
         socialSquare, socialPortrait, socialStory
    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .none: return "None"
        case .film: return "Film Border"
        case .filmPositive: return "Film Border Positive"
        case .slideMount: return "Slide Mount"
        case .paper: return "Paper Border 4 × 6"
        case .paper5x7: return "Paper Border 5 × 7"
        case .paper8x10: return "Paper Border 8 × 10"
        case .paper5x5: return "Paper Border 5 × 5"
        case .carrier: return "Carrier Border"
        case .emulsion: return "Emulsion Border"
        case .mount: return "White Mount"
        case .darkMount: return "Black Mount"
        case .socialSquare: return "Square Post"
        case .socialPortrait: return "Portrait Post"
        case .socialStory: return "Story"
        }
    }
    public var detail: String {
        switch self {
        case .none: return "The photograph without a border."
        case .film: return "The selected film gauge, with its physical edges and perforations."
        case .filmPositive: return "The negative's film border scanned and inverted: a dark rebate, light edge printing and black perforations around the positive photograph."
        case .slideMount: return "The developed transparency in a card slide mount."
        case .paper: return "The selected photographic paper, in a 4 × 6 inch print."
        case .paper5x7: return "The selected photographic paper, in a 5 × 7 inch print."
        case .paper8x10: return "The selected photographic paper, in an 8 × 10 inch print."
        case .paper5x5: return "The selected photographic paper, in a 5 × 5 inch print."
        case .carrier: return "The film rebate printed through a filed-out negative carrier: a black line inside the paper margin."
        case .emulsion: return "The film just outside the camera gate, printed with the photograph: the stock's own unexposed tone, glow and grain, inside a paper margin."
        case .mount: return "A clean white margin around the photograph."
        case .darkMount: return "A clean black margin around the photograph."
        case .socialSquare: return "A square 1 : 1 canvas for posting, the photograph inside a white margin."
        case .socialPortrait: return "A 4 : 5 portrait canvas for posting, the photograph inside a white margin."
        case .socialStory: return "A 9 : 16 story canvas, the photograph inside a white margin."
        }
    }

    /// A display-white canvas at a fixed posting aspect, with no manufactured material behind it.
    public var isSocialCanvas: Bool {
        switch self {
        case .socialSquare, .socialPortrait, .socialStory: return true
        default: return false
        }
    }

    /// A cut sheet of the selected photographic paper, with or without a printed rebate.
    public var isPaperSheet: Bool {
        switch self {
        case .paper, .paper5x7, .paper8x10, .paper5x5, .carrier: return true
        default: return false
        }
    }

    /// A crop-following presentation mount with no manufactured material behind it.
    public var isPlainMount: Bool { self == .mount || self == .darkMount }

    /// The developed film is seen by transmission, not printed to the chosen paper.
    public var viewsTransparency: Bool { self == .film || self == .slideMount }

    /// The physical film strip around the aperture, as the negative or as its inverted scan.
    public var showsFilmStrip: Bool { self == .film || self == .filmPositive }

    /// A margin that is a presentation or easel choice, which the editor lets the user widen
    /// or narrow. Film borders and slide mounts follow physical dimensions and keep theirs.
    public var hasAdjustableMargin: Bool {
        switch self {
        case .none, .film, .filmPositive, .slideMount: return false
        default: return true
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        // Migrate the initial, unreleased decorative frame names into material-following modes.
        switch value {
        case "none": self = .none
        case "film", "film-35", "instant": self = .film
        case "paper", "contact", "baryta", "cotton": self = .paper
        case "emulsion": self = .emulsion
        default:
            guard let frame = PrintFrame(rawValue: value) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown print frame")
            }
            self = frame
        }
    }
}

/// A cut sheet of photographic paper on an easel. Sheet sizes are lab print choices, not
/// intrinsic dimensions of the emulsion; the easel margin and the filed carrier's rebate are
/// representative darkroom conventions documented in docs/print-frame-model.md.
public struct PaperSheetGeometry: Codable, Equatable, Sendable {
    public let widthMM: Double
    public let heightMM: Double
    /// The white margin held by the easel blades on every side.
    public let marginMM: Double
    /// The printed film rebate inside the easel opening; zero for a plain print.
    public let rebateMM: Double

    public static func preset(for frame: PrintFrame) -> Self? {
        switch frame {
        case .paper: return Self(widthMM: 152.4, heightMM: 101.6, marginMM: 3, rebateMM: 0)
        case .paper5x7: return Self(widthMM: 177.8, heightMM: 127, marginMM: 3, rebateMM: 0)
        case .paper8x10: return Self(widthMM: 254, heightMM: 203.2, marginMM: 3, rebateMM: 0)
        case .paper5x5: return Self(widthMM: 127, heightMM: 127, marginMM: 3, rebateMM: 0)
        case .carrier: return Self(widthMM: 254, heightMM: 203.2, marginMM: 12.7, rebateMM: 2.5)
        default: return nil
        }
    }
}

/// A fixed-aspect canvas for a social post. The aspects are the platforms' own; the margin is a
/// presentation choice. The photograph is fitted inside without cropping, so a landscape picture
/// on a story canvas stands between white bands, as posts do.
public struct SocialCanvasGeometry: Codable, Equatable, Sendable {
    public let aspectWidth: Double
    public let aspectHeight: Double
    /// The white margin on every side, as a fraction of the canvas's short side.
    public let margin: Double

    public static func preset(for frame: PrintFrame) -> Self? {
        switch frame {
        case .socialSquare: return Self(aspectWidth: 1, aspectHeight: 1, margin: 0.05)
        case .socialPortrait: return Self(aspectWidth: 4, aspectHeight: 5, margin: 0.05)
        case .socialStory: return Self(aspectWidth: 9, aspectHeight: 16, margin: 0.05)
        default: return nil
        }
    }
}

/// A card mount for a developed transparency. The outer size is the universal 2 × 2 inch
/// projector format; the aperture is the typical mounted image area for the gauge.
public struct SlideMountGeometry: Codable, Equatable, Sendable {
    public let mountMM: Double
    public let apertureWidth: Double
    public let apertureHeight: Double
    public let cornerRadiusMM: Double

    public static func preset(_ formatID: String) -> Self? {
        switch formatID {
        case "35mm":
            return Self(mountMM: 50.8, apertureWidth: 34.5, apertureHeight: 23, cornerRadiusMM: 1)
        case "120":
            return Self(mountMM: 70, apertureWidth: 56, apertureHeight: 56, cornerRadiusMM: 1)
        default: return nil
        }
    }
}

/// A manufacturer's sheet-film identification pattern, read left to right with the emulsion
/// facing the viewer and the sheet upright. Locations are fractions of the code's span.
/// The source diagrams identify the pattern; they do not specify cutting tolerances.
public struct SheetFilmNotchCode: Codable, Equatable, Sendable {
    public struct Notch: Codable, Equatable, Sendable {
        public var position: Double
        public var width: Double
        public var depth: Double
        public init(position: Double, width: Double, depth: Double) {
            self.position = position; self.width = width; self.depth = depth
        }
    }
    public var source: String
    public var notches: [Notch]
    public init(source: String, notches: [Notch]) {
        self.source = source; self.notches = notches
    }
}

/// A representative cut from documented edge printing, viewed from the base side.
/// Coordinates are millimetres: x along transport, y across the film, origin lower left.
/// Boxes measured on developed film are marked in docs/print-frame-model.md; the others keep
/// their typeface's own proportions at the edge printer's height.
/// Unknown batch/roll numbers and machine-readable codes must not be fabricated.
public struct FilmEdgePrinting: Codable, Equatable, Sendable {
    public struct Mark: Codable, Equatable, Sendable {
        public var text: String
        public var xMM: Double
        public var yMM: Double
        public var widthMM: Double
        public var heightMM: Double
        /// The system typeface nearest the edge printer's; nil letters in the regular weight.
        public var face: Face?
        /// The letters are widened only by `spacedLetterWidth` and spaced out to fill the box,
        /// instead of being widened to it.
        public var spaced: Bool?
        /// On a roll printed by length (`frameMM`), how far along the film the mark comes again.
        public var repeatMM: Double?
        /// Whether the mark is a number that goes up by one each time it comes again.
        public var counts: Bool?
        /// A dot printer's exposures in a cut of film: x, y pairs in the film's millimetres.
        /// Filled in by `run`, never recorded with the stock.
        public var dots: [Double]?
    }
    /// System typefaces standing for the printers' own, by weight and construction. No
    /// manufacturer's font or logo is reproduced.
    public enum Face: String, Codable, Sendable {
        case light, medium, bold, geometric, futura, typewriter
        /// Fujifilm's 120 printer, which exposes each letter as a grid of dots (`EdgeDotFont`).
        case dots
    }
    /// How much wider than the typeface's own the letters of a `spaced` mark are.
    public static let spacedLetterWidth = 1.12
    /// The mark drawn as the printer's transport arrow under a half-frame number.
    public static let arrow = "→"
    /// Marks drawn as the solid wedge beside a 120 frame number, by the way it points, and as
    /// Agfa's barbed arrow.
    public static let wedgeRight = "►", wedgeLeft = "◄", barb = "➤"
    /// The radius of each of `Mark.dots` in a mark `heightMM` high.
    public static func dotRadiusMM(heightMM: Double) -> Double { EdgeDotFont.radius(heightMM: heightMM) }
    public var formatID: String
    public var sources: [String]
    public var marks: [Mark]
    /// The DX film edge barcode, on 135 negatives that carry one.
    public var dx: DXEdgeCode?
    /// Roll film is printed by length, whatever camera it goes in: each mark comes again every
    /// `repeatMM`, and the frame numbers every `frameMM`. Nil on film printed by the frame.
    public var frameMM: Double?
    /// Density of an exposed mark above minimum density in the red, green and blue records, where
    /// the maker's marks have a colour of their own. Nil takes the film type's.
    public var density: [Float]?

    /// One exposed bar of a machine-readable code, in the same millimetres as `marks`.
    public struct Bar: Codable, Equatable, Sendable {
        public var xMM: Double
        public var yMM: Double
        public var widthMM: Double
        public var heightMM: Double
    }

    /// The frame numbers a still cut can show: 0 before the first exposure, through the 38
    /// that a long-loaded 36-exposure roll reaches.
    public static let frameNumberRange: ClosedRange<Int> = 0...38
    /// The frame number the stock data is recorded at: its marks reading "1" and "1A" are the
    /// cut's frame number and half-frame number.
    public static let recordedFrameNumber = 1

    /// The DX codes along this cut of 135 film, on the rail below the lower perforations: the
    /// frame's, half a millimetre past its printed number, and the half frame's half a frame
    /// further on. The second runs off the cut, as a strip cut at a frame line does.
    public func barcode(frame: Int = recordedFrameNumber) -> [Bar] {
        guard formatID == "35mm", let dx else { return [] }
        let number = marks.first { $0.text == String(frame) && $0.yMM < DXEdgeCode.clockTrackMM.lowerBound }
        let start = number.map { $0.xMM + $0.widthMM + 0.5 } ?? 11.4
        return [(start, false), (start + 19, true)].flatMap {
            dx.bars(frame: frame, half: $1, startMM: $0)
        }
    }

    /// This cut renumbered as `frame`: its frame and half-frame numbers read `frame` and
    /// `frame`A, at their character pitch. On 135 a wider number grows back from its right edge,
    /// which keeps its place before the barcode, unless another mark stands there. Every other
    /// mark is the stock's own and stays.
    public func numbered(_ frame: Int) -> FilmEdgePrinting {
        let recorded = String(Self.recordedFrameNumber)
        var copy = self
        copy.marks = marks.map { mark in
            let text: String
            switch mark.text {
            case recorded: text = String(frame)
            case recorded + "A": text = "\(frame)A"
            default: return mark
            }
            var renumbered = mark
            renumbered.widthMM = mark.widthMM * Double(text.count) / Double(mark.text.count)
            let left = mark.xMM + mark.widthMM - renumbered.widthMM
            if formatID == "35mm", !marks.contains(where: {
                $0.text != Self.arrow && abs($0.yMM - mark.yMM) < 1 && $0.xMM < mark.xMM && $0.xMM + $0.widthMM > left - 0.3
            }) { renumbered.xMM = left }
            renumbered.text = text
            return renumbered
        }
        return copy
    }

    /// The cut `numbered(frame)` and the `frames - 1` cuts after it on the roll, each a frame's
    /// length, `pitchMM`, further along and numbered one on, as one length of film.
    public func run(from frame: Int, frames: Int, pitchMM: Double) -> FilmEdgePrinting {
        if let frameMM { return tape(from: frame, frameMM: frameMM, lengthMM: Double(max(frames, 1)) * pitchMM) }
        var copy = numbered(frame)
        copy.marks = (0..<max(frames, 1)).flatMap { index in
            numbered(frame + index).marks.map { mark in
                var moved = mark
                moved.xMM += Double(index) * pitchMM
                return moved
            }
        }
        return copy
    }

    /// `lengthMM` of a roll printed by length, cut so that frame number `frame` stands where the
    /// stock records its first. The marks between the numbers fall wherever the roll puts them.
    private func tape(from frame: Int, frameMM: Double, lengthMM: Double) -> FilmEdgePrinting {
        let start = Double(frame - Self.recordedFrameNumber) * frameMM
        // A number before a left-pointing wedge ends at it; any other starts at its own place.
        let endsAtWedge = marks.contains { $0.text == Self.wedgeLeft }
        var copy = self
        copy.marks = marks.flatMap { mark -> [Mark] in
            let pitch = mark.repeatMM ?? frameMM, base = Int(mark.text) ?? 0
            let first = Int(((start - mark.xMM - mark.widthMM * 2) / pitch).rounded(.up))
            let last = Int(((start + lengthMM - mark.xMM) / pitch).rounded(.down))
            guard first <= last else { return [] }
            return (first...last).compactMap { index in
                var moved = mark
                moved.repeatMM = nil
                moved.counts = nil
                moved.xMM = mark.xMM + Double(index) * pitch - start
                if mark.counts == true {
                    // No roll is numbered below its first frame, unless that is the one asked for.
                    guard index >= min(0, frame - Self.recordedFrameNumber) else { return nil }
                    moved.text = String(base + index)
                    moved.widthMM = mark.widthMM * Double(moved.text.count) / Double(mark.text.count)
                    if endsAtWedge { moved.xMM += mark.widthMM - moved.widthMM }
                }
                guard moved.xMM < lengthMM, moved.xMM + moved.widthMM > 0 else { return nil }
                if mark.face == .dots { moved.dots = EdgeDotFont.dots(moved, bold: mark.counts == true) }
                return moved
            }
        }
        return copy
    }

    /// The DX codes along `run(from:frames:pitchMM:)`: each frame's own, where its cut puts them.
    public func barcodeRun(from frame: Int, frames: Int, pitchMM: Double) -> [Bar] {
        (0..<max(frames, 1)).flatMap { index in
            numbered(frame + index).barcode(frame: frame + index).map { bar in
                var moved = bar
                moved.xMM += Double(index) * pitchMM
                return moved
            }
        }
    }
}

/// The letters of a dot edge printer, seven rows high, as Fujifilm's 120 rolls carry them.
enum EdgeDotFont {
    /// A dot's diameter in dot rows: neighbours touch, so a stroke reads as a line of beads.
    static let diameter = 1.1

    /// Rows from the top, a bit for each column from the left.
    private static let glyphs: [Character: [String]] = [
        "0": ["01110", "10001", "10011", "10101", "11001", "10001", "01110"],
        "1": ["00100", "01100", "00100", "00100", "00100", "00100", "01110"],
        "2": ["01110", "10001", "00001", "00110", "01000", "10000", "11111"],
        "3": ["01110", "10001", "00001", "00110", "00001", "10001", "01110"],
        "4": ["00010", "00110", "01010", "10010", "11111", "00010", "00010"],
        "5": ["11111", "10000", "11110", "00001", "00001", "10001", "01110"],
        "6": ["00110", "01000", "10000", "11110", "10001", "10001", "01110"],
        "7": ["11111", "00001", "00010", "00100", "01000", "01000", "01000"],
        "8": ["01110", "10001", "10001", "01110", "10001", "10001", "01110"],
        "9": ["01110", "10001", "10001", "01111", "00001", "00010", "01100"],
        "A": ["00100", "01010", "10001", "10001", "11111", "10001", "10001"],
        "C": ["01110", "10001", "10000", "10000", "10000", "10001", "01110"],
        "D": ["11110", "10001", "10001", "10001", "10001", "10001", "11110"],
        "E": ["11111", "10000", "10000", "11110", "10000", "10000", "11111"],
        "F": ["11111", "10000", "10000", "11110", "10000", "10000", "10000"],
        "H": ["10001", "10001", "10001", "11111", "10001", "10001", "10001"],
        "I": ["01110", "00100", "00100", "00100", "00100", "00100", "01110"],
        "J": ["00111", "00010", "00010", "00010", "00010", "10010", "01100"],
        "L": ["10000", "10000", "10000", "10000", "10000", "10000", "11111"],
        "N": ["10001", "11001", "11001", "10101", "10011", "10011", "10001"],
        "O": ["01110", "10001", "10001", "10001", "10001", "10001", "01110"],
        "P": ["11110", "10001", "10001", "11110", "10000", "10000", "10000"],
        "R": ["11110", "10001", "10001", "11110", "10100", "10010", "10001"],
        "S": ["01111", "10000", "10000", "01110", "00001", "00001", "11110"],
        "U": ["10001", "10001", "10001", "10001", "10001", "10001", "01110"],
        "V": ["10001", "10001", "10001", "10001", "10001", "01010", "00100"],
        "Ⅲ": ["1111111", "0101010", "0101010", "0101010", "0101010", "0101010", "1111111"],
        "◄": ["0000000000011111", "0000000011111111", "0000111111111111", "1111111111111111",
              "0000111111111111", "0000000011111111", "0000000000011111"],
    ]

    /// Whether every character of `text` has a shape.
    static func covers(_ text: String) -> Bool { !text.isEmpty && text.allSatisfy { glyphs[$0] != nil } }

    /// Columns between the starts of neighbouring letters, and of the double-struck numbers.
    private static let pitch = 7, boldPitch = 8

    /// The dots of `mark` as x, y pairs filling its box, y up. A frame number is struck twice
    /// side by side, and a 6 or 9 takes the full stop that says which way up it is.
    static func dots(_ mark: FilmEdgePrinting.Mark, bold: Bool) -> [Double] {
        var filled = Set<SIMD2<Int>>(), column = 0
        for character in mark.text {
            guard let rows = glyphs[character] else { column += pitch; continue }
            for (y, row) in rows.enumerated() {
                for (x, bit) in row.enumerated() where bit == "1" {
                    for strike in 0...(bold ? 1 : 0) { filled.insert(SIMD2(column + x + strike, 6 - y)) }
                }
            }
            column += max(bold ? boldPitch : pitch, rows[0].count + 1)
        }
        guard let left = filled.map(\.x).min(), let right = filled.map(\.x).max() else { return [] }
        // Digits keep the width of a full one, standing at the box's right edge.
        let span = bold ? Double((mark.text.count - 1) * boldPitch + 5) : Double(max(right - left, 1))
        let radius = radius(heightMM: mark.heightMM)
        let across = (mark.widthMM - 2 * radius) / span, up = (mark.heightMM - 2 * radius) / 6
        let origin = mark.xMM + mark.widthMM - radius - Double(right) * across
        if bold, mark.text == "6" || mark.text == "9" {
            for dot in [SIMD2(right + 2, 0), SIMD2(right + 3, 0)] { filled.insert(dot) }
        }
        return filled.sorted { ($0.x, $0.y) < ($1.x, $1.y) }.flatMap {
            [origin + Double($0.x) * across, mark.yMM + radius + Double($0.y) * up]
        }
    }

    /// The radius of a dot in a mark `heightMM` high.
    static func radius(heightMM: Double) -> Double { diameter * heightMM / (6 + diameter) / 2 }
}

/// The DX film edge barcode (ISO 1007, ANSI PH1.14), printed as a latent image along 135
/// negative film: a clock track and a data track of 31 cells, the data being the stock's DX
/// number and the frame number, repeated every half frame. Only the DX number is stock data;
/// no batch or roll serial is encoded. Cell layout follows Kodak's US 4,965,628; positions
/// follow the ANSI PH1.14 figures quoted in US 5,448,049. See docs/print-frame-model.md.
public struct DXEdgeCode: Codable, Equatable, Sendable {
    /// The product class, 1 to 127.
    public var part1: Int
    /// The specifier within the class, 0 to 15.
    public var part2: Int
    /// Where the number is documented.
    public var source: String

    public init(part1: Int, part2: Int, source: String) {
        self.part1 = part1; self.part2 = part2; self.source = source
    }

    /// Width of one cell along the film, measured on developed Kodak and Fujifilm rolls against
    /// their perforation pitch. The standard's minimum bar is 0.381 mm.
    public static let cellMM = 0.409
    /// The data track, from the film's edge, and the clock track against it, up between the
    /// perforations, as distances from the edge. On film the two tracks touch.
    public static let dataTrackMM = 0.0...1.0
    public static let clockTrackMM = 1.0...2.15

    /// The 31 cells of the code for `frame` (0 to 63) and its half frame: entry, part 1, a
    /// blank, part 2, frame number, half-frame flag, a blank, even parity over the 18 data bits,
    /// exit. True is an exposed mark.
    public func cells(frame: Int, half: Bool) -> (data: [Bool], clock: [Bool]) {
        func bits(_ value: Int, _ count: Int) -> [Bool] {
            (0..<count).map { value >> (count - 1 - $0) & 1 == 1 }
        }
        let first: [Bool] = bits(part1, 7), second: [Bool] = bits(part2, 4)
        let count: [Bool] = bits(frame & 63, 6)
        let payload: [Bool] = first + second + count + [half]
        let parity = payload.filter { $0 }.count % 2 == 1
        // Joined a piece at a time: one long sum of array literals and calls is past what Swift
        // 6.2's type checker solves on Linux.
        var data: [Bool] = [true, false, true, false, true, false]
        data += first
        data.append(false)
        data += second
        data += count
        data += [half, false, parity, false, true, false, true]
        // The clock track is the same in every code.
        let clock = "1111101010101010101010101010111".map { $0 == "1" }
        return (data, clock)
    }

    /// The code's exposed bars from `startMM` along the film, adjacent marks run together.
    func bars(frame: Int, half: Bool, startMM: Double) -> [FilmEdgePrinting.Bar] {
        let (data, clock) = cells(frame: frame, half: half)
        func runs(_ cells: [Bool], _ track: ClosedRange<Double>) -> [FilmEdgePrinting.Bar] {
            var result: [FilmEdgePrinting.Bar] = []
            var index = 0
            while index < cells.count {
                guard cells[index] else { index += 1; continue }
                let first = index
                while index < cells.count, cells[index] { index += 1 }
                result.append(.init(xMM: startMM + Double(first) * Self.cellMM, yMM: track.lowerBound,
                                    widthMM: Double(index - first) * Self.cellMM,
                                    heightMM: track.upperBound - track.lowerBound))
            }
            return result
        }
        return runs(data, Self.dataTrackMM) + runs(clock, Self.clockTrackMM)
    }
}

/// The camera a 135 Film Border's picture was exposed in (Camera).
public enum FilmBorderCamera: String, CaseIterable, Codable, Sendable, Identifiable {
    /// A 35mm or panoramic camera, whose gate stands between the perforation rows.
    case panoramic
    /// A medium-format camera loaded with 135: its taller gate exposes the film to both edges,
    /// across the perforations and the edge printing.
    case mediumFormatBack
    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .panoramic: return "35mm or Panoramic Camera"
        case .mediumFormatBack: return "Medium-Format Back"
        }
    }
    public var detail: String {
        switch self {
        case .panoramic: return "The picture stands between the perforations, as a 35mm or panoramic camera's gate exposes it."
        case .mediumFormatBack: return "135 in a medium-format camera: the picture runs across the perforations to the film's edges."
        }
    }
}

/// Millimetre geometry before the finished photograph is fitted into the camera aperture.
/// x runs across the film, y along transport, except 135 stills which transport horizontally.
public struct FilmBorderGeometry: Codable, Equatable, Sendable {
    public struct PerforationDimensions: Codable, Equatable, Sendable {
        public let width: Double
        public let height: Double
        public let radius: Double
        public let edge: Double
    }
    public enum Perforation: String, Codable, Sendable {
        case kodakStandard, bellHowell, sixteen, superEight, sixtyFive
        public var dimensions: PerforationDimensions {
            switch self {
            case .kodakStandard: return .init(width: 2.794, height: 1.981, radius: 0.51, edge: 2.01)
            case .bellHowell: return .init(width: 2.794, height: 1.854, radius: 0, edge: 2.01)
            case .sixteen: return .init(width: 1.829, height: 1.270, radius: 0.25, edge: 0.914)
            case .superEight: return .init(width: 0.914, height: 1.143, radius: 0.13, edge: 0.51)
            // The KS hole of 35 mm, further in from the edge.
            case .sixtyFive: return .init(width: 2.794, height: 1.981, radius: 0.51, edge: 2.97)
            }
        }
    }
    public let widthMM: Double
    public let heightMM: Double
    public let apertureX: Double
    public private(set) var apertureY: Double
    public let apertureWidth: Double
    public private(set) var apertureHeight: Double
    public let perforation: Perforation?
    public let pitchMM: Double
    public let rows: Int
    public let horizontalTransport: Bool
    public let isInstant: Bool
    public let isSheet: Bool
    /// The frames' length of roll this cut runs across, one long picture exposed over them
    /// (`spanning`). The size and aperture above are the whole cut's.
    public private(set) var frames = 1
    /// Whether the aperture runs across the film to both edges (`exposingEdges`).
    public private(set) var exposesEdges = false

    /// How many frames a panorama can run across.
    public static let frameCountRange: ClosedRange<Int> = 1...4

    /// Whether one picture can run across several frames' length of this cut: 135 and 120 still
    /// roll film in a panoramic camera. A motion-picture frame is a fixed gate, and sheets and
    /// instant prints are single.
    public var spansFrames: Bool {
        !isSheet && !isInstant && (horizontalTransport || perforation == nil)
    }

    /// Whether a taller gate can expose this cut to its edges: 135, whose width is less than a
    /// medium-format camera's gate.
    public var opensToEdges: Bool { horizontalTransport && !isSheet && !isInstant }

    /// This cut exposed across its whole width, as 135 is in a medium-format camera: the aperture
    /// reaches both cut edges, over the perforations and edge printing, along the same length.
    public func exposingEdges() -> Self {
        guard opensToEdges, !exposesEdges else { return self }
        var cut = self
        cut.apertureY = 0
        cut.apertureHeight = heightMM
        cut.exposesEdges = true
        return cut
    }

    /// Whether the perforations are cut into the picture's side, as on 8 mm film, though the gate
    /// stops short of the film's edge.
    public var perforationsCutPicture: Bool {
        guard !exposesEdges, !horizontalTransport, let hole = perforation?.dimensions else { return false }
        return hole.edge + hole.width > apertureX
    }

    /// One frame's length of film along transport: the camera's frame advance.
    public var frameLengthMM: Double { (horizontalTransport ? widthMM : heightMM) / Double(frames) }

    /// This cut run on to `count` frames' length, exposed as one picture: a panoramic camera's
    /// wider gate, or 135 in a medium-format camera, advanced that far between exposures. The
    /// film and its aperture run on by a frame's length for each frame, the aperture unbroken.
    /// A gauge that does not `spansFrames` keeps one frame.
    public func spanning(_ count: Int) -> Self {
        let count = spansFrames
            ? min(max(count, Self.frameCountRange.lowerBound), Self.frameCountRange.upperBound) : 1
        guard count != frames else { return self }
        let length = frameLengthMM
        let aperture = (horizontalTransport ? apertureWidth : apertureHeight) - Double(frames - 1) * length
        let span = Double(count) * length, opening = aperture + Double(count - 1) * length
        var cut = Self(widthMM: horizontalTransport ? span : widthMM,
                       heightMM: horizontalTransport ? heightMM : span,
                       apertureX: apertureX, apertureY: apertureY,
                       apertureWidth: horizontalTransport ? opening : apertureWidth,
                       apertureHeight: horizontalTransport ? apertureHeight : opening,
                       perforation: perforation, pitchMM: pitchMM, rows: rows,
                       horizontalTransport: horizontalTransport, isInstant: isInstant, isSheet: isSheet)
        cut.frames = count
        return exposesEdges ? cut.exposingEdges() : cut
    }

    /// The gauge whose edge printing this one carries: the same film behind another camera gate.
    func edgePrintingID(_ formatID: String?) -> String? {
        switch formatID {
        case "standard16": return "16mm"
        case "academy35": return "super35"
        default: return formatID
        }
    }

    /// Camera apertures and pitch are physical format data; a nonmatching crop is fitted inside
    /// that aperture without stretching it. See docs/print-frame-model.md for sources/conventions.
    public static func preset(_ id: String, motionPictureStock: Bool = false) -> Self? {
        switch id {
        case "35mm":
            let pitch = motionPictureStock ? 4.74 : 4.75
            return Self(widthMM: pitch * 8, heightMM: 35,
                        apertureX: (pitch * 8 - 36) / 2, apertureY: 5.5,
                        apertureWidth: 36, apertureHeight: 24,
                        perforation: motionPictureStock ? .bellHowell : .kodakStandard,
                        pitchMM: pitch, rows: 2, horizontalTransport: true, isInstant: false, isSheet: false)
        case "super35":
            return Self(widthMM: 35, heightMM: 18.96, apertureX: 5.04, apertureY: 0.145,
                        apertureWidth: 24.92, apertureHeight: 18.67, perforation: .bellHowell,
                        pitchMM: 4.74, rows: 2, horizontalTransport: false, isInstant: false, isSheet: false)
        case "16mm": // The app's 16 mm choice is a single-perforation Super 16 camera gate.
            return Self(widthMM: 16, heightMM: 7.605, apertureX: 2.85, apertureY: 0.0925,
                        apertureWidth: 12.35, apertureHeight: 7.42, perforation: .sixteen,
                        pitchMM: 7.605, rows: 1, horizontalTransport: false, isInstant: false, isSheet: false)
        case "standard16": // Double-perforated, with the gate centred between its rows.
            return Self(widthMM: 16, heightMM: 7.605, apertureX: 2.87, apertureY: 0.0575,
                        apertureWidth: 10.26, apertureHeight: 7.49, perforation: .sixteen,
                        pitchMM: 7.605, rows: 2, horizontalTransport: false, isInstant: false, isSheet: false)
        case "academy35": // The strip kept for a print's soundtrack stays unexposed on the left.
            return Self(widthMM: 35, heightMM: 18.96, apertureX: 7.775, apertureY: 1.48,
                        apertureWidth: 21.95, apertureHeight: 16, perforation: .bellHowell,
                        pitchMM: 4.74, rows: 2, horizontalTransport: false, isInstant: false, isSheet: false)
        case "65mm":
            return Self(widthMM: 64.97, heightMM: 23.70, apertureX: 6.245, apertureY: 0.345,
                        apertureWidth: 52.48, apertureHeight: 23.01, perforation: .sixtyFive,
                        pitchMM: 4.74, rows: 2, horizontalTransport: false, isInstant: false, isSheet: false)
        // An 8 mm camera's gate opens onto the perforation, and the picture runs a little under it.
        case "8mm": // 16 mm film run twice and slit: its holes, at half the pitch.
            return Self(widthMM: 7.975, heightMM: 3.81, apertureX: 2.66, apertureY: 0.065,
                        apertureWidth: 4.88, apertureHeight: 3.68, perforation: .sixteen,
                        pitchMM: 3.81, rows: 1, horizontalTransport: false, isInstant: false, isSheet: false)
        case "super8":
            return Self(widthMM: 7.976, heightMM: 4.234, apertureX: 1.38, apertureY: 0.112,
                        apertureWidth: 5.79, apertureHeight: 4.01, perforation: .superEight,
                        pitchMM: 4.234, rows: 1, horizontalTransport: false, isInstant: false, isSheet: false)
        case "120":
            return Self(widthMM: 61, heightMM: 60, apertureX: 2.5, apertureY: 2,
                        apertureWidth: 56, apertureHeight: 56, perforation: nil,
                        pitchMM: 0, rows: 0, horizontalTransport: false, isInstant: false, isSheet: false)
        case "4x5":
            return Self(widthMM: 100, heightMM: 125, apertureX: 2.5, apertureY: 2.5,
                        apertureWidth: 95, apertureHeight: 120, perforation: nil,
                        pitchMM: 0, rows: 0, horizontalTransport: false, isInstant: false, isSheet: true)
        case "instaxmini":
            return Self(widthMM: 54, heightMM: 86, apertureX: 4, apertureY: 20,
                        apertureWidth: 46, apertureHeight: 62, perforation: nil,
                        pitchMM: 0, rows: 0, horizontalTransport: false, isInstant: true, isSheet: false)
        case "instaxsquare":
            return Self(widthMM: 72, heightMM: 86, apertureX: 5, apertureY: 19,
                        apertureWidth: 62, apertureHeight: 62, perforation: nil,
                        pitchMM: 0, rows: 0, horizontalTransport: false, isInstant: true, isSheet: false)
        case "instaxwide":
            return Self(widthMM: 108, heightMM: 86, apertureX: 4.5, apertureY: 19.5,
                        apertureWidth: 99, apertureHeight: 62, perforation: nil,
                        pitchMM: 0, rows: 0, horizontalTransport: false, isInstant: true, isSheet: false)
        default: return nil
        }
    }
}

public struct PrintFrameConfiguration: Codable, Equatable, Sendable {
    /// Border Width: the frame's margin as a multiple of its preset, from none to three times.
    public static let marginRange: ClosedRange<Double> = 0...3
    /// The neutral scan bed seen through the physical holes of a film border.
    public static let scanBedRGB = SIMD3<Float>(repeating: 0.96)
    /// An inverted scan's rebate: the scanner sets its black point just past the clear base,
    /// removing the colour mask, so the rebate reads near-black with the open holes clipped a
    /// shade deeper. A representative presentation level, not a measured scanner.
    public static let invertedBaseRGB = SIMD3<Float>(repeating: 0.004)
    /// Edge printing's density above base in the red, green and blue records of a colour
    /// negative. Solved from developed Gold 200 and Pro 400 rebates photographed on a light box:
    /// marks pass about 0.21, 0.19 and 0.26 of the base's red, green and blue light.
    static let colorEdgeDensity: [Float] = [1.05, 0.85, 0.62]
    /// What those marks invert to beside a picture balanced to a neutral grey: the edge printer's
    /// reddish light leaves an amber midtone. Display-linear P3. The same rolls spread from about
    /// half to one and a half times this level with the picture's own exposure.
    static let invertedColorEdgeRGB = SIMD3<Float>(0.45, 0.26, 0.156)
    /// A silver negative's denser marks invert to a light neutral grey.
    static let invertedMonochromeEdgeRGB = SIMD3<Float>(repeating: 0.72)
    /// Edge printing's density above base on a silver negative: a representative dense print, not measured.
    static let monochromeEdgeDensity: [Float] = [1.1, 1.1, 1.1]

    public let frame: PrintFrame
    /// The margin multiple for a frame with an adjustable margin; nil for every other frame.
    public let margin: Double?
    /// Where a film border's aperture sits on a photograph of another shape, which it crops to
    /// fill: -1 to 1 across and down, from the left or top edge to the right or bottom, 0 centred
    /// (`PrintFramePlacement.photoCrop`). Nil for every other frame.
    public let framing: SIMD2<Double>?
    public let geometry: FilmBorderGeometry?
    /// The camera a 135 film border's picture was exposed in; nil where the gauge offers no choice.
    public let camera: FilmBorderCamera?
    public let sheet: PaperSheetGeometry?
    public let slideMount: SlideMountGeometry?
    public let canvas: SocialCanvasGeometry?
    public let sheetNotches: SheetFilmNotchCode?
    /// The stock's edge printing for this gauge, renumbered as `frameNumber`; nil without any,
    /// or when the edge printing is hidden.
    public let edgePrinting: FilmEdgePrinting?
    /// The frame number the edge printing and DX barcode show; nil without edge printing.
    public let frameNumber: Int?
    /// The edge exposure viewed through the same stock and lamp as its rebate.
    public let edgeRGB: SIMD3<Float>
    /// Display-linear P3, converted into the photograph's output profile by the compositor.
    public let baseRGB: SIMD3<Float>
    /// The clear film rebate printed to the paper's maximum density through a filed carrier.
    public let rebateRGB: SIMD3<Float>
    /// What shows through perforations and notches: the scan bed, or black in an inverted scan,
    /// where the open holes are brighter than the film base the scanner set as its black point.
    public private(set) var cutoutRGB: SIMD3<Float>
    public let detail: String
    /// Positive polyester media are smooth; the existing RC papers use a lustre approximation.
    public let hasLustre: Bool

    /// The edge printing laid on a developed strip, whose rebate already carries the stock's
    /// fog, grain and the frame's glow. A negative's letters are denser than the rebate around
    /// them and pass this share of its light, so its grain runs through them. Nil where the
    /// letters are lighter than the rebate — a transparency or an inverted scan — and are laid
    /// over it in `edgeRGB`.
    public let edgeTransmission: SIMD3<Float>?
    /// The DX barcode's bars on this cut of film, in `edgePrinting` millimetres; empty without one.
    public let edgeBars: [FilmEdgePrinting.Bar]
    /// The barcode's exposure seen like `edgeRGB`.
    public let barcodeRGB: SIMD3<Float>
    /// The barcode laid on a developed negative strip, like `edgeTransmission`.
    public let barcodeTransmission: SIMD3<Float>?

    public init(frame: PrintFrame, formatID: String?, stockID: String,
                paper: PrintPaper, viewingKelvin: Float? = nil,
                printSurface: PrintSurface = .clean,
                negativeViewing: NegativeViewing = .lightBox, margin: Double = 1,
                frameNumber: Int = FilmEdgePrinting.recordedFrameNumber, showsEdgePrinting: Bool = true,
                framing: SIMD2<Double> = .zero, frames: Int = 1, camera: FilmBorderCamera = .panoramic) {
        self.init(frame: frame, formatID: formatID, definition: FilmStock.presetDefinitions[stockID],
                  paper: paper, viewingKelvin: viewingKelvin, printSurface: printSurface,
                  negativeViewing: negativeViewing,
                  margin: margin, frameNumber: frameNumber, showsEdgePrinting: showsEdgePrinting,
                  framing: framing, frames: frames, camera: camera)
    }

    /// The same film over the lit scan bed: open holes stand white beside an inverted scan's dark
    /// rebate, as they do beside a transparency's.
    public func litThroughHoles() -> Self {
        var lit = self
        lit.cutoutRGB = Self.scanBedRGB
        return lit
    }

    /// Explicit stock metadata also supports isolated runtimes without a process-wide pack registry.
    public init(frame: PrintFrame, formatID: String?, definition: FilmStockDefinition?,
                paper: PrintPaper, viewingKelvin: Float? = nil,
                printSurface: PrintSurface = .clean,
                negativeViewing: NegativeViewing = .lightBox, margin: Double = 1,
                frameNumber: Int = FilmEdgePrinting.recordedFrameNumber, showsEdgePrinting: Bool = true,
                framing: SIMD2<Double> = .zero, frames: Int = 1, camera: FilmBorderCamera = .panoramic) {
        let nativeID = definition?.nativeFormatID
        let motionStock = nativeID.flatMap(FilmFormat.preset(id:))?.isMotionPicture == true
        let nativeInstant = nativeID.flatMap { FilmBorderGeometry.preset($0) }?.isInstant == true
        let film = formatID.flatMap { FilmBorderGeometry.preset($0, motionPictureStock: motionStock) }
        let name = formatID.flatMap(FilmFormat.preset(id:))?.name ?? "Film"
        let reflective = paper.acceptsViewingIlluminant && !paper.isProjected
        hasLustre = !paper.isPositivePaper
        let filmAvailable = definition != nil && film != nil
            && ((film?.isInstant != true && !nativeInstant) || nativeID == formatID)
        let mount = formatID.flatMap(SlideMountGeometry.preset)
        // The inverted scan turns a negative's strip positive; a transparency's is already.
        let positiveAvailable = filmAvailable && definition?.stock.isReversal == false
            && film?.isInstant == false
        let slideAvailable = definition?.stock.isReversal == true && mount != nil && !nativeInstant
        // A filed carrier prints the clear rebate of a negative; on positive paper the dark
        // rebate of a transparency prints the same as the unexposed margin and shows nothing.
        let carrierAvailable = reflective && !paper.isPositivePaper
            && definition?.stock.isReversal == false && !nativeInstant
        // The unexposed edge is developed from the stock over the gauge's gate-to-edge margins;
        // integral instant film has a mask there instead of emulsion.
        let edgeAvailable = definition != nil && !nativeInstant
            && formatID.flatMap { UnexposedEdge.Geometry.preset($0, motionPictureStock: motionStock) } != nil
        let available: Bool
        switch frame {
        case .none, .mount, .darkMount, .socialSquare, .socialPortrait, .socialStory: available = true
        case .emulsion: available = edgeAvailable
        case .film: available = filmAvailable
        case .filmPositive: available = positiveAvailable
        case .slideMount: available = slideAvailable
        case .carrier: available = carrierAvailable
        case .paper, .paper5x7, .paper8x10, .paper5x5: available = reflective
        }
        self.frame = available ? frame : .none
        let scale = margin.isFinite
            ? min(max(margin, Self.marginRange.lowerBound), Self.marginRange.upperBound) : 1
        self.margin = self.frame.hasAdjustableMargin ? scale : nil
        // Frames: a panorama exposed across several frames' length of the roll; Camera: 135 in a
        // medium-format camera, exposed to its edges.
        let run = self.frame.showsFilmStrip ? film?.spanning(frames) : nil
        geometry = camera == .mediumFormatBack ? run?.exposingEdges() : run
        self.camera = run?.opensToEdges == true ? camera : nil
        self.framing = geometry == nil ? nil : SIMD2(
            framing.x.isFinite ? min(max(framing.x, -1), 1) : 0,
            framing.y.isFinite ? min(max(framing.y, -1), 1) : 0)
        sheet = PaperSheetGeometry.preset(for: self.frame).map {
            PaperSheetGeometry(widthMM: $0.widthMM, heightMM: $0.heightMM,
                               marginMM: $0.marginMM * scale, rebateMM: $0.rebateMM)
        }
        slideMount = self.frame == .slideMount ? mount : nil
        canvas = SocialCanvasGeometry.preset(for: self.frame).map {
            SocialCanvasGeometry(aspectWidth: $0.aspectWidth, aspectHeight: $0.aspectHeight,
                                 margin: $0.margin * scale)
        }
        sheetNotches = geometry?.isSheet == true ? definition?.sheetNotches : nil
        let number = min(max(frameNumber, FilmEdgePrinting.frameNumberRange.lowerBound),
                         FilmEdgePrinting.frameNumberRange.upperBound)
        let printing = self.frame.showsFilmStrip
            ? definition?.edgePrinting?.first { $0.formatID == film?.edgePrintingID(formatID) } : nil
        let roll = (frames: geometry?.frames ?? 1, pitch: geometry?.frameLengthMM ?? 0)
        edgePrinting = showsEdgePrinting
            ? printing?.run(from: number, frames: roll.frames, pitchMM: roll.pitch) : nil
        self.frameNumber = edgePrinting == nil ? nil : number
        cutoutRGB = self.frame == .filmPositive ? .zero : Self.scanBedRGB
        // The DX barcode is printed on negatives only; a transparency's edge carries none.
        edgeBars = definition?.stock.isReversal == false && edgePrinting != nil
            ? printing?.barcodeRun(from: number, frames: roll.frames, pitchMM: roll.pitch) ?? [] : []
        // The edge printer exposes lettering and barcode alike. Reversal clears exposed
        // letters, at a representative 8% of the density span; negatives darken.
        func edgeDensities(_ stock: FilmStock) -> [Float] {
            if let own = printing?.density, own.count == stock.curves.count {
                return zip(stock.curves, own).map { $0.dMin + min($1, ($0.dMax - $0.dMin) * 0.9) }
            }
            if stock.isReversal { return stock.curves.map { $0.dMin + ($0.dMax - $0.dMin) * 0.08 } }
            let above = stock.isMonochrome ? Self.monochromeEdgeDensity : Self.colorEdgeDensity
            return zip(stock.curves, above).map { $0.dMin + min($1, ($0.dMax - $0.dMin) * 0.9) }
        }
        if self.frame == .filmPositive, let stock = definition?.stock {
            // Inverted, the marks stand among the picture's tones rather than at its white.
            edgeRGB = stock.isMonochrome ? Self.invertedMonochromeEdgeRGB : Self.invertedColorEdgeRGB
            barcodeRGB = edgeRGB
        } else if self.frame == .film, let stock = definition?.stock, film?.isInstant == false {
            let light = viewingKelvin.map(SpectralRuntime.printLightSPD)
            let basis = stock.isReversal ? SpectralRuntime.neutralDensityBasis(for: stock) : nil
            let clear = SpectralRuntime.transmissionRGB(
                density: basis?(stock.curves.map(\.dMin)) ?? stock.curves.map(\.dMin),
                stock: stock, illuminant: light)
            func viewed(_ density: [Float]) -> SIMD3<Float> {
                let exposed = SpectralRuntime.transmissionRGB(density: basis?(density) ?? density,
                                                              stock: stock, illuminant: light)
                if stock.isReversal { return exposed }
                if paper.isNegative && negativeViewing == .scanner {
                    return exposed / SIMD3(max(clear.x, 1e-6), max(clear.y, 1e-6), max(clear.z, 1e-6))
                }
                return exposed * (SpectralRuntime.lightBoxBaseLevel / max(clear.x, clear.y, clear.z, 1e-6))
            }
            edgeRGB = viewed(edgeDensities(stock))
            barcodeRGB = edgeBars.isEmpty ? .zero : edgeRGB
        } else {
            edgeRGB = .zero
            barcodeRGB = .zero
        }
        rebateRGB = self.frame == .carrier ? paper.frameDenseRGB(viewingKelvin: viewingKelvin, printSurface: printSurface) ?? .zero : .zero
        switch frame {
        case .none:
            baseRGB = .zero
            detail = frame.detail
        case .film:
            if film?.isInstant == true {
                // The integral film's attached white mask is separate from its image dyes.
                baseRGB = SIMD3(repeating: 0.94)
            } else if let stock = definition?.stock {
                let light = viewingKelvin.map(SpectralRuntime.printLightSPD)
                if stock.isReversal {
                    // An unexposed reversal rebate develops to maximum density, including each
                    // stock's residual dye colour. It is not a universal display black.
                    baseRGB = SpectralRuntime.transmissionRGB(
                        density: stock.curves.map(\.dMax), stock: stock, illuminant: light)
                } else {
                    // The physical negative's clear rebate carries its own base-plus-fog and
                    // orange mask. A common light-box gain keeps that tint; per-channel gains
                    // would erase it. Scanner-normalized negative viewing remains explicit.
                    let base = SpectralRuntime.transmissionRGB(
                        density: stock.curves.map(\.dMin), stock: stock, illuminant: light)
                    baseRGB = paper.isNegative && negativeViewing == .scanner
                        ? SIMD3(repeating: 1)
                        : base * (SpectralRuntime.lightBoxBaseLevel / max(base.x, base.y, base.z, 1e-6))
                }
            } else {
                baseRGB = .zero
            }
            if !filmAvailable {
                detail = "Choose a film and a matching physical film format."
            } else if film?.isSheet == true && sheetNotches == nil {
                detail = "\(name) sheet film · notch code not documented for this stock"
            } else {
                detail = "\(name) · \(definition?.name ?? "Film")"
            }
        case .filmPositive:
            baseRGB = positiveAvailable ? Self.invertedBaseRGB : .zero
            if !positiveAvailable {
                detail = "Choose a negative film and a matching roll or sheet film format."
            } else if film?.isSheet == true && sheetNotches == nil {
                detail = "\(name) sheet film · inverted scan · notch code not documented for this stock"
            } else {
                detail = "\(name) · \(definition?.name ?? "Film") · inverted scan"
            }
        case .slideMount:
            // The rebate seen through the aperture around a nonmatching crop is the
            // transparency's own maximum density, as in Film Border. The card is drawn on top.
            if slideAvailable, let stock = definition?.stock {
                baseRGB = SpectralRuntime.transmissionRGB(
                    density: stock.curves.map(\.dMax), stock: stock,
                    illuminant: viewingKelvin.map(SpectralRuntime.printLightSPD))
                let size = mount.map { $0.mountMM == 50.8 ? "2 × 2 in" : "70 × 70 mm" } ?? ""
                detail = "\(size) mount · \(definition?.name ?? "Film")"
            } else {
                baseRGB = .zero
                detail = "Choose a slide film in 35mm or 120."
            }
        case .paper, .paper5x7, .paper8x10, .paper5x5:
            baseRGB = paper.frameBaseRGB(viewingKelvin: viewingKelvin, printSurface: printSurface) ?? .zero
            let size = sheet.map { "\(Int(($0.widthMM / 25.4).rounded())) × \(Int(($0.heightMM / 25.4).rounded())) in" } ?? ""
            detail = reflective ? "\(paper.name) · \(hasLustre ? "lustre" : "high gloss") · \(size)"
                : "Choose a reflection paper such as Ektacolor Edge or Ilfochrome."
        case .carrier:
            baseRGB = paper.frameBaseRGB(viewingKelvin: viewingKelvin, printSurface: printSurface) ?? .zero
            detail = carrierAvailable
                ? "\(paper.name) · filed carrier · 8 × 10 in"
                : "Choose a negative film and a reflection paper such as Ektacolor Edge."
        case .emulsion:
            // The band itself is developed by the host; the margin around it is the paper's white.
            baseRGB = paper.frameBaseRGB(viewingKelvin: viewingKelvin, printSurface: printSurface) ?? SIMD3(repeating: 0.91)
            detail = edgeAvailable
                ? "\(name) · \(definition?.name ?? "Film") · unexposed edge"
                : "Choose a film and a roll or sheet film format."
        case .mount:
            // Reflection outputs retain their modelled paper white. Other outputs use a
            // neutral presentation mount; this style does not identify a manufactured stock.
            baseRGB = paper.frameBaseRGB(viewingKelvin: viewingKelvin, printSurface: printSurface) ?? SIMD3(repeating: 0.91)
            detail = frame.detail
        case .darkMount:
            // A neutral presentation board, not the paper's own maximum density.
            baseRGB = SIMD3(repeating: 0.02)
            detail = frame.detail
        case .socialSquare, .socialPortrait, .socialStory:
            // Display white, so the post's margin merges with the feed it is shown in.
            baseRGB = SIMD3(repeating: 1)
            detail = frame.detail
        }
        if self.frame == .film, edgePrinting != nil, baseRGB.min() > 0,
           edgeRGB.x <= baseRGB.x, edgeRGB.y <= baseRGB.y, edgeRGB.z <= baseRGB.z {
            edgeTransmission = edgeRGB / baseRGB
            barcodeTransmission = edgeBars.isEmpty ? nil : barcodeRGB / baseRGB
        } else {
            edgeTransmission = nil
            barcodeTransmission = nil
        }
    }
}

extension PrintPaper {
    /// An unexposed border is clear paper for negative paper and maximum density for positive
    /// paper, under the viewing lamp. Only a reflection print has a border.
    func frameBaseRGB(viewingKelvin: Float?, printSurface: PrintSurface = .clean) -> SIMD3<Float>? {
        frameRGB(viewingKelvin: viewingKelvin, printSurface: printSurface, dense: false)
    }

    /// A fully exposed negative-paper border, as the clear rebate of a negative prints through
    /// a filed carrier. Positive paper has no dark rebate exposure to print.
    func frameDenseRGB(viewingKelvin: Float?, printSurface: PrintSurface = .clean) -> SIMD3<Float>? {
        isPositivePaper ? nil : frameRGB(viewingKelvin: viewingKelvin, printSurface: printSurface, dense: true)
    }

    /// Density above the paper base, which is what the receiver reads and what the photograph's
    /// own tones are made of: clear paper is the print's white in the frame and in the picture.
    private func frameRGB(viewingKelvin: Float?, printSurface: PrintSurface = .clean, dense: Bool) -> SIMD3<Float>? {
        guard let stock = printStock, stock.process.isReflection else { return nil }
        // Positive paper is at its maximum density where it was never exposed.
        let full = dense || stock.process.isPositiveWorking
        let records = stock.curves.map { full ? $0.dMax - $0.dMin : 0 }
        let density = SIMD3(records[0], records[1], records[2])
        let activeSurface = stock.process.isReflection ? printSurface : .clean
        let receiver = SpectralRuntime.PrintReceiver(
            dyes: analyticalDyes,
            viewingLight: viewingKelvin.map(SpectralRuntime.printLightSPD) ?? Illuminant.d50,
            unmix: PrintDyeUnmix(dyes: analyticalDyes),
            baseReflectance: activeSurface == .clean ? nil : baseReflectance,
            surfaceReflectance: activeSurface.surfaceReflectance)
        return receiver.rgb(density: density)
    }
}
