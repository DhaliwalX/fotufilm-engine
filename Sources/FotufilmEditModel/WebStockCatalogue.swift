import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// The film library as the web editor reads it (`web/src/stock-index.js`): each film's name, its
/// output media, and its settings catalogue. The browser build writes these as files
/// (tools/build-wasm.sh); a native host answers them from the loaded packs.
public enum WebStockCatalogue {
    /// Output media for one film, with the screen conversions a negative offers.
    public static func media(for stock: FilmStock) -> [String: Any] {
        ["default": PrintPaper.default(for: stock).id,
         "choices": PrintPaper.choices(for: stock).map { medium -> [String: Any] in
             var entry: [String: Any] = ["id": medium.id, "name": medium.name, "detail": medium.detail]
             if medium == .screen && !stock.isReflectionPrint {
                 let fixed = DigitalReferenceStyle.autoLevels.receiverLevels(for: stock)
                 entry["screenConversions"] = DigitalReferenceStyle.allCases.map { style -> [String: Any] in
                     var conversion: [String: Any] = ["id": style.id, "name": style.name, "detail": style.detail]
                     if style == .autoLevels {
                         // Native-solved affine samples; browser hosts interpolate the small table
                         // rather than reproducing film characteristic curves in JavaScript.
                         // A colour negative's `reads` let them balance its records too.
                         let stops = (0...512).map { -12 + Float($0) * 24 / 512 }
                         var meter: [String: Any] = ["min": -12.0, "max": 12.0,
                             "adjustments": stops.map { stops -> [Float] in
                                 let levels = style.receiverLevels(for: stock,
                                                                   sceneHighlightStops: stops)
                                 return [levels.scale / fixed.scale, levels.shift - fixed.shift]
                             }]
                         // A negative's film is given more exposure where its shadows sit on
                         // the base.
                         if !stock.isReversal, !stock.isReflectionPrint { meter["placesFilm"] = true }
                         if DigitalReferenceStyle.autoLevelsColourRead(for: stock, channel: 1, stops: 0) != nil {
                             meter["reads"] = stops.map { stop -> [Float] in
                                 [DigitalReferenceStyle.autoLevelsColourRead(for: stock, channel: 0, stops: stop)!,
                                  DigitalReferenceStyle.autoLevelsColourRead(for: stock, channel: 1, stops: stop)!,
                                  DigitalReferenceStyle.autoLevelsColourRead(for: stock, channel: 2, stops: stop)!]
                             }
                         }
                         conversion["meter"] = meter
                     }
                     return conversion
                 }
             }
             if medium == .labScan && !stock.isReversal && !stock.isReflectionPrint {
                 // Lab Scan's per-frame setup, which the browser solves from the frame's median
                 // and highlight, before the edit's exposure, through each record's reads.
                 let points = LabScanTiming.profilePoints(for: stock)
                 entry["meter"] = ["labScan": true, "white": points.white, "toe": points.toe,
                     "keyShare": LabScanTiming.keyShare, "maxStretch": LabScanTiming.maxStretch,
                     "anchorBelow": LabScanTiming.recordAnchorBelow,
                     "anchorSpan": LabScanTiming.recordAnchorSpan,
                     "anchorToeClearance": LabScanTiming.recordAnchorToeClearance,
                     "min": -16.0, "max": 16.0,
                     "reads": (0...1024).map { -16 + Float($0) * 32 / 1024 }.map { stops -> [Float] in
                         let read = LabScanTiming.reads(for: stock, stops: stops) * points.masking
                         return [read.x, read.y, read.z]
                     }]
             }
             return entry
         }]
    }

    /// Every loaded film as one merged `loadStockIndex` entry, in id order, for a native host. Its
    /// default medium is an editor edit's, Digital Reference as the Mac app's editor opens a film
    /// on it, which is what a host develops when the edit names none (`WebNativeEdit.document`).
    /// The browser's own catalogue keeps the medium its base pack was built on.
    public static func entries() throws -> [[String: Any]] {
        let stocks = FilmStock.presets
        let definitions = FilmStock.presetDefinitions
        let genericStocks = FilmStock.genericNegativeStocks
        let genericDefinitions = FilmStock.genericNegativeDefinitions
        var allDefinitions = definitions
        for (id, def) in genericDefinitions where allDefinitions[id] == nil {
            allDefinitions[id] = def
        }
        let profiles = try JSONSerialization.jsonObject(
            with: WebProfileCatalogue.data(allDefinitions)) as? [String: Any] ?? [:]
        let films = stocks.merging(genericStocks) { stock, _ in stock }
        let mediaByID = concurrentValues(films, media(for:))
        var rows: [[String: Any]] = stocks.keys.sorted().compactMap { id in
            guard let stock = stocks[id], let profile = profiles[id] as? [String: Any] else { return nil }
            let media = mediaByID[id]!
            var entry: [String: Any] = [
                "id": id, "name": stock.name, "layeredTransport": stock.donorLayers.isEmpty,
                "profile": profile, "available": profile["available"] ?? [],
                "media": media["choices"]!,
                "defaultMedium": PrintPaper.editorDefault.resolved(for: stock).id,
                // What Match Film prints on: the film's own medium, and whether it has only that.
                "filmMedium": PrintPaper.default(for: stock).id,
                "reflectionPrint": stock.isReflectionPrint,
                // Whether a scanned negative can be read as this film: slides have no negative.
                "readsNegative": NegativeScanPrint.reads(stock),
                // What kind of film it is, for a library's film types: black-and-white, slide,
                // shot for motion pictures, and the light it is balanced for (3200 K tungsten).
                "monochrome": stock.isMonochrome,
                "reversal": stock.isReversal,
                "motionPicture": FilmFormat.native(forStockID: id).isMotionPicture,
                "referenceKelvin": stock.referenceIlluminantKelvin,
            ]
            if let format = profile["nativeFormat"] { entry["nativeFormat"] = format }
            return entry
        }
        for id in genericStocks.keys.sorted() where stocks[id] == nil {
            guard let stock = genericStocks[id], let profile = profiles[id] as? [String: Any] else { continue }
            let media = mediaByID[id]!
            rows.append([
                "id": id, "name": stock.name, "layeredTransport": false,
                "profile": profile, "available": profile["available"] ?? [],
                "media": media["choices"]!,
                "defaultMedium": PrintPaper.editorDefault.resolved(for: stock).id,
                "filmMedium": PrintPaper.default(for: stock).id,
                "reflectionPrint": false,
                "readsNegative": true,
                "negativeOnly": true,
                "monochrome": stock.isMonochrome,
                "reversal": false,
                "motionPicture": false,
                "referenceKelvin": stock.referenceIlluminantKelvin,
            ])
        }
        return rows
    }
}
