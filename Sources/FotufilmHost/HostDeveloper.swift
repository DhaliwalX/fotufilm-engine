import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// Where a develop sits in a movie: the frame number, which moves the grain from frame to frame,
/// and whether interactive playback asked for the engine's realtime schedule.
struct HostDevelopPace {
    var frameIndex: UInt64 = 0
    var realtime = false
    /// The film's transcendentals evaluated exactly rather than approximated: the Mac app's
    /// Accurate photo quality, which its exports use by default.
    var exactMath = false
}

/// Develops scene light through a film. The platform may supply a GPU developer
/// (`HostPlatform.developer`); every build has the portable Halide CPU one.
protocol HostDeveloper {
    /// "metal", "cpu", …: what `fotufilm_engine_describe` reports.
    var kind: String { get }
    /// The name the editor shows.
    var name: String { get }

    /// Builds what a film's first develop would otherwise build (kernel schedules, tables), so
    /// the first develop costs what later ones do.
    func prepare(stock: FilmStock, options: FotufilmEngine.Options, width: Int, height: Int)

    /// Develops scene-linear Rec. 2020 RGBA and hands the rows over as they finish:
    /// display-linear Display P3, or already shouldered and sRGB-encoded (the `Bool`) when
    /// `encode` was asked for and the developer does it in its kernel. `knee` is the SDR
    /// shoulder, nil with no film.
    func develop(_ scene: [Float], width: Int, height: Int, stock: FilmStock, noFilm: Bool,
                 options: FotufilmEngine.Options, pace: HostDevelopPace, encode: Bool, knee: Float?,
                 shouldContinue: @escaping () -> Bool,
                 deliver: (UnsafeBufferPointer<Float>, Range<Int>, Bool) -> Void) throws

    /// Develops upright RGBA8 Display P3 codes, as an 8-bit video decoder delivers them, straight
    /// to 8-bit Display P3 in one pass, as the Mac app's playback does, with the codes as read
    /// when `keepsCodes` asks for the undeveloped picture; nil where this developer has no such
    /// road, and the frame then develops as light.
    func developDisplay8(_ codes: HostVideoCodes, width: Int, height: Int, stock: FilmStock,
                         options: FotufilmEngine.Options, frameIndex: UInt64,
                         keepsCodes: Bool) -> (developed: [UInt8], original: [UInt8]?)?

    /// Develops a playing movie's frame from its decoder's planes into upright RGBA8 Display P3, with
    /// no film where `noFilm`; false where this developer cannot, and the frame then develops as
    /// light. `knee` is the SDR shoulder with no film; `tone`, where given, shows the light
    /// instead of the film's own SDR delivery, in its own pixels.
    func developMovie(_ frame: HostMovieFrame, width: Int, height: Int, stock: FilmStock, noFilm: Bool,
                      options: FotufilmEngine.Options, frameIndex: UInt64, knee: Float?, tone: HostMovieTone?,
                      shouldContinue: @escaping () -> Bool,
                      into pixels: UnsafeMutableRawPointer) throws -> Bool

    /// Whether a frame this large develops with enough memory left for the rest of the app: the
    /// export sheet offers only the sizes that do.
    func canDevelop(width: Int, height: Int, stock: FilmStock, options: FotufilmEngine.Options,
                    exactMath: Bool) -> Bool

    /// Prints a scanned negative through the print stage: `readScan` fills rows of linear scan
    /// RGBA, which the kernels read as the film's record densities by the border calibration
    /// (`FotufilmEngine.Options.scanReading`), and `writeRows` receives display-linear Display P3.
    /// Samples too dark to be film, the holder, print white, and brighter than its clear base
    /// black.
    func printScan(width: Int, height: Int, stock: FilmStock, options: FotufilmEngine.Options,
                   calibration: ApproximateNegativeScan, shouldContinue: @escaping () -> Bool,
                   readScan: (Range<Int>, UnsafeMutableBufferPointer<Float>) -> Void,
                   writeRows: (Range<Int>, UnsafeBufferPointer<Float>) -> Void) throws

    /// Prints a scanned negative directly into an 8-bit sRGB-encoded Display P3 RGBA buffer,
    /// avoiding float32 GPU readback and CPU quantization when supported. Returns `true` if the
    /// target was filled, or `false` to fall back to `printScan`.
    func printScanEncoded8(width: Int, height: Int, stock: FilmStock, options: FotufilmEngine.Options,
                           calibration: ApproximateNegativeScan, shouldContinue: @escaping () -> Bool,
                           readScan: (Range<Int>, UnsafeMutableBufferPointer<Float>) -> Void,
                           targetPixels: UnsafeMutableRawPointer, targetRowBytes: Int) throws -> Bool
}

extension HostDeveloper {
    /// A developer that states no limit develops every size.
    func canDevelop(width: Int, height: Int, stock: FilmStock, options: FotufilmEngine.Options,
                    exactMath: Bool) -> Bool { true }

    func developDisplay8(_ codes: HostVideoCodes, width: Int, height: Int, stock: FilmStock,
                         options: FotufilmEngine.Options, frameIndex: UInt64,
                         keepsCodes: Bool) -> (developed: [UInt8], original: [UInt8]?)? {
        nil
    }

    func developMovie(_ frame: HostMovieFrame, width: Int, height: Int, stock: FilmStock, noFilm: Bool,
                      options: FotufilmEngine.Options, frameIndex: UInt64, knee: Float?, tone: HostMovieTone?,
                      shouldContinue: @escaping () -> Bool,
                      into pixels: UnsafeMutableRawPointer) throws -> Bool {
        false
    }

    func printScanEncoded8(width: Int, height: Int, stock: FilmStock, options: FotufilmEngine.Options,
                           calibration: ApproximateNegativeScan, shouldContinue: @escaping () -> Bool,
                           readScan: (Range<Int>, UnsafeMutableBufferPointer<Float>) -> Void,
                           targetPixels: UnsafeMutableRawPointer, targetRowBytes: Int) throws -> Bool {
        false
    }
}

/// The portable developer: the Halide CPU pipeline, whole frame at once.
struct HalideCPUDeveloper: HostDeveloper {
    /// What stands for a scan sample that is not a number: brighter than any clear film, so a
    /// reading cannot place it and it prints black, where a dark one would be the holder.
    static let unreadable: Float = 1e30

    var kind: String { "cpu" }
    var name: String { "Halide/CPU" }

    /// Building the invocation has already built the tables; there is nothing to compile.
    func prepare(stock: FilmStock, options: FotufilmEngine.Options, width: Int, height: Int) {}

    func develop(_ scene: [Float], width: Int, height: Int, stock: FilmStock, noFilm: Bool,
                 options: FotufilmEngine.Options, pace: HostDevelopPace, encode: Bool, knee: Float?,
                 shouldContinue: @escaping () -> Bool,
                 deliver: (UnsafeBufferPointer<Float>, Range<Int>, Bool) -> Void) throws {
        guard !noFilm else {
            throw HostEngine.Failure(description: "Developing with no film needs a GPU developer.")
        }
        var linear = ImageBuffer(width: width, height: height)
        for i in 0..<(width * height) {
            for channel in 0..<3 {
                let value = scene[i * 4 + channel]
                linear.planes[channel][i] = value.isFinite ? value : 0
            }
        }
        // The CPU pipeline has no frame index; a movie's grain moves with the seed instead.
        var options = options
        options.seed &+= pace.frameIndex
        let out = try FotufilmEngine(stock: stock, options: options).processChecked(linearRGB: linear)
        guard shouldContinue() else { throw HostEngine.Failure(description: "Cancelled.", cancelled: true) }
        var developed = [Float](repeating: 1, count: width * height * 4)
        for i in 0..<(width * height) {
            developed[i * 4] = out.planes[0][i]
            developed[i * 4 + 1] = out.planes[1][i]
            developed[i * 4 + 2] = out.planes[2][i]
        }
        developed.withUnsafeBufferPointer { deliver($0, 0..<height, false) }
    }

    /// The whole frame at once through the CPU print stage, as the GPU's banded print does it.
    func printScan(width: Int, height: Int, stock: FilmStock, options: FotufilmEngine.Options,
                   calibration: ApproximateNegativeScan, shouldContinue: @escaping () -> Bool,
                   readScan: (Range<Int>, UnsafeMutableBufferPointer<Float>) -> Void,
                   writeRows: (Range<Int>, UnsafeBufferPointer<Float>) -> Void) throws {
        var film = stock
        film.layeredTransport = nil
        var options = options
        options.stage = .print
        let count = width * height
        var rgba = [Float](repeating: 0, count: count * 4)
        rgba.withUnsafeMutableBufferPointer { readScan(0..<height, $0) }
        var scan = ImageBuffer(width: width, height: height)
        var bareLight: [Bool]? = nil
        if calibration.needsDenoise {
            let denoised = NegativeScanDenoise.filterScanToGrossDensities(
                rgba: rgba, width: width, height: height,
                stock: film, calibration: calibration)
            bareLight = denoised.bareLight
            options.scanReading = nil
            for i in 0..<count {
                for c in 0..<3 {
                    scan.planes[c][i] = denoised.grossRGBA[i * 4 + c]
                }
            }
        } else {
            options.scanReading = calibration
            // A sample that is not a number reads as one the film cannot place, brighter than any
            // clear film, and prints black: a dark one would be the holder, and print white.
            for i in 0..<count {
                for c in 0..<3 {
                    scan.planes[c][i] = rgba[i * 4 + c].isFinite ? rgba[i * 4 + c] : Self.unreadable
                }
            }
        }
        let positive = try FotufilmEngine(stock: film, options: options)
            .printPositiveChecked(negativeDensity: scan)
        guard shouldContinue() else {
            throw HostEngine.Failure(description: "Cancelled.", cancelled: true)
        }
        for i in 0..<count {
            if bareLight?[i] == true {
                rgba[i * 4] = 0; rgba[i * 4 + 1] = 0; rgba[i * 4 + 2] = 0
            } else {
                for c in 0..<3 { rgba[i * 4 + c] = positive.planes[c][i] }
            }
            rgba[i * 4 + 3] = 1
        }
        rgba.withUnsafeBufferPointer { writeRows(0..<height, $0) }
    }
}
