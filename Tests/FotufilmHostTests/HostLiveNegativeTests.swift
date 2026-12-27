import XCTest
import CFotufilmHost
@testable import FotufilmHost
import FotufilmCore
import FotufilmEditModel
import FotufilmImaging
#if canImport(CoreGraphics) && canImport(ImageIO)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif

#if canImport(Metal) && canImport(CoreGraphics) && canImport(ImageIO) && FOTUFILM_VOGEL_ENABLED
final class HostLiveNegativeTests: XCTestCase {
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private func makeService() throws -> (HostService, OpaquePointer) {
        guard VogelDeveloper.locateShaderDirectory() != nil,
              VogelDeveloper.locatePackPath() != nil else {
            throw XCTSkip("Vogel shaders or catalog pack unavailable")
        }
        var error: UnsafeMutablePointer<CChar>?
        guard let engine = fotufilm_engine_create(&error) else {
            defer { fotufilm_free(error) }
            throw XCTSkip(error.map { String(cString: $0) } ?? "no engine")
        }
        let service = Unmanaged<HostEngine>.fromOpaque(UnsafeRawPointer(engine))
            .takeUnretainedValue().service
        service.negativeScans = HostNegativeScans(lights: HostNegativeLightFrames(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("fotufilm-live-lights-\(UUID().uuidString)")))
        return (service, engine)
    }

    private func call(_ service: HostService, _ method: String, _ params: [String: Any],
                      payload: [UInt8]? = nil) throws -> (json: [String: Any], payload: [UInt8]) {
        let data = try JSONSerialization.data(withJSONObject: params)
        let answer = try payload.map { bytes in
            try bytes.withUnsafeBytes { try service.call(method, params: data, payload: $0) }
        } ?? service.call(method, params: data, payload: nil)
        let json = try JSONSerialization.jsonObject(with: answer.json) as? [String: Any] ?? [:]
        return (json, answer.payload)
    }

    private func srgbEncode(_ u: Float) -> UInt8 {
        let c = min(max(u, 0), 1)
        let s: Float = c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1.0 / 2.4) - 0.055
        return UInt8(min(max((s * 255.0).rounded(), 0), 255))
    }

    private func srgbDecode(_ b: UInt8) -> Float {
        let v = Float(b) / 255.0
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    /// Synthesizes an 8-bit sRGB RGBA buffer simulating an orange-masked color negative scan.
    private func syntheticNegativeSRGB(width: Int, height: Int, densityOffset: Float = 0) -> [UInt8] {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let v = Float(y) / Float(max(height - 1, 1))
            for x in 0..<width {
                let u = Float(x) / Float(max(width - 1, 1))
                // Unexposed orange film border around edges + tonal ramp & color patch inside.
                let dR: Float
                let dG: Float
                let dB: Float
                if u < 0.03 {
                    // Opaque film holder on left edge
                    dR = 3.8; dG = 3.8; dB = 3.8
                } else if u < 0.08 || u > 0.94 || v < 0.08 || v > 0.92 {
                    // Clear unexposed orange film rebate
                    dR = 0.01; dG = 0.01; dB = 0.01
                } else {
                    let s = (u - 0.08) / 0.86
                    let base = 0.15 + s * 1.25 + densityOffset
                    dR = max(0.02, base + 0.20 * sin(v * 6.28318))
                    dG = max(0.02, base + 0.12 * cos(v * 6.28318))
                    dB = max(0.02, base - 0.15 * sin(v * 6.28318))
                }
                let linR = 0.68 * pow(10.0, -dR)
                let linG = 0.34 * pow(10.0, -dG)
                let linB = 0.18 * pow(10.0, -dB)
                let i = (y * width + x) * 4
                rgba[i + 0] = srgbEncode(linR)
                rgba[i + 1] = srgbEncode(linG)
                rgba[i + 2] = srgbEncode(linB)
                rgba[i + 3] = 255
            }
        }
        return rgba
    }

    private func encodeJPEG(rgba: [UInt8], width: Int, height: Int, quality: Double = 0.92) throws -> [UInt8] {
        var mutable = rgba
        let cgImage: CGImage = try mutable.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: Self.srgbSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ), let img = ctx.makeImage() else {
                throw HostEngine.Failure(description: "Failed to build CGImage for test JPEG")
            }
            return img
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw HostEngine.Failure(description: "Failed to create JPEG destination")
        }
        CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw HostEngine.Failure(description: "Failed to finalize test JPEG")
        }
        return [UInt8](data as Data)
    }

    private func decodePNGToRGBA8(_ png: [UInt8]) throws -> (rgba: [UInt8], width: Int, height: Int) {
        let cfData = Data(png) as CFData
        guard let src = CGImageSourceCreateWithData(cfData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw HostEngine.Failure(description: "Failed to decode PNG")
        }
        let w = cg.width, h = cg.height
        var out = [UInt8](repeating: 0, count: w * h * 4)
        let ok = out.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: cg.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        XCTAssertTrue(ok)
        return (out, w, h)
    }

    private func decodeJPEGToLinearRec2020(_ jpeg: [UInt8]) throws -> (rgba: [Float], width: Int, height: Int) {
        let cfData = Data(jpeg) as CFData
        guard let src = CGImageSourceCreateWithData(cfData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw HostEngine.Failure(description: "Failed to decode JPEG")
        }
        let w = cg.width, h = cg.height
        var srgb = [UInt8](repeating: 0, count: w * h * 4)
        let ok = srgb.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: Self.srgbSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        XCTAssertTrue(ok)
        var lin = [Float](repeating: 1, count: w * h * 4)
        for i in 0..<(w * h) {
            let r = srgbDecode(srgb[i * 4 + 0])
            let g = srgbDecode(srgb[i * 4 + 1])
            let b = srgbDecode(srgb[i * 4 + 2])
            lin[i * 4 + 0] = 0.627403896 * r + 0.329283038 * g + 0.043313066 * b
            lin[i * 4 + 1] = 0.069097289 * r + 0.919540395 * g + 0.011362316 * b
            lin[i * 4 + 2] = 0.016391439 * r + 0.088013308 * g + 0.895595253 * b
            lin[i * 4 + 3] = 1
        }
        return (lin, w, h)
    }

    /// Live positive conversion matches the full Vogel `render` path on the exact same JPEG frame.
    func testLivePositiveMatchesFullVogelRender() throws {
        let (service, engine) = try makeService()
        defer { fotufilm_engine_destroy(engine) }

        let W = 256, H = 170
        let jpeg = try encodeJPEG(rgba: syntheticNegativeSRGB(width: W, height: H), width: W, height: H)
        let (linRec2020, dw, dh) = try decodeJPEGToLinearRec2020(jpeg)
        XCTAssertEqual(dw, W)
        XCTAssertEqual(dh, H)

        // 1. Reference: full Vogel `render` on the same decoded negative scan.
        let scanImage = HostImage(rgba: linRec2020, width: W, height: H, contentHeadroom: 1)
        let handle = service.register(scanImage)
        service.negativeScans.add(HostNegativeScan(scan: scanImage) { _ in nil }, handle: handle)

        let editDict: [String: Any] = [
            "stock": "portra400",
            "params": [String: Any](),
            "negative": [
                "reading": WebNativeEdit.Negative.currentReading,
                "chromaDenoise": 0.5,
            ],
        ]
        let renderReq: [String: Any] = [
            "handle": handle,
            "renderEngine": "vogel",
            "original": false,
            "edit": editDict,
            "profileRequest": ["controls": [String: Any]()],
        ]
        let (renderJSON, renderPayload) = try call(service, "render", renderReq)
        let ranges = renderJSON["payloads"] as? [String: [Int]]
        let frameRange = try XCTUnwrap(ranges?["preview"])
        let refPNG = Array(renderPayload[frameRange[0]..<(frameRange[0] + frameRange[1])])
        let refDecoded = try decodePNGToRGBA8(refPNG)
        XCTAssertEqual(refDecoded.width, W)
        XCTAssertEqual(refDecoded.height, H)

        // 2. Live positive path: calibrate + convert the exact same JPEG.
        _ = try call(service, "negativeLiveCalibrate", [
            "edit": editDict,
            "profileRequest": ["controls": [String: Any]()],
            "toneMode": "frame",
            "format": "rgba8",
            "colorSpace": "display-p3",
            "dither": true,
        ], payload: jpeg)

        let (liveJSON, livePayload) = try call(service, "negativeLiveFrame", [
            "format": "rgba8",
            "colorSpace": "display-p3",
            "toneMode": "frame",
        ], payload: jpeg)

        XCTAssertEqual(liveJSON["width"] as? Int, W)
        XCTAssertEqual(liveJSON["height"] as? Int, H)
        XCTAssertEqual(livePayload.count, W * H * 4)

        var sumAbs = 0
        var diffs = [Int]()
        diffs.reserveCapacity(W * H * 3)
        for i in 0..<(W * H) {
            for c in 0..<3 {
                let d = abs(Int(refDecoded.rgba[i * 4 + c]) - Int(livePayload[i * 4 + c]))
                sumAbs += d
                diffs.append(d)
            }
        }
        diffs.sort()
        let mae = Double(sumAbs) / Double(diffs.count)
        let p99 = diffs[Int(Double(diffs.count - 1) * 0.99)]
        XCTAssertLessThan(mae, 1.0, "Live positive MAE vs full Vogel render should be < 1/255 (got \(mae))")
        XCTAssertLessThanOrEqual(p99, 2, "Live positive p99 diff vs full Vogel render should be <= 2/255 (got \(p99))")

        _ = try call(service, "negativeLiveClose", [:])
    }

    /// Auto-calibration runs once on frame 0, locks border/flare across frames, and holds exposure
    /// across empty bare-backlight and opaque-holder gap frames without flicker or blowout.
    func testLiveAutoCalibratesAndHoldsAcrossGapFrames() throws {
        let (service, engine) = try makeService()
        defer { fotufilm_engine_destroy(engine) }

        let W = 256, H = 170
        let normalJPEG = try encodeJPEG(rgba: syntheticNegativeSRGB(width: W, height: H), width: W, height: H)
        let whiteJPEG = try encodeJPEG(rgba: [UInt8](repeating: 255, count: W * H * 4), width: W, height: H)
        var blackRGBA = [UInt8](repeating: 0, count: W * H * 4)
        for i in 0..<(W * H) { blackRGBA[i * 4 + 3] = 255 }
        let blackJPEG = try encodeJPEG(rgba: blackRGBA, width: W, height: H)

        let (f0, p0) = try call(service, "negativeLiveFrame", [:], payload: normalJPEG)
        XCTAssertEqual(f0["autoCalibrated"] as? Bool, true)
        XCTAssertEqual(f0["calibrated"] as? Bool, true)
        XCTAssertEqual(f0["frameIndex"] as? Int, 0)
        XCTAssertEqual(p0.count, W * H * 4)
        let border0 = try XCTUnwrap(f0["border"] as? [Double])
        let ev0 = try XCTUnwrap(f0["solvedExposureEV"] as? Double)

        var lastEV = ev0
        for idx in 1...15 {
            let (fi, _) = try call(service, "negativeLiveFrame", [:], payload: normalJPEG)
            XCTAssertEqual(fi["autoCalibrated"] as? Bool, false)
            XCTAssertEqual(fi["frameIndex"] as? Int, idx)
            XCTAssertEqual(fi["border"] as? [Double], border0, "Roll border must stay locked after calibration")
            let ev = try XCTUnwrap(fi["solvedExposureEV"] as? Double)
            XCTAssertEqual(ev, ev0, accuracy: 0.02, "Steady frame exposure should not flicker")
            lastEV = ev
        }

        // Feed empty bare-backlight frame and opaque-holder frame, then resume normal frame.
        _ = try call(service, "negativeLiveFrame", [:], payload: whiteJPEG)
        _ = try call(service, "negativeLiveFrame", [:], payload: blackJPEG)
        let (afterGap, _) = try call(service, "negativeLiveFrame", [:], payload: normalJPEG)
        let evAfter = try XCTUnwrap(afterGap["solvedExposureEV"] as? Double)
        XCTAssertEqual(evAfter, lastEV, accuracy: 0.03, "Empty backlight / holder gaps must not blow out tone state")

        _ = try call(service, "negativeLiveClose", [:])
    }

    /// Locked tone mode freezes auto-metering while manual slider trims take effect immediately.
    func testLiveLockedModeAndImmediateSliderTrim() throws {
        let (service, engine) = try makeService()
        defer { fotufilm_engine_destroy(engine) }

        let W = 256, H = 170
        let jpeg = try encodeJPEG(rgba: syntheticNegativeSRGB(width: W, height: H), width: W, height: H)

        _ = try call(service, "negativeLiveCalibrate", [
            "stock": "portra400",
            "toneMode": "locked",
        ], payload: jpeg)

        let (f0, p0) = try call(service, "negativeLiveFrame", [:], payload: jpeg)
        let ev0 = try XCTUnwrap(f0["solvedExposureEV"] as? Double)

        // Feed a denser frame while locked -> solvedExposureEV stays frozen.
        let denseJPEG = try encodeJPEG(rgba: syntheticNegativeSRGB(width: W, height: H, densityOffset: 0.6),
                                       width: W, height: H)
        let (fLocked, _) = try call(service, "negativeLiveFrame", [:], payload: denseJPEG)
        XCTAssertEqual(try XCTUnwrap(fLocked["solvedExposureEV"] as? Double), ev0, accuracy: 1e-5)

        // Now raise print exposure +1.0 EV via negativeLiveConfigure -> immediately brighter next frame!
        _ = try call(service, "negativeLiveConfigure", [
            "stock": "portra400",
            "profileRequest": [
                "controls": ["screenExposure": 1.0],
            ],
        ])
        let (_, pBright) = try call(service, "negativeLiveFrame", [:], payload: jpeg)
        let midIdx = ((H / 2) * W + (W / 2)) * 4 + 1
        XCTAssertGreaterThan(Int(pBright[midIdx]), Int(p0[midIdx]) + 10,
                             "Slider trim should brighten live positive immediately in locked mode")

        _ = try call(service, "negativeLiveClose", [:])
    }

    /// Verifies PNG output (`cICP` Display P3 vs sRGB), RGBA8 raw input, and direct presenter output.
    func testLiveOutputFormatsAndPresenter() throws {
        final class MockPresenter: HostPresenter {
            var headroom: Float { 1.0 }
            var presentedCount = 0
            var buffers: [UnsafeMutableRawPointer] = []
            func acquire(width: Int, height: Int, format: HostSurfaceFormat) -> HostSurface? {
                let bpr = width * format.bytesPerPixel
                let ptr = UnsafeMutableRawPointer.allocate(byteCount: bpr * height, alignment: 16)
                buffers.append(ptr)
                return HostSurface(width: width, height: height, format: format, pixels: ptr, rowBytes: bpr)
            }
            func present(_ surface: HostSurface, layer: String, info: [String: Any]) -> UInt64 {
                presentedCount += 1
                return UInt64(presentedCount)
            }
            func discard(_ surface: HostSurface) {}
            deinit { for p in buffers { p.deallocate() } }
        }

        let (service, engine) = try makeService()
        defer { fotufilm_engine_destroy(engine) }
        let presenter = MockPresenter()
        service.presenter = presenter

        let W = 128, H = 96
        let rgba = syntheticNegativeSRGB(width: W, height: H)
        let jpeg = try encodeJPEG(rgba: rgba, width: W, height: H)

        // Display P3 PNG
        let (pngP3JSON, pngP3) = try call(service, "negativeLiveFrame", [
            "format": "png",
            "colorSpace": "display-p3",
        ], payload: jpeg)
        XCTAssertEqual(pngP3JSON["format"] as? String, "png")
        XCTAssertEqual(Array(pngP3.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
        // cICP chunk primaries byte at offset 8 + 25 + 8 = 41 -> 12 for Display P3
        XCTAssertEqual(pngP3[41], 12)

        // sRGB PNG
        let (_, pngSRGB) = try call(service, "negativeLiveFrame", [
            "format": "png",
            "colorSpace": "srgb",
        ], payload: jpeg)
        XCTAssertEqual(pngSRGB[41], 1)

        // Raw RGBA8 input
        let (rawJSON, rawOut) = try call(service, "negativeLiveFrame", [
            "inputFormat": "rgba8",
            "width": W,
            "height": H,
            "format": "rgba8",
        ], payload: rgba)
        XCTAssertEqual(rawJSON["width"] as? Int, W)
        XCTAssertEqual(rawOut.count, W * H * 4)

        // Direct presenter output (zero payload bytes crossed)
        let (presJSON, presPayload) = try call(service, "negativeLiveFrame", [
            "present": ["slot": "preview", "scope": "live-scan"],
            "colorSpace": "display-p3",
        ], payload: jpeg)
        let presented = try XCTUnwrap(presJSON["presented"] as? [String: Any])
        XCTAssertEqual(presented["frame"] as? UInt64 ?? UInt64(presented["frame"] as? Int ?? 0), 1)
        XCTAssertTrue(presPayload.isEmpty)
        XCTAssertEqual(presenter.presentedCount, 1)

        _ = try call(service, "negativeLiveClose", [:])
    }

    /// Live-view conversion runs concurrently on its own Metal queue without deadlocking or stalling
    /// alongside concurrent full editor Vogel `render` calls.
    func testLiveRunsConcurrentlyWithEditorRender() throws {
        let (service, engine) = try makeService()
        defer { fotufilm_engine_destroy(engine) }

        let W = 1024, H = 680
        let jpeg = try encodeJPEG(rgba: syntheticNegativeSRGB(width: W, height: H), width: W, height: H)
        let (linRec2020, _, _) = try decodeJPEGToLinearRec2020(jpeg)
        let scanImage = HostImage(rgba: linRec2020, width: W, height: H, contentHeadroom: 1)
        let handle = service.register(scanImage)
        service.negativeScans.add(HostNegativeScan(scan: scanImage) { _ in nil }, handle: handle)

        // Warm live session before timing concurrency
        _ = try call(service, "negativeLiveCalibrate", ["stock": "portra400"], payload: jpeg)

        let group = DispatchGroup()
        let liveQueue = DispatchQueue(label: "test.live.negative")
        let editorQueue = DispatchQueue(label: "test.editor.render")
        var liveTimesMs: [Double] = []
        var editorTimesMs: [Double] = []
        var liveError: Error?
        var editorError: Error?

        group.enter()
        liveQueue.async {
            defer { group.leave() }
            do {
                for _ in 0..<40 {
                    let t0 = DispatchTime.now().uptimeNanoseconds
                    _ = try self.call(service, "negativeLiveFrame", [:], payload: jpeg)
                    liveTimesMs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
                }
            } catch { liveError = error }
        }

        group.enter()
        editorQueue.async {
            defer { group.leave() }
            do {
                for i in 0..<8 {
                    let t0 = DispatchTime.now().uptimeNanoseconds
                    _ = try self.call(service, "render", [
                        "handle": handle,
                        "renderEngine": "vogel",
                        "original": false,
                        "edit": [
                            "stock": "portra400",
                            "params": ["screenExposure": Double(i) * 0.05],
                            "negative": ["reading": WebNativeEdit.Negative.currentReading],
                        ],
                        "profileRequest": ["controls": [String: Any]()],
                    ])
                    editorTimesMs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
                }
            } catch { editorError = error }
        }

        let waitResult = group.wait(timeout: .now() + 30)
        XCTAssertEqual(waitResult, .success, "Concurrent live conversion and editor render timed out")
        XCTAssertNil(liveError)
        XCTAssertNil(editorError)
        XCTAssertEqual(liveTimesMs.count, 40)
        XCTAssertEqual(editorTimesMs.count, 8)
        let sortedLive = liveTimesMs.sorted()
        let medianLive = sortedLive[sortedLive.count / 2]
        // A hosted runner's virtual GPU takes 12 to 14 ms with nothing else running. Twice the
        // limit still leaves room in a 30 fps frame.
        let limit = ProcessInfo.processInfo.environment["CI"] == nil ? 12.0 : 25.0
        XCTAssertLessThan(medianLive, limit, "Concurrent 1024x680 live positive median should stay < \(limit) ms (got \(medianLive) ms)")

        _ = try call(service, "negativeLiveClose", [:])
    }

    /// Empty payload fails cleanly and `negativeLiveClose` allows clean re-initialization.
    func testLiveErrorHandlingAndReopenAfterClose() throws {
        let (service, engine) = try makeService()
        defer { fotufilm_engine_destroy(engine) }

        XCTAssertThrowsError(try call(service, "negativeLiveFrame", [:], payload: nil))
        XCTAssertThrowsError(try call(service, "negativeLiveCalibrate", [:], payload: []))

        let jpeg = try encodeJPEG(rgba: syntheticNegativeSRGB(width: 128, height: 96), width: 128, height: 96)
        let (f1, _) = try call(service, "negativeLiveFrame", [:], payload: jpeg)
        XCTAssertEqual(f1["autoCalibrated"] as? Bool, true)

        let (closed, _) = try call(service, "negativeLiveClose", [:])
        XCTAssertEqual(closed["closed"] as? Bool, true)

        // Calling again after close cleanly re-creates context and auto-calibrates.
        let (f2, p2) = try call(service, "negativeLiveFrame", [:], payload: jpeg)
        XCTAssertEqual(f2["autoCalibrated"] as? Bool, true)
        XCTAssertEqual(f2["frameIndex"] as? Int, 0)
        XCTAssertEqual(p2.count, 128 * 96 * 4)

        _ = try call(service, "negativeLiveClose", [:])
    }

    /// A picture area picked on the live view is measured as the upright box around its corners.
    func testLivePictureAreaIsTheBoxAroundItsCorners() {
        var preview = ImageBuffer(width: 10, height: 8)
        for c in 0..<3 { for i in 0..<80 { preview.planes[c][i] = Float(i + 100 * c) } }
        let part = HostLiveNegative.bounded(
            preview, by: [[0.2, 0.25], [0.8, 0.25], [0.8, 0.75], [0.2, 0.75]])
        XCTAssertEqual(part.width, 6)
        XCTAssertEqual(part.height, 4)
        XCTAssertEqual(part.planes[0].first, 22)
        XCTAssertEqual(part.planes[0].last, 57)
        XCTAssertEqual(part.planes[2].first, 222)
        // Corners at the picture's edge, and a sliver of an area, still give a picture.
        let whole = HostLiveNegative.bounded(preview, by: [[0, 0], [1, 0], [1, 1], [0, 1]])
        XCTAssertEqual(whole.width, 10)
        XCTAssertEqual(whole.height, 8)
        let sliver = HostLiveNegative.bounded(
            preview, by: [[0.99, 0.99], [1, 0.99], [1, 1], [0.99, 1]])
        XCTAssertGreaterThan(sliver.width, 0)
        XCTAssertGreaterThan(sliver.height, 0)
    }
}
#endif
