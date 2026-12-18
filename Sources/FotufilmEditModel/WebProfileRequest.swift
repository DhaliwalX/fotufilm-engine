import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// A bounded settings request. It never receives image pixels or asks the host for network access.
public struct WebProfileRequest: Decodable {
    public let stock: FilmStockDefinition
    public let width: Int
    public let height: Int
    public let filters: [String]?
    public let filterMetering: String?
    public let format: String?
    public let medium: String?
    public let sceneKelvin: Float?
    public let sceneHighlightStops: Float?
    public let sceneChannelMedians: [Float]?
    public let sceneToneStops: [Float]?
    public let controls: [String: Value]
    /// Set for a scanned negative read as `stock`: the profile reads the framed scan as the
    /// film and prints it (`NegativeScanPrint.Reading`), metered on the frame's highlights. The
    /// scan stays in the rendering worker; the kernels read its pixels.
    public let negative: Negative?
    /// Set for a piece of film larger than the photograph, which the request's size includes: how
    /// far the film reaches beyond the photograph on each side (`UnexposedEdge`). The scene's
    /// measurements are the photograph's own.
    public let unexposedEdge: UnexposedEdge.Margins?

    public struct Negative: Decodable {
        /// Clear film as linear Rec. 2020 scan RGB (already converted from bare backlight when
        /// `anchorRGB` is present and `borderAnchor == .backlight`).
        public let border: [Float]
        /// Optional raw sampled anchor RGB before backlight-to-film conversion, when the caller
        /// already converted `border` to effective clear film and measured against it.
        public let anchorRGB: [Float]?
        /// Whether `border` was explicitly sampled (true) vs estimated from film base (false).
        public let borderSampled: Bool?
        /// Optional mean linear frame light (`ApproximateNegativeScan.frameLight`) so flare
        /// diagnostics report shares in exact frame-light slider units.
        public let frameLight: [Float]?
        /// The framed picture's densest end (`ApproximateNegativeScan.denseEnd`), nil for a frame
        /// too small to read: the reading is then unbalanced. With `roll` it is the frame's own,
        /// before the roll's colour.
        public let denseEnd: [Float]?
        /// The framed picture's average (`ApproximateNegativeScan.average`), net of the stray
        /// light like `denseEnd`, which stands for the frame's neutral. Nil balances it on its
        /// densest end, as the first reading always does.
        public let average: [Float]?
        /// The framed picture's mid-tones (`ApproximateNegativeScan.midtone`), net of the stray
        /// light like `denseEnd`: they keep a small highlight far over them from timing the
        /// print. Nil times it on the densest end, as the first reading always does.
        public let midtone: [Float]?
        /// The edit's `ev`, `temperature` and `tint`, in the web's units: the light controls an
        /// enlarger or a scan carries into the print. The rest finish the print at render time.
        public let light: [String: Double]?
        /// How far the reading undoes the dyes' crosstalk (`NegativeScanCrosstalk.range`); nil
        /// reads each record from its own channel in the first reading, and separates the dyes
        /// all the way in the current one.
        public let crosstalk: Float?
        /// The light the scan was made under (`NegativeScanCrosstalk.Light`); nil is white light.
        public let scanLight: NegativeScanCrosstalk.Light?
        /// How untagged integer scans are decoded (`ApproximateNegativeScan.ScanEncoding`).
        public let scanEncoding: ApproximateNegativeScan.ScanEncoding?
        /// Which reading the edit was made with, what took the scan, what the frame is balanced
        /// on, a neutral picked on it and the roll it belongs to, as the edit keeps them
        /// (`WebNativeEdit.Negative`).
        public let reading: Int?
        public let camera: String?
        public let balance: ApproximateNegativeScan.BalanceMode?
        public let neutral: [Float]?
        public let shadowNeutral: [Float]?
        public let borderAnchor: ApproximateNegativeScan.BorderAnchor?
        public let balanceStrength: Float?
        public let redSlope: Float?
        public let blueSlope: Float?
        public let timing: ApproximateNegativeScan.TimingMode?
        public let dMin: Float?
        public let dMax: Float?
        public let dGamma: Float?
        public let dCurve: [[Float]]?
        public let dRedCurve: [[Float]]?
        public let dGreenCurve: [[Float]]?
        public let dBlueCurve: [[Float]]?
        public let roll: ApproximateNegativeScan.RollBalance?
        /// How strong the scan's densities read, as the edit keeps it
        /// (`WebNativeEdit.Negative.density`).
        public let density: Float?
        /// Density-space opponent-chroma noise reduction (`0…1`, nil is 0).
        public let chromaDenoise: Float?
        /// Density-space edge-preserving luminance grain smoothing (`0…1`, nil is 0).
        public let lumaDenoise: Float?
        /// Edge & texture protection for scan noise cleanup (`0…1`, nil is 0.5).
        public let denoiseDetail: Float?
        /// Spatial grain/blotch reach for scan noise cleanup (`0…1`, nil is 0.5).
        public let denoiseSize: Float?
        /// What the scan's file says of its camera and decoder, which the current reading's
        /// setup is made of.
        public let source: NegativeScanCapture?
        /// The measured channels of the camera `source` names, as one record of the cameras the
        /// desktop app carries (`CameraSpectralProfileStore.register(rawtoaces:)`): the browser
        /// carries none inside the builder, and sends the record of a camera it has.
        public let cameraProfile: String?
        /// The stray light the reading takes off the scan, linear scan RGB like `border`, as
        /// the browser resolved it from the edit's flare and what the frame and the scan show
        /// (`WebNativeEdit.Negative.strayLight`). `border` still carries it; `denseEnd` is net
        /// of it. Nil takes none off, and the first reading never does.
        public let strayLight: [Float]?
        /// Where the scan's holder begins, a density over the clear film, where the browser
        /// found one (`ApproximateNegativeScan.holder(border:preview:)`): past it the scan prints
        /// black. The first reading has none.
        public let holder: Float?

        /// The keys `light` may hold.
        static let lightKeys: Set<String> = ["ev", "temperature", "tint"]

        /// The request's reading as an edit keeps it, with what the frame measures.
        struct Measured {
            var edit: WebNativeEdit.Negative
            var border: SIMD3<Float>
            var denseEnd: SIMD3<Float>?
            var average: SIMD3<Float>? = nil
            var midtone: SIMD3<Float>? = nil
            /// The scan's stray light, none on the first reading.
            var flare: SIMD3<Float> = .zero
        }

        /// Makes `record`'s camera one a reading can resolve.
        static func register(cameraProfile record: String?) {
            if let record { CameraSpectralProfileStore.register(rawtoaces: Data(record.utf8)) }
        }

        func measured() throws -> Measured {
            Self.register(cameraProfile: cameraProfile)
            guard border.count == 3, border.allSatisfy({ $0.isFinite && $0 > 0 }) else {
                throw Failure(description: "Pick clear, unexposed film.")
            }
            if let crosstalk {
                guard crosstalk.isFinite, NegativeScanCrosstalk.range.contains(crosstalk) else {
                    throw Failure(description: "Invalid crosstalk correction.")
                }
            }
            if let reading, reading < 1 { throw Failure(description: "Invalid negative reading.") }
            if let density, !ApproximateNegativeScan.strengthRange.contains(density) {
                throw Failure(description: "Invalid density strength.")
            }
            if let chromaDenoise, !NegativeScanDenoise.range.contains(chromaDenoise) {
                throw Failure(description: "Invalid color noise reduction.")
            }
            if let lumaDenoise, !NegativeScanDenoise.range.contains(lumaDenoise) {
                throw Failure(description: "Invalid grain smoothing.")
            }
            if let denoiseDetail, !NegativeScanDenoise.range.contains(denoiseDetail) {
                throw Failure(description: "Invalid denoise detail preservation.")
            }
            if let denoiseSize, !NegativeScanDenoise.range.contains(denoiseSize) {
                throw Failure(description: "Invalid denoise noise size.")
            }
            if let neutral {
                guard neutral.count == 3, neutral.allSatisfy({ $0.isFinite && $0 > 0 }) else {
                    throw Failure(description: "Invalid picked neutral.")
                }
            }
            if let shadowNeutral {
                guard shadowNeutral.count == 3, shadowNeutral.allSatisfy({ $0.isFinite && $0 > 0 }) else {
                    throw Failure(description: "Invalid picked shadow neutral.")
                }
            }
            if let balanceStrength, !(0...1).contains(balanceStrength) {
                throw Failure(description: "Invalid balance strength.")
            }
            if let redSlope, !ApproximateNegativeScan.slopeRange.contains(redSlope) {
                throw Failure(description: "Invalid red slope.")
            }
            if let blueSlope, !ApproximateNegativeScan.slopeRange.contains(blueSlope) {
                throw Failure(description: "Invalid blue slope.")
            }
            if let dMin, !ApproximateNegativeScan.DensityWindow.dMinRange.contains(dMin) {
                throw Failure(description: "Invalid Dmin bound.")
            }
            if let dMax, !ApproximateNegativeScan.DensityWindow.dMaxRange.contains(dMax) {
                throw Failure(description: "Invalid Dmax bound.")
            }
            if let dGamma, !ApproximateNegativeScan.DensityWindow.gammaRange.contains(dGamma) {
                throw Failure(description: "Invalid density gamma.")
            }
            for rawCurve in [dCurve, dRedCurve, dGreenCurve, dBlueCurve] {
                if let rawCurve, ApproximateNegativeScan.DensityWindow.ToneCurve(pairs: rawCurve) == nil {
                    throw Failure(description: "Invalid density tone curve.")
                }
            }
            let dense = try denseEnd.map { dense -> SIMD3<Float> in
                guard dense.count == 3 else { throw Failure(description: "Invalid scene measurement.") }
                return SIMD3(dense[0], dense[1], dense[2])
            }
            let frameAverage = try average.map { average -> SIMD3<Float> in
                guard average.count == 3, average.allSatisfy(\.isFinite) else {
                    throw Failure(description: "Invalid scene measurement.")
                }
                return SIMD3(average[0], average[1], average[2])
            }
            let middle = try midtone.map { midtone -> SIMD3<Float> in
                guard midtone.count == 3, midtone.allSatisfy(\.isFinite) else {
                    throw Failure(description: "Invalid scene measurement.")
                }
                return SIMD3(midtone[0], midtone[1], midtone[2])
            }
            let sampled = borderSampled ?? (anchorRGB != nil)
            let edit = WebNativeEdit.Negative(
                border: sampled ? (anchorRGB ?? border) : nil,
                roll: roll, crosstalk: crosstalk, scanLight: scanLight, scanEncoding: scanEncoding,
                reading: reading,
                camera: camera, balance: balance, neutral: neutral, shadowNeutral: shadowNeutral,
                borderAnchor: borderAnchor, balanceStrength: balanceStrength,
                redSlope: redSlope, blueSlope: blueSlope, timing: timing,
                dMin: dMin, dMax: dMax, dGamma: dGamma,
                dCurve: dCurve, dRedCurve: dRedCurve, dGreenCurve: dGreenCurve, dBlueCurve: dBlueCurve,
                density: density,
                chromaDenoise: chromaDenoise, lumaDenoise: lumaDenoise,
                denoiseDetail: denoiseDetail, denoiseSize: denoiseSize)
            var flare = SIMD3<Float>.zero
            if let strayLight {
                guard strayLight.count == 3, (0..<3).allSatisfy({
                    strayLight[$0].isFinite && strayLight[$0] >= 0
                        && strayLight[$0] <= ApproximateNegativeScan.flareLimit * border[$0]
                }) else { throw Failure(description: "Invalid stray light.") }
                if edit.readsModel { flare = SIMD3(strayLight[0], strayLight[1], strayLight[2]) }
            }
            return Measured(edit: edit, border: SIMD3(border[0], border[1], border[2]),
                            denseEnd: dense, average: edit.readsModel ? frameAverage : nil,
                            midtone: edit.readsModel ? middle : nil, flare: flare)
        }
    }

    public enum Value: Decodable {
        case number(Double), flag(Bool), choice(String), curve([Double])
        public init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let flag = try? value.decode(Bool.self) { self = .flag(flag) }
            else if let number = try? value.decode(Double.self), number.isFinite {
                self = .number(number)
            } else if let text = try? value.decode(String.self) { self = .choice(text) }
            else { self = .curve(try value.decode([Double].self)) }
        }
    }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    public func prepare() throws -> Data {
        let (stock, options) = try configured()
        return try WebFilmProfile.prepare(stock: stock, options: options, width: width, height: height)
    }

    /// The request's edit as one document: top-level choices become the controls they stand for.
    public var document: EditDocument {
        EditDocument(webControls: controls, format: format, medium: medium, filters: filters,
                     filterMetering: filterMetering, sceneKelvin: sceneKelvin)
    }

    public func configured() throws -> (FilmStock, FotufilmEngine.Options) {
        var stock = try self.stock.validated().stock
        if let unknown = controls.keys.first(where: { EditorControlField(rawValue: $0) == nil }) {
            throw Failure(description: "Unsupported profile control: \(unknown)")
        }
        var document = self.document
        if let light = negative?.light {
            guard light.keys.allSatisfy(Negative.lightKeys.contains),
                  light.values.allSatisfy(\.isFinite) else {
                throw Failure(description: "Invalid negative light.")
            }
            for (key, field, canonical) in WebNativeEdit.sliders {
                if let value = light[key] { document[field] = .number(canonical(value)) }
            }
        }
        var options: FotufilmEngine.Options
        do {
            options = try document.options(for: stock, nativeFormatID: self.stock.nativeFormatID)
        } catch let failure as EditDocument.Failure {
            throw Failure(description: failure.description)
        }
        if let sceneHighlightStops {
            guard sceneHighlightStops.isFinite, (-64...64).contains(sceneHighlightStops) else {
                throw Failure(description: "Invalid scene measurement.")
            }
            options.sceneHighlightStops = sceneHighlightStops
        }
        if let sceneChannelMedians {
            guard sceneChannelMedians.count == 3,
                  sceneChannelMedians.allSatisfy({ $0.isFinite && (-64...64).contains($0) }) else {
                throw Failure(description: "Invalid scene measurement.")
            }
            options.sceneChannelMedians = SIMD3(sceneChannelMedians[0], sceneChannelMedians[1],
                                                sceneChannelMedians[2])
        }
        if let sceneToneStops {
            guard sceneToneStops.count == 3,
                  sceneToneStops.allSatisfy({ $0.isFinite && (-64...64).contains($0) }) else {
                throw Failure(description: "Invalid scene measurement.")
            }
            options.sceneToneStops = SIMD3(sceneToneStops[0], sceneToneStops[1], sceneToneStops[2])
        }
        if let edge = unexposedEdge {
            guard negative == nil, min(edge.left, edge.right, edge.top, edge.bottom, edge.carrier) >= 0,
                  edge.left + edge.right < width, edge.top + edge.bottom < height else {
                throw Failure(description: "Invalid film beyond the photograph.")
            }
            options.unexposedEdge = UnexposedEdge.Develop(
                margins: edge, sceneHighlightStops: options.sceneHighlightStops,
                sceneChannelMedians: options.sceneChannelMedians,
                sceneToneStops: options.sceneToneStops)
        }
        if let negative {
            stock = try NegativeScanPrint.film(stock)
            let measured = try negative.measured()
            // When the caller already converted sampled bare backlight -> clear film and measured
            // densities against `border` (matching native), `anchorRGB` carries the raw lamp RGB
            // and no post-hoc density shift is needed. Never convert an estimated film base.
            let preConverted = (negative.anchorRGB?.count == 3)
            let effBorder = preConverted
                ? measured.border
                : measured.edit.effectiveBorder(
                    measured.border, stock: stock, source: negative.source, flare: measured.flare,
                    fromEstimated: measured.edit.border == nil)
            let densityShift: SIMD3<Float> = {
                guard !preConverted, measured.edit.border != nil,
                      measured.edit.resolvedBorderAnchor == .backlight else { return .zero }
                var s = SIMD3<Float>.zero
                for c in 0..<3 {
                    let num = max(effBorder[c] - measured.flare[c], 1e-6)
                    let den = max(measured.border[c] - measured.flare[c], 1e-6)
                    s[c] = log10(num / den)
                }
                return s
            }()
            let shifted: (SIMD3<Float>?) -> SIMD3<Float>? = { v in v.map { $0 + densityShift } }
            let balance = measured.edit.balance(
                stock: stock, border: effBorder, denseEnd: shifted(measured.denseEnd),
                average: shifted(measured.average), midtone: shifted(measured.midtone),
                source: negative.source, flare: measured.flare)
            // Exposure and development, which transport belongs to, already happened to the film.
            stock.layeredTransport = nil
            let holderShift = (densityShift.x + densityShift.y + densityShift.z) / 3
            options = try NegativeScanPrint.Reading(
                stock: stock, border: effBorder, balance: balance, flare: measured.flare,
                holder: measured.edit.readsModel ? negative.holder.map { $0 + holderShift } : nil,
                chromaDenoise: measured.edit.resolvedChromaDenoise,
                lumaDenoise: measured.edit.resolvedLumaDenoise,
                denoiseDetail: measured.edit.resolvedDenoiseDetail,
                denoiseSize: measured.edit.resolvedDenoiseSize)
                .printing(options, stock: stock)
        }
        return (stock, options)
    }
}
