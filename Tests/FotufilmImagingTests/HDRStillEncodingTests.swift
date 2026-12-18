import Foundation
import XCTest
import FotufilmCore
@testable import FotufilmImaging
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif

final class HDRStillEncodingTests: XCTestCase {
    func testPQTransferRoundTrip() {
        let samples: [Float] = [0.0, 0.18, 1.0, 4.0, 8.0, 16.0]
        for s in samples {
            let encoded = PQTransfer.encode(r: s, g: s, b: s)
            let decoded = PQTransfer.decode(
                luma: encoded.y * 876 + 64,
                cb: encoded.u * 896 + 512,
                cr: encoded.v * 896 + 512
            )
            let tol: Float = max(0.015, s * 0.025)
            XCTAssertEqual(decoded.0, s, accuracy: tol, "PQ round-trip failed for \(s)")
            XCTAssertEqual(decoded.1, s, accuracy: tol, "PQ round-trip failed for \(s)")
            XCTAssertEqual(decoded.2, s, accuracy: tol, "PQ round-trip failed for \(s)")
        }
        // Diffuse white (1.0 = 203 nits) encodes near ~0.5807 in ST 2084 PQ.
        let white = PQTransfer.encodeRGB(r: 1.0, g: 1.0, b: 1.0)
        XCTAssertEqual(white.r, 0.5807, accuracy: 0.005)
    }

    func testHDRMasteringStatsAndPayloads() {
        let w = 16, h = 16
        var rgba = [Float](repeating: 0.18, count: w * h * 4)
        for i in 0..<(w * h) { rgba[i * 4 + 3] = 1 }
        // Inject a +3 EV (8.0 linear ≈ 1624 nits) specular pixel.
        rgba[0] = 8.0; rgba[1] = 8.0; rgba[2] = 8.0
        let stats = rgba.withUnsafeBufferPointer {
            HDRMasteringStats.measure(linearDisplayP3: $0, width: w, height: h)
        }
        XCTAssertEqual(stats.maxCLLNits, 1624, accuracy: 2)
        XCTAssertLessThan(stats.maxFALLNits, stats.maxCLLNits)
        XCTAssertEqual(stats.headroomStops, 3.0, accuracy: 0.01)

        let mdcvAV = HDRMasteringStats.mdcvPayloadRec2020(maxLuminanceNits: 4000, pngOrder: false)
        let mdcvPNG = HDRMasteringStats.mdcvPayloadRec2020(maxLuminanceNits: 4000, pngOrder: true)
        XCTAssertEqual(mdcvAV.count, 24)
        XCTAssertEqual(mdcvPNG.count, 24)
        XCTAssertNotEqual(mdcvAV, mdcvPNG) // G,B,R,W vs R,G,B,W
        XCTAssertEqual(HDRMasteringStats.clliPayload(maxCLL: 1624, maxFALL: 203).count, 4)
        XCTAssertEqual(HDRMasteringStats.pngClliPayload(maxCLL: 1624, maxFALL: 203).count, 8)
    }

    func testHDRFilmicDeliveryMidGreyAnchorAndMatchedSDRBase() {
        let w = 8, h = 1
        var linear: [Float] = [
            0.0, 0.0, 0.0, 1.0,
            0.18, 0.18, 0.18, 1.0,
            1.0, 1.0, 1.0, 1.0,
            2.0, 2.0, 2.0, 1.0,
            4.0, 4.0, 4.0, 1.0,
            8.0, 8.0, 8.0, 1.0,
            16.0, 16.0, 16.0, 1.0,
            32.0, 32.0, 32.0, 1.0,
        ]
        HDRFilmicDelivery.applyPrintHDR(
            linearDisplayP3: &linear, width: w, height: h,
            headroomStops: 3.0, shoulder: 0.5, specularExpansion: 0.0, highlightChroma: 0.65)
        // Mid-grey (0.18) stays strictly anchored.
        XCTAssertEqual(linear[1 * 4 + 0], 0.18, accuracy: 0.01)
        // Speculars exceed 1.0 and stay bounded at 2^3.0 = 8.0.
        XCTAssertGreaterThan(linear[5 * 4 + 0], 2.0)
        XCTAssertLessThanOrEqual(linear[7 * 4 + 0], 8.05)

        let sdrNeutral = HDRFilmicDelivery.makeMatchedSDRBase(
            fromHDRLinearDisplayP3: linear, width: w, height: h, sdrRollOff: 0.5, sdrTrimEV: 0.0)
        let sdrBright = HDRFilmicDelivery.makeMatchedSDRBase(
            fromHDRLinearDisplayP3: linear, width: w, height: h, sdrRollOff: 0.5, sdrTrimEV: 0.5)
        // Matched SDR base is bounded in [0, 1] and responds monotonically to sdrTrimEV.
        for i in 0..<w {
            XCTAssertGreaterThanOrEqual(sdrNeutral[i * 4], 0)
            XCTAssertLessThanOrEqual(sdrNeutral[i * 4], 1.001)
        }
        XCTAssertGreaterThan(sdrBright[1 * 4], sdrNeutral[1 * 4])
    }

    func testISO21496GainMapRoundTrip() {
        let w = 16, h = 16
        var hdr = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let t = Float(x) / Float(w - 1)
                let v = pow(2.0, t * 5.0 - 2.0) // 0.25 .. 8.0
                let i = (y * w + x) * 4
                hdr[i] = v; hdr[i + 1] = v * 0.9; hdr[i + 2] = v * 0.8; hdr[i + 3] = 1
            }
        }
        let sdr = HDRFilmicDelivery.makeMatchedSDRBase(
            fromHDRLinearDisplayP3: hdr, width: w, height: h, sdrRollOff: 0.5, sdrTrimEV: 0.0)
        let gm = ISO21496GainMap.compute(
            sdrLinearDisplayP3: sdr, hdrLinearDisplayP3: hdr, width: w, height: h,
            targetHeadroomStops: 3.0)
        XCTAssertGreaterThan(gm.metadata.alternateHeadroom, 2.0)

        // Binary APP2 metadata round-trip.
        let encodedMeta = ISO21496GainMap.encodeISOPayload(gm.metadata)
        let decodedMeta = ISO21496GainMap.decodeISOPayload(encodedMeta)
        XCTAssertNotNil(decodedMeta)
        XCTAssertEqual(decodedMeta!.alternateHeadroom, gm.metadata.alternateHeadroom, accuracy: 0.001)

        // Applying at displayHeadroom = 0 recovers SDR; at full headroom recovers HDR.
        let atSDR = ISO21496GainMap.apply(
            sdrLinearDisplayP3: sdr, gainMapRGB8: gm.gainMapRGB8, width: w, height: h,
            metadata: gm.metadata, displayHeadroomStops: 0)
        let atHDR = ISO21496GainMap.apply(
            sdrLinearDisplayP3: sdr, gainMapRGB8: gm.gainMapRGB8, width: w, height: h,
            metadata: gm.metadata, displayHeadroomStops: gm.metadata.alternateHeadroom)
        XCTAssertEqual(atSDR[(w - 1) * 4], sdr[(w - 1) * 4], accuracy: 0.02)
        XCTAssertEqual(atHDR[(w - 1) * 4], hdr[(w - 1) * 4], accuracy: 0.25)
    }

    func testPortableHDRWritersEXRTIFF() throws {
        let w = 24, h = 16
        var hdr = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let v = Float(x) / Float(w - 1) * 6.0 // 0 .. 6.0 (+2.58 EV)
                hdr[i] = v; hdr[i + 1] = v * 0.85; hdr[i + 2] = v * 0.7; hdr[i + 3] = 1
            }
        }

        // OpenEXR 16-bit half & 32-bit float
        for depth in [HDREXRBitDepth.half16, .float32] {
            let data = OpenEXRWriter.encode(
                linearDisplayP3: hdr, width: w, height: h,
                depth: depth, gamut: .rec2020)
            XCTAssertEqual(Array(data.prefix(4)), [0x76, 0x2F, 0x31, 0x01], "EXR magic mismatch")
            XCTAssertGreaterThan(data.count, 128)
        }

        // 32-bit Float TIFF
        let tiffData = Float32TIFFWriter.encode(
            linearDisplayP3: hdr, width: w, height: h, gamut: .displayP3)
        XCTAssertEqual(Array(tiffData.prefix(4)), [0x49, 0x49, 0x2A, 0x00])
        XCTAssertGreaterThan(tiffData.count, w * h * 12)
    }

    #if canImport(ImageIO) && canImport(CoreGraphics)
    func testAppleHDRStillEncoderAllFormatsAndPrintFrame() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-hdr-apple-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let w = 32, h = 24
        var hdr = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let v: Float = x >= w / 2 ? 6.0 : 0.18
                hdr[i] = v; hdr[i + 1] = v; hdr[i + 2] = v; hdr[i + 3] = 1
            }
        }
        let sdrLinear = HDRFilmicDelivery.makeMatchedSDRBase(
            fromHDRLinearDisplayP3: hdr, width: w, height: h, sdrRollOff: 0.5, sdrTrimEV: 0)
        // Build matched SDR CGImage for gain-map base.
        var sdrBytes = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            for c in 0..<3 {
                let s = ColorScience.linearToSrgb(min(max(sdrLinear[i * 4 + c], 0), 1))
                sdrBytes[i * 4 + c] = UInt8((s * 255).rounded())
            }
        }
        let sdrProvider = try XCTUnwrap(CGDataProvider(data: Data(sdrBytes) as CFData))
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let sdrCG = try XCTUnwrap(CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: w * 4, space: p3,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: sdrProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))

        let request = HDRStillEncoderApple.Request(
            sdrImage: sdrCG,
            hdrLinearDisplayP3: hdr,
            width: w, height: h,
            quality: 0.92,
            transfer: .pq,
            exrDepth: .half16,
            linearGamut: .rec2020,
            targetHeadroomStops: 3.0)

        for (mime, ext) in [
            ("image/heic", "heic"),
            ("image/jpeg", "jpg"),
            ("image/png", "png"),
            ("image/avif", "avif"),
            ("image/x-exr", "exr"),
            ("image/tiff", "tiff"),
        ] {
            let out = dir.appendingPathComponent("out.\(ext)")
            try HDRStillEncoderApple.write(request, mimeType: mime, to: out)
            let data = try Data(contentsOf: out)
            XCTAssertGreaterThan(data.count, 100, "\(mime) produced empty file")
            if mime == "image/png" {
                XCTAssertNotNil(data.range(of: Data("cICP".utf8)), "PQ PNG missing cICP chunk")
                XCTAssertNotNil(data.range(of: Data("mDCv".utf8)), "PQ PNG missing mDCv chunk")
                XCTAssertNotNil(data.range(of: Data("cLLi".utf8)), "PQ PNG missing cLLi chunk")
            }
            // ImageIO can read every written format cleanly.
            let src = try XCTUnwrap(CGImageSourceCreateWithURL(out as CFURL, nil), "ImageIO failed on \(mime)")
            let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil), "ImageIO decode failed on \(mime)")
            XCTAssertEqual(img.width, w)
            XCTAssertEqual(img.height, h)
        }

        // Paper mat stays SDR (<= 1.0) while photo preserves HDR (> 1.0)!
        let frameCfg = PrintFrameConfiguration(
            frame: .mount, formatID: "135", stockID: "gold200", paper: .screen)
        let framed = try XCTUnwrap(PrintFrameRenderer.renderExtendedLinear(
            hdr, width: w, height: h, configuration: frameCfg))
        XCTAssertGreaterThan(framed.width, w)
        XCTAssertGreaterThan(framed.height, h)
        // Top-left corner (paper mat) must be anchored <= 1.05.
        XCTAssertLessThanOrEqual(framed.pixels[0], 1.05)
        // Bright photo region inside right half must retain HDR peak > 2.0!
        var maxPhoto: Float = 0
        for y in (framed.height / 3)..<(framed.height * 2 / 3) {
            for x in (framed.width / 2)..<(framed.width * 3 / 4) {
                maxPhoto = max(maxPhoto, framed.pixels[(y * framed.width + x) * 4])
            }
        }
        XCTAssertGreaterThan(maxPhoto, 2.0, "Paper mat print frame should preserve photo HDR peaks")
    }

    func testClampOuterFrameToSDRAndFilmPositiveFrameStaySDR() throws {
        // 1. Direct quad clamping on a tilted picture gate.
        let w = 64, h = 48
        var buf = [Float](repeating: 1, count: w * h * 4)
        for i in 0..<(w * h) {
            buf[i * 4] = 4.0; buf[i * 4 + 1] = 3.0; buf[i * 4 + 2] = 2.0; buf[i * 4 + 3] = 1.0
        }
        let quad: [SIMD2<Float>] = [
            SIMD2(12, 8), SIMD2(52, 10), SIMD2(50, 40), SIMD2(10, 38),
        ]
        HDRFilmicDelivery.clampOuterFrameToSDR(
            linearDisplayP3: &buf, width: w, height: h, pictureQuad: quad, featherPixels: 1.5)
        // Outer corners must be strictly <= 1.0 (hue-preserving: 4:3:2 -> 1.0, 0.75, 0.5).
        XCTAssertLessThanOrEqual(buf[0], 1.0001)
        XCTAssertEqual(buf[0], 1.0, accuracy: 1e-4)
        XCTAssertEqual(buf[1], 0.75, accuracy: 1e-4)
        XCTAssertEqual(buf[2], 0.50, accuracy: 1e-4)
        let br = ((h - 1) * w + (w - 1)) * 4
        XCTAssertLessThanOrEqual(buf[br], 1.0001)
        // Center pixel inside the tilted quad keeps full HDR headroom untouched.
        let mid = ((h / 2) * w + (w / 2)) * 4
        XCTAssertEqual(buf[mid], 4.0, accuracy: 1e-4)

        // 2. PrintFrame.filmPositive ("Film Border Positive" = inverted negative strip) must keep
        // every pixel outside placement.imageRect strictly <= 1.0 SDR even when the developed strip
        // carries > 1.0 values outside the gate.
        let cfg = PrintFrameConfiguration(
            frame: .filmPositive, formatID: "35mm", stockID: "gold200", paper: .screen)
        let strip = try XCTUnwrap(PrintFramePlacement.filmStrip(width: 96, height: 64, configuration: cfg))
        let devW = 96 + strip.left + strip.right
        let devH = 64 + strip.top + strip.bottom
        var stripLinear = [Float](repeating: 1, count: devW * devH * 4)
        for i in 0..<(devW * devH) {
            stripLinear[i * 4] = 3.5; stripLinear[i * 4 + 1] = 3.2; stripLinear[i * 4 + 2] = 2.8; stripLinear[i * 4 + 3] = 1.0
        }
        let framed = try XCTUnwrap(PrintFrameRenderer.renderExtendedLinear(
            stripLinear, width: devW, height: devH, configuration: cfg, edge: strip))
        let placement = PrintFrameRenderer.layout(width: 96, height: 64, configuration: cfg, edge: strip)
        let r = placement.imageRect
        let x0 = Int(ceil(r.minX)), x1 = Int(floor(r.maxX))
        let y0 = Int(ceil(Double(framed.height) - r.maxY))
        let y1 = Int(floor(Double(framed.height) - r.minY))
        var maxOuter: Float = 0
        var maxInner: Float = 0
        for y in 0..<framed.height {
            for x in 0..<framed.width {
                let i = (y * framed.width + x) * 4
                let p = max(framed.pixels[i], max(framed.pixels[i + 1], framed.pixels[i + 2]))
                if x < x0 || x >= x1 || y < y0 || y >= y1 {
                    maxOuter = max(maxOuter, p)
                } else {
                    maxInner = max(maxInner, p)
                }
            }
        }
        XCTAssertLessThanOrEqual(maxOuter, 1.0001, "Inverted negative outer frame must not fall into HDR")
        XCTAssertGreaterThan(maxInner, 2.5, "Photograph inside Film Border Positive must keep HDR highlights")
    }
    #endif
}
