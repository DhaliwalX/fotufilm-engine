import XCTest
import FotufilmCore
@testable import FotufilmEditModel

final class WebStockCatalogueTests: XCTestCase {
    private func autoLevelsMeter(for stock: FilmStock) throws -> [String: Any] {
        let media = WebStockCatalogue.media(for: stock)
        let choices = try XCTUnwrap(media["choices"] as? [[String: Any]])
        let screen = try XCTUnwrap(choices.first { $0["id"] as? String == PrintPaper.screen.id })
        let conversions = try XCTUnwrap(screen["screenConversions"] as? [[String: Any]])
        let auto = try XCTUnwrap(conversions.first {
            $0["id"] as? String == DigitalReferenceStyle.autoLevels.id
        })
        return try XCTUnwrap(auto["meter"] as? [String: Any])
    }

    func testAutoLevelsExportsPerRecordColourReadsMatchingNative() throws {
        let portra = try XCTUnwrap(FilmStock.presets["portra400"])
        let meter = try autoLevelsMeter(for: portra)
        let reads = try XCTUnwrap(meter["reads"] as? [[Float]])
        XCTAssertEqual(reads.count, 513)

        // Exact sample knots on -12...12 with 512 intervals (stride 24 / 512 = 3 / 64 stop).
        for (index, stop) in [(0, Float(-12)), (192, -3), (256, 0), (320, 3), (512, 12)] {
            XCTAssertEqual(reads[index].count, 3)
            for channel in 0..<3 {
                let expected = try XCTUnwrap(
                    DigitalReferenceStyle.autoLevelsColourRead(
                        for: portra, channel: channel, stops: stop))
                XCTAssertEqual(reads[index][channel], expected, accuracy: 1e-6,
                               "channel \(channel) at \(stop) stops")
            }
        }

        // Portra 400's blue record is steeper than green; the exported table must preserve that.
        XCTAssertGreaterThan(abs(reads[320][2] - reads[320][1]), 0.05)

        // Monochrome and reversal stocks do not carry colour-balancing reads.
        for id in ["hp5plus400", "ektachromee100"] {
            let stock = try XCTUnwrap(FilmStock.presets[id])
            let otherMeter = try autoLevelsMeter(for: stock)
            XCTAssertNil(otherMeter["reads"], "\(id) should omit Auto Levels colour reads")
        }
    }
}
