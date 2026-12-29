import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// What the web editor asks a native host to develop: the saved edit, and the film settings the
/// editor has already resolved against the stock.
///
/// The film settings are read exactly as a browser profile request reads them. The light and
/// colour sliders, which the browser engine writes into its own configuration, become the catalogue
/// controls they stand for, so a native host develops the edit through `EditDocument` like every
/// other surface.
public struct WebNativeEdit: Decodable {
    /// The film settings: `profileRequest` in the render request.
    public struct Settings: Decodable {
        public var controls: [String: WebProfileRequest.Value]?
        public var format: String?
        public var medium: String?
        public var filters: [String]?
        public var filterMetering: String?
        public var sceneKelvin: Float?
    }

    /// The parts of the saved edit that are not film settings.
    public struct Edit: Decodable {
        public var stock: String?
        public var params: [String: Double]?
        public var gradeSpace: Bool?
        public var localTone: Bool?
        /// New Grain Pattern: 0 keeps the film's own pattern.
        public var seed: UInt32?
        /// Legacy or Layered Transport, which the editor keeps beside the film settings.
        public var halationModel: String?
        /// Set on a scanned negative: how the scan is read as the edit's film.
        public var negative: Negative?
        /// Optional user-selected normalized metering box `[x, y, w, h]` in `0...1` of the framed
        /// output picture (`w >= 0.02`, `h >= 0.02`), driving Vogel Stage 1 `PrintMeterGrid`.
        public var meterRegion: [Double]?

        /// Validated normalized metering box `[x, y, w, h]` in `0...1`, or nil if unset/invalid.
        public var validatedMeterRegion: SIMD4<Float>? {
            guard let r = meterRegion, r.count == 4, r.allSatisfy(\.isFinite) else { return nil }
            let x = min(max(r[0], 0), 1)
            let y = min(max(r[1], 0), 1)
            let w = min(max(r[2], 0), 1 - x)
            let h = min(max(r[3], 0), 1 - y)
            guard w >= 0.02, h >= 0.02 else { return nil }
            return SIMD4<Float>(Float(x), Float(y), Float(w), Float(h))
        }
    }

    /// A scanned negative's reading the editor keeps: the clear film it is measured against and
    /// the light source it was scanned on. The film is the edit's own. The phone keeps the same
    /// reading on its own edits (`EditState.negative`).
    public struct Negative: Codable, Equatable, Sendable {
        /// The lens the film was exposed through, which nothing in a scan names: the profile
        /// chosen for it and the setting it was used at, then the sliders, as `LensAdjustment`.
        public struct FilmLens: Codable, Equatable, Sendable {
            public var enabled: Bool
            public var profileID: String?
            /// The profile's strength, nil for all of it.
            public var amount: Float?
            public var focalLength: Float?
            /// Nil where it is not known: a profile measured at several then corrects no
            /// vignetting, which is what the aperture decides.
            public var aperture: Float?
            public var distortion: Double?
            public var vignetting: Double?
            public var redCyan: Double?
            public var blueYellow: Double?

            public init(enabled: Bool = true, profileID: String? = nil, amount: Float? = nil,
                        focalLength: Float? = nil, aperture: Float? = nil,
                        distortion: Double? = nil, vignetting: Double? = nil,
                        redCyan: Double? = nil, blueYellow: Double? = nil) {
                self.enabled = enabled
                self.profileID = profileID
                self.amount = amount
                self.focalLength = focalLength
                self.aperture = aperture
                self.distortion = distortion
                self.vignetting = vignetting
                self.redCyan = redCyan
                self.blueYellow = blueYellow
            }

            public var adjustment: LensAdjustment {
                LensAdjustment(distortion: distortion ?? 0, vignetting: vignetting ?? 0,
                               redCyan: redCyan ?? 0, blueYellow: blueYellow ?? 0)
            }
        }

        /// Clear film sampled from the scan, as linear Rec. 2020 scan RGB; nil estimates it from
        /// the thinnest film of the scan.
        public var border: [Float]?
        /// A photograph of the bare light source the scan was made on (`NegativeLightFrame`).
        public var lightFrame: String?
        /// The colour of the roll the frame is balanced on, nil for its own
        /// (`ApproximateNegativeScan.RollBalance`).
        public var roll: ApproximateNegativeScan.RollBalance?
        /// How far the reading undoes the crosstalk between the scan's channels and the film's
        /// dyes (`NegativeScanCrosstalk.range`); nil reads each record from its own channel.
        public var crosstalk: Float?
        /// The light the scan was made under (`NegativeScanCrosstalk.Light`); nil is white light.
        public var scanLight: NegativeScanCrosstalk.Light?
        /// How untagged integer scans are decoded (`ApproximateNegativeScan.ScanEncoding`); nil is `.auto`.
        public var scanEncoding: ApproximateNegativeScan.ScanEncoding?
        /// Which reading the edit was made with, so a saved edit keeps printing as it did: nil is
        /// the first, which balances each channel's gain on the densest end; `currentReading`
        /// reads the film through the scan's light and camera (`NegativeScanModel`) and balances
        /// by an exposure (`ApproximateNegativeScan.balance(stock:setup:separation:mode:tones:roll:)`).
        /// There `crosstalk` is how far the reading separates the dyes, nil all the way, and
        /// `roll` is what the roll measured, whichever way the frame is balanced.
        public var reading: Int?
        /// What took the scan (`NegativeScanSetup.Camera.name`); nil is the camera its file names.
        public var camera: String?
        /// What the frame is balanced on; nil is its roll once one is measured with the average
        /// its frames come to, and its own tones until then (`balanceMode`).
        public var balance: ApproximateNegativeScan.BalanceMode?
        /// Something neutral picked on the scan, as linear Rec. 2020 scan RGB like `border`; nil
        /// balances a frame on its average, or else its densest end.
        public var neutral: [Float]?
        /// Optional second (shadow) neutral picked on the scan, linear Rec. 2020 scan RGB, for
        /// 2-point crossover slope solving alongside `neutral`.
        public var shadowNeutral: [Float]?
        /// What `border` represents: clear unexposed film rebate (default / nil) or the
        /// unobstructed bare backlight (`backlight`), from which the stock's base+mask is removed.
        public var borderAnchor: ApproximateNegativeScan.BorderAnchor?
        /// Balance strength in `0…1` (nil is 1, full neutralization; 0 preserves full scene light).
        public var balanceStrength: Float?
        /// Manual per-channel red density slope multiplier relative to green (`0.7…1.3`, nil = 1).
        public var redSlope: Float?
        /// Manual per-channel blue density slope multiplier relative to green (`0.7…1.3`, nil = 1).
        public var blueSlope: Float?
        /// Auto-timing metering strategy for print white placement (nil = `.standard`).
        public var timing: ApproximateNegativeScan.TimingMode?
        /// User-selected minimum linked luminance net density over clear film base (`-1.25…2.5 D`, nil = auto).
        public var dMin: Float?
        /// User-selected maximum linked luminance net density over clear film base (`0.05…3.5 D`, nil = auto).
        public var dMax: Float?
        /// User-selected linked luminance midtone gamma (`0.4…2.5`, nil = `1.0` linear).
        public var dGamma: Float?
        /// Optional Lightroom-style monotone cubic tone curves (`[[x, y], ...]` in `0…1`).
        public var dCurve: [[Float]]?
        public var dRedCurve: [[Float]]?
        public var dGreenCurve: [[Float]]?
        public var dBlueCurve: [[Float]]?
        /// The scan's stray light as a share of the frame's average light
        /// (`ApproximateNegativeScan.flareShares`); nil measures it from the holder where the scan
        /// shows one, and takes none off otherwise. The first reading takes none off.
        public var flare: Float?
        /// Optional per-channel stray light shares `[R, G, B]` (each in `flareShares`) for uneven
        /// orange-mask veiling glare; when set, overrides scalar `flare` per channel.
        public var flareRGB: [Float]?
        /// How strong the scan's densities read (`ApproximateNegativeScan.strengthRange`):
        /// what every density over the clear film is multiplied by before the film is read;
        /// nil is one, the scan as it measures. The first reading takes none.
        public var density: Float?
        /// Density-space opponent-chroma noise reduction (`0…1`, nil is 0 / off).
        public var chromaDenoise: Float?
        /// Density-space edge-preserving luminance grain smoothing (`0…1`, nil is 0 / off).
        public var lumaDenoise: Float?
        /// Edge & texture protection for scan noise cleanup (`0…1`, nil is 0.5 / balanced).
        public var denoiseDetail: Float?
        /// Spatial grain/blotch reach for scan noise cleanup (`0…1`, nil is 0.5 / medium).
        public var denoiseSize: Float?
        /// The picture's area on the scan, picked by its four corners: top left, top right,
        /// bottom right and bottom left, each a unit point of the oriented frame, as a
        /// four-corner crop is kept. The frame's measures read all of it and nothing else,
        /// whatever the frame is cropped to; nil reads the central 80% of the cropped frame
        /// (`pictureArea`).
        public var area: [[Double]]?
        /// The film camera's lens, corrected after the one the scan was photographed through;
        /// nil corrects none.
        public var filmLens: FilmLens?
        /// Opt-in quad-based HDR clamping for the outer frame (holder, chamfer bevel, rebate, and
        /// edge lettering outside `pictureArea` / `NegativeFrameBoundary.pictureQuad`). Default off.
        public var clampOuterFrameHDR: Bool?
        /// What an app keeps with the reading that the engine carries, saves and undoes without
        /// reading, by the app's own key, as `NegativeScanRecipe.attachments` does.
        public var attachments: [String: Data] = [:]

        /// The reading new scans are made with.
        public static let currentReading = 2

        public init(border: [Float]? = nil, lightFrame: String? = nil,
                    roll: ApproximateNegativeScan.RollBalance? = nil, crosstalk: Float? = nil,
                    scanLight: NegativeScanCrosstalk.Light? = nil,
                    scanEncoding: ApproximateNegativeScan.ScanEncoding? = nil,
                    reading: Int? = nil, camera: String? = nil,
                    balance: ApproximateNegativeScan.BalanceMode? = nil, neutral: [Float]? = nil,
                    shadowNeutral: [Float]? = nil,
                    borderAnchor: ApproximateNegativeScan.BorderAnchor? = nil,
                    balanceStrength: Float? = nil, redSlope: Float? = nil, blueSlope: Float? = nil,
                    timing: ApproximateNegativeScan.TimingMode? = nil,
                    dMin: Float? = nil, dMax: Float? = nil, dGamma: Float? = nil,
                    dCurve: [[Float]]? = nil, dRedCurve: [[Float]]? = nil,
                    dGreenCurve: [[Float]]? = nil, dBlueCurve: [[Float]]? = nil,
                    flare: Float? = nil, flareRGB: [Float]? = nil,
                    area: [[Double]]? = nil, clampOuterFrameHDR: Bool? = nil,
                    density: Float? = nil,
                    chromaDenoise: Float? = nil, lumaDenoise: Float? = nil,
                    denoiseDetail: Float? = nil, denoiseSize: Float? = nil,
                    filmLens: FilmLens? = nil,
                    attachments: [String: Data] = [:]) {
            self.border = border
            self.lightFrame = lightFrame
            self.roll = roll
            self.crosstalk = crosstalk
            self.scanLight = scanLight
            self.scanEncoding = scanEncoding
            self.reading = reading
            self.camera = camera
            self.balance = balance
            self.neutral = neutral
            self.shadowNeutral = shadowNeutral
            self.borderAnchor = borderAnchor
            self.balanceStrength = balanceStrength
            self.redSlope = redSlope
            self.blueSlope = blueSlope
            self.timing = timing
            self.dMin = dMin
            self.dMax = dMax
            self.dGamma = dGamma
            self.dCurve = dCurve
            self.dRedCurve = dRedCurve
            self.dGreenCurve = dGreenCurve
            self.dBlueCurve = dBlueCurve
            self.flare = flare
            self.flareRGB = flareRGB
            self.area = area
            self.clampOuterFrameHDR = clampOuterFrameHDR
            self.density = density
            self.chromaDenoise = chromaDenoise
            self.lumaDenoise = lumaDenoise
            self.denoiseDetail = denoiseDetail
            self.denoiseSize = denoiseSize
            self.filmLens = filmLens
            self.attachments = attachments
        }

        /// The picked picture area where it is one a frame can be read on: four corners inside
        /// the frame that turn the same way round, as a four-corner crop's do. Nil otherwise.
        public var pictureArea: [[Double]]? {
            guard let area, area.count == 4, area.allSatisfy({ point in
                point.count == 2 && point.allSatisfy { $0.isFinite && (0...1).contains($0) }
            }) else { return nil }
            for i in 0..<4 {
                let a = area[i], b = area[(i + 1) % 4], c = area[(i + 2) % 4]
                let turn = (b[0] - a[0]) * (c[1] - b[1]) - (b[1] - a[1]) * (c[0] - b[0])
                guard turn > 0.0001 else { return nil }
            }
            return area
        }

        /// The crosstalk correction the reading applies.
        public var correction: NegativeScanCrosstalk.Correction {
            .init(strength: crosstalk ?? 0, light: scanLight ?? .white)
        }

        private enum CodingKeys: String, CodingKey {
            case border, lightFrame, roll, crosstalk, scanLight, scanEncoding, reading, camera, balance, neutral
            case shadowNeutral, borderAnchor, balanceStrength, redSlope, blueSlope, timing
            case dMin, dMax, dGamma, dCurve, dRedCurve, dGreenCurve, dBlueCurve
            case flare, flareRGB, area, clampOuterFrameHDR, density, chromaDenoise, lumaDenoise, denoiseDetail, denoiseSize, attachments
            case filmLens
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            border = try c.decodeIfPresent([Float].self, forKey: .border)
            lightFrame = try c.decodeIfPresent(String.self, forKey: .lightFrame)
            roll = try c.decodeIfPresent(ApproximateNegativeScan.RollBalance.self, forKey: .roll)
            crosstalk = try c.decodeIfPresent(Float.self, forKey: .crosstalk)
            if let crosstalk, !NegativeScanCrosstalk.range.contains(crosstalk) {
                throw DecodingError.dataCorruptedError(
                    forKey: .crosstalk, in: c, debugDescription: "Invalid crosstalk correction.")
            }
            scanLight = try c.decodeIfPresent(NegativeScanCrosstalk.Light.self, forKey: .scanLight)
            scanEncoding = try c.decodeIfPresent(ApproximateNegativeScan.ScanEncoding.self,
                                                 forKey: .scanEncoding)
            reading = try c.decodeIfPresent(Int.self, forKey: .reading)
            if let reading, reading < 1 {
                throw DecodingError.dataCorruptedError(
                    forKey: .reading, in: c, debugDescription: "Invalid negative reading.")
            }
            camera = try c.decodeIfPresent(String.self, forKey: .camera)
            balance = try c.decodeIfPresent(ApproximateNegativeScan.BalanceMode.self,
                                            forKey: .balance)
            neutral = try c.decodeIfPresent([Float].self, forKey: .neutral)
            if let neutral, neutral.count != 3 || !neutral.allSatisfy({ $0.isFinite && $0 > 0 }) {
                throw DecodingError.dataCorruptedError(
                    forKey: .neutral, in: c, debugDescription: "Invalid picked neutral.")
            }
            shadowNeutral = try c.decodeIfPresent([Float].self, forKey: .shadowNeutral)
            if let shadowNeutral, shadowNeutral.count != 3
                || !shadowNeutral.allSatisfy({ $0.isFinite && $0 > 0 }) {
                throw DecodingError.dataCorruptedError(
                    forKey: .shadowNeutral, in: c, debugDescription: "Invalid picked shadow neutral.")
            }
            borderAnchor = try c.decodeIfPresent(ApproximateNegativeScan.BorderAnchor.self,
                                                 forKey: .borderAnchor)
            balanceStrength = try c.decodeIfPresent(Float.self, forKey: .balanceStrength)
            if let balanceStrength, !(0...1).contains(balanceStrength) {
                throw DecodingError.dataCorruptedError(
                    forKey: .balanceStrength, in: c, debugDescription: "Invalid balance strength.")
            }
            redSlope = try c.decodeIfPresent(Float.self, forKey: .redSlope)
            if let redSlope, !ApproximateNegativeScan.slopeRange.contains(redSlope) {
                throw DecodingError.dataCorruptedError(
                    forKey: .redSlope, in: c, debugDescription: "Invalid red slope.")
            }
            blueSlope = try c.decodeIfPresent(Float.self, forKey: .blueSlope)
            if let blueSlope, !ApproximateNegativeScan.slopeRange.contains(blueSlope) {
                throw DecodingError.dataCorruptedError(
                    forKey: .blueSlope, in: c, debugDescription: "Invalid blue slope.")
            }
            timing = try c.decodeIfPresent(ApproximateNegativeScan.TimingMode.self, forKey: .timing)
            dMin = try c.decodeIfPresent(Float.self, forKey: .dMin)
            if let dMin, !ApproximateNegativeScan.DensityWindow.dMinRange.contains(dMin) {
                throw DecodingError.dataCorruptedError(
                    forKey: .dMin, in: c, debugDescription: "Invalid Dmin bound.")
            }
            dMax = try c.decodeIfPresent(Float.self, forKey: .dMax)
            if let dMax, !ApproximateNegativeScan.DensityWindow.dMaxRange.contains(dMax) {
                throw DecodingError.dataCorruptedError(
                    forKey: .dMax, in: c, debugDescription: "Invalid Dmax bound.")
            }
            dGamma = try c.decodeIfPresent(Float.self, forKey: .dGamma)
            if let dGamma, !ApproximateNegativeScan.DensityWindow.gammaRange.contains(dGamma) {
                throw DecodingError.dataCorruptedError(
                    forKey: .dGamma, in: c, debugDescription: "Invalid density gamma.")
            }
            func decodeCurve(_ key: CodingKeys) throws -> [[Float]]? {
                guard let raw = try c.decodeIfPresent([[Float]].self, forKey: key) else { return nil }
                guard ApproximateNegativeScan.DensityWindow.ToneCurve(pairs: raw) != nil else {
                    throw DecodingError.dataCorruptedError(
                        forKey: key, in: c, debugDescription: "Invalid density tone curve.")
                }
                return raw
            }
            dCurve = try decodeCurve(.dCurve)
            dRedCurve = try decodeCurve(.dRedCurve)
            dGreenCurve = try decodeCurve(.dGreenCurve)
            dBlueCurve = try decodeCurve(.dBlueCurve)
            flare = try c.decodeIfPresent(Float.self, forKey: .flare)
            if let flare, !ApproximateNegativeScan.flareShares.contains(flare) {
                throw DecodingError.dataCorruptedError(
                    forKey: .flare, in: c, debugDescription: "Invalid flare.")
            }
            flareRGB = try c.decodeIfPresent([Float].self, forKey: .flareRGB)
            if let flareRGB, flareRGB.count != 3
                || !flareRGB.allSatisfy({ ApproximateNegativeScan.flareShares.contains($0) }) {
                throw DecodingError.dataCorruptedError(
                    forKey: .flareRGB, in: c, debugDescription: "Invalid per-channel flare.")
            }
            area = try c.decodeIfPresent([[Double]].self, forKey: .area)
            clampOuterFrameHDR = try c.decodeIfPresent(Bool.self, forKey: .clampOuterFrameHDR)
            density = try c.decodeIfPresent(Float.self, forKey: .density)
            if let density, !ApproximateNegativeScan.strengthRange.contains(density) {
                throw DecodingError.dataCorruptedError(
                    forKey: .density, in: c, debugDescription: "Invalid density strength.")
            }
            chromaDenoise = try c.decodeIfPresent(Float.self, forKey: .chromaDenoise)
            if let chromaDenoise, !NegativeScanDenoise.range.contains(chromaDenoise) {
                throw DecodingError.dataCorruptedError(
                    forKey: .chromaDenoise, in: c, debugDescription: "Invalid color noise reduction.")
            }
            lumaDenoise = try c.decodeIfPresent(Float.self, forKey: .lumaDenoise)
            if let lumaDenoise, !NegativeScanDenoise.range.contains(lumaDenoise) {
                throw DecodingError.dataCorruptedError(
                    forKey: .lumaDenoise, in: c, debugDescription: "Invalid grain smoothing.")
            }
            denoiseDetail = try c.decodeIfPresent(Float.self, forKey: .denoiseDetail)
            if let denoiseDetail, !NegativeScanDenoise.range.contains(denoiseDetail) {
                throw DecodingError.dataCorruptedError(
                    forKey: .denoiseDetail, in: c, debugDescription: "Invalid denoise detail preservation.")
            }
            denoiseSize = try c.decodeIfPresent(Float.self, forKey: .denoiseSize)
            if let denoiseSize, !NegativeScanDenoise.range.contains(denoiseSize) {
                throw DecodingError.dataCorruptedError(
                    forKey: .denoiseSize, in: c, debugDescription: "Invalid denoise noise size.")
            }
            filmLens = try c.decodeIfPresent(FilmLens.self, forKey: .filmLens)
            attachments = try c.decodeIfPresent([String: Data].self, forKey: .attachments) ?? [:]
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(border, forKey: .border)
            try c.encodeIfPresent(lightFrame, forKey: .lightFrame)
            try c.encodeIfPresent(roll, forKey: .roll)
            try c.encodeIfPresent(crosstalk, forKey: .crosstalk)
            try c.encodeIfPresent(scanLight, forKey: .scanLight)
            try c.encodeIfPresent(scanEncoding, forKey: .scanEncoding)
            try c.encodeIfPresent(reading, forKey: .reading)
            try c.encodeIfPresent(camera, forKey: .camera)
            try c.encodeIfPresent(balance, forKey: .balance)
            try c.encodeIfPresent(neutral, forKey: .neutral)
            try c.encodeIfPresent(shadowNeutral, forKey: .shadowNeutral)
            try c.encodeIfPresent(borderAnchor, forKey: .borderAnchor)
            try c.encodeIfPresent(balanceStrength, forKey: .balanceStrength)
            try c.encodeIfPresent(redSlope, forKey: .redSlope)
            try c.encodeIfPresent(blueSlope, forKey: .blueSlope)
            try c.encodeIfPresent(timing, forKey: .timing)
            try c.encodeIfPresent(dMin, forKey: .dMin)
            try c.encodeIfPresent(dMax, forKey: .dMax)
            try c.encodeIfPresent(dGamma, forKey: .dGamma)
            try c.encodeIfPresent(dCurve, forKey: .dCurve)
            try c.encodeIfPresent(dRedCurve, forKey: .dRedCurve)
            try c.encodeIfPresent(dGreenCurve, forKey: .dGreenCurve)
            try c.encodeIfPresent(dBlueCurve, forKey: .dBlueCurve)
            try c.encodeIfPresent(flare, forKey: .flare)
            try c.encodeIfPresent(flareRGB, forKey: .flareRGB)
            try c.encodeIfPresent(area, forKey: .area)
            try c.encodeIfPresent(clampOuterFrameHDR, forKey: .clampOuterFrameHDR)
            try c.encodeIfPresent(density, forKey: .density)
            try c.encodeIfPresent(chromaDenoise, forKey: .chromaDenoise)
            try c.encodeIfPresent(lumaDenoise, forKey: .lumaDenoise)
            try c.encodeIfPresent(denoiseDetail, forKey: .denoiseDetail)
            try c.encodeIfPresent(denoiseSize, forKey: .denoiseSize)
            try c.encodeIfPresent(filmLens, forKey: .filmLens)
            if !attachments.isEmpty { try c.encode(attachments, forKey: .attachments) }
        }
    }

    public var edit: Edit
    public var profileRequest: Settings
    /// How much of the frame's short edge the edit's geometry keeps, measured by the host that
    /// cut the scene: a crop is an enlargement, as the Mac app develops it. Nil is the whole frame.
    public var frameCoverage: Float?
    /// A scanned negative's reading, resolved by the host that holds the scan: the scene it
    /// develops is then the framed scan, printed as the edit's film.
    public var negativeReading: NegativeScanPrint.Reading?
    /// A scanned negative's explicit `pictureArea` projected into normalized `[x, y, w, h]`
    /// coordinates of the cropped output frame by the host, used as a non-explicit metering
    /// window when the user has not selected a custom `meterRegion`.
    public var pictureAreaInCrop: SIMD4<Float>?

    private enum CodingKeys: String, CodingKey { case edit, profileRequest }

    /// Web slider keys and the controls they stand for, with the web's unit converted to the
    /// catalogue's. Temperature and tint use the conversions the plug-ins' Kelvin and Δuv
    /// parameters use; everything else is already in catalogue units.
    static let sliders: [(key: String, field: EditorControlField, canonical: (Double) -> Double)] = [
        ("ev", .exposure, { $0 }),
        ("highlights", .highlights, { $0 }),
        ("shadows", .shadows, { $0 }),
        ("temperature", .warmth, WarmthAxis.warmth(fromKelvin:)),
        ("tint", .tint, WarmthAxis.padTint(fromDuv:)),
        ("saturation", .saturation, { $0 }),
        ("vibrance", .vibrance, { $0 }),
        ("grain", .grain, { $0 }),
        ("cameraPreflash", .cameraPreflash, { $0 }),
        ("gradeShadowsWarmth", .gradeShadowsWarmth, { $0 }),
        ("gradeShadowsTint", .gradeShadowsTint, { $0 }),
        ("gradeShadowsLevel", .gradeShadowsLevel, { $0 }),
        ("gradeMidtonesWarmth", .gradeMidtonesWarmth, { $0 }),
        ("gradeMidtonesTint", .gradeMidtonesTint, { $0 }),
        ("gradeMidtonesLevel", .gradeMidtonesLevel, { $0 }),
        ("gradeHighlightsWarmth", .gradeHighlightsWarmth, { $0 }),
        ("gradeHighlightsTint", .gradeHighlightsTint, { $0 }),
        ("gradeHighlightsLevel", .gradeHighlightsLevel, { $0 }),
        ("blackPoint", .blackPoint, { $0 }),
        ("whitePoint", .whitePoint, { $0 }),
    ]

    /// The edit as one document. A medium the editor leaves unstated is the one an editor's edit
    /// starts on, Digital Reference, which the host's film library names as each film's default
    /// (`WebStockCatalogue.entries`) — not the engine's physically matched print.
    public var document: EditDocument {
        let settings = profileRequest
        var document = EditDocument(webControls: settings.controls ?? [:], format: settings.format,
                                    medium: settings.medium ?? PrintPaper.editorDefault.id,
                                    filters: settings.filters,
                                    filterMetering: settings.filterMetering,
                                    sceneKelvin: settings.sceneKelvin)
        for (key, field, canonical) in Self.sliders {
            guard let value = edit.params?[key] else { continue }
            document[field] = .number(canonical(value))
        }
        if let gradeSpace = edit.gradeSpace { document[.gradeSpace] = .flag(gradeSpace) }
        if let localTone = edit.localTone { document[.localTone] = .flag(localTone) }
        if let halationModel = edit.halationModel { document[.halationModel] = .choice(halationModel) }
        return document
    }

    /// The engine options for this edit on a film: the document's, with New Grain Pattern's seed
    /// added to the film's own as the browser engine adds it (0 keeps the film's pattern).
    public func options(for stock: FilmStock, nativeFormatID: String? = nil) throws
        -> FotufilmEngine.Options {
        var options = try document.options(for: stock, nativeFormatID: nativeFormatID)
        if let seed = edit.seed, seed != 0 { options.seed &+= UInt64(seed) }
        if let frameCoverage { options.frameCoverage = frameCoverage }
        if let region = edit.validatedMeterRegion {
            options.meterRegion = region
            options.meterRectExplicit = true
        } else if let area = pictureAreaInCrop {
            options.meterRegion = area
            options.meterRectExplicit = false
        }
        return options
    }
}

extension EditDocument {
    /// A browser profile request's controls, with its top-level choices as the controls they
    /// stand for. Unknown control names are left out; the request rejects them before this.
    public init(webControls controls: [String: WebProfileRequest.Value], format: String?,
                medium: String?, filters: [String]?, filterMetering: String?,
                sceneKelvin: Float?) {
        self.init()
        for (name, input) in controls {
            guard let field = EditorControlField(rawValue: name) else { continue }
            switch input {
            case .number(let number): self[field] = .number(number)
            case .flag(let flag): self[field] = .flag(flag)
            case .choice(let id): self[field] = .choice(id)
            case .curve(let points): self[field] = .curve(points)
            }
        }
        if let format { self[.gauge] = .choice(format) }
        if let medium { self[.paper] = .choice(medium) }
        if let filters { self[.lensFilterStack] = .choices(filters) }
        if let filterMetering { self[.metering] = .choice(filterMetering) }
        if let sceneKelvin {
            self[.sceneLight] = .choice("custom")
            self[.sceneLightKelvin] = .number(Double(sceneKelvin))
        }
    }
}
