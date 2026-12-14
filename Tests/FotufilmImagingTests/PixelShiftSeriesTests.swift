import XCTest
@testable import FotufilmImaging

/// Series of more than four frames, whose frames' places are found from the frames.
final class PixelShiftSeriesTests: XCTestCase {
    /// A subject finer than the sensor: red, green and blue at every half photosite, each a
    /// multiple of four so that a photosite, which covers two by two of them, reads a whole
    /// number.
    private struct Subject {
        let width: Int, height: Int
        private var values: [[Int]] = []

        init(width: Int, height: Int, seed: UInt64 = 11) {
            self.width = width
            self.height = height
            var state = seed
            func noise() -> [Double] {
                (0..<width * height).map { _ in
                    state = state &* 6364136223846793005 &+ 1442695040888963407
                    return Double(state >> 40 & 0xFFFF) / 65535
                }
            }
            func soft(_ plane: [Double]) -> [Double] {
                (0..<width * height).map { index in
                    var sum = 0.0
                    for dy in -2...2 {
                        for dx in -2...2 {
                            let x = min(max(index % width + dx, 0), width - 1)
                            let y = min(max(index / width + dy, 0), height - 1)
                            sum += plane[y * width + x]
                        }
                    }
                    return sum / 25
                }
            }
            let shape = soft(noise())
            for gain in [0.8, 1.0, 0.6] {
                let own = soft(noise())
                values.append((0..<width * height).map {
                    4 * Int(100 + 2500 * (shape[$0] - 0.25).clamped * gain + 300 * own[$0])
                })
            }
        }

        /// What a photosite whose corner is at a half photosite reads through a filter.
        func read(_ x: Int, _ y: Int, _ filter: Int) -> UInt16 {
            let plane = values[filter]
            return UInt16((plane[y * width + x] + plane[y * width + x + 1]
                + plane[(y + 1) * width + x] + plane[(y + 1) * width + x + 1]) / 4)
        }
    }

    private static let margin = 16
    private static let black: UInt16 = 1008

    /// The frames a camera would take of a subject with its sensor at `places`, half
    /// photosites from where it stood for the first. `raised` lifts a frame's values.
    private func series(of subject: Subject, width: Int, height: Int, places: [(x: Int, y: Int)],
                        inset: Int = 4, pattern: [UInt8] = [0, 1, 1, 2],
                        raised: [Int: Int] = [:], black: [Int: UInt16] = [:]) throws -> [NikonRawFrame] {
        try places.enumerated().map { number, place in
            var file = NikonRawFile(width: width + 2 * inset, height: height + 2 * inset)
            file.pattern = pattern
            file.black = [UInt16](repeating: black[number] ?? Self.black, count: 4)
            file.crop = .init(x: inset, y: inset, width: width, height: height)
            file.shift = .init(series: 5, frame: number + 1)
            file.samples = (0..<file.width * file.height).map { index in
                let x = index % file.width, y = index / file.width
                let filter = Int(pattern[(y & 1) * 2 + (x & 1)])
                return Self.black + UInt16(raised[number] ?? 0)
                    + subject.read(2 * (x - inset) + place.x + Self.margin,
                                   2 * (y - inset) + place.y + Self.margin, filter)
            }
            return try NikonRawFrame.read(file.data)
        }
    }

    private func subject(width: Int, height: Int) -> Subject {
        Subject(width: 2 * width + 2 * Self.margin + 8, height: 2 * height + 2 * Self.margin + 8)
    }

    /// Every place half a photosite apart through every filter, from a first frame that
    /// stood in the middle of them, in no order.
    private func sixteen(turned: Int = 0) -> [(x: Int, y: Int)] {
        var places: [(x: Int, y: Int)] = []
        for index in 0..<16 {
            let at = (index * 7 + turned) % 16
            places.append((at % 4 - 1, at / 4 - 1))
        }
        let first = places.firstIndex { $0 == (0, 0) }!
        places.swapAt(0, first)
        return places
    }

    private func expect(_ picture: PixelShiftMerge.Picture, shows subject: Subject, scale: Int,
                        from: (x: Int, y: Int) = (0, 0), raised: Int = 0,
                        file: StaticString = #filePath, line: UInt = #line) {
        var wrong = 0
        for y in 0..<picture.height {
            for x in 0..<picture.width {
                let at = (y * picture.width + x) * 3
                let step = 2 / scale
                for filter in 0..<3 {
                    let value = Int(Self.black) + raised
                        + Int(subject.read(step * x + 2 * from.x + Self.margin,
                                           step * y + 2 * from.y + Self.margin, filter))
                    if Int(picture.samples[at + filter]) != value { wrong += 1 }
                }
            }
        }
        XCTAssertEqual(wrong, 0, "samples that are not the subject's", file: file, line: line)
    }

    func testFramesArePlacedByWhatTheyShow() throws {
        let scene = subject(width: 96, height: 72)
        let places = sixteen()
        let frames = try series(of: scene, width: 96, height: 72, places: places)
        let first = try XCTUnwrap(PixelShiftMerge.detail(of: frames[0]))
        for (frame, place) in zip(frames, places) {
            let detail = try XCTUnwrap(PixelShiftMerge.detail(of: frame))
            XCTAssertEqual(PixelShiftMerge.place(of: detail, against: first),
                           .init(x: place.x, y: place.y))
        }
        // A frame of another picture is placed nowhere, or where no series has a frame.
        let other = try series(of: Subject(width: scene.width, height: scene.height, seed: 99),
                               width: 96, height: 72, places: [(0, 0)])
        let stray = PixelShiftMerge.place(of: try XCTUnwrap(PixelShiftMerge.detail(of: other[0])),
                                          against: first)
        var mixed = places.map { PixelShiftMerge.Place(x: $0.x, y: $0.y) }
        mixed[5] = stray ?? mixed[4]
        XCTAssertThrowsError(try PixelShiftMerge.lattice(of: mixed, white: 16383))
    }

    func testLatticeIsAWholeSeriesOrNone() throws {
        let four: [PixelShiftMerge.Place] = [.init(x: 0, y: 0), .init(x: 2, y: 0), .init(x: 2, y: 2),
                                             .init(x: 0, y: 2)]
        XCTAssertEqual(try PixelShiftMerge.lattice(of: four + four, white: 16383),
                       .init(scale: 1, offsets: (four + four).map { .init(x: $0.x / 2, y: $0.y / 2) }))
        let halves = sixteen().map { PixelShiftMerge.Place(x: $0.x, y: $0.y) }
        XCTAssertEqual(try PixelShiftMerge.lattice(of: halves, white: 16383).scale, 2)
        XCTAssertEqual(try PixelShiftMerge.lattice(of: halves + halves, white: 16383).scale, 2)
        // One place met twice and another not at all, and eight frames half a photosite apart.
        var twice = halves
        twice[3] = twice[4]
        for places in [twice, Array(halves.prefix(8)), four + [four[0], four[1], four[2], four[2]]] {
            XCTAssertThrowsError(try PixelShiftMerge.lattice(of: places, white: 16383)) { error in
                XCTAssertEqual(error as? PixelShiftMerge.Failure, .unaligned)
            }
        }
    }

    func testEightFramesAreFourTakenTwice() throws {
        let scene = subject(width: 96, height: 72)
        // The second four stand where the first did, some of them a whole pattern away.
        let places = [(0, 0), (2, 0), (2, 2), (0, 2), (2, -2), (0, 0), (-2, 0), (0, 2)]
        let frames = try series(of: scene, width: 96, height: 72, places: places)
        var picture = try PixelShiftMerge.merge(frames.reversed())
        XCTAssertEqual(picture.width, 96)
        XCTAssertEqual(picture.height, 72)
        expect(picture, shows: scene, scale: 1)
        // It is the picture its first four frames are, when the others say the same.
        XCTAssertEqual(picture.samples, try PixelShiftMerge.merge(Array(frames.prefix(4))).samples)

        // Each sample is the mean of the frames that read it, whatever each one's dark level.
        let raised = try series(of: scene, width: 96, height: 72, places: places,
                                raised: [4: 12, 5: 12, 6: 12, 7: 12])
        picture = try PixelShiftMerge.merge(raised)
        expect(picture, shows: scene, scale: 1, raised: 6)
        let dark = try series(of: scene, width: 96, height: 72, places: places,
                              raised: [4: 12, 5: 12, 6: 12, 7: 12],
                              black: [4: 1020, 5: 1020, 6: 1020, 7: 1020])
        picture = try PixelShiftMerge.merge(dark)
        XCTAssertEqual(picture.black, 1020)
        expect(picture, shows: scene, scale: 1, raised: 12)
    }

    func testSixteenFramesMakeAPictureTwiceAsWideAndHigh() throws {
        let scene = subject(width: 96, height: 72)
        for pattern: [UInt8] in [[0, 1, 1, 2], [1, 2, 0, 1]] {
            let frames = try series(of: scene, width: 96, height: 72, places: sixteen(),
                                    pattern: pattern)
            var stages: [Double] = []
            let picture = try PixelShiftMerge.merge(frames.map(\.header), progress: { stages.append($0) }) {
                frames[$0]
            }
            XCTAssertEqual(picture.width, 192)
            XCTAssertEqual(picture.height, 144)
            XCTAssertEqual(picture.white, 16383)
            expect(picture, shows: scene, scale: 2)
            XCTAssertEqual(stages, stages.sorted())
            XCTAssertEqual(stages.last, 1)
            XCTAssertGreaterThan(stages.count, 4)
        }
    }

    func testThirtyTwoFramesAreSixteenTakenTwice() throws {
        let scene = subject(width: 96, height: 72)
        let places = sixteen() + sixteen(turned: 5)
        let frames = try series(of: scene, width: 96, height: 72, places: places,
                                raised: Dictionary(uniqueKeysWithValues: (16..<32).map { ($0, 4) }))
        let picture = try PixelShiftMerge.merge(frames)
        XCTAssertEqual(picture.width, 192)
        expect(picture, shows: scene, scale: 2, raised: 2)
    }

    func testPictureLosesTheEdgeAFrameDidNotSee() throws {
        // The frames' picture area reaches their edge: a frame that stood to the right has
        // nothing of the left edge.
        let scene = subject(width: 96, height: 72)
        let frames = try series(of: scene, width: 96, height: 72, places: sixteen(), inset: 0)
        let picture = try PixelShiftMerge.merge(frames)
        XCTAssertEqual(picture.width, 2 * (96 - 2))
        XCTAssertEqual(picture.height, 2 * (72 - 2))
        expect(picture, shows: scene, scale: 2, from: (1, 1))
    }

    func testSeriesWhoseFramesDoNotLineUpIsRefused() throws {
        let scene = subject(width: 96, height: 72)
        var places = sixteen()
        places[9] = places[2]
        XCTAssertThrowsError(try PixelShiftMerge.merge(
            try series(of: scene, width: 96, height: 72, places: places))) { error in
            XCTAssertEqual(error as? PixelShiftMerge.Failure, .unaligned)
        }
        // A frame the film moved under.
        places = sixteen()
        places[6] = (9, 0)
        XCTAssertThrowsError(try PixelShiftMerge.merge(
            try series(of: scene, width: 96, height: 72, places: places))) { error in
            XCTAssertEqual(error as? PixelShiftMerge.Failure, .unaligned)
        }
        // Frames with nothing in them to place them by.
        var blank = try series(of: scene, width: 96, height: 72, places: sixteen())
        for index in blank.indices {
            blank[index].samples = [UInt16](repeating: 3000, count: blank[index].samples.count)
        }
        XCTAssertThrowsError(try PixelShiftMerge.merge(blank)) { error in
            XCTAssertEqual(error as? PixelShiftMerge.Failure, .unaligned)
        }
    }
}

private extension Double {
    var clamped: Double { Swift.min(Swift.max(self * 2, 0), 1) }
}

extension PixelShiftSeriesTests {
    /// A real series of four, which is not kept with the tests (`FOTUFILM_PIXEL_SHIFT_SERIES`
    /// names its frames, separated by colons): its frames are found where the camera is known
    /// to put them, and longer series made of it merge to the picture they should.
    /// Where the frames of a camera's own series stand, by the frames themselves: for a look at
    /// the order a camera takes a longer series in. `FOTUFILM_PIXEL_SHIFT_PLACES` names the
    /// frames, with colons between; they need not be a whole series.
    func testRealFramesSayWhereTheyStand() throws {
        guard let named = ProcessInfo.processInfo.environment["FOTUFILM_PIXEL_SHIFT_PLACES"] else {
            throw XCTSkip("Set FOTUFILM_PIXEL_SHIFT_PLACES to the frames of a series.")
        }
        var frames = try named.split(separator: ":").map {
            try NikonRawFrame.read(Data(contentsOf: URL(fileURLWithPath: String($0)), options: .mappedIfSafe))
        }
        frames.sort { ($0.header.shift?.frame ?? 0) < ($1.header.shift?.frame ?? 0) }
        let first = try XCTUnwrap(PixelShiftMerge.detail(of: XCTUnwrap(frames.first)))
        for frame in frames {
            let place = PixelShiftMerge.detail(of: frame).flatMap { PixelShiftMerge.place(of: $0, against: first) }
            print("frame", frame.header.shift?.frame ?? 0, "stands at",
                  place.map { "\($0.x),\($0.y) half photosites" } ?? "nowhere that can be told")
            XCTAssertNotNil(place)
        }
    }

    func testRealSeriesIsPlacedAndMergesAsALongerOne() throws {
        guard let named = ProcessInfo.processInfo.environment["FOTUFILM_PIXEL_SHIFT_SERIES"] else {
            throw XCTSkip("Set FOTUFILM_PIXEL_SHIFT_SERIES to four frames of a series.")
        }
        var frames = try named.split(separator: ":").map {
            try NikonRawFrame.read(Data(contentsOf: URL(fileURLWithPath: String($0)), options: .mappedIfSafe))
        }
        frames.sort { ($0.header.shift?.frame ?? 0) < ($1.header.shift?.frame ?? 0) }
        XCTAssertEqual(frames.count, 4)
        var began = Date()
        let first = try XCTUnwrap(PixelShiftMerge.detail(of: frames[0]))
        let places = frames.map { frame in
            PixelShiftMerge.detail(of: frame).flatMap { PixelShiftMerge.place(of: $0, against: first) }
        }
        print("placed in", Date().timeIntervalSince(began), "s:", places.map { $0.map { "\($0.x),\($0.y)" } ?? "nowhere" })
        XCTAssertEqual(places, PixelShiftMerge.shifts.map { .init(x: 2 * $0.x, y: 2 * $0.y) })

        let four = try PixelShiftMerge.merge(frames)
        // Eight: the four, taken twice.
        var eight = frames
        for frame in frames {
            var again = frame
            again.header.shift?.frame += 4
            eight.append(again)
        }
        began = Date()
        let twice = try PixelShiftMerge.merge(eight)
        print("8 frames merged in", Date().timeIntervalSince(began), "s")
        XCTAssertEqual(twice.width, four.width)
        XCTAssertEqual(twice.samples, four.samples)
        eight = []

        // Sixteen: each of the four again half a photosite to the right, down and both, as a
        // sensor would read the merged picture there.
        let header = frames[0].header
        let inset = (x: max(header.crop.x, 1), y: max(header.crop.y, 1))
        func frame(_ number: Int, at place: (x: Int, y: Int)) -> NikonRawFrame {
            var made = frames[0]
            made.header.shift?.frame = number
            made.header.black = [UInt16](repeating: four.black, count: 4)
            made.samples.withUnsafeMutableBufferPointer { samples in
                four.samples.withUnsafeBufferPointer { picture in
                    let samples = Sendable(samples), picture = Sendable(picture)
                    DispatchQueue.concurrentPerform(iterations: header.height) { y in
                        for x in 0..<header.width {
                            let filter = min(2, Int(header.pattern[(y & 1) * 2 + (x & 1)]))
                            func read(_ px: Int, _ py: Int) -> Int {
                                let px = min(max(px - inset.x, 0), four.width - 1)
                                let py = min(max(py - inset.y, 0), four.height - 1)
                                return Int(picture.value[(py * four.width + px) * 3 + filter])
                            }
                            let left = x + (place.x >> 1), top = y + (place.y >> 1)
                            let wide = place.x & 1, high = place.y & 1
                            let sum = read(left, top) + read(left + wide, top) + read(left, top + high)
                                + read(left + wide, top + high)
                            samples.value[y * header.width + x] = UInt16(sum / 4)
                        }
                    }
                }
            }
            return made
        }
        var sixteen: [NikonRawFrame] = []
        for (index, shift) in PixelShiftMerge.shifts.enumerated() {
            for (half, step) in [(0, 0), (1, 0), (1, 1), (0, 1)].enumerated() {
                sixteen.append(frame(index * 4 + half + 1, at: (2 * shift.x + step.0, 2 * shift.y + step.1)))
            }
        }
        var last: PixelShiftMerge.Picture?
        for count in [16, 32] {
            var series = sixteen
            if count == 32 {
                for frame in sixteen {
                    var again = frame
                    again.header.shift?.frame += 16
                    series.append(again)
                }
            }
            began = Date()
            var stages: [String] = []
            let large = try PixelShiftMerge.merge(series.map(\.header), progress: { done in
                stages.append(String(format: "%.2f at %.0f ms", done, Date().timeIntervalSince(began) * 1000))
            }) { series[$0] }
            print(count, "frames merged in", Date().timeIntervalSince(began), "s:", stages.joined(separator: ", "))
            XCTAssertEqual(large.width, 2 * (header.crop.x + header.crop.width - max(header.crop.x, 2)))
            // Where the sensor stood on whole photosites the picture is the four frames'.
            var wrong = 0, seen = 0
            let from = (x: max(header.crop.x, 2) - inset.x, y: max(header.crop.y, 2) - inset.y)
            for y in stride(from: 0, to: min(large.height / 2, four.height) - 2, by: 7) {
                for x in stride(from: 0, to: min(large.width / 2, four.width) - 2, by: 5) {
                    for filter in 0..<3 {
                        seen += 1
                        if large.samples[((2 * y) * large.width + 2 * x) * 3 + filter]
                            != four.samples[((y + from.y) * four.width + x + from.x) * 3 + filter] { wrong += 1 }
                    }
                }
            }
            print(count, "frames:", wrong, "of", seen, "samples differ from the four frames'")
            XCTAssertEqual(wrong, 0)
            last = large
        }

        // What a series of thirty-two costs besides: its frames read twice, a few at a time,
        // and a picture four times as large mixed and saved.
        let files = try named.split(separator: ":").map {
            try Data(contentsOf: URL(fileURLWithPath: String($0)), options: .mappedIfSafe)
        }
        began = Date()
        for _ in 0..<8 {
            DispatchQueue.concurrentPerform(iterations: PixelShiftMerge.batch) { index in
                _ = try? NikonRawFrame.read(files[index % files.count])
            }
        }
        print("32 frames read twice in", Date().timeIntervalSince(began), "s")
        #if canImport(CoreImage)
        if var picture = last {
            last = nil
            // Its colours are matched as the four frames' are, and come out the same.
            let decoded = try XCTUnwrap(PixelShiftMerge.decoded(files[0], identifierHint: "com.nikon.raw-image"))
            began = Date()
            let matrix = try XCTUnwrap(PixelShiftMerge.colour(of: picture, decoded: decoded))
            print("colours matched in", Date().timeIntervalSince(began), "s")
            let small = try XCTUnwrap(PixelShiftMerge.colour(of: four, decoded: decoded))
            let most = small.map { $0.max() }.max() ?? 1
            for (large, row) in zip(matrix, small) {
                for channel in 0..<3 {
                    XCTAssertEqual(large[channel], row[channel], accuracy: 0.02 * most)
                }
            }
            began = Date()
            PixelShiftMerge.render(&picture.samples, width: picture.width, black: picture.black,
                                   matrix: matrix)
            print("mixed in", Date().timeIntervalSince(began), "s")
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("fotufilm-series-\(UUID().uuidString).tif")
            defer { try? FileManager.default.removeItem(at: url) }
            began = Date()
            try PixelShiftMerge.write(picture.samples, width: picture.width, height: picture.height,
                                      to: url, describedBy: files[0],
                                      identifierHint: "com.nikon.raw-image",
                                      orientation: header.orientation)
            print("saved in", Date().timeIntervalSince(began), "s,",
                  try FileManager.default.attributesOfItem(atPath: url.path)[.size] ?? 0, "bytes")
            if let keep = ProcessInfo.processInfo.environment["FOTUFILM_PIXEL_SHIFT_KEEP_LARGE"] {
                try? FileManager.default.removeItem(atPath: keep)
                try FileManager.default.copyItem(atPath: url.path, toPath: keep)
            }
        }
        #endif
    }

    private struct Sendable<Value>: @unchecked Swift.Sendable {
        var value: Value
        init(_ value: Value) { self.value = value }
    }
}
