import Foundation
import XCTest
@testable import FotufilmHost
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmEditModel)
import FotufilmEditModel
#endif
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif
#if canImport(AVFoundation)
import AVFoundation
import CoreMedia
#endif

final class HostHDRTests: XCTestCase {
    func testHostHdrHistogramGPUAndCPUParity() throws {
        let engine: HostEngine
        do { engine = try HostEngine() } catch { throw XCTSkip("\(error)") }
        let w = 64, h = 48
        var linear = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let t = Float(x) / Float(w - 1)
                // Span from 0.0 (shadow clip) through 0.18, 1.0, up to 10.0 (> +3 EV target clip)
                let v: Float = x == 0 ? 0.0 : (x == w - 1 ? 10.0 : t * 4.5)
                linear[i] = v; linear[i + 1] = v * 0.9; linear[i + 2] = v * 0.8; linear[i + 3] = 1
            }
        }
        let cpu = HostHdrHistogram.computeCPU(
            linearDisplayP3: linear, width: w, height: h,
            targetHeadroomStops: 3.0, displayHeadroomStops: 2.0, hdrActive: true)
        let routed = engine.computeHdrHistogram(
            linearDisplayP3: linear, width: w, height: h,
            targetHeadroomStops: 3.0, displayHeadroomStops: 2.0, hdrActive: true,
            engineOverride: .vogel)
        XCTAssertEqual(cpu.red.count, 384)
        XCTAssertEqual(routed.red.count, 384)
        XCTAssertEqual(routed.validPixelCount, cpu.validPixelCount)
        XCTAssertGreaterThan(routed.hdrPixelCount, 0)
        XCTAssertGreaterThan(routed.shadowClipRGB.0, 0)
        XCTAssertGreaterThan(routed.hdrTargetClipRGB.0, 0)
        XCTAssertGreaterThan(routed.displayClipRGB.0, 0)
        XCTAssertEqual(routed.peakLinear, 10.0, accuracy: 0.05)

        // Binary payload layout: 4*384 + 5*256 = 2816 UInt32s = 11264 bytes.
        let bytes = routed.encodeAnswer().binsBytes
        XCTAssertEqual(bytes.count, (4 * 384 + 5 * 256) * 4)
    }

    func testHistogramContinuousDensityAcrossZeroEV() {
        // Uniform linear ramp spanning [0.5, 2.0] across 0 EV (L = 1.0).
        let w = 2000, h = 4
        var buf = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let v = 0.5 + 1.5 * Float(x) / Float(w - 1)
                let i = (y * w + x) * 4
                buf[i] = v; buf[i + 1] = v; buf[i + 2] = v; buf[i + 3] = 1
            }
        }
        let hist = HostHdrHistogram.computeCPU(
            linearDisplayP3: buf, width: w, height: h,
            targetHeadroomStops: 3.0, displayHeadroomStops: 3.0, hdrActive: true)
        // With equal-width 1/256 SDR bins, bin 255 matches bin 254 (no half-width notch!).
        let b254 = Double(hist.red[254])
        let b255 = Double(hist.red[255])
        let b256 = Double(hist.red[256])
        XCTAssertGreaterThan(b255, 0)
        XCTAssertGreaterThan(b256, 0)
        XCTAssertGreaterThan(b255 / max(b254, 1), 0.75, "SDR bin 255 must not be half-width")
        // Scaling HDR bin 256 by ΔL_SDR(255) / ΔL_HDR(256) matches SDR bin 255 density seamlessly.
        let hdrDensityScale = 0.00886728 / 0.02189715
        let ratio = (b256 * hdrDensityScale) / max(b255, 1)
        XCTAssertGreaterThan(ratio, 0.80)
        XCTAssertLessThan(ratio, 1.25)
    }

    func testInvertedNegativeOuterFrameStaysSDRAndToneCurveHasNoHardClip() throws {
        #if !FOTUFILM_VOGEL_ENABLED
        throw XCTSkip("Vogel is not linked into this build")
        #else
        let engine: HostEngine
        do { engine = try HostEngine() } catch { throw XCTSkip("\(error)") }
        let service = engine.service

        // Synthetic scanned negative: dark opaque outer holder frame -> clear orange rebate ->
        // exposed interior photo with a dense specular highlight patch.
        let w = 160, h = 120
        var scan = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let inWindow = x >= 24 && x < w - 24 && y >= 18 && y < h - 18
                let inPhoto = x >= 34 && x < w - 34 && y >= 26 && y < h - 26
                if !inWindow {
                    // Opaque dark film holder (blocks backlight -> inverts to white!).
                    scan[i] = 0.0008; scan[i + 1] = 0.0006; scan[i + 2] = 0.0005
                } else if !inPhoto {
                    if x >= 26 && x < 30 && y >= 28 && y < 34 {
                        // Realistic edge lettering mark on the clear film rebate (outside picture gate).
                        scan[i] = 0.018; scan[i + 1] = 0.008; scan[i + 2] = 0.0035
                    } else {
                        // Clear orange film base / rebate.
                        scan[i] = 0.72; scan[i + 1] = 0.34; scan[i + 2] = 0.14
                    }
                } else if x >= 68 && x < 92 && y >= 48 && y < 72 {
                    // Dense negative specular highlight inside picture area.
                    scan[i] = 0.018; scan[i + 1] = 0.008; scan[i + 2] = 0.0035
                } else {
                    // Normal midtone scene exposure.
                    scan[i] = 0.22; scan[i + 1] = 0.10; scan[i + 2] = 0.042
                }
                scan[i + 3] = 1.0
            }
        }
        let img = HostImage(rgba: scan, width: w, height: h, contentHeadroom: 1, alreadyOpaque: true)
        let handle = service.register(img)
        let negScan = HostNegativeScan(scan: img, source: nil) { _ in nil }
        service.negativeScans.add(negScan, handle: handle)

        func makeRenderReq(clampOuterFrameHDR: Bool?) -> [String: Any] {
            var neg: [String: Any] = [
                "reading": WebNativeEdit.Negative.currentReading,
                "border": [0.72, 0.34, 0.14],
            ]
            if let clampOuterFrameHDR {
                neg["clampOuterFrameHDR"] = clampOuterFrameHDR
            }
            return [
                "handle": handle,
                "edit": [
                    "stock": "gold200",
                    "negative": neg,
                ],
                "profileRequest": [
                    "medium": "screen",
                    "controls": [
                        "printHdrEnabled": true,
                        "printHdrHeadroom": 3.0,
                        "printHdrShoulder": 0.5,
                        "printHdrSpecularExpansion": 0.5,
                    ],
                ],
                "renderEngine": "vogel",
            ]
        }

        // 1. Default OFF: opaque holder stays <= 1.0 SDR (via Vogel shader), while rebate lettering
        // outside the picture gate is not quad-clamped until the toggle is enabled.
        let defaultReq = makeRenderReq(clampOuterFrameHDR: nil)
        let renderAns = try service.call("render", params: JSONSerialization.data(withJSONObject: defaultReq), payload: nil)
        let renderJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: renderAns.json) as? [String: Any])
        XCTAssertEqual(renderJSON["hdrActive"] as? Bool, true)

        let defaultMaster = try XCTUnwrap(service.lastLinearMaster)
        var maxHolderDefault: Float = 0
        for y in 0..<12 {
            for x in 0..<defaultMaster.width {
                let i = (y * defaultMaster.width + x) * 4
                maxHolderDefault = max(maxHolderDefault, max(defaultMaster.hdrLinear[i], max(defaultMaster.hdrLinear[i + 1], defaultMaster.hdrLinear[i + 2])))
            }
        }
        XCTAssertLessThanOrEqual(maxHolderDefault, 1.001, "Opaque holder frame must stay <= 1.0 SDR")

        var maxRebateLetterDefault: Float = 0
        for y in 28..<34 {
            for x in 26..<30 {
                let i = (y * defaultMaster.width + x) * 4
                maxRebateLetterDefault = max(maxRebateLetterDefault, max(defaultMaster.hdrLinear[i], max(defaultMaster.hdrLinear[i + 1], defaultMaster.hdrLinear[i + 2])))
            }
        }
        XCTAssertGreaterThan(maxRebateLetterDefault, 1.05, "Quad clamping must be off by default")

        // 2. Toggle ON: rebate lettering outside picture quad is clamped strictly <= 1.0 SDR while
        // interior highlights retain full HDR.
        let clampedReq = makeRenderReq(clampOuterFrameHDR: true)
        _ = try service.call("render", params: JSONSerialization.data(withJSONObject: clampedReq), payload: nil)
        let clampedMaster = try XCTUnwrap(service.lastLinearMaster)

        var maxRebateLetterClamped: Float = 0
        for y in 28..<34 {
            for x in 26..<30 {
                let i = (y * clampedMaster.width + x) * 4
                maxRebateLetterClamped = max(maxRebateLetterClamped, max(clampedMaster.hdrLinear[i], max(clampedMaster.hdrLinear[i + 1], clampedMaster.hdrLinear[i + 2])))
            }
        }
        XCTAssertLessThanOrEqual(maxRebateLetterClamped, 1.001, "Outer rebate/edge lettering must stay <= 1.0 SDR when Clamp Outer Frame to SDR is enabled")

        var maxInterior: Float = 0
        for y in 52..<68 {
            for x in 72..<88 {
                let i = (y * clampedMaster.width + x) * 4
                maxInterior = max(maxInterior, max(clampedMaster.hdrLinear[i], max(clampedMaster.hdrLinear[i + 1], clampedMaster.hdrLinear[i + 2])))
            }
        }
        XCTAssertGreaterThan(maxInterior, 1.05, "Interior highlights of inverted negative must retain HDR")

        // Tone curve RPC in Print HDR mode must roll off smoothly without hard-clipping flat at 1.0!
        let tcAns = try service.call("toneCurve", params: JSONSerialization.data(withJSONObject: ["render": clampedReq]), payload: nil)
        let tcJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: tcAns.json) as? [String: Any])
        let green = try XCTUnwrap(tcJSON["green"] as? [Double])
        XCTAssertEqual(green.count, 256)
        XCTAssertLessThan(green[170], 0.995, "HDR tone curve should roll off smoothly instead of hard-clipping early")
        #endif
    }

    func testHostHdrCompositeOverlaysAndPreviewSDR() {
        let w = 8, h = 4
        var hdr = [Float](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            let v: Float = i % 4 == 0 ? 0.0 : (i % 4 == 1 ? 0.5 : (i % 4 == 2 ? 2.5 : 10.0))
            hdr[i * 4] = v; hdr[i * 4 + 1] = v; hdr[i * 4 + 2] = v; hdr[i * 4 + 3] = 1
        }
        // Preview SDR on extended surface clamps to <= 1.0.
        let sdrBytes = HostHdrComposite.composite(
            hdrLinear: hdr, sdrLinear: nil, width: w, height: h,
            targetHeadroomStops: 3.0, displayHeadroomStops: 3.0,
            sdrRollOff: 0.5, sdrTrimEV: 0.0,
            inspect: HostHdrInspect(previewSDR: true), extended: true, hdrActive: true)
        XCTAssertEqual(sdrBytes.count, w * h * 8)

        // HDR Zone overlay paints bright >1.0 pixels with false color (R != B).
        let zoneBytes = HostHdrComposite.composite(
            hdrLinear: hdr, sdrLinear: nil, width: w, height: h,
            targetHeadroomStops: 3.0, displayHeadroomStops: 2.0,
            sdrRollOff: 0.5, sdrTrimEV: 0.0,
            inspect: HostHdrInspect(hdrZoneOverlay: true), extended: false, hdrActive: true)
        XCTAssertEqual(zoneBytes.count, w * h * 4)
        // Pixel 2 (2.5 linear, +1.32 EV -> green/yellow zone) should no longer be neutral grey!
        let r2 = zoneBytes[2 * 4], g2 = zoneBytes[2 * 4 + 1], b2 = zoneBytes[2 * 4 + 2]
        XCTAssertFalse(r2 == g2 && g2 == b2, "HDR Zone overlay should tint HDR highlights")

        // Shadow & highlight clipping overlays paint vivid blue on crushed shadows & vivid red on clipped peaks.
        let clipBytes = HostHdrComposite.composite(
            hdrLinear: hdr, sdrLinear: nil, width: w, height: h,
            targetHeadroomStops: 3.0, displayHeadroomStops: 3.0,
            sdrRollOff: 0.5, sdrTrimEV: 0.0,
            inspect: HostHdrInspect(shadowClipOverlay: true, highlightClipOverlay: true),
            extended: false, hdrActive: true)
        XCTAssertGreaterThan(Int(clipBytes[2]), 220)
        XCTAssertGreaterThan(Int(clipBytes[2]) - Int(clipBytes[0]), 100)
        XCTAssertGreaterThan(Int(clipBytes[3 * 4]), 220)
        XCTAssertGreaterThan(Int(clipBytes[3 * 4]) - Int(clipBytes[3 * 4 + 2]), 100)
    }

    func testAPrintFrameLeavesTheHistogramOfThePhotograph() throws {
        #if !FOTUFILM_VOGEL_ENABLED
        throw XCTSkip("Vogel is not linked into this build")
        #else
        guard HostPlatform.current.frames != nil else { throw XCTSkip("This platform draws no frames.") }
        let engine: HostEngine
        do { engine = try HostEngine() } catch { throw XCTSkip("\(error)") }
        let service = engine.service

        // Dark at the left and the top, so a histogram cut from the wrong place would show.
        let w = 60, h = 40
        var scene = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let v = 0.3 * Float(x + 2 * y + 1) / Float(w + 2 * h)
                scene[i] = v; scene[i + 1] = v; scene[i + 2] = v
            }
        }
        let handle = service.register(HostImage(rgba: scene, width: w, height: h,
                                                contentHeadroom: 1, alreadyOpaque: true))
        func histogram(_ frame: String, margin: Double = 1, hdr: Bool) throws -> (json: [String: Any], bins: [UInt8]) {
            let profile: [String: Any] = hdr ? ["printHdrEnabled": true, "printHdrHeadroom": 3.0] : [:]
            let request: [String: Any] = [
                "handle": handle, "renderEngine": "vogel",
                "edit": ["stock": "gold200", "profile": profile],
                "profileRequest": ["medium": "endura-premier", "controls": profile],
                "printFrame": ["kind": "print-frame", "stock": "gold200", "frame": frame, "margin": margin,
                               "medium": "endura-premier", "width": 1, "height": 1],
            ]
            let render = try service.call("render", params: JSONSerialization.data(withJSONObject: request), payload: nil)
            let rendered = try XCTUnwrap(JSONSerialization.jsonObject(with: render.json) as? [String: Any])
            if frame != "none" {
                XCTAssertGreaterThan(try XCTUnwrap(rendered["width"] as? Int), w, frame)
            }
            let answer = try service.call("hdrHistogram", params: Data("{}".utf8), payload: nil)
            return (try XCTUnwrap(JSONSerialization.jsonObject(with: answer.json) as? [String: Any]), answer.payload)
        }
        for hdr in [false, true] {
            let plain = try histogram("none", hdr: hdr)
            XCTAssertEqual(plain.json["count"] as? Int, w * h)
            for (frame, margin) in [("mount", 1.0), ("mount", 2.5), ("darkMount", 1), ("socialPortrait", 1), ("paper", 1)] {
                let framed = try histogram(frame, margin: margin, hdr: hdr)
                XCTAssertEqual(framed.json["count"] as? Int, w * h, "\(frame) \(margin), HDR \(hdr)")
                XCTAssertEqual(framed.bins, plain.bins, "\(frame) \(margin), HDR \(hdr)")
            }
            // A film border develops its rebate with the photograph, and leaves it out all the same.
            XCTAssertEqual(try histogram("filmPositive", hdr: hdr).json["count"] as? Int, w * h)
        }
        #endif
    }

    func testHostServicePrintHDRRenderHistogramAndExports() throws {
        #if !FOTUFILM_VOGEL_ENABLED
        throw XCTSkip("Vogel is not linked into this build")
        #else
        let engine: HostEngine
        do { engine = try HostEngine() } catch { throw XCTSkip("\(error)") }
        let service = engine.service
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-host-hdr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Register a synthetic HDR scene with bright speculars (> +3 EV).
        let w = 64, h = 48
        var scene = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let v: Float = x > w * 2 / 3 ? 12.0 : (x < w / 4 ? 0.01 : 0.18)
                scene[i] = v; scene[i + 1] = v; scene[i + 2] = v; scene[i + 3] = 1
            }
        }
        let image = HostImage(width: w, height: h, contentHeadroom: 12.0) { rw, rh in
            rw == w && rh == h ? scene : AreaResample.reduce(scene, width: w, height: h, to: rw, rh)
        }
        let handle = service.register(image)

        // Render with Print HDR enabled on RA-4 paper (previously SDR-only!).
        let editDict: [String: Any] = [
            "stock": "gold200",
            "profile": [
                "printHdrEnabled": true,
                "printHdrHeadroom": 3.0,
                "printHdrShoulder": 0.5,
                "printHdrSpecularExpansion": 0.5,
                "printHdrHighlightChroma": 0.65,
                "printHdrSdrRollOff": 0.5,
                "printHdrSdrTrim": 0.0,
            ],
        ]
        let renderReq: [String: Any] = [
            "handle": handle,
            "edit": editDict,
            "profileRequest": [
                "medium": "endura-premier",
                "controls": editDict["profile"]!,
            ],
            "renderEngine": "vogel",
            "hdrInspect": [
                "previewSDR": false,
                "hdrZoneOverlay": false,
            ],
        ]
        let renderAns = try service.call("render", params: JSONSerialization.data(withJSONObject: renderReq), payload: nil)
        let renderJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: renderAns.json) as? [String: Any])
        XCTAssertEqual(renderJSON["hdrActive"] as? Bool, true)

        // Fetch Lightroom-style 384-bin HDR histogram via RPC.
        let histAns = try service.call("hdrHistogram", params: Data("{}".utf8), payload: nil)
        let histJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: histAns.json) as? [String: Any])
        XCTAssertEqual(histJSON["hdrActive"] as? Bool, true)
        XCTAssertEqual(histJSON["sdrBins"] as? Int, 256)
        XCTAssertEqual(histJSON["hdrBins"] as? Int, 128)
        XCTAssertGreaterThan((histJSON["peakLinear"] as? Double) ?? 0, 1.1)
        XCTAssertEqual(histAns.payload.count, (4 * 384 + 5 * 256) * 4)

        // Export options report HDR available & Print HDR enabled on RA-4 paper.
        let optAns = try service.call("exportOptions", params: JSONSerialization.data(withJSONObject: renderReq), payload: nil)
        let optJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: optAns.json) as? [String: Any])
        XCTAssertEqual(optJSON["hdr"] as? Bool, true)
        XCTAssertEqual(optJSON["printHDREnabled"] as? Bool, true)

        // Export HEIC gain map, 16-bit cICP PQ PNG, and 16-bit half EXR!
        for (mime, ext) in [("image/heic", "heic"), ("image/png", "png"), ("image/x-exr", "exr")] {
            var expReq = renderReq
            let outPath = dir.appendingPathComponent("print_hdr.\(ext)").path
            expReq["path"] = outPath
            expReq["type"] = mime
            expReq["hdr"] = true
            expReq["hdrTransfer"] = "pq"
            expReq["exrDepth"] = 16
            expReq["hdrGamut"] = "rec2020"
            _ = try service.call("export", params: JSONSerialization.data(withJSONObject: expReq), payload: nil)
            XCTAssertTrue(FileManager.default.fileExists(atPath: outPath), "Missing \(mime) export")
        }

        // With HDR off in the export, the file is the print with HDR Output off.
        func standardRange(hdrOutput: Bool, _ space: String) throws -> Data {
            var request = renderReq
            var controls = try XCTUnwrap(editDict["profile"] as? [String: Any])
            controls["printHdrEnabled"] = hdrOutput
            request["edit"] = ["stock": "gold200", "profile": controls]
            request["profileRequest"] = ["medium": "endura-premier", "controls": controls]
            let path = dir.appendingPathComponent("sdr-\(hdrOutput)-\(space).tiff").path
            request["path"] = path
            request["type"] = "image/tiff"
            request["hdr"] = false
            request["colorSpace"] = space
            request["metadata"] = "strip"
            _ = try service.call("export", params: JSONSerialization.data(withJSONObject: request), payload: nil)
            return try Data(contentsOf: URL(fileURLWithPath: path))
        }
        for space in ["display-p3", "srgb"] {
            XCTAssertEqual(try standardRange(hdrOutput: true, space),
                           try standardRange(hdrOutput: false, space), space)
        }
        #endif
    }

    #if canImport(AVFoundation)
    func testAVFoundationVideoWriterPQAndHLGColorimetry() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-video-hdr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let w = 64, h = 48
        var pixels = [Float](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            pixels[i * 4] = 3.5; pixels[i * 4 + 1] = 2.5; pixels[i * 4 + 2] = 1.5; pixels[i * 4 + 3] = 1.0
        }
        guard let hevc = HostVideoFormat.deliveries.first(where: { $0.id == "hevc10" }) else {
            throw XCTSkip("No hevc10 format")
        }

        for transfer in [HDRTransferFunction.pq, .hlg] {
            let outURL = dir.appendingPathComponent("test_\(transfer.rawValue).mp4")
            let writer = AVFoundationVideoWriter()
            try writer.begin(HostVideoDelivery(
                url: outURL, format: hevc, width: w, height: h, frameRate: 24,
                bitrate: .automatic, shoulderKnee: 0.85, range: 0...(3.0 / 24.0),
                audio: nil, hdr: true, hdrTransfer: transfer, hdrHeadroomStops: 3.0))
            try pixels.withUnsafeBytes { raw in
                for f in 0..<3 {
                    try writer.append(raw, at: Double(f) / 24.0)
                }
            }
            try writer.finish()

            // Verify AVAsset track color transfer function matches PQ vs HLG!
            let asset = AVURLAsset(url: outURL)
            let sem = DispatchSemaphore(value: 0)
            var foundTransfer: String?
            var foundPrimaries: String?
            Task {
                if let track = try? await asset.loadTracks(withMediaType: .video).first,
                   let descs = try? await track.load(.formatDescriptions),
                   let desc = descs.first {
                    foundTransfer = CMFormatDescriptionGetExtension(
                        desc, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                    foundPrimaries = CMFormatDescriptionGetExtension(
                        desc, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String
                }
                sem.signal()
            }
            sem.wait()
            XCTAssertEqual(foundPrimaries, kCVImageBufferColorPrimaries_ITU_R_2020 as String)
            let expectedTransfer = transfer == .pq
                ? (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
                : (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
            XCTAssertEqual(foundTransfer, expectedTransfer, "Expected \(transfer) transfer tag in HEVC track")
        }
    }
    #endif
}
