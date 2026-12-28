import Foundation

#if canImport(FotufilmCore)
import FotufilmCore
#endif

public enum EditorControlField: String, CaseIterable, Sendable, Codable {
    case exposure, warmth, tint, highlights, shadows, localTone
    case autoAdjustment
    case saturation, vibrance
    case sceneLight, sceneLightKelvin, cameraPreflash
    case hdrRange, hdrRollOff

    case stock, gauge, frameCoverage
    case grain, grainMottle, mottleOverride, mottleShare, grainModel, grainAnimation, seed
    case filmGrainSize, filmColourGrain, filmRedLayer, filmGreenLayer, filmBlueLayer, filmScanSoftness
    case halation, halationReturn, halationColour, halationSpectrum, halationModel, estimatedHalation
    case halationHaze, antiHalation, baseThickness, pressurePlate
    case emulsionGlow, filmSoftness, lensSoftness, outputSoftness
    case couplers, couplerReach, couplerSelf, couplerRedGreen, couplerGreenBlue
    case chromaticFringeAmount, chromaticFringeRadius
    case push, bleach, expired, shutter

    case lensFilterStack, lensFilter1, lensFilter2, lensFilter3, metering, diffusion, diffusionGrade
    case focalLength, flare, filterCoating
    case rawCorrections, cameraBrightness, rebuildHighlights, digitalDenoise, lensCorrection, lensProfile, lensAmount
    case lensDistortion, lensVignetting, lensRedCyan, lensBlueYellow

    case screenCyan, screenMagenta, screenYellow
    case screenRedBand, screenGreenBand, screenBlueBand
    case labScanDodging, labScanLook
    case paper, printExposure, printCyan, printMagenta, printYellow, digitalReference, screenGrade, screenExposure, printFrame, printFrameMargin, printFrameEdgePrinting, printFrameNumber, printFrameCount, printFrameCamera, printLight, printSurface, enlarger, printCorrection,
         negativeViewing, gradeSpace
    case printerEnabled, printerLamp, printerExposure, printerMagenta, printerYellow, printerPreflash
    case printHdrEnabled, printHdrHeadroom, printHdrShoulder, printHdrSpecularExpansion
    case printHdrHighlightChroma, printHdrSdrRollOff, printHdrSdrTrim
    case shadowDetail, highlightDetail
    case printerRed, printerGreen, printerBlue
    case gradeShadowsWarmth, gradeShadowsTint, gradeShadowsLevel
    case gradeMidtonesWarmth, gradeMidtonesTint, gradeMidtonesLevel
    case gradeHighlightsWarmth, gradeHighlightsTint, gradeHighlightsLevel
    case blackPoint, whitePoint

    case crop, straighten, perspectiveVertical, perspectiveHorizontal
    case rotation, flip
    case selective

    case colorSpace, colorManagement, inputColorSpace, outputColorSpace, stage, textureStages, renderMode
}

public enum EditorControlGroup: String, CaseIterable, Sendable {
    case film, lens, light, print, frame, pipeline

    public var title: String {
        switch self {
        case .film: return "Film"
        case .lens: return "Lens"
        case .light: return "Light & Color"
        case .print: return "Print"
        case .frame: return "Frame"
        case .pipeline: return "Pipeline"
        }
    }
}

public enum EditorControlSection: String, CaseIterable, Sendable {
    case filmStock, filmGrain, filmHalation, filmEmulsion, filmLab
    case lensGlass, lensCorrection
    case lightExposure, lightBalance, lightColor, lightGrade
    case hdrHighlights
    case printPaper, printHdr, printLamp
    case frameGeometry, frameLocal
    case pipeline

    public var group: EditorControlGroup {
        switch self {
        case .filmStock, .filmGrain, .filmHalation, .filmEmulsion, .filmLab: return .film
        case .lensGlass, .lensCorrection: return .lens
        case .lightExposure, .lightBalance, .lightColor, .lightGrade, .hdrHighlights: return .light
        case .printPaper, .printHdr, .printLamp: return .print
        case .frameGeometry, .frameLocal: return .frame
        case .pipeline: return .pipeline
        }
    }

    public var title: String {
        switch self {
        case .filmStock: return "Stock"
        case .filmGrain: return "Grain"
        case .filmHalation: return "Glow"
        case .filmEmulsion: return "Emulsion"
        case .filmLab: return "Lab"
        case .lensGlass: return "Filters"
        case .lensCorrection: return "Correction"
        case .lightExposure: return "Exposure"
        case .hdrHighlights: return "HDR Highlights"
        case .lightBalance: return "Balance"
        case .lightColor: return "Color"
        case .lightGrade: return "Grade"
        case .printPaper: return "Output"
        case .printHdr: return "HDR"
        case .printLamp: return "Lamp"
        case .frameGeometry: return "Geometry"
        case .frameLocal: return "Local"
        case .pipeline: return "Pipeline"
        }
    }

    /// The sections Copy Settings and presets carry, in the order their chooser lists them.
    /// Pipeline controls belong to a plugin host, never to a photograph.
    public static let transferable: [EditorControlSection] = allCases.filter { $0 != .pipeline }

    /// Whether Copy Settings and Save Preset tick this section to begin with: the look, and not
    /// what belongs to one photograph — its framing, how its source is read, or its local mask.
    public var transfersByDefault: Bool {
        switch self {
        case .hdrHighlights, .frameGeometry, .frameLocal, .pipeline: return false
        default: return true
        }
    }
}

public enum EditorControlUnit: String, Sendable, Equatable, Codable {
    case multiplier
    case stops
    case stopsFromOff
    case signed
    case percent
    case years
    case seconds
    case degrees
    case kelvin
    case opticalDensity
    case micrometers
    case millimetres
    case nanometres
    /// A release printer's light setting: 0.025 log exposure a point.
    case printerPoints
    /// Colour-compensating filter units: 0.01 log exposure each, as a CC filter is numbered.
    case colourCompensating
    case none

    public static let offStops = -6.0

    public func format(_ value: Double) -> String {
        switch self {
        case .multiplier: return String(format: "%.2f×", shown(value, places: 2))
        case .stops: return String(format: "%+.1f EV", shown(value, places: 1))
        case .stopsFromOff:
            return value <= Self.offStops ? "Off" : Self.stops.format(value)
        case .signed: return String(format: "%+.2f", shown(value, places: 2))
        case .percent:
            return String(format: "%.0f%%", shown(value * 100, places: 0))
        case .years:
            return value == 0 ? "Fresh" : String(format: "%.0f yr", value)
        case .seconds:
            if value >= 1 { return String(format: "%.0f s", value) }
            return String(format: "%.2f s", shown(value, places: 2))
        case .degrees: return String(format: "%+.1f°", shown(value, places: 1))
        case .kelvin: return String(format: "%.0f K", shown(value, places: 0))
        case .opticalDensity: return String(format: "%.2f OD", shown(value, places: 2))
        case .micrometers: return String(format: "%.0f µm", shown(value, places: 0))
        case .millimetres: return String(format: "%.0f mm", shown(value, places: 0))
        case .nanometres: return String(format: "%.0f nm", shown(value, places: 0))
        case .printerPoints: return String(format: "%.0f", shown(value, places: 0))
        case .colourCompensating: return String(format: "%+.0f CC", shown(value, places: 0))
        case .none: return ""
        }
    }

    private func shown(_ value: Double, places: Int) -> Double {
        let scale = pow(10.0, Double(places))
        let rounded = (value * scale).rounded() / scale
        return rounded == 0 ? 0 : rounded
    }
}

public struct EditorControlScale: Sendable, Equatable {
    public let range: ClosedRange<Double>
    public let neutral: Double
    public let unit: EditorControlUnit
    public let stops: [Double]
    public let admitted: ClosedRange<Double>

    public init(_ range: ClosedRange<Double>, neutral: Double,
                unit: EditorControlUnit, stops: [Double] = [],
                admitted: ClosedRange<Double>? = nil) {
        self.range = range
        self.neutral = neutral
        self.unit = unit
        self.stops = stops
        self.admitted = admitted ?? range
    }

    public func isMoved(_ value: Double) -> Bool {
        abs(value - neutral) > (range.upperBound - range.lowerBound) * 1e-4
    }
}

public struct EditorControlChoice: Sendable, Equatable {
    public let value: Double
    public let label: String

    public init(_ value: Double, _ label: String) {
        self.value = value
        self.label = label
    }
}

public enum EditorControlKind: Sendable, Equatable {
    case slider(EditorControlScale)
    case chips(EditorControlScale, choices: [EditorControlChoice])
    case toggle(restingOn: Bool)
    case menu(EditorMenuChoices)
    case takeover
    case curve(EditorControlCurve)

    public var scale: EditorControlScale? {
        switch self {
        case .slider(let scale): return scale
        case .chips(let scale, _): return scale
        case .toggle, .menu, .takeover, .curve: return nil
        }
    }

    public var curve: EditorControlCurve? {
        if case .curve(let curve) = self { return curve }
        return nil
    }

    public var menu: EditorMenuChoices? {
        if case .menu(let choices) = self { return choices }
        return nil
    }

    public var typeName: String {
        switch self {
        case .slider: return "slider"
        case .chips: return "chips"
        case .toggle: return "toggle"
        case .menu: return "menu"
        case .takeover: return "takeover"
        case .curve: return "curve"
        }
    }
}

public struct EditorControlCurve: Sendable, Equatable {
    public let handles: [Double]
    public let domain: ClosedRange<Double>
    public let range: ClosedRange<Double>
    public let neutral: Double
    public let unit: EditorControlUnit

    public init(handles: [Double], domain: ClosedRange<Double>,
                range: ClosedRange<Double>, neutral: Double,
                unit: EditorControlUnit) {
        self.handles = handles
        self.domain = domain
        self.range = range
        self.neutral = neutral
        self.unit = unit
    }

    public var restingValues: [Double] {
        [Double](repeating: neutral, count: handles.count)
    }

    public func isMoved(_ values: [Double]) -> Bool {
        guard values.count == handles.count else { return false }
        let slack = (range.upperBound - range.lowerBound) * 1e-4
        return values.contains { abs($0 - neutral) > slack }
    }
}

public enum EditorControlAvailability: String, Sendable, Equatable, Codable {
    case always
    case film
    case colourNegative
    /// Any colour film, negative or reversal: one whose three layers each lay their own grain.
    case colourFilm
    /// Film that is developed as a transparency — negative or positive — rather than as an
    /// integral print.
    case transparentFilm
    case printStage
    case statedReciprocity
    case couplerGeometry
    case interlayerInhibition
    case developmentConditions

    public func admits(stock: FilmStock?) -> Bool {
        switch self {
        case .always:
            return true
        case .film:
            return stock != nil
        case .colourNegative:
            guard let stock else { return false }
            return !stock.isMonochrome && !stock.isReversal
        case .colourFilm:
            guard let stock else { return false }
            return !stock.isMonochrome
        case .transparentFilm:
            guard let stock else { return false }
            return !stock.isReflectionPrint
        case .printStage:
            return stock != nil
        case .statedReciprocity:
            guard let stated = stock?.reciprocityFailure else { return false }
            return stated.lostStopsPerDecade > 0
        case .couplerGeometry:
            return stock?.couplerGeometry != nil
        case .interlayerInhibition:
            guard let stock, !stock.isMonochrome else { return false }
            return stock.couplerInhibition.enumerated().contains { receiver, row in
                row.enumerated().contains { donor, value in receiver != donor && value != 0 }
            }
        case .developmentConditions:
            return stock?.hasDevelopmentConditions == true
        }
    }

    public var capabilityBit: Int32? {
        switch self {
        case .colourNegative: return 1
        case .couplerGeometry: return 2
        case .statedReciprocity: return 4
        default: return nil
        }
    }
}

public struct EditorControl: Sendable, Equatable, Identifiable {
    public var id: EditorControlField { field }
    public let field: EditorControlField
    public let title: String
    public let detail: String
    public let section: EditorControlSection
    public let kind: EditorControlKind
    public let availability: EditorControlAvailability
    public let foldsUnder: EditorControlField?
    public let scope: EditorControlScope
    public let persistence: EditorControlPersistence
    public let binding: EngineBinding?
    public let drives: [String]
    public let surfaces: Set<EditorSurface>
    public let omitted: [EditorSurface: String]
    public let host: HostParameter?
    public let web: WebBinding?
    public let commandLine: CommandLineFlag?
    public let documentation: String?

    public init(_ field: EditorControlField, title: String, detail: String,
                section: EditorControlSection, kind: EditorControlKind,
                availability: EditorControlAvailability = .always,
                foldsUnder: EditorControlField? = nil,
                scope: EditorControlScope = .edit,
                persistence: EditorControlPersistence? = nil,
                binding: EngineBinding? = nil,
                drives: [String] = [],
                surfaces: Set<EditorSurface> = [.app, .desktop, .android],
                omitted: [EditorSurface: String] = [:],
                host: HostParameter? = nil,
                web: WebBinding? = nil,
                commandLine: CommandLineFlag? = nil,
                documentation: String? = nil) {
        self.field = field
        self.title = title
        self.detail = detail
        self.section = section
        self.kind = kind
        self.availability = availability
        self.foldsUnder = foldsUnder
        self.scope = scope
        self.persistence = persistence ?? Self.defaultPersistence(field, kind: kind, scope: scope)
        self.binding = binding
        self.drives = drives
        self.surfaces = surfaces
        self.omitted = omitted
        self.host = host
        self.web = web
        self.commandLine = commandLine
        self.documentation = documentation
    }

    private static func defaultPersistence(_ field: EditorControlField, kind: EditorControlKind,
                                           scope: EditorControlScope) -> EditorControlPersistence {
        guard case .edit = scope else { return .none }
        switch kind {
        case .slider, .chips, .toggle, .curve: return .key(field.rawValue, .same)
        case .menu, .takeover: return .bespoke
        }
    }

    public var group: EditorControlGroup { section.group }

    public func offered(on surface: EditorSurface) -> Bool { surfaces.contains(surface) }

    public var restingValue: EditorControlValue? {
        switch kind {
        case .slider(let scale), .chips(let scale, _): return .number(scale.neutral)
        case .toggle(let restingOn): return .flag(restingOn)
        case .curve(let curve): return .curve(curve.restingValues)
        case .menu, .takeover: return nil
        }
    }

    public var storedNeutral: Double? {
        guard let neutral = kind.scale?.neutral, let encoding = persistence.encoding else { return nil }
        return encoding.stored(fromDisplayed: neutral)
    }
}

extension EditorControlField {
    /// A control only the film grain model reads, which a host offers while that model is chosen.
    public var needsFilmGrainModel: Bool {
        switch self {
        case .filmGrainSize, .filmColourGrain, .filmRedLayer, .filmGreenLayer, .filmBlueLayer,
             .filmScanSoftness:
            return true
        default:
            return false
        }
    }
}
