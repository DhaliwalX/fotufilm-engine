#if canImport(CoreImage) && canImport(ImageIO)
import ImageIO
import XCTest
@testable import FotufilmHost

/// How a photograph was taken, from its file to the descriptor the editor's histogram reads.
final class HostCaptureSummaryTests: XCTestCase {
    private func photograph(_ properties: [CFString: Any], type: String = "public.jpeg") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-capture-\(UUID().uuidString).jpg")
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()),
                                   properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private let taken: [CFString: Any] = [
        kCGImagePropertyTIFFDictionary: [
            kCGImagePropertyTIFFMake: "Fotufilm", kCGImagePropertyTIFFModel: "Test One"],
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifLensModel: "35mm f/2", kCGImagePropertyExifFocalLength: 35,
            kCGImagePropertyExifFocalLenIn35mmFilm: 52, kCGImagePropertyExifFNumber: 2.8,
            kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifISOSpeedRatings: [400]],
    ]

    private func check(_ image: HostImage, file: StaticString = #filePath, line: UInt = #line) throws {
        let capture = try XCTUnwrap(image.descriptor["capture"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(capture["make"] as? String, "Fotufilm", file: file, line: line)
        XCTAssertEqual(capture["model"] as? String, "Test One", file: file, line: line)
        XCTAssertEqual(capture["lens"] as? String, "35mm f/2", file: file, line: line)
        for (key, value) in [("focalLength", 35), ("focalLength35", 52), ("fNumber", 2.8),
                             ("exposureTime", 0.004), ("iso", 400)] {
            XCTAssertEqual(try XCTUnwrap(capture[key] as? Double, key, file: file, line: line), value,
                           accuracy: value * 1e-4, key, file: file, line: line)
        }
    }

    func testAPhotographSaysHowItWasTaken() throws {
        let url = try photograph(taken)
        try check(CoreImageDecoder().decode(url))
        try check(CoreImageScanDecoder().decodeScan(url))
    }

    func testAFileWithoutRecordsSaysNothing() throws {
        let url = try photograph([:])
        XCTAssertNil(try CoreImageDecoder().decode(url).descriptor["capture"])
    }

    func testTheSpeedIsReadWhereTheRatingDoesNotSayIt() {
        func iso(_ exif: [CFString: Any]) -> Double? {
            HostCaptureSummary([kCGImagePropertyExifDictionary as String:
                Dictionary(uniqueKeysWithValues: exif.map { ($0.key as String, $0.value) })]).iso
        }
        XCTAssertEqual(iso([kCGImagePropertyExifISOSpeedRatings: [200],
                            kCGImagePropertyExifRecommendedExposureIndex: 100]), 200)
        XCTAssertEqual(iso([kCGImagePropertyExifRecommendedExposureIndex: 100]), 100)
        XCTAssertEqual(iso([kCGImagePropertyExifISOSpeed: 800]), 800)
        XCTAssertEqual(iso([kCGImagePropertyExifISOSpeedRatings: [65535],
                            kCGImagePropertyExifRecommendedExposureIndex: 102_400]), 102_400)
        XCTAssertNil(iso([:]))
    }

    /// What the library says of a photo that is not open, read by ImageIO and from Exif itself.
    func testTheLibraryReadsWhatAFileSays() throws {
        var properties = taken
        var exif = try XCTUnwrap(taken[kCGImagePropertyExifDictionary] as? [CFString: Any])
        exif[kCGImagePropertyExifDateTimeOriginal] = "2026:12:14 15:41:02"
        properties[kCGImagePropertyExifDictionary] = exif
        properties[kCGImagePropertyOrientation] = 6
        let url = try photograph(properties)
        for info in [try XCTUnwrap(HostPhotoInfo(imageIO: url)), try XCTUnwrap(HostPhotoInfo(exif: url))] {
            XCTAssertEqual([info.width, info.height], [24, 32])
            XCTAssertEqual(info.taken, "2026:12:14 15:41:02")
            let capture = try XCTUnwrap(info.descriptor["capture"] as? [String: Any])
            XCTAssertEqual(capture["model"] as? String, "Test One")
            XCTAssertEqual(capture["lens"] as? String, "35mm f/2")
            XCTAssertEqual(try XCTUnwrap(capture["fNumber"] as? Double), 2.8, accuracy: 1e-3)
            XCTAssertEqual(try XCTUnwrap(capture["exposureTime"] as? Double), 0.004, accuracy: 1e-5)
            XCTAssertEqual(capture["iso"] as? Double, 400)
        }
        let plain = try XCTUnwrap(HostPhotoInfo(imageIO: photograph([:]))).descriptor
        XCTAssertEqual(plain["width"] as? Int, 32)
        XCTAssertNil(plain["capture"])
        XCTAssertNil(plain["taken"])
    }

    /// What hosts without ImageIO read of the other kinds of file.
    func testOtherContainersSayWhatTheyHold() throws {
        for type in ["public.heic", "public.png"] {
            let info = try XCTUnwrap(HostPhotoInfo(exif: photograph(taken, type: type)), type)
            XCTAssertEqual([info.width, info.height], [32, 24], type)
            XCTAssertEqual(info.capture?.model, "Test One", type)
            XCTAssertEqual(info.capture?.lens, "35mm f/2", type)
            XCTAssertEqual(info.capture?.iso, 400, type)
        }
        let plain = try XCTUnwrap(HostPhotoInfo(exif: photograph([:])))
        XCTAssertEqual([plain.width, plain.height], [32, 24])
        XCTAssertNil(plain.descriptor["capture"])
    }

    func testACR3SaysHowItWasTaken() throws {
        func big(_ value: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8(value >> $0 & 255) } }
        func box(_ kind: String, _ bytes: [UInt8]) -> [UInt8] { big(bytes.count + 8) + kind.utf8 + bytes }
        /// Entries of (tag, type, count, value or bytes put after the directory).
        func record(_ entries: [(Int, Int, Int, [UInt8])]) -> [UInt8] {
            var directory = [UInt8(entries.count), 0], after: [UInt8] = []
            for (tag, type, count, value) in entries {
                directory += [UInt8(tag & 255), UInt8(tag >> 8), UInt8(type), 0, UInt8(count), 0, 0, 0]
                if value.count <= 4 {
                    directory += value + [UInt8](repeating: 0, count: 4 - value.count)
                } else {
                    directory += [UInt8(8 + 6 + 12 * entries.count + after.count), 0, 0, 0]
                    after += value
                }
            }
            return [0x49, 0x49, 42, 0, 8, 0, 0, 0] + directory + [0, 0, 0, 0] + after
        }
        let camera = record([(0x100, 3, 1, [0x70, 0x17]), (0x101, 3, 1, [0xA0, 0x0F]),
                             (0x10F, 2, 6, Array("Canon\0".utf8)), (0x110, 2, 8, Array("EOS One\0".utf8)),
                             (0x112, 3, 1, [6, 0])])
        let exif = record([(0x829D, 5, 1, [28, 0, 0, 0, 10, 0, 0, 0]), (0x8827, 3, 1, [200, 0])])
        let own = box("uuid", [UInt8](repeating: 7, count: 16) + box("CMT1", camera) + box("CMT2", exif))
        let file = box("ftyp", Array("crx ".utf8) + big(1) + Array("crx isom".utf8)) + box("moov", own)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).cr3")
        try Data(file).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let info = try XCTUnwrap(HostPhotoInfo(exif: url))
        XCTAssertEqual([info.width, info.height], [4000, 6000])
        XCTAssertEqual(info.capture, HostCaptureSummary(make: "Canon", model: "EOS One", fNumber: 2.8, iso: 200))
        // Cut anywhere, it is read as far as it goes.
        for length in stride(from: 0, to: file.count, by: 3) {
            try Data(file.prefix(length)).write(to: url)
            _ = HostPhotoInfo(exif: url)
        }
    }
}
#endif
