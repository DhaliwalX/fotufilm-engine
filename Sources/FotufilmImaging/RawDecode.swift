import Foundation

#if canImport(CoreImage)
import CoreImage
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import simd
#endif

#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// How a camera raw file is turned into the scene the emulsion is exposed to.
public enum RawDecode {

    /// A complete, reproducible RAW development request. Call sites choose a recipe instead of
    /// relying on mutable `CIRAWFilter` defaults that may vary between platforms.
    public struct Recipe: Equatable, Sendable {
        public var neutralKelvin: Float?
        public var targetLongEdge: Int?
        /// Nil preserves the decoder's lens-correction choice.
        public var correctsLens: Bool?
        /// Core Image's HDR expansion of the decode. It changes nothing on a Bayer file, but on an
        /// Apple ProRAW it multiplies the highlights far past the light the file recorded: an
        /// iPhone 16 Pro frame whose ceiling is 2^BaselineExposure ≈ 22× white decoded to 3,700×
        /// at 2, and the halation fed on it. Zero keeps the recorded radiance.
        public var extendedDynamicRangeAmount: Float
        public var recoversHighlights: Bool
        /// How much of the sensor's noise to take out, from none at 0 to all that can be at 1.
        /// `usualNoiseRemoval` is what the decoder sees fit for the file.
        public var noiseRemoval: Float
        /// Stops of light added to the whole decode, as a plain gain on the linear scene. Zero is
        /// the sensor's own level, which a camera's picture of the same file sits about a stop
        /// above (`cameraBrightnessEV`).
        public var exposureEV: Float

        public init(neutralKelvin: Float? = nil,
                    targetLongEdge: Int? = nil,
                    correctsLens: Bool? = nil,
                    extendedDynamicRangeAmount: Float = 0,
                    recoversHighlights: Bool = true,
                    noiseRemoval: Float = usualNoiseRemoval,
                    exposureEV: Float = 0) {
            precondition(neutralKelvin?.isFinite ?? true,
                         "RAW neutral temperature must be finite")
            precondition(targetLongEdge.map { $0 > 0 } ?? true,
                         "RAW target edge must be positive")
            precondition(extendedDynamicRangeAmount.isFinite
                         && extendedDynamicRangeAmount >= 0,
                         "RAW dynamic-range amount must be finite and nonnegative")
            precondition(exposureEV.isFinite, "RAW exposure must be finite")
            precondition((0...1).contains(noiseRemoval), "RAW noise removal must be from 0 to 1")
            self.neutralKelvin = neutralKelvin
            self.targetLongEdge = targetLongEdge
            self.correctsLens = correctsLens
            self.extendedDynamicRangeAmount = extendedDynamicRangeAmount
            self.recoversHighlights = recoversHighlights
            self.noiseRemoval = noiseRemoval
            self.exposureEV = exposureEV
        }
    }

    /// All of the noise in the colours, and most of it in the brightness.
    public static let usualNoiseRemoval: Float = 0.7

    /// The two of three pictures, with none, the usual part and all of the noise taken out, that
    /// one with `amount` taken out lies between, and how far it is from the first to the second.
    /// Mixing those costs nothing beside developing the file again for each amount.
    public static func noiseSteps(for amount: Float) -> (from: Float, to: Float, share: Float) {
        let amount = min(1, max(0, amount))
        return amount <= usualNoiseRemoval
            ? (0, usualNoiseRemoval, amount / usualNoiseRemoval)
            : (usualNoiseRemoval, 1, (amount - usualNoiseRemoval) / (1 - usualNoiseRemoval))
    }

    /// How far a camera's own picture of a RAW sits above the linear decode when the file carries
    /// no picture to measure: the level Apple's default rendering of the same files puts mid-grey
    /// at, 0.88 ± 0.03 stops across Sony, Nikon, Fujifilm, Canon and iPhone files.
    public static let typicalCameraBrightnessEV: Float = 0.88

    /// Physically plausible Camera Brightness adjustment range in stops. Allows negative offsets
    /// (such as high-ISO frames where the RAW decoder sits above the camera's own rendering) up
    /// to +2.5 stops (such as Fuji DR400 / Sony DRO / Canon Highlight Tone Priority).
    public static let cameraBrightnessRange: ClosedRange<Float> = -1.5...2.5

    /// Canonical inverse camera OOTF anchored identically at mid-grey (T(0.18) = 0.18) with
    /// system contrast gamma 1.30: maps display-linear luminance `y` in (0, 1) back to the
    /// scene-linear luminance that produced it through a standard photographic S-curve.
    ///
    /// At `y = 0.18`, `inverseCameraOOTF(0.18) == 0.18` exactly (zero model bias when midtones
    /// are present), while accurately compensating for the camera's shadow toe on low-key scenes
    /// and highlight shoulder on high-key scenes.
    @inlinable
    public static func inverseCameraOOTF(_ displayLuminance: Float) -> Float {
        let midGrey: Float = 0.18
        let invGamma: Float = 1.0 / 1.30
        let y = min(max(displayLuminance, 1e-5), 0.999)
        let ratio = (y * (1 - midGrey)) / (midGrey * (1 - y))
        return midGrey * pow(ratio, invGamma)
    }

    /// Strips solid near-black letterbox/pillarbox borders (up to 25% per edge) from an
    /// interleaved RGBA linear buffer before quantile estimation so 4:3/16:9 embedded thumbnails
    /// never skew the luminance distribution.
    public static func stripBlackBorders(rgba: [Float], width: Int, height: Int) -> [Float] {
        guard width >= 16, height >= 16, rgba.count >= width * height * 4 else { return rgba }
        let threshold: Float = 0.001
        func rowHasContent(_ y: Int) -> Bool {
            let base = y * width * 4
            for x in 0..<width {
                let p = base + x * 4
                if max(rgba[p], max(rgba[p + 1], rgba[p + 2])) > threshold { return true }
            }
            return false
        }
        func colHasContent(_ x: Int, top: Int, bottom: Int) -> Bool {
            for y in top...bottom {
                let p = (y * width + x) * 4
                if max(rgba[p], max(rgba[p + 1], rgba[p + 2])) > threshold { return true }
            }
            return false
        }
        var top = 0, bottom = height - 1
        while top < height / 4 && !rowHasContent(top) { top += 1 }
        while bottom > height * 3 / 4 && !rowHasContent(bottom) { bottom -= 1 }
        var left = 0, right = width - 1
        while left < width / 4 && !colHasContent(left, top: top, bottom: bottom) { left += 1 }
        while right > width * 3 / 4 && !colHasContent(right, top: top, bottom: bottom) { right -= 1 }
        let cw = right - left + 1, ch = bottom - top + 1
        guard cw < width || ch < height else { return rgba }
        var cropped = [Float]()
        cropped.reserveCapacity(cw * ch * 4)
        for y in top...bottom {
            let start = (y * width + left) * 4
            cropped.append(contentsOf: rgba[start..<(start + cw * 4)])
        }
        return cropped
    }

    private static func weightedMedian(_ items: [(value: Float, weight: Float)]) -> Float {
        let sorted = items.sorted { $0.value < $1.value }
        let total = sorted.reduce(Float(0)) { $0 + $1.weight }
        guard total > 0 else { return 0 }
        let half = total * 0.5
        var acc: Float = 0
        for item in sorted {
            acc += item.weight
            if acc >= half { return item.value }
        }
        return sorted.last?.value ?? 0
    }

    /// Stops between a linear RAW decode and the camera's rendering of the same picture, from the
    /// CIE luminances of both, each over the whole frame in any order.
    ///
    /// Samples a dense quantile grid over [3%, 97%], inverts the canonical photographic camera
    /// OOTF (`inverseCameraOOTF`) across all well-exposed display luminances [0.012, 0.82], and
    /// computes a mid-grey-centered Gaussian-weighted median with a weighted MAD dispersion check.
    ///
    /// - When `camera` matches `linear` 1:1 across the frame: returns `0` if `isLinearDNG` is true
    ///   (an already display-referred Linear DNG such as a Lightroom export, which must not be
    ///   lifted), or `nil` for a Bayer CFA file whose converter wrote an un-tone-mapped linear
    ///   preview.
    /// - Returns `nil` when fewer than 4 quantiles carry valid luminance, when dispersion exceeds
    ///   0.65 stops (mismatched or unrelated preview), or when the estimate falls outside
    ///   `cameraBrightnessRange`.
    public static func cameraBrightnessEV(
        linear: [Float], camera: [Float], isLinearDNG: Bool = false
    ) -> Float? {
        guard linear.count >= 256, camera.count >= 256 else { return nil }
        let scene = linear.sorted(), rendered = camera.sorted()
        let steps = 48
        let midGrey: Float = 0.18
        let sigma: Float = 0.85
        var rawDiffs: [Float] = []
        rawDiffs.reserveCapacity(steps)
        var samples: [(value: Float, weight: Float)] = []
        samples.reserveCapacity(steps)

        for i in 0..<steps {
            let q = 0.03 + 0.94 * Float(i) / Float(steps - 1)
            let lin = scene[min(scene.count - 1, Int(q * Float(scene.count - 1)))]
            let cam = rendered[min(rendered.count - 1, Int(q * Float(rendered.count - 1)))]
            guard lin.isFinite, cam.isFinite, lin > 1e-4 else { continue }
            if cam >= 0.015 && cam <= 0.88 {
                rawDiffs.append(log2(cam / lin))
            }
            guard cam >= 0.012 && cam <= 0.82 else { continue }
            let sceneFromCam = inverseCameraOOTF(cam)
            let stops = log2(sceneFromCam / lin)
            guard stops.isFinite else { continue }
            let dist = log2(cam / midGrey)
            let midWeight = exp(-0.5 * (dist / sigma) * (dist / sigma))
            let edgeWeight = min(1, min(q / 0.06, (1 - q) / 0.06))
            samples.append((stops, max(midWeight * edgeWeight, 1e-4)))
        }

        // Distinguish a 1:1 linear match: already display-referred Linear DNG -> 0 EV;
        // Bayer CFA RAW with a converter's un-rendered linear preview -> nil (not a camera render).
        if rawDiffs.count >= 8 {
            let sortedRaw = rawDiffs.sorted()
            let medRaw = sortedRaw[sortedRaw.count / 2]
            let madRaw = sortedRaw.map { abs($0 - medRaw) }.sorted()[sortedRaw.count / 2]
            if abs(medRaw) < 0.08 && madRaw < 0.05 {
                return isLinearDNG ? 0 : nil
            }
        }

        guard samples.count >= 4 else { return nil }
        let median = weightedMedian(samples)
        let mad = weightedMedian(samples.map { (abs($0.value - median), $0.weight) })
        guard mad <= 0.65, cameraBrightnessRange.contains(median) else { return nil }
        return median
    }

    /// Samples area-averaged CIE luminance Y directly from an already-decoded linear Rec.2020 RGBA
    /// buffer onto a grid of up to `maxEdge` px on the long edge (zero extra RAW demosaic).
    /// Area-averaging up to 6×6 samples per cell before clamping suppresses high-ISO single-pixel
    /// shot noise so quantiles match downsampled camera previews even at ISO 12,800+.
    public static func sampleLuminances(
        linearRec2020 rgba: [Float], width: Int, height: Int, maxEdge: Int = 256
    ) -> [Float] {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return [] }
        let longEdge = max(width, height)
        let target = max(1, maxEdge)
        let sw = longEdge > target ? max(1, (width * target + longEdge / 2) / longEdge) : width
        let sh = longEdge > target ? max(1, (height * target + longEdge / 2) / longEdge) : height
        var out = [Float](repeating: 1e-6, count: sw * sh)
        let wR: Float = 0.2627002, wG: Float = 0.6779981, wB: Float = 0.0593017
        rgba.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for gy in 0..<sh {
                let y0 = (gy * height) / sh
                let y1 = max(y0 + 1, ((gy + 1) * height) / sh)
                let sy = max(1, (y1 - y0) / 6)
                for gx in 0..<sw {
                    let x0 = (gx * width) / sw
                    let x1 = max(x0 + 1, ((gx + 1) * width) / sw)
                    let sx = max(1, (x1 - x0) / 6)
                    var sum: Float = 0
                    var count = 0
                    var y = y0
                    while y < y1 {
                        let rowBase = y * width * 4
                        var x = x0
                        while x < x1 {
                            let p = rowBase + x * 4
                            let luma = wR * base[p] + wG * base[p + 1] + wB * base[p + 2]
                            if luma.isFinite {
                                sum += luma
                                count += 1
                            }
                            x += sx
                        }
                        y += sy
                    }
                    if count > 0 {
                        out[gy * sw + gx] = max(sum / Float(count), 1e-6)
                    }
                }
            }
        }
        return out
    }

#if canImport(CoreImage)

    /// What a raw file says about itself, read once.
    public struct Metadata: Sendable {
        /// Native pixel dimensions as the image will be delivered, before any geometry of ours.
        public var pixelSize: CGSize
        /// Decoder-reported capture light, carried without converting to UI coordinates.
        public var asShotKelvin: Float?
        public var asShotChromaticity: SIMD2<Float>?
        /// The body that took the picture, as far as the TIFF record names it — what the
        /// spectral profile store resolves against.
        public var camera: CameraIdentity?

        public init(pixelSize: CGSize, asShotKelvin: Float?,
                    camera: CameraIdentity? = nil, asShotChromaticity: SIMD2<Float>? = nil) {
            self.asShotChromaticity = asShotChromaticity
            self.pixelSize = pixelSize
            self.asShotKelvin = asShotKelvin
            self.camera = camera
        }
    }

    /// Whether `identifier` names a camera raw container.
    public static func isRawType(_ identifier: String) -> Bool {
        UTType(identifier)?.conforms(to: .rawImage) ?? false
    }

    /// Resolves the vendor-specific type a raw decoder requires from the labels an importer has.
    /// Abstract families such as `public.camera-raw-image` identify the kind but decode no pixels;
    /// a resource filename remains authoritative when PhotoKit reports only that family or TIFF.
    public static func concreteRawIdentifier(identifiers: [String],
                                             filenames: [String] = []) -> String? {
        for identifier in identifiers {
            guard let type = UTType(identifier), type != .rawImage,
                  type.conforms(to: .rawImage) else { continue }
            return type.identifier
        }
        for filename in filenames {
            let pathExtension = (filename as NSString).pathExtension
            guard !pathExtension.isEmpty,
                  let type = UTType(filenameExtension: pathExtension),
                  type != .rawImage, type.conforms(to: .rawImage) else { continue }
            return type.identifier
        }
        return nil
    }

    /// Whether these bytes are camera raw.
    public static func isRaw(data: Data, identifierHint: String? = nil) -> Bool {
        let sniffed = CGImageSourceCreateWithData(data as CFData, nil)
            .flatMap { CGImageSourceGetType($0) as String? }
        if let sniffed, isRawType(sniffed) { return true }
        guard sniffed == nil || sniffed == UTType.tiff.identifier else { return false }
        return identifierHint.map(isRawType) ?? false
    }

    /// Whether the file at `url` is camera raw.
    public static func isRaw(url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let identifier = CGImageSourceGetType(source) as String?
        else { return false }
        return isRawType(identifier)
    }

    /// Reads `data` as camera raw, or returns nil if it is not.
    public static func metadata(data: Data, identifierHint: String? = nil) -> Metadata? {
        guard isRaw(data: data, identifierHint: identifierHint) else { return nil }
        guard let filter = filter(data: data, identifierHint: identifierHint) else {
            guard let reading = reader?(data), let light = reading.light else { return nil }
            let isTurned = reading.orientation.rawValue >= 5
            return Metadata(
                pixelSize: CGSize(width: isTurned ? reading.height : reading.width,
                                  height: isTurned ? reading.width : reading.height),
                asShotKelvin: Float(light.kelvin),
                camera: cameraIdentity(data: data, identifierHint: identifierHint) ?? reading.camera,
                asShotChromaticity: SIMD2(Float(light.white.x), Float(light.white.y)))
        }
        var read = metadata(of: filter)
        read.camera = cameraIdentity(data: data, identifierHint: identifierHint)
        return read
    }

    /// The camera the file's TIFF record names, for profile resolution. Nil when the record
    /// is absent or empty — the caller falls back to the colorimetric path, it does not guess.
    ///
    /// A TIFF-based raw's bytes alone can open as a plain TIFF that names no camera, so a type
    /// the importer knows the file by is tried first, as `filter` tries it.
    public static func cameraIdentity(data: Data, identifierHint: String? = nil) -> CameraIdentity? {
        if let identifierHint,
           let named = cameraIdentity(source: CGImageSourceCreateWithData(
               data as CFData, [kCGImageSourceTypeIdentifierHint: identifierHint] as CFDictionary)) {
            return named
        }
        return cameraIdentity(source: CGImageSourceCreateWithData(data as CFData, nil))
    }

    /// What the file records of its shot, as ImageIO's property dictionaries, read under the type
    /// the importer knows it by where that says more: a TIFF-based raw's bytes alone can open as
    /// a plain TIFF that records nothing.
    public static func properties(data: Data, identifierHint: String? = nil) -> [String: Any]? {
        func read(_ options: CFDictionary?) -> [String: Any]? {
            CGImageSourceCreateWithData(data as CFData, options)
                .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] }
        }
        if let identifierHint,
           let named = read([kCGImageSourceTypeIdentifierHint: identifierHint] as CFDictionary),
           named[kCGImagePropertyExifDictionary as String] != nil {
            return named
        }
        return read(nil)
    }

    /// The same record read off a file on disk, for the CLI path.
    public static func cameraIdentity(url: URL) -> CameraIdentity? {
        cameraIdentity(source: CGImageSourceCreateWithURL(url as CFURL, nil))
    }

    private static func cameraIdentity(source: CGImageSource?) -> CameraIdentity? {
        guard let source,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let tiff = properties[kCGImagePropertyTIFFDictionary]
                as? [CFString: Any] else { return nil }
        func trimmed(_ key: CFString) -> String? {
            guard let value = tiff[key] as? String else { return nil }
            let cut = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return cut.isEmpty ? nil : cut
        }
        guard let make = trimmed(kCGImagePropertyTIFFMake),
              let model = trimmed(kCGImagePropertyTIFFModel) else { return nil }
        return CameraIdentity(make: make, model: model)
    }

    /// A raw filter for these bytes, with the hint tried and then dropped.
    ///
    /// A wrong hint does not fail — it answers. `CIRAWFilter` returns a live object whose
    /// `nativeSize` is (0, 0), whose output extent is empty, and which says it supports no lens
    /// correction. Measured on macOS and iOS 27 against the same Sony ARW: its own
    /// `com.sony.arw-raw-image` opens 7008x4672, while the bare `public.camera-raw-image` family,
    /// the bare extension, and nil all open nothing. So a filter that measures nothing is treated
    /// here as no filter, which is the only thing that lets the drop below actually happen.
    public static func filter(data: Data, identifierHint: String?) -> CIRAWFilter? {
        if let identifierHint,
           let filter = CIRAWFilter(imageData: data, identifierHint: identifierHint),
           filter.nativeSize != .zero {
            return filter
        }
        guard let dropped = CIRAWFilter(imageData: data, identifierHint: nil),
              dropped.nativeSize != .zero else { return nil }
        return dropped
    }

    private static func metadata(of filter: CIRAWFilter) -> Metadata {
        let native = filter.nativeSize
        let size: CGSize
        switch filter.orientation {
        case .leftMirrored, .right, .rightMirrored, .left:
            size = CGSize(width: native.height, height: native.width)
        default:
            size = native
        }
        let white = filter.neutralChromaticity
        let xy = SIMD2<Float>(Float(white.x), Float(white.y))
        let kelvin = filter.neutralTemperature
        return Metadata(pixelSize: size, asShotKelvin: kelvin > 0 ? kelvin : nil,
                        asShotChromaticity: xy.x > 0 && xy.y > 0 && xy.x + xy.y < 1 ? xy : nil)
    }

    /// Decodes `data` scene-referred using an explicit development recipe.
    public static func image(data: Data,
                             identifierHint: String? = nil,
                             recipe: Recipe) -> CIImage? {
        guard let filter = filter(data: data, identifierHint: identifierHint)
        else { return nil }
        configure(filter, recipe: recipe)
        return filter.outputImage
    }

    /// Shared lightweight context for reading embedded preview luminances without allocating a
    /// new Metal CIContext on every RAW open.
    private static let measurementContext: CIContext = {
        var options: [CIContextOption: Any] = [
            .cacheIntermediates: false,
            .workingFormat: CIFormat.RGBAf,
        ]
        if let linearSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) {
            options[.workingColorSpace] = linearSRGB
        }
        return CIContext(options: options)
    }()

    private static let brightnessSampleEdge = 256

    /// What Core Image would make of a camera RAW, for an app that develops the file with a decoder
    /// of its own. Followed, the two pictures have the same colours, brightness and framing, and
    /// either can stand in for the other.
    public struct Development: Equatable, Sendable {
        /// The picture's size on the sensor, before its turn upright.
        public var width: Int
        public var height: Int
        public var orientation: CGImagePropertyOrientation
        /// Gains for the camera's red, green and blue, green's at one.
        public var balance: [Float]
        /// Balanced camera RGB to linear Rec. 2020, nine values by rows (`cameraMatrix`).
        public var matrix: [Float]
        /// The file's samples without light, and at the light that becomes `gain`, out of 65535. A
        /// decoder that unpacks the file to another scale has to bring these to it.
        public var black: Float
        public var white: Float
        public var gain: Float
        /// Whether lines are straightened, and the lens's dark corners brightened.
        public var correctsLens: Bool
        public var brightensCorners: Bool
        public var recoversHighlights: Bool
        /// Whether places brighter than the file could record may come out brighter than its white, as
        /// bright as the decoder reckons they were. Only a decoder of the app's own can.
        public var rebuildsHighlights = false
        /// As in `Recipe`.
        public var noiseRemoval: Float
        /// Whether the picture will be brightened so much that noise shows which otherwise wouldn't,
        /// and a decoder that leaves a little alone should take it out as well.
        public var isBrightened = false
        /// Whether the file is a picture the camera made of several readings, as an iPhone's ProRAW is.
        public var isProcessed = false
        /// The size the picture is wanted at, as in `Recipe`: a larger one is reduced by the caller.
        public var targetLongEdge: Int?
        /// Whether the picture goes into a finished print, at whatever size, and is worth the
        /// decoder's best work. A preview is wanted soon.
        public var isFinal: Bool

        /// Reads the steps Core Image's picture is made of; nil without exactly one of each.
        init?(description: String, size: CGSize, orientation: CGImagePropertyOrientation,
              baselineExposure: Float, correctsLens: Bool, recipe: Recipe) {
            guard let camera = cameraColour(description: description),
                  let range = values(after: "range=", in: description)?.first, range > 0,
                  let blacks = values(after: "black=[", in: description), !blacks.isEmpty
            else { return nil }
            width = Int(size.width.rounded())
            height = Int(size.height.rounded())
            self.orientation = orientation
            (matrix, balance) = camera
            black = blacks.reduce(0, +) / Float(blacks.count) * 65535
            white = black + 65535 / range
            gain = exp2(baselineExposure)
            self.correctsLens = correctsLens
            brightensCorners = RawDecode.brightensCorners(description: description)
            recoversHighlights = recipe.recoversHighlights
            noiseRemoval = recipe.noiseRemoval
            targetLongEdge = recipe.targetLongEdge
            isFinal = recipe.targetLongEdge == nil
        }

        /// The same for a file that only the app's own decoder reads.
        init?(reading: Reading, recipe: Recipe) {
            guard reading.width > 0, reading.height > 0, reading.white > reading.black,
                  let light = reading.light else { return nil }
            width = reading.width
            height = reading.height
            orientation = reading.orientation
            balance = reading.balance
            matrix = light.matrix.flatMap { [$0.x, $0.y, $0.z] }
            black = reading.black
            white = reading.white
            gain = exp2(reading.baselineExposure)
            correctsLens = reading.straightens && recipe.correctsLens != false
            brightensCorners = reading.brightensCorners && recipe.correctsLens != false
            recoversHighlights = recipe.recoversHighlights
            noiseRemoval = recipe.noiseRemoval
            targetLongEdge = recipe.targetLongEdge
            isFinal = recipe.targetLongEdge == nil
            isProcessed = reading.isProcessed
        }

        /// Whether the two differ in nothing but size and `isFinal`.
        public func isSamePicture(as other: Development) -> Bool {
            var same = self
            same.targetLongEdge = other.targetLongEdge
            same.isFinal = other.isFinal
            return same == other
        }

        /// Whether a picture made this way will do where `other` is asked for: the same one, as
        /// large or larger, and no preview for a finished print.
        public func serves(_ other: Development) -> Bool {
            guard isSamePicture(as: other), isFinal || !other.isFinal else { return false }
            guard let targetLongEdge else { return true }
            return other.targetLongEdge.map { $0 <= targetLongEdge } ?? false
        }
    }

    /// Develops a camera RAW in Core Image's place, before `Recipe.exposureEV`: extended linear
    /// Rec. 2020, upright, with its corner at the origin, at `targetLongEdge` or larger. Nil leaves
    /// the file to Core Image.
    public typealias Developer = @Sendable (_ data: Data, _ development: Development) -> Picture?

    /// What such a decoder made.
    public struct Picture {
        public var image: CIImage
        /// Whether it took noise out.
        public var isClean: Bool

        public init(image: CIImage, isClean: Bool) {
            self.image = image
            self.isClean = isClean
        }
    }

    /// What an app's own decoder reads in a camera RAW, enough to develop one that Core Image doesn't
    /// open, or whose steps it doesn't state.
    public struct Reading {
        /// The picture's size on the sensor, before its turn upright.
        public var width: Int
        public var height: Int
        public var orientation: CGImagePropertyOrientation
        public var camera: CameraIdentity?
        /// Gains for the camera's red, green and blue, green's at one, that make the shot's white
        /// neutral.
        public var balance: [Float]
        /// From XYZ to the camera's channels, nine values by rows, each for light of a temperature.
        public var colours: [(kelvin: Double, cameraFromXYZ: [Double])]
        /// The samples without light, and at the sensor's white.
        public var black: Float
        public var white: Float
        public var baselineExposure: Float
        /// Whether the file knows how to straighten lines, and how to brighten the lens's corners.
        public var straightens: Bool
        public var brightensCorners: Bool
        /// As in `Development`.
        public var isProcessed: Bool

        public init(width: Int, height: Int, orientation: CGImagePropertyOrientation,
                    camera: CameraIdentity?, balance: [Float],
                    colours: [(kelvin: Double, cameraFromXYZ: [Double])], black: Float, white: Float,
                    baselineExposure: Float, straightens: Bool, brightensCorners: Bool,
                    isProcessed: Bool = false) {
            self.width = width
            self.height = height
            self.orientation = orientation
            self.camera = camera
            self.balance = balance
            self.colours = colours
            self.black = black
            self.white = white
            self.baselineExposure = baselineExposure
            self.straightens = straightens
            self.brightensCorners = brightensCorners
            self.isProcessed = isProcessed
        }

        /// The shot's white as CIE x and y and its temperature, and balanced camera RGB to linear
        /// Rec. 2020 by rows. Between two temperatures the camera's matrix goes by their reciprocals.
        var light: (white: SIMD2<Double>, kelvin: Double, matrix: [SIMD3<Float>])? {
            let colours = colours.filter { $0.cameraFromXYZ.count == 9 && $0.kelvin > 0 }
                .sorted { $0.kelvin < $1.kelvin }
            guard let warm = colours.first, let cool = colours.last, balance.count == 3,
                  balance.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
            func rows(_ m: [Double]) -> simd_double3x3 {
                simd_double3x3(rows: (0..<3).map { SIMD3(m[$0 * 3], m[$0 * 3 + 1], m[$0 * 3 + 2]) })
            }
            let neutral = SIMD3(1 / Double(balance[0]), 1 / Double(balance[1]), 1 / Double(balance[2]))
            var kelvin = 5000.0
            for _ in 0..<30 {
                let share = warm.kelvin == cool.kelvin ? 0
                    : min(1, max(0, (1 / kelvin - 1 / cool.kelvin) / (1 / warm.kelvin - 1 / cool.kelvin)))
                let camera = share * rows(warm.cameraFromXYZ) + (1 - share) * rows(cool.cameraFromXYZ)
                guard abs(camera.determinant) > 1e-6 else { return nil }
                let xyz = camera.inverse * neutral, sum = xyz.x + xyz.y + xyz.z
                let xy = SIMD2(xyz.x / sum, xyz.y / sum)
                guard xyz.y > 0, xy.x > 0.05, xy.y > 0.05, xy.x + xy.y < 0.95 else { return nil }
                // McCamy's temperature of a white near daylight's and a lamp's.
                let n = (xy.x - 0.3320) / (0.1858 - xy.y)
                let next = min(25000, max(1500, ((449 * n + 3525) * n + 6823.3) * n + 5520.33))
                if abs(next - kelvin) < 1 {
                    return RawDecode.balanced(cameraFromXYZ: camera, white: xyz / xyz.y)
                        .map { (xy, next, $0) }
                }
                kelvin = next
            }
            return nil
        }
    }

    /// Reads a camera RAW that Core Image doesn't open, or a ProRAW, for `developer`; nil for one that
    /// it can't develop either.
    public typealias Reader = @Sendable (_ data: Data) -> Reading?

    nonisolated(unsafe) private static var installedReader: Reader?

    /// The app's own, asked for a ProRAW and where Core Image opens nothing; nil for none.
    public static var reader: Reader? {
        get { developerLock.withLock { installedReader } }
        set { developerLock.withLock { installedReader = newValue } }
    }

    private static let developerLock = NSLock()
    nonisolated(unsafe) private static var installedDeveloper: Developer?

    /// The app's own decoder, asked before Core Image; nil for none.
    public static var developer: Developer? {
        get { developerLock.withLock { installedDeveloper } }
        set { developerLock.withLock { installedDeveloper = newValue } }
    }

    /// How Core Image would develop `data` by `recipe`; nil where it does not say, and for a chosen
    /// neutral. A ProRAW has no sensor's steps for Core Image to state. All that it does to one follows
    /// from the file, so that is read by the app's own `reader`.
    public static func development(data: Data, identifierHint: String? = nil,
                                   recipe: Recipe) -> Development? {
        guard recipe.neutralKelvin == nil, recipe.extendedDynamicRangeAmount == 0 else { return nil }
        guard let filter = filter(data: data, identifierHint: identifierHint) else {
            return reader?(data).flatMap { Development(reading: $0, recipe: recipe) }
        }
        if filter.isLocalToneMapSupported {
            return reader?(data).flatMap { Development(reading: $0, recipe: recipe) }
        }
        var whole = recipe
        whole.targetLongEdge = nil
        whole.noiseRemoval = usualNoiseRemoval
        whole.exposureEV = 0
        configure(filter, recipe: whole)
        guard let image = filter.outputImage, filter.baselineExposure.isFinite else { return nil }
        return Development(
            description: image.debugDescription, size: filter.nativeSize,
            orientation: filter.orientation, baselineExposure: filter.baselineExposure,
            correctsLens: filter.isLensCorrectionSupported && filter.isLensCorrectionEnabled,
            recipe: recipe)
    }

    /// Whether Core Image undoes the lens's dark corners: by a map, by a table, or by powers of the
    /// radius, which are all zero where the camera was told not to.
    fileprivate static func brightensCorners(description: String) -> Bool {
        if description.contains("GainMapParametric") {
            return values(after: "k=[", in: description)?.contains { $0 != 0 } ?? true
        }
        return description.contains("GainMap") || description.contains("vignetteCorrection")
    }

    /// The numbers a description gives `name`; nil unless it gives them once. macOS 27 puts a
    /// space before a name, and iPadOS 26 only the comma that ends what is before it.
    fileprivate static func values(after name: String, in description: String) -> [Float]? {
        let found = [" ", ","].flatMap {
            description.components(separatedBy: $0 + name).dropFirst()
        }
        guard found.count == 1 else { return nil }
        return found[0].prefix { "0123456789.e-+ ".contains($0) }
            .split(separator: " ").compactMap { Float($0) }
    }

    /// The matrix Core Image developed a camera RAW with: camera RGB balanced on the shot's white
    /// to linear Rec. 2020, nine values by rows, each row adding up to one. Core Image fits it to
    /// the shot's light and states it nowhere but in the description of its image, before or after
    /// geometry and scaling. Nil when the description does not hold exactly one such matrix.
    public static func cameraMatrix(of image: CIImage) -> [Float]? {
        cameraMatrix(description: image.debugDescription)
    }

    /// The step reads `color_matrix r=(…) g=(…) b=(…)` under the conversion from linear Adobe RGB
    /// that its result is in. It takes the camera's unbalanced channels, so the white that comes out
    /// neutral is where its inverse sends (1, 1, 1). An exposure gain is a diagonal step beside it.
    static func cameraMatrix(description: String) -> [Float]? {
        cameraColour(description: description)?.matrix
    }

    /// That matrix, and the gains that balance the camera's channels for it.
    fileprivate static func cameraColour(description: String) -> (matrix: [Float], balance: [Float])? {
        // Core Image drops the names of its colour spaces once an app has left the screen and come
        // back, and now and then without that. This step has always had this one where there was a
        // name. Between nameless spaces the conversions around an exposure gain cancel, and the
        // gain is left standing on the matrix.
        guard let step = try? NSRegularExpression(
            pattern: #"colormatch "(?:Adobe RGB \(1998\) Linearized[^"\n]*)?"_to_workingspace[^\n]*\n(?:\s*color_matrix r=\((\S+) 0 0 0\) g=\(0 \1 0 0\) b=\(0 0 \1 0\)[^\n]*\n)*\s*color_matrix r=\(([^)]*)\) g=\(([^)]*)\) b=\(([^)]*)\)"#),
              let anyStep = try? NSRegularExpression(
                pattern: #"color_matrix r=\(([^)]*)\) g=\(([^)]*)\) b=\(([^)]*)\)"#)
        else { return nil }
        let text = description as NSString
        func matrices(_ expression: NSRegularExpression) -> [[Double]] {
            expression.matches(in: description, range: NSRange(location: 0, length: text.length))
                .compactMap { match in
                    let rows = (1...3).map { row in
                        text.substring(with: match.range(at: match.numberOfRanges - 4 + row))
                            .split(separator: " ").compactMap { Double($0) }
                    }
                    guard rows.allSatisfy({ $0.count == 4 }) else { return nil }
                    let m = rows.flatMap { $0.prefix(3) }
                    // Only a mix of channels is a camera's matrix.
                    return [1, 2, 3, 5, 6, 7].contains { m[$0] != 0 } ? m : nil
                }
        }
        // Another mixing step anywhere would leave this one short of the whole matrix.
        guard matrices(anyStep).count == 1, let m = matrices(step).first else { return nil }

        let c0 = m[4] * m[8] - m[5] * m[7], c1 = m[5] * m[6] - m[3] * m[8]
        let c2 = m[3] * m[7] - m[4] * m[6]
        let determinant = m[0] * c0 + m[1] * c1 + m[2] * c2
        guard determinant.isFinite, abs(determinant) > 1e-6 else { return nil }
        let white = [
            (c0 + (m[2] * m[7] - m[1] * m[8]) + (m[1] * m[5] - m[2] * m[4])) / determinant,
            (c1 + (m[0] * m[8] - m[2] * m[6]) + (m[2] * m[3] - m[0] * m[5])) / determinant,
            (c2 + (m[1] * m[6] - m[0] * m[7]) + (m[0] * m[4] - m[1] * m[3])) / determinant,
        ]
        guard white.allSatisfy({ $0 > 0.02 && $0 < 50 }) else { return nil }
        let matrix = (0..<9).map { index in
            let row = index / 3, column = index % 3
            let mixed = (0..<3).reduce(0.0) {
                $0 + adobeRGBToRec2020[row * 3 + $1] * m[$1 * 3 + column]
            }
            return Float(mixed * white[column])
        }
        return (matrix, white.map { Float(white[1] / $0) })
    }

    /// Core Image's matrices for the camera of `data` at the two lights a camera is calibrated for,
    /// whatever light the shot was taken in: between them it blends by the shot's temperature, as
    /// `DualIlluminantMatrices.matrix(cct:)` does. Read off its images where they state a matrix.
    /// An Apple camera's ProRAW does not; it is a DNG, and Core Image goes by the matrices in it.
    /// Nil for a camera calibrated under one light only: the second says nothing the first does not.
    public static func calibration(data: Data, identifierHint: String? = nil)
        -> DualIlluminantMatrices? {
        guard let filter = filter(data: data, identifierHint: identifierHint) else { return nil }
        func stated(_ kelvin: Float) -> [SIMD3<Float>]? {
            configure(filter, recipe: Recipe(neutralKelvin: kelvin))
            return filter.outputImage.flatMap(cameraMatrix(of:)).map { m in
                (0..<3).map { SIMD3(m[$0 * 3], m[$0 * 3 + 1], m[$0 * 3 + 2]) }
            }
        }
        if let daylight = stated(DualIlluminantMatrices.daylightKelvin),
           let tungsten = stated(DualIlluminantMatrices.tungstenKelvin) {
            return calibration(tungsten: tungsten, daylight: daylight)
        }
        let properties = properties(data: data, identifierHint: identifierHint)
        return (properties?[kCGImagePropertyDNGDictionary as String] as? [String: Any])
            .flatMap(calibration(dng:))
    }

    /// The same from a DNG's own ColorMatrix1 and ColorMatrix2, where those are for standard light A
    /// and D65 and nothing else in the file has a say.
    static func calibration(dng: [String: Any]) -> DualIlluminantMatrices? {
        func numbers(_ key: CFString) -> [Double]? {
            (dng[key as String] as? [NSNumber])?.map(\.doubleValue)
        }
        guard (dng[kCGImagePropertyDNGCalibrationIlluminant1 as String] as? NSNumber)?.intValue == 17,
              (dng[kCGImagePropertyDNGCalibrationIlluminant2 as String] as? NSNumber)?.intValue == 21,
              dng[kCGImagePropertyDNGForwardMatrix1 as String] == nil,
              dng[kCGImagePropertyDNGCameraCalibration1 as String] == nil,
              let lamp = numbers(kCGImagePropertyDNGColorMatrix1), lamp.count == 9,
              let day = numbers(kCGImagePropertyDNGColorMatrix2), day.count == 9 else { return nil }
        func rows(_ m: [Double]) -> simd_double3x3 {
            simd_double3x3(rows: (0..<3).map { SIMD3(m[$0 * 3], m[$0 * 3 + 1], m[$0 * 3 + 2]) })
        }
        guard let tungsten = balanced(cameraFromXYZ: rows(lamp), white: lampWhite),
              let daylight = balanced(cameraFromXYZ: rows(day), white: dayWhite) else { return nil }
        return calibration(tungsten: tungsten, daylight: daylight)
    }

    /// The pair, unless the tungsten one is what the daylight one alone comes to under a lamp.
    private static func calibration(tungsten: [SIMD3<Float>], daylight: [SIMD3<Float>])
        -> DualIlluminantMatrices? {
        let toRec2020 = simd_double3x3(rows: daylight.map { SIMD3<Double>($0) })
        guard abs(toRec2020.determinant) > 1e-6,
              let same = balanced(cameraFromXYZ: toRec2020.inverse * xyzToRec2020, white: lampWhite),
              zip(same, tungsten).contains(where: { simd_reduce_max(abs($0 - $1)) > 0.03 })
        else { return nil }
        return DualIlluminantMatrices(tungsten: tungsten, daylight: daylight)
    }

    /// Camera RGB balanced on `white` to linear Rec. 2020, by rows, for a camera that sees XYZ
    /// through `cameraFromXYZ`; the white is carried to D65 by Bradford.
    private static func balanced(cameraFromXYZ camera: simd_double3x3, white: SIMD3<Double>)
        -> [SIMD3<Float>]? {
        guard abs(camera.determinant) > 1e-6 else { return nil }
        let cones = simd_double3x3(diagonal: (bradford * dayWhite) / (bradford * white))
        let m = xyzToRec2020 * (bradford.inverse * cones * bradford) * camera.inverse
            * simd_double3x3(diagonal: camera * white)
        return (0..<3).map { SIMD3(Float(m[0][$0]), Float(m[1][$0]), Float(m[2][$0])) }
    }

    /// Standard light A and D65 as XYZ.
    private static let lampWhite = SIMD3(0.44758 / 0.40745, 1, 0.14497 / 0.40745)
    private static let dayWhite = SIMD3(0.3127 / 0.3290, 1, 0.3583 / 0.3290)

    private static let bradford = simd_double3x3(rows: [
        SIMD3(0.8951, 0.2664, -0.1614),
        SIMD3(-0.7502, 1.7135, 0.0367),
        SIMD3(0.0389, -0.0685, 1.0296),
    ])

    private static let xyzToRec2020 = simd_double3x3(rows: [
        SIMD3(1.716651188, -0.355670784, -0.253366281),
        SIMD3(-0.666684352, 1.616481237, 0.015768546),
        SIMD3(0.017639857, -0.042770613, 0.942103121),
    ])

    /// Linear Adobe RGB (1998) to linear Rec. 2020, both on D65.
    private static let adobeRGBToRec2020: [Double] = [
        0.877333842, 0.077493707, 0.045172452,
        0.096622591, 0.891527320, 0.011850088,
        0.022921063, 0.043036685, 0.934042252,
    ]

    /// Whether the ImageIO properties describe a non-Apple Linear DNG (already demosaiced /
    /// potentially display-referred, such as a Lightroom export).
    private static func isNonAppleLinearDNG(source: CGImageSource, filter: CIRAWFilter?) -> Bool {
        if let filter, filter.isLocalToneMapSupported { return false }
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              props[kCGImagePropertyDNGDictionary] != nil else { return false }
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let make = (tiff?[kCGImagePropertyTIFFMake] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if make == "apple" { return false }
        return (props[kCGImagePropertyColorModel] as? String) == "RGB"
    }

    /// Reads linear CIE luminance of the camera's own embedded preview (never synthesizing one
    /// from the RAW), with uniform black letterbox/pillarbox borders stripped.
    private static func embeddedPreviewLuminances(source: CGImageSource) -> [Float]? {
        guard let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceThumbnailMaxPixelSize: brightnessSampleEdge * 2,
        ] as [CFString: Any] as CFDictionary) else { return nil }
        return luminances(of: CIImage(cgImage: preview), stripBorders: true)
    }

    /// Stops to add to an ALREADY-decoded linear Rec.2020 RAW scene so it opens as bright as the
    /// camera showed it (zero extra RAW demosaic).
    public static func cameraBrightnessEV(
        linearRec2020 rgba: [Float], width: Int, height: Int, url: URL,
        filter: CIRAWFilter? = nil
    ) -> Float {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let camera = embeddedPreviewLuminances(source: source) else {
            return typicalCameraBrightnessEV
        }
        let linear = sampleLuminances(linearRec2020: rgba, width: width, height: height,
                                      maxEdge: brightnessSampleEdge)
        let isLinear = isNonAppleLinearDNG(source: source, filter: filter)
        return cameraBrightnessEV(linear: linear, camera: camera, isLinearDNG: isLinear)
            ?? typicalCameraBrightnessEV
    }

    /// The same measurement against an already-decoded linear Rec.2020 buffer from in-memory bytes.
    public static func cameraBrightnessEV(
        linearRec2020 rgba: [Float], width: Int, height: Int,
        data: Data, identifierHint: String? = nil, filter: CIRAWFilter? = nil
    ) -> Float {
        let options = identifierHint.map { [kCGImageSourceTypeIdentifierHint: $0] as CFDictionary }
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let camera = embeddedPreviewLuminances(source: source) else {
            return typicalCameraBrightnessEV
        }
        let linear = sampleLuminances(linearRec2020: rgba, width: width, height: height,
                                      maxEdge: brightnessSampleEdge)
        let isLinear = isNonAppleLinearDNG(source: source, filter: filter)
        return cameraBrightnessEV(linear: linear, camera: camera, isLinearDNG: isLinear)
            ?? typicalCameraBrightnessEV
    }

    /// Stops to add to the linear decode of the RAW at `url` so it opens as bright as the camera
    /// showed it: measured against the picture the camera embedded in the file, or
    /// `typicalCameraBrightnessEV` where the file carries none that can be measured.
    public static func cameraBrightnessEV(url: URL) -> Float {
        guard let filter = CIRAWFilter(imageURL: url), filter.nativeSize != .zero else {
            return typicalCameraBrightnessEV
        }
        return cameraBrightnessEV(filter: filter,
                                  source: CGImageSourceCreateWithURL(url as CFURL, nil))
    }

    /// The same measurement of a RAW held in memory.
    public static func cameraBrightnessEV(data: Data, identifierHint: String? = nil) -> Float {
        let options = identifierHint.map { [kCGImageSourceTypeIdentifierHint: $0] as CFDictionary }
        let source = CGImageSourceCreateWithData(data as CFData, options)
        if let filter = filter(data: data, identifierHint: identifierHint) {
            return cameraBrightnessEV(filter: filter, source: source)
        }
        return cameraBrightnessEV(filter: nil, source: source) {
            development(data: data, identifierHint: identifierHint,
                        recipe: Recipe(targetLongEdge: brightnessSampleEdge))
                .flatMap { developer?(data, $0)?.image }
        }
    }

    /// `decoded` is asked for the picture where there is no filter to make it.
    private static func cameraBrightnessEV(
        filter: CIRAWFilter?, source: CGImageSource?, decoded: () -> CIImage? = { nil }
    ) -> Float {
        guard let source,
              let camera = embeddedPreviewLuminances(source: source) else {
            return typicalCameraBrightnessEV
        }
        if let filter { configure(filter, recipe: Recipe(targetLongEdge: brightnessSampleEdge)) }
        guard let decoded = filter.map(\.outputImage) ?? decoded(),
              let linear = luminances(of: decoded, stripBorders: false) else {
            return typicalCameraBrightnessEV
        }
        let isLinear = isNonAppleLinearDNG(source: source, filter: filter)
        return cameraBrightnessEV(linear: linear, camera: camera, isLinearDNG: isLinear)
            ?? typicalCameraBrightnessEV
    }

    /// Linear CIE luminance of `image` reduced to `brightnessSampleEdge`, one value per pixel.
    private static func luminances(of image: CIImage, stripBorders: Bool) -> [Float]? {
        let extent = image.extent
        guard !extent.isInfinite, extent.width >= 1, extent.height >= 1,
              let linearSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        let scale = min(1, CGFloat(brightnessSampleEdge) / max(extent.width, extent.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let width = Int(small.extent.width), height = Int(small.extent.height)
        guard width > 0, height > 0 else { return nil }
        var pixels = [Float](repeating: 0, count: width * height * 4)
        measurementContext.render(small, toBitmap: &pixels, rowBytes: width * 16,
                                  bounds: CGRect(x: small.extent.minX, y: small.extent.minY,
                                                 width: CGFloat(width), height: CGFloat(height)),
                                  format: .RGBAf, colorSpace: linearSRGB)
        let active = stripBorders
            ? stripBlackBorders(rgba: pixels, width: width, height: height)
            : pixels
        let count = active.count / 4
        return (0..<count).map {
            let luma = 0.2126 * active[$0 * 4] + 0.7152 * active[$0 * 4 + 1]
                + 0.0722 * active[$0 * 4 + 2]
            return max(luma.isFinite ? luma : 0, 1e-6)
        }
    }

    /// Applies the complete shared RAW-decoding policy.
    public static func configure(_ filter: CIRAWFilter, recipe: Recipe) {
        filter.exposure = recipe.exposureEV
        filter.boostAmount = 0
        filter.boostShadowAmount = 0
        // Core Image subtracts a black offset from some DNGs by default — 5 on an iPhone's native
        // Bayer file, 0 on its ProRAW — which pushes scene shadows below zero before the film
        // sees them. The scene is the sensor's linear light; the film supplies its own toe.
        filter.shadowBias = 0
        if filter.isLocalToneMapSupported { filter.localToneMapAmount = 0 }
        if filter.isContrastSupported { filter.contrastAmount = 0 }
        filter.isGamutMappingEnabled = false

        if let correctsLens = recipe.correctsLens, filter.isLensCorrectionSupported {
            filter.isLensCorrectionEnabled = correctsLens
        }

        if filter.isSharpnessSupported { filter.sharpnessAmount = 0 }
        if filter.isDetailSupported { filter.detailAmount = 0 }
        if recipe.noiseRemoval != usualNoiseRemoval {
            // Core Image's own amounts for the file are the usual ones.
            let (from, _, share) = noiseSteps(for: recipe.noiseRemoval)
            if filter.isLuminanceNoiseReductionSupported {
                let usual = filter.luminanceNoiseReductionAmount
                filter.luminanceNoiseReductionAmount = from == 0 ? usual * share
                    : usual + (1 - usual) * share
            }
            if filter.isColorNoiseReductionSupported, from == 0 {
                filter.colorNoiseReductionAmount *= share
            }
        }

        filter.extendedDynamicRangeAmount = recipe.extendedDynamicRangeAmount
        if #available(macOS 16, iOS 19, *) {
            if filter.isHighlightRecoverySupported {
                filter.isHighlightRecoveryEnabled = recipe.recoversHighlights
            }
        }

        if let neutralKelvin = recipe.neutralKelvin {
            // The live camera uses this same chromaticity, avoiding incompatible platform
            // temperature/tint conventions and retaining exactly one capture neutralization.
            let xy = WhiteBalance.chromaticity(kelvin: neutralKelvin, tint: 0)
            filter.neutralChromaticity = CGPoint(x: CGFloat(xy.x), y: CGFloat(xy.y))
        }

        if let targetLongEdge = recipe.targetLongEdge {
            filter.scaleFactor = scaleFactor(for: filter, targetLongEdge: targetLongEdge)
        }
    }

    public static func scaleFactor(for filter: CIRAWFilter, targetLongEdge: Int) -> Float {
        scaleFactor(nativeLongEdge: Float(max(filter.nativeSize.width,
                                              filter.nativeSize.height)),
                    targetLongEdge: targetLongEdge)
    }

#endif

    /// How much of the frame to ask the decoder for when the result is only going to be reduced to
    /// `targetLongEdge` anyway.
    public static func scaleFactor(nativeLongEdge: Float, targetLongEdge: Int) -> Float {
        guard nativeLongEdge > 0, targetLongEdge > 0 else { return 1 }
        return min(1, max(2 * Float(targetLongEdge) / nativeLongEdge, 1e-3))
    }
}
