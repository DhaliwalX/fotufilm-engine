#pragma once
// Run-time film stock import: converts one film stock JSON document (the format of the open stock
// profiles compiled by tools/ffpack_import.py) into a self-contained single-stock FlatBuffers
// AssetPack whose tables carry the same values the offline importer would have written for it.
//
// This is a C++ port of the importer's film-stock path (`import_film_stock` and its helpers).
// The arithmetic deliberately mirrors the Python reference operation for operation, including its
// decimal rounding and summation order, so a stock registered at run time resolves to the same
// record as the pack-built one. Print films and papers are not handled here.
//
// Fields read: id, name, isMonochrome, isReversal, isReflectionPrint, referenceIlluminantKelvin,
// nativeFormatID, spectral (all five kinds), sensitivityFloor, curves (analytic, secondary and
// sampled), development.conditions[].{stops, curves, couplerScale}, couplerInhibition,
// couplerReleaseKappa, couplerReleaseGamma, adjacencyRadiusMM, emulsionDiffusionMM,
// halationStrength, halationLookScale, halationHazeMM and the grain* / crystalGrainPopulation
// fields. Every other field of the document is ignored, exactly as the offline importer ignores it,
// and every ignored field that would change a picture elsewhere is named in the result
// (`ignored_fields` and a warning), so an app can tell its user which edits Vogel does not follow.

#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace film::assets {

struct StockJsonImportResult {
    bool                     ok = false;
    std::string              error;       // Human-readable reason when ok == false
    std::string              stock_id;    // Id the stock is stored under inside pack_bytes
    std::string              source_id;   // The document's own "id"
    std::vector<uint8_t>     pack_bytes;  // Finished single-stock AssetPack buffer ("FFPK")
    std::vector<std::string> warnings;    // Accepted, but something was ignored or defaulted
    // Fields present in the document that this engine does not model, or does not use for this kind
    // of film ("development.conditions[].x" for a per-condition field), and fields it does not know.
    std::vector<std::string> ignored_fields;
};

// How the importer treats a top-level field of a stock document.
enum class StockJsonField {
    Read,        // Used (for some kinds of film only, in a few cases)
    Metadata,    // Describes the film; never changes a picture
    NotModelled, // Changes the picture in other renderers; this engine does not model it
    Unknown,     // Not a field of the stock schema this engine knows
};
StockJsonField classifyStockJsonField(std::string_view key) noexcept;

// Upper bound on an accepted JSON document, in bytes. The largest open stock profile is under
// 1 MB; a film made in an app's editor is a few tens of kilobytes.
constexpr size_t kMaxStockJsonBytes = 4u * 1024u * 1024u;

// Builds the single-stock pack. `id_override`, when not empty, is the id the stock is stored
// under; the document's own id still selects the importer's per-stock tables (known ISO speeds
// and the like), so the same document yields the same record under any id.
// The returned buffer is structurally complete but has not been through pack validation;
// AssetPackView::mountBuffer() performs that.
StockJsonImportResult importFilmStockJson(std::string_view json_utf8, std::string_view id_override = {});

} // namespace film::assets
