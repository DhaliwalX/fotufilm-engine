import XCTest
@testable import FotufilmImaging
#if canImport(CoreImage)
import CoreImage
import ImageIO
#endif

final class PixelShiftMergeTests: XCTestCase {
    /// Values a sensor could have read, some of them at its ends.
    private func mosaic(width: Int, height: Int, bits: Int, seed: UInt64 = 7) -> [UInt16] {
        var state = seed
        let most = (1 << bits) - 1
        return (0..<width * height).map { index in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let noise = Int(state >> 40) % 300
            switch index % 37 {
            case 0: return 0
            case 1: return UInt16(most)
            default: return UInt16(min(most, 1008 + (index * 13) % 6000 + noise))
            }
        }
    }

    // MARK: - Reading a frame

    func testLosslessFrameIsReadSampleForSample() throws {
        for bits in [14, 12] {
            var file = NikonRawFile(width: 22, height: 14, bits: bits)
            file.samples = mosaic(width: 22, height: 14, bits: bits)
            file.crop = .init(x: 2, y: 2, width: 18, height: 10)
            file.orientation = 8
            let frame = try NikonRawFrame.read(file.data)
            XCTAssertEqual(frame.samples, file.samples, "\(bits) bits")
            XCTAssertEqual(frame.header.width, 22)
            XCTAssertEqual(frame.header.height, 14)
            XCTAssertEqual(frame.header.bitsPerSample, bits)
            XCTAssertEqual(frame.header.black, [1008, 1008, 1008, 1008].map { UInt16($0) })
            XCTAssertEqual(frame.header.crop, .init(x: 2, y: 2, width: 18, height: 10))
            XCTAssertEqual(frame.header.orientation, 8)
            XCTAssertEqual(frame.header.model, "NIKON Z 0")
            XCTAssertNil(frame.header.shift)
        }
    }

    func testOddWidthIsRead() throws {
        var file = NikonRawFile(width: 9, height: 5)
        file.samples = mosaic(width: 9, height: 5, bits: 14)
        XCTAssertEqual(try NikonRawFrame.read(file.data).samples, file.samples)
    }

    func testFrameSaysItsPlaceInASeries() throws {
        var file = NikonRawFile()
        file.samples = mosaic(width: 16, height: 12, bits: 14)
        file.shift = .init(series: 0x0322_9FC2, frame: 3)
        XCTAssertEqual(try NikonRawFrame.header(of: file.data).shift,
                       .init(series: 0x0322_9FC2, frame: 3))
    }

    func testHighEfficiencyIsRefusedByName() {
        var file = NikonRawFile()
        file.samples = mosaic(width: 16, height: 12, bits: 14)
        file.saved = 13
        XCTAssertThrowsError(try NikonRawFrame.read(file.data)) { error in
            XCTAssertEqual(error as? NikonRawFrame.Failure, .compression("High Efficiency"))
            XCTAssertTrue(error.localizedDescription.contains("Lossless"))
        }
    }

    func testFileCutShortIsDamaged() {
        var file = NikonRawFile(width: 64, height: 48)
        file.samples = mosaic(width: 64, height: 48, bits: 14)
        file.kept = 0.5
        XCTAssertThrowsError(try NikonRawFrame.read(file.data)) { error in
            XCTAssertEqual(error as? NikonRawFrame.Failure, .damaged)
        }
        let whole = { file.kept = 1; return file.data }()
        XCTAssertThrowsError(try NikonRawFrame.read(whole.prefix(whole.count - 200)))
    }

    func testAnotherMakersFileIsNotRead() {
        var file = NikonRawFile()
        file.samples = mosaic(width: 16, height: 12, bits: 14)
        file.make = "SONY"
        XCTAssertThrowsError(try NikonRawFrame.read(file.data)) { error in
            XCTAssertEqual(error as? NikonRawFrame.Failure, .notNikonRaw)
        }
        XCTAssertThrowsError(try NikonRawFrame.read(Data([1, 2, 3]))) { error in
            XCTAssertEqual(error as? NikonRawFrame.Failure, .notNikonRaw)
        }
        XCTAssertThrowsError(try NikonRawFrame.read(Data(repeating: 0x49, count: 4000)))
    }

    // MARK: - Merging a series

    private struct Scene {
        var width: Int, height: Int
        func colour(_ x: Int, _ y: Int) -> [UInt16] {
            [UInt16(1100 + (x * 37 + y * 11) % 9000), UInt16(1200 + (x * 5 + y * 53) % 11000),
             UInt16(1050 + (x * 17 + y * 29) % 7000)]
        }
    }

    /// The four frames a camera would take of `scene`, which fills the frames' picture area.
    private func series(of scene: Scene, inset: (x: Int, y: Int) = (2, 2),
                        pattern: [UInt8] = [0, 1, 1, 2], id: UInt32 = 77,
                        black: [UInt16] = [1008, 1008, 1008, 1008]) throws -> [NikonRawFrame] {
        let width = scene.width + 2 * inset.x, height = scene.height + 2 * inset.y
        return try PixelShiftMerge.shifts.enumerated().map { number, shift in
            var file = NikonRawFile(width: width, height: height)
            file.pattern = pattern
            file.black = black
            file.crop = .init(x: inset.x, y: inset.y, width: scene.width, height: scene.height)
            file.shift = .init(series: id, frame: number + 1)
            file.samples = (0..<width * height).map { index in
                // The photosite sees the point of the scene the sensor's shift brought to it.
                let x = index % width + shift.x - inset.x, y = index / width + shift.y - inset.y
                guard x >= 0, y >= 0, x < scene.width, y < scene.height else { return 1008 }
                let filter = Int(pattern[(index / width & 1) * 2 + (index % width & 1)])
                return scene.colour(x, y)[filter]
            }
            return try NikonRawFrame.read(file.data)
        }
    }

    func testFourFramesMergeToEveryColourAtEveryPixel() throws {
        let scene = Scene(width: 20, height: 14)
        let picture = try PixelShiftMerge.merge(try series(of: scene))
        XCTAssertEqual(picture.width, 20)
        XCTAssertEqual(picture.height, 14)
        XCTAssertEqual(picture.black, 1008)
        XCTAssertEqual(picture.white, 16383)
        for y in 0..<14 {
            for x in 0..<20 {
                let at = (y * 20 + x) * 3
                XCTAssertEqual(Array(picture.samples[at..<(at + 3)]), scene.colour(x, y), "\(x),\(y)")
            }
        }
    }

    func testFramesMergeInAnyOrderAndFromAnyPattern() throws {
        let scene = Scene(width: 12, height: 10)
        let ordered = try PixelShiftMerge.merge(try series(of: scene))
        var frames = try series(of: scene)
        frames = [frames[2], frames[0], frames[3], frames[1]]
        XCTAssertEqual(try PixelShiftMerge.merge(frames).samples, ordered.samples)
        for pattern: [UInt8] in [[1, 0, 2, 1], [2, 1, 1, 0], [1, 2, 0, 1]] {
            XCTAssertEqual(try PixelShiftMerge.merge(try series(of: scene, pattern: pattern)).samples,
                           ordered.samples, "\(pattern)")
        }
        // A picture area that begins on an odd photosite reads the other filters first.
        XCTAssertEqual(try PixelShiftMerge.merge(try series(of: scene, inset: (3, 1))).samples,
                       ordered.samples)
    }

    func testFramesOfUnlikeDarkLevelsMergeOnOne() throws {
        let scene = Scene(width: 8, height: 6)
        let picture = try PixelShiftMerge.merge(
            try series(of: scene, black: [1000, 1008, 1008, 1016]))
        // Red's dark level is 8 under the picture's and blue's the picture's own.
        XCTAssertEqual(picture.black, 1016)
        XCTAssertEqual(picture.samples[0], scene.colour(0, 0)[0] + 16)
        XCTAssertEqual(picture.samples[1], scene.colour(0, 0)[1] + 8)
        XCTAssertEqual(picture.samples[2], scene.colour(0, 0)[2])
    }

    func testWhatIsNotOneWholeSeriesIsRefused() throws {
        let scene = Scene(width: 8, height: 6)
        let frames = try series(of: scene)
        XCTAssertThrowsError(try PixelShiftMerge.merge(Array(frames.prefix(3)))) { error in
            XCTAssertEqual(error as? PixelShiftMerge.Failure, .incomplete(have: 3, of: 4))
        }
        let other = try series(of: scene, id: 78)
        XCTAssertThrowsError(try PixelShiftMerge.merge(Array(frames.prefix(3)) + [other[3]])) { error in
            XCTAssertEqual(error as? PixelShiftMerge.Failure, .mixed)
        }
        XCTAssertThrowsError(try PixelShiftMerge.merge(frames + [frames[0]])) { error in
            XCTAssertEqual(error as? PixelShiftMerge.Failure, .mixed)
        }
        var plain = frames
        plain[1].header.shift = nil
        XCTAssertThrowsError(try PixelShiftMerge.series(plain.map(\.header),
                                                        names: ["a", "b", "c", "d"])) { error in
            XCTAssertEqual(error as? PixelShiftMerge.Failure, .notASeries("b"))
        }
        // A frame numbered past four is of a longer series, the rest of which is not here.
        var long = frames
        long[3].header.shift?.frame = 7
        XCTAssertThrowsError(try PixelShiftMerge.merge(long)) { error in
            XCTAssertEqual(error as? PixelShiftMerge.Failure, .incomplete(have: 4, of: 8))
            XCTAssertTrue(error.localizedDescription.contains("4 of its 8"))
        }
        long[3].header.shift?.frame = 40
        XCTAssertThrowsError(try PixelShiftMerge.merge(long)) { error in
            XCTAssertEqual(error as? PixelShiftMerge.Failure, .frames(40))
            XCTAssertTrue(error.localizedDescription.contains("32"))
        }
    }

    // MARK: - Colour

    func testMatrixIsFoundFromCells() throws {
        let mix: [SIMD3<Double>] = [SIMD3(1.9, 0.2, -0.3), SIMD3(-0.1, 1.6, -0.6),
                                    SIMD3(0, -0.2, 1.8)]
        var camera: [SIMD3<Double>] = [], rendered: [SIMD3<Double>] = []
        for index in 0..<200 {
            let cell = SIMD3(Double(300 + index * 37 % 5000), Double(500 + index * 91 % 7000),
                             Double(200 + index * 53 % 3000))
            camera.append(cell)
            rendered.append(SIMD3((mix[0] * cell).sum(), (mix[1] * cell).sum(), (mix[2] * cell).sum()))
        }
        let found = try XCTUnwrap(PixelShiftMerge.matrix(camera: camera, rendered: rendered))
        for row in 0..<3 {
            for column in 0..<3 {
                XCTAssertEqual(found[row][column], mix[row][column], accuracy: 2e-3)
            }
        }
    }

    func testCellsOfOneColourStillGiveThatColour() throws {
        let camera = [SIMD3<Double>](repeating: SIMD3(4000, 2500, 900), count: 64)
        let rendered = [SIMD3<Double>](repeating: SIMD3(0.5, 0.3, 0.1), count: 64)
        let found = try XCTUnwrap(PixelShiftMerge.matrix(camera: camera, rendered: rendered))
        for row in 0..<3 {
            XCTAssertEqual((found[row] * camera[0]).sum(), rendered[0][row], accuracy: 1e-4)
            XCTAssertTrue(found[row].x.isFinite && found[row].y.isFinite && found[row].z.isFinite)
        }
        XCTAssertNil(PixelShiftMerge.matrix(camera: Array(camera.prefix(3)),
                                            rendered: Array(rendered.prefix(3))))
    }

    func testPictureIsMixedAboveBlackAndKeptInRange() {
        let picture = PixelShiftMerge.Picture(
            width: 2, height: 1, samples: [1008 + 1000, 1008 + 2000, 1008 + 3000, 16383, 1008, 900],
            black: 1008, white: 16383)
        let mixed = PixelShiftMerge.rendered(picture, matrix: [
            SIMD3(1e-4, 0, 0), SIMD3(0, 1e-4, 1e-4), SIMD3(-1e-4, 0, 1e-4),
        ])
        XCTAssertEqual(Double(mixed[0]), 6553.5, accuracy: 1, "0.1 of the whole range")
        XCTAssertEqual(Double(mixed[1]), 32767.5, accuracy: 1, "0.5")
        XCTAssertEqual(Double(mixed[2]), 13107, accuracy: 1, "0.2")
        XCTAssertEqual(mixed[3], 65535, "more than the range holds stays at its top")
        XCTAssertEqual(mixed[5], 0, "and less at its bottom")
    }

    func testCellsAreMeansAboveBlack() {
        var samples: [UInt16] = []
        for y in 0..<4 { for x in 0..<4 { samples += [UInt16(1000 + x), UInt16(2000 + y), 16000] } }
        let picture = PixelShiftMerge.Picture(width: 4, height: 4, samples: samples, black: 1000,
                                              white: 16383)
        let (means, clipped) = PixelShiftMerge.cells(of: picture, columns: 2, rows: 2)
        XCTAssertEqual(means[0], SIMD3(0.5, 1000.5, 15000))
        XCTAssertEqual(means[3], SIMD3(2.5, 1002.5, 15000))
        XCTAssertEqual(clipped, [true, true, true, true])
    }

    #if canImport(CoreImage)
    // MARK: - The saved picture

    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("pixel-shift-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testSavedPictureIsA16BitTIFFThatSaysItsColourAndIsNotWrittenOver() throws {
        let url = try scratch().appendingPathComponent("Roll 001.tif")
        var pixels: [UInt16] = []
        for index in 0..<(8 * 6) { pixels += [UInt16(index * 1000), 30000, UInt16(65535 - index * 900)] }
        try PixelShiftMerge.write(pixels, width: 8, height: 6, to: url, make: "NIKON CORPORATION",
                                  model: "NIKON Z 0", orientation: 6)

        let data = try Data(contentsOf: url)
        XCTAssertTrue(NegativeScanImport.statesEncoding(data))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 8)
        XCTAssertEqual(image.height, 6)
        XCTAssertEqual(image.bitsPerComponent, 16)
        let properties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int, 6)
        // The camera is named, as the library and the editor show it.
        XCTAssertEqual(RawDecode.cameraIdentity(data: data)?.model, "NIKON Z 0")
        XCTAssertFalse(RawDecode.isRaw(data: data, identifierHint: "public.tiff"))

        // Read as a scan, it is the values that were saved, turned as the file says.
        let scan = try NegativeScanImport.decode(data: data, identifierHint: "public.tiff")
        XCTAssertEqual(scan.extent.size, CGSize(width: 6, height: 8))
        var rgba = [Float](repeating: 0, count: 6 * 8 * 4)
        CIContext(options: [.workingColorSpace: NegativeScanImport.linearSpace])
            .render(scan, toBitmap: &rgba, rowBytes: 6 * 16,
                    bounds: CGRect(x: 0, y: 0, width: 6, height: 8), format: .RGBAf,
                    colorSpace: NegativeScanImport.filmSpace)
        // The file's first pixel, its top left, is the turned picture's top right.
        XCTAssertEqual(rgba[5 * 4], 0, accuracy: 2e-3)
        XCTAssertEqual(rgba[5 * 4 + 1], 30000 / 65535, accuracy: 2e-3)
        XCTAssertEqual(rgba[5 * 4 + 2], 1, accuracy: 2e-3)

        XCTAssertThrowsError(try PixelShiftMerge.write(pixels, width: 8, height: 6, to: url)) { error in
            XCTAssertEqual(error as? PixelShiftMerge.SaveFailure, .write("Roll 001.tif"))
        }
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path),
                       ["Roll 001.tif"])
    }

    /// A real series, which is not kept with the tests: `FOTUFILM_PIXEL_SHIFT_SERIES` names its
    /// four frames, separated by colons. Merged, the picture has the colours its first frame
    /// decodes to as a scan.
    func testRealSeriesMergesToTheColoursItsFramesDecodeTo() throws {
        guard let named = ProcessInfo.processInfo.environment["FOTUFILM_PIXEL_SHIFT_SERIES"] else {
            throw XCTSkip("Set FOTUFILM_PIXEL_SHIFT_SERIES to four frames of a series.")
        }
        let files = named.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        let url = try scratch().appendingPathComponent("merged.tif")
        var began = Date()
        for round in 0..<3 {
            try? FileManager.default.removeItem(at: url)
            began = Date()
            var stages: [String] = []
            try PixelShiftMerge.save(series: files, to: url) { done in
                stages.append(String(format: "%.2f at %.0f ms", done, Date().timeIntervalSince(began) * 1000))
            }
            print("round", round, stages.joined(separator: ", "))
        }
        print("merged and saved in", Date().timeIntervalSince(began), "s,",
              try FileManager.default.attributesOfItem(atPath: url.path)[.size] ?? 0, "bytes")
        if let keep = ProcessInfo.processInfo.environment["FOTUFILM_PIXEL_SHIFT_KEEP"] {
            try? FileManager.default.removeItem(atPath: keep)
            try FileManager.default.copyItem(atPath: url.path, toPath: keep)
        }

        func cells(_ data: Data, hint: String) throws -> [SIMD3<Float>] {
            let scan = try NegativeScanImport.decode(data: data, identifierHint: hint)
            let edge = 48.0
            let scale = edge / Double(max(scan.extent.width, scan.extent.height))
            let small = scan.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let width = Int(small.extent.width), height = Int(small.extent.height)
            var rgba = [Float](repeating: 0, count: width * height * 4)
            CIContext(options: [.workingColorSpace: NegativeScanImport.linearSpace])
                .render(small, toBitmap: &rgba, rowBytes: width * 16,
                        bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBAf,
                        colorSpace: NegativeScanImport.filmSpace)
            return (0..<width * height).map { SIMD3(rgba[4 * $0], rgba[4 * $0 + 1], rgba[4 * $0 + 2]) }
        }
        let first = try files.first { try NikonRawFrame.header(of: Data(contentsOf: $0)).shift?.frame == 1 }
        let frame = try cells(Data(contentsOf: try XCTUnwrap(first)), hint: "com.nikon.raw-image")
        let merged = try cells(Data(contentsOf: url), hint: "public.tiff")
        XCTAssertEqual(frame.count, merged.count)
        var off: [Float] = []
        for (one, other) in zip(frame, merged) where one.min() > 0.02 && one.max() < 0.9 {
            off.append(((one - other) / one).magnitude.max())
        }
        off.sort()
        print("cells", off.count, "median off", off[off.count / 2], "95th", off[off.count * 95 / 100])
        XCTAssertGreaterThan(off.count, 100)
        XCTAssertLessThan(off[off.count / 2], 0.03)
        XCTAssertLessThan(off[off.count * 95 / 100], 0.10)
    }
    #endif
}

private extension SIMD3 where Scalar == Float {
    var magnitude: SIMD3<Float> { SIMD3(abs(x), abs(y), abs(z)) }
}
