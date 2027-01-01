import Foundation

/// Print-stage colour balancing (eyedropper) and print-stage auto-exposure across Digital Reference,
/// Lab Scan, optical reflection papers under an enlarger, and cinema release print stocks.
///
/// Both solvers act strictly on the print stage — leaving camera/film exposure (`exposureEV`),
/// highlights, and shadows untouched so the film emulsion keeps its true negative exposure
/// character (toe, shoulder, grain, and dye interaction).
public enum PrintTiming {
    public enum Error: Swift.Error, LocalizedError, Equatable, Sendable {
        case unsupportedMedium
        case unsupportedColourBalance
        case clippedSample
        case emptyScene

        public var errorDescription: String? {
            switch self {
            case .unsupportedMedium:
                return "This output medium does not have print timing controls."
            case .unsupportedColourBalance:
                return "This film and output medium do not support print colour balancing."
            case .clippedSample:
                return "Pick a neutral grey or off-white tone that is not clipped to black or white."
            case .emptyScene:
                return "The photograph has no measurable tones to auto-expose."
            }
        }
    }

    /// Which print-stage controls carry print exposure and colour balance for `(stock, paper)`.
    public enum Target: Equatable, Sendable {
        /// Digital Reference (`--paper screen`): `screenExposureEV` + green-anchored `screenCMY`.
        case digitalReference(supportsColourBalance: Bool)
        /// Lab Scan (`--paper lab-scan`): `screenExposureEV` + green-anchored `screenCMY`.
        case labScan(supportsColourBalance: Bool)
        /// Optical reflection paper under a simulated enlarger: `printer` (`exposureEV`, `magenta`, `yellow`).
        case enlarger(supportsColourBalance: Bool)
        /// Cinema release print film under an additive printer: `printerLights` (`red`, `green`, `blue`).
        case printerLights(supportsColourBalance: Bool)

        public var supportsColourBalance: Bool {
            switch self {
            case let .digitalReference(c), let .labScan(c), let .enlarger(c), let .printerLights(c):
                return c
            }
        }
    }

    /// Result of neutral-patch print colour balancing.
    public struct ColourSolution: Equatable, Sendable {
        public var screenCMY: SIMD3<Float>?
        public var printer: PrinterProfile?
        public var printerLights: PrinterLights?
        /// True when one or more controls reached their range limit.
        public var limited: Bool

        public init(screenCMY: SIMD3<Float>? = nil, printer: PrinterProfile? = nil,
                    printerLights: PrinterLights? = nil, limited: Bool = false) {
            self.screenCMY = screenCMY
            self.printer = printer
            self.printerLights = printerLights
            self.limited = limited
        }
    }

    /// Result of print-stage auto-exposure.
    public struct ExposureSolution: Equatable, Sendable {
        public var screenExposureEV: Float?
        public var printer: PrinterProfile?
        public var printerLights: PrinterLights?
        /// An enlarged paper's exposure without a simulated printer
        /// (`FotufilmEngine.Options.paperExposureEV`).
        public var paperExposureEV: Float?
        /// True when the solved exposure reached the control's range limit.
        public var limited: Bool

        public init(screenExposureEV: Float? = nil, printer: PrinterProfile? = nil,
                    printerLights: PrinterLights? = nil, paperExposureEV: Float? = nil,
                    limited: Bool = false) {
            self.screenExposureEV = screenExposureEV
            self.printer = printer
            self.printerLights = printerLights
            self.paperExposureEV = paperExposureEV
            self.limited = limited
        }
    }

    /// Print-stage auto-exposure as the print's own exposure
    /// (`FotufilmEngine.Options.printExposureEV`), the one control every timed medium shares.
    public struct PrintExposureSolution: Equatable, Sendable {
        /// The print exposure to set, in stops; positive prints lighter.
        public var stops: Float
        /// True when the print wanted more than the control's range holds.
        public var limited: Bool

        public init(stops: Float, limited: Bool = false) {
            self.stops = stops
            self.limited = limited
        }
    }

    /// Balance on Grey as the print's own colour (`FotufilmEngine.Options.printColourCC`).
    public struct PrintColourSolution: Equatable, Sendable {
        /// Cyan/red, magenta/green and yellow/blue to set, in CC as the print looks.
        public var cc: SIMD3<Float>
        /// True when the print wanted more than the control's range, or its medium's, holds.
        public var limited: Bool

        public init(cc: SIMD3<Float>, limited: Bool = false) {
            self.cc = cc
            self.limited = limited
        }
    }

    /// Standard editor range for `screenExposureEV` (stops).
    public static let screenExposureRange: ClosedRange<Float> = -3...3
    /// What the engine holds `screenExposureEV` to, which auto-exposure solves over: the
    /// editor's own range with the print's exposure on top.
    private static let screenExposureSolveRange: ClosedRange<Float> = -6...6
    /// Standard CMY range for `screenCMY`.
    public static let screenCMYRange: ClosedRange<Float> = -1...1
    /// Digital Reference CMY scale: one unit is 0.30 log10 receiver-exposure units.
    private static let digitalReferenceCMYStep: Float = 0.30

    /// Print-stage highlight anchor relative to mid-grey: 100% SDR diffuse white (`-log2(0.18)`).
    public static let referenceWhiteStops: Float = AutoAdjustment.kDiffuseWhiteStops

    /// Returns which print-stage controls govern exposure and colour balance for `(stock, paper)`,
    /// or `nil` when the medium has no print timing controls (reflection instant prints, viewed
    /// negatives, Cineon log, or Telecine).
    public static func target(for stock: FilmStock, paper: PrintPaper) -> Target? {
        let resolved = paper.resolved(for: stock)
        guard !stock.isReflectionPrint else { return nil }
        if resolved == .screen {
            let colour = !stock.isReversal && !stock.isMonochrome
            return .digitalReference(supportsColourBalance: colour)
        }
        if resolved == .labScan && !stock.isReversal {
            return .labScan(supportsColourBalance: !stock.isMonochrome)
        }
        if Enlarger.illuminates(stock: stock, paper: resolved) {
            return .enlarger(supportsColourBalance: !stock.isMonochrome)
        }
        if PrinterLights.applies(stock: stock, paper: resolved) {
            return .printerLights(supportsColourBalance: !stock.isMonochrome)
        }
        return nil
    }

    // MARK: - The Print's Own Exposure

    /// The print exposure (`FotufilmEngine.Options.printExposureEV`) that makes the print
    /// `solution` asks for, whatever times it: the stops at which `edit`, made into the print
    /// by `printed`, has its medium's exposure where the solution put it.
    ///
    /// `printed` is the identity for a photograph, whose print exposure the engine carries
    /// itself, and a scanned negative's `NegativeScanPrint.Reading.printing`. `limited` says the
    /// solution, or the control's range, stopped short of the print asked for.
    public static func printExposure(
        reproducing solution: ExposureSolution,
        edit: FotufilmEngine.Options,
        stock: FilmStock,
        printed: (FotufilmEngine.Options) -> FotufilmEngine.Options = { $0 }
    ) -> PrintExposureSolution {
        // The medium's own exposure the solution moved, read off timed options.
        let read: (FotufilmEngine.Options) -> Float?
        let wanted: Float
        if let ev = solution.screenExposureEV {
            wanted = ev
            read = { $0.screenExposureEV }
        } else if let printer = solution.printer {
            wanted = printer.exposureEV
            read = { $0.printer?.exposureEV }
        } else if let ev = solution.paperExposureEV {
            wanted = ev
            read = { $0.paperExposureEV }
        } else if let lights = solution.printerLights {
            wanted = lights.green
            read = { $0.printerLights.normalized.green }
        } else {
            return PrintExposureSolution(stops: PrintExposure.held(edit.printExposureEV),
                                         limited: solution.limited)
        }
        func exposure(at stops: Float) -> Float? {
            var candidate = edit
            candidate.printExposureEV = stops
            return read(printed(candidate).printTimed(for: stock))
        }
        let range = PrintExposure.range
        guard let low = exposure(at: range.lowerBound), let high = exposure(at: range.upperBound),
              low.isFinite, high.isFinite, low != high else {
            return PrintExposureSolution(stops: PrintExposure.held(edit.printExposureEV),
                                         limited: true)
        }
        let rising = high > low
        if wanted <= min(low, high) + 1e-4 {
            return PrintExposureSolution(
                stops: rising ? range.lowerBound : range.upperBound,
                limited: solution.limited || wanted < min(low, high) - 2e-3)
        }
        if wanted >= max(low, high) - 1e-4 {
            return PrintExposureSolution(
                stops: rising ? range.upperBound : range.lowerBound,
                limited: solution.limited || wanted > max(low, high) + 2e-3)
        }
        var lo = range.lowerBound, hi = range.upperBound
        for _ in 0..<28 {
            let mid = (lo + hi) / 2
            guard let value = exposure(at: mid) else { break }
            if (value < wanted) == rising { lo = mid } else { hi = mid }
        }
        // To the editors' hundredth of a stop.
        let stops = ((lo + hi) / 2 * 100).rounded() / 100
        return PrintExposureSolution(stops: stops, limited: solution.limited)
    }

    /// One-shot print auto-exposure for a photograph, as its print exposure: `autoExposure`
    /// on the scene, read back onto the one control. Camera exposure is left alone.
    public static func autoPrintExposure(
        scene: AutoAdjustment.SceneStops,
        stock: FilmStock,
        options: FotufilmEngine.Options
    ) throws -> PrintExposureSolution {
        let solved = try autoExposure(scene: scene, stock: stock, options: options)
        return printExposure(reproducing: solved, edit: options, stock: stock)
    }

    /// One-shot print auto-exposure for a scanned negative, as its print exposure.
    /// `printLuminances` are the regions of the print `printed(edit)` makes, pooled over the
    /// picture alone: its picked picture area, or the frame as cropped.
    public static func autoPrintExposure(
        printLuminances: [Float],
        stock: FilmStock,
        edit: FotufilmEngine.Options,
        printed: (FotufilmEngine.Options) -> FotufilmEngine.Options
    ) throws -> PrintExposureSolution {
        let solved = try autoExposure(printLuminances: printLuminances, stock: stock,
                                      options: printed(edit))
        return printExposure(reproducing: solved, edit: edit, stock: stock, printed: printed)
    }

    // MARK: - Scanned-Negative Solution Mapping

    /// Maps an `ExposureSolution` solved against `printedOptions` (produced by
    /// `NegativeScanPrint.printing`) back onto the user's `editOptions` print controls so that
    /// re-running `NegativeScanPrint.printing` reproduces the solved print exposure.
    public static func mapScannedExposureSolution(
        _ solution: ExposureSolution,
        editOptions: FotufilmEngine.Options,
        printedOptions: FotufilmEngine.Options
    ) -> ExposureSolution {
        var mapped = solution
        if let solvedEV = solution.screenExposureEV {
            let editEV = editOptions.screenExposureEV.isFinite ? editOptions.screenExposureEV : 0
            let printedEV = printedOptions.screenExposureEV.isFinite ? printedOptions.screenExposureEV : 0
            let raw = editEV + (solvedEV - printedEV)
            let clamped = min(max(raw, screenExposureRange.lowerBound), screenExposureRange.upperBound)
            mapped.screenExposureEV = clamped
            mapped.limited = solution.limited || abs(clamped - raw) > 1e-3
        }
        if let solvedPrinter = solution.printer {
            let editBase = (editOptions.printer ?? .simulatedTungsten).normalized
            let printedBase = (printedOptions.printer ?? .simulatedTungsten).normalized
            let rawEV = editBase.exposureEV + (solvedPrinter.exposureEV - printedBase.exposureEV)
            let next = PrinterProfile(
                lampKelvin: editBase.lampKelvin,
                exposureEV: rawEV,
                magenta: editBase.magenta,
                yellow: editBase.yellow).normalized
            mapped.printer = next
            mapped.limited = solution.limited || abs(next.exposureEV - rawEV) > 1e-3
        }
        if let solvedLights = solution.printerLights {
            let editBase = editOptions.printerLights.normalized
            let printedBase = printedOptions.printerLights.normalized
            let rawR = editBase.red + (solvedLights.red - printedBase.red)
            let rawG = editBase.green + (solvedLights.green - printedBase.green)
            let rawB = editBase.blue + (solvedLights.blue - printedBase.blue)
            let next = PrinterLights(red: rawR, green: rawG, blue: rawB).normalized
            mapped.printerLights = next
            mapped.limited = solution.limited || abs(next.red - rawR) > 1e-3
                || abs(next.green - rawG) > 1e-3 || abs(next.blue - rawB) > 1e-3
        }
        return mapped
    }

    /// Maps a `ColourSolution` solved against `printedOptions` (produced by
    /// `NegativeScanPrint.printing`) back onto the user's `editOptions` print controls so that
    /// re-running `NegativeScanPrint.printing` reproduces the solved print colour balance.
    public static func mapScannedColourSolution(
        _ solution: ColourSolution,
        editOptions: FotufilmEngine.Options,
        printedOptions: FotufilmEngine.Options
    ) -> ColourSolution {
        var mapped = solution
        if let solvedCMY = solution.screenCMY {
            let editCMY = SIMD3(
                editOptions.screenCMY.x.isFinite ? editOptions.screenCMY.x : 0,
                editOptions.screenCMY.y.isFinite ? editOptions.screenCMY.y : 0,
                editOptions.screenCMY.z.isFinite ? editOptions.screenCMY.z : 0)
            let printedCMY = SIMD3(
                printedOptions.screenCMY.x.isFinite ? printedOptions.screenCMY.x : 0,
                printedOptions.screenCMY.y.isFinite ? printedOptions.screenCMY.y : 0,
                printedOptions.screenCMY.z.isFinite ? printedOptions.screenCMY.z : 0)
            let rawC = editCMY.x + (solvedCMY.x - printedCMY.x)
            let rawM = editCMY.y + (solvedCMY.y - printedCMY.y)
            let rawY = editCMY.z + (solvedCMY.z - printedCMY.z)
            let c = min(max(rawC, screenCMYRange.lowerBound), screenCMYRange.upperBound)
            let m = min(max(rawM, screenCMYRange.lowerBound), screenCMYRange.upperBound)
            let y = min(max(rawY, screenCMYRange.lowerBound), screenCMYRange.upperBound)
            mapped.screenCMY = SIMD3(c, m, y)
            mapped.limited = solution.limited || abs(c - rawC) > 1e-3
                || abs(m - rawM) > 1e-3 || abs(y - rawY) > 1e-3
        }
        if let solvedPrinter = solution.printer {
            let editBase = (editOptions.printer ?? .simulatedTungsten).normalized
            let printedBase = (printedOptions.printer ?? .simulatedTungsten).normalized
            let rawEV = editBase.exposureEV + (solvedPrinter.exposureEV - printedBase.exposureEV)
            let rawM = editBase.magenta + (solvedPrinter.magenta - printedBase.magenta)
            let rawY = editBase.yellow + (solvedPrinter.yellow - printedBase.yellow)
            let next = PrinterProfile(
                lampKelvin: editBase.lampKelvin,
                exposureEV: rawEV,
                magenta: rawM,
                yellow: rawY).normalized
            mapped.printer = next
            mapped.limited = solution.limited || abs(next.exposureEV - rawEV) > 1e-3
                || abs(next.magenta - rawM) > 1e-3 || abs(next.yellow - rawY) > 1e-3
        }
        if let solvedLights = solution.printerLights {
            let editBase = editOptions.printerLights.normalized
            let printedBase = printedOptions.printerLights.normalized
            let rawR = editBase.red + (solvedLights.red - printedBase.red)
            let rawB = editBase.blue + (solvedLights.blue - printedBase.blue)
            let next = PrinterLights(red: rawR, green: editBase.green, blue: rawB).normalized
            mapped.printerLights = next
            mapped.limited = solution.limited || abs(next.red - rawR) > 1e-3
                || abs(next.blue - rawB) > 1e-3
        }
        return mapped
    }

    // MARK: - Patch & Luminance Sampling

    /// Samples a grain-averaging linear Display P3 RGB patch centered at unit coordinate `(x, y)`
    /// (`0...1` from top-left) from an RGBA float buffer.
    public static func sampleLinearPatch(
        rgba: UnsafeBufferPointer<Float>,
        width: Int,
        height: Int,
        at point: (x: Float, y: Float)
    ) -> SIMD3<Float>? {
        guard width > 0, height > 0, rgba.count >= width * height * 4,
              point.x.isFinite, point.y.isFinite,
              point.x >= 0, point.x <= 1, point.y >= 0, point.y <= 1 else {
            return nil
        }
        let cx = min(width - 1, max(0, Int(point.x * Float(width))))
        let cy = min(height - 1, max(0, Int(point.y * Float(height))))
        // ~1.2% of short edge, clamped to radius 2...6 (5x5 to 13x13 box) to average out film grain
        // while staying localized to the picked object.
        let radius = min(6, max(2, Int(Float(min(width, height)) * 0.006)))
        let x0 = max(0, cx - radius), x1 = min(width - 1, cx + radius)
        let y0 = max(0, cy - radius), y1 = min(height - 1, cy + radius)
        var sum = SIMD3<Double>.zero
        var count: Double = 0
        for y in y0...y1 {
            let row = y * width
            for x in x0...x1 {
                let i = (row + x) * 4
                let r = Double(rgba[i]), g = Double(rgba[i + 1]), b = Double(rgba[i + 2])
                guard r.isFinite, g.isFinite, b.isFinite else { continue }
                sum += SIMD3(r, g, b)
                count += 1
            }
        }
        guard count > 0 else { return nil }
        return SIMD3(Float(sum.x / count), Float(sum.y / count), Float(sum.z / count))
    }

    /// Computes regional Display P3 linear luminances using log-domain spatial pooling on an
    /// aspect-preserving grid up to 64 cells on the long edge (matching `ToneBaseMeasurement`
    /// spatial pooling) from a rendered print RGBA float buffer.
    ///
    /// `area` keeps the pooling to the pixels inside four corners of the print, unit points
    /// from its top left: a scanned negative's picture area on a print that shows more than
    /// the picture (`PictureAreaFraming`). A region none of it reaches is left out; nil, or an
    /// area that holds no pixel, pools the whole print.
    public static func regionLuminances(
        rgba: UnsafeBufferPointer<Float>,
        width: Int,
        height: Int,
        within area: [SIMD2<Double>]? = nil
    ) -> [Float] {
        if let area, area.count == 4 {
            let inside = regionLuminances(rgba: rgba, width: width, height: height) { x, y in
                PictureAreaFraming.contains(
                    area, SIMD2((Double(x) + 0.5) / Double(width), (Double(y) + 0.5) / Double(height)))
            }
            if !inside.isEmpty { return inside }
        }
        return regionLuminances(rgba: rgba, width: width, height: height) { _, _ in true }
    }

    private static func regionLuminances(
        rgba: UnsafeBufferPointer<Float>,
        width: Int,
        height: Int,
        counts pixel: (_ x: Int, _ y: Int) -> Bool
    ) -> [Float] {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return [] }
        let long = max(width, height)
        let gridEdge = ToneBaseMeasurement.gridEdge
        let cols = min(width, max(1, (width * gridEdge + long / 2) / long))
        let rows = min(height, max(1, (height * gridEdge + long / 2) / long))
        var logSums = [Double](repeating: 0, count: cols * rows)
        var counts = [Int](repeating: 0, count: cols * rows)
        let w = ColorScience.displayP3LuminanceWeights
        let wr = Double(w.0), wg = Double(w.1), wb = Double(w.2)
        for y in 0..<height {
            let gy = min(rows - 1, y * rows / height)
            let rowOffset = y * width
            let gridRow = gy * cols
            for x in 0..<width {
                let gx = min(cols - 1, x * cols / width)
                let i = (rowOffset + x) * 4
                let r = Double(rgba[i]), g = Double(rgba[i + 1]), b = Double(rgba[i + 2])
                guard r.isFinite, g.isFinite, b.isFinite, pixel(x, y) else { continue }
                let luma = max(wr * r + wg * g + wb * b, 1e-6)
                let cell = gridRow + gx
                logSums[cell] += log2(luma)
                counts[cell] += 1
            }
        }
        var result: [Float] = []
        result.reserveCapacity(cols * rows)
        for i in 0..<(cols * rows) where counts[i] > 0 {
            result.append(Float(exp2(logSums[i] / Double(counts[i]))))
        }
        return result
    }

    // MARK: - Feature 1: Eyedropper Print Colour Balance

    /// Solves print-stage colour balance so `sampledRGB` (a grain-averaged linear Display P3 patch
    /// read from the current rendered print) becomes neutral grey at the paper stage.
    ///
    /// Any active `options.grade` (and `options.printFinish` on `stage == .print`) is inverted
    /// first so the solver recovers the true paper output before balancing, ensuring consistent,
    /// idempotent results across all hosts and grades.
    ///
    /// Green is held anchored on Digital Reference, Lab Scan (`screenMagenta = 0`), and Cinema
    /// release print lights (`green` held), and luminance/green is preserved on optical enlargers
    /// by compensating `printer.exposureEV` alongside `magenta` and `yellow` dichroic filtration.
    public static func balanceNeutral(
        sampledRGB: SIMD3<Float>,
        stock: FilmStock,
        options: FotufilmEngine.Options
    ) throws -> ColourSolution {
        let stock = try resolvedStock(stock, options: options)
        // The sampled print carries the print's own exposure, so the balance is solved with it
        // on the medium's exposure, and handed back without it: it is applied again on top.
        let edit = options
        let options = edit.printTimed(for: stock)
        var solution = try balanceNeutralTimed(sampledRGB: sampledRGB, stock: stock,
                                               options: options)
        if var printer = solution.printer, let timed = options.printer?.normalized,
           let own = edit.printer?.normalized {
            printer.exposureEV -= timed.exposureEV - own.exposureEV
            solution.printer = printer.normalized
        }
        if var lights = solution.printerLights {
            let timed = options.printerLights.normalized, own = edit.printerLights.normalized
            for channel in 0..<3 { lights[channel] -= timed[channel] - own[channel] }
            solution.printerLights = lights.normalized
        }
        return solution
    }

    /// Balance on Grey as the print's own colour (`FotufilmEngine.Options.printColourCC`), the one
    /// control every colour print shares: the CC that, on top of `edit`'s, prints the grey
    /// `sampledRGB` (read from the current print made with `printed`) neutral, green held. A
    /// photograph's `printed` options are its edit's; a scanned negative's are the edit made into
    /// its print (`NegativeScanPrint.Reading.printing`), and `edit` is the edit itself.
    public static func balancePrintColour(
        sampledRGB: SIMD3<Float>,
        stock: FilmStock,
        printed: FotufilmEngine.Options,
        edit: FotufilmEngine.Options? = nil
    ) throws -> PrintColourSolution {
        let stock = try resolvedStock(stock, options: printed)
        let timed = printed.printTimed(for: stock)
        let solved = try balanceNeutralTimed(sampledRGB: sampledRGB, stock: stock, options: timed)
        let wanted = PrintColour.held((edit ?? printed).printColourCC)
            + PrintColour.change(from: timed, to: solved, stock: stock)
        let cc = PrintColour.held(wanted)
        let limited = solved.limited || (0..<3).contains { abs(cc[$0] - wanted[$0]) > 1e-3 }
        return PrintColourSolution(cc: cc, limited: limited)
    }

    /// `balanceNeutral` on options whose print exposure is already on the medium's own.
    private static func balanceNeutralTimed(
        sampledRGB: SIMD3<Float>,
        stock: FilmStock,
        options: FotufilmEngine.Options
    ) throws -> ColourSolution {
        let paper = options.paper(for: stock)
        guard let target = target(for: stock, paper: paper) else {
            throw Error.unsupportedMedium
        }
        guard target.supportsColourBalance else {
            throw Error.unsupportedColourBalance
        }
        guard sampledRGB.x.isFinite, sampledRGB.y.isFinite, sampledRGB.z.isFinite else {
            throw Error.clippedSample
        }

        // Undo output grade and scanned-negative print finish (applied after paper output in
        // `Frame.h`: paper -> printFinish [stage == .print] -> grade) so we invert the paper's
        // actual printed colour.
        var paperRGB = sampledRGB
        if !options.grade.isNeutral {
            guard let ungraded = options.grade.invert(paperRGB, in: options.gradeSpace) else {
                throw Error.clippedSample
            }
            paperRGB = ungraded
        }
        if options.stage == .print && !options.printFinish.isNeutral {
            guard let unfinished = options.printFinish.invert(paperRGB) else {
                throw Error.clippedSample
            }
            paperRGB = unfinished
        }

        guard paperRGB.x.isFinite, paperRGB.y.isFinite, paperRGB.z.isFinite else {
            throw Error.clippedSample
        }
        let minChannel = min(paperRGB.x, min(paperRGB.y, paperRGB.z))
        let maxChannel = max(paperRGB.x, max(paperRGB.y, paperRGB.z))
        guard minChannel > 1e-3, maxChannel < 0.995 else {
            throw Error.clippedSample
        }

        switch target {
        case .digitalReference:
            return try solveDigitalReferenceBalance(sampledRGB: paperRGB, stock: stock,
                                                    paper: paper, options: options)
        case .labScan:
            return solveLabScanBalance(sampledRGB: paperRGB, stock: stock,
                                       paper: paper, options: options)
        case .enlarger:
            return solveEnlargerBalance(sampledRGB: paperRGB, stock: stock,
                                        paper: paper, options: options)
        case .printerLights:
            return solvePrinterLightsBalance(sampledRGB: paperRGB, stock: stock,
                                             paper: paper, options: options)
        }
    }

    /// Exact per-channel curve inversion for Digital Reference.
    ///
    /// Because `DigitalReferenceReceiver.rgb` is identical and strictly decreasing in receiver
    /// log-exposure `u` on every channel, inverting `u_c = output^{-1}(sampledRGB[c])`, removing
    /// the current `screenCMY` shift, and setting `screenCyan = (u0_G - u0_R) / 0.30`,
    /// `screenMagenta = 0`, `screenYellow = (u0_G - u0_B) / 0.30` lands the sampled patch
    /// exactly on neutral grey (`R == G == B`) and is strictly idempotent on repeat picks.
    /// Graded Print's highlight roll-off moves every record alike, so it drops out of these
    /// differences and the curve is inverted without it.
    private static func solveDigitalReferenceBalance(
        sampledRGB: SIMD3<Float>,
        stock: FilmStock,
        paper: PrintPaper,
        options: FotufilmEngine.Options
    ) throws -> ColourSolution {
        let style = options.digitalReference
        let grade = SpectralRuntime.effectiveScreenGrade(options.screenGrade, stock: stock,
                                                         paper: paper, digitalReference: style)
        let curve = DigitalReferenceReceiver.curve(for: style, stock: stock)
        let xMid = curve.logExposure(density: curve.dMin + DigitalReferenceReceiver.anchorDensity)
        func output(_ u: Float) -> Float {
            let density = curve.density(logExposure: xMid + u) - curve.dMin
            return DigitalReferenceReceiver.rgb(
                density: SIMD3(repeating: density), style: style, stock: stock, grade: grade,
                rollsOff: false).y
        }
        // Guard against the graded receiver curve's ceiling (~0.991) and floor where inversion
        // saturates.
        let floor = max(1e-3, output(3.0) + 1e-3)
        let ceiling = min(0.995, output(-3.0) - 0.004)
        let minChannel = min(sampledRGB.x, min(sampledRGB.y, sampledRGB.z))
        let maxChannel = max(sampledRGB.x, max(sampledRGB.y, sampledRGB.z))
        guard minChannel > floor, maxChannel < ceiling else {
            throw Error.clippedSample
        }

        func invert(_ value: Float) -> Float {
            // `output(u)` strictly decreases as `u` increases.
            var lo: Float = -3.0, hi: Float = 3.0
            for _ in 0..<44 {
                let mid = (lo + hi) * 0.5
                if output(mid) > value { lo = mid } else { hi = mid }
            }
            return (lo + hi) * 0.5
        }
        let u = SIMD3(invert(sampledRGB.x), invert(sampledRGB.y), invert(sampledRGB.z))
        let currentCMY = SIMD3(
            options.screenCMY.x.isFinite ? min(max(options.screenCMY.x, -1), 1) : 0,
            options.screenCMY.y.isFinite ? min(max(options.screenCMY.y, -1), 1) : 0,
            options.screenCMY.z.isFinite ? min(max(options.screenCMY.z, -1), 1) : 0)
        // Hold magenta at 0 on normal scene-referred edits; on scanned negatives (`stage == .print`),
        // anchor at the printed magenta (which carries any luma-normalized white-balance magenta
        // folded in by `NegativeScanPrint.printing`) so mapping back leaves no green/magenta cast.
        let anchoredMagenta: Float = options.stage == .print ? currentCMY.y : 0
        let currentShift = DigitalReferenceReceiver.colourShift(currentCMY, stock: stock,
                                                                paper: paper)
        // Baseline receiver reads before manual screenCMY.
        let u0 = u - currentShift
        let rawCyan = (u0.y - u0.x) / digitalReferenceCMYStep + anchoredMagenta
        let rawYellow = (u0.y - u0.z) / digitalReferenceCMYStep + anchoredMagenta
        let cyan = min(max(rawCyan, screenCMYRange.lowerBound), screenCMYRange.upperBound)
        let yellow = min(max(rawYellow, screenCMYRange.lowerBound), screenCMYRange.upperBound)
        let limited = abs(cyan - rawCyan) > 1e-4 || abs(yellow - rawYellow) > 1e-4
        return ColourSolution(screenCMY: SIMD3(cyan, anchoredMagenta, yellow), limited: limited)
    }

    /// Exact green-anchored colour balance for Lab Scan (`screenCyan`, `0`, `screenYellow`).
    ///
    /// Inverts `LabScan`'s 3D output calibration table (`paperOutput`) and print curves to recover
    /// the print-stage exposure vector at the sampled patch, then solves the red and blue key
    /// shifts (keeping green key fixed) through the film's characteristic curves and Lab Scan's
    /// spectral masking so the patch prints neutral `(G, G, G)`.
    private static func solveLabScanBalance(
        sampledRGB: SIMD3<Float>,
        stock: FilmStock,
        paper: PrintPaper,
        options: FotufilmEngine.Options
    ) -> ColourSolution {
        let model = NeutralPrintModel(stock: stock, paper: paper, options: options)
        let labLook = SpectralRuntime.effectiveLabScanLook(options.labScanLook, paper: paper)
        let tables = SpectralRuntime.tables(for: stock, paper: paper,
                                            bleachBypass: options.bleachBypass,
                                            labScanLook: labLook)
        let curves = paper.printCurves(for: stock)
        let paperRanges = curves.map { max($0.dMax - $0.dMin, 1e-6) }
        let paperOutput = tables.paperOutput!

        func rgbFromLogExposure(_ x: SIMD3<Float>) -> SIMD3<Float> {
            let act = SIMD3((0..<3).map { c in
                min(max((curves[c].density(logExposure: x[c]) - curves[c].dMin) / paperRanges[c], 0), 1)
            })
            return paperOutput.sample(act)
        }

        let currentCMY = SIMD3(
            options.screenCMY.x.isFinite ? min(max(options.screenCMY.x, -1), 1) : 0,
            options.screenCMY.y.isFinite ? min(max(options.screenCMY.y, -1), 1) : 0,
            options.screenCMY.z.isFinite ? min(max(options.screenCMY.z, -1), 1) : 0
        )
        // Hold magenta at 0 on normal scene-referred edits; on scanned negatives (`stage == .print`),
        // preserve any white-balance magenta component already folded into `printedOptions.screenCMY`
        // so mapping back to user edit controls leaves `edit.screenCMY.y == 0` with zero residual.
        let anchoredMagenta: Float = options.stage == .print ? currentCMY.y : 0

        let mids = paper.printExposureMidpoints(for: stock)
        let xStart = SIMD3(mids[0], mids[1], mids[2])
        let xSample = invertPrintLogExposure(target: sampledRGB, start: xStart,
                                             evaluate: rgbFromLogExposure)

        let reexposesFilm = options.stage.readsScene
        let setup = LabScanTiming.setup(
            for: stock,
            sceneHighlightStops: reexposesFilm ? options.sceneHighlightStops : nil,
            sceneMedianStops: reexposesFilm ? options.sceneToneStops?.x : nil,
            exposureEV: options.exposureEV,
            scanExposure: options.screenExposureEV,
            keys: currentCMY,
            reexposesFilm: reexposesFilm)
        let points = LabScanTiming.profilePoints(for: stock)
        let editMasking = SIMD3(stock.printingContrastScale(correction: options.printCorrection,
                                                            paper: paper))
        let totalScale = editMasking * setup.scale

        // Recover each channel's true film log-exposure (including `setup.shift + currentKeyLogE`)
        // from `xSample` so moving red/blue keys evaluates each record at its actual local slope
        // (toe, straight line, or shoulder) rather than assuming all three records share green's stop.
        let baseMids = paper.printExposureMidpoints(for: stock)
        let currentKeyLogE = -LabScanTiming.keyReach * currentCMY
        let bleachBypass = options.bleachBypass
        let fallbackFilmLogE = model.invertStop(targetLuminance: sampledRGB.y) * Float(log10(2.0))
            + setup.shift
        var baseFilmLogE = SIMD3(repeating: fallbackFilmLogE)
        if reexposesFilm {
            for c in 0..<3 {
                let scaleC = totalScale[c]
                guard abs(scaleC) > 1e-4 else { continue }
                let actualRead = ((xSample[c] - baseMids[c]) * paper.exposureDirection
                                  - setup.print[c]) / scaleC
                var lo: Float = -3.0, hi: Float = 3.0
                let rLo = LabScanTiming.reads(for: stock, logExposures: SIMD3(repeating: lo),
                                              bleachBypass: bleachBypass)[c]
                let rHi = LabScanTiming.reads(for: stock, logExposures: SIMD3(repeating: hi),
                                              bleachBypass: bleachBypass)[c]
                let inc = rHi >= rLo
                for _ in 0..<28 {
                    let mid = (lo + hi) * 0.5
                    let r = LabScanTiming.reads(for: stock, logExposures: SIMD3(repeating: mid),
                                                bleachBypass: bleachBypass)[c]
                    if inc {
                        if r < actualRead { lo = mid } else { hi = mid }
                    } else {
                        if r > actualRead { lo = mid } else { hi = mid }
                    }
                }
                baseFilmLogE[c] = (lo + hi) * 0.5 - currentKeyLogE[c]
            }
        }

        func deltaPrintLogExposure(for candidateCMY: SIMD3<Float>) -> SIMD3<Float> {
            let newKeyLogE = -LabScanTiming.keyReach * candidateCMY
            if reexposesFilm {
                let oldRead = LabScanTiming.reads(
                    for: stock, logExposures: baseFilmLogE + currentKeyLogE,
                    bleachBypass: bleachBypass)
                let newRead = LabScanTiming.reads(
                    for: stock, logExposures: baseFilmLogE + newKeyLogE,
                    bleachBypass: bleachBypass)
                return (newRead - oldRead) * totalScale * paper.exposureDirection
            } else {
                // `LabScanTiming.setup` applies `keyShift` from the unbleached profile curve when
                // `!reexposesFilm`.
                let oldShift = LabScanTiming.reads(for: stock, logExposures: currentKeyLogE)
                let newShift = LabScanTiming.reads(for: stock, logExposures: newKeyLogE)
                return (newShift - oldShift) * points.masking * paper.exposureDirection
            }
        }

        var cyan = currentCMY.x
        var yellow = currentCMY.z
        func residual(_ c: Float, _ y: Float) -> SIMD2<Float> {
            let candidate = SIMD3(c, anchoredMagenta, y)
            let rgb = rgbFromLogExposure(xSample + deltaPrintLogExposure(for: candidate))
            let g = max(rgb.y, 1e-6)
            return SIMD2(log(max(rgb.x, 1e-6) / g), log(max(rgb.z, 1e-6) / g))
        }
        (cyan, yellow) = solve2D(x: cyan, y: yellow, xRange: screenCMYRange, yRange: screenCMYRange,
                                 step: 0.002, iterations: 24, residual: residual)
        let res = residual(cyan, yellow)
        let limited = max(abs(res.x), abs(res.y)) > 2e-3
        return ColourSolution(screenCMY: SIMD3(cyan, anchoredMagenta, yellow), limited: limited)
    }

    /// Exact colour balance for optical reflection papers under a simulated enlarger.
    ///
    /// Solves `(exposureEV, magenta, yellow)` through the enlarger's spectral lamp, dichroic
    /// filters, paper sensitivities, characteristic curves, and viewing illuminant so the sampled
    /// patch becomes neutral `(G, G, G)` at its original green luminance.
    private static func solveEnlargerBalance(
        sampledRGB: SIMD3<Float>,
        stock: FilmStock,
        paper: PrintPaper,
        options: FotufilmEngine.Options
    ) -> ColourSolution {
        let currentPrinter = PrinterProfile.resolved(options.printer, stock: stock, paper: paper)
        let startPrinter = currentPrinter ?? .simulatedTungsten.normalized
        let model = NeutralPrintModel(stock: stock, paper: paper, options: options)
        let callier = options.enlarger.callierCoefficient(for: stock, paper: paper)
        let silverCallier = callier == 1 ? Float(1) : Enlarger.silverCallierCoefficient
        let bleach = SpectralRuntime.retainedSilverFraction(options.bleachBypass, stock: stock)
        let dMin = stock.curves.map(\.dMin)
        let basis = stock.isReversal ? SpectralRuntime.neutralDensityBasis(for: stock) : nil
        func aligned(_ density: [Float]) -> [Float] { basis?(density) ?? density }

        let tables = SpectralRuntime.tables(
            for: stock, paper: paper, bleachBypass: options.bleachBypass,
            printViewingKelvin: options.printViewingKelvin, printSurface: options.printSurface,
            callier: callier, printer: currentPrinter)
        let curves = paper.printCurves(for: stock)
        let paperRanges = curves.map { max($0.dMax - $0.dMin, 1e-6) }
        let paperOutput = tables.paperOutput!

        func rgbFromLogExposure(_ x: SIMD3<Float>) -> SIMD3<Float> {
            let act = SIMD3((0..<3).map { c in
                min(max((curves[c].density(logExposure: x[c]) - curves[c].dMin) / paperRanges[c], 0), 1)
            })
            return paperOutput.sample(act)
        }

        let mids = paper.printExposureMidpoints(for: stock)
        let xStart = SIMD3(mids[0], mids[1], mids[2])
        let xSample = invertPrintLogExposure(target: sampledRGB, start: xStart,
                                             evaluate: rgbFromLogExposure)

        let patchStop = model.invertStop(targetLuminance: sampledRGB.y)
        let rawPatchDensity = (0..<3).map {
            stock.developedDensity(layer: $0, logExposure: patchStop * Float(log10(2.0)))
        }
        let alignedPatch = aligned(rawPatchDensity).map { $0 * callier }
        let patchNeutralSilver = silverCallier * SpectralRuntime.retainedSilverDensity(
            rawPatchDensity, dMin: dMin, fraction: bleach)

        let midRaw = (0..<3).map { stock.developedDensity(layer: $0, logExposure: 0) }
        let midDensityScaled = aligned(midRaw).map { $0 * callier }
        let midNeutralSilver = silverCallier * SpectralRuntime.retainedSilverDensity(
            midRaw, dMin: dMin, fraction: bleach)

        let tungstenMidEnergy = SpectralRuntime.paperExposure(
            density: midDensityScaled, stock: stock,
            lamp: PrinterProfile.simulatedTungsten.filteredSpectrum,
            paperSensitivity: paper.sensitivity,
            neutralDensity: midNeutralSilver, densityScale: callier)
        let tungstenCastOffset = SpectralRuntime.referenceCastOffset(
            midEnergy: tungstenMidEnergy, stock: stock, paper: paper)

        func relativeLog(lamp: [Float], midEnergy: SIMD3<Float>,
                         castOffset: SIMD3<Float>) -> SIMD3<Float> {
            let e = SpectralRuntime.paperExposure(
                density: alignedPatch, stock: stock, lamp: lamp,
                paperSensitivity: paper.sensitivity,
                neutralDensity: patchNeutralSilver, densityScale: callier)
            return SIMD3(
                log10(max(e.x, 1e-20) / max(midEnergy.x, 1e-20)),
                log10(max(e.y, 1e-20) / max(midEnergy.y, 1e-20)),
                log10(max(e.z, 1e-20) / max(midEnergy.z, 1e-20))) + castOffset
        }

        // Baseline print log-exposure contribution for the current render. When a simulated printer
        // is already active, `FilmEngine` uses unit contrast (`1`) rather than
        // `printingContrastScale`; when no printer was active yet, the current render used the
        // auto-enlarger lamp with `printingContrastScale`, so we undo `defaultMasking` on
        // `xSample - xStart` to recover the unscaled relative log-exposure of the patch.
        let perStop = Float(log10(2.0))
        let baseUnscaledX: SIMD3<Float>
        let baseApproxTerm: SIMD3<Float>
        if let activePrinter = currentPrinter {
            baseUnscaledX = xSample
            baseApproxTerm = relativeLog(lamp: activePrinter.filteredSpectrum,
                                         midEnergy: tungstenMidEnergy,
                                         castOffset: tungstenCastOffset)
                + SIMD3(repeating: activePrinter.exposureEV * perStop)
        } else {
            let defaultIllum = SpectralRuntime.printingIllumination(
                stock: stock, paper: paper, density: midDensityScaled,
                dyes: stock.spectralProfile.imageDyeDensity,
                neutralDensity: midNeutralSilver, densityScale: callier)
            let defaultCastOffset = SpectralRuntime.referenceCastOffset(
                midEnergy: defaultIllum.referenceEnergy, stock: stock, paper: paper)
            let defaultMasking = SIMD3(stock.printingContrastScale(
                correction: options.printCorrection, paper: paper))
            let safeMask = SIMD3(max(defaultMasking.x, 1e-4),
                                 max(defaultMasking.y, 1e-4),
                                 max(defaultMasking.z, 1e-4))
            baseUnscaledX = xStart + (xSample - xStart) / safeMask
            baseApproxTerm = relativeLog(lamp: defaultIllum.lamp,
                                         midEnergy: defaultIllum.referenceEnergy,
                                         castOffset: defaultCastOffset)
        }

        let targetRGB = SIMD3(repeating: sampledRGB.y)

        func candidateRGB(_ p: PrinterProfile) -> SIMD3<Float> {
            // Active `PrinterProfile` always runs with unit print contrast (`FilmEngine`:
            // `printer == nil ? printingContrastScale : [1, 1, 1]`).
            let candRel = relativeLog(lamp: p.filteredSpectrum,
                                      midEnergy: tungstenMidEnergy,
                                      castOffset: tungstenCastOffset)
            let candTerm = candRel + SIMD3(repeating: p.exposureEV * perStop)
            let x = baseUnscaledX + paper.exposureDirection * (candTerm - baseApproxTerm)
            return rgbFromLogExposure(x)
        }

        func residual(_ p: PrinterProfile) -> SIMD3<Float> {
            let rgb = candidateRGB(p)
            return SIMD3(log(max(rgb.x, 1e-6) / targetRGB.x),
                         log(max(rgb.y, 1e-6) / targetRGB.y),
                         log(max(rgb.z, 1e-6) / targetRGB.z))
        }

        var p = startPrinter
        func shifted(_ src: PrinterProfile, axis: Int, by delta: Float) -> PrinterProfile {
            var next = src
            switch axis {
            case 0: next.exposureEV += delta
            case 1: next.magenta += delta
            default: next.yellow += delta
            }
            return next.normalized
        }
        func axisValue(_ src: PrinterProfile, _ axis: Int) -> Float {
            axis == 0 ? src.exposureEV : axis == 1 ? src.magenta : src.yellow
        }
        for _ in 0..<30 {
            let f = residual(p)
            if max(abs(f.x), max(abs(f.y), abs(f.z))) < 2e-4 { break }
            var cols = [SIMD3<Float>]()
            for axis in 0..<3 {
                let lo = shifted(p, axis: axis, by: -0.002)
                let hi = shifted(p, axis: axis, by: 0.002)
                let span = axisValue(hi, axis) - axisValue(lo, axis)
                cols.append(abs(span) > 1e-6 ? (residual(hi) - residual(lo)) / span : .zero)
            }
            guard let stepVec = solveDampedNormal3(columns: cols, residual: f, reg: 1e-5) else {
                break
            }
            let err2 = (f * f).sum()
            var scale: Float = 1
            var accepted = false
            for _ in 0..<10 {
                let cand = PrinterProfile(
                    lampKelvin: p.lampKelvin,
                    exposureEV: p.exposureEV + scale * stepVec.x,
                    magenta: p.magenta + scale * stepVec.y,
                    yellow: p.yellow + scale * stepVec.z).normalized
                let cf = residual(cand)
                if (cf * cf).sum() < err2 {
                    p = cand
                    accepted = true
                    break
                }
                scale *= 0.5
            }
            if !accepted { break }
        }
        let finalErr = residual(p)
        let limited = max(abs(finalErr.x), max(abs(finalErr.y), abs(finalErr.z))) > 5e-3
        return ColourSolution(printer: p, limited: limited)
    }

    /// Exact green-anchored colour balance for cinema release print stocks (`PrinterLights`).
    ///
    /// Holds `green` fixed and solves `(red, blue)` printer lights in `1...50` through the
    /// additive release printer's spectral beams and dye sensitivities so the sampled patch prints
    /// neutral (`R == G == B`).
    private static func solvePrinterLightsBalance(
        sampledRGB: SIMD3<Float>,
        stock: FilmStock,
        paper: PrintPaper,
        options: FotufilmEngine.Options
    ) -> ColourSolution {
        let baseLights = options.printerLights.normalized
        let model = NeutralPrintModel(stock: stock, paper: paper, options: options)
        let bleach = SpectralRuntime.retainedSilverFraction(options.bleachBypass, stock: stock)
        let dMin = stock.curves.map(\.dMin)
        let tables = SpectralRuntime.tables(
            for: stock, paper: paper, bleachBypass: options.bleachBypass,
            printViewingKelvin: options.printViewingKelvin, printSurface: options.printSurface,
            printerLights: baseLights)
        let curves = paper.printCurves(for: stock)
        let paperRanges = curves.map { max($0.dMax - $0.dMin, 1e-6) }
        let paperOutput = tables.paperOutput!
        let masking = SIMD3(stock.printingContrastScale(correction: options.printCorrection,
                                                        paper: paper))

        func rgbFromLogExposure(_ x: SIMD3<Float>) -> SIMD3<Float> {
            let act = SIMD3((0..<3).map { c in
                min(max((curves[c].density(logExposure: x[c]) - curves[c].dMin) / paperRanges[c], 0), 1)
            })
            return paperOutput.sample(act)
        }

        let mids = paper.printExposureMidpoints(for: stock)
        let xStart = SIMD3(mids[0], mids[1], mids[2])
        let xSample = invertPrintLogExposure(target: sampledRGB, start: xStart,
                                             evaluate: rgbFromLogExposure)

        let midDensity = (0..<3).map { stock.developedDensity(layer: $0, logExposure: 0) }
        let midSilver = SpectralRuntime.retainedSilverDensity(midDensity, dMin: dMin,
                                                              fraction: bleach)
        let patchStop = model.invertStop(targetLuminance: sampledRGB.y)
        let patchDensity = (0..<3).map {
            stock.developedDensity(layer: $0, logExposure: patchStop * Float(log10(2.0)))
        }
        let patchSilver = SpectralRuntime.retainedSilverDensity(patchDensity, dMin: dMin,
                                                                fraction: bleach)

        func relativeLogEnergy(_ lights: PrinterLights) -> SIMD3<Float> {
            let illum = SpectralRuntime.printingIllumination(
                stock: stock, paper: paper, density: midDensity,
                dyes: stock.spectralProfile.imageDyeDensity,
                neutralDensity: midSilver, lights: lights)
            let e = SpectralRuntime.paperExposure(
                density: patchDensity, stock: stock, lamp: illum.lamp,
                paperSensitivity: paper.sensitivity, neutralDensity: patchSilver)
            return SIMD3((0..<3).map {
                log10(max(e[$0], 1e-12) / max(illum.referenceEnergy[$0], 1e-12))
            })
        }
        let baseRel = relativeLogEnergy(baseLights)

        func residual(_ red: Float, _ blue: Float) -> SIMD2<Float> {
            let cand = PrinterLights(red: red, green: baseLights.green, blue: blue).normalized
            let delta = (relativeLogEnergy(cand) - baseRel) * masking * paper.exposureDirection
            let rgb = rgbFromLogExposure(xSample + delta)
            let g = max(rgb.y, 1e-6)
            return SIMD2(log(max(rgb.x, 1e-6) / g), log(max(rgb.z, 1e-6) / g))
        }

        let (solvedR, solvedB) = solve2D(
            x: baseLights.red, y: baseLights.blue,
            xRange: PrinterLights.range, yRange: PrinterLights.range,
            step: 0.05, iterations: 24, residual: residual)
        let res = residual(solvedR, solvedB)
        let limited = max(abs(res.x), abs(res.y)) > 5e-3
        let result = PrinterLights(red: solvedR, green: baseLights.green, blue: solvedB).normalized
        return ColourSolution(printerLights: result, limited: limited)
    }

    // MARK: - Feature 2: Print-Stage Auto-Exposure

    /// Solves print-stage auto-exposure from neutral scene regional stops (`ToneBaseMeasurement`
    /// metered with neutral balance 1, gain 1 — the same input `AutoAdjustment.solve` takes).
    ///
    /// Leaves camera/film `exposureEV`, `highlights`, and `shadows` untouched so the negative keeps
    /// its true exposure character, and solves the active medium's print exposure (`screenExposureEV`,
    /// `printer.exposureEV`, or uniform `printerLights` shift) to land the frame cleanly on the print.
    public static func autoExposure(
        scene neutralScene: AutoAdjustment.SceneStops,
        stock: FilmStock,
        options: FotufilmEngine.Options
    ) throws -> ExposureSolution {
        let stock = try resolvedStock(stock, options: options)
        let options = options.printTimed(for: stock)
        let paper = options.paper(for: stock)
        guard let target = target(for: stock, paper: paper) else {
            throw Error.unsupportedMedium
        }
        guard neutralScene.median.isFinite, neutralScene.bright.isFinite,
              neutralScene.dark.isFinite else {
            throw Error.emptyScene
        }

        let ev = options.exposureEV.isFinite ? options.exposureEV : 0
        // `FilmEngine` meters the unshaped frame after `exposureEV` and before `filmBoost` or tone
        // masks (`ToneBase.swift`, `FilmEngine.swift`).
        let unshapedExposed = AutoAdjustment.SceneStops(
            median: neutralScene.median + ev,
            bright: neutralScene.bright + ev,
            dark: neutralScene.dark + ev)

        // Include per-frame Auto Levels / Lab Scan metering only when the pipeline actually meters
        // the scene (`options.stage.readsScene`).
        var meteredOptions = options
        if options.stage.readsScene {
            if paper == .screen && options.digitalReference == .autoLevels {
                if meteredOptions.sceneHighlightStops == nil {
                    meteredOptions.sceneHighlightStops = DigitalReferenceReceiver.retimeHighlight(
                        unshapedExposed, exposureEV: ev)
                }
                if meteredOptions.sceneToneStops == nil {
                    meteredOptions.sceneToneStops = SIMD3(unshapedExposed.median,
                                                          unshapedExposed.dark,
                                                          unshapedExposed.bright)
                }
            } else if paper == .labScan && !stock.isReversal {
                if meteredOptions.sceneHighlightStops == nil {
                    meteredOptions.sceneHighlightStops = LabScanTiming.highlight(unshapedExposed)
                }
                if meteredOptions.sceneToneStops == nil {
                    meteredOptions.sceneToneStops = SIMD3(unshapedExposed.median,
                                                          unshapedExposed.dark,
                                                          unshapedExposed.bright)
                }
            }
        }

        // Mirror `FilmEngine.swift`'s tone-key, Auto Levels compression, Lab Scan dodging, and
        // `Exposure.h`'s highlight/shadow masks on the unshaped scene stops to get the effective
        // stops reaching the film (before `filmBoost`, which `NeutralPrintModel` adds).
        let exposedScene: AutoAdjustment.SceneStops
        if options.stage.readsScene {
            let white = paper == .screen && options.digitalReference == .autoLevels
                && DigitalReferenceReceiver.keysTone(stock)
                ? meteredOptions.sceneHighlightStops : nil
            let filmBoost = white.map {
                DigitalReferenceReceiver.filmBoost(for: stock, white: $0, exposureEV: ev)
            } ?? 0
            let labScanReading = paper == .labScan && !stock.isReversal
                && !stock.isReflectionPrint && meteredOptions.sceneHighlightStops != nil
            let dodge = labScanReading ? meteredOptions.sceneToneStops.map {
                LabScanTiming.dodge(
                    AutoAdjustment.SceneStops(median: $0.x, bright: $0.z, dark: $0.y),
                    strength: options.labScanDodging)
            } : nil
            let toneKey = white.map { DigitalReferenceReceiver.toneKey(white: $0) + filmBoost }
                ?? dodge?.key
            let compression = white.flatMap { white in
                meteredOptions.sceneToneStops.map {
                    DigitalReferenceReceiver.toneCompression(
                        for: stock,
                        AutoAdjustment.SceneStops(median: $0.x, bright: $0.z, dark: $0.y),
                        white: white)
                }
            } ?? dodge.map { (hold: $0.hold, lift: $0.lift) }
            let held = max(options.highlights - (compression?.hold ?? 0), -1)
            let shadowLift = min(compression?.lift ?? 0, max(1 - options.shadows, 0))
            let shadowAmount = options.shadows + shadowLift

            func shaped(_ stop: Float) -> Float {
                let base = stop + ev
                let keyed = (base + filmBoost) - (toneKey ?? 0)
                var s = base
                if held != 0, keyed > 0 {
                    s += 3 * held * AutoAdjustment.toneMask(keyed)
                }
                if shadowAmount != 0, keyed < 0 {
                    s += 3 * shadowAmount * AutoAdjustment.toneMask(-keyed)
                }
                return s
            }
            exposedScene = AutoAdjustment.SceneStops(
                median: shaped(neutralScene.median),
                bright: shaped(neutralScene.bright),
                dark: shaped(neutralScene.dark))
        } else {
            exposedScene = unshapedExposed
        }

        return solveAutoExposureFromFilmStops(
            exposedScene: exposedScene,
            stock: stock,
            paper: paper,
            target: target,
            meteredOptions: meteredOptions,
            referenceSourceOptions: options)
    }

    /// Solves print-stage auto-exposure directly from regional Display P3 linear luminances of the
    /// current rendered print (for scanned negatives or pre-rendered print buffers that have no
    /// scene-referred input).
    public static func autoExposure(
        printLuminances: [Float],
        stock: FilmStock,
        options: FotufilmEngine.Options
    ) throws -> ExposureSolution {
        let stock = try resolvedStock(stock, options: options)
        let options = options.printTimed(for: stock)
        let paper = options.paper(for: stock)
        guard let target = target(for: stock, paper: paper) else {
            throw Error.unsupportedMedium
        }
        let sorted = printLuminances.filter { $0.isFinite && $0 >= 0 }.sorted()
        guard !sorted.isEmpty else { throw Error.emptyScene }
        func percentile(_ q: Float) -> Float {
            let pos = q * Float(sorted.count - 1)
            let lo = Int(pos), hi = min(lo + 1, sorted.count - 1)
            return sorted[lo] + (pos - Float(lo)) * (sorted[hi] - sorted[lo])
        }

        // Undo output grade and scanned-negative print finish on the sampled print percentiles so
        // the paper model recovers the true underlying film stops without re-shaping.
        func paperLuminance(from outputLuma: Float) -> Float {
            var y = max(outputLuma, 0)
            if !options.grade.isNeutral {
                y = invertGradeLuminance(outputLuminance: y, grade: options.grade,
                                         space: options.gradeSpace)
            }
            if options.stage == .print && !options.printFinish.isNeutral {
                y = options.printFinish.invertLuminance(y)
            }
            return y
        }

        let medianLuma = max(paperLuminance(from: percentile(0.50)), 1e-4)
        let brightLuma = max(paperLuminance(from: percentile(0.995)), medianLuma)
        let darkLuma = max(paperLuminance(from: percentile(0.005)), 1e-5)

        // Invert the current edit's neutral print tone scale once to recover the effective film
        // stops that produced the current print's percentiles.
        let currentModel = NeutralPrintModel(stock: stock, paper: paper, options: options)
        let currentMedianStop = currentModel.invertStop(targetLuminance: medianLuma)
        let currentBrightStop = currentModel.invertStop(targetLuminance: brightLuma)
        let currentDarkStop = currentModel.invertStop(targetLuminance: darkLuma)

        // The recovered stops already reflect the printed photograph's tone shaping and metering;
        // solve directly against `options` without re-applying `shaped()` or re-metering.
        let exposedScene = AutoAdjustment.SceneStops(
            median: currentMedianStop,
            bright: currentBrightStop,
            dark: currentDarkStop)
        return solveAutoExposureFromFilmStops(
            exposedScene: exposedScene,
            stock: stock,
            paper: paper,
            target: target,
            meteredOptions: options,
            referenceSourceOptions: options)
    }

    private static func solveAutoExposureFromFilmStops(
        exposedScene: AutoAdjustment.SceneStops,
        stock: FilmStock,
        paper: PrintPaper,
        target: Target,
        meteredOptions: FotufilmEngine.Options,
        referenceSourceOptions: FotufilmEngine.Options
    ) -> ExposureSolution {
        // The scene stop whose print luminance should land at the medium's calibrated reference
        // white (`referenceWhiteStops` on a neutral 0 EV print): the scene's highlight, unless
        // that would print its median under where a meter places it
        // (`AutoAdjustment.medianTarget`). A bright sky, a window or a glint past it is left to
        // the print's shoulder instead of darkening everything else.
        let highlightSpan = min(
            max(exposedScene.bright - exposedScene.median,
                AutoAdjustment.kLeastHighlightSpan),
            referenceWhiteStops - AutoAdjustment.medianTarget(exposedScene))
        let anchorStop = exposedScene.median + highlightSpan

        // Reference print luminance: where a standard calibrated 0 EV frame's highlight sits on this
        // stock + medium + grade + surface/light setup.
        var referenceOptions = referenceSourceOptions
        referenceOptions.exposureEV = 0
        referenceOptions.screenExposureEV = 0
        referenceOptions.sceneHighlightStops = nil
        referenceOptions.sceneToneStops = nil
        referenceOptions.sceneChannelMedians = nil
        if case .enlarger = target {
            // A simulated printer's exposure, or without one the paper's own.
            if var refPrinter = referenceSourceOptions.printer?.normalized {
                refPrinter.exposureEV = 0
                referenceOptions.printer = refPrinter
            } else {
                referenceOptions.paperExposureEV = 0
            }
        } else if case .printerLights = target {
            // Preserve the user's colour balance offsets while anchoring green at centre 25.
            let p = referenceSourceOptions.printerLights.normalized
            referenceOptions.printerLights = PrinterLights(
                red: PrinterLights.centre + (p.red - p.green),
                green: PrinterLights.centre,
                blue: PrinterLights.centre + (p.blue - p.green)).normalized
        }

        let targetReferenceStop: Float
        if paper == .screen && referenceSourceOptions.digitalReference == .autoLevels
            && !stock.isReversal {
            if referenceOptions.stage.readsScene {
                // Calibrated standard 0 EV frame retimed through Auto Levels lands its highlight
                // directly on `gradedWhiteRead` (L* 95), so a normal 0 EV frame solves to 0.00 EV.
                let standardScene = AutoAdjustment.SceneStops(
                    median: 0, bright: referenceWhiteStops, dark: -2.5)
                let refWhite = DigitalReferenceReceiver.retimeHighlight(standardScene, exposureEV: 0)
                referenceOptions.sceneHighlightStops = refWhite
                referenceOptions.sceneToneStops = SIMD3(0, -2.5, referenceWhiteStops)
                targetReferenceStop = refWhite
            } else {
                // Scanned negative (`stage == .print`, `filmBoost == 0`): placing `printWhiteOverGrey`
                // on `sceneHighlightStops` lands `printWhiteOverGrey` directly on `gradedWhiteRead`.
                referenceOptions.sceneHighlightStops = DigitalReferenceReceiver.printWhiteOverGrey
                targetReferenceStop = DigitalReferenceReceiver.printWhiteOverGrey
            }
        } else {
            if paper == .labScan && !stock.isReversal && referenceOptions.stage.readsScene {
                // The scanner sets up every frame, so a standard one is read with its own setup.
                let standardScene = AutoAdjustment.SceneStops(
                    median: 0, bright: referenceWhiteStops, dark: -2.5)
                referenceOptions.sceneHighlightStops = LabScanTiming.highlight(standardScene)
                referenceOptions.sceneToneStops = SIMD3(0, -2.5, referenceWhiteStops)
            }
            targetReferenceStop = referenceWhiteStops
        }

        // Hoist the candidate forward model once so bisection performs zero 33^3 table rebuilds
        // and zero cache evictions across all four media.
        let solveOptions = meteredOptions
        let solveModel = NeutralPrintModel(stock: stock, paper: paper, options: solveOptions)

        // Evaluate reference target luminance: on cinema printer lights, reuse `solveModel`'s
        // already-cached `paperOutput` with green anchored at centre 25 so even non-25 edits
        // trigger zero extra 33^3 table builds.
        let evaluateReference: (Float) -> Float
        if case .printerLights = target {
            let p = referenceSourceOptions.printerLights.normalized
            let refLights = PrinterLights(
                red: PrinterLights.centre + (p.red - p.green),
                green: PrinterLights.centre,
                blue: PrinterLights.centre + (p.blue - p.green)).normalized
            evaluateReference = { stop in
                solveModel.luminance(filmStop: stop, printerLights: refLights)
            }
        } else {
            let referenceModel = NeutralPrintModel(stock: stock, paper: paper,
                                                   options: referenceOptions)
            evaluateReference = { stop in referenceModel.luminance(filmStop: stop) }
        }
        // On high-contrast setups (e.g. skip-bleach / high paper grade), diffuse white can sit on
        // the output curve's flat white ceiling where bisection becomes ill-posed. Step the paired
        // comparison point down toward mid-grey until the reference luminance sits strictly below
        // the medium's white ceiling.
        let ceiling = max(evaluateReference(8.0), evaluateReference(-8.0))
        var compareRefStop = targetReferenceStop
        var compareAnchorStop = anchorStop
        var targetLuminance = evaluateReference(compareRefStop)
        if paper == .labScan, let highlight = meteredOptions.sceneHighlightStops {
            // The scanner has already brought this frame's highlight toward its own white. What it
            // sets lighter than the standard frame's, before the edit's exposure, is not taken back.
            let ev = meteredOptions.exposureEV.isFinite ? meteredOptions.exposureEV : 0
            var unedited = meteredOptions
            unedited.exposureEV = 0
            unedited.sceneHighlightStops = highlight - ev
            unedited.sceneToneStops = meteredOptions.sceneToneStops.map { $0 - ev }
            targetLuminance = max(
                targetLuminance,
                NeutralPrintModel(stock: stock, paper: paper, options: unedited)
                    .luminance(filmStop: anchorStop - ev, screenExposureEV: 0))
        }
        while targetLuminance >= ceiling - 0.025 && compareRefStop > 0 {
            let step = min(Float(0.5), compareRefStop)
            compareRefStop -= step
            compareAnchorStop -= step
            targetLuminance = evaluateReference(compareRefStop)
        }

        return solveExposureControl(
            target: target,
            options: solveOptions,
            model: solveModel,
            anchorStop: compareAnchorStop,
            targetLuminance: targetLuminance)
    }

    /// Bisects the active medium's print exposure control so `model` matches `targetLuminance`,
    /// respecting the control's sign/direction and range limits.
    private static func solveExposureControl(
        target: Target,
        options: FotufilmEngine.Options,
        model: NeutralPrintModel,
        anchorStop: Float,
        targetLuminance: Float
    ) -> ExposureSolution {
        func bisectControl(range: ClosedRange<Float>,
                           eval: (Float) -> Float) -> (value: Float, limited: Bool) {
            let loVal = eval(range.lowerBound)
            let hiVal = eval(range.upperBound)
            let increasing = hiVal >= loVal
            let minLuma = min(loVal, hiVal)
            let maxLuma = max(loVal, hiVal)
            if targetLuminance <= minLuma + 1e-5 {
                return (increasing ? range.lowerBound : range.upperBound,
                        targetLuminance < minLuma - 2e-3)
            }
            if targetLuminance >= maxLuma - 1e-5 {
                return (increasing ? range.upperBound : range.lowerBound,
                        targetLuminance > maxLuma + 2e-3)
            }
            var lo = range.lowerBound, hi = range.upperBound
            for _ in 0..<36 {
                let mid = (lo + hi) * 0.5
                let luma = eval(mid)
                if increasing {
                    if luma < targetLuminance { lo = mid } else { hi = mid }
                } else {
                    if luma > targetLuminance { lo = mid } else { hi = mid }
                }
            }
            return ((lo + hi) * 0.5, false)
        }

        switch target {
        case .digitalReference, .labScan:
            let (ev, limited) = bisectControl(range: screenExposureSolveRange) { val in
                model.luminance(filmStop: anchorStop, screenExposureEV: val)
            }
            return ExposureSolution(screenExposureEV: ev, limited: limited)

        case .enlarger:
            guard let base = options.printer?.normalized else {
                // No simulated printer: the calibrated setup's own exposure.
                let (ev, limited) = bisectControl(range: PrinterProfile.exposureRange) { val in
                    model.luminance(filmStop: anchorStop, paperExposureEV: val)
                }
                return ExposureSolution(paperExposureEV: ev, limited: limited)
            }
            let (ev, limited) = bisectControl(range: PrinterProfile.exposureRange) { val in
                var p = base
                p.exposureEV = val
                return model.luminance(filmStop: anchorStop, printer: p)
            }
            var solved = base
            solved.exposureEV = ev
            return ExposureSolution(printer: solved.normalized, limited: limited)

        case .printerLights:
            let base = options.printerLights.normalized
            // Move R, G, and B together by the same printer-point offset so colour balance holds.
            let dR = base.red - base.green
            let dB = base.blue - base.green
            let minGreen = max(PrinterLights.range.lowerBound,
                               max(PrinterLights.range.lowerBound - dR,
                                   PrinterLights.range.lowerBound - dB))
            let maxGreen = min(PrinterLights.range.upperBound,
                               min(PrinterLights.range.upperBound - dR,
                                   PrinterLights.range.upperBound - dB))
            let range = minGreen <= maxGreen ? (minGreen...maxGreen) : PrinterLights.range
            let (green, limited) = bisectControl(range: range) { g in
                let lights = PrinterLights(red: g + dR, green: g, blue: g + dB).normalized
                return model.luminance(filmStop: anchorStop, printerLights: lights)
            }
            let solved = PrinterLights(red: green + dR, green: green, blue: green + dB).normalized
            return ExposureSolution(printerLights: solved, limited: limited)
        }
    }

    // MARK: - Developed Stock Resolution

    /// Resolves push/pull development, expiry, and reciprocity identically to `FilmEngine`.
    private static func resolvedStock(
        _ stock: FilmStock,
        options: FotufilmEngine.Options
    ) throws -> FilmStock {
        let developed = try stock.pushed(stops: options.developmentEV)
        return developed.expired(years: max(options.expiredYears, 0))
            .reciprocity(shutterSeconds: options.shutterSeconds ?? 0)
    }

    // MARK: - Hoisted Forward Print Luminance Model

    /// Precomputed neutral forward model for one `(stock, paper, options)` configuration.
    ///
    /// Builds spectral readers, viewing output tables (`paperOutput`), and reference energies once
    /// so bisection over film stops, `screenExposureEV`, `printer.exposureEV`, or `printerLights`
    /// runs in microseconds without rebuilding 33³ LUTs or evicting the engine's spectral cache.
    private struct NeutralPrintModel {
        private enum Kind {
            case positiveLevelled(
                read: SpectralRuntime.PositiveScreenRead,
                levelsShift: Float,
                curve: CharacteristicCurve,
                xMid: Float)
            case directView(
                basis: SpectralRuntime.NeutralDensityBasis,
                baseBalance: SIMD3<Float>,
                illuminant: [Float]?)
            case digitalReference(
                style: DigitalReferenceStyle,
                grade: Float,
                filmBoost: Float,
                levelsScale: Float,
                levelsShift: Float,
                curves: [CharacteristicCurve],
                baseMids: [Float],
                masking: [Float],
                colourShift: SIMD3<Float>,
                readsLayersDirectly: Bool,
                neutralMid: Float,
                readNeutral: (([Float]) -> SIMD3<Float>)?)
            case labScan(
                reexposesFilm: Bool,
                curves: [CharacteristicCurve],
                paperRanges: [Float],
                baseMids: [Float],
                baseMasking: SIMD3<Float>,
                paperOutput: SpectralLUT)
            case physicalPrint(
                callier: Float,
                silverCallier: Float,
                bleach: Float,
                dMin: [Float],
                basis: SpectralRuntime.NeutralDensityBasis?,
                midDensityScaled: [Float],
                midSilver: Float,
                tungstenMidEnergy: SIMD3<Float>,
                tungstenCastOffset: SIMD3<Float>,
                defaultIllumination: (lamp: [Float], referenceEnergy: SIMD3<Float>),
                defaultCastOffset: SIMD3<Float>,
                curves: [CharacteristicCurve],
                paperRanges: [Float],
                baseMids: [Float],
                contrastScale: [Float],
                paperOutput: SpectralLUT)
        }

        private let stock: FilmStock
        private let paper: PrintPaper
        private let options: FotufilmEngine.Options
        private let kind: Kind

        init(stock: FilmStock, paper: PrintPaper, options: FotufilmEngine.Options) {
            self.stock = stock
            self.paper = paper
            self.options = options
            let style = options.digitalReference

            if paper.levelsPositive(for: stock, digitalReference: style) {
                let read = SpectralRuntime.positiveScreenRead(
                    for: stock, printViewingKelvin: options.printViewingKelvin)
                let levels = DigitalReferenceReceiver.levels(
                    for: stock, style: style, sceneHighlightStops: options.sceneHighlightStops,
                    exposureEV: options.exposureEV)
                let curve = DigitalReferenceReceiver.positiveCurve
                let xMid = curve.logExposure(
                    density: curve.dMin + DigitalReferenceReceiver.anchorDensity)
                self.kind = .positiveLevelled(read: read, levelsShift: levels.shift,
                                              curve: curve, xMid: xMid)
            } else if paper.viewsFilmDirectly(for: stock) {
                let basis = SpectralRuntime.neutralDensityBasis(for: stock)
                let light = SpectralRuntime.viewingLight(
                    for: stock, paper: paper, kelvin: options.printViewingKelvin)
                let baseBalance = SpectralRuntime.reversalBalance(
                    for: stock, aligned: { basis($0) }, illuminant: light)
                self.kind = .directView(basis: basis, baseBalance: baseBalance, illuminant: light)
            } else if paper == .screen {
                let grade = SpectralRuntime.effectiveScreenGrade(
                    options.screenGrade, stock: stock, paper: paper, digitalReference: style)
                let white = style == .autoLevels && options.stage.readsScene
                    && DigitalReferenceReceiver.keysTone(stock)
                    ? options.sceneHighlightStops : nil
                let filmBoost = white.map {
                    DigitalReferenceReceiver.filmBoost(for: stock, white: $0,
                                                       exposureEV: options.exposureEV)
                } ?? 0
                let levels = DigitalReferenceReceiver.levels(
                    for: stock, style: style,
                    sceneHighlightStops: options.sceneHighlightStops.map { $0 + filmBoost },
                    exposureEV: options.exposureEV)
                let curves = paper.printCurves(for: stock, digitalReference: style)
                let baseMids = paper.printExposureMidpoints(for: stock, digitalReference: style)
                let masking = stock.printingContrastScale(
                    correction: options.printCorrection, paper: paper).map { $0 * levels.scale }
                let colourShift = DigitalReferenceReceiver.colourShift(
                    options.screenCMY, stock: stock, paper: paper)
                let direct = paper.readsLayersDirectly(for: stock)
                let neutralMid = direct ? SpectralRuntime.neutralDensity(stock, 0) : 0
                let readNeutral: (([Float]) -> SIMD3<Float>)?
                if direct {
                    readNeutral = nil
                } else {
                    let receiverBands = SpectralRuntime.effectiveReceiverBands(
                        options.receiverBands, stock: stock, paper: paper)
                    let bleach = SpectralRuntime.retainedSilverFraction(
                        options.bleachBypass, stock: stock)
                    let dMin = stock.curves.map(\.dMin)
                    let midDensity = (0..<3).map {
                        stock.developedDensity(layer: $0, logExposure: 0)
                    }
                    let midSilver = SpectralRuntime.retainedSilverDensity(
                        midDensity, dMin: dMin, fraction: bleach)
                    func energyReader(_ bands: ReceiverBands) -> ([Float]) -> SIMD3<Float> {
                        let sens = paper.sensitivity(bands: bands)
                        let illum = SpectralRuntime.printingIllumination(
                            stock: stock, paper: paper, density: midDensity,
                            dyes: stock.spectralProfile.imageDyeDensity,
                            neutralDensity: midSilver, receiverBands: bands)
                        return { d in
                            let e = SpectralRuntime.paperExposure(
                                density: d, stock: stock, lamp: illum.lamp,
                                paperSensitivity: sens,
                                neutralDensity: SpectralRuntime.retainedSilverDensity(
                                    d, dMin: dMin, fraction: bleach))
                            return SIMD3(
                                log10(max(e.x, 1e-12) / max(illum.referenceEnergy.x, 1e-12)),
                                log10(max(e.y, 1e-12) / max(illum.referenceEnergy.y, 1e-12)),
                                log10(max(e.z, 1e-12) / max(illum.referenceEnergy.z, 1e-12)))
                        }
                    }
                    let read = SpectralRuntime.screenReader(
                        stock: stock, bands: receiverBands,
                        relativeEnergy: energyReader(receiverBands),
                        paperRelativeEnergy: { energyReader(.paper) })
                    let toeBalance = SpectralRuntime.screenToeBalance(
                        stock: stock, digitalReference: style, read: read)
                    readNeutral = { d in toeBalance(read(d)) }
                }
                self.kind = .digitalReference(
                    style: style, grade: grade, filmBoost: filmBoost,
                    levelsScale: levels.scale, levelsShift: levels.shift,
                    curves: curves, baseMids: baseMids, masking: masking,
                    colourShift: colourShift, readsLayersDirectly: direct,
                    neutralMid: neutralMid, readNeutral: readNeutral)
            } else if paper == .labScan && !stock.isReversal {
                let curves = paper.printCurves(for: stock)
                let paperRanges = curves.map { max($0.dMax - $0.dMin, 1e-6) }
                let baseMids = paper.printExposureMidpoints(for: stock)
                let baseMasking = SIMD3(stock.printingContrastScale(
                    correction: options.printCorrection, paper: paper))
                let labLook = SpectralRuntime.effectiveLabScanLook(
                    options.labScanLook, paper: paper)
                let tables = SpectralRuntime.tables(
                    for: stock, paper: paper, bleachBypass: options.bleachBypass,
                    labScanLook: labLook)
                self.kind = .labScan(
                    reexposesFilm: options.stage.readsScene,
                    curves: curves, paperRanges: paperRanges,
                    baseMids: baseMids, baseMasking: baseMasking,
                    paperOutput: tables.paperOutput!)
            } else {
                let callier = options.enlarger.callierCoefficient(for: stock, paper: paper)
                let silverCallier = callier == 1 ? Float(1) : Enlarger.silverCallierCoefficient
                let bleach = SpectralRuntime.retainedSilverFraction(
                    options.bleachBypass, stock: stock)
                let dMin = stock.curves.map(\.dMin)
                let basis = stock.isReversal
                    ? SpectralRuntime.neutralDensityBasis(for: stock) : nil
                let midRaw = (0..<3).map { stock.developedDensity(layer: $0, logExposure: 0) }
                let midAligned = basis?(midRaw) ?? midRaw
                let midDensityScaled = midAligned.map { $0 * callier }
                let midSilver = silverCallier * SpectralRuntime.retainedSilverDensity(
                    midRaw, dMin: dMin, fraction: bleach)
                let initialPrinter = PrinterProfile.resolved(
                    options.printer, stock: stock, paper: paper)
                let initialLights = PrinterLights.resolved(
                    options.printerLights, stock: stock, paper: paper)
                // Fetch `paperOutput` once; it depends only on paper/viewing/bleach, not on
                // `printer` or `printerLights`, so candidate evaluations never rebuild 33³ LUTs.
                let tables = SpectralRuntime.tables(
                    for: stock, paper: paper, bleachBypass: options.bleachBypass,
                    printViewingKelvin: options.printViewingKelvin,
                    printSurface: options.printSurface, callier: callier,
                    printer: initialPrinter, printerLights: initialLights)
                let defaultIllum = SpectralRuntime.printingIllumination(
                    stock: stock, paper: paper, density: midDensityScaled,
                    dyes: stock.spectralProfile.imageDyeDensity,
                    neutralDensity: midSilver, densityScale: callier, lights: initialLights)
                let defaultCastOffset = SpectralRuntime.referenceCastOffset(
                    midEnergy: defaultIllum.referenceEnergy, stock: stock, paper: paper)
                let tungstenMidEnergy = SpectralRuntime.paperExposure(
                    density: midDensityScaled, stock: stock,
                    lamp: PrinterProfile.simulatedTungsten.filteredSpectrum,
                    paperSensitivity: paper.sensitivity,
                    neutralDensity: midSilver, densityScale: callier)
                let tungstenCastOffset = SpectralRuntime.referenceCastOffset(
                    midEnergy: tungstenMidEnergy, stock: stock, paper: paper)
                let curves = paper.printCurves(for: stock)
                let paperRanges = curves.map { max($0.dMax - $0.dMin, 1e-6) }
                let baseMids = paper.printExposureMidpoints(for: stock)
                let contrastScale = stock.printingContrastScale(
                    correction: options.printCorrection, paper: paper)
                self.kind = .physicalPrint(
                    callier: callier, silverCallier: silverCallier, bleach: bleach,
                    dMin: dMin, basis: basis, midDensityScaled: midDensityScaled,
                    midSilver: midSilver, tungstenMidEnergy: tungstenMidEnergy,
                    tungstenCastOffset: tungstenCastOffset, defaultIllumination: defaultIllum,
                    defaultCastOffset: defaultCastOffset, curves: curves,
                    paperRanges: paperRanges, baseMids: baseMids,
                    contrastScale: contrastScale, paperOutput: tables.paperOutput!)
            }
        }

        func luminance(
            filmStop: Float,
            screenExposureEV: Float? = nil,
            printer: PrinterProfile? = nil,
            printerLights: PrinterLights? = nil,
            paperExposureEV: Float? = nil
        ) -> Float {
            let lumaWeights = ColorScience.displayP3LuminanceWeights
            func luma(_ rgb: SIMD3<Float>) -> Float {
                lumaWeights.0 * max(rgb.x, 0) + lumaWeights.1 * max(rgb.y, 0)
                    + lumaWeights.2 * max(rgb.z, 0)
            }
            let perStop = Float(log10(2.0))
            let style = options.digitalReference
            let activeScreenEV = screenExposureEV ?? options.screenExposureEV

            switch kind {
            case let .positiveLevelled(read, levelsShift, curve, xMid):
                let exposureShift = SpectralRuntime.screenExposureShift(
                    activeScreenEV, stock: stock, paper: paper,
                    digitalReference: style, screenGrade: options.screenGrade)
                let shift = levelsShift + exposureShift
                let density = (0..<3).map {
                    stock.developedDensity(layer: $0, logExposure: filmStop * perStop)
                }
                let rgb = read.transmittance(density: density)
                let printed = SIMD3<Float>((0..<3).map { c in
                    curve.density(logExposure: xMid + shift - log10(max(rgb[c], 1e-6) / 0.18))
                        - curve.dMin
                })
                return luma(DigitalReferenceReceiver.positiveRGB(density: printed))

            case let .directView(basis, baseBalance, illuminant):
                let balance = baseBalance * exp2(SpectralRuntime.directViewExposure(
                    activeScreenEV, stock: stock, paper: paper, digitalReference: style))
                let density = basis((0..<3).map {
                    stock.developedDensity(layer: $0, logExposure: filmStop * perStop)
                })
                return luma(SpectralRuntime.transmissionRGB(
                    density: density, stock: stock, illuminant: illuminant) * balance)

            case let .digitalReference(style, grade, filmBoost, _, levelsShift,
                                       curves, baseMids, masking, colourShift,
                                       readsLayersDirectly, neutralMid, readNeutral):
                let exposureShift = SpectralRuntime.screenExposureShift(
                    activeScreenEV, stock: stock, paper: paper,
                    digitalReference: style, screenGrade: options.screenGrade)
                let screenShift = levelsShift + exposureShift
                let xMids = (0..<3).map { c in
                    baseMids[c] + paper.exposureDirection * screenShift + colourShift[c]
                }
                let logE = (filmStop + filmBoost) * perStop
                let relative: SIMD3<Float>
                if readsLayersDirectly {
                    relative = SIMD3(repeating: neutralMid - SpectralRuntime.neutralDensity(stock, logE))
                } else {
                    let sampleDensity = (0..<3).map {
                        stock.developedDensity(layer: $0, logExposure: logE)
                    }
                    relative = readNeutral!(sampleDensity)
                }
                let printed = SIMD3<Float>((0..<3).map { c in
                    curves[c].density(
                        logExposure: xMids[c] + masking[c] * paper.exposureDirection * relative[c])
                        - curves[c].dMin
                })
                return luma(DigitalReferenceReceiver.rgb(
                    density: printed, style: style, stock: stock, grade: grade))

            case let .labScan(reexposesFilm, curves, paperRanges, baseMids, baseMasking,
                              paperOutput):
                let setup = LabScanTiming.setup(
                    for: stock,
                    sceneHighlightStops: reexposesFilm ? options.sceneHighlightStops : nil,
                    sceneMedianStops: reexposesFilm ? options.sceneToneStops?.x : nil,
                    exposureEV: options.exposureEV,
                    scanExposure: activeScreenEV,
                    keys: options.screenCMY,
                    reexposesFilm: reexposesFilm)
                let masking = baseMasking * setup.scale
                let xMids = (0..<3).map { c in
                    baseMids[c] + paper.exposureDirection * setup.print[c]
                }
                let logExposures = SIMD3(repeating: filmStop * perStop + setup.shift) + setup.keys
                let relative = LabScanTiming.reads(
                    for: stock, logExposures: logExposures, bleachBypass: options.bleachBypass)
                let act = SIMD3<Float>((0..<3).map { c in
                    let d = curves[c].density(
                        logExposure: xMids[c] + masking[c] * paper.exposureDirection * relative[c])
                        - curves[c].dMin
                    return min(max(d / paperRanges[c], 0), 1)
                })
                return luma(paperOutput.sample(act))

            case let .physicalPrint(callier, silverCallier, bleach, dMin, basis,
                                    midDensityScaled, midSilver, tungstenMidEnergy,
                                    tungstenCastOffset, defaultIllumination, defaultCastOffset,
                                    curves, paperRanges, baseMids, contrastScale, paperOutput):
                let activePrinter = PrinterProfile.resolved(
                    printer ?? options.printer, stock: stock, paper: paper)
                let activeLights = PrinterLights.resolved(
                    printerLights ?? options.printerLights, stock: stock, paper: paper)
                let sampleRaw = (0..<3).map {
                    stock.developedDensity(layer: $0, logExposure: filmStop * perStop)
                }
                let sampleDensity = (basis?(sampleRaw) ?? sampleRaw).map { $0 * callier }
                let sampleSilver = silverCallier * SpectralRuntime.retainedSilverDensity(
                    sampleRaw, dMin: dMin, fraction: bleach)

                let lamp: [Float]
                let midEnergy: SIMD3<Float>
                let castOffset: SIMD3<Float>
                let masking: [Float]
                if let activePrinter {
                    lamp = activePrinter.filteredSpectrum
                    midEnergy = tungstenMidEnergy
                    castOffset = tungstenCastOffset
                    // `FilmEngine` uses unit contrast whenever a simulated printer is active.
                    masking = [1, 1, 1]
                } else {
                    let illum: (lamp: [Float], referenceEnergy: SIMD3<Float>)
                    if printerLights != nil {
                        illum = SpectralRuntime.printingIllumination(
                            stock: stock, paper: paper, density: midDensityScaled,
                            dyes: stock.spectralProfile.imageDyeDensity,
                            neutralDensity: midSilver, densityScale: callier,
                            lights: activeLights)
                        castOffset = SpectralRuntime.referenceCastOffset(
                            midEnergy: illum.referenceEnergy, stock: stock, paper: paper)
                    } else {
                        illum = defaultIllumination
                        castOffset = defaultCastOffset
                    }
                    lamp = illum.lamp
                    midEnergy = illum.referenceEnergy
                    masking = contrastScale
                }

                let sampleEnergy = SpectralRuntime.paperExposure(
                    density: sampleDensity, stock: stock, lamp: lamp,
                    paperSensitivity: paper.sensitivity,
                    neutralDensity: sampleSilver, densityScale: callier)
                let relative = SIMD3(
                    log10(max(sampleEnergy.x, 1e-12) / max(midEnergy.x, 1e-12)),
                    log10(max(sampleEnergy.y, 1e-12) / max(midEnergy.y, 1e-12)),
                    log10(max(sampleEnergy.z, 1e-12) / max(midEnergy.z, 1e-12))) + castOffset

                var xMids = baseMids
                // A simulated printer's exposure, or without one the paper's own, as
                // `FilmEngine` shifts the same mid-points.
                let paperExposure = activePrinter?.exposureEV ?? paperExposureEV
                    ?? options.resolvedPaperExposureEV(stock: stock, paper: paper)
                if paperExposure != 0 {
                    let shift = paper.exposureDirection * paperExposure * perStop
                    xMids = xMids.map { $0 + shift }
                }
                let act = SIMD3<Float>((0..<3).map { c in
                    let d = curves[c].density(
                        logExposure: xMids[c] + masking[c] * paper.exposureDirection * relative[c])
                        - curves[c].dMin
                    return min(max(d / paperRanges[c], 0), 1)
                })
                let rgb = paperOutput.sample(act)
                if stock.isMonochrome {
                    return (max(rgb.x, 0) + max(rgb.y, 0) + max(rgb.z, 0)) / 3
                }
                return luma(rgb)
            }
        }

        /// Inverts `luminance(filmStop:)` via bisection on `-10...10` stops.
        func invertStop(targetLuminance: Float) -> Float {
            var lo: Float = -10, hi: Float = 10
            let loLuma = luminance(filmStop: lo)
            let hiLuma = luminance(filmStop: hi)
            let increasing = hiLuma >= loLuma
            for _ in 0..<32 {
                let mid = (lo + hi) * 0.5
                let luma = luminance(filmStop: mid)
                if increasing {
                    if luma < targetLuminance { lo = mid } else { hi = mid }
                } else {
                    if luma > targetLuminance { lo = mid } else { hi = mid }
                }
            }
            return (lo + hi) * 0.5
        }
    }

    // MARK: - Numerical Helpers

    /// Inverts `grade.apply(SIMD3(repeating: x), in: space)` on Display P3 luminance via bisection.
    private static func invertGradeLuminance(
        outputLuminance: Float,
        grade: ColorGrade,
        space: ColorGrade.Space
    ) -> Float {
        let w = ColorScience.displayP3LuminanceWeights
        func eval(_ x: Float) -> Float {
            let g = grade.apply(SIMD3(repeating: x), in: space)
            return w.0 * max(g.x, 0) + w.1 * max(g.y, 0) + w.2 * max(g.z, 0)
        }
        var lo: Float = 0, hi: Float = max(outputLuminance * 4, 2)
        while eval(hi) < outputLuminance && hi < 64 { hi *= 2 }
        if outputLuminance <= eval(0) { return 0 }
        for _ in 0..<32 {
            let mid = (lo + hi) * 0.5
            if eval(mid) < outputLuminance { lo = mid } else { hi = mid }
        }
        return (lo + hi) * 0.5
    }

    /// Damped 3x3 Gauss-Newton inversion of `evaluate(x) == target` in log-RGB space.
    private static func invertPrintLogExposure(
        target: SIMD3<Float>,
        start: SIMD3<Float>,
        evaluate: (SIMD3<Float>) -> SIMD3<Float>
    ) -> SIMD3<Float> {
        func residual(_ x: SIMD3<Float>) -> SIMD3<Float> {
            let rgb = evaluate(x)
            return SIMD3(log(max(rgb.x, 1e-6) / max(target.x, 1e-6)),
                         log(max(rgb.y, 1e-6) / max(target.y, 1e-6)),
                         log(max(rgb.z, 1e-6) / max(target.z, 1e-6)))
        }
        var x = start
        for _ in 0..<24 {
            let f = residual(x)
            if max(abs(f.x), max(abs(f.y), abs(f.z))) < 2e-4 { break }
            let h: Float = 0.002
            var cols = [SIMD3<Float>]()
            for axis in 0..<3 {
                var lo = x, hi = x
                lo[axis] -= h; hi[axis] += h
                cols.append((residual(hi) - residual(lo)) / (2 * h))
            }
            guard let step = solveDampedNormal3(columns: cols, residual: f, reg: 1e-5) else {
                break
            }
            let err2 = (f * f).sum()
            var scale: Float = 1
            var accepted = false
            for _ in 0..<10 {
                let cand = SIMD3(min(max(x.x + scale * step.x, -4), 4),
                                 min(max(x.y + scale * step.y, -4), 4),
                                 min(max(x.z + scale * step.z, -4), 4))
                let cf = residual(cand)
                if (cf * cf).sum() < err2 {
                    x = cand; accepted = true; break
                }
                scale *= 0.5
            }
            if !accepted { break }
        }
        return x
    }

    /// Solves `(J^T J + reg I) d = -J^T f` for a 3x3 Jacobian given by its 3 columns.
    private static func solveDampedNormal3(
        columns: [SIMD3<Float>],
        residual f: SIMD3<Float>,
        reg: Float
    ) -> SIMD3<Float>? {
        var a = [[Float]](repeating: [Float](repeating: 0, count: 4), count: 3)
        for j in 0..<3 {
            a[j][3] = -(columns[j] * f).sum()
            for k in 0..<3 {
                a[j][k] = (columns[j] * columns[k]).sum() + (j == k ? reg : 0)
            }
        }
        for k in 0..<3 {
            let pivot = (k..<3).max { abs(a[$0][k]) < abs(a[$1][k]) }!
            if abs(a[pivot][k]) < 1e-10 { return nil }
            a.swapAt(k, pivot)
            let div = a[k][k]
            for j in k..<4 { a[k][j] /= div }
            for i in 0..<3 where i != k {
                let factor = a[i][k]
                for j in k..<4 { a[i][j] -= factor * a[k][j] }
            }
        }
        return SIMD3(a[0][3], a[1][3], a[2][3])
    }

    /// Damped 2D Gauss-Newton solver with box clamping on `(x, y)`.
    private static func solve2D(
        x startX: Float,
        y startY: Float,
        xRange: ClosedRange<Float>,
        yRange: ClosedRange<Float>,
        step h: Float,
        iterations: Int,
        residual: (Float, Float) -> SIMD2<Float>
    ) -> (Float, Float) {
        var x = min(max(startX, xRange.lowerBound), xRange.upperBound)
        var y = min(max(startY, yRange.lowerBound), yRange.upperBound)
        for _ in 0..<iterations {
            let f = residual(x, y)
            if max(abs(f.x), abs(f.y)) < 2e-4 { break }
            let xLo = max(xRange.lowerBound, x - h), xHi = min(xRange.upperBound, x + h)
            let yLo = max(yRange.lowerBound, y - h), yHi = min(yRange.upperBound, y + h)
            let dx = xHi - xLo > 1e-6 ? (residual(xHi, y) - residual(xLo, y)) / (xHi - xLo) : .zero
            let dy = yHi - yLo > 1e-6 ? (residual(x, yHi) - residual(x, yLo)) / (yHi - yLo) : .zero
            let reg: Float = 1e-5
            let n00 = dx.x * dx.x + dx.y * dx.y + reg
            let n01 = dx.x * dy.x + dx.y * dy.y
            let n11 = dy.x * dy.x + dy.y * dy.y + reg
            let b0 = -(dx.x * f.x + dx.y * f.y)
            let b1 = -(dy.x * f.x + dy.y * f.y)
            let det = n00 * n11 - n01 * n01
            guard abs(det) > 1e-12 else { break }
            let stepX = (n11 * b0 - n01 * b1) / det
            let stepY = (n00 * b1 - n01 * b0) / det
            let err2 = f.x * f.x + f.y * f.y
            var scale: Float = 1
            var accepted = false
            for _ in 0..<10 {
                let cx = min(max(x + scale * stepX, xRange.lowerBound), xRange.upperBound)
                let cy = min(max(y + scale * stepY, yRange.lowerBound), yRange.upperBound)
                let cf = residual(cx, cy)
                if cf.x * cf.x + cf.y * cf.y < err2 {
                    x = cx; y = cy; accepted = true; break
                }
                scale *= 0.5
            }
            if !accepted { break }
        }
        return (x, y)
    }
}
