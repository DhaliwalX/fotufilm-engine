#if canImport(CoreImage) && canImport(ImageIO)
import ImageIO
import XCTest
@testable import FotufilmHost

/// How a photograph was taken, from its file to the descriptor the editor's histogram reads.
final class HostCaptureSummaryTests: XCTestCase {
    private func photograph(_ properties: [CFString: Any]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-capture-\(UUID().uuidString).jpg")
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, "public.jpeg" as CFString, 1, nil))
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
}
#endif
