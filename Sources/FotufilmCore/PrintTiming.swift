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

        public var supportsExposure: Bool { true }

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
        /// True when the solved exposure reached the control's range limit.
        public var limited: Bool

        public init(screenExposureEV: Float? = nil, printer: PrinterProfile? = nil,
                    printerLights: PrinterLights? = nil, limited: Bool = false) {
            self.screenExposureEV = screenExposureEV
            self.printer = printer
            self.printerLights = printerLights
            self.limited = limited
        }
    }

    /// Standard editor range for `screenExposureEV` (stops).
    public static let screenExposureRange: ClosedRange<Float> = -3...3
    /// Standard CMY range for `screenCMY`.
    public static let screenCMYRange: ClosedRange<Float> = -1...1
    /// Digital Reference CMY scale: one unit is 0.30 log10 receiver-exposure units.
    private static let digitalReferenceCMYStep: Float = 0.30

    /// Print-stage highlight anchor relative to mid-grey: 100% SDR diffuse white (`-log2(0.18)`).
    public static let referenceWhiteStops: Float = AutoAdjustment.kDiffuseWhiteStops
    /// Standard scene highlight span over the median: keeps high-key scenes luminous without
    /// crushing them to grey, and prevents isolated specular glints from darkening daylight midtones.
    public static let highlightSpan: ClosedRange<Float> = 2.0...3.4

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

    /// Computes regional Display P3 linear luminances on a 64x64 grid (matching `ToneBaseMeasurement`
    /// spatial pooling) from a rendered print RGBA float buffer.
    public static func regionLuminances(
        rgba: UnsafeBufferPointer<Float>,
        width: Int,
        height: Int
    ) -> [Float] {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return [] }
        let grid = 64
        let cols = min(grid, width)
        let rows = min(grid, height)
        var sums = [Double](repeating: 0, count: cols * rows)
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
                guard r.isFinite, g.isFinite, b.isFinite else { continue }
                let luma = max(0, wr * r + wg * g + wb * b)
                let cell = gridRow + gx
                sums[cell] += luma
                counts[cell] += 1
            }
        }
        var result: [Float] = []
        result.reserveCapacity(cols * rows)
        for i in 0..<(cols * rows) where counts[i] > 0 {
            result.append(Float(sums[i] / Double(counts[i])))
        }
        return result
    }

    // MARK: - Feature 1: Eyedropper Print Colour Balance

    /// Solves print-stage colour balance so `sampledRGB` (a grain-averaged linear Display P3 patch
    /// read from the current rendered print) becomes neutral grey.
    ///
    /// Green is held anchored on Digital Reference, Lab Scan (`screenMagenta = 0`), and Cinema
    /// release print lights (`green` held), and luminance/green is preserved on optical enlargers
    /// by compensating `printer.exposureEV` alongside `magenta` and `yellow` dichroic filtration.
    public static func balanceNeutral(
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
        let minChannel = min(sampledRGB.x, min(sampledRGB.y, sampledRGB.z))
        let maxChannel = max(sampledRGB.x, max(sampledRGB.y, sampledRGB.z))
        guard minChannel > 1e-3, maxChannel < 0.995 else {
            throw Error.clippedSample
        }
        switch target {
        case .digitalReference:
            return solveDigitalReferenceBalance(sampledRGB: sampledRGB, stock: stock,
                                                paper: paper, options: options)
        case .labScan:
            return solveLabScanBalance(sampledRGB: sampledRGB, stock: stock,
                                       paper: paper, options: options)
        case .enlarger:
            return solveEnlargerBalance(sampledRGB: sampledRGB, stock: stock,
                                        paper: paper, options: options)
        case .printerLights:
            return solvePrinterLightsBalance(sampledRGB: sampledRGB, stock: stock,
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
    private static func solveDigitalReferenceBalance(
        sampledRGB: SIMD3<Float>,
        stock: FilmStock,
        paper: PrintPaper,
        options: FotufilmEngine.Options
    ) -> ColourSolution {
        let style = options.digitalReference
        let grade = SpectralRuntime.effectiveScreenGrade(options.screenGrade, stock: stock,
                                                         paper: paper, digitalReference: style)
        let curve = DigitalReferenceReceiver.curve(for: style, stock: stock)
        let xMid = curve.logExposure(density: curve.dMin + DigitalReferenceReceiver.anchorDensity)
        func output(_ u: Float) -> Float {
            let density = curve.density(logExposure: xMid + u) - curve.dMin
            return DigitalReferenceReceiver.rgb(
                density: SIMD3(repeating: density), style: style, stock: stock, grade: grade).y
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
        let currentShift = DigitalReferenceReceiver.colourShift(options.screenCMY, stock: stock,
                                                                paper: paper)
        // Baseline receiver reads before manual screenCMY.
        let u0 = u - currentShift
        let rawCyan = (u0.y - u0.x) / digitalReferenceCMYStep
        let rawYellow = (u0.y - u0.z) / digitalReferenceCMYStep
        let cyan = min(max(rawCyan, screenCMYRange.lowerBound), screenCMYRange.upperBound)
        let yellow = min(max(rawYellow, screenCMYRange.lowerBound), screenCMYRange.upperBound)
        let limited = abs(cyan - rawCyan) > 1e-4 || abs(yellow - rawYellow) > 1e-4
        return ColourSolution(screenCMY: SIMD3(cyan, 0, yellow), limited: limited)
    }

    /// Exact green-anchored colour balance for Lab Scan (`screenCyan`, `0`, `screenYellow`).
    ///
    /// Inverts `LabScan`'s 3D output calibration table (`paperOutput`) and print curves to recover
    /// the print-stage exposure vector at the sampled patch, then solves the red and blue key
    /// shifts (keeping green key at 0) through the film's characteristic curves and Lab Scan's
    /// spectral masking so the patch prints neutral `(G, G, G)`.
    private static func solveLabScanBalance(
        sampledRGB: SIMD3<Float>,
        stock: FilmStock,
        paper: PrintPaper,
        options: FotufilmEngine.Options
    ) -> ColourSolution {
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
        let mids = paper.printExposureMidpoints(for: stock)
        let xStart = SIMD3(mids[0], mids[1], mids[2])
        // Invert `rgbFromLogExposure(x) == sampledRGB` to find the current print log-exposures.
        let xSample = invertPrintLogExposure(target: sampledRGB, start: xStart,
                                             evaluate: rgbFromLogExposure)

        // Find the Lab Scan setup scale at this edit's framing (if metered) or identity.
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
        let totalScale = points.masking * setup.scale

        // Find the approximate film exposure stop `sPatch` corresponding to the sampled green level
        // so we evaluate the film's true local slope (toe/straight/shoulder) when moving colour keys.
        let sPatch = estimateLabScanPatchStop(targetGreen: sampledRGB.y, stock: stock,
                                              paper: paper, options: options,
                                              paperOutput: paperOutput)
        let baseFilmLogE = (sPatch + options.exposureEV) * Float(log10(2.0)) + setup.shift
        let currentKeyLogE = -LabScanTiming.keyReach * currentCMY

        func deltaPrintLogExposure(for candidateCMY: SIMD3<Float>) -> SIMD3<Float> {
            let newKeyLogE = -LabScanTiming.keyReach * candidateCMY
            if reexposesFilm {
                let oldRead = LabScanTiming.reads(
                    for: stock, logExposures: SIMD3(repeating: baseFilmLogE) + currentKeyLogE)
                let newRead = LabScanTiming.reads(
                    for: stock, logExposures: SIMD3(repeating: baseFilmLogE) + newKeyLogE)
                return (newRead - oldRead) * totalScale * paper.exposureDirection
            } else {
                let oldShift = LabScanTiming.reads(for: stock, logExposures: currentKeyLogE)
                let newShift = LabScanTiming.reads(for: stock, logExposures: newKeyLogE)
                return (newShift - oldShift) * points.masking * paper.exposureDirection
            }
        }

        // Solve `(cyan, yellow)` with `magenta = 0` so `R == G` and `B == G`.
        var cyan = currentCMY.x
        var yellow = currentCMY.z
        func residual(_ c: Float, _ y: Float) -> SIMD2<Float> {
            let candidate = SIMD3(c, 0, y)
            let rgb = rgbFromLogExposure(xSample + deltaPrintLogExposure(for: candidate))
            let g = max(rgb.y, 1e-6)
            return SIMD2(log(max(rgb.x, 1e-6) / g), log(max(rgb.z, 1e-6) / g))
        }
        (cyan, yellow) = solve2D(x: cyan, y: yellow, xRange: screenCMYRange, yRange: screenCMYRange,
                                 step: 0.002, iterations: 24, residual: residual)
        let res = residual(cyan, yellow)
        let limited = max(abs(res.x), abs(res.y)) > 2e-3
        return ColourSolution(screenCMY: SIMD3(cyan, 0, yellow), limited: limited)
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
        let basePrinter = (options.printer ?? .simulatedTungsten).normalized
        let callier = options.enlarger.callierCoefficient(for: stock, paper: paper)
        let silverCallier = callier == 1 ? Float(1) : Enlarger.silverCallierCoefficient
        let bleach = SpectralRuntime.retainedSilverFraction(options.bleachBypass, stock: stock)
        let dMin = stock.curves.map(\.dMin)
        let basis = stock.isReversal ? SpectralRuntime.neutralDensityBasis(for: stock) : nil
        let tables = SpectralRuntime.tables(
            for: stock, paper: paper, bleachBypass: options.bleachBypass,
            printViewingKelvin: options.printViewingKelvin, printSurface: options.printSurface,
            callier: callier, printer: basePrinter)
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

        // Approximate negative density at the sampled patch's green level for accurate spectral
        // dichroic integration through the negative dyes.
        let patchStop = estimateNeutralStop(forGreen: sampledRGB.y, stock: stock, paper: paper,
                                            options: options, tables: tables)
        let rawPatchDensity = (0..<3).map {
            stock.developedDensity(layer: $0, logExposure: patchStop * Float(log10(2.0)))
        }
        let alignedPatch = (basis?(rawPatchDensity) ?? rawPatchDensity).map { $0 * callier }
        let patchNeutralSilver = silverCallier * SpectralRuntime.retainedSilverDensity(
            rawPatchDensity, dMin: dMin, fraction: bleach)

        func paperEnergy(_ p: PrinterProfile) -> SIMD3<Float> {
            SpectralRuntime.paperExposure(
                density: alignedPatch, stock: stock,
                lamp: p.filteredSpectrum, paperSensitivity: paper.sensitivity,
                neutralDensity: patchNeutralSilver, densityScale: callier)
        }
        let baseEnergy = paperEnergy(basePrinter)
        let targetRGB = SIMD3(repeating: sampledRGB.y)

        func candidateRGB(_ p: PrinterProfile) -> SIMD3<Float> {
            let e = paperEnergy(p)
            let deltaSpectral = SIMD3((0..<3).map { c in
                log10(max(e[c], 1e-20) / max(baseEnergy[c], 1e-20))
            })
            // Notice: spectral changes pass through `masking` (paper print contrast scale) while
            // `printer.exposureEV` rides `xMids` directly without `masking` (`FilmEngine.swift:1324`).
            let deltaEV = (p.exposureEV - basePrinter.exposureEV) * Float(log10(2.0))
            let x = xSample + paper.exposureDirection * (deltaSpectral * masking + SIMD3(repeating: deltaEV))
            return rgbFromLogExposure(x)
        }

        func residual(_ p: PrinterProfile) -> SIMD3<Float> {
            let rgb = candidateRGB(p)
            return SIMD3(log(max(rgb.x, 1e-6) / targetRGB.x),
                         log(max(rgb.y, 1e-6) / targetRGB.y),
                         log(max(rgb.z, 1e-6) / targetRGB.z))
        }

        var p = basePrinter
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
        let patchStop = estimateNeutralStop(forGreen: sampledRGB.y, stock: stock, paper: paper,
                                            options: options, tables: tables)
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
        let paper = options.paper(for: stock)
        guard let target = target(for: stock, paper: paper) else {
            throw Error.unsupportedMedium
        }
        guard neutralScene.median.isFinite, neutralScene.bright.isFinite,
              neutralScene.dark.isFinite else {
            throw Error.emptyScene
        }

        // Apply the edit's camera/film exposure and tone recovery to obtain the stops the film
        // actually receives (matching `FilmEngine`'s exposure + highlights/shadows masks).
        let ev = options.exposureEV.isFinite ? options.exposureEV : 0
        func shaped(_ stop: Float) -> Float {
            var s = stop + ev
            if options.highlights != 0, s > 0 {
                s += 3 * options.highlights * AutoAdjustment.toneMask(s)
            }
            if options.shadows != 0, s < 0 {
                s += 3 * options.shadows * AutoAdjustment.toneMask(-s)
            }
            return s
        }
        let exposedMedian = shaped(neutralScene.median)
        let exposedBright = shaped(neutralScene.bright)
        let exposedDark = shaped(neutralScene.dark)
        let exposedScene = AutoAdjustment.SceneStops(median: exposedMedian, bright: exposedBright,
                                                     dark: exposedDark)

        // Choose the scene anchor stop whose print luminance should land at the medium's calibrated
        // reference white (`referenceWhiteStops` on a neutral 0 EV print):
        // - Normal, underexposed, overexposed, and high-key scenes: anchor at
        //   `max(exposedBright, exposedMedian + 2.5)` so high-key snow/fog stays luminous.
        // - High-contrast frames (`bright - median > 3.4`):
        //   - Night/stage frames where highlights are still below reference white: protect
        //     `exposedBright` so lamps/neon land cleanly at white without turning night grey.
        //   - Daylight frames with bright specular glints above reference white: clamp to
        //     `exposedMedian + 3.4` so an isolated highlight never crushes daylight midtones.
        let anchorStop: Float
        if exposedBright - exposedMedian > highlightSpan.upperBound {
            anchorStop = exposedBright < referenceWhiteStops
                ? exposedBright
                : min(exposedBright, exposedMedian + highlightSpan.upperBound)
        } else {
            anchorStop = max(exposedBright, exposedMedian + highlightSpan.lowerBound)
        }

        // On Digital Reference `.autoLevels` or `.labScan`, include the exact per-frame auto-timing
        // that the engine itself applies for this scene so `screenExposureEV` solves cleanly on top.
        var meteredOptions = options
        if paper == .screen && options.digitalReference == .autoLevels {
            let white = DigitalReferenceReceiver.retimeHighlight(exposedScene, exposureEV: ev)
            meteredOptions.sceneHighlightStops = white
            meteredOptions.sceneToneStops = SIMD3(exposedScene.median, exposedScene.dark,
                                                  exposedScene.bright)
        } else if paper == .labScan && !stock.isReversal {
            meteredOptions.sceneHighlightStops = LabScanTiming.highlight(exposedScene)
            meteredOptions.sceneToneStops = SIMD3(exposedScene.median, exposedScene.dark,
                                                  exposedScene.bright)
        }

        // Reference print luminance: where a standard calibrated 0 EV frame's highlight sits on this
        // stock + medium + grade + surface/light setup.
        var referenceOptions = options
        referenceOptions.exposureEV = 0
        referenceOptions.screenExposureEV = 0
        referenceOptions.sceneHighlightStops = nil
        referenceOptions.sceneToneStops = nil
        referenceOptions.sceneChannelMedians = nil
        if case .enlarger = target {
            var refPrinter = (options.printer ?? .simulatedTungsten).normalized
            refPrinter.exposureEV = 0
            referenceOptions.printer = refPrinter
        } else if case .printerLights = target {
            // Preserve the user's colour balance offsets while anchoring green at centre 25.
            let p = options.printerLights.normalized
            referenceOptions.printerLights = PrinterLights(
                red: PrinterLights.centre + (p.red - p.green),
                green: PrinterLights.centre,
                blue: PrinterLights.centre + (p.blue - p.green)).normalized
        }

        let targetReferenceStop: Float = (paper == .screen && options.digitalReference == .autoLevels)
            ? DigitalReferenceReceiver.printWhiteOverGrey
            : referenceWhiteStops
        let targetLuminance = evaluateNeutralPrintLuminance(
            filmStop: targetReferenceStop, stock: stock, paper: paper, options: referenceOptions)

        return solveExposureControl(
            target: target, stock: stock, paper: paper, options: meteredOptions,
            targetLuminance: targetLuminance,
            luminanceAt: { candidateOptions in
                evaluateNeutralPrintLuminance(filmStop: anchorStop, stock: stock, paper: paper,
                                              options: candidateOptions)
            })
    }

    /// Solves print-stage auto-exposure directly from regional Display P3 linear luminances of the
    /// current rendered print (for scanned negatives or pre-rendered print buffers that have no
    /// scene-referred input).
    public static func autoExposure(
        printLuminances: [Float],
        stock: FilmStock,
        options: FotufilmEngine.Options
    ) throws -> ExposureSolution {
        let paper = options.paper(for: stock)
        guard target(for: stock, paper: paper) != nil else {
            throw Error.unsupportedMedium
        }
        let sorted = printLuminances.filter { $0.isFinite && $0 >= 0 }.sorted()
        guard !sorted.isEmpty else { throw Error.emptyScene }
        func percentile(_ q: Float) -> Float {
            let pos = q * Float(sorted.count - 1)
            let lo = Int(pos), hi = min(lo + 1, sorted.count - 1)
            return sorted[lo] + (pos - Float(lo)) * (sorted[hi] - sorted[lo])
        }
        let medianLuma = max(percentile(0.50), 1e-4)
        let brightLuma = max(percentile(0.995), medianLuma)

        // Invert the current edit's neutral print tone scale to recover the effective film stops
        // that produced the current print's median and 99.5th-percentile luminances.
        let currentMedianStop = invertNeutralPrintStop(targetLuminance: medianLuma, stock: stock,
                                                       paper: paper, options: options)
        let currentBrightStop = invertNeutralPrintStop(targetLuminance: brightLuma, stock: stock,
                                                       paper: paper, options: options)
        let currentDarkStop = invertNeutralPrintStop(
            targetLuminance: max(percentile(0.005), 1e-5), stock: stock, paper: paper,
            options: options)

        // Convert back to neutral stops before `options.exposureEV` and delegate to the unified solve.
        let ev = options.exposureEV.isFinite ? options.exposureEV : 0
        let inferredScene = AutoAdjustment.SceneStops(
            median: currentMedianStop - ev,
            bright: currentBrightStop - ev,
            dark: currentDarkStop - ev)
        return try autoExposure(scene: inferredScene, stock: stock, options: options)
    }

    /// Bisects the active medium's print exposure control so `luminanceAt(options)` matches
    /// `targetLuminance`, respecting the control's sign/direction and range limits.
    private static func solveExposureControl(
        target: Target,
        stock: FilmStock,
        paper: PrintPaper,
        options: FotufilmEngine.Options,
        targetLuminance: Float,
        luminanceAt: (FotufilmEngine.Options) -> Float
    ) -> ExposureSolution {
        func bisectControl(range: ClosedRange<Float>,
                           apply: (inout FotufilmEngine.Options, Float) -> Void)
            -> (value: Float, limited: Bool) {
            func eval(_ v: Float) -> Float {
                var o = options
                apply(&o, v)
                return luminanceAt(o)
            }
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
            let (ev, limited) = bisectControl(range: screenExposureRange) { opts, val in
                opts.screenExposureEV = val
            }
            return ExposureSolution(screenExposureEV: ev, limited: limited)

        case .enlarger:
            let base = (options.printer ?? .simulatedTungsten).normalized
            let (ev, limited) = bisectControl(range: PrinterProfile.exposureRange) { opts, val in
                var p = base
                p.exposureEV = val
                opts.printer = p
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
            let (green, limited) = bisectControl(range: range) { opts, g in
                opts.printerLights = PrinterLights(red: g + dR, green: g, blue: g + dB).normalized
            }
            let solved = PrinterLights(red: green + dR, green: green, blue: green + dB).normalized
            return ExposureSolution(printerLights: solved, limited: limited)
        }
    }

    // MARK: - Exact Forward Print Luminance Evaluator

    /// Evaluates the Display P3 linear luminance printed for a neutral subject reaching the film at
    /// `filmStop` stops relative to mid-grey under `options`. Mirrors `FilmEngine.swift` and
    /// `SpectralRuntime.neutralToneScale` across all four print-timing media.
    private static func evaluateNeutralPrintLuminance(
        filmStop: Float,
        stock: FilmStock,
        paper: PrintPaper,
        options: FotufilmEngine.Options
    ) -> Float {
        let lumaWeights = ColorScience.displayP3LuminanceWeights
        func luminance(_ rgb: SIMD3<Float>) -> Float {
            lumaWeights.0 * max(rgb.x, 0) + lumaWeights.1 * max(rgb.y, 0)
                + lumaWeights.2 * max(rgb.z, 0)
        }
        let perStop = Float(log10(2.0))
        let style = options.digitalReference
        let grade = SpectralRuntime.effectiveScreenGrade(options.screenGrade, stock: stock,
                                                         paper: paper, digitalReference: style)
        let exposureShift = SpectralRuntime.screenExposureShift(
            options.screenExposureEV, stock: stock, paper: paper,
            digitalReference: style, screenGrade: options.screenGrade)

        // 1. Positive / slide on Digital Reference
        if paper.levelsPositive(for: stock, digitalReference: style) {
            let read = SpectralRuntime.positiveScreenRead(for: stock)
            let levels = DigitalReferenceReceiver.levels(
                for: stock, style: style, sceneHighlightStops: options.sceneHighlightStops,
                exposureEV: options.exposureEV)
            let shift = levels.shift + exposureShift
            let curve = DigitalReferenceReceiver.positiveCurve
            let xMid = curve.logExposure(density: curve.dMin + DigitalReferenceReceiver.anchorDensity)
            let density = (0..<3).map {
                stock.developedDensity(layer: $0, logExposure: filmStop * perStop)
            }
            let rgb = read.transmittance(density: density)
            let printed = SIMD3<Float>((0..<3).map { c in
                curve.density(logExposure: xMid + shift - log10(max(rgb[c], 1e-6) / 0.18))
                    - curve.dMin
            })
            return luminance(DigitalReferenceReceiver.positiveRGB(density: printed))
        }
        if paper.viewsFilmDirectly(for: stock) {
            let basis = SpectralRuntime.neutralDensityBasis(for: stock)
            let balance = SpectralRuntime.reversalBalance(for: stock, aligned: { basis($0) })
                * exp2(SpectralRuntime.directViewExposure(options.screenExposureEV, stock: stock,
                                                          paper: paper, digitalReference: style))
            let density = basis((0..<3).map {
                stock.developedDensity(layer: $0, logExposure: filmStop * perStop)
            })
            return luminance(SpectralRuntime.transmissionRGB(density: density, stock: stock) * balance)
        }

        // 2. Digital Reference (colour & monochrome negatives)
        if paper == .screen {
            let white = style == .autoLevels && options.stage.readsScene
                && DigitalReferenceReceiver.keysTone(stock) ? options.sceneHighlightStops : nil
            let filmBoost = white.map {
                DigitalReferenceReceiver.filmBoost(for: stock, white: $0,
                                                   exposureEV: options.exposureEV)
            } ?? 0
            let levels = DigitalReferenceReceiver.levels(
                for: stock, style: style,
                sceneHighlightStops: options.sceneHighlightStops.map { $0 + filmBoost },
                exposureEV: options.exposureEV)
            let receiverBands = SpectralRuntime.effectiveReceiverBands(options.receiverBands,
                                                                       stock: stock, paper: paper)
            let curves = paper.printCurves(for: stock, digitalReference: style)
            let baseMids = paper.printExposureMidpoints(for: stock, digitalReference: style)
            let masking = stock.printingContrastScale(correction: options.printCorrection,
                                                      paper: paper).map { $0 * levels.scale }
            let screenShift = levels.shift + exposureShift
            let colourShift = DigitalReferenceReceiver.colourShift(options.screenCMY, stock: stock,
                                                                   paper: paper)
            let xMids = (0..<3).map { c in
                baseMids[c] + paper.exposureDirection * screenShift + colourShift[c]
            }
            let logE = (filmStop + filmBoost) * perStop
            let relative: SIMD3<Float>
            if paper.readsLayersDirectly(for: stock) {
                let neutralMid = SpectralRuntime.neutralDensity(stock, 0)
                let val = neutralMid - SpectralRuntime.neutralDensity(stock, logE)
                relative = SIMD3(repeating: val)
            } else {
                let midDensity = (0..<3).map { stock.developedDensity(layer: $0, logExposure: 0) }
                let sampleDensity = (0..<3).map {
                    stock.developedDensity(layer: $0, logExposure: logE)
                }
                func energyReader(_ bands: ReceiverBands) -> ([Float]) -> SIMD3<Float> {
                    let sens = paper.sensitivity(bands: bands)
                    let illum = SpectralRuntime.printingIllumination(
                        stock: stock, paper: paper, density: midDensity,
                        dyes: stock.spectralProfile.imageDyeDensity, receiverBands: bands)
                    return { d in
                        let e = SpectralRuntime.paperExposure(density: d, stock: stock,
                                                              lamp: illum.lamp,
                                                              paperSensitivity: sens)
                        return SIMD3(log10(max(e.x, 1e-12) / max(illum.referenceEnergy.x, 1e-12)),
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
                relative = toeBalance(read(sampleDensity))
            }
            let printed = SIMD3<Float>((0..<3).map { c in
                curves[c].density(logExposure: xMids[c] + masking[c] * paper.exposureDirection * relative[c])
                    - curves[c].dMin
            })
            return luminance(DigitalReferenceReceiver.rgb(density: printed, style: style,
                                                          stock: stock, grade: grade))
        }

        // 3. Lab Scan (negatives)
        if paper == .labScan && !stock.isReversal {
            let reexposesFilm = options.stage.readsScene
            let setup = LabScanTiming.setup(
                for: stock,
                sceneHighlightStops: reexposesFilm ? options.sceneHighlightStops : nil,
                sceneMedianStops: reexposesFilm ? options.sceneToneStops?.x : nil,
                exposureEV: options.exposureEV,
                scanExposure: options.screenExposureEV,
                keys: options.screenCMY,
                reexposesFilm: reexposesFilm)
            let curves = paper.printCurves(for: stock)
            let paperRanges = curves.map { max($0.dMax - $0.dMin, 1e-6) }
            let baseMids = paper.printExposureMidpoints(for: stock)
            let masking = SIMD3(stock.printingContrastScale(correction: options.printCorrection,
                                                            paper: paper)) * setup.scale
            let xMids = (0..<3).map { c in
                baseMids[c] + paper.exposureDirection * setup.print[c]
            }
            let logExposures = SIMD3(repeating: filmStop * perStop + setup.shift) + setup.keys
            let relative = LabScanTiming.reads(for: stock, logExposures: logExposures)
            let labLook = SpectralRuntime.effectiveLabScanLook(options.labScanLook, paper: paper)
            let tables = SpectralRuntime.tables(for: stock, paper: paper,
                                                bleachBypass: options.bleachBypass,
                                                labScanLook: labLook)
            let act = SIMD3<Float>((0..<3).map { c in
                let d = curves[c].density(
                    logExposure: xMids[c] + masking[c] * paper.exposureDirection * relative[c])
                    - curves[c].dMin
                return min(max(d / paperRanges[c], 0), 1)
            })
            return luminance(tables.paperOutput!.sample(act))
        }

        // 4. Optical Reflection Paper (enlarger) & Cinema Release Print (`PrinterLights`)
        let callier = options.enlarger.callierCoefficient(for: stock, paper: paper)
        let silverCallier = callier == 1 ? Float(1) : Enlarger.silverCallierCoefficient
        let bleach = SpectralRuntime.retainedSilverFraction(options.bleachBypass, stock: stock)
        let dMin = stock.curves.map(\.dMin)
        let basis = stock.isReversal ? SpectralRuntime.neutralDensityBasis(for: stock) : nil
        func aligned(_ density: [Float]) -> [Float] { basis?(density) ?? density }
        let midDensity = aligned((0..<3).map { stock.developedDensity(layer: $0, logExposure: 0) })
        let sampleRaw = (0..<3).map {
            stock.developedDensity(layer: $0, logExposure: filmStop * perStop)
        }
        let sampleDensity = aligned(sampleRaw)
        let printer = PrinterProfile.resolved(options.printer, stock: stock, paper: paper)
        let printerLights = PrinterLights.resolved(options.printerLights, stock: stock, paper: paper)

        let tables = SpectralRuntime.tables(
            for: stock, paper: paper, bleachBypass: options.bleachBypass,
            printViewingKelvin: options.printViewingKelvin, printSurface: options.printSurface,
            callier: callier, printer: printer, printerLights: printerLights)
        let illumination = SpectralRuntime.printingIllumination(
            stock: stock, paper: paper, density: midDensity.map { $0 * callier },
            dyes: stock.spectralProfile.imageDyeDensity,
            neutralDensity: silverCallier * SpectralRuntime.retainedSilverDensity(
                midDensity, dMin: dMin, fraction: bleach),
            densityScale: callier, lights: printerLights)
        let lamp = printer?.filteredSpectrum ?? illumination.lamp
        let midEnergy: SIMD3<Float> = printer == nil ? illumination.referenceEnergy
            : SpectralRuntime.paperExposure(
                density: midDensity.map { $0 * callier }, stock: stock,
                lamp: PrinterProfile.simulatedTungsten.filteredSpectrum,
                paperSensitivity: paper.sensitivity,
                neutralDensity: silverCallier * SpectralRuntime.retainedSilverDensity(
                    midDensity, dMin: dMin, fraction: bleach),
                densityScale: callier)
        let castOffset = SpectralRuntime.referenceCastOffset(midEnergy: midEnergy, stock: stock,
                                                             paper: paper)
        let sampleEnergy = SpectralRuntime.paperExposure(
            density: sampleDensity.map { $0 * callier }, stock: stock, lamp: lamp,
            paperSensitivity: paper.sensitivity,
            neutralDensity: silverCallier * SpectralRuntime.retainedSilverDensity(
                sampleRaw, dMin: dMin, fraction: bleach),
            densityScale: callier)
        let relative = SIMD3(
            log10(max(sampleEnergy.x, 1e-12) / max(midEnergy.x, 1e-12)),
            log10(max(sampleEnergy.y, 1e-12) / max(midEnergy.y, 1e-12)),
            log10(max(sampleEnergy.z, 1e-12) / max(midEnergy.z, 1e-12))) + castOffset

        let curves = paper.printCurves(for: stock)
        let paperRanges = curves.map { max($0.dMax - $0.dMin, 1e-6) }
        var xMids = paper.printExposureMidpoints(for: stock)
        if let printer, printer.exposureEV != 0 {
            let shift = paper.exposureDirection * printer.exposureEV * perStop
            xMids = xMids.map { $0 + shift }
        }
        let masking = stock.printingContrastScale(correction: options.printCorrection, paper: paper)
        let act = SIMD3<Float>((0..<3).map { c in
            let d = curves[c].density(
                logExposure: xMids[c] + masking[c] * paper.exposureDirection * relative[c])
                - curves[c].dMin
            return min(max(d / paperRanges[c], 0), 1)
        })
        let rgb = tables.paperOutput!.sample(act)
        if stock.isMonochrome {
            return (max(rgb.x, 0) + max(rgb.y, 0) + max(rgb.z, 0)) / 3
        }
        return luminance(rgb)
    }

    /// Inverts `evaluateNeutralPrintLuminance(filmStop:...)` via bisection on `-10...10` stops.
    private static func invertNeutralPrintStop(
        targetLuminance: Float,
        stock: FilmStock,
        paper: PrintPaper,
        options: FotufilmEngine.Options
    ) -> Float {
        var lo: Float = -10, hi: Float = 10
        let loLuma = evaluateNeutralPrintLuminance(filmStop: lo, stock: stock, paper: paper,
                                                   options: options)
        let hiLuma = evaluateNeutralPrintLuminance(filmStop: hi, stock: stock, paper: paper,
                                                   options: options)
        let increasing = hiLuma >= loLuma
        for _ in 0..<32 {
            let mid = (lo + hi) * 0.5
            let luma = evaluateNeutralPrintLuminance(filmStop: mid, stock: stock, paper: paper,
                                                     options: options)
            if increasing {
                if luma < targetLuminance { lo = mid } else { hi = mid }
            } else {
                if luma > targetLuminance { lo = mid } else { hi = mid }
            }
        }
        return (lo + hi) * 0.5
    }

    // MARK: - Numerical Helpers

    private static func estimateLabScanPatchStop(
        targetGreen: Float,
        stock: FilmStock,
        paper: PrintPaper,
        options: FotufilmEngine.Options,
        paperOutput: SpectralLUT
    ) -> Float {
        let _ = paperOutput
        return invertNeutralPrintStop(targetLuminance: targetGreen, stock: stock, paper: paper,
                                      options: options)
    }

    private static func estimateNeutralStop(
        forGreen targetGreen: Float,
        stock: FilmStock,
        paper: PrintPaper,
        options: FotufilmEngine.Options,
        tables: SpectralPipelineTables
    ) -> Float {
        let _ = tables
        return invertNeutralPrintStop(targetLuminance: targetGreen, stock: stock, paper: paper,
                                      options: options)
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
