import Foundation
import XCTest
@testable import FotufilmHost
import FotufilmCore

/// A playing movie shown in extended range: developed and toned on the GPU, against the same frame
/// developed as light and composited as a paused one is.
final class VogelMovieToneTests: XCTestCase {
    #if FOTUFILM_VOGEL_ENABLED
    private struct Look {
        var name: String
        var film: String?
        var printHDR = false
    }

    private let looks = [
        Look(name: "no film", film: nil),
        Look(name: "slide film", film: "provia100f"),
        Look(name: "Print HDR", film: "portra400", printHDR: true),
    ]

    private func halves(_ bytes: [UInt8]) -> [Float] {
        bytes.withUnsafeBytes { raw in
            raw.bindMemory(to: UInt16.self).map { bits in
                let exponent = Int(bits >> 10) & 31, mantissa = Float(bits & 1023)
                let light = exponent == 0 ? mantissa * 0x1p-24 : (1 + mantissa / 1024) * exp2(Float(exponent - 15))
                return bits & 0x8000 != 0 ? -light : light
            }
        }
    }

    func testPlayingFramesMatchTheCompositor() throws {
        let engine: HostEngine
        do { engine = try HostEngine() } catch { throw XCTSkip("\(error)") }
        let developer = try engine.developer(for: .vogel)
        let (width, height) = (320, 192)
        var codes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                codes[i] = UInt8(x * 255 / (width - 1))
                codes[i + 1] = UInt8(y * 255 / (height - 1))
                codes[i + 2] = UInt8((x + y) * 255 / (width + height - 2))
            }
        }
        let scene = HostVideoFrame.scene(display8: codes)
        for look in looks {
            let stock = try look.film.map { try XCTUnwrap(engine.stock($0)) }
            var options = FotufilmEngine.Options()
            options.exposureEV = 1.5
            options.grainScale = 0
            if look.printHDR {
                options.printHDREnabled = true
                options.deliveryIntent = .hdr
            }
            func light(realtime: Bool) throws -> [Float] {
                var linear = [Float](repeating: 0, count: width * height * 4)
                try linear.withUnsafeMutableBytes {
                    try engine.develop(scene, width: width, height: height, film: stock, options: options,
                                       realtime: realtime, engineOverride: .vogel,
                                       into: .init(maxEdge: 0, format: .rgba32FloatLinearP3, pixels: $0.baseAddress!,
                                                   rowBytes: width * 16, capacity: $0.count))
                }
                return linear
            }
            let played = try light(realtime: true), paused = try light(realtime: false)
            for (display, extended) in [(Float(2.3), true), (Float(0), false)] {
                let tone = HostMovieTone(key: "\(display)", extended: extended,
                                         tone: HostHdrComposite.Tone(
                                            targetHeadroomStops: 3, displayHeadroomStops: display, sdrRollOff: 0.5,
                                            sdrTrimEV: 0, hdr: true).callAsFunction)
                var pixels = [UInt8](repeating: 0, count: width * height * tone.bytesPerPixel)
                let developed = try pixels.withUnsafeMutableBytes {
                    try developer.developMovie(HostMovieFrame(HostVideoPlanes(codes: codes, width: width, height: height)),
                                               width: width, height: height, stock: stock ?? .noFilm,
                                               noFilm: stock == nil, options: options, frameIndex: 0, knee: nil,
                                               tone: tone, shouldContinue: { true }, into: $0.baseAddress!)
                }
                XCTAssertTrue(developed)
                func composite(_ linear: [Float]) -> [Float] {
                    let bytes = HostHdrComposite.composite(
                        hdrLinear: linear, sdrLinear: nil, width: width, height: height, targetHeadroomStops: 3,
                        displayHeadroomStops: display, sdrRollOff: 0.5, sdrTrimEV: 0, inspect: HostHdrInspect(),
                        extended: extended, hdrActive: true)
                    return extended ? halves(bytes) : bytes.map { Float($0) / 255 }
                }
                let got = extended ? halves(pixels) : pixels.map { Float($0) / 255 }
                for (name, linear, meanLimit, worstLimit) in [("playing", played, Float(0.002), Float(0.03)),
                                                              ("paused", paused, Float(0.012), Float(0.12))] {
                    let want = composite(linear)
                    var total: Float = 0, worst: Float = 0
                    for i in want.indices where i % 4 != 3 {
                        let off = abs(got[i] - want[i]) / max(want[i], 1)
                        total += off
                        worst = max(worst, off)
                    }
                    let mean = total / Float(want.count * 3 / 4)
                    print("tone \(look.name) extended \(extended) against \(name): mean \(mean) worst \(worst) peak \(want.max()!)")
                    XCTAssertLessThan(mean, meanLimit, "\(look.name), extended \(extended), \(name)")
                    XCTAssertLessThan(worst, worstLimit, "\(look.name), extended \(extended), \(name)")
                }
                if extended, look.film == nil || look.printHDR { XCTAssertGreaterThan(got.max()!, 1.2, look.name) }
            }
        }
    }
    #endif
}
