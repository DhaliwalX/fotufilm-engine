import CoreGraphics
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmEditModel)
import FotufilmEditModel
#endif

enum EditControlAccess {
    case number(WritableKeyPath<EditState, Double>)
    case optionalNumber(WritableKeyPath<EditState, Double?>)
    case flag(WritableKeyPath<EditState, Bool>)
    case curve(WritableKeyPath<EditState, [Double]>)
    case derived(read: (EditState) -> Double, write: (inout EditState, Double) -> Void)
    case bespoke(isMoved: (EditState) -> Bool)
    case unstored(String)
}

extension EditorControlField {
    var access: EditControlAccess {
        switch self {
        case .exposure: return .number(\.exposure)
        case .autoAdjustment: return .unstored("Auto is a transient action; its solved slider positions are stored.")
        case .warmth: return .number(\.temperatureMired)
        case .tint: return .number(\.tint)
        case .highlights: return .number(\.highlights)
        case .shadows: return .number(\.shadows)
        case .localTone: return .flag(\.localTone)
        case .cameraPreflash: return .number(\.cameraPreflash)
        case .saturation: return .number(\.saturation)
        case .vibrance: return .number(\.vibrance)
        case .sceneLight: return .bespoke { $0.sourceLightIndex != 0 }
        case .hdrRange: return .number(\.hdrRange)
        case .hdrRollOff: return .number(\.hdrRollOff)
        case .sceneLightKelvin: return .number(\.sourceLightKelvin)

        case .stock:
            return .bespoke { $0.stockID != EditState.defaults.stockID }
        case .gauge:
            return .bespoke { !$0.followsStockGauge }
        case .frameCoverage:
            return .unstored("the crop tool removes pixels instead")
        case .grain: return .number(\.grain)
        case .grainMottle:
            return .bespoke { $0.grainMottleShare != nil }
        case .mottleOverride, .mottleShare:
            return .unstored("the Mottle menu carries the share")
        case .grainModel:
            return .bespoke { $0.grainModel != .clumpField }
        case .filmGrainSize: return .number(\.filmGrainSize)
        case .filmColourGrain: return .number(\.filmColourGrain)
        case .filmRedLayer: return .number(\.filmRedLayer)
        case .filmGreenLayer: return .number(\.filmGreenLayer)
        case .filmBlueLayer: return .number(\.filmBlueLayer)
        case .filmScanSoftness: return .number(\.filmScanSoftness)
        case .grainAnimation:
            return .unstored("a still has no timeline")
        case .seed:
            return .bespoke { $0.seed != EditState.defaults.seed }
        case .halationReturn: return .optionalNumber(\.halationReturnRatio)
        case .halation: return .number(\.halation)
        case .halationColour: return .number(\.halationColour)
        case .halationSpectrum: return .curve(\.halationSpectrum)
        case .halationHaze: return .number(\.halationHaze)
        case .antiHalation: return .number(\.antiHalation)
        case .baseThickness: return .number(\.baseThickness)
        case .pressurePlate: return .number(\.pressurePlate)
        case .halationModel, .estimatedHalation:
            return .unstored("Film Model settings decide it for every photograph")
        case .emulsionGlow: return .number(\.emulsionGlow)
        case .lensSoftness: return .bespoke { $0.lensSoftness != .none }
        case .outputSoftness: return .number(\.outputSoftness)
        case .couplers: return .number(\.couplers)
        case .couplerReach:
            return .derived(read: { $0.couplerReach }, write: { $0.couplerReach = $1 })
        case .couplerSelf: return .number(\.couplerSelf)
        case .couplerRedGreen:
            return .derived(read: { $0.couplerGapReach.first ?? 1 },
                            write: { edit, value in edit.couplerGapReach[0] = value })
        case .couplerGreenBlue:
            return .derived(read: { $0.couplerGapReach.count > 1 ? $0.couplerGapReach[1] : 1 },
                            write: { edit, value in
                                if edit.couplerGapReach.count < 2 {
                                    edit.couplerGapReach = [edit.couplerGapReach.first ?? 1, value]
                                } else {
                                    edit.couplerGapReach[1] = value
                                }
                            })
        case .chromaticFringeAmount: return .number(\.chromaticFringeAmount)
        case .chromaticFringeRadius: return .number(\.chromaticFringeRadius)
        case .push: return .number(\.push)
        case .bleach: return .number(\.bleach)
        case .expired: return .number(\.expiredYears)
        case .shutter:
            return .bespoke { $0.shutterSeconds != nil }

        case .lensFilterStack, .lensFilter1, .lensFilter2, .lensFilter3:
            return .bespoke { !$0.lensFilterIDs.isEmpty }
        case .metering:
            return .bespoke { $0.lensFilterMetering != .throughTheLens }
        case .diffusion, .diffusionGrade:
            return .bespoke { FilterChoice.resolve($0.lensFilterIDs).diffusion != nil }
        case .focalLength:
            return .unstored("read from the capture metadata")
        case .flare:
            return .unstored("a photograph already carries its own lens's glare")
        case .filterCoating:
            return .unstored("the app's filters are multi-coated")
        case .rawCorrections: return .flag(\.rawCorrections)
        case .cameraBrightness: return .flag(\.cameraBrightness)
        case .rebuildHighlights: return .flag(\.rebuildHighlights)
        case .digitalDenoise: return .number(\.digitalDenoise)
        case .lensCorrection: return .flag(\.lensCorrectionEnabled)
        case .lensProfile:
            return .bespoke { $0.lensProfileID != nil }
        case .lensAmount: return .number(\.lensProfileAmount)
        case .lensDistortion: return .number(\.lensAdjustment.distortion)
        case .lensVignetting: return .number(\.lensAdjustment.vignetting)
        case .lensRedCyan: return .number(\.lensAdjustment.redCyan)
        case .lensBlueYellow: return .number(\.lensAdjustment.blueYellow)

        case .paper:
            return .bespoke { !$0.paperFollowsStock }
        case .printFrame:
            return .bespoke { $0.printFrame != .none }
        case .printFrameMargin: return .number(\.printFrameMargin)
        case .printFrameEdgePrinting: return .flag(\.printFrameEdgePrinting)
        case .printFrameNumber:
            return .bespoke { $0.printFrameNumber != FilmEdgePrinting.recordedFrameNumber }
        case .printFrameCount: return .bespoke { $0.printFrameCount != 1 }
        case .printFrameCamera: return .bespoke { $0.printFrameCamera != .panoramic }
        case .printLight:
            return .bespoke { $0.printLightKelvin != nil }
        case .printSurface:
            return .bespoke { $0.printSurface != .default }
        case .digitalReference:
            return .bespoke { $0.digitalReference != EditState.defaultDigitalReference }
        case .screenGrade: return .number(\.screenGrade)
        case .printExposure: return .number(\.printExposure)
        case .printCyan: return .number(\.printCyan)
        case .printMagenta: return .number(\.printMagenta)
        case .printYellow: return .number(\.printYellow)
        case .screenExposure: return .number(\.screenExposure)
        case .screenCyan: return .number(\.screenCyan)
        case .screenMagenta: return .number(\.screenMagenta)
        case .screenYellow: return .number(\.screenYellow)
        case .screenRedBand: return .number(\.screenRedBand)
        case .screenGreenBand: return .number(\.screenGreenBand)
        case .screenBlueBand: return .number(\.screenBlueBand)
        case .labScanDodging: return .number(\.labScanDodging)
        case .labScanLook: return .number(\.labScanLook)
        case .enlarger:
            return .bespoke { $0.enlarger != .default }
        case .printerEnabled: return .flag(\.printerEnabled)
        case .printerLamp:
            return .derived(read: { Double($0.printerProfile.lampKelvin) },
                            write: { $0.printerProfile.lampKelvin = Float($1) })
        case .printerExposure:
            return .derived(read: { Double($0.printerProfile.exposureEV) },
                            write: {
                                $0.printerProfile.exposureEV = Float($1)
                                if !$0.printerEnabled { $0.printerEnabled = true }
                            })
        case .printerMagenta:
            return .derived(read: { Double($0.printerProfile.magenta) },
                            write: { $0.printerProfile.magenta = Float($1) })
        case .printerYellow:
            return .derived(read: { Double($0.printerProfile.yellow) },
                            write: { $0.printerProfile.yellow = Float($1) })
        case .printCorrection: return .number(\.printCorrection)
        case .printerPreflash: return .number(\.printerPreflash)
        case .shadowDetail: return .number(\.shadowDetail)
        case .highlightDetail: return .number(\.highlightDetail)
        case .printerRed: return .number(\.printerRed)
        case .printerGreen: return .number(\.printerGreen)
        case .printerBlue: return .number(\.printerBlue)
        case .printHdrEnabled: return .flag(\.printHDREnabled)
        case .printHdrHeadroom: return .number(\.printHDRHeadroom)
        case .printHdrShoulder: return .number(\.printHDRShoulder)
        case .printHdrSpecularExpansion: return .number(\.printHDRSpecularExpansion)
        case .printHdrHighlightChroma: return .number(\.printHDRHighlightChroma)
        case .printHdrSdrRollOff: return .number(\.printHDRSDRRollOff)
        case .printHdrSdrTrim: return .number(\.printHDRSDRTrimEV)
        case .negativeViewing:
            return .bespoke { $0.negativeViewing != .lightBox }
        case .gradeSpace: return .flag(\.encodedGrade)

        case .gradeShadowsWarmth: return Self.grade(.shadows, .warmth)
        case .gradeShadowsTint: return Self.grade(.shadows, .tint)
        case .gradeShadowsLevel: return Self.grade(.shadows, .level)
        case .gradeMidtonesWarmth: return Self.grade(.midtones, .warmth)
        case .gradeMidtonesTint: return Self.grade(.midtones, .tint)
        case .gradeMidtonesLevel: return Self.grade(.midtones, .level)
        case .gradeHighlightsWarmth: return Self.grade(.highlights, .warmth)
        case .gradeHighlightsTint: return Self.grade(.highlights, .tint)
        case .gradeHighlightsLevel: return Self.grade(.highlights, .level)
        case .blackPoint:
            return .derived(read: { Double($0.grade.blackPoint) },
                            write: { $0.grade.blackPoint = Float($1) })
        case .whitePoint:
            return .derived(read: { Double($0.grade.whitePoint) },
                            write: { $0.grade.whitePoint = Float($1) })

        case .crop:
            return .bespoke { $0.crop != nil || $0.cornerCrop != nil }
        case .straighten: return .number(\.straighten)
        case .perspectiveVertical: return .number(\.perspectiveV)
        case .perspectiveHorizontal: return .number(\.perspectiveH)
        case .rotation:
            return .bespoke { $0.rotation != 0 }
        case .flip: return .flag(\.flipH)
        case .selective:
            return .bespoke { $0.selective != nil }
        case .portrait:
            return .bespoke { $0.portrait?.enabled == true }

        case .colorManagement, .inputColorSpace, .outputColorSpace,
             .colorSpace, .stage, .textureStages, .renderMode:
            return .unstored("a plugin host's own setting")
        }
    }

    private static func grade(_ band: GradeBand, _ axis: GradeAxis) -> EditControlAccess {
        .derived(read: { Double($0.grade[keyPath: band.keyPath][keyPath: axis.keyPath]) },
                 write: { $0.grade[keyPath: band.keyPath][keyPath: axis.keyPath] = Float($1) })
    }
}

extension EditState {
    private static func encoding(of field: EditorControlField) -> StoredEncoding {
        EditorControlCatalogue.control(field)?.persistence.encoding ?? .same
    }

    func value(of field: EditorControlField) -> Double? {
        if field == .halationReturn { return resolvedHalationReturnRatio }
        switch field.access {
        case .number(let path):
            return Self.encoding(of: field).displayed(fromStored: self[keyPath: path])
        case .derived(let read, _):
            return read(self)
        case .optionalNumber(let path):
            return self[keyPath: path]
        case .flag, .curve, .bespoke, .unstored:
            return nil
        }
    }

    mutating func setValue(_ value: Double, of field: EditorControlField) {
        switch field.access {
        case .number(let path):
            self[keyPath: path] = Self.encoding(of: field).stored(fromDisplayed: value)
        case .derived(_, let write):
            write(&self, value)
        case .optionalNumber(let path):
            self[keyPath: path] = value
        case .flag, .curve, .bespoke, .unstored:
            break
        }
    }

    func storedValue(of field: EditorControlField) -> Double? {
        if case .number(let path) = field.access { return self[keyPath: path] }
        return nil
    }

    mutating func setStoredValue(_ value: Double, of field: EditorControlField) {
        if case .number(let path) = field.access { self[keyPath: path] = value }
    }

    func curve(of field: EditorControlField) -> [Double]? {
        if case .curve(let path) = field.access { return self[keyPath: path] }
        return nil
    }

    mutating func setCurve(_ values: [Double], of field: EditorControlField) {
        if case .curve(let path) = field.access { self[keyPath: path] = values }
    }

    func flag(of field: EditorControlField) -> Bool? {
        if case .flag(let path) = field.access { return self[keyPath: path] }
        return nil
    }

    mutating func setFlag(_ on: Bool, of field: EditorControlField) {
        if case .flag(let path) = field.access { self[keyPath: path] = on }
    }

    func controlValue(of control: EditorControl) -> EditorControlValue? {
        switch control.kind {
        case .slider, .chips:
            return value(of: control.field).map { .number($0) }
        case .toggle:
            return flag(of: control.field).map { .flag($0) }
        case .curve:
            return curve(of: control.field).map { .curve($0) }
        case .menu, .takeover:
            if control.field == .grainModel {
                switch grainModel {
                case .clumpField: return .choice(0)
                case .film: return .choice(1)
                }
            }
            if control.field == .lensSoftness { return .choice(lensSoftness.rawValue) }
            return nil
        }
    }

    func isMoved(_ field: EditorControlField) -> Bool {
        if field == .halationReturn { return halationReturnRatio != nil }
        guard let control = EditorControlCatalogue.control(field) else { return false }
        switch field.access {
        case .number, .derived, .optionalNumber:
            guard let scale = control.kind.scale, let value = value(of: field) else { return false }
            return scale.isMoved(value)
        case .flag(let path):
            guard case .toggle(let restingOn) = control.kind else { return false }
            return self[keyPath: path] != restingOn
        case .curve(let path):
            guard let curve = control.kind.curve else { return false }
            return curve.isMoved(self[keyPath: path])
        case .bespoke(let isMoved):
            return isMoved(self)
        case .unstored:
            return false
        }
    }

    mutating func reset(_ field: EditorControlField) {
        if field == .digitalReference { digitalReference = EditState.defaultDigitalReference; return }
        if field == .printSurface { printSurface = .default; return }
        if field == .printFrame { printFrame = .none; return }
        if field == .printFrameNumber { printFrameNumber = FilmEdgePrinting.recordedFrameNumber; return }
        if field == .printFrameCount { printFrameCount = 1; return }
        if field == .printFrameCamera { printFrameCamera = .panoramic; return }
        if field == .negativeViewing { negativeViewing = .lightBox; return }
        if field == .halationReturn { halationReturnRatio = nil; return }
        if field == .grainModel { grainModel = .clumpField; return }
        if field == .lensSoftness { lensSoftness = .none; return }
        guard let control = EditorControlCatalogue.control(field) else { return }
        switch field.access {
        case .number, .derived, .optionalNumber:
            guard let scale = control.kind.scale else { return }
            setValue(scale.neutral, of: field)
        case .flag:
            guard case .toggle(let restingOn) = control.kind else { return }
            setFlag(restingOn, of: field)
        case .curve:
            guard let curve = control.kind.curve else { return }
            setCurve(curve.restingValues, of: field)
        case .bespoke, .unstored:
            break
        }
    }

    func movedControls(for stock: FilmStock?) -> [EditorControl] {
        EditorControlCatalogue.controls(for: stock).filter { isMoved($0.field) }
    }
}
