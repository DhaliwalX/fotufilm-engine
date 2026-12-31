import Foundation

/// The print stocks the engine ships.
///
/// Each descriptor reads its datasheet values from the generated `…Spectra` file named in it.
/// Those files are written by the calibration extractors and must not be edited by hand; this
/// file holds everything that is not generated. See docs/print-stocks.md.
extension PrintStock {
    /// Parametric spectral reflectance of a TiO₂-pigmented photographic paper support on
    /// `SpectralGrid`: rutile/gelatin UV rolloff near 406 nm, optional stilbene optical-brightener
    /// fluorescence lift around 442 nm, and visible base whiteness + warm/cool spectral tilt.
    private static func paperBaseReflectance(body: Float, warmSlope: Float,
                                             brightener: Float) -> [Float] {
        SpectralGrid.wavelengths.map { nm in
            let uvPass = 1 / (1 + exp(-(nm - 406) / 6.5))
            let oba = brightener * exp(-0.5 * pow((nm - 442) / 14, 2))
            let tilt = warmSlope * min(max((nm - 550) / 150, -1), 1)
            let visible = body + tilt + oba
            return min(max(0.28 + (visible - 0.28) * uvPass, 0.05), 0.98)
        }
    }

    private static let ektacolorEdgeBase = paperBaseReflectance(
        body: 0.896, warmSlope: 0.012, brightener: 0.010)
    private static let enduraPremierBase = paperBaseReflectance(
        body: 0.892, warmSlope: 0.022, brightener: 0.002)
    private static let crystalArchiveBase = paperBaseReflectance(
        body: 0.900, warmSlope: -0.008, brightener: 0.032)
    private static let ilfochromePolyesterBase = paperBaseReflectance(
        body: 0.914, warmSlope: 0.000, brightener: 0.008)

    /// KODAK EKTACOLOR EDGE Paper (E-7020), measured. Its spectra also stand in wherever an
    /// output needs a neutral visual judge but has no dyes of its own.
    static let ektacolorEdge = PrintStock(
        name: "Kodak Ektacolor Edge Paper",
        detail: "Kodak photo paper with a slightly warm color balance.",
        process: .photoPaper,
        curves: [EktacolorEdgeCurves.red, EktacolorEdgeCurves.green, EktacolorEdgeCurves.blue],
        spectra: Spectra(dyeDensity: PrintPaperSpectra.dyeDensity,
                         neutralAmounts: PrintPaperSpectra.neutralAmounts,
                         layerSensitivity: PrintPaperSpectra.layerSensitivity,
                         process: .photoPaper,
                         baseReflectance: ektacolorEdgeBase))

    /// KODAK PROFESSIONAL ENDURA Premier Paper (E-4070), measured.
    static let enduraPremier = PrintStock(
        name: "Kodak Professional Endura Premier Paper",
        detail: "Kodak photo paper with saturated colors and deep blacks.",
        process: .photoPaper,
        curves: [EnduraPremierPaperSpectra.redCurve, EnduraPremierPaperSpectra.greenCurve,
                 EnduraPremierPaperSpectra.blueCurve],
        spectra: Spectra(dyeDensity: EnduraPremierPaperSpectra.dyeDensity,
                         neutralAmounts: EnduraPremierPaperSpectra.neutralAmounts,
                         layerSensitivity: EnduraPremierPaperSpectra.layerSensitivity,
                         process: .photoPaper,
                         baseReflectance: enduraPremierBase))

    /// Fujicolor Crystal Archive Type CA (AF3-0250U2), measured.
    ///
    /// AF3-0250U2 provides no characteristic curve. All three records use the Ektacolor Edge
    /// green record rather than assigning unmeasured Kodak red/blue differences to Fuji paper.
    static let crystalArchive = PrintStock(
        name: "Fujicolor Crystal Archive Paper Type CA",
        detail: "Fujifilm photo paper with a cooler color balance than Ektacolor Edge.",
        process: .photoPaper,
        curves: Array(repeating: EktacolorEdgeCurves.green, count: 3),
        spectra: Spectra(dyeDensity: CrystalArchivePaperSpectra.dyeDensity,
                         neutralAmounts: CrystalArchivePaperSpectra.neutralAmounts,
                         layerSensitivity: CrystalArchivePaperSpectra.layerSensitivity,
                         process: .photoPaper,
                         baseReflectance: crystalArchiveBase))

    /// KODAK VISION Color Print Film 2383 (H-1-2383), measured. Setup aims from the sheet's
    /// LAD section; sensitivity measured at a gross density of 1.0.
    static let vision2383 = PrintStock(
        name: "Kodak Vision Color Print Film 2383",
        detail: "Kodak cinema print film with stronger contrast than photo paper.",
        process: .releasePrintFilm,
        curves: [Vision2383PrintSpectra.redCurve, Vision2383PrintSpectra.greenCurve,
                 Vision2383PrintSpectra.blueCurve],
        spectra: Spectra(dyeDensity: Vision2383PrintSpectra.dyeDensity,
                         layerSensitivity: Vision2383PrintSpectra.layerSensitivity,
                         process: .releasePrintFilm),
        releaseSetup: ReleaseSetup(ladStatusA: SIMD3(1.09, 1.06, 1.03),
                                   sensitivityAboveMinimum: false))

    /// KODAK VISION Premier Color Print Film 2393 (H-1-2393t), measured. Setup aims from the
    /// sheet's LAD section; sensitivity measured at a gross density of 1.0.
    ///
    /// Its dyes are partitioned without a `neutralAmounts` multiply for the same reason 2383's
    /// are: the sheet draws them at the amounts that already make a neutral, and solving its
    /// printed neutral for those amounts returns 1.00, 1.00 and 1.07 of them.
    static let vision2393 = PrintStock(
        name: "Kodak Vision Premier Color Print Film 2393",
        detail: "Kodak cinema print film with deeper blacks and stronger color than 2383, but less shadow detail.",
        process: .releasePrintFilm,
        curves: [Vision2393PrintSpectra.redCurve, Vision2393PrintSpectra.greenCurve,
                 Vision2393PrintSpectra.blueCurve],
        spectra: Spectra(dyeDensity: Vision2393PrintSpectra.dyeDensity,
                         layerSensitivity: Vision2393PrintSpectra.layerSensitivity,
                         process: .releasePrintFilm),
        releaseSetup: ReleaseSetup(ladStatusA: SIMD3(1.09, 1.06, 1.03),
                                   sensitivityAboveMinimum: false))

    /// FUJIFILM ETERNA-CP Color Positive Film 3513DI, measured. Setup aims from the brochure's
    /// "Aim Print Density"; Fuji states its sensitivity at 1.0 above minimum density.
    ///
    /// Fujifilm draws its three records apart along the exposure axis and prints no absolute
    /// exposure at all, so only their shapes are read. The engine anchors each record at its
    /// own midpoint, which is what makes that enough — see the extractor's note. The dye traces
    /// are kept as published: the held-out Gray requires a negative residual intercept, which is
    /// unresolved source inconsistency, not evidence of a physical neutral-forming dye ratio.
    static let eternaCP = PrintStock(
        name: "Fujifilm ETERNA-CP Color Positive Film 3513DI",
        detail: "Fujifilm cinema print film with a cooler color balance and softer contrast than Kodak print films.",
        process: .releasePrintFilm,
        curves: [EternaCPPrintSpectra.cyanCurve, EternaCPPrintSpectra.magentaCurve,
                 EternaCPPrintSpectra.yellowCurve],
        spectra: Spectra(dyeDensity: EternaCPPrintSpectra.dyeDensity,
                         layerSensitivity: EternaCPPrintSpectra.layerSensitivity,
                         process: .releasePrintFilm),
        releaseSetup: ReleaseSetup(ladStatusA: SIMD3(1.10, 1.05, 1.05),
                                   sensitivityAboveMinimum: true))

    /// EASTMAN EXR Color Print Film 5386 (H-1-5386, February 1999), measured. Setup aims from
    /// the sheet's LAD section; sensitivity measured at a density of 1.0, as Kodak labels it.
    ///
    /// The release print 2383 replaced. Its dyes are drawn at the amounts that form the
    /// sheet's visual neutral, which solves back to 1.00, 1.01 and 0.99 of them.
    static let exr5386 = PrintStock(
        name: "Kodak EXR Color Print Film 5386",
        detail: "Kodak's 1990s cinema print film, before Vision, with lighter blacks than 2383.",
        process: .releasePrintFilm,
        curves: [EXR5386PrintSpectra.redCurve, EXR5386PrintSpectra.greenCurve,
                 EXR5386PrintSpectra.blueCurve],
        spectra: Spectra(dyeDensity: EXR5386PrintSpectra.dyeDensity,
                         layerSensitivity: EXR5386PrintSpectra.layerSensitivity,
                         process: .releasePrintFilm),
        releaseSetup: ReleaseSetup(ladStatusA: SIMD3(1.10, 1.06, 1.03),
                                   sensitivityAboveMinimum: false))

    /// AGFA PRINT CP30 Colour Print Film (Technical Data, 17 October 2011), measured. Setup
    /// aims from the sheet's "Laboratory aimdensity values".
    ///
    /// The sheet states no density criterion for its spectral sensitivity, so it is read at a
    /// gross density of 1.0 like Kodak's. Its dyes are drawn at the amounts that form a 3.0 D
    /// neutral; the engine unmixes through the same dyes, so their scale cancels.
    static let agfaCP30 = PrintStock(
        name: "Agfa CP30 Colour Print Film",
        detail: "Agfa cinema print film with deep, neutral blacks.",
        process: .releasePrintFilm,
        curves: [AgfaCP30PrintSpectra.redCurve, AgfaCP30PrintSpectra.greenCurve,
                 AgfaCP30PrintSpectra.blueCurve],
        spectra: Spectra(dyeDensity: AgfaCP30PrintSpectra.dyeDensity,
                         layerSensitivity: AgfaCP30PrintSpectra.layerSensitivity,
                         process: .releasePrintFilm),
        releaseSetup: ReleaseSetup(ladStatusA: SIMD3(1.15, 1.05, 1.05),
                                   sensitivityAboveMinimum: false))

    /// FUJICOLOR POSITIVE FILM ETERNA-CP 3521XD (KB-0707E, November 2007), characteristic
    /// curves and Aim Print Density measured.
    ///
    /// Fujifilm publishes no spectra for 3521XD. It borrows 3513DI's dye and sensitivity
    /// spectra, the same maker's ETERNA-CP in the same process and printer setup, and with them
    /// 3513DI's statement that sensitivity is measured at 1.0 above minimum density. Its own
    /// sheet supplies the deeper tone scale it is sold on.
    static let eternaCP3521XD = PrintStock(
        name: "Fujifilm ETERNA-CP Color Positive Film 3521XD",
        detail: "Fujifilm cinema print film with deeper blacks and more shadow contrast than ETERNA-CP 3513DI.",
        process: .releasePrintFilm,
        curves: [EternaCP3521XDPrintSpectra.redCurve, EternaCP3521XDPrintSpectra.greenCurve,
                 EternaCP3521XDPrintSpectra.blueCurve],
        spectra: PrintStock.eternaCP.spectra,
        releaseSetup: ReleaseSetup(ladStatusA: SIMD3(1.10, 1.05, 1.05),
                                   sensitivityAboveMinimum: true))

    /// KODAK Black-and-White Print Film 2302 (H-1-2302), measured. The sheet publishes no LAD aim.
    static let kodak2302 = PrintStock(
        name: "Kodak Black-and-White Print Film 2302",
        detail: "Kodak cinema print film for black-and-white negatives, with deep blacks and strong contrast.",
        process: .silverPrintFilm,
        curves: Array(repeating: Kodak2302PrintSpectra.curve, count: 3),
        spectra: Spectra(silverSensitivity: Kodak2302PrintSpectra.sensitivity))

    /// Ilfochrome Classic CPS.1K (Cibachrome), normal contrast. See `IlfochromeCurves`.
    static let ilfochromeCPS1K = PrintStock(
        name: "Ilfochrome Classic CPS.1K (Cibachrome)",
        detail: "Normal-contrast positive paper for slide film. Approximate color response; more paper exposure lightens the print.",
        process: .positivePaper,
        curves: Array(repeating: IlfochromeCurves.normal, count: 3),
        spectra: PrintStock.ektacolorEdge.spectra.withBaseReflectance(ilfochromePolyesterBase))

    /// Ilfochrome Classic CLM.1K (Cibachrome), medium contrast. See `IlfochromeCurves`.
    static let ilfochromeCLM1K = PrintStock(
        name: "Ilfochrome Classic CLM.1K (Cibachrome)",
        detail: "Medium-contrast positive paper for slide film, softer than CPS.1K. Approximate color response.",
        process: .positivePaper,
        curves: Array(repeating: IlfochromeCurves.medium, count: 3),
        spectra: PrintStock.ektacolorEdge.spectra.withBaseReflectance(ilfochromePolyesterBase))
}

/// KODAK EKTACOLOR EDGE records from E-7020 page 3, fitted by `extract_fit.py`, each named
/// by the label printed beside its end: green is the top curve at log E 0, blue the bottom.
/// RMS errors are 0.0129 D green, 0.0116 D red, and 0.0036 D blue. Green's worst, 0.077 D,
/// is past log E -0.4, where the sheet keeps rising to 2.37 D and one shoulder levels at
/// 2.30. Red and green use the smallest gamma within 0.0005 D of the degenerate fit minimum.
enum EktacolorEdgeCurves {
    static let green = CharacteristicCurve(
        dMin: 0.094, gamma: 8.5,
        toe: -1.493, toeWidth: 0.154, shoulder: -1.234, shoulderWidth: 0.184)
    static let red = CharacteristicCurve(
        dMin: 0.089, gamma: 9.5,
        toe: -1.480, toeWidth: 0.142, shoulder: -1.253, shoulderWidth: 0.153)
    static let blue = CharacteristicCurve(
        dMin: 0.051, gamma: 5.851,
        toe: -1.541, toeWidth: 0.145, shoulder: -1.182, shoulderWidth: 0.152)
}

/// Ilford TDS 307US (August 2003), p. 1: CPS.1K has visual density range 2.0
/// and mid-tone contrast 1.40; CLM.1K has 2.05 and 1.15. The sheet does not
/// publish channel curves, dye spectra or layer sensitivities. Use equal records,
/// a soft toe/shoulder approximation and explicitly provisional RA-4 receiver spectra.
/// No claim is made to measured Ilfochrome color or a separate Cibachrome emulsion.
/// https://www.bonavolta.ch/hobby/files/Ilfochrome_CPS_CLM_E.pdf
enum IlfochromeCurves {
    static let normal = curve(range: 2.0, contrast: 1.40)
    static let medium = curve(range: 2.05, contrast: 1.15)

    private static func curve(range: Float, contrast: Float) -> CharacteristicCurve {
        // A symmetric soft toe/shoulder with width 10% of their separation. Correct the
        // asymptotic gamma so the actual center slope equals the published mid-tone value.
        let gamma = contrast / tanh(Float(2.5))
        let span = range / gamma
        return CharacteristicCurve(dMin: 0, gamma: gamma,
            toe: -span / 2, toeWidth: span / 10,
            shoulder: span / 2, shoulderWidth: span / 10)
    }
}
