import Foundation

/// A pixel shift series merged into one picture. The camera takes the frames of a series with
/// its sensor moved one photosite between them, so that every point of the subject is recorded
/// through a red, a blue and two green filters in turn. Merged, each pixel has all three colours
/// as the sensor measured them, and none filled in from its neighbours: finer detail and no
/// colour moiré, which a film scan's grain and fine lines otherwise draw.
public enum PixelShiftMerge {
    public enum Failure: LocalizedError, Equatable {
        case notASeries(String)
        case frames(Int)
        case incomplete(have: Int, of: Int)
        case mixed
        case unaligned

        public var errorDescription: String? {
            switch self {
            case .notASeries(let name):
                return "\(name) is not a frame of a pixel shift series."
            case .frames(let count):
                return "A pixel shift series of \(count) frames cannot be merged. "
                    + "Set the camera's number of shots to 4, 8, 16 or 32."
            case .incomplete(let have, let of):
                return "This pixel shift series has \(have) of its \(of) frames."
            case .mixed:
                return "These frames are not of one pixel shift series."
            case .unaligned:
                return "The frames of this pixel shift series do not line up. The camera or "
                    + "the film moved between them, or the picture has too little detail to tell."
            }
        }
    }

    /// How many frames the shortest series has: one frame through each filter of the pattern.
    public static let frames = 4
    /// How many frames a series may have. Eight are four taken twice; sixteen and thirty-two
    /// stop half a photosite apart as well, and make a picture twice as wide and as high.
    public static let lengths = [4, 8, 16, 32]

    /// Where the sensor stood for each frame of a series of four, as photosites right and down
    /// of where it stood for the first: a point of the subject that frame 1 records at a
    /// photosite is recorded by frame `n` at the photosite `shifts[n - 1]` left of and above it.
    static let shifts: [(x: Int, y: Int)] = [(0, 0), (1, 0), (1, 1), (0, 1)]

    /// A merged series: the camera's own red, green and blue at every pixel of its picture area.
    public struct Picture: Sendable {
        public var width: Int, height: Int
        /// Interleaved red, green and blue as the sensor's values, `black` in the dark.
        public var samples: [UInt16]
        public var black: UInt16
        /// The most a sample can be.
        public var white: UInt16
    }

    /// The frames of one series in their order, from whatever order they were given in.
    public static func series(_ frames: [NikonRawFrame.Header],
                              names: [String] = []) throws -> [Int] {
        var places: [Int: Int] = [:]
        for (index, frame) in frames.enumerated() {
            guard let shift = frame.shift else {
                throw Failure.notASeries(index < names.count ? names[index] : "A frame")
            }
            guard shift.series == frames[0].shift?.series, places[shift.frame] == nil,
                  frame.width == frames[0].width, frame.height == frames[0].height,
                  frame.pattern == frames[0].pattern, frame.crop == frames[0].crop,
                  frame.bitsPerSample == frames[0].bitsPerSample
            else { throw Failure.mixed }
            places[shift.frame] = index
        }
        let highest = max(places.keys.max() ?? 0, frames.count)
        guard let length = lengths.first(where: { $0 >= highest }), places.keys.allSatisfy({ $0 >= 1 })
        else { throw Failure.frames(highest) }
        guard places.count == length else {
            throw Failure.incomplete(have: places.count, of: length)
        }
        return (1...length).map { places[$0]! }
    }

    /// The picture of a series' frames, in any order. Of four, red and blue are the one frame's
    /// that recorded them at each point, and green the mean of the two that did; a longer
    /// series is laid out by where its frames are found to stand.
    public static func merge(_ frames: [NikonRawFrame]) throws -> Picture {
        let order = try series(frames.map(\.header))
        guard order.count == Self.frames else {
            return try merge(frames.map(\.header)) { frames[$0] }
        }
        let first = frames[0].header
        // A frame is read up to one photosite left of and above each pixel.
        var crop = first.crop
        if crop.x < 1 { crop.x += 1; crop.width -= 1 }
        if crop.y < 1 { crop.y += 1; crop.height -= 1 }
        guard crop.width > 0, crop.height > 0,
              frames.allSatisfy({ $0.samples.count == first.width * first.height })
        else { throw Failure.mixed }

        // One dark level for the picture: each frame's own is taken off and this put back.
        let black = frames.flatMap(\.header.black).max() ?? 0
        let white = UInt16((1 << first.bitsPerSample) - 1)
        let width = crop.width, height = crop.height, stride = first.width

        // For each of a pixel's four places in the filter pattern, the frame that recorded it
        // through each filter: red, the two greens, blue.
        struct Source: Sendable { var frame = 0, x = 0, y = 0, lift = 0 }
        var sources = [[Source]](repeating: [], count: 4)
        for parity in 0..<4 {
            let px = (crop.x + parity % 2) & 1, py = (crop.y + parity / 2) & 1
            var red: Source?, blue: Source?, greens: [Source] = []
            for (number, shift) in shifts.enumerated() {
                let site = ((py - shift.y) & 1) * 2 + ((px - shift.x) & 1)
                let header = frames[order[number]].header
                let source = Source(frame: order[number], x: shift.x, y: shift.y,
                                    lift: Int(black) - Int(header.black[site]))
                switch header.pattern[site] {
                case 0: red = source
                case 2: blue = source
                default: greens.append(source)
                }
            }
            guard let red, let blue, greens.count == 2 else { throw Failure.mixed }
            sources[parity] = [red, greens[0], greens[1], blue]
        }

        var samples = [UInt16](repeating: 0, count: width * height * 3)
        let table = sources
        samples.withUnsafeMutableBufferPointer { out in
            let out = UncheckedSendable(out)
            withSamples(of: frames) { opened in
                let opened = UncheckedSendable(opened)
                let rows = 64
                DispatchQueue.concurrentPerform(iterations: (height + rows - 1) / rows) { band in
                    for y in (band * rows)..<min(height, (band + 1) * rows) {
                        for side in 0..<2 {
                            let from = table[(y & 1) * 2 + side]
                            // The four frames' rows this row is read from, each begun where
                            // the pixel at `side` reads it.
                            func row(_ source: Source) -> UnsafePointer<UInt16> {
                                opened.value[source.frame] + (crop.y + y - source.y) * stride
                                    + crop.x + side - source.x
                            }
                            let red = row(from[0]), green = row(from[1]), other = row(from[2])
                            let blue = row(from[3])
                            let lifts = (from[0].lift, from[1].lift + from[2].lift, from[3].lift)
                            var column = 0
                            var at = (y * width + side) * 3
                            while column + side < width {
                                out.value[at] = level(Int(red[column]) + lifts.0)
                                out.value[at + 1] = level(
                                    (Int(green[column]) + Int(other[column]) + lifts.1) >> 1)
                                out.value[at + 2] = level(Int(blue[column]) + lifts.2)
                                column += 2
                                at += 6
                            }
                        }
                    }
                }
            }
        }
        return Picture(width: width, height: height, samples: samples, black: black, white: white)
    }

    /// Every frame's samples held open at once.
    private static func withSamples(of frames: [NikonRawFrame],
                                    _ body: ([UnsafePointer<UInt16>]) -> Void) {
        var opened: [UnsafePointer<UInt16>] = []
        func open(_ index: Int) {
            guard index < frames.count else { return body(opened) }
            frames[index].samples.withUnsafeBufferPointer {
                opened.append($0.baseAddress!)
                open(index + 1)
            }
        }
        open(0)
    }

    @inline(__always) static func level(_ value: Int) -> UInt16 {
        UInt16(min(max(value, 0), 0xFFFF))
    }

    /// The matrix that takes a camera's values above black to another rendering of the same
    /// picture, by least squares over cells of the two: `camera` and `rendered` are the cells'
    /// mean red, green and blue, in the same order. Where the cells do not vary in colour
    /// enough to say (a frame of clear film, an empty holder), what they leave open is filled
    /// in from each channel's own gain.
    public static func matrix(camera: [SIMD3<Double>],
                              rendered: [SIMD3<Double>]) -> [SIMD3<Double>]? {
        guard camera.count == rendered.count, camera.count >= 16 else { return nil }
        var moments = [[Double]](repeating: [0, 0, 0], count: 3)
        var products = [[Double]](repeating: [0, 0, 0], count: 3)
        var sums = SIMD3<Double>(repeating: 0), renderedSums = SIMD3<Double>(repeating: 0)
        for (cell, shown) in zip(camera, rendered) {
            sums += cell
            renderedSums += shown
            for row in 0..<3 {
                for column in 0..<3 {
                    moments[row][column] += cell[row] * cell[column]
                    products[row][column] += shown[row] * cell[column]
                }
            }
        }
        guard sums.min() > 0, renderedSums.min() > 0 else { return nil }
        let gains = renderedSums / sums
        // A little weight on the gains alone settles what the cells do not.
        let weight = 1e-6 * (moments[0][0] + moments[1][1] + moments[2][2])
        guard weight > 0 else { return nil }
        for index in 0..<3 {
            moments[index][index] += weight
            products[index][index] += weight * gains[index]
        }
        guard let inverse = inverted(moments) else { return nil }
        return (0..<3).map { row in
            var mixed = SIMD3<Double>(repeating: 0)
            for column in 0..<3 {
                for inner in 0..<3 { mixed[column] += products[row][inner] * inverse[inner][column] }
            }
            return mixed
        }
    }

    private static func inverted(_ m: [[Double]]) -> [[Double]]? {
        let cofactors = [
            [m[1][1] * m[2][2] - m[1][2] * m[2][1], m[0][2] * m[2][1] - m[0][1] * m[2][2],
             m[0][1] * m[1][2] - m[0][2] * m[1][1]],
            [m[1][2] * m[2][0] - m[1][0] * m[2][2], m[0][0] * m[2][2] - m[0][2] * m[2][0],
             m[0][2] * m[1][0] - m[0][0] * m[1][2]],
            [m[1][0] * m[2][1] - m[1][1] * m[2][0], m[0][1] * m[2][0] - m[0][0] * m[2][1],
             m[0][0] * m[1][1] - m[0][1] * m[1][0]],
        ]
        let determinant = m[0][0] * cofactors[0][0] + m[0][1] * cofactors[1][0]
            + m[0][2] * cofactors[2][0]
        guard determinant.isFinite, abs(determinant) > 0 else { return nil }
        return cofactors.map { $0.map { $0 / determinant } }
    }

    /// The mean camera values above black of a picture's cells, `columns` by `rows` of them by
    /// rows, and whether any sample of each is near the most the sensor can read.
    public static func cells(of picture: Picture, columns: Int,
                             rows: Int) -> (means: [SIMD3<Double>], clipped: [Bool]) {
        var means = [SIMD3<Double>](repeating: .zero, count: columns * rows)
        var clipped = [Bool](repeating: false, count: columns * rows)
        let limit = Int(Double(picture.white) * 0.9), black = Double(picture.black)
        picture.samples.withUnsafeBufferPointer { samples in
            means.withUnsafeMutableBufferPointer { means in
                clipped.withUnsafeMutableBufferPointer { clipped in
                    let samples = UncheckedSendable(samples), means = UncheckedSendable(means)
                    let clipped = UncheckedSendable(clipped)
                    DispatchQueue.concurrentPerform(iterations: rows) { row in
                        let top = row * picture.height / rows
                        let bottom = (row + 1) * picture.height / rows
                        for column in 0..<columns {
                            let left = column * picture.width / columns
                            let right = (column + 1) * picture.width / columns
                            var sum = SIMD3<Int>(repeating: 0)
                            var peak = 0, count = 0
                            var y = top
                            while y < bottom {
                                var x = left
                                while x < right {
                                    let at = (y * picture.width + x) * 3
                                    let pixel = SIMD3(Int(samples.value[at]), Int(samples.value[at + 1]),
                                                      Int(samples.value[at + 2]))
                                    sum &+= pixel
                                    peak = max(peak, pixel.max())
                                    count += 1
                                    x += 1
                                }
                                y += 1
                            }
                            means.value[row * columns + column]
                                = SIMD3<Double>(sum) / Double(max(1, count)) - black
                            clipped.value[row * columns + column] = peak >= limit
                        }
                    }
                }
            }
        }
        return (means, clipped)
    }

    /// A picture's samples mixed by `matrix` above black into 16-bit values of another space,
    /// where 1 is 65535: interleaved red, green and blue.
    public static func rendered(_ picture: Picture, matrix: [SIMD3<Double>]) -> [UInt16] {
        var out = picture.samples
        render(&out, width: picture.width, black: picture.black, matrix: matrix)
        return out
    }

    /// `rendered`, of samples that become the mixed values where they are: a picture of a
    /// long series is too large to keep twice.
    static func render(_ samples: inout [UInt16], width: Int, black: UInt16,
                       matrix: [SIMD3<Double>]) {
        let rows = matrix.map { SIMD3<Float>($0) * 65535 }
        let black = Float(black)
        let pixels = samples.count / 3
        samples.withUnsafeMutableBufferPointer { samples in
            let samples = UncheckedSendable(samples)
            let band = 64 * max(1, width)
            DispatchQueue.concurrentPerform(iterations: (pixels + band - 1) / band) { index in
                for pixel in (index * band)..<min(pixels, (index + 1) * band) {
                    let at = pixel * 3
                    let camera = SIMD3(Float(samples.value[at]), Float(samples.value[at + 1]),
                                       Float(samples.value[at + 2])) - black
                    for channel in 0..<3 {
                        let value = (rows[channel] * camera).sum() + 0.5
                        samples.value[at + channel] = UInt16(min(max(value, 0), 65535))
                    }
                }
            }
        }
    }

    struct UncheckedSendable<Value>: @unchecked Sendable {
        var value: Value
        init(_ value: Value) { self.value = value }
    }
}
