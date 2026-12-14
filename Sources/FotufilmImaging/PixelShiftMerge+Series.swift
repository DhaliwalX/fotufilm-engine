import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

/// Series of more than four frames: eight, which are a series of four taken twice to halve its
/// noise, and sixteen and thirty-two, which also stop the sensor half a photosite apart and so
/// make a picture twice as wide and as high.
///
/// The camera does not write where its sensor stood for each frame of these, so each frame's
/// place is found from the frames themselves, by laying its picture over the first frame's.
/// A series is merged only when its frames are found to stand where a whole series does: every
/// place met through every filter the same number of times. One that does not is refused
/// rather than merged on a guess.
extension PixelShiftMerge {
    /// Where the sensor stood for a frame: half photosites right and down of where it stood
    /// for the series' first, counted as `shifts` are.
    struct Place: Equatable, Sendable {
        var x: Int, y: Int
    }

    /// How far, in photosites, a frame is looked for from the first.
    static let reach = 3
    /// How wide, in photosites, each patch a frame is laid over another by is.
    static let patch = 256
    /// How many frames are read side by side, and held at once.
    static let batch = 8

    /// Patches of a frame's picture as brightness, evened over the filters: what one frame is
    /// laid over another by.
    struct Detail: Sendable {
        var side: Int
        var patches: [[Float]]
    }

    /// Up to nine patches of a frame, spread over its picture. Each value is the photosites
    /// about it under a 1 4 6 4 1 bell each way, which weighs the red, the green and the blue
    /// ones alike wherever it is centred: brightness, with nothing of the filter pattern left
    /// in it that would hold one frame to another a whole photosite off.
    static func detail(of frame: NikonRawFrame) -> Detail? {
        let header = frame.header
        let left = max(header.crop.x, 2), top = max(header.crop.y, 2)
        let right = min(header.crop.x + header.crop.width, header.width - 2)
        let bottom = min(header.crop.y + header.crop.height, header.height - 2)
        let side = min(patch + 2 * reach, right - left, bottom - top)
        guard side - 2 * reach >= 16, header.black.count == 4,
              frame.samples.count == header.width * header.height else { return nil }
        let across = min(3, (right - left) / side), down = min(3, (bottom - top) / side)
        let black = header.black.map(Float.init)
        var patches: [[Float]] = []
        frame.samples.withUnsafeBufferPointer { raw in
            var line = [Float](repeating: 0, count: side + 4)
            var smoothed = [Float](repeating: 0, count: (side + 4) * side)
            for row in 0..<down {
                for column in 0..<across {
                    let x0 = left + (2 * column + 1) * (right - left) / (2 * across) - side / 2
                    let y0 = top + (2 * row + 1) * (bottom - top) / (2 * down) - side / 2
                    for r in 0..<(side + 4) {
                        let y = y0 + r - 2
                        let from = raw.baseAddress! + y * header.width + x0 - 2
                        let pair = (y & 1) * 2
                        for i in 0..<(side + 4) {
                            line[i] = Float(from[i]) - black[pair + ((x0 - 2 + i) & 1)]
                        }
                        for x in 0..<side {
                            smoothed[r * side + x] = line[x] + 4 * line[x + 1] + 6 * line[x + 2]
                                + 4 * line[x + 3] + line[x + 4]
                        }
                    }
                    var values = [Float](repeating: 0, count: side * side)
                    var sum = 0.0
                    for at in 0..<(side * side) {
                        let value = (smoothed[at] + 4 * smoothed[at + side] + 6 * smoothed[at + 2 * side]
                            + 4 * smoothed[at + 3 * side] + smoothed[at + 4 * side]) / 256
                        values[at] = value
                        sum += Double(value)
                    }
                    // A frame a little brighter than another is still the same picture.
                    let mean = Float(sum / Double(side * side))
                    for at in values.indices { values[at] -= mean }
                    patches.append(values)
                }
            }
        }
        return Detail(side: side, patches: patches)
    }

    /// Where a frame's sensor stood from the first's, by their patches: nil when the two do
    /// not show one picture within `reach`. The frame is laid over the first at every whole
    /// photosite about, which compares what the sensor read with what it read and nothing
    /// filled in between; where between those it fits best is then read from how the misfit
    /// falls to either side, which is exact for a frame that stands on a half.
    static func place(of detail: Detail, against first: Detail) -> Place? {
        guard detail.side == first.side, detail.patches.count == first.patches.count,
              !detail.patches.isEmpty else { return nil }
        let side = detail.side, span = 2 * reach + 1, width = side - 2 * reach
        var misfit = [Double](repeating: 0, count: span * span)
        for (mine, theirs) in zip(detail.patches, first.patches) {
            mine.withUnsafeBufferPointer { mine in
                theirs.withUnsafeBufferPointer { theirs in
                    for dy in -reach...reach {
                        for dx in -reach...reach {
                            var total = 0.0
                            for y in reach..<(side - reach) {
                                let a = mine.baseAddress! + y * side + reach
                                let b = theirs.baseAddress! + (y + dy) * side + reach + dx
                                #if canImport(Accelerate)
                                var row: Float = 0
                                vDSP_distancesq(a, 1, b, 1, &row, vDSP_Length(width))
                                #else
                                var row: Float = 0
                                for x in 0..<width {
                                    let difference = a[x] - b[x]
                                    row += difference * difference
                                }
                                #endif
                                total += Double(row)
                            }
                            misfit[(dy + reach) * span + dx + reach] += total
                        }
                    }
                }
            }
        }
        guard let least = misfit.indices.min(by: { misfit[$0] < misfit[$1] }) else { return nil }
        let x = least % span, y = least / span
        guard x > 0, y > 0, x < span - 1, y < span - 1 else { return nil }
        func between(_ before: Double, _ after: Double) -> Double? {
            let bend = before - 2 * misfit[least] + after
            guard bend > 0, bend.isFinite else { return nil }
            return 0.5 * (before - after) / bend
        }
        guard let fineX = between(misfit[least - 1], misfit[least + 1]),
              let fineY = between(misfit[least - span], misfit[least + span]) else { return nil }
        return Place(x: Int((2 * (Double(x - reach) + fineX)).rounded()),
                     y: Int((2 * (Double(y - reach) + fineY)).rounded()))
    }

    /// How a series' frames lie over its picture: how many pixels of the picture a photosite
    /// is across, and each frame's place in those pixels.
    struct Lattice: Equatable, Sendable {
        var scale: Int
        var offsets: [Place]
    }

    /// The lattice frames at `places` make, if they are a whole series: every pixel of the
    /// picture met through every filter of the pattern, each as often as the others.
    static func lattice(of places: [Place], white: UInt16) throws -> Lattice {
        let scale = places.contains { ($0.x | $0.y) & 1 == 1 } ? 2 : 1
        let offsets = scale == 2 ? places : places.map { Place(x: $0.x / 2, y: $0.y / 2) }
        let period = 2 * scale
        guard places.count % (period * period) == 0 else { throw Failure.unaligned }
        let each = places.count / (period * period)
        var met = [Int](repeating: 0, count: period * period)
        for offset in offsets {
            met[modulo(offset.y, period) * period + modulo(offset.x, period)] += 1
        }
        // The picture is summed where it is kept: its two greens must fit a sample.
        guard met.allSatisfy({ $0 == each }), 2 * each * Int(white) <= 0xFFFF else {
            throw Failure.unaligned
        }
        return Lattice(scale: scale, offsets: offsets)
    }

    @inline(__always) private static func modulo(_ value: Int, _ by: Int) -> Int {
        let rest = value % by
        return rest < 0 ? rest + by : rest
    }

    @inline(__always) private static func floored(_ value: Int, _ by: Int) -> Int {
        (value - modulo(value, by)) / by
    }

    /// `count` things made side by side, in their order; the first failure of any is thrown.
    private static func each<Made>(_ count: Int,
                                   _ make: @escaping @Sendable (Int) throws -> Made) throws -> [Made] {
        var made = [Result<Made, Error>?](repeating: nil, count: count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: count) { index in
            let result = Result { try make(index) }
            lock.lock()
            made[index] = result
            lock.unlock()
        }
        return try made.map { try $0!.get() }
    }

    /// The picture of a series whose frames are read as they are wanted: `frame` reads the one
    /// whose header is at a place in `headers`, and may be asked for several at once. Four
    /// frames are held together; of more, a few at a time. `progress` is told how far along the
    /// merge is, 0 to 1.
    public static func merge(_ headers: [NikonRawFrame.Header],
                             progress: (Double) -> Void = { _ in },
                             frame: @escaping @Sendable (Int) throws -> NikonRawFrame) throws -> Picture {
        let order = try series(headers)
        if order.count == frames {
            let picture = try merge(try each(headers.count, frame))
            progress(1)
            return picture
        }
        let count = order.count
        let first = headers[order[0]]

        // Each frame is read once to find where it stands. A short series is kept for the
        // merge; a long one is read again, a few frames at a time, which costs less than
        // holding it whole.
        let kept = count <= batch
        var held = [NikonRawFrame?](repeating: nil, count: count)
        var details: [Detail] = []
        for from in stride(from: 0, to: count, by: batch) {
            let these = Array(from..<min(count, from + batch))
            let read = try each(these.count) { index -> (NikonRawFrame?, Detail?) in
                let read = try frame(order[these[index]])
                return (kept ? read : nil, detail(of: read))
            }
            for (number, one) in zip(these, read) {
                guard let detail = one.1 else { throw Failure.unaligned }
                details.append(detail)
                held[number] = one.0
            }
            progress(0.42 * Double(these.last! + 1) / Double(count))
        }
        let found = details
        let places = try each(count) { number -> Place in
            guard number > 0 else { return Place(x: 0, y: 0) }
            guard let stood = place(of: found[number], against: found[0]) else {
                throw Failure.unaligned
            }
            return stood
        }
        let layout = try lattice(of: places, white: UInt16((1 << first.bitsPerSample) - 1))
        details = []
        progress(0.45)

        // The picture's area: the frames', less what a frame that stood to one side cannot
        // give of its edge.
        let scale = layout.scale
        let xs = layout.offsets.map(\.x), ys = layout.offsets.map(\.y)
        func room(_ most: Int) -> Int { (max(0, most) + scale - 1) / scale }
        let left = max(first.crop.x, room(xs.max()!)), top = max(first.crop.y, room(ys.max()!))
        let right = min(first.crop.x + first.crop.width, first.width - room(-xs.min()!))
        let bottom = min(first.crop.y + first.crop.height, first.height - room(-ys.min()!))
        guard right > left, bottom > top else { throw Failure.mixed }
        let crop = NikonRawFrame.Area(x: left, y: top, width: right - left, height: bottom - top)
        let width = crop.width * scale, height = crop.height * scale, pitch = first.width
        let black = headers.flatMap(\.black).max() ?? 0
        let white = UInt16((1 << first.bitsPerSample) - 1)

        // What each pixel is the sum of. A pixel's place in the pattern, twice the scale each
        // way, says which frames gave it which colours: how many samples each colour is of,
        // and what brings their dark levels to the picture's.
        let period = 2 * scale
        var samples = [Int](repeating: 0, count: period * period * 3)
        var lifts = [Int](repeating: 0, count: period * period * 3)
        for (number, offset) in layout.offsets.enumerated() {
            let header = headers[order[number]]
            for py in 0..<period where modulo(py - offset.y, scale) == 0 {
                for px in 0..<period where modulo(px - offset.x, scale) == 0 {
                    let site = ((crop.y + modulo(py - offset.y, period) / scale) & 1) * 2
                        + ((crop.x + modulo(px - offset.x, period) / scale) & 1)
                    let at = (py * period + px) * 3 + min(2, Int(header.pattern[site]))
                    samples[at] += 1
                    lifts[at] += Int(black) - Int(header.black[site])
                }
            }
        }
        var halvings = [Int](repeating: 0, count: samples.count)
        for at in samples.indices {
            guard samples[at] > 0, samples[at] & (samples[at] - 1) == 0 else { throw Failure.unaligned }
            halvings[at] = samples[at].trailingZeroBitCount
        }

        var sums = [UInt16](repeating: 0, count: width * height * 3)
        try sums.withUnsafeMutableBufferPointer { out in
            let out = UncheckedSendable(out)
            for from in stride(from: 0, to: count, by: batch) {
                let these = Array(from..<min(count, from + batch))
                let read: [NikonRawFrame]
                if kept {
                    read = these.map { held[$0]! }
                } else {
                    read = try each(these.count) { try frame(order[these[$0]]) }
                }
                for (number, one) in zip(these, read) {
                    guard one.samples.count == first.width * first.height else { throw Failure.mixed }
                    let offset = layout.offsets[number], pattern = one.header.pattern
                    // The frame's photosites that fall in the picture.
                    let x0 = crop.x - floored(offset.x, scale)
                    let x1 = crop.x + floored(width - 1 - offset.x, scale)
                    let y0 = crop.y - floored(offset.y, scale)
                    let y1 = crop.y + floored(height - 1 - offset.y, scale)
                    one.samples.withUnsafeBufferPointer { raw in
                        let raw = UncheckedSendable(raw)
                        let rows = 64
                        DispatchQueue.concurrentPerform(iterations: (y1 - y0 + rows) / rows) { band in
                            for y in (y0 + band * rows)...min(y1, y0 + (band + 1) * rows - 1) {
                                let line = raw.value.baseAddress! + y * pitch
                                let to = out.value.baseAddress!
                                    + (scale * (y - crop.y) + offset.y) * width * 3
                                for side in 0..<2 {
                                    var x = x0 + ((x0 & 1) == side ? 0 : 1)
                                    var at = (scale * (x - crop.x) + offset.x) * 3
                                        + min(2, Int(pattern[(y & 1) * 2 + side]))
                                    while x <= x1 {
                                        to[at] &+= line[x]
                                        x += 2
                                        at += 6 * scale
                                    }
                                }
                            }
                        }
                    }
                    held[number] = nil
                }
                progress(0.45 + 0.45 * Double(these.last! + 1) / Double(count))
            }

            // Sums to means, on the picture's dark level.
            let rows = 64
            let table = (halvings, lifts)
            DispatchQueue.concurrentPerform(iterations: (height + rows - 1) / rows) { band in
                for y in (band * rows)..<min(height, (band + 1) * rows) {
                    let line = out.value.baseAddress! + y * width * 3
                    let places = (y % period) * period * 3
                    for phase in 0..<period {
                        let from = places + phase * 3
                        let shift = (table.0[from], table.0[from + 1], table.0[from + 2])
                        let lift = (table.1[from], table.1[from + 1], table.1[from + 2])
                        var at = phase * 3
                        let end = width * 3
                        while at < end {
                            line[at] = level((Int(line[at]) + lift.0) >> shift.0)
                            line[at + 1] = level((Int(line[at + 1]) + lift.1) >> shift.1)
                            line[at + 2] = level((Int(line[at + 2]) + lift.2) >> shift.2)
                            at += period * 3
                        }
                    }
                }
            }
        }
        progress(1)
        return Picture(width: width, height: height, samples: sums, black: black, white: white)
    }
}
