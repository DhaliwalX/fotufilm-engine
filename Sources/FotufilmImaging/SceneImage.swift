import Foundation

#if canImport(CoreImage) && canImport(ImageIO)
import Accelerate
import CoreImage
import CoreGraphics
import ImageIO

#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// A photograph as the engine takes it: associated scene-referred linear Rec.2020 RGBA, with what
/// the file says about the light it was made in and the range it records. Decoded once for the
/// command line and for native hosts alike.
public struct SceneImage {
    public var rgba: [Float]
    public var width: Int
    public var height: Int
    /// The as-shot white of a raw file, when it states one.
    public var sceneKelvin: Float?
    public var sceneChromaticity: SIMD2<Float>?
    /// The range the file declares above diffuse white; 1 for none.
    public var contentHeadroom: Float
    /// Measured camera spectral observation for Vogel GPU Tier 1B Bayesian spectral upsampling
    /// (populated for any matched RAW camera, including at the 6504 K daylight anchor).
    public var cameraSensor: CameraSensorObservation? = nil
    /// Stops Camera Brightness adds to this camera RAW so it matches the camera's own rendering;
    /// nil when not measured or not a camera RAW.
    public var cameraBrightnessEV: Float? = nil

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    static func associatedOpenEXRColor(url: URL) -> CIImage? {
        guard url.pathExtension.lowercased() == "exr",
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(source) as String? == "com.ilm.openexr-image" else {
            return nil
        }
        let options = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldAllowFloat: true,
        ] as CFDictionary
        guard let decoded = CGImageSourceCreateImageAtIndex(source, 0, options),
              let color = AssociatedAlphaImage.colorSamples(from: decoded) else {
            return nil
        }
        return CIImage(cgImage: color)
    }

    /// A color TIFF with its pixels read in one pass. Core Image asks ImageIO for a large picture
    /// piece by piece, and ImageIO decodes a TIFF's strips from the start for each, which takes
    /// minutes from about 50 MP up. Nil for other files, and for gray and CMYK TIFFs, which it
    /// reads whole itself. Left out on iOS, where the pixels would not fit in memory.
    static func readWhole(tiff url: URL) -> CIImage? {
        #if os(macOS)
        guard #available(macOS 14.0, *),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(source) as String? == "public.tiff" else { return nil }
        let options = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldAllowFloat: true,
        ] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(
                source, CGImageSourceGetPrimaryImageIndex(source), options),
              let space = image.colorSpace, space.model == .rgb,
              let pixels = fourChannels(image),
              let provider = CGDataProvider(data: pixels.data),
              let whole = CGImage(
                width: image.width, height: image.height,
                bitsPerComponent: image.bitsPerComponent, bitsPerPixel: image.bitsPerComponent * 4,
                bytesPerRow: pixels.bytesPerRow, space: space, bitmapInfo: pixels.info,
                provider: provider, decode: image.decode, shouldInterpolate: image.shouldInterpolate,
                intent: image.renderingIntent) else { return nil }
        return CIImage(cgImage: whole, options: [.expandToHDR: true])
        #else
        return nil
        #endif
    }

    #if os(macOS)
    /// The pixels of an RGB image, with a channel added where there are three: Core Image puts
    /// pieces of a large three-channel bitmap in the wrong place when it reduces it.
    private static func fourChannels(_ image: CGImage)
        -> (data: CFData, bytesPerRow: Int, info: CGBitmapInfo)? {
        let bits = image.bitsPerComponent
        guard let data = image.dataProvider?.data else { return nil }
        if image.bitsPerPixel == bits * 4 { return (data, image.bytesPerRow, image.bitmapInfo) }
        guard image.bitsPerPixel == bits * 3, image.alphaInfo == .none,
              bits == 16 || (bits == 32 && image.bitmapInfo.contains(.floatComponents)),
              CFDataGetLength(data) >= image.bytesPerRow * (image.height - 1) + image.width * bits / 8 * 3
        else { return nil }
        let bytesPerRow = image.width * bits / 2
        guard let out = CFDataCreateMutable(nil, bytesPerRow * image.height) else { return nil }
        CFDataSetLength(out, bytesPerRow * image.height)
        let height = vImagePixelCount(image.height), width = vImagePixelCount(image.width)
        var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: CFDataGetBytePtr(data)),
                                 height: height, width: width, rowBytes: image.bytesPerRow)
        var to = vImage_Buffer(data: CFDataGetMutableBytePtr(out), height: height, width: width,
                               rowBytes: bytesPerRow)
        let error = bits == 16
            ? vImageConvert_RGB16UtoRGBA16U(&from, nil, .max, &to, false, vImage_Flags(kvImageNoFlags))
            : vImageConvert_RGBFFFtoRGBAFFFF(&from, nil, 1, &to, false, vImage_Flags(kvImageNoFlags))
        guard error == kvImageNoError else { return nil }
        return (out, bytesPerRow, CGBitmapInfo(
            rawValue: image.bitmapInfo.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue))
    }
    #endif

    /// Decodes any supported image as associated scene-referred linear Rec.2020 RGBA, preserving
    /// values above 1 for HDR/raw sources. Association is retained until the caller composites the
    /// scene.
    private static func orientation(of url: URL) -> CGImagePropertyOrientation? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let value = properties[kCGImagePropertyOrientation as String] as? NSNumber
        else { return nil }
        return CGImagePropertyOrientation(rawValue: value.uint32Value)
    }

    /// Decodes a working-resolution copy no larger than `workingLongEdge` (when smaller than
    /// native), also returning the photograph's true upright natural dimensions so desktop editors
    /// avoid pinning 400–960 MB float32 copies per open photo while preserving exact natural size
    /// and full-resolution export/zoom on demand.
    /// `rawExposureEV` is added to a camera RAW's decode (`RawDecode.Recipe.exposureEV`).
    /// When `measureCameraBrightness` is true and the file is a camera RAW, `cameraBrightnessEV`
    /// is measured directly from the already-decoded linear working buffer with zero extra demosaic.
    public static func decodeWorking(url: URL, workingLongEdge: Int,
                                     correctsLens: Bool? = nil,
                                     rawExposureEV: Float = 0,
                                     measureCameraBrightness: Bool = false) throws
        -> (scene: SceneImage, naturalWidth: Int, naturalHeight: Int) {
        try autoreleasepool {
            let path = url.path
            let isRaw = RawDecode.isRaw(url: url)
            let declaredHeadroom = isRaw ? nil : GainMapHeadroom.declared(url: url)
            let context = isRaw
                ? CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!,
                                      .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
                : CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
            defer {
            context.clearCaches()
            #if os(macOS)
            context.reclaimResources()
            #endif
        }
            var image: CIImage?
            var sceneKelvin: Float?
            var sceneChromaticity: SIMD2<Float>?
            var contentHeadroom: Float = 1
            var cameraSensor: CameraSensorObservation?
            var associatedEXRColor: CIImage?
            var rawFilter: CIRAWFilter?
            var naturalWidth = 0
            var naturalHeight = 0
            if isRaw {
                guard let raw = CIRAWFilter(imageURL: url) else {
                    throw Failure(description: "Could not read raw file: \(path)")
                }
                rawFilter = raw
                let white = raw.neutralChromaticity
                let xy = SIMD2<Float>(Float(white.x), Float(white.y))
                if xy.x > 0 && xy.y > 0 && xy.x + xy.y < 1 {
                    sceneChromaticity = xy
                }
                sceneKelvin = raw.neutralTemperature > 0 ? raw.neutralTemperature : nil
                RawDecode.configure(raw, recipe: RawDecode.Recipe(targetLongEdge: nil,
                                                                  correctsLens: correctsLens,
                                                                  exposureEV: rawExposureEV))
                if let nativeOut = raw.outputImage {
                    naturalWidth = Int(nativeOut.extent.width.rounded())
                    naturalHeight = Int(nativeOut.extent.height.rounded())
                }
                if workingLongEdge > 0, max(naturalWidth, naturalHeight) > workingLongEdge {
                    RawDecode.configure(raw, recipe: RawDecode.Recipe(targetLongEdge: workingLongEdge,
                                                                      correctsLens: correctsLens,
                                                                      exposureEV: rawExposureEV))
                }
                let cameraIdentity = RawDecode.cameraIdentity(url: url)
                image = raw.outputImage
                // Core Image already fits its matrix to the shot's light: the pixels stand.
                cameraSensor = CameraProfileCorrection.sensorObservation(
                    camera: cameraIdentity,
                    sceneKelvin: sceneKelvin,
                    decoderMatrix: image.flatMap(RawDecode.cameraMatrix(of:)))
            } else {
                associatedEXRColor = associatedOpenEXRColor(url: url)
                image = readWhole(tiff: url)
                if image == nil, #available(macOS 14.0, *) {
                    image = CIImage(contentsOf: url, options: [.expandToHDR: true])
                }
                if image == nil {
                    image = CIImage(contentsOf: url)
                }
                if #available(macOS 14.0, *),
                   ProcessedHDRExposure.isEligible(isRaw: isRaw, declaredHeadroom: declaredHeadroom),
                   let hdr = image,
                   let reference = CIImage(contentsOf: url, options: [.toneMapHDRtoSDR: true]) {
                    let gain = ProcessedHDRExposure.referenceGain(
                        expandedHDR: hdr, sdrReference: reference, context: context)
                    image = ProcessedHDRExposure.applying(gain, to: hdr)
                }
                if #available(macOS 15.0, iOS 18.0, *), let decoded = image {
                    contentHeadroom = max(1, decoded.contentHeadroom)
                }
                if contentHeadroom <= 1, let declaredHeadroom {
                    contentHeadroom = declaredHeadroom
                }
            }
            let hdrTransfer = isRaw ? nil : GainMapHeadroom.transfer(url: url)
            if let hdrTransfer { contentHeadroom = hdrTransfer.sceneHeadroom }
            guard var ci = image else {
                throw Failure(description: "Could not read image: \(path)")
            }
            if !isRaw, let orientation = orientation(of: url), orientation != .up {
                ci = ci.oriented(orientation)
                ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.minX,
                                                          y: -ci.extent.minY))
            }
            if naturalWidth <= 0 || naturalHeight <= 0 {
                naturalWidth = Int(ci.extent.width.rounded())
                naturalHeight = Int(ci.extent.height.rounded())
            }
            // Don't downsample EXRs with separate associated color channel (rare & keeps exact parity).
            if associatedEXRColor == nil, workingLongEdge > 0,
               max(ci.extent.width, ci.extent.height) > CGFloat(workingLongEdge) + 0.5 {
                ci = ImageResampling.downsample(ci, longEdge: workingLongEdge)
                if ci.extent.minX != 0 || ci.extent.minY != 0 {
                    ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.minX,
                                                              y: -ci.extent.minY))
                }
            }
            let width = Int(ci.extent.width.rounded()), height = Int(ci.extent.height.rounded())
            guard width > 0, height > 0, ci.extent.isInfinite == false else {
                throw Failure(description: "Image has no finite extent: \(path)")
            }
            guard let space = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020) else {
                throw Failure(description: "No extended linear Rec.2020 color space available")
            }
            var rgba = [Float](repeating: 0, count: width * height * 4)
            rgba.withUnsafeMutableBytes { buffer in
                context.render(ci, toBitmap: buffer.baseAddress!, rowBytes: width * 16,
                               bounds: ci.extent, format: .RGBAf, colorSpace: space)
            }
            if let associatedEXRColor,
               Int(associatedEXRColor.extent.width.rounded()) == width,
               Int(associatedEXRColor.extent.height.rounded()) == height {
                var alpha = [Float](repeating: 1, count: width * height)
                for pixel in 0..<(width * height) { alpha[pixel] = rgba[pixel * 4 + 3] }
                rgba.withUnsafeMutableBytes { buffer in
                    context.render(associatedEXRColor, toBitmap: buffer.baseAddress!,
                                   rowBytes: width * 16, bounds: associatedEXRColor.extent,
                                   format: .RGBAf, colorSpace: space)
                }
                for pixel in 0..<(width * height) { rgba[pixel * 4 + 3] = alpha[pixel] }
            }
            if hdrTransfer != nil {
                for pixel in 0..<(width * height) {
                    let scene = GainMapHeadroom.Transfer.sceneLight(SIMD3(
                        rgba[pixel * 4], rgba[pixel * 4 + 1], rgba[pixel * 4 + 2]))
                    rgba[pixel * 4] = scene.x
                    rgba[pixel * 4 + 1] = scene.y
                    rgba[pixel * 4 + 2] = scene.z
                }
            }
            let measuredCameraEV: Float? = (isRaw && measureCameraBrightness)
                ? RawDecode.cameraBrightnessEV(linearRec2020: rgba, width: width, height: height,
                                               url: url, filter: rawFilter) + rawExposureEV
                : nil
            return (
                SceneImage(rgba: rgba, width: width, height: height, sceneKelvin: sceneKelvin,
                           sceneChromaticity: sceneChromaticity, contentHeadroom: contentHeadroom,
                           cameraSensor: cameraSensor,
                           cameraBrightnessEV: measuredCameraEV),
                naturalWidth,
                naturalHeight
            )
        }
    }

    /// `targetLongEdge` demosaics a RAW no larger than needed for that size (`RawDecode`), as
    /// the Mac app's previews do; other files decode whole.
    /// `correctsLens` false leaves out Core Image's lens correction of a camera RAW; nil keeps
    /// Core Image's own choice. `rawExposureEV` is added to a camera RAW's decode
    /// (`RawDecode.Recipe.exposureEV`). When `measureCameraBrightness` is true and the file is a
    /// camera RAW, `cameraBrightnessEV` is measured from the decoded linear pixels.
    public static func decode(url: URL, targetLongEdge: Int? = nil,
                              correctsLens: Bool? = nil,
                              rawExposureEV: Float = 0,
                              measureCameraBrightness: Bool = false) throws -> SceneImage {
        let path = url.path
        let isRaw = RawDecode.isRaw(url: url)
        let declaredHeadroom = isRaw ? nil : GainMapHeadroom.declared(url: url)
        // A camera RAW renders through the context the Mac app decodes it with (`FilmRender`'s:
        // linear Rec.2020 working space in full float), whose demosaic lands a few hundredths of a
        // percent away from the software renderer's.
        let context = isRaw
            ? CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!,
                                  .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
            : CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        defer {
            context.clearCaches()
            #if os(macOS)
            context.reclaimResources()
            #endif
        }
        var image: CIImage?
        var sceneKelvin: Float?
        var sceneChromaticity: SIMD2<Float>?
        var contentHeadroom: Float = 1
        var cameraSensor: CameraSensorObservation?
        var associatedEXRColor: CIImage?
        var rawFilter: CIRAWFilter?
        if isRaw {
            guard let raw = CIRAWFilter(imageURL: url) else {
                throw Failure(description: "Could not read raw file: \(path)")
            }
            rawFilter = raw
            // Decode at the file's complete as-shot white once. Edits change the spectral lamp.
            let white = raw.neutralChromaticity
            let xy = SIMD2<Float>(Float(white.x), Float(white.y))
            if xy.x > 0 && xy.y > 0 && xy.x + xy.y < 1 {
                sceneChromaticity = xy
            }
            sceneKelvin = raw.neutralTemperature > 0 ? raw.neutralTemperature : nil
            RawDecode.configure(raw, recipe: RawDecode.Recipe(targetLongEdge: targetLongEdge,
                                                              correctsLens: correctsLens,
                                                              exposureEV: rawExposureEV))
            let cameraIdentity = RawDecode.cameraIdentity(url: url)
            image = raw.outputImage
            // Core Image already fits its matrix to the shot's light: the pixels stand.
            cameraSensor = CameraProfileCorrection.sensorObservation(
                camera: cameraIdentity,
                sceneKelvin: sceneKelvin,
                decoderMatrix: image.flatMap(RawDecode.cameraMatrix(of:)))
        } else {
            associatedEXRColor = associatedOpenEXRColor(url: url)
            image = readWhole(tiff: url)
            if image == nil, #available(macOS 14.0, *) {
                image = CIImage(contentsOf: url, options: [.expandToHDR: true])
            }
            if image == nil {
                image = CIImage(contentsOf: url)
            }
            // Share the apps' eligibility rule and compare full-source renditions before crop or
            // resize.
            if #available(macOS 14.0, *),
               ProcessedHDRExposure.isEligible(isRaw: isRaw, declaredHeadroom: declaredHeadroom),
               let hdr = image,
               let reference = CIImage(contentsOf: url, options: [.toneMapHDRtoSDR: true]) {
                let gain = ProcessedHDRExposure.referenceGain(
                    expandedHDR: hdr, sdrReference: reference, context: context)
                image = ProcessedHDRExposure.applying(gain, to: hdr)
            }
            // The declared range, the app's rule exactly (`FilmRender.scene`): the decoded image's
            // own statement once the processed-HDR exposure is taken out of it, when the platform
            // reports one, and the file's own — a gain map's stated ceiling, or the fixed one an
            // HLG/PQ container stands for — when a declaring file decodes to a neutral report.
            // Raw never declares: its above-white light is the negative's own path and is not
            // rolled.
            if #available(macOS 15.0, iOS 18.0, *), let decoded = image {
                contentHeadroom = max(1, decoded.contentHeadroom)
            }
            if contentHeadroom <= 1, let declaredHeadroom {
                contentHeadroom = declaredHeadroom
            }
        }
        // An HLG or PQ file decodes as display light; its range is the scene's, stated by its transfer.
        let hdrTransfer = isRaw ? nil : GainMapHeadroom.transfer(url: url)
        if let hdrTransfer { contentHeadroom = hdrTransfer.sceneHeadroom }
        guard var ci = image else {
            throw Failure(description: "Could not read image: \(path)")
        }
        // Upright as the apps show it: a camera's orientation tag turns the pixels (RAW decodes
        // upright already).
        if !isRaw, let orientation = orientation(of: url), orientation != .up {
            ci = ci.oriented(orientation)
            ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.minX,
                                                      y: -ci.extent.minY))
        }
        let width = Int(ci.extent.width.rounded()), height = Int(ci.extent.height.rounded())
        guard width > 0, height > 0, ci.extent.isInfinite == false else {
            throw Failure(description: "Image has no finite extent: \(path)")
        }
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020) else {
            throw Failure(description: "No extended linear Rec.2020 color space available")
        }
        var rgba = [Float](repeating: 0, count: width * height * 4)
        rgba.withUnsafeMutableBytes { buffer in
            context.render(ci, toBitmap: buffer.baseAddress!, rowBytes: width * 16,
                           bounds: ci.extent, format: .RGBAf, colorSpace: space)
        }
        if let associatedEXRColor,
           Int(associatedEXRColor.extent.width.rounded()) == width,
           Int(associatedEXRColor.extent.height.rounded()) == height {
            var alpha = [Float](repeating: 1, count: width * height)
            for pixel in 0..<(width * height) { alpha[pixel] = rgba[pixel * 4 + 3] }
            rgba.withUnsafeMutableBytes { buffer in
                context.render(associatedEXRColor, toBitmap: buffer.baseAddress!,
                               rowBytes: width * 16, bounds: associatedEXRColor.extent,
                               format: .RGBAf, colorSpace: space)
            }
            for pixel in 0..<(width * height) { rgba[pixel * 4 + 3] = alpha[pixel] }
        }
        if hdrTransfer != nil {
            for pixel in 0..<(width * height) {
                let scene = GainMapHeadroom.Transfer.sceneLight(SIMD3(
                    rgba[pixel * 4], rgba[pixel * 4 + 1], rgba[pixel * 4 + 2]))
                rgba[pixel * 4] = scene.x
                rgba[pixel * 4 + 1] = scene.y
                rgba[pixel * 4 + 2] = scene.z
            }
        }
        let measuredCameraEV: Float? = (isRaw && measureCameraBrightness)
            ? RawDecode.cameraBrightnessEV(linearRec2020: rgba, width: width, height: height,
                                           url: url, filter: rawFilter) + rawExposureEV
            : nil
        return SceneImage(rgba: rgba, width: width, height: height, sceneKelvin: sceneKelvin,
                          sceneChromaticity: sceneChromaticity, contentHeadroom: contentHeadroom,
                          cameraSensor: cameraSensor,
                          cameraBrightnessEV: measuredCameraEV)
    }
}
#endif
