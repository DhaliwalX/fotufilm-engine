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
}
#endif
