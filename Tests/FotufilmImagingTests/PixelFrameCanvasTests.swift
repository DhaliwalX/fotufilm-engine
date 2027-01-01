import FotufilmCore
import XCTest
#if canImport(CoreGraphics)
import CoreGraphics
#endif
@testable import FotufilmImaging

/// Print frames drawn without Core Graphics, against the ones drawn with it where it is there.
final class PixelFrameCanvasTests: XCTestCase {
    private func picture(_ width: Int, _ height: Int) -> [UInt16] {
        (0..<(width * height * 4)).map {
            let (x, y) = ($0 / 4 % width, $0 / 4 / width)
            return [UInt16(4000 + 50000 * x / width), UInt16(3000 + 40000 * y / height),
                    UInt16(9000 + 20000 * (x + y) / (width + height)), .max][$0 % 4]
        }
    }

    private struct Case {
        let name: String, configuration: PrintFrameConfiguration
        let width: Int, height: Int, edge: UnexposedEdge.Margins?
    }

    private func cases(edgePrinting: Bool) -> [Case] {
        var out: [Case] = []
        for (stock, format, width, height) in [
            ("portra400", "35mm", 360, 240), ("velvia50", "35mm", 240, 360), ("hp5plus400", "120", 300, 300),
            ("ektar100", "4x5", 240, 320), ("vision500t", "super8", 289, 200), ("vision500t", "16mm", 320, 180),
        ] {
            for frame in PrintFrame.allCases where frame != .none {
                let configuration = PrintFrameConfiguration(
                    frame: frame, formatID: format, stockID: stock, paper: .ektacolorEdge,
                    showsEdgePrinting: edgePrinting)
                guard configuration.frame == frame else { continue }
                var edges = [PrintFramePlacement.filmStrip(width: width, height: height, configuration: configuration)]
                if frame == .emulsion {
                    edges = [UnexposedEdge.Geometry.preset(format)?.margins(
                        photoWidth: width, photoHeight: height, pixelsPerMM: 10, carrier: true)]
                } else if edges[0] != nil {
                    edges.append(nil)
                }
                for edge in edges {
                    out.append(Case(name: "\(frame) \(stock) \(format)\(edge == nil ? "" : " strip")",
                                    configuration: configuration, width: width + (edge.map { $0.left + $0.right } ?? 0),
                                    height: height + (edge.map { $0.top + $0.bottom } ?? 0), edge: edge))
                }
            }
        }
        return out
    }

    func testEveryFrameKeepsThePhotographAndItsLayout() throws {
        for item in cases(edgePrinting: true) {
            let source = picture(item.width, item.height)
            let framed = try XCTUnwrap(PrintFrameRenderer.render(
                source, width: item.width, height: item.height, configuration: item.configuration, edge: item.edge), item.name)
            let film = item.edge ?? UnexposedEdge.Margins(left: 0, right: 0, top: 0, bottom: 0)
            let layout = PrintFrameRenderer.layout(
                width: item.width - film.left - film.right, height: item.height - film.top - film.bottom,
                configuration: item.configuration, edge: item.edge)
            XCTAssertEqual(framed.width, Int(layout.size.width), item.name)
            XCTAssertEqual(framed.height, Int(layout.size.height), item.name)
            XCTAssertEqual(framed.pixels.count, framed.width * framed.height * 4, item.name)
            // The middle of the picture: an inverted strip's black lift is the only thing laid on it.
            guard item.configuration.frame != .filmPositive else { continue }
            let x = Int(layout.imageRect.midX), y = framed.height - 1 - Int(layout.imageRect.midY)
            let from = (x - Int(layout.imageRect.minX) + film.left,
                        y - (framed.height - Int(layout.imageRect.maxY)) + film.top)
            XCTAssertEqual(Array(framed.pixels[((y * framed.width + x) * 4)...].prefix(4)),
                           Array(source[((from.1 * item.width + from.0) * 4)...].prefix(4)), item.name)
        }
    }

    func testLinearLightKeepsTheFrameWithinWhiteAndThePictureAboveIt() throws {
        for item in cases(edgePrinting: true) where item.edge == nil {
            let bright = [Float](repeating: 4, count: item.width * item.height * 4)
            let framed = try XCTUnwrap(PrintFrameRenderer.renderPixels(
                extendedLinear: bright, width: item.width, height: item.height, configuration: item.configuration), item.name)
            XCTAssertLessThanOrEqual(framed.pixels[0..<3].max()!, 1, item.name)
            let middle = (framed.height / 2 * framed.width + framed.width / 2) * 4
            XCTAssertEqual(framed.pixels[middle], 4, item.name)
        }
    }

    func testComparisonPutsTheOriginalInTheFinishedFrame() throws {
        for item in cases(edgePrinting: true) where item.edge == nil {
            let framed = try XCTUnwrap(PrintFrameRenderer.render(
                picture(item.width, item.height).map(Self.byte), width: item.width, height: item.height,
                configuration: item.configuration))
            let grey = [UInt8](repeating: 117, count: item.width * item.height * 4)
            let compared = try XCTUnwrap(PrintFrameRenderer.compare(
                grey, width: item.width, height: item.height, in: framed.pixels, framedWidth: framed.width,
                framedHeight: framed.height, configuration: item.configuration), item.name)
            XCTAssertEqual(Array(compared[0..<4]), Array(framed.pixels[0..<4]), item.name)
            XCTAssertEqual(compared[(framed.height / 2 * framed.width + framed.width / 2) * 4], 117, item.name)
        }
    }

    /// Drawing an 8-bit picture at its own depth is within a level of drawing it at 16 bits.
    func testEightBitsMatchSixteen() throws {
        for item in cases(edgePrinting: true) {
            let source = picture(item.width, item.height).map(Self.byte)
            let shallow = try XCTUnwrap(PrintFrameRenderer.render(
                source, width: item.width, height: item.height, configuration: item.configuration, edge: item.edge))
            let deep = try XCTUnwrap(PrintFrameRenderer.render(
                source.map { UInt16($0) * 257 }, width: item.width, height: item.height,
                configuration: item.configuration, edge: item.edge))
            let apart = zip(shallow.pixels, deep.pixels).map { abs(Int($0) - Int(Self.byte($1))) }.max()!
            XCTAssertLessThanOrEqual(apart, 1, item.name)
        }
    }

    private static func byte(_ level: UInt16) -> UInt8 { UInt8((UInt32(level) + 128) / 257) }

    /// Every character the stocks' edge printing asks for has an outline in the open fonts.
    func testTheOpenFontsLetterEveryStock() {
        for (id, definition) in FilmStock.presetDefinitions {
            for format in ["35mm", "120", "16mm", "super35", "65mm"] {
                let configuration = PrintFrameConfiguration(frame: .film, formatID: format, definition: definition,
                                                            paper: .screen, frameNumber: 28)
                for mark in configuration.edgePrinting?.marks ?? [] where mark.dots == nil {
                    for letter in mark.text where !" →►◄➤".contains(letter) {
                        XCTAssertNotNil(PrintFrameLettering.openPath(String(letter), face: mark.face, spacing: 0).bounds,
                                        "\(id) \(format): \(letter)")
                    }
                }
            }
        }
    }

    #if canImport(CoreGraphics)
    /// Everything but the lettering, whose typefaces differ, is Core Graphics' within two levels of
    /// 8 bits, about what its own 8-bit coverage leaves along a hole's edge.
    func testShapesMatchCoreGraphics() throws {
        for still in StillColorSpace.allCases { try matchCoreGraphics(in: still) }
    }

    private func matchCoreGraphics(in still: StillColorSpace) throws {
        let space = try XCTUnwrap(still.cgColorSpace)
        // A colour negative's base is just outside sRGB: Core Graphics clips it, and a file's
        // conversion eases it toward grey.
        let levels = still == .sRGB ? 4 : 2
        let layout = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        for item in cases(edgePrinting: false) {
            let source = picture(item.width, item.height)
            let framed = try XCTUnwrap(PrintFrameRenderer.render(
                source, width: item.width, height: item.height, space: still,
                configuration: item.configuration, edge: item.edge), item.name)
            let provider = try XCTUnwrap(CGDataProvider(data: source.withUnsafeBytes { Data($0) } as CFData))
            let image = try XCTUnwrap(CGImage(
                width: item.width, height: item.height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: item.width * 8,
                space: space, bitmapInfo: layout, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            let drawn = try XCTUnwrap(PrintFrameRenderer.render(image, configuration: item.configuration, edge: item.edge), item.name)
            XCTAssertEqual([drawn.width, drawn.height], [framed.width, framed.height], item.name)
            let data = try XCTUnwrap(drawn.dataProvider?.data as Data?)
            var apart = 0, most = 0
            data.withUnsafeBytes { bytes in
                for y in 0..<framed.height {
                    for i in 0..<(framed.width * 4) {
                        let sample = Int(bytes.loadUnaligned(fromByteOffset: y * drawn.bytesPerRow + i * 2, as: UInt16.self))
                        let difference = abs(sample - Int(framed.pixels[y * framed.width * 4 + i]))
                        most = max(most, difference)
                        if difference > levels * 257 { apart += 1 }
                    }
                }
            }
            // A filed carrier's edge crosses itself at the corners, which the two fill a little apart.
            XCTAssertLessThan(Double(apart) / Double(framed.pixels.count),
                              item.configuration.frame == .carrier ? 0.002 : 0.000_01,
                              "\(item.name) in \(still.name): \(most) of 65535")
        }
    }
    #endif
}
