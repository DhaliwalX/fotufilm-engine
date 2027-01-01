#if os(macOS)
import CoreImage
import ImageIO
@testable import FotufilmImaging
import XCTest

/// A color TIFF read in one pass, against Core Image's own reading of the file.
final class WholeTIFFTests: XCTestCase {
    private let width = 640, height = 410

    private func file(_ space: CFString, bits: Int, alpha: CGImageAlphaInfo, type: String = "public.tiff",
                      orientation: Int = 1) throws -> URL {
        let gray = CGColorSpace(name: space)!.model == .monochrome
        let channels = gray ? 1 : 4, bytes = bits / 8
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: bits,
            bytesPerRow: width * channels * bytes, space: CGColorSpace(name: space)!,
            bitmapInfo: alpha.rawValue | (bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0)))
        let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        for i in 0..<(width * height * channels * bytes) { data[i] = UInt8(truncatingIfNeeded: i * 31 + i / 977) }
        if alpha == .premultipliedLast {
            // Opaque at the right, half clear at the left.
            for y in 0..<height { for x in 0..<width {
                let p = (y * width + x) * 4, a = x < width / 2 ? 128 : 255
                for c in 0..<3 { data[p + c] = UInt8(Int(data[p + c]) * a / 255) }
                data[p + 3] = UInt8(a)
            } }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).tif")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func samples(_ image: CIImage) -> [Float] {
        let context = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        var out = [Float](repeating: 0, count: width * height * 4)
        out.withUnsafeMutableBytes {
            context.render(image, toBitmap: $0.baseAddress!, rowBytes: width * 16, bounds: image.extent,
                           format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!)
        }
        return out
    }

    func testReadsWhatCoreImageReads() throws {
        for (space, bits, alpha) in [
            (CGColorSpace.sRGB, 8, CGImageAlphaInfo.noneSkipLast), (CGColorSpace.sRGB, 8, .premultipliedLast),
            (CGColorSpace.adobeRGB1998, 16, .noneSkipLast), (CGColorSpace.displayP3, 16, .noneSkipLast),
            (CGColorSpace.itur_2100_PQ, 16, .noneSkipLast), (CGColorSpace.itur_2100_HLG, 16, .noneSkipLast),
        ] {
            let url = try file(space, bits: bits, alpha: alpha)
            let whole = try XCTUnwrap(SceneImage.readWhole(tiff: url), "\(space)")
            let system = try XCTUnwrap(CIImage(contentsOf: url, options: [.expandToHDR: true]))
            XCTAssertEqual(whole.extent, system.extent)
            if #available(macOS 15.0, *) {
                XCTAssertEqual(whole.contentHeadroom, system.contentHeadroom, "\(space)")
            }
            // PQ and HLG round differently in a float's last digits.
            let apart = zip(samples(whole), samples(system)).map { abs($0 - $1) }.max() ?? 1
            XCTAssertLessThan(apart, 1e-5, "\(space) \(bits)")
        }
    }

    /// Large enough that Core Image takes it in pieces, with each place of its own color.
    func testReducesAThreeChannelPictureInPlace() throws {
        let width = 6000, height = 4000
        var pixels = [UInt16](repeating: 0, count: width * height * 3)
        for y in 0..<height { for x in 0..<width {
            let i = (y * width + x) * 3
            pixels[i] = UInt16(x * 10); pixels[i + 1] = UInt16(y * 15); pixels[i + 2] = 30000
        } }
        let data = pixels.withUnsafeBytes { Data($0) }
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: width * 6,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)),
            bitmapInfo: [.byteOrder16Little], provider: XCTUnwrap(CGDataProvider(data: data as CFData)),
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).tif")
        defer { try? FileManager.default.removeItem(at: url) }
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(url as CFURL, "public.tiff" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        XCTAssertNotNil(SceneImage.readWhole(tiff: url))
        let scene = try SceneImage.decodeWorking(url: url, workingLongEdge: 1500).scene
        XCTAssertEqual([scene.width, scene.height], [1500, 1000])
        var worst: Float = 0
        for y in stride(from: 20, to: 980, by: 8) { for x in stride(from: 20, to: 1480, by: 8) {
            let i = (y * scene.width + x) * 4
            worst = max(worst, abs(scene.rgba[i] - (Float(x) * 4 + 1.5) * 10 / 65535),
                        abs(scene.rgba[i + 1] - (Float(y) * 4 + 1.5) * 15 / 65535))
        } }
        XCTAssertLessThan(worst, 0.002)
    }

    func testTurnsAsTheFileSays() throws {
        let url = try file(CGColorSpace.sRGB, bits: 8, alpha: .noneSkipLast, orientation: 6)
        let scene = try SceneImage.decode(url: url)
        XCTAssertEqual([scene.width, scene.height], [height, width])
    }

    func testLeavesOtherFilesToCoreImage() throws {
        XCTAssertNil(SceneImage.readWhole(tiff: try file(CGColorSpace.genericGrayGamma2_2, bits: 8, alpha: .none)))
        XCTAssertNil(SceneImage.readWhole(
            tiff: try file(CGColorSpace.sRGB, bits: 8, alpha: .noneSkipLast, type: "public.png")))
    }
}
#endif
