#if canImport(CoreGraphics)
import CoreGraphics
@testable import FotufilmCore
@testable import FotufilmImaging
import XCTest

/// Pictures converted for a file, against the system's own colour management.
final class StillColorSpaceConversionTests: XCTestCase {
    private let width = 64, height = 1100

    /// Display P3 colours every space here holds, taller than a conversion's band of rows.
    private func picture() throws -> CGImage {
        let pixels = UnsafeMutableBufferPointer<UInt16>.allocate(capacity: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let i = (y * width + x) * 4
            pixels[i] = UInt16(30000 + 200 * x)
            pixels[i + 1] = UInt16(30000 + 10 * y)
            pixels[i + 2] = UInt16(30000 + 100 * ((x * 7 + y) % 100))
            pixels[i + 3] = .max
        } }
        return try XCTUnwrap(PrintEncoding.makeImage(
            takingOwnershipOf: pixels, width: width, height: height,
            colorSpace: XCTUnwrap(StillColorSpace.displayP3.cgColorSpace)))
    }

    private func samples(_ image: CGImage, in space: CGColorSpace) throws -> [UInt16] {
        var out = [UInt16](repeating: 0, count: width * height * 4)
        try out.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 16,
                bytesPerRow: width * 8, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return out
    }

    func testConversionMatchesTheSystems() throws {
        let source = try picture()
        for still in StillColorSpace.allCases {
            let space = try XCTUnwrap(still.cgColorSpace)
            let converted = try XCTUnwrap(PrintEncoding.converted(source, to: still))
            XCTAssertEqual(converted.colorSpace?.name, space.name)
            XCTAssertEqual(converted.bitsPerComponent, 16)
            let ours = try samples(converted, in: space), theirs = try samples(source, in: space)
            let apart = zip(ours, theirs).map { abs(Int($0) - Int($1)) }.max()!
            XCTAssertLessThanOrEqual(apart, 130, "\(still.name): half a level of 8 bits")
        }
    }
}
#endif
