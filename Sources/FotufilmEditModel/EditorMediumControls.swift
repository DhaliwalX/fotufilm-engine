import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

extension EditorControlCatalogue {
    /// Whether the output medium puts this control in front of the user.
    ///
    /// The stock decides what a control can reach (`EditorControlAvailability`); the medium decides
    /// whether it means anything there: a lamp house only over an enlarged print, a viewing lamp
    /// only on a physical medium, a paper grade only on the graded screen conversions. Every editor
    /// asks here, so a control stands on the same media on every surface. `stock` is nil when no
    /// film is chosen, which leaves nothing to print.
    public static func medium(_ paper: PrintPaper, offers field: EditorControlField,
                              stock: FilmStock?,
                              digitalReference: DigitalReferenceStyle) -> Bool {
        if control(field)?.section == .printLamp {
            return stock.map { Enlarger.illuminates(stock: $0, paper: paper) } ?? false
        }
        if control(field)?.section == .printHdr {
            return paper.supportsPrintHDR
        }
        switch field {
        case .printLight:
            return stock != nil && viewingLights(for: paper).count > 1
        case .printSurface:
            return stock.map { PrintSurface.applies(stock: $0, paper: paper) } ?? false
        case .printCorrection:
            guard let stock else { return false }
            return !stock.isReversal && !stock.isMonochrome && paper.acceptsPrintCorrection
        case .negativeViewing:
            return paper.isNegative
        case .digitalReference:
            guard let stock else { return false }
            return paper == .screen && !stock.isReflectionPrint
        case .printExposure:
            // The print's own exposure, wherever a print is timed: an enlarged paper, a release
            // print, Digital Reference and a negative's Lab Scan.
            return stock.map { PrintExposure.applies(stock: $0, paper: paper) } ?? false
        case .printCyan, .printMagenta, .printYellow:
            // The print's own colour, wherever a colour print is timed.
            return stock.map { PrintColour.applies(stock: $0, paper: paper) } ?? false
        case .screenExposure:
            // Digital Reference's exposure, and Lab Scan's density key for a negative's scan.
            guard let stock, !stock.isReflectionPrint else { return false }
            return paper == .screen || (paper == .labScan && !stock.isReversal)
        case .screenCyan, .screenMagenta, .screenYellow:
            guard let stock else { return false }
            return (paper == .screen || paper == .labScan) && !stock.isReversal
                && !stock.isMonochrome && !stock.isReflectionPrint
        case .screenRedBand, .screenGreenBand, .screenBlueBand:
            // The bands read a colour film's dyes, negative or slide; silver reads the same
            // through any bands.
            guard let stock else { return false }
            return paper == .screen && !stock.isMonochrome && !stock.isReflectionPrint
        case .printerRed, .printerGreen, .printerBlue:
            // A release printer exposes a negative onto cinema print film; a slide is viewed.
            return stock.map { PrinterLights.applies(stock: $0, paper: paper) } ?? false
        case .outputSoftness:
            // A print, a paper and a scanner each blur what they are given; Digital Reference and
            // a viewed negative add nothing, and a slide is viewed rather than scanned.
            guard let stock else { return false }
            if paper == .screen || paper.isNegative { return false }
            return !(stock.isReversal && (paper == .labScan || paper == .telecine || paper == .cineonLog))
        case .labScanDodging, .labScanLook:
            guard let stock else { return false }
            return paper == .labScan && !stock.isReversal && !stock.isReflectionPrint
        case .gradeShadowsWarmth, .gradeShadowsTint, .gradeShadowsLevel,
             .gradeMidtonesWarmth, .gradeMidtonesTint, .gradeMidtonesLevel,
             .gradeHighlightsWarmth, .gradeHighlightsTint, .gradeHighlightsLevel, .gradeSpace,
             .blackPoint, .whitePoint,
             .printFrame, .printFrameMargin, .printFrameEdgePrinting, .printFrameNumber,
             .printFrameCount, .printFrameCamera:
            // Cineon code values are graded in the suite they are delivered to, and a frame
            // drawn in display light has no density to write.
            return !paper.deliversCodeValues
        case .shadowDetail, .highlightDetail:
            // The print's own light, so nothing to hold back on the viewed negative, and Cineon
            // delivers code values for the suite to grade.
            guard let stock else { return false }
            return !(paper.isNegative && !stock.isReversal) && !paper.deliversCodeValues
        case .screenGrade:
            // The grade shapes the graded curve, which only a negative is printed through, and
            // Reference Exposure keeps the calibrated curve without one.
            guard let stock else { return false }
            return paper == .screen && !stock.isReflectionPrint && !stock.isReversal
                && digitalReference != .referenceExposure
        default:
            return true
        }
    }
}
