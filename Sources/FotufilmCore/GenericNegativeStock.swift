import Foundation

/// Built-in stock-agnostic (Tier-3) negative film definitions for scanning unknown, unmarked,
/// expired, or discontinued films while keeping full access to every output medium (Digital
/// Reference, Lab Scan, RA-4 optical papers, VC Multigrade, Vision 2383, Telecine, Cineon Log).
///
/// Their image dyes and base mask spectra match `film::scanner::buildGenericFilmMaterial` in Vogel
/// wavelength-for-wavelength so CPU/Halide and Vogel GPU produce matching negative readings.
public extension FilmStock {
    static let genericColorNegativeID = "generic-c41"
    static let genericMonochromeNegativeID = "generic-bw"

    /// Whether `id` names one of the built-in stock-agnostic negative scan readings.
    static func isGenericNegative(id: String) -> Bool {
        id == genericColorNegativeID || id == genericMonochromeNegativeID
    }

    /// Stock-agnostic negative definitions, kept separate from `presetIDs` so they only appear for
    /// scanned negative workflows and never clutter positive digital film catalogues.
    static let genericNegativeDefinitions: [String: FilmStockDefinition] = [
        genericColorNegativeID: buildGenericColorDefinition(),
        genericMonochromeNegativeID: buildGenericMonochromeDefinition(),
    ]

    /// Materialised stock-agnostic negatives keyed by id.
    static let genericNegativeStocks: [String: FilmStock] =
        genericNegativeDefinitions.mapValues(\.stock)

    /// Resolves any film stock usable to read a scanned negative: installed catalogue presets first,
    /// falling back to the built-in stock-agnostic generic negatives.
    static func negativeStock(id: String) -> FilmStock? {
        presets[id] ?? genericNegativeStocks[id]
    }

    /// Resolves a definition usable to read a scanned negative.
    static func negativeDefinition(id: String) -> FilmStockDefinition? {
        presetDefinitions[id] ?? genericNegativeDefinitions[id]
    }

    private static func normalizedGaussian(peakNM: Float, widthNM: Float) -> [Float] {
        // Matches film_scanner.cpp gaussianSpectrum(peak, fwhm) where sigma = fwhm / 2.35482.
        let sigma = max(widthNM / 2.354820045, 1.0)
        let raw = SpectralGrid.wavelengths.map { wl -> Float in
            let d = (wl - peakNM) / sigma
            return exp(-0.5 * d * d)
        }
        let peak = raw.max() ?? 1
        return peak > 1e-6 ? raw.map { $0 / peak } : raw
    }

    private static func buildGenericColorDefinition() -> FilmStockDefinition {
        let dyes: [[Float]] = [
            normalizedGaussian(peakNM: 660, widthNM: 110),
            normalizedGaussian(peakNM: 545, widthNM: 95),
            normalizedGaussian(peakNM: 445, widthNM: 90),
        ]
        let baseMask: [Float] = SpectralGrid.wavelengths.map { wl in
            let blueMask = 0.65 * exp(-0.5 * pow((wl - 445) / 48, 2))
            let greenMask = 0.35 * exp(-0.5 * pow((wl - 520) / 52, 2))
            return 0.18 + blueMask + greenMask
        }
        let layerSensitivity: [[Float]] = [
            normalizedGaussian(peakNM: 650, widthNM: 58),
            normalizedGaussian(peakNM: 550, widthNM: 46),
            normalizedGaussian(peakNM: 450, widthNM: 42),
        ]
        // Nominal C-41 neutral masked negative curves: gamma ~0.65, wide latitude.
        let curves: [FilmStockDefinition.CurveSpec] = [
            .init(CharacteristicCurve(dMin: 0.20, gamma: 0.65, toe: -1.25, toeWidth: 0.24,
                                      shoulder: 4.1, shoulderWidth: 1.2)),
            .init(CharacteristicCurve(dMin: 0.58, gamma: 0.65, toe: -1.25, toeWidth: 0.22,
                                      shoulder: 4.0, shoulderWidth: 1.2)),
            .init(CharacteristicCurve(dMin: 0.85, gamma: 0.65, toe: -1.25, toeWidth: 0.20,
                                      shoulder: 3.9, shoulderWidth: 1.25)),
        ]
        let paper = FilmStockDefinition.CurveSpec(
            CharacteristicCurve(dMin: 0.07, gamma: 2.6, toe: -0.52, toeWidth: 0.16,
                                shoulder: 0.42, shoulderWidth: 0.14))
        return FilmStockDefinition(
            schemaVersion: 2,
            id: genericColorNegativeID,
            name: "Generic Color Negative",
            subtitle: "Generic C-41 masked negative",
            sensitivity: [
                [0.92, 0.08, 0.0],
                [0.20, 0.73, 0.07],
                [0.0, 0.02, 0.98],
            ],
            spectral: .separatedBase(layerSensitivity: layerSensitivity,
                                     imageDyeDensity: dyes,
                                     minimumDensity: baseMask),
            curves: curves,
            flare: 0.008,
            emulsionDiffusionMM: [0.004, 0.003, 0.0024],
            couplerInhibition: [[0, 0, 0], [0, 0, 0], [0, 0, 0]],
            couplerDiffusionMM: 0.05,
            grainStrength: 0.01,
            grainSizeMM: 0.005,
            grainLayerWeights: [0.7, 1.0, 1.35],
            crystalGrainPopulation: CrystalGrainPopulation(radiusSpan: 6,
                                                           sublayerShares: [0.25, 0.25, 0.25, 0.25],
                                                           coatingDensityScale: 1),
            halationStrength: [0.04, 0.015, 0.006],
            paperCurve: paper,
            isMonochrome: false,
            isReversal: false
        )
    }

    private static func buildGenericMonochromeDefinition() -> FilmStockDefinition {
        // Matches film_scanner.cpp buildGenericFilmMaterial(MonochromeSilver):
        // flat 0.15 base mask + gently sloped neutral silver absorption (1.0 -> 0.85 across 380..780 nm).
        let rawSilver: [Float] = (0..<SpectralGrid.count).map { w in
            1.0 - 0.15 * (Float(w) / Float(SpectralGrid.count - 1))
        }
        let peak = rawSilver.max() ?? 1
        let unitSilver = rawSilver.map { $0 / max(peak, 1e-6) }
        let thirdSilver = unitSilver.map { $0 / 3.0 }
        let baseMask = [Float](repeating: 0.15, count: SpectralGrid.count)
        let panchro: [Float] = SpectralGrid.wavelengths.map { wl in
            // Broad panchromatic film sensitivity across visible wavelengths.
            let blue = exp(-0.5 * pow((wl - 450) / 55, 2))
            let green = exp(-0.5 * pow((wl - 545) / 60, 2))
            let red = exp(-0.5 * pow((wl - 635) / 48, 2))
            return max(0.001, 0.30 * red + 0.33 * green + 0.37 * blue)
        }
        let curve = FilmStockDefinition.CurveSpec(
            CharacteristicCurve(dMin: 0.15, gamma: 0.65, toe: -1.1, toeWidth: 0.28,
                                shoulder: 2.6, shoulderWidth: 0.4))
        let paper = FilmStockDefinition.CurveSpec(
            CharacteristicCurve(dMin: 0.05, gamma: 2.8, toe: -0.48, toeWidth: 0.15,
                                shoulder: 0.40, shoulderWidth: 0.13))
        return FilmStockDefinition(
            schemaVersion: 2,
            id: genericMonochromeNegativeID,
            name: "Generic B&W Negative",
            subtitle: "Generic monochrome silver negative",
            sensitivity: [
                [0.30, 0.33, 0.37],
                [0.30, 0.33, 0.37],
                [0.30, 0.33, 0.37],
            ],
            spectral: .separatedBase(layerSensitivity: [panchro, panchro, panchro],
                                     imageDyeDensity: [thirdSilver, thirdSilver, thirdSilver],
                                     minimumDensity: baseMask),
            curves: [curve, curve, curve],
            flare: 0.008,
            emulsionDiffusionMM: [0.0025, 0.0025, 0.0025],
            couplerInhibition: [[0, 0, 0], [0, 0, 0], [0, 0, 0]],
            couplerDiffusionMM: 0,
            grainStrength: 0.008,
            grainSizeMM: 0.005,
            grainLayerWeights: [1.0, 1.0, 1.0],
            crystalGrainPopulation: CrystalGrainPopulation(radiusSpan: 6,
                                                           sublayerShares: [0.25, 0.25, 0.25, 0.25],
                                                           coatingDensityScale: 1),
            halationStrength: [0.02, 0.02, 0.02],
            paperCurve: paper,
            isMonochrome: true,
            isReversal: false
        )
    }
}
