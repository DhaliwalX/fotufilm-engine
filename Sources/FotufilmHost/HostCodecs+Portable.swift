#if canImport(CFotufilmCodecs) && !canImport(ImageIO)
import CFotufilmCodecs
import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

/// Photographs through the portable codecs (`Sources/CFotufilmCodecs`: libjpeg-turbo, libpng,
/// libtiff, LibRaw, OpenEXR, libheif and lcms2), for hosts without Core Image and ImageIO. They
/// decode as `SceneImage` does on the Mac: associated linear Rec. 2020, upright, RAW at its
/// as-shot white with the camera profile correction. HDR gain maps and PQ/HLG files read as SDR.
enum PortableCodecs {
    struct Decoded {
        var rgba: [Float]
        var width: Int
        var height: Int
        var isRAW: Bool
        var contentHeadroom: Float
        var sceneKelvin: Float?
        /// A RAW's as-shot white (CIE x and y), and the matrix its channels balanced on that
        /// white were mixed into Rec. 2020 with, nine values by rows; nil where unknown.
        var white: [Float]?
        var cameraMatrix: [Float]?
        /// Whether that matrix was already fitted to the shot's light, as a DNG's is.
        var cameraMatrixFollowsLight = false
        var camera: CameraIdentity?
        var cameraSensor: CameraSensorObservation?
        var lensShot: LensShot?
        var sensorFrame: SensorFrame?
        /// The Exif record an export carries (`ffc_encode`).
        var exif: Data?
        var summary: HostCaptureSummary?

        /// Fits a RAW developed with one fixed matrix to the shot's light, for a camera with
        /// measured sensitivities, and states the whole matrix its pixels were made with.
        mutating func applyCameraProfile() {
            var matrix = cameraMatrix
            if !cameraMatrixFollowsLight,
               let corrected = CameraProfileCorrection.resolve(camera: camera, sceneKelvin: sceneKelvin) {
                CameraProfileCorrection.apply(corrected.matrix, toRGBA: &rgba)
                matrix = matrix.map { CameraProfileCorrection.compose(corrected.matrix, with: $0) }
            }
            cameraSensor = CameraProfileCorrection.sensorObservation(
                camera: camera, sceneKelvin: sceneKelvin, decoderMatrix: matrix)
        }
    }

    static func decode(_ url: URL, options: UInt32, rawLongEdge: Int = 0) throws -> Decoded {
        var image = ffc_image()
        var message = [CChar](repeating: 0, count: 512)
        guard ffc_decode(url.path, options, UInt32(clamping: rawLongEdge), &image, &message,
                         message.count) == 0 else {
            throw HostEngine.Failure(description: String(cString: message))
        }
        defer { ffc_image_free(&image) }
        return decoded(image)
    }

    /// A camera RAW delivered no longer than `longEdge` on its long side (0 for its own size),
    /// reduced from the demosaic before the float picture is made, with the photograph's own
    /// upright size; nil when the file is not a RAW.
    static func decodeRAW(_ url: URL, longEdge: Int) throws
        -> (decoded: Decoded, width: Int, height: Int)? {
        var image = ffc_image()
        var message = [CChar](repeating: 0, count: 512)
        var width: UInt32 = 0, height: UInt32 = 0
        // The editor's own limits are the device's: these only admit any file a camera writes.
        var limits = ffc_raw_limits(max_file_bytes: 4 << 30, max_sensor_pixels: 400_000_000,
                                    max_working_bytes: 1 << 50)
        switch ffc_decode_raw(url.path, UInt32(FFC_DECODE_SCENE), UInt32(clamping: longEdge),
                              &limits, &image, &width, &height, &message, message.count) {
        case Int32(FFC_RAW_OK): break
        case Int32(FFC_RAW_UNSUPPORTED): return nil
        default: throw HostEngine.Failure(description: String(cString: message))
        }
        defer { ffc_image_free(&image) }
        return (decoded(image), Int(width), Int(height))
    }

    private static func decoded(_ image: ffc_image) -> Decoded {
        let count = Int(image.width) * Int(image.height) * 4
        let capture = image.capture
        let make = text(capture.make), model = text(capture.model)
        let lensModel = text(capture.lens_model)
        var decoded = Decoded(
            rgba: Array(UnsafeBufferPointer(start: image.rgba, count: count)),
            width: Int(image.width), height: Int(image.height), isRAW: image.is_raw != 0,
            contentHeadroom: max(1, image.content_headroom),
            sceneKelvin: image.as_shot_kelvin > 0 ? image.as_shot_kelvin : nil,
            camera: make.isEmpty || model.isEmpty ? nil : CameraIdentity(make: make, model: model))
        if !lensModel.isEmpty {
            decoded.lensShot = LensShot(
                lensModel: lensModel, lensMaker: text(capture.lens_make).nilIfEmpty,
                cameraModel: model.nilIfEmpty,
                focalLength: capture.focal_length > 0 ? capture.focal_length : nil,
                aperture: capture.f_number > 0 ? capture.f_number : nil,
                cropFactor: sensorFrame(capture)?.cropFactor)
        }
        if image.as_shot_x > 0, image.as_shot_y > 0 {
            decoded.white = [image.as_shot_x, image.as_shot_y]
        }
        let matrix = withUnsafeBytes(of: image.camera_matrix) { Array($0.bindMemory(to: Float.self)) }
        if matrix.contains(where: { $0 != 0 }) { decoded.cameraMatrix = matrix }
        decoded.cameraMatrixFollowsLight = image.camera_matrix_follows_light != 0
        decoded.sensorFrame = sensorFrame(capture)
        decoded.summary = HostCaptureSummary(
            make: make, model: model, lens: lensModel, focalLength: Double(capture.focal_length),
            focalLength35: Double(capture.focal_length_35mm), fNumber: Double(capture.f_number),
            exposureTime: capture.exposure_time, iso: Double(capture.iso))
        if let exif = capture.exif, capture.exif_length > 0 {
            decoded.exif = Data(bytes: exif, count: capture.exif_length)
        }
        return decoded
    }

    /// The frame the camera exposed, from the same records `SensorFrame.read` asks ImageIO for.
    private static func sensorFrame(_ capture: ffc_capture) -> SensorFrame? {
        let width = Int(capture.stored_width), height = Int(capture.stored_height)
        guard width > 0, height > 0 else { return nil }
        var focalPlane: SensorFrame?
        if capture.focal_plane_x_resolution > 0, capture.focal_plane_y_resolution > 0,
           capture.focal_plane_unit > 0 {
            focalPlane = SensorFrame.focalPlane(
                xResolution: capture.focal_plane_x_resolution,
                yResolution: capture.focal_plane_y_resolution,
                unit: Int(capture.focal_plane_unit), pixelWidth: width, pixelHeight: height)
        }
        var equivalentFocal: SensorFrame?
        if capture.focal_length > 0, capture.focal_length_35mm > 0 {
            equivalentFocal = SensorFrame.equivalentFocal(
                focalLengthMM: Double(capture.focal_length),
                equivalent35mmMM: Double(capture.focal_length_35mm),
                pixelWidth: width, pixelHeight: height)
        }
        return SensorFrame.measured(focalPlane: focalPlane, equivalentFocal: equivalentFocal)
    }

    private static func text<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// The editor's photographs: RAW with its camera profile, as `CoreImageDecoder` opens them.
struct PortableImageDecoder: HostImageDecoder {
    func decode(_ url: URL) throws -> HostImage {
        #if os(Android)
        if let image = try Self.working(url) { return image }
        #endif
        return try Self.decode(url, options: UInt32(FFC_DECODE_SCENE))
    }

    /// A photograph opened for editing measures Camera Brightness on its already-decoded linear
    /// Rec. 2020 buffer via LibRaw's embedded preview (Linux, Windows, Android).
    func decodePhotograph(_ url: URL) throws -> HostImage {
        let image = try decode(url)
        guard image.isRAW else { return image }
        let (w, h) = image.workingSize
        let pixels = image.scene(width: w, height: h)
        var ev: Float = 0.88
        var error = [CChar](repeating: 0, count: 256)
        let rc = url.path.withCString { cPath in
            pixels.withUnsafeBufferPointer { buf in
                ffc_raw_camera_brightness(cPath, buf.baseAddress, UInt32(w), UInt32(h),
                                          &ev, &error, error.count)
            }
        }
        if rc == 0, ev.isFinite {
            image.cameraBrightnessEV = ev
        }
        return image
    }

    /// With FFC_DECODE_SENSOR_AREA, a RAW's whole visible sensor area, for RAW Corrections off;
    /// LibRaw corrects no lens either way.
    private static func decode(_ url: URL, options: UInt32) throws -> HostImage {
        let scene = try Self.scene(url, rawLongEdge: 0, options: options)
        let image = HostImage(rgba: scene.rgba, width: scene.width, height: scene.height,
                              contentHeadroom: scene.contentHeadroom)
        image.lensShot = scene.lensShot
        image.captureMetadata = scene.exif.map { ["exif": $0] }
        image.captureSummary = scene.summary
        image.sensorFrame = scene.sensorFrame
        image.cameraSensor = scene.cameraSensor
        image.isRAW = scene.isRAW
        if scene.isRAW {
            image.decodeReduced = { longEdge in
                let reduced = try Self.scene(url, rawLongEdge: longEdge, options: options)
                return (reduced.rgba, reduced.width, reduced.height)
            }
            if options & UInt32(FFC_DECODE_SENSOR_AREA) == 0 {
                image.decodeUncorrected = { [weak image] in
                    let uncorrected = try Self.decode(url, options: options | UInt32(FFC_DECODE_SENSOR_AREA))
                    uncorrected.cameraBrightnessEV = image?.cameraBrightnessEV
                    return uncorrected
                }
            }
        }
        return image
    }

    #if os(Android)
    /// A phone holds a camera RAW as the iPhone does: decoded once no longer than the editor's
    /// working edge, the iPhone's preview ceiling (`PreviewViewport.baseLongEdgeCeiling`), and again
    /// only for what that cannot cover, an export. Held whole, a 61-megapixel RAW is a gigabyte of
    /// floats, and its decode twice that.
    static let workingLongEdge = 2560

    private static func working(_ url: URL) throws -> HostImage? {
        guard let raw = try rawScene(url, longEdge: workingLongEdge) else { return nil }
        let scene = raw.decoded
        let image = HostImage(working: scene.rgba, width: scene.width, height: scene.height,
                              naturalWidth: raw.width, naturalHeight: raw.height,
                              contentHeadroom: scene.contentHeadroom)
        image.lensShot = scene.lensShot
        image.captureMetadata = scene.exif.map { ["exif": $0] }
        image.captureSummary = scene.summary
        image.sensorFrame = scene.sensorFrame
        image.cameraSensor = scene.cameraSensor
        image.isRAW = true
        let natural = max(raw.width, raw.height)
        image.decodeLarger = { longEdge in
            guard let larger = try rawScene(url, longEdge: longEdge >= natural ? 0 : longEdge) else {
                throw HostEngine.Failure(description: "This RAW file is not supported.")
            }
            return (larger.decoded.rgba, larger.decoded.width, larger.decoded.height)
        }
        return image
    }

    private static func rawScene(_ url: URL, longEdge: Int) throws
        -> (decoded: PortableCodecs.Decoded, width: Int, height: Int)? {
        guard var raw = try PortableCodecs.decodeRAW(url, longEdge: longEdge) else { return nil }
        raw.decoded.applyCameraProfile()
        return raw
    }
    #endif

    private static func scene(_ url: URL, rawLongEdge: Int,
                              options: UInt32 = UInt32(FFC_DECODE_SCENE)) throws -> PortableCodecs.Decoded {
        var scene = try PortableCodecs.decode(url, options: options, rawLongEdge: rawLongEdge)
        if scene.isRAW { scene.applyCameraProfile() }
        return scene
    }
}

/// Scanned negatives as `CoreImageScanDecoder` reads them: a camera RAW with no exposure or
/// profile of its own, anything else through its colour profile or as linear samples.
struct PortableScanDecoder: HostScanDecoder {
    func decodeScan(_ url: URL) throws -> HostImage {
        // An untagged scan is the scanner's raw output: its samples are linear light.
        let scan = try PortableCodecs.decode(
            url, options: UInt32(FFC_DECODE_SCAN) | UInt32(FFC_DECODE_LINEAR_SAMPLES))
        guard scan.width <= 40000, scan.height <= 40000,
              scan.width * scan.height <= 150_000_000 else {
            throw HostEngine.Failure(description: "This negative could not be decoded. Try an "
                                     + "unadjusted TIFF or a supported camera RAW file.")
        }
        let image = HostImage(rgba: scan.rgba, width: scan.width, height: scan.height,
                              contentHeadroom: 1)
        image.scanSource = NegativeScanCapture(camera: scan.camera, kelvin: scan.sceneKelvin,
                                              white: scan.white, matrix: scan.cameraMatrix)
        image.lensShot = scan.lensShot
        image.captureSummary = scan.summary
        return image
    }

    func decodeExposure(_ url: URL) throws -> (rgba: [Float], width: Int, height: Int) {
        let exposure = try PortableCodecs.decode(
            url, options: UInt32(FFC_DECODE_SCAN) | UInt32(FFC_DECODE_EXPOSURE)
                | UInt32(FFC_DECODE_LINEAR_SAMPLES))
        return (exposure.rgba, exposure.width, exposure.height)
    }

    func measureLight(_ url: URL) throws -> NegativeLightFrame {
        let photo = try PortableCodecs.decode(url, options: UInt32(FFC_DECODE_SCAN))
        var srgb = photo.rgba
        for i in 0..<(photo.width * photo.height) {
            let rgb = AutomaticNegativeScan.rec2020ToSRGB(
                SIMD3(srgb[i * 4], srgb[i * 4 + 1], srgb[i * 4 + 2]))
            for c in 0..<3 { srgb[i * 4 + c] = rgb[c] }
        }
        return try NegativeLightFrame(linearSRGB: srgb, width: photo.width, height: photo.height)
    }
}

private extension StillColorSpace {
    /// The space as `ffc_encode` names it.
    var codec: Int32 {
        switch self {
        case .displayP3: return Int32(FFC_COLOR_DISPLAY_P3)
        case .sRGB: return Int32(FFC_COLOR_SRGB)
        case .adobeRGB: return Int32(FFC_COLOR_ADOBE_RGB)
        case .proPhotoRGB: return Int32(FFC_COLOR_PROPHOTO_RGB)
        }
    }
}

/// Stills through `CFotufilmCodecs` plus pure-Swift HDR masters (OpenEXR 16f/32f, 32-bit float
/// TIFF, 16-bit cICP PQ/HLG PNG, ISO 21496-1 / Ultra HDR JPEG, and AVIF/HEIC when libheif encodes).
struct PortableStillEncoder: HostStillEncoder {
    var types: [String] {
        let candidates: [String] = ["image/png", "image/jpeg", "image/tiff", "image/heic", "image/avif"]
        var list = candidates.filter { ffc_can_encode($0) != 0 }
        list.append("image/x-exr")
        return list
    }
    var writesHDR: Bool { true }

    func write(_ still: HostStill, type: String, quality: Double, to url: URL) throws
        -> (width: Int, height: Int) {
        let drawsFrame = still.frame != nil
        let still = try PixelFrameCompositor.framed(still)
        if let hdrLinear = still.hdrLinear {
            switch type {
            case "image/x-exr":
                let data = OpenEXRWriter.encode(
                    linearDisplayP3: hdrLinear, width: still.width, height: still.height,
                    depth: still.exrDepth, gamut: still.hdrGamut)
                try data.write(to: url, options: .atomic)
                return (still.width, still.height)
            case "image/tiff":
                let data = Float32TIFFWriter.encode(
                    linearDisplayP3: hdrLinear, width: still.width, height: still.height,
                    gamut: still.hdrGamut)
                try data.write(to: url, options: .atomic)
                return (still.width, still.height)
            case "image/png":
                // Encode 16-bit BT.2100 PQ/HLG via libpng, then inject PNG 3rd Edition cICP + mDCv/cLLi.
                let encoded16 = Self.encodeHDR16(hdrLinear, width: still.width, height: still.height,
                                                 transfer: still.hdrTransfer)
                let tmpURL = url.deletingLastPathComponent()
                    .appendingPathComponent(".fotufilm-hdr-\(UUID().uuidString).png")
                defer { try? FileManager.default.removeItem(at: tmpURL) }
                try Self.encodePortableRaw(encoded16, bits: 16, type: "image/png",
                                           still: still, quality: quality, to: tmpURL)
                let rawPNG = try Data(contentsOf: tmpURL)
                let stats = hdrLinear.withUnsafeBufferPointer {
                    HDRMasteringStats.measure(linearDisplayP3: $0, width: still.width, height: still.height)
                }
                let hdrPNG = PNGCICPWriter.ensureHDRChunks(in: rawPNG, transfer: still.hdrTransfer, stats: stats)
                try hdrPNG.write(to: url, options: .atomic)
                return (still.width, still.height)
            case "image/jpeg":
                // Portable ISO 21496-1 / Ultra HDR MPF JPEG gain map!
                // A frame is drawn in each rendition, not rolled off from the HDR one.
                let sdrLinear = drawsFrame ? Self.linear(still.pixels) : HDRFilmicDelivery.makeMatchedSDRBase(
                    fromHDRLinearDisplayP3: hdrLinear, width: still.width, height: still.height,
                    sdrRollOff: 0.5, sdrTrimEV: 0)
                let (gmRGB, meta) = ISO21496GainMap.compute(
                    sdrLinearDisplayP3: sdrLinear, hdrLinearDisplayP3: hdrLinear,
                    width: still.width, height: still.height,
                    targetHeadroomStops: still.hdrHeadroomStops)
                let priURL = url.deletingLastPathComponent()
                    .appendingPathComponent(".fotufilm-pri-\(UUID().uuidString).jpg")
                let gmURL = url.deletingLastPathComponent()
                    .appendingPathComponent(".fotufilm-gm-\(UUID().uuidString).jpg")
                defer {
                    try? FileManager.default.removeItem(at: priURL)
                    try? FileManager.default.removeItem(at: gmURL)
                }
                try writeSDR(still, type: "image/jpeg", quality: quality, to: priURL)
                var gmRGBA = [UInt8](repeating: 255, count: still.width * still.height * 4)
                for i in 0..<(still.width * still.height) {
                    gmRGBA[i * 4] = gmRGB[i * 3]
                    gmRGBA[i * 4 + 1] = gmRGB[i * 3 + 1]
                    gmRGBA[i * 4 + 2] = gmRGB[i * 3 + 2]
                }
                try Self.encodePortableRaw8(gmRGBA, type: "image/jpeg", still: still, quality: 0.90, to: gmURL)
                guard let packaged = ISO21496GainMap.packageJPEG(
                    primaryJPEG: try Data(contentsOf: priURL),
                    gainMapJPEG: try Data(contentsOf: gmURL),
                    metadata: meta) else {
                    throw HostEngine.Failure(description: "Could not package ISO 21496-1 JPEG gain map.")
                }
                try packaged.write(to: url, options: .atomic)
                return (still.width, still.height)
            default:
                break
            }
        }
        return try writeSDR(still, type: type, quality: quality, to: url)
    }

    private func writeSDR(_ still: HostStill, type: String, quality: Double, to url: URL) throws
        -> (width: Int, height: Int) {
        guard ffc_can_encode(type) != 0 else {
            throw HostEngine.Failure(description: "This host cannot write \(type).")
        }
        let exif = still.metadata == .strip ? nil : still.capture?["exif"] as? Data
        let keepLocation: Int32 = still.metadata == .preserve ? 1 : 0
        var message = [CChar](repeating: 0, count: 512)
        let status: Int32 = (exif ?? Data()).withUnsafeBytes { record in
            let bytes = record.bindMemory(to: UInt8.self)
            func encode(_ pixels: UnsafeRawBufferPointer, bits: Int32) -> Int32 {
                ffc_encode(url.path, type, pixels.baseAddress, bits, UInt32(still.width),
                           UInt32(still.height), Float(quality), still.colorSpace.codec, bytes.baseAddress,
                           bytes.count, keepLocation, &message, message.count)
            }
            switch still.pixels {
            case .display8(let pixels): return pixels.withUnsafeBytes { encode($0, bits: 8) }
            case .display16(let pixels): return pixels.withUnsafeBytes { encode($0, bits: 16) }
            }
        }
        guard status == 0 else {
            throw HostEngine.Failure(description: String(cString: message))
        }
        return (still.width, still.height)
    }

    private static func linear(_ pixels: HostStill.Pixels) -> [Float] {
        switch pixels {
        case let .display8(pixels): return pixels.map { ColorScience.srgbToLinear(Float($0) / 255) }
        case let .display16(pixels): return pixels.map { ColorScience.srgbToLinear(Float($0) / 65535) }
        }
    }

    private static func encodeHDR16(_ linearDisplayP3: [Float], width: Int, height: Int,
                                    transfer: HDRTransferFunction) -> [UInt16] {
        var out = [UInt16](repeating: 65535, count: width * height * 4)
        for i in 0..<(width * height) {
            let rgb = SIMD3<Float>(
                linearDisplayP3[i * 4].isFinite ? linearDisplayP3[i * 4] : 0,
                linearDisplayP3[i * 4 + 1].isFinite ? linearDisplayP3[i * 4 + 1] : 0,
                linearDisplayP3[i * 4 + 2].isFinite ? linearDisplayP3[i * 4 + 2] : 0
            )
            let code = transfer == .pq
                ? FilmOutputConversion.encodePQFromDisplayP3(rgb)
                : FilmOutputConversion.encodeBT2100HLGFromDisplayP3(rgb)
            out[i * 4] = UInt16((min(max(code.x, 0), 1) * 65535 + 0.5).rounded(.down))
            out[i * 4 + 1] = UInt16((min(max(code.y, 0), 1) * 65535 + 0.5).rounded(.down))
            out[i * 4 + 2] = UInt16((min(max(code.z, 0), 1) * 65535 + 0.5).rounded(.down))
        }
        return out
    }

    private static func encodePortableRaw(_ pixels: [UInt16], bits: Int32, type: String,
                                          still: HostStill, quality: Double, to url: URL) throws {
        let exif = still.metadata == .strip ? nil : still.capture?["exif"] as? Data
        let keepLocation: Int32 = still.metadata == .preserve ? 1 : 0
        var message = [CChar](repeating: 0, count: 512)
        let status: Int32 = (exif ?? Data()).withUnsafeBytes { record in
            let bytes = record.bindMemory(to: UInt8.self)
            return pixels.withUnsafeBytes {
                ffc_encode(url.path, type, $0.baseAddress, bits, UInt32(still.width),
                           UInt32(still.height), Float(quality), StillColorSpace.displayP3.codec, bytes.baseAddress,
                           bytes.count, keepLocation, &message, message.count)
            }
        }
        guard status == 0 else {
            throw HostEngine.Failure(description: String(cString: message))
        }
    }

    private static func encodePortableRaw8(_ pixels: [UInt8], type: String,
                                           still: HostStill, quality: Double, to url: URL) throws {
        var message = [CChar](repeating: 0, count: 512)
        let status: Int32 = pixels.withUnsafeBytes {
            ffc_encode(url.path, type, $0.baseAddress, 8, UInt32(still.width),
                       UInt32(still.height), Float(quality), StillColorSpace.displayP3.codec, nil, 0, 0, &message, message.count)
        }
        guard status == 0 else {
            throw HostEngine.Failure(description: String(cString: message))
        }
    }
}
#endif
