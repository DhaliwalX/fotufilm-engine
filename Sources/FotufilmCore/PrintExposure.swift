import Foundation

/// The print's own exposure, one control on every medium a print is timed on.
///
/// `FotufilmEngine.Options.printExposureEV` is in stops of what mid-grey prints at, positive
/// lighter, whatever makes the print: a screen conversion's exposure on Digital Reference and Lab
/// Scan, an enlarger's light on paper, a release printer's lights on print film. `printTimed`
/// carries it onto that medium's own exposure, which is what the kernels read, so every renderer
/// and the print's timing solver see one print. A medium nothing times — a viewed negative,
/// Cineon code values, Telecine, an instant print — takes none.
public enum PrintExposure {
    /// The editors' range, in stops. A print is steeper than the film it is made from, so a
    /// negative two stops out asks three or four of its print: the range is the camera
    /// exposure's, and the reach print auto-exposure had on each medium's own control.
    public static let range: ClosedRange<Float> = -6...6

    /// Whether `stock` on `paper` has a print to time.
    public static func applies(stock: FilmStock, paper: PrintPaper) -> Bool {
        PrintTiming.target(for: stock, paper: paper) != nil
    }

    /// The request held to the editors' range; a non-finite one is none.
    public static func held(_ stops: Float) -> Float {
        stops.isFinite ? min(max(stops, range.lowerBound), range.upperBound) : 0
    }

    /// The printing light, in stops, that moves mid-grey on an enlarged `paper` by `stops`: less
    /// light to print a negative lighter, more on a positive paper.
    ///
    /// One stop either way is solved through the paper's own curves and dyes at its calibrated
    /// mid-point, and the rest scales with it, as the screen conversion's exposure does
    /// (`DigitalReferenceReceiver.exposureShift`): a large lift rolls into the paper's shoulder
    /// instead of chasing a white the paper cannot print.
    public static func paperLightStops(pictureStops stops: Float, stock: FilmStock,
                                       paper: PrintPaper,
                                       printViewingKelvin: Float? = nil) -> Float {
        guard stops.isFinite, stops != 0 else { return 0 }
        return stops * lightPerPictureStop(lighter: stops > 0, stock: stock, paper: paper,
                                           printViewingKelvin: printViewingKelvin)
    }

    /// The change in what mid-grey prints at, in stops, that `light` stops of printing light
    /// make on an enlarged `paper`: `paperLightStops` read backwards.
    public static func pictureStops(paperLightStops light: Float, stock: FilmStock,
                                    paper: PrintPaper,
                                    printViewingKelvin: Float? = nil) -> Float {
        guard light.isFinite, light != 0 else { return 0 }
        // More light prints a negative darker: which way it went says which step scales it.
        let lighter = light * paper.exposureDirection < 0
        let unit = lightPerPictureStop(lighter: lighter, stock: stock, paper: paper,
                                       printViewingKelvin: printViewingKelvin)
        return unit == 0 ? 0 : light / unit
    }

    /// Stops of printing light per stop of mid-grey, signed, for a step lighter or darker.
    private static func lightPerPictureStop(lighter: Bool, stock: FilmStock, paper: PrintPaper,
                                            printViewingKelvin: Float?) -> Float {
        let curves = paper.printCurves(for: stock)
        let mids = paper.printExposureMidpoints(for: stock)
        let receiver = SpectralRuntime.printReceiver(
            stock: stock, paper: paper,
            viewingLight: SpectralRuntime.viewingLight(for: paper, kelvin: printViewingKelvin))
        let w = ColorScience.displayP3LuminanceWeights
        func luminance(_ rgb: SIMD3<Float>) -> Float {
            stock.isMonochrome ? (rgb.x + rgb.y + rgb.z) / 3 : w.0 * rgb.x + w.1 * rgb.y + w.2 * rgb.z
        }
        // Mid-grey as the kernels print it: each record's curve read at its mid-point, moved by
        // the light alike in all three.
        func printed(_ light: Float) -> Float {
            let shift = paper.exposureDirection * light * Float(log10(2.0))
            let density = SIMD3<Float>((0..<3).map {
                curves[$0].density(logExposure: mids[$0] + shift) - curves[$0].dMin
            })
            return luminance(receiver.rgb(density: density))
        }
        let midGrey = max(printed(0), 1e-6)
        // A stop lighter may be past what the paper prints: stop short of its white.
        let white = luminance(receiver.rgb(density: .zero))
        let target = lighter ? min(midGrey * 2, midGrey + 0.9 * max(white - midGrey, 0))
            : midGrey / 2
        // The light that prints lighter: less on a negative paper, more on a positive one.
        let toward: Float = (lighter ? -1 : 1) * paper.exposureDirection
        var low: Float = 0, high: Float = 4
        for _ in 0..<40 {
            let mid = (low + high) / 2
            let reached = lighter ? printed(toward * mid) >= target : printed(toward * mid) <= target
            if reached { high = mid } else { low = mid }
        }
        let reachedStops = abs(log2(max(printed(toward * high), 1e-6) / midGrey))
        // Stops of light per stop of mid-grey, signed as the light goes for a lighter print.
        return reachedStops > 1e-4 ? -paper.exposureDirection * high / reachedStops
            : -paper.exposureDirection / 3
    }
}

extension FotufilmEngine.Options {
    /// These options with the print's exposure (`printExposureEV`) as a brightness trim on a
    /// print that something else times: Vogel's Stage 1 print tone solves the print's density
    /// itself and takes the edit's exposure controls as a trim after it (`printUserTrimEV`, in
    /// stops, positive lighter), the units Print Exposure is in. A medium nothing times drops it.
    /// The print's colour (`printColourCC`) is carried onto the medium as `printColoured` does.
    public func printTrimmed(for stock: FilmStock) -> FotufilmEngine.Options {
        var options = printColoured(for: stock)
        if PrintExposure.applies(stock: stock, paper: paper(for: stock)) {
            options.printUserTrimEV += PrintExposure.held(printExposureEV)
        }
        options.printExposureEV = 0
        return options
    }

    /// These options with the print's exposure (`printExposureEV`) carried onto what times the
    /// print of `stock` on its medium, and cleared: the screen conversion's exposure on Digital
    /// Reference and Lab Scan, each of a release printer's lights alike on print film, and on an
    /// enlarged paper the simulated printer's exposure, or without one the paper's own
    /// (`paperExposureEV`), which leaves the calibrated setup and its colour where they are.
    /// A medium nothing times drops it. Carrying it twice changes nothing. The print's colour
    /// (`printColourCC`) is carried first (`printColoured`), so an enlarged paper it puts under
    /// the simulated printer takes the exposure on the printer.
    public func printTimed(for stock: FilmStock) -> FotufilmEngine.Options {
        let coloured = printColoured(for: stock)
        guard printExposureEV != 0 else { return coloured }
        var options = coloured
        options.printExposureEV = 0
        let stops = PrintExposure.held(printExposureEV)
        let paper = paper(for: stock)
        guard stops != 0, let target = PrintTiming.target(for: stock, paper: paper) else {
            return options
        }
        switch target {
        case .digitalReference, .labScan:
            let screen = coloured.screenExposureEV.isFinite ? coloured.screenExposureEV : 0
            options.screenExposureEV = min(max(screen + stops, -6), 6)
        case .printerLights:
            options.printerLights = coloured.printerLights.timed(
                exposureStops: stops, whiteBalanceGains: .one, stock: stock, paper: paper)
        case .enlarger:
            let light = PrintExposure.paperLightStops(
                pictureStops: stops, stock: stock, paper: paper,
                printViewingKelvin: printViewingKelvin)
            if var printer = coloured.printer?.normalized {
                printer.exposureEV += light
                options.printer = printer.normalized
            } else {
                let own = coloured.paperExposureEV.isFinite ? coloured.paperExposureEV : 0
                options.paperExposureEV = min(max(own + light, PrinterProfile.exposureRange.lowerBound),
                                              PrinterProfile.exposureRange.upperBound)
            }
        }
        return options
    }

    /// An enlarged paper's exposure where no simulated printer carries it, in stops of printing
    /// light: nothing on any other medium, or under a simulated printer.
    public func resolvedPaperExposureEV(stock: FilmStock, paper: PrintPaper) -> Float {
        guard printer == nil, paperExposureEV.isFinite, paperExposureEV != 0,
              Enlarger.illuminates(stock: stock, paper: paper) else { return 0 }
        return min(max(paperExposureEV, PrinterProfile.exposureRange.lowerBound),
                   PrinterProfile.exposureRange.upperBound)
    }
}
