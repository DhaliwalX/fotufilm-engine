#if canImport(CoreImage) && canImport(ImageIO)
import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

/// Decoding through Core Image and ImageIO (`SceneImage`), shared with the CLI.
struct CoreImageDecoder: HostImageDecoder {
    /// Working-resolution ceiling for open photographs so multi-photo sessions stay bounded while
    /// exports and deep zooms decode full resolution on demand. Desktop keeps 3072 px so Retina
    /// viewports and cropped 35 mm frames stay crisp without double-resampling or disk reloads.
    #if os(macOS)
    static let workingLongEdge = 3072
    #else
    static let workingLongEdge = 2048
    #endif

    func decode(_ url: URL) throws -> HostImage {
        try Self.decode(url, correctsLens: nil, measureCameraBrightness: false)
    }

    /// A photograph opened for editing measures Camera Brightness directly from the decoded working
    /// buffer (zero extra RAW demosaic). A scan, and any plain reader, opens through `decode`.
    func decodePhotograph(_ url: URL) throws -> HostImage {
        try Self.decode(url, correctsLens: nil, measureCameraBrightness: true)
    }

    /// `correctsLens` false leaves out Core Image's lens correction, for RAW Corrections off;
    /// Core Image always delivers the camera's crop. Nil keeps its own choice.
    private static func decode(_ url: URL, correctsLens: Bool?,
                               measureCameraBrightness: Bool) throws -> HostImage {
        let (scene, naturalWidth, naturalHeight) = try SceneImage.decodeWorking(
            url: url, workingLongEdge: Self.workingLongEdge, correctsLens: correctsLens,
            measureCameraBrightness: measureCameraBrightness)
        let isWorking = scene.width < naturalWidth || scene.height < naturalHeight
        let image: HostImage
        if isWorking {
            image = HostImage(
                working: scene.rgba, width: scene.width, height: scene.height,
                naturalWidth: naturalWidth, naturalHeight: naturalHeight,
                contentHeadroom: scene.contentHeadroom)
            image.allowsFullZoom = true
            image.decodeLarger = { longEdge in
                let fullTarget = longEdge >= max(naturalWidth, naturalHeight) ? nil : longEdge
                let larger = try autoreleasepool {
                    try SceneImage.decode(url: url, targetLongEdge: fullTarget,
                                          correctsLens: correctsLens)
                }
                return (larger.rgba, larger.width, larger.height)
            }
        } else {
            image = HostImage(rgba: scene.rgba, width: scene.width, height: scene.height,
                              contentHeadroom: scene.contentHeadroom)
        }
        image.reloadWorking = {
            let (reloaded, _, _) = try SceneImage.decodeWorking(
                url: url, workingLongEdge: Self.workingLongEdge, correctsLens: correctsLens)
            var rgba = reloaded.rgba
            PremultipliedAlpha.flatten(&rgba, over: .zero)
            return (rgba, reloaded.width, reloaded.height)
        }
        image.lensShot = LensShot(contentsOf: url)
        image.captureMetadata = HostCaptureMetadata.read(url)
        image.captureSummary = image.captureMetadata.map(HostCaptureSummary.init)
        image.sensorFrame = SensorFrame.read(url: url)
        image.cameraSensor = scene.cameraSensor
        image.isRAW = RawDecode.isRaw(url: url)
        image.cameraBrightnessEV = scene.cameraBrightnessEV
        if image.isRAW {
            image.decodeReduced = { longEdge in
                let scene = try autoreleasepool {
                    try SceneImage.decode(url: url, targetLongEdge: longEdge,
                                          correctsLens: correctsLens)
                }
                return (scene.rgba, scene.width, scene.height)
            }
            if correctsLens == nil {
                let measuredEV = scene.cameraBrightnessEV
                image.decodeUncorrected = {
                    let uncorrected = try Self.decode(url, correctsLens: false,
                                                      measureCameraBrightness: false)
                    uncorrected.cameraBrightnessEV = measuredEV
                    return uncorrected
                }
            }
        }
        return image
    }
}
#endif
