import Foundation
#if canImport(Dispatch)
import Dispatch
#endif
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// Stock- and medium-dependent choices for native browser profiles.
public enum WebProfileCatalogue {
    static func choices(_ field: EditorControlField, stock: FilmStock?, paper: PrintPaper) -> [EditorMenuChoice]? {
        switch field {
        case .shutter:
            return [EditorMenuChoice(nil, "Instantaneous", id: "off")]
                + (stock.map { EditorControlCatalogue.shutterTimes(for: $0) }
                   ?? EditorControlCatalogue.shutterLadder).map {
                    EditorMenuChoice($0, EditorControlCatalogue.shutterName($0), id: String(Int($0)))
                }
        case .printLight: return EditorControlCatalogue.viewingLights(for: paper)
        case .negativeViewing:
            return NegativeViewing.allCases.enumerated().map {
                EditorMenuChoice(Double($0.offset), $0.element.name, id: $0.element.id)
            }
        default: return EditorControlCatalogue.control(field)?.kind.menu?.fixedChoices
        }
    }

    static func encodedChoice(_ choice: EditorMenuChoice) -> ControlsManifest.Choice {
        .init(id: choice.id, label: choice.label, detail: choice.detail, value: choice.value)
    }

    static var menus: [String: [ControlsManifest.Choice]] {
        var result = Dictionary(uniqueKeysWithValues: [EditorControlField.shutter, .printLight, .negativeViewing].map {
            ($0.rawValue, choices($0, stock: nil, paper: .default)!.map(encodedChoice))
        })
        var seen = Set<String>()
        result["printLight"] = PrintPaper.allCases.flatMap(EditorControlCatalogue.viewingLights)
            .filter { seen.insert($0.id).inserted }.map(encodedChoice)
        return result
    }

    private struct Medium: Encodable {
        let viewingLights: [ControlsManifest.Choice]
        let enlarger, surface, correction, screenConversion, screenGrade, screenCMY, receiverBands, labScan,
            printerLights, negative, printDetail, printColour, printHdr, outputSoftness: Bool
    }
    private struct Stock: Encodable {
        let available: [String]
        let nativeFormat: String
        let scales: [String: ControlsManifest.Scale]
        let choices: [String: [ControlsManifest.Choice]]
        let media: [String: Medium]
        let filterHalos: [String: EditorLensFilters.DiffusionPreview]
        /// A negative's predicted clear base, for suggesting films from a scan
        /// (`NegativeFilmSuggestions`). Absent for films with no negative.
        let filmBase: [Float]?
        /// Clear-film spectral transmittance on `SpectralGrid`, so browser suggestions can project
        /// each film's base through the scan's camera and decoding matrix (`NegativeScanSetup`).
        let filmBaseSpectrum: [Float]?
        /// Whether a scanned negative can be read as this film (`NegativeScanPrint.reads`).
        let readsNegative: Bool
    }

    public static func data(_ definitions: [String: FilmStockDefinition]) throws -> Data {
        let result = try concurrentValues(definitions) { definition -> Result<Stock, Error> in
            Result { try profile(definition) }
        }.mapValues { try $0.get() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(result)
    }

    private static func profile(_ definition: FilmStockDefinition) throws -> Stock {
        let stock = try definition.validated().stock
        let controls = EditorControlCatalogue.controls(for: stock, on: .web)
        let scales = Dictionary(uniqueKeysWithValues: controls.compactMap { control -> (String, ControlsManifest.Scale)? in
            guard [.push, .halationReturn].contains(control.field), let scale = control.kind.scale else { return nil }
            return (control.field.rawValue, ControlsManifest.Scale(scale))
        })
        let media = Dictionary(uniqueKeysWithValues: PrintPaper.choices(for: stock).map { paper in
            // The browser reads the style gate on the paper grade itself, from the edit.
            let offers: (EditorControlField) -> Bool = { field in
                EditorControlCatalogue.medium(paper, offers: field, stock: stock,
                                              digitalReference: .autoLevels)
            }
            return (paper.id, Medium(
                viewingLights: EditorControlCatalogue.viewingLights(for: paper).map(encodedChoice),
                enlarger: offers(.enlarger),
                surface: offers(.printSurface),
                correction: offers(.printCorrection),
                screenConversion: offers(.screenExposure),
                screenGrade: offers(.screenGrade),
                screenCMY: offers(.screenCyan),
                receiverBands: offers(.screenRedBand),
                labScan: offers(.labScanLook),
                printerLights: offers(.printerRed),
                negative: offers(.negativeViewing),
                printDetail: offers(.shadowDetail),
                printColour: offers(.printCyan),
                printHdr: offers(.printHdrEnabled),
                outputSoftness: offers(.outputSoftness)))
        })
        return Stock(available: controls.map { $0.field.rawValue },
            nativeFormat: definition.nativeFormatID ?? FilmFormat.houseDefaultID,
            scales: scales,
            choices: ["shutter": choices(.shutter, stock: stock, paper: .default)!.map(encodedChoice)],
            media: media, filterHalos: EditorLensFilters.previews(for: stock),
            filmBase: NegativeScanPrint.reads(stock)
                ? { let b = NegativeFilmSuggestions.base(of: stock); return [b.x, b.y, b.z] }() : nil,
            filmBaseSpectrum: NegativeScanPrint.reads(stock)
                ? NegativeFilmSuggestions.baseTransmittance(of: stock).map {
                    ( $0 * 100_000 ).rounded() / 100_000
                } : nil,
            readsNegative: NegativeScanPrint.reads(stock))
    }
}

/// `transform` of every value, worked out side by side where the host has worker threads; a
/// browser worker, which has none, does them in turn.
func concurrentValues<Value, Output>(_ values: [String: Value],
                                     _ transform: (Value) -> Output) -> [String: Output] {
    let entries = Array(values)
    #if canImport(Dispatch)
    var outputs = [Output?](repeating: nil, count: entries.count)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: entries.count) { index in
        let output = transform(entries[index].value)
        lock.lock()
        outputs[index] = output
        lock.unlock()
    }
    return Dictionary(uniqueKeysWithValues: zip(entries, outputs).map { ($0.key, $1!) })
    #else
    return Dictionary(uniqueKeysWithValues: entries.map { ($0.key, transform($0.value)) })
    #endif
}
