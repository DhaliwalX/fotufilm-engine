import Foundation
import FotufilmCore

/// Writes the stock JSON a user-made film produces, for the Vogel run-time stock tests.
///
/// Each fixture is a `CustomStockDraft` taken through `definition(id:)`, validated the way the
/// apps validate a film before saving it, and encoded with `JSONEncoder` — the document the
/// engine's `ff_pack_add_stock_json` is handed. Drafts start from a shipped stock, as they do
/// when a film is opened in the Workshop, and each `-edited` fixture changes one thing whose
/// effect on the picture has a known direction.
///
/// The output is checked in as `film-engine/tests/fixtures/custom_stocks`, which the engine's
/// `runtime_stocks` test registers and renders. To regenerate it, build FotufilmCore and compile
/// this tool with the shared draft source, as `tools/test-custom-stock-draft.py` does:
///
///     FOTUFILM_DISABLE_HALIDE=1 swift build -c release --target FotufilmCore --scratch-path <build>
///     swiftc -O -I <build>/release -I Sources/FotufilmHalide/include \
///         shared/FotufilmApp/CustomStockDraft.swift tools/VogelCustomStockFixtures.swift \
///         <build>/release/FotufilmCore.o <build>/release/FotufilmHalide.o \
///         -lc++ -framework Metal -framework Accelerate -o <build>/VogelCustomStockFixtures
///     <build>/VogelCustomStockFixtures Sources/FotufilmCore/Stocks film-engine/tests/fixtures/custom_stocks
///
/// Usage: VogelCustomStockFixtures <Stocks directory> <output directory>
@main
struct VogelCustomStockFixtures {
    static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3 else {
            FileHandle.standardError.write(Data(
                "usage: VogelCustomStockFixtures <Stocks directory> <output directory>\n".utf8))
            exit(2)
        }
        let stocks = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        func shipped(_ id: String) throws -> FilmStockDefinition {
            let data = try Data(contentsOf: stocks.appendingPathComponent("\(id).json"))
            return try JSONDecoder().decode(FilmStockDefinition.self, from: data).validated()
        }
        func draft(from id: String, named name: String) throws -> CustomStockDraft {
            var draft = CustomStockDraft.recovered(from: try shipped(id), lineage: id)
            draft.name = name
            return draft
        }

        var fixtures: [(file: String, draft: CustomStockDraft)] = []

        // Colour negative, generated spectra.
        let negative = try draft(from: "example-negative-400", named: "Workshop Negative")
        fixtures.append(("color-negative-base", negative))
        var negativeContrast = negative
        negativeContrast.name = "Workshop Negative Hard"
        negativeContrast.contrast = negative.contrast * 1.35
        fixtures.append(("color-negative-contrast-edited", negativeContrast))
        // Colour negative, drawn spectra with its own base absorption, as a library film opens.
        fixtures.append(("color-negative-drawn", try draft(from: "portra400", named: "Workshop Drawn Negative")))

        // Colour reversal, generated spectra.
        let reversal = try draft(from: "example-reversal-64", named: "Workshop Slide")
        fixtures.append(("color-reversal-base", reversal))
        var reversalFlat = reversal
        reversalFlat.name = "Workshop Slide Soft"
        reversalFlat.contrast = reversal.contrast * 0.7
        fixtures.append(("color-reversal-contrast-edited", reversalFlat))
        // Colour reversal, drawn spectra resampled from control points.
        fixtures.append(("color-reversal-drawn", try draft(from: "provia100f", named: "Workshop Drawn Slide")))

        // Monochrome, generated panchromatic response.
        let monochrome = try draft(from: "example-monochrome-100", named: "Workshop Pan")
        fixtures.append(("monochrome-base", monochrome))
        var monochromeRed = monochrome
        monochromeRed.name = "Workshop Red Pan"
        monochromeRed.monoWeights = [0.86, 0.12, 0.02]
        fixtures.append(("monochrome-red-edited", monochromeRed))
        var monochromeGrain = monochrome
        monochromeGrain.name = "Workshop Coarse Pan"
        monochromeGrain.grainStrength = min(monochrome.grainStrength * 3, 1)
        fixtures.append(("monochrome-grain-edited", monochromeGrain))

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        for fixture in fixtures {
            let definition = fixture.draft.definition(id: CustomStockDraft.suggestedID(for: fixture.draft.name))
            try definition.validate()
            var data = try encoder.encode(definition)
            data.append(0x0A)
            try data.write(to: output.appendingPathComponent("\(fixture.file).json"), options: [.atomic])
            print("\(fixture.file).json  id=\(definition.id)  kind=\(fixture.draft.kind.rawValue)  "
                + "spectra=\(fixture.draft.spectralModel.rawValue)  schema=\(definition.schemaVersion)")
        }
    }
}
