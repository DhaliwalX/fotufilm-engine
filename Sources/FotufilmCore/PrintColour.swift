import Foundation

/// The print's own colour, one control on every medium a colour print is timed on.
///
/// `FotufilmEngine.Options.printColourCC` is cyan/red, magenta/green and yellow/blue in CC
/// (colour-compensating) filter units, as the print looks: positive prints more cyan, magenta or
/// yellow, negative more red, green or blue. Ten CC is the printing light a CC10 filter takes out
/// of, or puts into, that colour's record: 0.10 log exposure. `printTimed` and `printTrimmed`
/// carry it onto what makes the print's colour on each medium, so every renderer and the print's
/// timing solvers see one print:
///
/// - Digital Reference and Lab Scan: the conversion's colour keys (`screenCMY`), whose full step
///   is CC30 (`DigitalReferenceReceiver.colourShift`, `LabScanTiming.keyReach`).
/// - A cinema release print: the printer's red, green and blue lights, 2.5 CC a point
///   (`PrinterLights.logExposurePerPoint`).
/// - An enlarged paper: the simulated printer's dichroic magenta and yellow, in the peak density
///   a CC filter is numbered by, with the exposure a cyan correction needs, as a printer without
///   a cyan filter makes one. A paper printed without the simulated printer takes it on the
///   printer's reference setup, which carries the paper's own exposure.
///
/// A monochrome film, a slide on Digital Reference and a medium nothing times have no print
/// colour to set.
public enum PrintColour {
    /// The editors' range, in CC: a full step of the screen conversion's keys, twelve printer
    /// points, and a CC30 filter, which is as far as a print is corrected from its timing.
    public static let range: ClosedRange<Float> = -30...30

    /// Log exposure a CC unit stands for.
    public static let logExposurePerCC: Float = 0.01

    /// CC a full step of `screenCMY` stands for (`DigitalReferenceReceiver.colourShift`'s 0.30
    /// log exposure, and Lab Scan's key, calibrated to a CC30 filter).
    public static let ccPerScreenStep: Float = 30

    /// Whether `stock` on `paper` has a colour print to time.
    public static func applies(stock: FilmStock, paper: PrintPaper) -> Bool {
        PrintTiming.target(for: stock, paper: paper)?.supportsColourBalance ?? false
    }

    /// The request held to the editors' range; a non-finite one is none.
    public static func held(_ cc: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3((0..<3).map { channel in
            let value = cc[channel]
            return value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : 0
        })
    }

    /// The change in each record's printing light, in log exposure, that prints `cc` on `paper`:
    /// more light makes more dye on a negative-working medium and less on a positive one.
    static func light(_ cc: SIMD3<Float>, paper: PrintPaper) -> SIMD3<Float> {
        cc * logExposurePerCC * paper.exposureDirection
    }

    /// `light` read backwards: the CC a change in each record's printing light prints.
    static func cc(light: SIMD3<Float>, paper: PrintPaper) -> SIMD3<Float> {
        light / (logExposurePerCC * paper.exposureDirection)
    }

    /// The CC that the change from `before` to `after` in what makes the print's colour on
    /// `stock`'s medium amounts to, with green held where it was: the print's colour, without the
    /// exposure an enlarger's solver gives with its filtration.
    public static func change(from before: FotufilmEngine.Options,
                              to after: PrintTiming.ColourSolution,
                              stock: FilmStock) -> SIMD3<Float> {
        let paper = before.paper(for: stock)
        guard let target = PrintTiming.target(for: stock, paper: paper),
              target.supportsColourBalance else { return .zero }
        var cc = SIMD3<Float>.zero
        switch target {
        case .digitalReference, .labScan:
            if let solved = after.screenCMY {
                let own = SIMD3((0..<3).map { before.screenCMY[$0].isFinite ? before.screenCMY[$0] : 0 })
                cc = (solved - own) * ccPerScreenStep
            }
        case .printerLights:
            if let solved = after.printerLights?.normalized {
                let own = before.printerLights.normalized
                let points = SIMD3((0..<3).map { solved[$0] - own[$0] })
                cc = Self.cc(light: points * PrinterLights.logExposurePerPoint, paper: paper)
            }
        case .enlarger:
            if let solved = after.printer?.normalized {
                let own = (before.printer ?? .simulatedTungsten).normalized
                let exposure = (solved.exposureEV - own.exposureEV) * Float(log10(2.0))
                let magenta = solved.magenta - own.magenta
                let yellow = solved.yellow - own.yellow
                cc = Self.cc(light: SIMD3(exposure, exposure - magenta, exposure - yellow),
                             paper: paper)
            }
        }
        return cc - SIMD3(repeating: cc.y)
    }
}

extension FotufilmEngine.Options {
    /// These options with the print's colour (`printColourCC`) carried onto what makes the
    /// print's colour of `stock` on its medium, and cleared (`PrintColour`). On an enlarged paper
    /// without a simulated printer it switches on the printer's reference setup, carrying the
    /// paper's own exposure onto it. A medium without a colour print to time drops it. Carrying
    /// it twice changes nothing.
    public func printColoured(for stock: FilmStock) -> FotufilmEngine.Options {
        guard printColourCC != .zero else { return self }
        var options = self
        options.printColourCC = .zero
        let cc = PrintColour.held(printColourCC)
        let paper = paper(for: stock)
        guard cc != .zero, let target = PrintTiming.target(for: stock, paper: paper),
              target.supportsColourBalance else { return options }
        switch target {
        case .digitalReference, .labScan:
            let keys = cc / PrintColour.ccPerScreenStep
            options.screenCMY = SIMD3((0..<3).map { channel in
                let own = screenCMY[channel].isFinite ? screenCMY[channel] : 0
                return min(max(own + keys[channel], -1), 1)
            })
        case .printerLights:
            let points = PrintColour.light(cc, paper: paper) / PrinterLights.logExposurePerPoint
            var lights = printerLights.normalized
            for channel in 0..<3 { lights[channel] += points[channel] }
            options.printerLights = lights.normalized
        case .enlarger:
            // Magenta and yellow filters, and the exposure a printer without a cyan filter
            // gives a cyan correction: red takes the exposure, green and blue the filters.
            let light = PrintColour.light(cc, paper: paper)
            var printer: PrinterProfile
            if let own = self.printer?.normalized {
                printer = own
            } else {
                printer = .simulatedTungsten
                printer.exposureEV = resolvedPaperExposureEV(stock: stock, paper: paper)
                options.paperExposureEV = 0
            }
            printer.exposureEV += light.x / Float(log10(2.0))
            printer.magenta += light.x - light.y
            printer.yellow += light.x - light.z
            options.printer = printer.normalized
        }
        return options
    }
}
