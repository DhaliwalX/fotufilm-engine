import XCTest
#if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
import ImageIO
import UniformTypeIdentifiers
@testable import FotufilmHost

/// Photographs opened together wait in the strip as thumbnails; only the one chosen is decoded.
final class HostThumbnailTests: XCTestCase {
    func testThumbnailIsUprightAndBounded() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-thumbnail-\(UUID().uuidString).jpg")
        // A 600 × 300 ramp, dark to light across, that the file says to turn a quarter clockwise.
        try writeRamp(to: url, width: 600, height: 300, orientation: 6)
        defer { try? FileManager.default.removeItem(at: url) }

        let thumbnail = try ImageIOThumbnailer().thumbnail(url, maxEdge: 256)
        XCTAssertEqual([thumbnail.width, thumbnail.height], [128, 256])
        XCTAssertEqual(thumbnail.pixels.count, 128 * 256 * 4)
        // Upright, the ramp runs dark to light down the picture.
        let top = thumbnail.pixels[(2 * 128 + 64) * 4]
        let bottom = thumbnail.pixels[(253 * 128 + 64) * 4]
        XCTAssertLessThan(top, 40)
        XCTAssertGreaterThan(bottom, 215)
        XCTAssertEqual(thumbnail.pixels[3], 255)
    }

    func testUnreadableFileThrows() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-thumbnail-\(UUID().uuidString).jpg")
        FileManager.default.createFile(atPath: url.path, contents: Data("not a photo".utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try ImageIOThumbnailer().thumbnail(url, maxEdge: 256))
    }

    /// A camera RAW's own small picture, turned as the file says and without the bars that fill
    /// Exif's 4:3, stands for one that small; nothing larger in the file is read.
    func testSmallThumbnailIsTheCamerasOwn() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-thumbnail-\(UUID().uuidString).nef")
        try raw(thumbnail: barred(squeezed: false), orientation: 6).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let small = try XCTUnwrap(CameraThumbnail(url))
        XCTAssertEqual(small.orientation, 6)
        XCTAssertEqual(small.colours, .sRGB)
        XCTAssertEqual(try XCTUnwrap(small.shape), 4000.0 / 6000, accuracy: 0.001)
        let thumbnail = try ImageIOThumbnailer().thumbnail(url, maxEdge: 160)
        XCTAssertEqual(Double(thumbnail.width) / Double(thumbnail.height), 4000.0 / 6000, accuracy: 0.012)
        for i in stride(from: 0, to: thumbnail.pixels.count, by: 4) {
            XCTAssertGreaterThan(thumbnail.pixels[i], 100, "a bar is left at \(i / 4)")
        }
    }

    /// One of another shape than its photograph with no bars to take off is not shown.
    func testSqueezedSmallPictureIsLeftOut() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-thumbnail-\(UUID().uuidString).nef")
        try raw(thumbnail: barred(squeezed: true), orientation: 1).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let small = try XCTUnwrap(CameraThumbnail(url))
        XCTAssertNil(ThumbnailPixels.withoutBars(
            ([UInt8](repeating: 200, count: 160 * 120 * 4), 160, 120), shape: small.shape))
        XCTAssertNil(CameraThumbnail(url.deletingLastPathComponent()))
    }

    /// What took long to draw is drawn once, until its file changes; what did not is not kept.
    func testSlowThumbnailsAreKept() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-thumbnails-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cache = ThumbnailCache(directory: folder.appendingPathComponent("kept", isDirectory: true))
        let file = folder.appendingPathComponent("scan.tif")
        try Data("a scan".utf8).write(to: file)
        var draws = 0
        func ask(_ value: UInt8, slowly: Bool = true, maxEdge: Int = 128) throws -> [UInt8] {
            try cache.picture(of: file, maxEdge: maxEdge) {
                draws += 1
                if slowly { Thread.sleep(forTimeInterval: 0.03) }
                return ([UInt8](repeating: value, count: 2 * 3 * 4), 2, 3)
            }.pixels
        }
        XCTAssertEqual(try ask(1, slowly: false).first, 1)
        XCTAssertEqual(try ask(2).first, 2)
        XCTAssertEqual(try ask(3).first, 2)
        XCTAssertEqual(draws, 2)
        XCTAssertEqual(cache.kept(of: file, maxEdge: 128)?.pixels.first, 2)
        XCTAssertNil(cache.kept(of: file, maxEdge: 96))
        XCTAssertNil(cache.kept(of: file, maxEdge: 640))
        XCTAssertEqual(try ask(4, maxEdge: 640).first, 4)
        try Data("a longer scan".utf8).write(to: file)
        XCTAssertEqual(try ask(5).first, 5)
        cache.trim(to: 0)
        XCTAssertEqual(try ask(6).first, 6)
    }

    /// A file here is read as it always was; only one a cloud disk has yet to download is left alone.
    func testAFileHereIsWithinReach() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-reach-\(UUID().uuidString).jpg")
        try writeRamp(to: url, width: 600, height: 300, orientation: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertFalse(HostFileReach.isAway(url))
        XCTAssertFalse(HostFileReach.isOnNetwork(url))
    }

    /// The system's picture, which stands for a file that is not downloaded, within the size asked.
    func testTheSystemsPictureIsBounded() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-system-\(UUID().uuidString).jpg")
        try writeRamp(to: url, width: 600, height: 300, orientation: 6)
        defer { try? FileManager.default.removeItem(at: url) }
        let picture: ThumbnailPixels.Picture
        do {
            picture = try ImageIOThumbnailer().thumbnail(ofAway: url, maxEdge: 160)
        } catch {
            throw XCTSkip("The system draws no thumbnails here: \(error)")
        }
        XCTAssertLessThanOrEqual(max(picture.width, picture.height), 160)
        XCTAssertGreaterThan(picture.height, picture.width)
        XCTAssertEqual(picture.pixels.count, picture.width * picture.height * 4)
    }

    /// Larger ones are kept packed, and come back the size and very nearly the colours they were.
    func testSlowLargeThumbnailsAreKeptPacked() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-thumbnails-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cache = ThumbnailCache(directory: folder.appendingPathComponent("kept", isDirectory: true))
        let file = folder.appendingPathComponent("raw.nef")
        try Data("a photo".utf8).write(to: file)
        var draws = 0
        func ask() throws -> ThumbnailPixels.Picture {
            try cache.picture(of: file, maxEdge: 480, packing: ImageIOThumbnailer()) {
                draws += 1
                Thread.sleep(forTimeInterval: 0.03)
                let pixel: [UInt8] = [200, 90, 40, 255]
                return ((0..<(480 * 320)).flatMap { _ in pixel }, 480, 320)
            }
        }
        let first = try ask(), again = try ask()
        XCTAssertEqual(draws, 1)
        XCTAssertEqual([again.width, again.height, again.pixels.count], [480, 320, first.pixels.count])
        for c in 0..<4 { XCTAssertEqual(Int(again.pixels[4000 + c]), Int(first.pixels[4000 + c]), accuracy: 3) }
        let kept = try FileManager.default.contentsOfDirectory(
            at: folder.appendingPathComponent("kept"), includingPropertiesForKeys: [.fileSizeKey])
        XCTAssertLessThan(try XCTUnwrap(kept.first?.resourceValues(forKeys: [.fileSizeKey]).fileSize), 60_000)
    }

    /// 160 × 120 of light grey, between black bars unless `squeezed`.
    private func barred(squeezed: Bool) throws -> Data {
        var bytes = [UInt8](repeating: 200, count: 160 * 120 * 4)
        if !squeezed {
            for y in 0..<120 where y < 7 || y >= 113 {
                for x in 0..<160 { for c in 0..<3 { bytes[(y * 160 + x) * 4 + c] = 0 } }
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: 160, height: 120, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 640,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// A TIFF record laid out as a camera RAW's: the sensor picture's size a directory below the
    /// first, and the small picture in the next.
    private func raw(thumbnail: Data, orientation: UInt32) -> Data {
        var data = Data("II".utf8)
        func short(_ v: UInt32) { data.append(contentsOf: [UInt8(v & 255), UInt8(v >> 8 & 255)]) }
        func long(_ v: UInt32) { short(v & 0xFFFF); short(v >> 16) }
        func directory(_ entries: [(tag: UInt32, value: UInt32)], next: UInt32) {
            short(UInt32(entries.count))
            for entry in entries { short(entry.tag); short(4); long(1); long(entry.value) }
            long(next)
        }
        // Each directory of two is 30 bytes.
        short(42); long(8)
        directory([(0x0112, orientation), (0x014A, 38)], next: 68)
        directory([(0x0100, 6000), (0x0101, 4000)], next: 0)
        directory([(0x0201, 98), (0x0202, UInt32(thumbnail.count))], next: 0)
        data.append(thumbnail)
        return data
    }

    private func writeRamp(to url: URL, width: Int, height: Int, orientation: Int) throws {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let v = UInt8(x * 255 / (width - 1))
                let i = (y * width + x) * 4
                bytes[i] = v; bytes[i + 1] = v; bytes[i + 2] = v
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image,
                                   [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
}
#endif
