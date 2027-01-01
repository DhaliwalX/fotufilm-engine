import Foundation

/// A film gauge.
public struct FilmFormat: Sendable, Equatable {
    public var name: String
    /// Height of the exposed frame in millimeters — the frame's short side
    /// (e.g. 24 for the 36x24 mm 135 frame).
    public var frameHeightMM: Float
    /// Long side divided by short side for the exposed image area.
    public var frameAspectRatio: Float
    /// The support this gauge is coated on.
    public var base: FilmBase

    public init(name: String, frameHeightMM: Float,
                frameAspectRatio: Float = 3.0 / 2.0,
                base: FilmBase = .acetate(thicknessMM: 0.13)) {
        self.name = name
        self.frameHeightMM = frameHeightMM
        self.frameAspectRatio = frameAspectRatio
        self.base = base
    }

    /// Frame diagonal in millimetres, used as the default focal length when source metadata is
    /// absent. Diffusion halo size on film is `focal length × scattering angle`.
    public var normalFocalLengthMM: Float {
        frameHeightMM * (1 + frameAspectRatio * frameAspectRatio).squareRoot()
    }

    /// Motion-picture camera negative is coated on acetate safety base of
    /// about 0.0053 inch, whatever the gauge.
    private static let cineBase = FilmBase.acetate(thicknessMM: 0.135)

    /// Whether this gauge is a motion-picture camera negative rather than a still frame: what
    /// decides whether the film is transferred to video or printed on paper.
    public var isMotionPicture: Bool { base == Self.cineBase }

    /// Standard (Regular) 8 motion picture frame (4.88 x 3.68 mm).
    public static let standard8 = FilmFormat(name: "Standard 8", frameHeightMM: 3.68,
                                             frameAspectRatio: 4.88 / 3.68,
                                             base: cineBase)
    /// Super 8 motion picture frame (5.79 x 4.01 mm).
    public static let super8 = FilmFormat(name: "Super 8", frameHeightMM: 4.0,
                                          frameAspectRatio: 5.79 / 4.01,
                                          base: cineBase)
    /// Super 16 motion picture frame (~12.5 x 7.4 mm). Its id stays "16mm", which saved edits name.
    public static let sixteenMM = FilmFormat(name: "Super 16", frameHeightMM: 7.4,
                                             frameAspectRatio: 12.5 / 7.4,
                                             base: cineBase)
    /// Standard 16 motion picture frame (10.26 x 7.49 mm).
    public static let standard16 = FilmFormat(name: "16mm", frameHeightMM: 7.49,
                                              frameAspectRatio: 10.26 / 7.49,
                                              base: cineBase)
    /// 35mm Academy motion picture frame (21.95 x 16.00 mm).
    public static let academy35 = FilmFormat(name: "35mm Academy", frameHeightMM: 16,
                                             frameAspectRatio: 21.95 / 16.0,
                                             base: cineBase)
    /// Super 35 motion picture frame (24.9 x 18.7 mm).
    public static let super35 = FilmFormat(name: "35mm motion (Super 35)",
                                           frameHeightMM: 18.7,
                                           frameAspectRatio: 24.9 / 18.7,
                                           base: cineBase)
    /// 65mm five-perforation motion picture frame (52.48 x 23.01 mm).
    public static let sixtyFiveMM = FilmFormat(name: "65mm motion", frameHeightMM: 23.01,
                                               frameAspectRatio: 52.48 / 23.01,
                                               base: cineBase)
    /// 135 still frame (36 x 24 mm).
    public static let still35 = FilmFormat(name: "35mm still", frameHeightMM: 24,
                                           frameAspectRatio: 36.0 / 24.0,
                                           base: .acetate(thicknessMM: 0.13))
    /// 120 roll film, 6x6 frame (56 x 56 mm).
    public static let mediumFormat120 = FilmFormat(
        name: "120 medium format (6x6)", frameHeightMM: 56,
        frameAspectRatio: 1,
        base: .acetate(thicknessMM: 0.10))
    /// 4x5 inch sheet film (~120 x 95 mm image area).
    public static let largeFormat4x5 = FilmFormat(
        name: "4x5 large format", frameHeightMM: 95,
        frameAspectRatio: 120.0 / 95.0,
        base: .estar(thicknessMM: 0.19))

    /// An integral instant sheet.
    private static let instaxSheet = FilmBase.estar(thicknessMM: 0.10)

    /// instax mini image area, 62 x 46 mm.
    public static let instaxMini = FilmFormat(name: "instax mini",
                                              frameHeightMM: 46,
                                              frameAspectRatio: 62.0 / 46.0,
                                              base: instaxSheet)
    /// instax SQUARE image area, 62 x 62 mm.
    public static let instaxSquare = FilmFormat(name: "instax SQUARE",
                                                frameHeightMM: 62,
                                                frameAspectRatio: 1,
                                                base: instaxSheet)
    /// instax wide image area, 62 x 99 mm.
    public static let instaxWide = FilmFormat(name: "instax wide",
                                              frameHeightMM: 62,
                                              frameAspectRatio: 99.0 / 62.0,
                                              base: instaxSheet)

    /// Ordered list (smallest gauge first) keyed by CLI/UI identifier.
    public static let presets: [(id: String, format: FilmFormat)] = [
        ("8mm", .standard8),
        ("super8", .super8),
        ("16mm", .sixteenMM),
        ("standard16", .standard16),
        ("academy35", .academy35),
        ("super35", .super35),
        ("65mm", .sixtyFiveMM),
        ("35mm", .still35),
        ("instaxmini", .instaxMini),
        ("120", .mediumFormat120),
        ("instaxsquare", .instaxSquare),
        ("instaxwide", .instaxWide),
        ("4x5", .largeFormat4x5),
    ]

    public static func preset(id: String) -> FilmFormat? {
        presets.first { $0.id == id }?.format
    }

    /// Default gauge when neither the user, source metadata, nor stock specifies one.
    public static let houseDefaultID = "35mm"

    /// Returns the stock's declared gauge, or the 35 mm default when absent or invalid.
    public static func nativeID(forStockID id: String) -> String {
        guard let named = FilmStock.presetDefinitions[id]?.nativeFormatID,
              preset(id: named) != nil else { return houseDefaultID }
        return named
    }

    /// `nativeID(forStockID:)` resolved to the format itself.
    public static func native(forStockID id: String) -> FilmFormat {
        preset(id: nativeID(forStockID: id)) ?? .still35
    }

    /// Camera-negative gauges eligible for automatic sensor matching, ordered by size. Integral
    /// instant formats are excluded because frame height does not identify them. Super 8 is excluded
    /// to prevent phone crops from changing the inferred gauge; small sensors map to 16 mm and report
    /// the difference through `gaugeStretch`.
    public static let sensorMatchIDs = ["16mm", "super35", "35mm", "120", "4x5"]

    /// Returns the gauge with the nearest frame-height ratio. Ratio distance treats half-size and
    /// double-size frames symmetrically and matches the `pxPerMM` scaling used by spatial stages.
    public static func nearest(toFrameHeightMM height: Float) -> (id: String, format: FilmFormat) {
        let candidates = sensorMatchIDs.compactMap { id in
            preset(id: id).map { (id: id, format: $0) }
        }
        guard height > 0, let first = candidates.first else {
            return (houseDefaultID, .still35)
        }
        return candidates.min { a, b in
            distance(height, a.format.frameHeightMM) < distance(height, b.format.frameHeightMM)
        } ?? first
    }

    /// How far apart two frame heights are, counted in enlargement: the factor between them,
    /// whichever way round it falls.
    private static func distance(_ measured: Float, _ gauge: Float) -> Float {
        gauge > 0 ? max(measured / gauge, gauge / measured) : .infinity
    }

    /// The gauge a develop runs on: the one asked for by hand, else the standard gauge nearest the
    /// frame the camera exposed where the file measured it, else the gauge the film is known on.
    ///
    /// The camera's frame is a fact about this picture and the film's gauge is a default for want of
    /// one, so the fact wins; a choice wins over both, including a stale choice, which falls back to
    /// the film rather than to the sensor because it was still a choice.
    ///
    /// The frame is rounded to a gauge rather than used as one. A sensor's exact millimetres are a
    /// size no film was ever cut to, and naming one would put a gauge in the picker that cannot be
    /// chosen, previewed or compared; matching means the automatic answer is the same object the
    /// user gets by picking that gauge by hand, base and all, and the two routes cannot drift.
    public static func resolved(chosenID: String?, sensor: SensorFrame?,
                                stockID: String) -> FilmFormat {
        let stockGauge = native(forStockID: stockID)
        if let chosenID { return preset(id: chosenID) ?? stockGauge }
        guard let sensor else { return stockGauge }
        return sensor.gauge.format
    }

    /// Physical base support overrides for the Vogel halation solver when the chosen gauge uses
    /// a different support than the stock's native format (for example 120 roll film on 100 um
    /// clear triacetate or 4x5 sheet film on 190 um clear ESTAR, versus 35 mm monochrome on
    /// 130 um grey bulk base). Returns all zeros (`StockNative`) when the format shares the
    /// stock's native support or for integral reflection prints.
    public func vogelSupportOverrides(
        for stock: FilmStock,
        stockID: String? = nil
    ) -> (thicknessUM: Float, refractiveIndex: Float, supportMode: UInt32) {
        guard !stock.isReflectionPrint else { return (0, 0, 0) }
        let resolvedID = stockID
            ?? FilmStock.presetDefinitions.first(where: { $0.value.name == stock.name })?.key
        let nativeFormat = resolvedID.map { FilmFormat.native(forStockID: $0) } ?? .still35
        if base == nativeFormat.base {
            return (0, 0, 0)
        }
        let thicknessUM = max(base.thicknessMM * 1000.0, 0.0)
        let refractiveIndex = base.refractiveIndex > 1.0 ? base.refractiveIndex : 0.0
        let supportMode: UInt32
        if stock.isMonochrome {
            if frameHeightMM >= 50.0 {
                // 120 roll and 4x5 sheet B&W switch from 35 mm grey base to clear base + rear AH dye.
                supportMode = 1
            } else if frameHeightMM <= 25.0 {
                // 35 mm / cine monochrome uses grey-dyed bulk safety base.
                supportMode = 2
            } else {
                supportMode = 0
            }
        } else {
            // Color stocks preserve their backing architecture while adopting the gauge's slab thickness/index.
            supportMode = 0
        }
        return (thicknessUM, refractiveIndex, supportMode)
    }
}
