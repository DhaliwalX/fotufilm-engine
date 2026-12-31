import XCTest
@testable import FotufilmCore
@testable import FotufilmImaging
#if canImport(ImageIO)
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
#endif

final class RawDecodeRecipeTests: XCTestCase {
    func testRecipeMakesEveryDevelopmentChoiceExplicitAndComparable() {
        let recipe = RawDecode.Recipe(
            neutralKelvin: 4300,
            targetLongEdge: 2048,
            correctsLens: false,
            extendedDynamicRangeAmount: 3,
            recoversHighlights: false)

        XCTAssertEqual(recipe.neutralKelvin, 4300)
        XCTAssertEqual(recipe.targetLongEdge, 2048)
        XCTAssertEqual(recipe.correctsLens, false)
        XCTAssertEqual(recipe.extendedDynamicRangeAmount, 3)
        XCTAssertFalse(recipe.recoversHighlights)
        XCTAssertEqual(recipe, recipe)
    }

    /// Core Image's HDR expansion multiplies a ProRAW's highlights thousands of times past the
    /// light it recorded; the scene the film is exposed to must be the recorded one.
    func testTheDefaultRecipeKeepsTheRecordedRadiance() {
        XCTAssertEqual(RawDecode.Recipe().extendedDynamicRangeAmount, 0)
    }
}

#if canImport(CoreImage)
/// Reading the camera's matrix out of what Core Image says of a decode.
final class RawDecodeCameraMatrixTests: XCTestCase {
    private let camera = """
                color_matrix r=(2.23776 -0.43783 -0.0325616 0) g=(-0.391693 1.82737 -1.39474 0) \
    b=(-0.0496269 -0.546963 3.84146 0) a=(0 0 0 1) extent=[0 0 5088 3392] recipe=B9BDEB04
    """
    private let gain = """
              color_matrix r=(1.18921 0 0 0) g=(0 1.18921 0 0) b=(0 0 1.18921 0) a=(0 0 0 1) \
    bias=(-0.003 -0.003 -0.003 0) extent=[0 0 5088 3392] recipe=0F085DA7
    """
    private let space = """
            colormatch "Adobe RGB (1998) Linearized"_to_workingspace extent=[0 0 5088 3392] recipe=D2
    """

    func testReadsTheBalancedMatrixInRec2020() throws {
        // Balanced on 1.54199, 1, 2.43262: the white this matrix makes neutral.
        let balance: [Double] = [1.54199, 1, 2.43262]
        let adobe: [[Double]] = [[2.23776, -0.43783, -0.0325616], [-0.391693, 1.82737, -1.39474],
                                 [-0.0496269, -0.546963, 3.84146]]
        for description in ["\(space)\n\(camera)", "\(space)\n\(gain)\n\(space)\n\(camera)"] {
            let matrix = try XCTUnwrap(RawDecode.cameraMatrix(description: description))
            // Rec. 2020 back to linear Adobe RGB, by its two spaces' primaries.
            let back: [[Double]] = [[1.1515, -0.0975, -0.0540], [-0.1245, 1.1329, -0.0084],
                                    [-0.0225, -0.0498, 1.0723]]
            for row in 0..<3 {
                XCTAssertEqual(matrix[row * 3] + matrix[row * 3 + 1] + matrix[row * 3 + 2], 1,
                               accuracy: 1e-5)
                for column in 0..<3 {
                    let read = (0..<3).reduce(0.0) {
                        $0 + back[row][$1] * Double(matrix[$1 * 3 + column])
                    }
                    XCTAssertEqual(read, adobe[row][column] / balance[column], accuracy: 1e-3)
                }
            }
        }
    }

    func testReadsTheMatrixWithoutTheColourSpacesName() throws {
        let named = try XCTUnwrap(RawDecode.cameraMatrix(description: "\(space)\n\(gain)\n\(space)\n\(camera)"))
        let nameless = space.replacingOccurrences(of: "Adobe RGB (1998) Linearized", with: "")
        XCTAssertEqual(RawDecode.cameraMatrix(
            description: "\(nameless)\n\(gain)\n\(nameless)\n\(camera)"), named)
        // Core Image has then nothing to convert between the gain and the matrix.
        let plain = "color_matrix r=(0.90125 0 0 0) g=(0 0.90125 0 0) b=(0 0 0.90125 0) a=(0 0 0 1) extent=[0 0 4 4]"
        XCTAssertEqual(RawDecode.cameraMatrix(description: "\(nameless)\n\(plain)\n\(camera)"), named)
        // Channels weighed apart are no exposure, and would change the matrix.
        let uneven = plain.replacingOccurrences(of: "g=(0 0.90125", with: "g=(0 0.8")
        XCTAssertNil(RawDecode.cameraMatrix(description: "\(nameless)\n\(uneven)\n\(camera)"))
        let other = space.replacingOccurrences(of: "Adobe RGB (1998) Linearized", with: "Display P3")
        XCTAssertNil(RawDecode.cameraMatrix(description: "\(other)\n\(camera)"))
    }

    func testRefusesWhatIsNotExactlyOneCameraMatrix() {
        for description in [
            "", "<CIImage: 0x1 extent [0 0 4 4]>", space, "\(space)\n\(gain)",
            // Two mixing steps; a mix in a space it does not name; an unreadable one.
            "\(space)\n\(camera)\n\(space)\n\(camera)", camera,
            "\(space)\n\(camera.replacingOccurrences(of: "2.23776", with: "nan"))",
            "\(space)\n\(camera.replacingOccurrences(of: "2.23776 ", with: ""))",
        ] {
            XCTAssertNil(RawDecode.cameraMatrix(description: description), description)
        }
        XCTAssertNil(RawDecode.cameraMatrix(of: CIImage(color: .red)))
    }

    /// A DNG states its camera's matrices at two lights, from XYZ to the camera.
    func testReadsACamerasTwoMatricesFromItsDNG() throws {
        // By day a camera that sees in Rec. 2020 itself; by lamp light its blue is another.
        let camera = [1.716651188, -0.355670784, -0.253366281,
                      -0.666684352, 1.616481237, 0.015768546,
                      0.017639857, -0.042770613, 0.942103121].map { NSNumber(value: $0) }
        var lamp = camera
        lamp[7] = 0.2
        let dng: [String: Any] = [
            kCGImagePropertyDNGColorMatrix1 as String: lamp,
            kCGImagePropertyDNGColorMatrix2 as String: camera,
            kCGImagePropertyDNGCalibrationIlluminant1 as String: 17,
            kCGImagePropertyDNGCalibrationIlluminant2 as String: 21,
        ]
        let read = try XCTUnwrap(RawDecode.calibration(dng: dng))
        XCTAssertLessThan(DualIlluminantMatrices.maxDeviationFromIdentity(read.daylight), 1e-4)
        XCTAssertGreaterThan(DualIlluminantMatrices.maxDeviationFromIdentity(read.tungsten), 0.05)
        for row in read.tungsten { XCTAssertEqual(row.sum(), 1, accuracy: 1e-4) }

        for (key, value) in [
            (kCGImagePropertyDNGCalibrationIlluminant1, 20 as Any),
            (kCGImagePropertyDNGColorMatrix2, [NSNumber(value: 1)]),
            (kCGImagePropertyDNGForwardMatrix1, camera),
            (kCGImagePropertyDNGColorMatrix1, camera),
        ] {
            var other = dng
            other[key as String] = value
            XCTAssertNil(RawDecode.calibration(dng: other), "\(key)")
        }
        XCTAssertNil(RawDecode.calibration(dng: [:]))
    }

    private let sensor = """
              kernel deBayer_v8( src, black=[0.0078126 0.0078126 0.0078126 0.0078126], range=4.12923, \
    phase=[0 1], size=[5088 3392], crop=[0 0 5088 3392]) outputFormat=RGBAh extent=[0 0 5088 3392]
    """

    private func development(_ steps: String...) -> RawDecode.Development? {
        RawDecode.Development(
            description: steps.joined(separator: "\n"), size: CGSize(width: 5088, height: 3392),
            orientation: .right, baselineExposure: 1, correctsLens: true,
            recipe: .init(targetLongEdge: 1024))
    }

    func testReadsHowAnotherDecoderWouldMakeTheSamePicture() throws {
        let read = try XCTUnwrap(development(space, camera, sensor))
        XCTAssertEqual(read.matrix, RawDecode.cameraMatrix(description: "\(space)\n\(camera)"))
        for (gain, expected) in zip(read.balance, [1.54199, 1, 2.43262] as [Float]) {
            XCTAssertEqual(gain, expected, accuracy: 1e-4)
        }
        XCTAssertEqual(read.black, 512, accuracy: 0.1)
        XCTAssertEqual(read.white, 16383, accuracy: 0.5)
        XCTAssertEqual([read.gain, Float(read.width), Float(read.height)], [2, 5088, 3392])
        XCTAssertEqual(read.orientation, .right)
        XCTAssertEqual(read.targetLongEdge, 1024)
        XCTAssertTrue(read.correctsLens)
        XCTAssertEqual(read.noiseRemoval, RawDecode.usualNoiseRemoval)
        XCTAssertFalse(read.rebuildsHighlights, "Core Image does not")

        XCTAssertNil(development(space, camera), "no sensor")
        XCTAssertNil(development(space, camera, sensor, sensor), "two sensor readings")
        XCTAssertNil(development(sensor), "no colours")
    }

    /// A step as iPadOS 26 describes it, with no spaces between what the step is given.
    private func compact(_ step: String) -> String {
        step.replacingOccurrences(of: "( ", with: "(").replacingOccurrences(of: ", ", with: ",")
    }

    /// A camera's colours in a file that only the app's own decoder reads: the shot's white comes out
    /// neutral, and its temperature is the light's.
    func testAnotherDecodersReadingGivesItsLightAndMatrix() throws {
        // From XYZ to a camera's channels in a lamp's light and in daylight, by rows.
        let lamp = [1.18, -0.42, -0.10, -0.33, 1.16, 0.19, -0.05, 0.14, 0.60]
        let day = [1.02, -0.36, -0.09, -0.31, 1.13, 0.20, -0.05, 0.13, 0.55]
        for (matrix, white, kelvin) in [
            (lamp, [1.0985, 1, 0.3558], 2856.0), (day, [0.9505, 1, 1.0888], 6504.0),
        ] {
            let camera = (0..<3).map { row in (0..<3).reduce(0.0) { $0 + matrix[row * 3 + $1] * white[$1] } }
            let reading = RawDecode.Reading(
                width: 60, height: 40, orientation: .right, camera: nil,
                balance: camera.map { Float(camera[1] / $0) },
                colours: [(6504, day), (2856, lamp)], black: 512, white: 16000, baselineExposure: 1,
                straightens: true, brightensCorners: true)
            let light = try XCTUnwrap(reading.light)
            XCTAssertEqual(light.kelvin, kelvin, accuracy: 60)
            for row in light.matrix { XCTAssertEqual(row.sum(), 1, accuracy: 1e-3) }
            let development = try XCTUnwrap(RawDecode.Development(reading: reading, recipe: .init(correctsLens: false)))
            XCTAssertEqual(development.gain, 2)
            XCTAssertEqual(development.white, 16000)
            XCTAssertFalse(development.correctsLens)
            XCTAssertFalse(development.brightensCorners)
            XCTAssertTrue(try XCTUnwrap(RawDecode.Development(reading: reading, recipe: .init())).correctsLens)
            XCTAssertFalse(development.isProcessed)
            var processed = reading
            processed.isProcessed = true
            XCTAssertTrue(try XCTUnwrap(RawDecode.Development(reading: processed, recipe: .init())).isProcessed)
        }
    }

    func testAnotherDecoderIsAskedForWhatCoreImageDoesNotOpen() throws {
        let data = Data(repeating: 7, count: 4096), hint = "com.adobe.raw-image"
        XCTAssertNil(RawDecode.metadata(data: data, identifierHint: hint))
        XCTAssertNil(RawDecode.development(data: data, identifierHint: hint, recipe: .init()))
        defer { RawDecode.reader = nil }
        RawDecode.reader = { _ in
            RawDecode.Reading(
                width: 60, height: 40, orientation: .right, camera: CameraIdentity(make: "A", model: "B"),
                balance: [2, 1, 1.5], colours: [(6504, [1.02, -0.36, -0.09, -0.31, 1.13, 0.20, -0.05, 0.13, 0.55])],
                black: 512, white: 16000, baselineExposure: 0, straightens: false, brightensCorners: false)
        }
        let metadata = try XCTUnwrap(RawDecode.metadata(data: data, identifierHint: hint))
        XCTAssertEqual(metadata.pixelSize, CGSize(width: 40, height: 60))
        XCTAssertEqual(metadata.camera, CameraIdentity(make: "A", model: "B"))
        XCTAssertNotNil(RawDecode.development(data: data, identifierHint: hint, recipe: .init()))
        XCTAssertNil(RawDecode.development(data: data, identifierHint: hint, recipe: .init(neutralKelvin: 5000)))
    }

    func testReadsTheSameWithoutSpacesAfterCommas() throws {
        XCTAssertTrue(compact(sensor).contains(
            "(src,black=[0.0078126 0.0078126 0.0078126 0.0078126],range=4.12923,phase=[0 1],"))
        XCTAssertEqual(try XCTUnwrap(development(space, camera, compact(sensor))),
                       try XCTUnwrap(development(space, camera, sensor)))
        XCTAssertNil(development(space, camera, sensor, compact(sensor)), "two sensor readings")
    }

    func testOnePictureServesSmallerOnesButNoPreviewServesAPrint() throws {
        let read = try XCTUnwrap(development(space, camera, sensor))
        XCTAssertFalse(read.isFinal, "a size was asked for")
        func made(_ longEdge: Int?, final: Bool) -> RawDecode.Development {
            var made = read
            (made.targetLongEdge, made.isFinal) = (longEdge, final)
            return made
        }
        let preview = made(2560, final: false), print = made(2560, final: true)
        XCTAssertTrue(preview.serves(made(640, final: false)))
        XCTAssertTrue(preview.serves(preview))
        XCTAssertFalse(preview.serves(made(2561, final: false)))
        XCTAssertFalse(preview.serves(made(nil, final: false)))
        XCTAssertFalse(preview.serves(made(640, final: true)))
        XCTAssertTrue(print.serves(made(640, final: true)))
        XCTAssertTrue(print.serves(preview))
        XCTAssertFalse(print.serves(made(nil, final: true)))
        XCTAssertTrue(made(nil, final: true).serves(made(nil, final: false)))
        XCTAssertTrue(made(nil, final: true).serves(print))
        XCTAssertFalse(made(nil, final: false).serves(print))

        var uncorrected = made(nil, final: true)
        uncorrected.correctsLens.toggle()
        XCTAssertFalse(uncorrected.serves(preview))

        var noisy = made(nil, final: true)
        noisy.noiseRemoval = 0
        XCTAssertFalse(noisy.serves(preview), "Digital Denoise makes another picture")

        var rebuilt = made(nil, final: true)
        rebuilt.rebuildsHighlights = true
        XCTAssertFalse(rebuilt.serves(preview), "Rebuild Highlights makes another picture")
    }

    func testAnyAmountOfNoiseLiesBetweenTwoPictures() {
        let usual = RawDecode.usualNoiseRemoval
        for (amount, from, to, share) in [(0, 0, usual, 0), (usual / 2, 0, usual, 0.5),
                                          (usual, 0, usual, 1), ((1 + usual) / 2, usual, 1, 0.5),
                                          (1, usual, 1, 1)] as [(Float, Float, Float, Float)] {
            let steps = RawDecode.noiseSteps(for: amount)
            XCTAssertEqual([steps.from, steps.to], [from, to])
            XCTAssertEqual(steps.share, share, accuracy: 1e-5)
        }
    }

    func testReadsWhetherTheCornersAreBrightened() throws {
        let powers = "  colorkernel GainMapParametric( inp, params=[2784 1856 0 8.9e-08], k=[0.2 0.3 0 0])"
        let none = powers.replacingOccurrences(of: "0.2 0.3", with: "0 0")
        let table = "  kernel vignetteCorrectionTable( s, vmap, parms=[2448 1632 0.0034 0.5])"
        let map = "  colorkernel GainMap( inp, mask)"
        for (step, expected) in [(powers, true), (none, false), (compact(powers), true),
                                 (compact(none), false), (table, true), (map, true), ("", false)] {
            let read = try XCTUnwrap(development(space, camera, step, sensor))
            XCTAssertEqual(read.brightensCorners, expected, step)
        }
    }

    func testAPhotographIsLeftToCoreImageForAChosenNeutral() {
        XCTAssertNil(RawDecode.development(data: Data(), recipe: .init()))
        XCTAssertNil(RawDecode.development(data: Data([1, 2, 3]), recipe: .init(neutralKelvin: 5000)))
    }
}
#endif

final class RawDecodeScaleTests: XCTestCase {
    func testAPreviewDoesNotDemosaicTheWholeSensor() {
        let scale = RawDecode.scaleFactor(nativeLongEdge: 9504, targetLongEdge: 1024)
        XCTAssertEqual(scale, 2048 / 9504, accuracy: 1e-6)
    }

    func testTheMeasuredReductionAlwaysGetsTheLastFactorOfTwo() {
        for native in stride(from: Float(512), through: 12000, by: 137) {
            for target in stride(from: 256, through: 4096, by: 191) {
                let scale = RawDecode.scaleFactor(nativeLongEdge: native,
                                                  targetLongEdge: target)
                XCTAssertLessThanOrEqual(scale, 1)
                let decoded = scale * native
                XCTAssertTrue(decoded >= 2 * Float(target) - 1e-3 || scale == 1,
                              "native \(native), target \(target)")
            }
        }
    }

    func testASourceSmallerThanTheTargetIsNotEnlarged() {
        XCTAssertEqual(RawDecode.scaleFactor(nativeLongEdge: 800, targetLongEdge: 4096), 1)
    }

    func testADegenerateSizeIsLeftAlone() {
        XCTAssertEqual(RawDecode.scaleFactor(nativeLongEdge: 0, targetLongEdge: 1024), 1)
        XCTAssertEqual(RawDecode.scaleFactor(nativeLongEdge: 4000, targetLongEdge: 0), 1)
    }
}

#if canImport(ImageIO)

final class RawDecodeIdentificationTests: XCTestCase {
    private func encoded(_ type: UTType) throws -> Data {
        let width = 8, height = 8
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: width, height: height,
                                bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: 0.4, green: 0.6, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let out = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            out, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return out as Data
    }

    func testAPNGIsNotRawEvenThoughTheRawFilterTakesIt() throws {
        let png = try encoded(.png)
        XCTAssertNotNil(CIRAWFilter(imageData: png, identifierHint: nil))
        XCTAssertFalse(RawDecode.isRaw(data: png))
        XCTAssertNil(RawDecode.metadata(data: png))
    }

    func testAJPEGIsNotRaw() throws {
        let jpeg = try encoded(.jpeg)
        XCTAssertFalse(RawDecode.isRaw(data: jpeg))
        XCTAssertNil(RawDecode.metadata(data: jpeg))
    }

    func testAHEICIsNotRaw() throws {
        let heic = try encoded(.heic)
        XCTAssertFalse(RawDecode.isRaw(data: heic))
        XCTAssertNil(RawDecode.metadata(data: heic))
    }

    func testAPickerLabelDoesNotMakeAPNGRaw() throws {
        let png = try encoded(.png)
        XCTAssertFalse(RawDecode.isRaw(data: png,
                                       identifierHint: UTType.rawImage.identifier))
        XCTAssertNil(RawDecode.metadata(data: png,
                                        identifierHint: UTType.rawImage.identifier))
    }

    func testEveryRawContainerTypeImageIOReadsIsRaw() throws {
        let readable = try XCTUnwrap(CGImageSourceCopyTypeIdentifiers() as? [String])
        let raw = readable.filter { UTType($0)?.conforms(to: .rawImage) ?? false }
        XCTAssertFalse(raw.isEmpty)
        for identifier in raw {
            XCTAssertTrue(RawDecode.isRawType(identifier), identifier)
        }
        XCTAssertTrue(raw.contains("com.adobe.raw-image"))
    }

    func testTheOrdinaryContainerTypesAreNotRaw() {
        for type in [UTType.png, .jpeg, .heic, .heif, .tiff, .gif, .image] {
            XCTAssertFalse(RawDecode.isRawType(type.identifier), type.identifier)
        }
    }

    func testAConcreteRawIdentifierWinsOverItsAbstractFamily() throws {
        let sony = try XCTUnwrap(UTType(filenameExtension: "arw"))
        XCTAssertEqual(
            RawDecode.concreteRawIdentifier(
                identifiers: [UTType.rawImage.identifier, sony.identifier]),
            sony.identifier)
    }

    func testAResourceFilenameResolvesAnAbstractPhotoKitRawType() throws {
        let sony = try XCTUnwrap(UTType(filenameExtension: "arw"))
        XCTAssertEqual(
            RawDecode.concreteRawIdentifier(
                identifiers: [UTType.tiff.identifier, UTType.rawImage.identifier],
                filenames: ["DSC00001.ARW"]),
            sony.identifier)
    }

    func testAnAbstractRawTypeWithoutAConcreteLabelIsNotAValidHint() {
        XCTAssertNil(RawDecode.concreteRawIdentifier(
            identifiers: [UTType.rawImage.identifier]))
    }

    func testAPickerLabelSpeaksForATIFFContainer() throws {
        let tiff = try encoded(.tiff)
        XCTAssertFalse(RawDecode.isRaw(data: tiff))
        XCTAssertTrue(RawDecode.isRaw(data: tiff,
                                      identifierHint: "com.sony.arw-raw-image"))
    }

    func testABundledPNGFileIsNotRaw() throws {
        let png = try encoded(.png)
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("rawdecode-\(UUID().uuidString).png")
        try png.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertFalse(RawDecode.isRaw(url: url))
    }

    func testAMissingFileIsNotRaw() {
        XCTAssertFalse(RawDecode.isRaw(
            url: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).arw")))
    }

    func testATIFFBasedRawIsTypedByItsNameAndNotByItsBytes() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("rawdecode-\(UUID().uuidString).arw")
        try encoded(.tiff).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let type = try XCTUnwrap(
            (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType)
        XCTAssertTrue(type.conforms(to: .rawImage), type.identifier)

        let data = try Data(contentsOf: url)
        XCTAssertFalse(RawDecode.isRaw(data: data))

        XCTAssertTrue(RawDecode.isRaw(data: data,
                                      identifierHint: type.identifier))
    }
}

#endif
