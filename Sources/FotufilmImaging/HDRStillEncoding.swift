import Dispatch
import Foundation

#if canImport(FotufilmCore)
import FotufilmCore
#endif

#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(CoreImage)
import CoreImage
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// Transfer function for HDR PQ/HLG encoded deliverables (PNG cICP, AVIF, video).
public enum HDRTransferFunction: String, CaseIterable, Sendable, Codable {
    /// ITU-R BT.2100 ST 2084 (PQ / HDR10) anchored at BT.2408 203-nit diffuse white.
    case pq
    /// ITU-R BT.2100 Hybrid Log-Gamma (HLG) with system gamma 1.2 (diffuse white = 0.75).
    case hlg
}

/// Primary chromaticities for extended-linear HDR masters (EXR, 32-bit float TIFF).
public enum HDRColorGamut: String, CaseIterable, Sendable, Codable {
    case displayP3 = "display-p3"
    case rec2020 = "rec2020"
}

/// Floating-point storage depth for OpenEXR exports.
public enum HDREXRBitDepth: Int, CaseIterable, Sendable, Codable {
    case half16 = 16
    case float32 = 32
}

/// Measured mastering luminance statistics (ITU-R BT.2408: `1.0` linear = 203 cd/m²).
public struct HDRMasteringStats: Equatable, Sendable {
    public let maxCLLNits: UInt16
    public let maxFALLNits: UInt16
    public let peakLinear: Float
    public let headroomStops: Float

    public init(maxCLLNits: UInt16, maxFALLNits: UInt16, peakLinear: Float) {
        self.maxCLLNits = maxCLLNits
        self.maxFALLNits = maxFALLNits
        self.peakLinear = peakLinear
        self.headroomStops = max(0, log2(max(peakLinear, 1)))
    }

    /// Measures MaxCLL, MaxFALL, and peak linear light across a display-linear Display P3 RGBA frame.
    public static func measure(
        linearDisplayP3: UnsafeBufferPointer<Float>, width: Int, height: Int
    ) -> HDRMasteringStats {
        let count = width * height
        guard count > 0, linearDisplayP3.count >= count * 4 else {
            return HDRMasteringStats(maxCLLNits: 203, maxFALLNits: 100, peakLinear: 1)
        }
        let nitsScale = Double(FilmOutputConversion.bt2408DiffuseWhiteNits)
        var peak: Float = 0
        var sumMaxRGB: Double = 0
        for i in 0..<count {
            let r = linearDisplayP3[i * 4]
            let g = linearDisplayP3[i * 4 + 1]
            let b = linearDisplayP3[i * 4 + 2]
            let m = max(r.isFinite ? r : 0, max(g.isFinite ? g : 0, b.isFinite ? b : 0))
            if m > peak { peak = m }
            sumMaxRGB += Double(max(m, 0))
        }
        let maxCLL = UInt16(min(max((Double(peak) * nitsScale).rounded(), 1), 10_000))
        let maxFALL = UInt16(min(max((sumMaxRGB / Double(count) * nitsScale).rounded(), 1), Double(maxCLL)))
        return HDRMasteringStats(maxCLLNits: maxCLL, maxFALLNits: maxFALL, peakLinear: max(peak, 1))
    }

    /// 24-byte big-endian SMPTE ST 2086 `mdcv` payload for Rec.2020 D65 mastering display.
    /// Byte order matches ISO/IEC 14496-12 `mdcv`, AVFoundation `MasteringDisplayColorVolume`,
    /// and PNG 3rd Edition `mDCv` (G, B, R, W primaries in 0.00002 units; max/min luminance in 0.0001 cd/m²).
    public static func mdcvPayloadRec2020(
        maxLuminanceNits: Double = 4000.0,
        minLuminanceNits: Double = 0.005,
        pngOrder: Bool = false
    ) -> Data {
        // Rec.2020 primaries: R(0.708, 0.292), G(0.170, 0.797), B(0.131, 0.046), W(0.3127, 0.3290)
        // SMPTE ST 2086 / HEVC SEI / AVFoundation uses G, B, R, W order;
        // PNG 3rd Edition mDCv chunk uses R, G, B, W order.
        let rX: UInt16 = 35400, rY: UInt16 = 14600
        let gX: UInt16 = 8500,  gY: UInt16 = 39850
        let bX: UInt16 = 6550,  bY: UInt16 = 2300
        let wX: UInt16 = 15635, wY: UInt16 = 16450
        let maxL = UInt32(min(max((maxLuminanceNits * 10_000.0).rounded(), 1), 100_000_000))
        let minL = UInt32(min(max((minLuminanceNits * 10_000.0).rounded(), 0), 100_000_000))
        var out = Data(capacity: 24)
        func appendBE16(_ v: UInt16) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
        func appendBE32(_ v: UInt32) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
        if pngOrder {
            appendBE16(rX); appendBE16(rY)
            appendBE16(gX); appendBE16(gY)
            appendBE16(bX); appendBE16(bY)
        } else {
            appendBE16(gX); appendBE16(gY)
            appendBE16(bX); appendBE16(bY)
            appendBE16(rX); appendBE16(rY)
        }
        appendBE16(wX); appendBE16(wY)
        appendBE32(maxL); appendBE32(minL)
        return out
    }

    /// 4-byte big-endian CTA-861.3 `clli` payload (AVFoundation / MP4 `clli`).
    public static func clliPayload(maxCLL: UInt16, maxFALL: UInt16) -> Data {
        var out = Data(capacity: 4)
        var cll = maxCLL.bigEndian
        var fall = maxFALL.bigEndian
        withUnsafeBytes(of: &cll) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &fall) { out.append(contentsOf: $0) }
        return out
    }

    /// 8-byte big-endian PNG 3rd Edition `cLLi` payload (0.0001 cd/m² units).
    public static func pngClliPayload(maxCLL: UInt16, maxFALL: UInt16) -> Data {
        var out = Data(capacity: 8)
        var cll = (UInt32(maxCLL) * 10_000).bigEndian
        var fall = (UInt32(maxFALL) * 10_000).bigEndian
        withUnsafeBytes(of: &cll) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &fall) { out.append(contentsOf: $0) }
        return out
    }
}

/// CPU Stage 2 Print HDR delivery & matched SDR rendition synthesis matching Vogel's
/// `display_delivery.slang` (`applyFilmicHDRDeliveryLinear`) and `HdrPreviewComposite.slang`.
public enum HDRFilmicDelivery {
    @inline(__always)
    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = min(max((x - edge0) / max(edge1 - edge0, 1e-6), 0), 1)
        return t * t * (3 - 2 * t)
    }

    @inline(__always)
    private static func stableGenPower(_ x: Float, _ cap: Float, _ p: Float) -> Float {
        guard x > 0, cap > 1e-6 else { return 0 }
        let u = x / cap
        if u <= 1 {
            return x / pow(1 + pow(u, p), 1 / p)
        }
        return cap / pow(1 + pow(1 / u, p), 1 / p)
    }

    /// Soft Rec.2020/P3 gamut floor compression for extended-linear HDR RGB.
    @inline(__always)
    private static func softGamutCompress(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        let peak = max(rgb.x, max(rgb.y, rgb.z))
        let floor = min(rgb.x, min(rgb.y, rgb.z))
        if peak <= 1e-6 { return .zero }
        if floor >= 0 { return rgb }
        let dist = SIMD3<Float>(
            (peak - rgb.x) / peak,
            (peak - rgb.y) / peak,
            (peak - rgb.z) / peak
        )
        let t: Float = 0.82
        let lim: Float = 1.25
        let s = (lim - t) / pow(max(1 - t, 1e-4), -1.0)
        func compress(_ d: Float) -> Float {
            if d <= t { return d }
            let u = (d - t) / max(s, 1e-4)
            return t + s * (u / (1 + u))
        }
        let cd = SIMD3<Float>(compress(dist.x), compress(dist.y), compress(dist.z))
        return SIMD3<Float>(
            max(peak * (1 - cd.x), 0),
            max(peak * (1 - cd.y), 0),
            max(peak * (1 - cd.z), 0)
        )
    }

    /// Applies Stage 2 filmic HDR delivery (specular expansion above 0.18, soft gamut compression,
    /// per-channel C¹ filmic shoulder, and log2-stop highlight chroma path-to-white) to linear Display P3 RGBA.
    /// When `extendBoundedPrint` is `true` (Halide/CPU fallback on bounded reflection papers where
    /// paper D-min already compressed highlights into `[0, 1]`), highlights above `0.68` smoothly
    /// lift into HDR headroom matching Vogel's physical extended-latitude print delivery.
    public static func applyPrintHDR(
        linearDisplayP3: inout [Float],
        width: Int, height: Int,
        headroomStops: Float,
        shoulder: Float,
        specularExpansion: Float,
        highlightChroma: Float,
        extendBoundedPrint: Bool = false
    ) {
        let count = width * height
        guard count > 0, linearDisplayP3.count >= count * 4 else { return }
        let stops = min(max(headroomStops, 0.5), 4.0)
        let peakW = pow(2.0, stops)
        let sh = min(max(shoulder, 0), 1)
        let specExp = min(max(specularExpansion, -1), 2)
        let chroma = min(max(highlightChroma, 0), 1)
        let knee = max(0.85, 1.0 + (peakW - 1.0) * (0.42 - 0.30 * sh))
        let cap = max(peakW - knee, 0.05)
        let power = 3.2 - 1.7 * sh
        let gammaSpec = pow(2.0, 0.35 * specExp)
        let rampSpan = min(max(stops * 0.75, 0.8), 2.0)
        // Smooth lift ceiling for bounded reflection-paper CPU fallback (preserves <= 0.68 untouched).
        let boundedTargetPeak = max(1.0, pow(2.0, stops * 0.72))

        linearDisplayP3.withUnsafeMutableBufferPointer { buf in
            DispatchQueue.concurrentPerform(iterations: height) { y in
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    var rgb = SIMD3<Float>(
                        buf[i].isFinite ? buf[i] : 0,
                        buf[i + 1].isFinite ? buf[i + 1] : 0,
                        buf[i + 2].isFinite ? buf[i + 2] : 0
                    )
                    if extendBoundedPrint {
                        let lum0 = max(0.2289746 * rgb.x + 0.6917385 * rgb.y + 0.0792869 * rgb.z, 0)
                        if lum0 > 0.68 {
                            let t = min(max((lum0 - 0.68) / 0.32, 0), 1.5)
                            let lift = 1.0 + (boundedTargetPeak - 1.0) * pow(t, 2.0) * smoothstep(0.68, 0.96, lum0)
                            rgb *= lift
                        }
                    }
                    // Specular expansion smoothly above 0.18 mid-grey.
                    if abs(specExp) > 1e-4 {
                        let lum = max(0.2289746 * rgb.x + 0.6917385 * rgb.y + 0.0792869 * rgb.z, 0)
                        if lum > 0.18 {
                            let w = smoothstep(0.18, 0.90, lum)
                            let expanded = 0.18 * pow(lum / 0.18, gammaSpec)
                            let gain = 1 + w * (expanded / max(lum, 1e-6) - 1)
                            rgb *= gain
                        }
                    }
                    rgb = softGamutCompress(rgb)
                    func roll(_ c: Float) -> Float {
                        if c <= knee { return max(c, 0) }
                        return knee + stableGenPower(c - knee, cap, power)
                    }
                    var out = SIMD3<Float>(roll(rgb.x), roll(rgb.y), roll(rgb.z))
                    let lum = max(0.2289746 * out.x + 0.6917385 * out.y + 0.0792869 * out.z, 0)
                    if lum > 0.90 && chroma < 0.999 {
                        let stopsAbove = log2(max(lum, 0.90) / 0.90)
                        let hiMask = smoothstep(0, rampSpan, stopsAbove)
                        let keep = 1 - (1 - chroma) * hiMask
                        let grey = SIMD3<Float>(repeating: lum)
                        out = grey + (out - grey) * keep
                    }
                    buf[i] = max(out.x, 0)
                    buf[i + 1] = max(out.y, 0)
                    buf[i + 2] = max(out.z, 0)
                    buf[i + 3] = 1
                }
            }
        }
    }

    /// Synthesizes a matched SDR Display P3 linear rendition `[0, 1]` from an extended-linear HDR buffer
    /// using the user's `SDR Trim` and `SDR Roll-Off` settings.
    public static func makeMatchedSDRBase(
        fromHDRLinearDisplayP3 hdr: [Float],
        width: Int, height: Int,
        sdrRollOff: Float,
        sdrTrimEV: Float
    ) -> [Float] {
        let count = width * height
        guard count > 0, hdr.count >= count * 4 else { return [] }
        let trimGain = pow(2.0, min(max(sdrTrimEV, -1), 1))
        let ro = min(max(sdrRollOff, 0), 1)
        let knee = 0.92 - 0.30 * ro
        let cap = max(1.0 - knee, 0.04)
        let power = 2.8 - 1.3 * ro
        var out = [Float](repeating: 1, count: count * 4)
        hdr.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                DispatchQueue.concurrentPerform(iterations: height) { y in
                    for x in 0..<width {
                        let i = (y * width + x) * 4
                        var rgb = SIMD3<Float>(
                            max(src[i].isFinite ? src[i] : 0, 0),
                            max(src[i + 1].isFinite ? src[i + 1] : 0, 0),
                            max(src[i + 2].isFinite ? src[i + 2] : 0, 0)
                        ) * trimGain
                        func roll(_ c: Float) -> Float {
                            c <= knee ? c : knee + stableGenPower(c - knee, cap, power)
                        }
                        rgb = SIMD3<Float>(roll(rgb.x), roll(rgb.y), roll(rgb.z))
                        dst[i] = min(max(rgb.x, 0), 1)
                        dst[i + 1] = min(max(rgb.y, 0), 1)
                        dst[i + 2] = min(max(rgb.z, 0), 1)
                        dst[i + 3] = 1
                    }
                }
            }
        }
        return out
    }

    /// Anchors pixels outside a convex 4-corner `pictureQuad` (pixel coordinates, top-left origin)
    /// strictly at or below SDR diffuse white (`<= 1.0` linear Display P3) with hue-preserving
    /// scaling, while leaving pixels inside `pictureQuad` untouched so scene HDR highlights retain
    /// full headroom.
    ///
    /// Used for both inverted negative outer frames (dark film holder, bevel, clear rebate, edge
    /// printing) and print frames (Film Border Positive, Emulsion Border, paper mats, slide mounts).
    public static func clampOuterFrameToSDR(
        linearDisplayP3: inout [Float],
        width: Int,
        height: Int,
        pictureQuad: [SIMD2<Float>],
        featherPixels: Float = 0
    ) {
        let count = width * height
        guard count > 0, linearDisplayP3.count >= count * 4, pictureQuad.count == 4 else { return }

        // Signed double-area in top-left origin coordinates (+ => clockwise TL->TR->BR->BL).
        var area2: Float = 0
        for i in 0..<4 {
            let a = pictureQuad[i]
            let b = pictureQuad[(i + 1) & 3]
            area2 += a.x * b.y - b.x * a.y
        }
        guard abs(area2) > 1e-3 else { return }
        let sign: Float = area2 > 0 ? 1 : -1

        // Precompute unit inward normals for each of the 4 quad edges.
        var p0 = SIMD2<Float>.zero, p1 = SIMD2<Float>.zero, p2 = SIMD2<Float>.zero, p3 = SIMD2<Float>.zero
        var n0 = SIMD2<Float>.zero, n1 = SIMD2<Float>.zero, n2 = SIMD2<Float>.zero, n3 = SIMD2<Float>.zero
        for i in 0..<4 {
            let a = pictureQuad[i]
            let b = pictureQuad[(i + 1) & 3]
            let e = b - a
            let len = max(hypot(e.x, e.y), 1e-6)
            let n = SIMD2<Float>(-e.y / len * sign, e.x / len * sign)
            switch i {
            case 0: p0 = a; n0 = n
            case 1: p1 = a; n1 = n
            case 2: p2 = a; n2 = n
            default: p3 = a; n3 = n
            }
        }

        let feather = max(featherPixels, 0)
        // Quick skip if all 4 corners of the image lie strictly inside `pictureQuad` by at least `feather`.
        @inline(__always)
        func signedInward(_ q: SIMD2<Float>) -> Float {
            let d0 = (q.x - p0.x) * n0.x + (q.y - p0.y) * n0.y
            let d1 = (q.x - p1.x) * n1.x + (q.y - p1.y) * n1.y
            let d2 = (q.x - p2.x) * n2.x + (q.y - p2.y) * n2.y
            let d3 = (q.x - p3.x) * n3.x + (q.y - p3.y) * n3.y
            return min(min(d0, d1), min(d2, d3))
        }
        let wf = Float(width), hf = Float(height)
        if signedInward(SIMD2(0.5, 0.5)) >= feather,
           signedInward(SIMD2(wf - 0.5, 0.5)) >= feather,
           signedInward(SIMD2(wf - 0.5, hf - 0.5)) >= feather,
           signedInward(SIMD2(0.5, hf - 0.5)) >= feather {
            return
        }

        linearDisplayP3.withUnsafeMutableBufferPointer { buf in
            DispatchQueue.concurrentPerform(iterations: height) { y in
                let py = Float(y) + 0.5
                let row = y * width
                for x in 0..<width {
                    let q = SIMD2<Float>(Float(x) + 0.5, py)
                    let dist = signedInward(q)
                    if dist >= feather { continue }
                    let i = (row + x) * 4
                    let r = buf[i].isFinite ? max(buf[i], 0) : 0
                    let g = buf[i + 1].isFinite ? max(buf[i + 1], 0) : 0
                    let b = buf[i + 2].isFinite ? max(buf[i + 2], 0) : 0
                    let peak = max(r, max(g, b))
                    guard peak > 1.0 else { continue }
                    let invPeak = 1.0 / peak
                    let sr = r * invPeak
                    let sg = g * invPeak
                    let sb = b * invPeak
                    if dist <= 0 || feather <= 1e-4 {
                        buf[i] = sr
                        buf[i + 1] = sg
                        buf[i + 2] = sb
                    } else {
                        let t = smoothstep(0, feather, dist)
                        buf[i] = sr + (r - sr) * t
                        buf[i + 1] = sg + (g - sg) * t
                        buf[i + 2] = sb + (b - sb) * t
                    }
                }
            }
        }
    }
}

/// Injects PNG 3rd Edition HDR colorimetry chunks (`cICP`, and for PQ: `mDCv` + `cLLi`) into
/// an encoded 16-bit PNG stream so every browser, OS, and photo editor decodes true BT.2100 HDR.
public enum PNGCICPWriter {
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    private static let crcTable: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    private static func crc32(_ bytes: UnsafeRawBufferPointer) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8)
        }
        return c ^ 0xFFFF_FFFF
    }

    private static func makeChunk(type: String, payload: Data) -> Data {
        precondition(type.utf8.count == 4)
        var chunk = Data(capacity: 12 + payload.count)
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { chunk.append(contentsOf: $0) }
        var body = Data(capacity: 4 + payload.count)
        body.append(contentsOf: type.utf8)
        body.append(payload)
        chunk.append(body)
        let crc = body.withUnsafeBytes { crc32($0) }
        var crcBE = crc.bigEndian
        withUnsafeBytes(of: &crcBE) { chunk.append(contentsOf: $0) }
        return chunk
    }

    /// Rewrites `pngData` to carry a spec-compliant PNG 3rd Edition `cICP` chunk (`BT.2020`,
    /// `PQ` or `HLG`, `RGB`, `fullRange = 1`), plus `mDCv` and `cLLi` for PQ.
    public static func ensureHDRChunks(
        in pngData: Data,
        transfer: HDRTransferFunction,
        stats: HDRMasteringStats? = nil
    ) -> Data {
        guard pngData.count > 33, pngData.prefix(8).elementsEqual(pngSignature) else {
            return pngData
        }
        let cicpPayload = Data([
            9, // ITU-R BT.2020 primaries
            transfer == .pq ? 16 : 18, // 16 = SMPTE ST 2084 PQ, 18 = ARIB STD-B67 HLG
            0, // Identity (RGB)
            1, // Full range
        ])
        var out = Data(capacity: pngData.count + 128)
        out.append(contentsOf: pngSignature)

        var offset = 8
        var inserted = false
        while offset + 12 <= pngData.count {
            let len = Int(pngData[offset]) << 24
                | Int(pngData[offset + 1]) << 16
                | Int(pngData[offset + 2]) << 8
                | Int(pngData[offset + 3])
            let chunkEnd = offset + 12 + len
            guard len >= 0, chunkEnd <= pngData.count else { return pngData }
            let typeData = pngData[(offset + 4)..<(offset + 8)]
            let type = String(decoding: typeData, as: UTF8.self)

            // Replace any stale/conflicting HDR/SDR transfer chunks so cICP takes precedence cleanly.
            let drop = (type == "cICP" || type == "mDCv" || type == "cLLi"
                        || type == "gAMA" || type == "sRGB" || type == "cHRM")
            if !drop {
                out.append(pngData[offset..<chunkEnd])
            }
            if type == "IHDR" && !inserted {
                out.append(makeChunk(type: "cICP", payload: cicpPayload))
                if transfer == .pq {
                    let peakNits = max(Double(stats?.maxCLLNits ?? 1000), 1000.0)
                    let masterMax = peakNits <= 1000 ? 1000.0 : (peakNits <= 4000 ? 4000.0 : 10_000.0)
                    out.append(makeChunk(type: "mDCv",
                                         payload: HDRMasteringStats.mdcvPayloadRec2020(
                                            maxLuminanceNits: masterMax, minLuminanceNits: 0.005,
                                            pngOrder: true)))
                    if let stats {
                        out.append(makeChunk(type: "cLLi",
                                             payload: HDRMasteringStats.pngClliPayload(
                                                maxCLL: stats.maxCLLNits,
                                                maxFALL: stats.maxFALLNits)))
                    }
                }
                inserted = true
            }
            offset = chunkEnd
            if type == "IEND" { break }
        }
        return inserted ? out : pngData
    }
}

/// Pure-Swift OpenEXR 2.0 single-part scanline writer supporting 16-bit HALF and 32-bit FLOAT
/// linear RGB masters in Rec.2020 or Display P3 with full chromaticities and BT.2408 whiteLuminance.
public enum OpenEXRWriter {
    public static func encode(
        linearDisplayP3: [Float],
        width: Int,
        height: Int,
        depth: HDREXRBitDepth = .half16,
        gamut: HDRColorGamut = .rec2020
    ) -> Data {
        linearDisplayP3.withUnsafeBufferPointer {
            encode(linearDisplayP3: $0, width: width, height: height, depth: depth, gamut: gamut)
        }
    }

    static func encode(
        linearDisplayP3: UnsafeBufferPointer<Float>,
        width: Int,
        height: Int,
        depth: HDREXRBitDepth,
        gamut: HDRColorGamut
    ) -> Data {
        precondition(width > 0 && height > 0 && linearDisplayP3.count >= width * height * 4)
        var data = Data()
        func putU8(_ v: UInt8) { data.append(v) }
        func putI32(_ v: Int32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func putU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func putU64(_ v: UInt64) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func putF32(_ v: Float) {
            putU32(v.bitPattern)
        }
        func putCString(_ s: String) {
            data.append(contentsOf: s.utf8)
            data.append(0)
        }
        func putAttr(_ name: String, _ type: String, _ payload: Data) {
            putCString(name)
            putCString(type)
            putI32(Int32(payload.count))
            data.append(payload)
        }

        // Magic + version 2 (scanline, single-part)
        data.append(contentsOf: [0x76, 0x2F, 0x31, 0x01])
        putU32(2)

        // channels attribute: OpenEXR requires alphabetical order B, G, R
        let pixelType: Int32 = depth == .half16 ? 1 : 2 // 1 = HALF, 2 = FLOAT
        var chlist = Data()
        for name in ["B", "G", "R"] {
            chlist.append(contentsOf: name.utf8)
            chlist.append(0)
            var pt = pixelType.littleEndian
            withUnsafeBytes(of: &pt) { chlist.append(contentsOf: $0) }
            chlist.append(contentsOf: [0, 0, 0, 0]) // pLinear = 0, reserved[3] = 0
            var one = Int32(1).littleEndian
            withUnsafeBytes(of: &one) { chlist.append(contentsOf: $0) } // xSampling
            withUnsafeBytes(of: &one) { chlist.append(contentsOf: $0) } // ySampling
        }
        chlist.append(0) // end of chlist
        putAttr("channels", "chlist", chlist)

        // chromaticities attribute: 8 float32 (redXY, greenXY, blueXY, whiteXY)
        let chrom: [Float] = gamut == .rec2020
            ? [0.708, 0.292, 0.170, 0.797, 0.131, 0.046, 0.3127, 0.3290]
            : [0.680, 0.320, 0.265, 0.690, 0.150, 0.060, 0.3127, 0.3290]
        var chromData = Data(capacity: 32)
        for v in chrom {
            var bits = v.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { chromData.append(contentsOf: $0) }
        }
        putAttr("chromaticities", "chromaticities", chromData)

        // compression = 0 (NO_COMPRESSION)
        putAttr("compression", "compression", Data([0]))

        // dataWindow & displayWindow
        var box = Data(capacity: 16)
        for v: Int32 in [0, 0, Int32(width - 1), Int32(height - 1)] {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { box.append(contentsOf: $0) }
        }
        putAttr("dataWindow", "box2i", box)
        putAttr("displayWindow", "box2i", box)

        // lineOrder = 0 (INCREASING_Y)
        putAttr("lineOrder", "lineOrder", Data([0]))

        // pixelAspectRatio = 1.0
        var oneF = Float(1.0).bitPattern.littleEndian
        putAttr("pixelAspectRatio", "float", withUnsafeBytes(of: &oneF) { Data($0) })

        // screenWindowCenter = (0, 0)
        var swc = Data(capacity: 8)
        var zeroF = Float(0.0).bitPattern.littleEndian
        withUnsafeBytes(of: &zeroF) { swc.append(contentsOf: $0); swc.append(contentsOf: $0) }
        putAttr("screenWindowCenter", "v2f", swc)

        // screenWindowWidth = 1.0
        putAttr("screenWindowWidth", "float", withUnsafeBytes(of: &oneF) { Data($0) })

        // ITU-R BT.2408 diffuse white luminance (1.0 linear = 203 cd/m²)
        var whiteNits = FilmOutputConversion.bt2408DiffuseWhiteNits.bitPattern.littleEndian
        putAttr("whiteLuminance", "float", withUnsafeBytes(of: &whiteNits) { Data($0) })

        // End of header
        putU8(0)

        let bytesPerSample = depth == .half16 ? 2 : 4
        let scanlinePayloadBytes = width * 3 * bytesPerSample
        let scanlineChunkBytes = 8 + scanlinePayloadBytes // y(4) + size(4) + pixels
        let offsetTableStart = UInt64(data.count)
        let firstChunkOffset = offsetTableStart + UInt64(height) * 8

        data.reserveCapacity(data.count + height * 8 + height * scanlineChunkBytes)
        for y in 0..<height {
            putU64(firstChunkOffset + UInt64(y) * UInt64(scanlineChunkBytes))
        }

        let toRec2020 = (gamut == .rec2020)
        var rowBuf = [UInt8](repeating: 0, count: scanlinePayloadBytes)
        for y in 0..<height {
            putI32(Int32(y))
            putI32(Int32(scanlinePayloadBytes))
            let rowBase = y * width * 4
            rowBuf.withUnsafeMutableBytes { raw in
                if depth == .half16 {
                    let dst = raw.baseAddress!.assumingMemoryBound(to: UInt16.self)
                    let bOff = 0, gOff = width, rOff = width * 2
                    for x in 0..<width {
                        let i = rowBase + x * 4
                        var rgb = SIMD3<Float>(
                            linearDisplayP3[i].isFinite ? linearDisplayP3[i] : 0,
                            linearDisplayP3[i + 1].isFinite ? linearDisplayP3[i + 1] : 0,
                            linearDisplayP3[i + 2].isFinite ? linearDisplayP3[i + 2] : 0
                        )
                        if toRec2020 { rgb = ColorScience.linearDisplayP3ToRec2020(rgb) }
                        dst[bOff + x] = floatToHalfLE(rgb.z)
                        dst[gOff + x] = floatToHalfLE(rgb.y)
                        dst[rOff + x] = floatToHalfLE(rgb.x)
                    }
                } else {
                    let dst = raw.baseAddress!.assumingMemoryBound(to: UInt32.self)
                    let bOff = 0, gOff = width, rOff = width * 2
                    for x in 0..<width {
                        let i = rowBase + x * 4
                        var rgb = SIMD3<Float>(
                            linearDisplayP3[i].isFinite ? linearDisplayP3[i] : 0,
                            linearDisplayP3[i + 1].isFinite ? linearDisplayP3[i + 1] : 0,
                            linearDisplayP3[i + 2].isFinite ? linearDisplayP3[i + 2] : 0
                        )
                        if toRec2020 { rgb = ColorScience.linearDisplayP3ToRec2020(rgb) }
                        dst[bOff + x] = rgb.z.bitPattern.littleEndian
                        dst[gOff + x] = rgb.y.bitPattern.littleEndian
                        dst[rOff + x] = rgb.x.bitPattern.littleEndian
                    }
                }
            }
            data.append(contentsOf: rowBuf)
        }
        return data
    }

    @inline(__always)
    private static func floatToHalfLE(_ value: Float) -> UInt16 {
        #if arch(arm64)
        return Float16(value).bitPattern.littleEndian
        #else
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF) - 127 + 15
        var mant = bits & 0x7F_FFFF
        if exp >= 31 { return (sign | 0x7C00).littleEndian }
        if exp <= 0 {
            guard exp >= -10 else { return sign.littleEndian }
            mant |= 0x80_0000
            let shift = UInt32(14 - exp)
            return (sign | UInt16((mant + (1 << (shift - 1))) >> shift)).littleEndian
        }
        let rounded = UInt32(exp) << 10 | ((mant + 0x1000) >> 13)
        return (sign | UInt16(min(rounded, 0x7C00))).littleEndian
        #endif
    }
}

/// Pure-Swift spec-compliant 32-bit IEEE Float RGB TIFF writer preserving unclamped extended-linear
/// HDR values (`SampleFormat = 3` IEEEFP, `BitsPerSample = 32,32,32`) with optional ICC profile.
public enum Float32TIFFWriter {
    public static func encode(
        linearDisplayP3: [Float],
        width: Int,
        height: Int,
        gamut: HDRColorGamut = .displayP3,
        iccProfile: Data? = nil
    ) -> Data {
        linearDisplayP3.withUnsafeBufferPointer {
            encode(linearDisplayP3: $0, width: width, height: height, gamut: gamut, iccProfile: iccProfile)
        }
    }

    static func encode(
        linearDisplayP3: UnsafeBufferPointer<Float>,
        width: Int,
        height: Int,
        gamut: HDRColorGamut,
        iccProfile: Data? = nil
    ) -> Data {
        precondition(width > 0 && height > 0 && linearDisplayP3.count >= width * height * 4)
        let resolvedICC: Data? = {
            if let iccProfile { return iccProfile }
            #if canImport(CoreGraphics)
            let name = gamut == .rec2020
                ? CGColorSpace.extendedLinearITUR_2020
                : CGColorSpace.extendedLinearDisplayP3
            if let cs = CGColorSpace(name: name), let data = cs.copyICCData() as Data? {
                return data
            }
            #endif
            return nil
        }()

        let pixelBytes = width * height * 12
        var entryCount = 11
        if resolvedICC != nil { entryCount += 1 }
        // Layout:
        // 0..7: TIFF header (8 bytes)
        // 8..(8 + 2 + entryCount*12 + 4): IFD
        let ifdOffset = 8
        let ifdSize = 2 + entryCount * 12 + 4
        let extraOffset = ifdOffset + ifdSize
        // Extra tag arrays: BitsPerSample (6 B), SampleFormat (6 B), optional ICC (padded to even)
        let bpsOffset = extraOffset
        let sfOffset = bpsOffset + 6
        let iccOffset = sfOffset + 6
        let iccPadded = ((resolvedICC?.count ?? 0) + 3) & ~3
        let stripOffset = (iccOffset + iccPadded + 3) & ~3

        var out = Data(capacity: stripOffset + pixelBytes)
        func putU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        func putU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        func putEntry(tag: UInt16, type: UInt16, count: UInt32, valueOrOffset: UInt32) {
            putU16(tag); putU16(type); putU32(count); putU32(valueOrOffset)
        }

        // Header: Little-endian "II", magic 42, IFD offset 8
        out.append(contentsOf: [0x49, 0x49])
        putU16(42)
        putU32(UInt32(ifdOffset))

        // IFD entries strictly sorted by ascending tag id
        putU16(UInt16(entryCount))
        putEntry(tag: 256, type: 4, count: 1, valueOrOffset: UInt32(width))             // ImageWidth
        putEntry(tag: 257, type: 4, count: 1, valueOrOffset: UInt32(height))            // ImageLength
        putEntry(tag: 258, type: 3, count: 3, valueOrOffset: UInt32(bpsOffset))         // BitsPerSample
        putEntry(tag: 259, type: 3, count: 1, valueOrOffset: 1)                         // Compression = None
        putEntry(tag: 262, type: 3, count: 1, valueOrOffset: 2)                         // Photometric = RGB
        putEntry(tag: 273, type: 4, count: 1, valueOrOffset: UInt32(stripOffset))       // StripOffsets
        putEntry(tag: 277, type: 3, count: 1, valueOrOffset: 3)                         // SamplesPerPixel
        putEntry(tag: 278, type: 4, count: 1, valueOrOffset: UInt32(height))            // RowsPerStrip
        putEntry(tag: 279, type: 4, count: 1, valueOrOffset: UInt32(pixelBytes))        // StripByteCounts
        putEntry(tag: 284, type: 3, count: 1, valueOrOffset: 1)                         // PlanarConfig = Chunky
        putEntry(tag: 339, type: 3, count: 3, valueOrOffset: UInt32(sfOffset))          // SampleFormat = IEEEFP
        if let icc = resolvedICC {
            putEntry(tag: 34675, type: 7, count: UInt32(icc.count), valueOrOffset: UInt32(iccOffset))
        }
        putU32(0) // next IFD = 0

        // Extra values
        putU16(32); putU16(32); putU16(32) // BitsPerSample
        putU16(3);  putU16(3);  putU16(3)  // SampleFormat = 3 (IEEE floating point)
        if let icc = resolvedICC {
            out.append(icc)
        }
        while out.count < stripOffset { out.append(0) }

        // RGB float32 pixel strip
        let toRec2020 = (gamut == .rec2020)
        out.count = stripOffset + pixelBytes
        out.withUnsafeMutableBytes { raw in
            let dst = UnsafeMutableRawBufferPointer(rebasing: raw[stripOffset...]).bindMemory(to: UInt32.self)
            DispatchQueue.concurrentPerform(iterations: height) { y in
                for x in 0..<width {
                    let s = (y * width + x) * 4
                    let d = (y * width + x) * 3
                    var rgb = SIMD3<Float>(
                        linearDisplayP3[s].isFinite ? linearDisplayP3[s] : 0,
                        linearDisplayP3[s + 1].isFinite ? linearDisplayP3[s + 1] : 0,
                        linearDisplayP3[s + 2].isFinite ? linearDisplayP3[s + 2] : 0
                    )
                    if toRec2020 { rgb = ColorScience.linearDisplayP3ToRec2020(rgb) }
                    dst[d] = rgb.x.bitPattern.littleEndian
                    dst[d + 1] = rgb.y.bitPattern.littleEndian
                    dst[d + 2] = rgb.z.bitPattern.littleEndian
                }
            }
        }
        return out
    }
}

/// Portable ISO/TS 21496-1 / Ultra HDR RGB gain-map computation & JPEG MPF packaging.
public enum ISO21496GainMap {
    public struct Metadata: Equatable, Sendable {
        public var baseHeadroom: Float
        public var alternateHeadroom: Float
        public var gainMapMin: SIMD3<Float>
        public var gainMapMax: SIMD3<Float>
        public var gamma: SIMD3<Float>
        public var baseOffset: SIMD3<Float>
        public var alternateOffset: SIMD3<Float>
        public var useBaseColorSpace: Bool

        public init(
            baseHeadroom: Float = 0,
            alternateHeadroom: Float,
            gainMapMin: SIMD3<Float>,
            gainMapMax: SIMD3<Float>,
            gamma: SIMD3<Float> = SIMD3(repeating: 1),
            baseOffset: SIMD3<Float> = SIMD3(repeating: 1.0 / 64.0),
            alternateOffset: SIMD3<Float> = SIMD3(repeating: 1.0 / 64.0),
            useBaseColorSpace: Bool = true
        ) {
            self.baseHeadroom = baseHeadroom
            self.alternateHeadroom = alternateHeadroom
            self.gainMapMin = gainMapMin
            self.gainMapMax = gainMapMax
            self.gamma = gamma
            self.baseOffset = baseOffset
            self.alternateOffset = alternateOffset
            self.useBaseColorSpace = useBaseColorSpace
        }
    }

    /// Computes an 8-bit RGB gain map (`width * height * 3` bytes) and exact ISO 21496-1 metadata
    /// from matched linear Display P3 SDR `[0, 1]` and extended-linear HDR `[0, peak]` RGBA buffers.
    public static func compute(
        sdrLinearDisplayP3 sdr: [Float],
        hdrLinearDisplayP3 hdr: [Float],
        width: Int,
        height: Int,
        targetHeadroomStops: Float
    ) -> (gainMapRGB8: [UInt8], metadata: Metadata) {
        let count = width * height
        precondition(count > 0 && sdr.count >= count * 4 && hdr.count >= count * 4)
        let eps: Float = 1.0 / 64.0
        var minLog = SIMD3<Float>(repeating: 0)
        var maxLog = SIMD3<Float>(repeating: 0)
        var peakLinear: Float = 1.0

        for i in 0..<count {
            for c in 0..<3 {
                let s = max(sdr[i * 4 + c].isFinite ? sdr[i * 4 + c] : 0, 0)
                let h = max(hdr[i * 4 + c].isFinite ? hdr[i * 4 + c] : 0, 0)
                if h > peakLinear { peakLinear = h }
                let g = log2((h + eps) / (s + eps))
                if g < minLog[c] { minLog[c] = g }
                if g > maxLog[c] { maxLog[c] = g }
            }
        }
        // Ensure non-degenerate per-channel range.
        for c in 0..<3 {
            if maxLog[c] - minLog[c] < 1e-4 {
                maxLog[c] = minLog[c] + 1e-4
            }
        }
        let altHeadroom = max(log2(max(peakLinear, 1)), max(targetHeadroomStops, 0.5))
        let meta = Metadata(
            baseHeadroom: 0,
            alternateHeadroom: altHeadroom,
            gainMapMin: minLog,
            gainMapMax: maxLog,
            gamma: SIMD3(repeating: 1),
            baseOffset: SIMD3(repeating: eps),
            alternateOffset: SIMD3(repeating: eps),
            useBaseColorSpace: true
        )
        var map = [UInt8](repeating: 0, count: count * 3)
        let invSpan = SIMD3<Float>(
            1 / (maxLog.x - minLog.x),
            1 / (maxLog.y - minLog.y),
            1 / (maxLog.z - minLog.z)
        )
        map.withUnsafeMutableBufferPointer { dst in
            DispatchQueue.concurrentPerform(iterations: height) { y in
                for x in 0..<width {
                    let i = y * width + x
                    for c in 0..<3 {
                        let s = max(sdr[i * 4 + c].isFinite ? sdr[i * 4 + c] : 0, 0)
                        let h = max(hdr[i * 4 + c].isFinite ? hdr[i * 4 + c] : 0, 0)
                        let g = log2((h + eps) / (s + eps))
                        let norm = min(max((g - minLog[c]) * invSpan[c], 0), 1)
                        dst[i * 3 + c] = UInt8((norm * 255 + 0.5).rounded(.down))
                    }
                }
            }
        }
        return (map, meta)
    }

    /// Reconstructs extended-linear HDR Display P3 from linear SDR + 8-bit RGB gain map + ISO 21496-1 metadata
    /// at a target display headroom (`displayHeadroomStops`).
    public static func apply(
        sdrLinearDisplayP3 sdr: [Float],
        gainMapRGB8: [UInt8],
        width: Int,
        height: Int,
        metadata: Metadata,
        displayHeadroomStops: Float
    ) -> [Float] {
        let count = width * height
        let denom = max(metadata.alternateHeadroom - metadata.baseHeadroom, 1e-5)
        let w = min(max((displayHeadroomStops - metadata.baseHeadroom) / denom, 0), 1)
        var out = [Float](repeating: 1, count: count * 4)
        for i in 0..<count {
            for c in 0..<3 {
                let s = max(sdr[i * 4 + c], 0)
                let q = Float(gainMapRGB8[i * 3 + c]) / 255.0
                let g = metadata.gainMapMin[c]
                    + (metadata.gainMapMax[c] - metadata.gainMapMin[c]) * pow(q, 1 / max(metadata.gamma[c], 1e-4))
                let h = (s + metadata.baseOffset[c]) * exp2(g * w) - metadata.alternateOffset[c]
                out[i * 4 + c] = max(h, 0)
            }
        }
        return out
    }

    public static let isoNamespace = "urn:iso:std:iso:ts:21496:-1\0"

    /// Encodes the ISO/TS 21496-1 binary payload (without the JPEG APP2 marker/length header).
    public static func encodeISOPayload(_ m: Metadata) -> Data {
        var out = Data()
        out.append(contentsOf: isoNamespace.utf8)
        func putU16(_ v: UInt16) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
        func putU32(_ v: UInt32) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
        func putI32(_ v: Int32) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
        let scale: Float = 1_000_000.0
        func putUnsignedRational(_ v: Float) {
            putU32(UInt32(min(max((v * scale).rounded(), 0), Float(UInt32.max))))
            putU32(UInt32(scale))
        }
        func putSignedRational(_ v: Float) {
            putI32(Int32(min(max((v * scale).rounded(), Float(Int32.min)), Float(Int32.max))))
            putU32(UInt32(scale))
        }
        putU16(0) // minimum_version
        putU16(0) // writer_version
        let flags: UInt8 = 0x80 | (m.useBaseColorSpace ? 0x40 : 0x00) // bit 7: multi-channel RGB, bit 6: use_base_colour_space
        out.append(flags)
        putUnsignedRational(m.baseHeadroom)
        putUnsignedRational(m.alternateHeadroom)
        for c in 0..<3 {
            putSignedRational(m.gainMapMin[c])
            putSignedRational(m.gainMapMax[c])
            putUnsignedRational(m.gamma[c])
            putSignedRational(m.baseOffset[c])
            putSignedRational(m.alternateOffset[c])
        }
        return out
    }

    /// Decodes an ISO/TS 21496-1 binary payload (with or without the namespace prefix).
    public static func decodeISOPayload(_ data: Data) -> Metadata? {
        let prefix = Data(isoNamespace.utf8)
        var pos = 0
        if data.starts(with: prefix) { pos = prefix.count }
        guard data.count >= pos + 5 + 16 else { return nil }
        func readU32() -> UInt32 {
            let v = UInt32(data[pos]) << 24 | UInt32(data[pos + 1]) << 16
                | UInt32(data[pos + 2]) << 8 | UInt32(data[pos + 3])
            pos += 4
            return v
        }
        func readI32() -> Int32 { Int32(bitPattern: readU32()) }
        func readURational() -> Float {
            let n = readU32(), d = max(readU32(), 1)
            return Float(n) / Float(d)
        }
        func readSRational() -> Float {
            let n = readI32(), d = max(readU32(), 1)
            return Float(n) / Float(d)
        }
        pos += 4 // min/writer versions
        let flags = data[pos]; pos += 1
        let isMultiChannel = (flags & 0x80) != 0
        let useBase = (flags & 0x40) != 0
        let baseH = readURational()
        let altH = readURational()
        let chCount = isMultiChannel ? 3 : 1
        guard data.count >= pos + chCount * 40 else { return nil }
        var gMin = SIMD3<Float>.zero
        var gMax = SIMD3<Float>.zero
        var gam = SIMD3<Float>.one
        var bOff = SIMD3<Float>.zero
        var aOff = SIMD3<Float>.zero
        for c in 0..<chCount {
            gMin[c] = readSRational()
            gMax[c] = readSRational()
            gam[c] = readURational()
            bOff[c] = readSRational()
            aOff[c] = readSRational()
        }
        if !isMultiChannel {
            gMin = SIMD3(repeating: gMin.x)
            gMax = SIMD3(repeating: gMax.x)
            gam = SIMD3(repeating: gam.x)
            bOff = SIMD3(repeating: bOff.x)
            aOff = SIMD3(repeating: aOff.x)
        }
        return Metadata(
            baseHeadroom: baseH, alternateHeadroom: altH,
            gainMapMin: gMin, gainMapMax: gMax, gamma: gam,
            baseOffset: bOff, alternateOffset: aOff, useBaseColorSpace: useBase
        )
    }

    /// Packages a primary SDR JPEG and a secondary Gain-Map JPEG into a single ISO 21496-1 +
    /// Ultra HDR compatible MPF JPEG file (portable across all platforms).
    public static func packageJPEG(
        primaryJPEG: Data,
        gainMapJPEG: Data,
        metadata: Metadata
    ) -> Data? {
        guard primaryJPEG.count >= 4, primaryJPEG[0] == 0xFF, primaryJPEG[1] == 0xD8,
              gainMapJPEG.count >= 4, gainMapJPEG[0] == 0xFF, gainMapJPEG[1] == 0xD8 else {
            return nil
        }
        func appSegment(marker: UInt8, payload: Data) -> Data {
            var seg = Data(capacity: 4 + payload.count)
            seg.append(0xFF)
            seg.append(marker)
            var len = UInt16(payload.count + 2).bigEndian
            withUnsafeBytes(of: &len) { seg.append(contentsOf: $0) }
            seg.append(payload)
            return seg
        }

        // 1. Secondary image: inject ISO 21496-1 APP2 + Ultra HDR hdrgm XMP right after SOI.
        let isoApp2 = appSegment(marker: 0xE2, payload: encodeISOPayload(metadata))
        let secondaryXMP = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" hdrgm:Version="1.0" hdrgm:BaseRenditionIsHDR="False" hdrgm:HDRCapacityMin="\(metadata.baseHeadroom)" hdrgm:HDRCapacityMax="\(metadata.alternateHeadroom)"><hdrgm:GainMapMin><rdf:Seq><rdf:li>\(metadata.gainMapMin.x)</rdf:li><rdf:li>\(metadata.gainMapMin.y)</rdf:li><rdf:li>\(metadata.gainMapMin.z)</rdf:li></rdf:Seq></hdrgm:GainMapMin><hdrgm:GainMapMax><rdf:Seq><rdf:li>\(metadata.gainMapMax.x)</rdf:li><rdf:li>\(metadata.gainMapMax.y)</rdf:li><rdf:li>\(metadata.gainMapMax.z)</rdf:li></rdf:Seq></hdrgm:GainMapMax><hdrgm:Gamma><rdf:Seq><rdf:li>\(metadata.gamma.x)</rdf:li><rdf:li>\(metadata.gamma.y)</rdf:li><rdf:li>\(metadata.gamma.z)</rdf:li></rdf:Seq></hdrgm:Gamma><hdrgm:OffsetSDR><rdf:Seq><rdf:li>\(metadata.baseOffset.x)</rdf:li><rdf:li>\(metadata.baseOffset.y)</rdf:li><rdf:li>\(metadata.baseOffset.z)</rdf:li></rdf:Seq></hdrgm:OffsetSDR><hdrgm:OffsetHDR><rdf:Seq><rdf:li>\(metadata.alternateOffset.x)</rdf:li><rdf:li>\(metadata.alternateOffset.y)</rdf:li><rdf:li>\(metadata.alternateOffset.z)</rdf:li></rdf:Seq></hdrgm:OffsetHDR></rdf:Description></rdf:RDF></x:xmpmeta>
        """
        var secXmpPayload = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
        secXmpPayload.append(contentsOf: secondaryXMP.utf8)
        let secXmpApp1 = appSegment(marker: 0xE1, payload: secXmpPayload)

        var fullGainMap = Data(capacity: gainMapJPEG.count + isoApp2.count + secXmpApp1.count)
        fullGainMap.append(gainMapJPEG.prefix(2))
        fullGainMap.append(isoApp2)
        fullGainMap.append(secXmpApp1)
        fullGainMap.append(gainMapJPEG.dropFirst(2))

        // 2. Primary image: Container XMP (Ultra HDR) + ISO 21496-1 version-only APP2 + MPF APP2.
        let primaryXMP = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" xmlns:Container="http://ns.google.com/photos/1.0/container/" xmlns:Item="http://ns.google.com/photos/1.0/container/item/" hdrgm:Version="1.0"><Container:Directory><rdf:Seq><rdf:li rdf:parseType="Resource"><Container:Item Item:Semantic="Primary" Item:Mime="image/jpeg"/></rdf:li><rdf:li rdf:parseType="Resource"><Container:Item Item:Semantic="GainMap" Item:Mime="image/jpeg" Item:Length="\(fullGainMap.count)"/></rdf:li></rdf:Seq></Container:Directory></rdf:Description></rdf:RDF></x:xmpmeta>
        """
        var priXmpPayload = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
        priXmpPayload.append(contentsOf: primaryXMP.utf8)
        let priXmpApp1 = appSegment(marker: 0xE1, payload: priXmpPayload)

        var priIsoPayload = Data(isoNamespace.utf8)
        priIsoPayload.append(contentsOf: [0, 0, 0, 0]) // min_version=0, writer_version=0
        let priIsoApp2 = appSegment(marker: 0xE2, payload: priIsoPayload)

        // Build CIPA DC-007 MPF APP2 segment (fixed 86-byte payload + 4-byte marker/len = 90 bytes)
        let mpfPayloadSize = 4 + 8 + 2 + 3 * 12 + 4 + 2 * 16 // "MPF\0" + TIFF hdr + 3 tags + nextIFD + 2 MP entries = 86
        let mpfSegmentSize = 4 + mpfPayloadSize
        let primaryTotalSize = primaryJPEG.count + priXmpApp1.count + priIsoApp2.count + mpfSegmentSize
        // MPF offset is measured from the start of the MPF TIFF header ("MM\0*") inside the MPF APP2 segment:
        // SOI (2) + priXmpApp1 + priIsoApp2 + 4 (FF E2 len) + 4 ("MPF\0")
        let mpfHeaderPosInFile = 2 + priXmpApp1.count + priIsoApp2.count + 8
        let gainMapOffsetFromMPF = primaryTotalSize - mpfHeaderPosInFile

        var mpf = Data(capacity: mpfPayloadSize)
        mpf.append(contentsOf: [0x4D, 0x50, 0x46, 0x00]) // "MPF\0"
        mpf.append(contentsOf: [0x4D, 0x4D, 0x00, 0x2A]) // Big-endian TIFF "MM\0*"
        func putBE16(_ v: UInt16) { var be = v.bigEndian; withUnsafeBytes(of: &be) { mpf.append(contentsOf: $0) } }
        func putBE32(_ v: UInt32) { var be = v.bigEndian; withUnsafeBytes(of: &be) { mpf.append(contentsOf: $0) } }
        putBE32(8) // IFD offset
        putBE16(3) // 3 MP Index IFD entries
        // Tag 0xB000 MPFVersion = "0100"
        putBE16(0xB000); putBE16(7); putBE32(4); mpf.append(contentsOf: "0100".utf8)
        // Tag 0xB001 NumberOfImages = 2
        putBE16(0xB001); putBE16(4); putBE32(1); putBE32(2)
        // Tag 0xB002 MPEntry (32 bytes at offset 8 + 2 + 36 + 4 = 50)
        putBE16(0xB002); putBE16(7); putBE32(32); putBE32(50)
        putBE32(0) // Next IFD = 0
        // MP Entry 0: Primary image
        putBE32(0x0300_0000) // Representative + Primary JPEG
        putBE32(UInt32(primaryTotalSize))
        putBE32(0)
        putBE32(0)
        // MP Entry 1: Gain Map secondary image
        putBE32(0x0000_0000) // Undefined/Auxiliary JPEG
        putBE32(UInt32(fullGainMap.count))
        putBE32(UInt32(gainMapOffsetFromMPF))
        putBE32(0)

        let mpfApp2 = appSegment(marker: 0xE2, payload: mpf)
        precondition(mpfApp2.count == mpfSegmentSize)

        var combined = Data(capacity: primaryTotalSize + fullGainMap.count)
        combined.append(primaryJPEG.prefix(2))
        combined.append(priXmpApp1)
        combined.append(priIsoApp2)
        combined.append(mpfApp2)
        combined.append(primaryJPEG.dropFirst(2))
        combined.append(fullGainMap)
        return combined
    }
}

#if canImport(ImageIO) && canImport(CoreImage) && canImport(CoreGraphics)
/// Apple-platform unified HDR still encoder used by `ImageIOStillEncoder`, the `fotufilm` CLI,
/// and the native iOS/iPadOS app.
public enum HDRStillEncoderApple {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    public struct Request {
        public var sdrImage: CGImage
        public var hdrLinearDisplayP3: [Float]
        /// The same pixels in a file, read instead of the array where there are any: a file's pages are not
        /// counted against the app, and the system can take them back.
        public var hdrLinearFile: MappedBuffer?
        public var width: Int
        public var height: Int
        public var quality: Double
        public var transfer: HDRTransferFunction
        public var exrDepth: HDREXRBitDepth
        public var linearGamut: HDRColorGamut
        public var targetHeadroomStops: Float
        public var properties: [String: Any]

        public init(
            sdrImage: CGImage,
            hdrLinearDisplayP3: [Float],
            width: Int,
            height: Int,
            quality: Double = 0.95,
            transfer: HDRTransferFunction = .pq,
            exrDepth: HDREXRBitDepth = .half16,
            linearGamut: HDRColorGamut = .rec2020,
            targetHeadroomStops: Float = 3.0,
            properties: [String: Any] = [:]
        ) {
            self.sdrImage = sdrImage
            self.hdrLinearDisplayP3 = hdrLinearDisplayP3
            self.width = width
            self.height = height
            self.quality = quality
            self.transfer = transfer
            self.exrDepth = exrDepth
            self.linearGamut = linearGamut
            self.targetHeadroomStops = targetHeadroomStops
            self.properties = properties
        }

        fileprivate func withLinearPixels<Result>(
            _ body: (UnsafeBufferPointer<Float>) throws -> Result
        ) rethrows -> Result {
            if let hdrLinearFile {
                return try body(UnsafeBufferPointer(hdrLinearFile.bound(to: Float.self)))
            }
            return try hdrLinearDisplayP3.withUnsafeBufferPointer(body)
        }
    }

    /// MIME types supported by this Apple host for still writing.
    public static var supportedMIMETypes: [String] {
        var list = ["image/heic", "image/jpeg", "image/png", "image/tiff", "image/x-exr"]
        let dest = Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
        if dest.contains("public.avif") {
            list.append("image/avif")
        }
        if dest.contains("public.jpeg-xl") || findCJXL() != nil {
            list.append("image/jxl")
        }
        return list
    }

    private static func findCJXL() -> String? {
        for candidate in ["/opt/homebrew/bin/cjxl", "/usr/local/bin/cjxl", "/usr/bin/cjxl"] {
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// Hands `body` an extended-linear Display P3 `CIImage` of RGBA Float32 pixels (no HLG cap!). The image reads
    /// the pixels where they are, as a copy is 16 bytes a pixel, so it must not outlive the call.
    private static func withExtendedLinearCIImage<Result>(
        linearDisplayP3: UnsafeBufferPointer<Float>, width: Int, height: Int, _ body: (CIImage?) throws -> Result
    ) rethrows -> Result {
        guard width > 0, height > 0, linearDisplayP3.count >= width * height * 4,
              let pixels = linearDisplayP3.baseAddress,
              let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { return try body(nil) }
        // Core Image keeps what it drew a picture with until it is told to let go.
        defer { context.clearCaches() }
        // The pool lets go of what Core Image made of the pixels while they are still there.
        return try autoreleasepool {
            let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: pixels),
                            count: width * height * 16, deallocator: .none)
            return try body(CIImage(
                bitmapData: data,
                bytesPerRow: width * 16,
                size: CGSize(width: width, height: height),
                format: .RGBAf,
                colorSpace: space
            ))
        }
    }

    /// Encodes a 16-bit BT.2100 PQ or HLG Rec.2020 `CGImage` from extended-linear Display P3 RGBA.
    public static func makeEncoded16CGImage(
        linearDisplayP3: [Float], width: Int, height: Int, transfer: HDRTransferFunction
    ) -> CGImage? {
        linearDisplayP3.withUnsafeBufferPointer {
            makeEncoded16CGImage(linearDisplayP3: $0, width: width, height: height, transfer: transfer)
        }
    }

    private static func makeEncoded16CGImage(
        linearDisplayP3 src: UnsafeBufferPointer<Float>, width: Int, height: Int, transfer: HDRTransferFunction
    ) -> CGImage? {
        guard width > 0, height > 0, src.count >= width * height * 4 else { return nil }
        let csName = transfer == .pq ? CGColorSpace.itur_2100_PQ : CGColorSpace.itur_2100_HLG
        guard let space = CGColorSpace(name: csName) else { return nil }
        // The image takes this memory over: filling an array would mean a second copy of every pixel.
        let byteCount = width * height * 8
        guard let memory = malloc(byteCount) else { return nil }
        let dst = memory.bindMemory(to: UInt16.self, capacity: width * height * 4)
        DispatchQueue.concurrentPerform(iterations: height) { y in
            for x in 0..<width {
                let i = (y * width + x) * 4
                let rgb = SIMD3<Float>(
                    src[i].isFinite ? src[i] : 0,
                    src[i + 1].isFinite ? src[i + 1] : 0,
                    src[i + 2].isFinite ? src[i + 2] : 0
                )
                let code: SIMD3<Float> = transfer == .pq
                    ? FilmOutputConversion.encodePQFromDisplayP3(rgb)
                    : FilmOutputConversion.encodeBT2100HLGFromDisplayP3(rgb)
                dst[i] = UInt16((min(max(code.x, 0), 1) * 65535 + 0.5).rounded(.down))
                dst[i + 1] = UInt16((min(max(code.y, 0), 1) * 65535 + 0.5).rounded(.down))
                dst[i + 2] = UInt16((min(max(code.z, 0), 1) * 65535 + 0.5).rounded(.down))
                dst[i + 3] = 65535
            }
        }
        guard let provider = CGDataProvider(dataInfo: nil, data: memory, size: byteCount,
                                            releaseData: { _, data, _ in free(UnsafeMutableRawPointer(mutating: data)) })
        else {
            free(memory)
            return nil
        }
        return CGImage(
            width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
            bytesPerRow: width * 8, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    public static func write(_ request: Request, mimeType: String, to url: URL) throws {
        try request.withLinearPixels { try write(request, linear: $0, mimeType: mimeType, to: url) }
    }

    private static func write(_ request: Request, linear: UnsafeBufferPointer<Float>,
                              mimeType: String, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        func annotated(_ image: CIImage) -> CIImage {
            request.properties.isEmpty ? image
                : image.settingProperties(image.properties.merging(request.properties) { _, kept in kept })
        }
        let stats = HDRMasteringStats.measure(linearDisplayP3: linear, width: request.width, height: request.height)

        switch mimeType {
        case "image/heic":
            try withExtendedLinearCIImage(
                linearDisplayP3: linear,
                width: request.width, height: request.height) { hdrCI in
                guard let hdrCI else {
                    throw NSError(domain: "FotufilmHDR", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Could not build extended-linear HDR image."])
                }
                if #available(macOS 15, iOS 18, *) {
                    try context.writeHEIFRepresentation(
                        of: annotated(CIImage(cgImage: request.sdrImage)),
                        to: url,
                        format: .RGB10,
                        colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!,
                        options: [
                            .hdrImage: hdrCI,
                            .hdrGainMapAsRGB: true,
                            CIImageRepresentationOption(
                                rawValue: kCGImageDestinationLossyCompressionQuality as String): request.quality,
                        ]
                    )
                } else {
                    guard let space = CGColorSpace(name: CGColorSpace.itur_2100_PQ) else {
                        throw NSError(domain: "FotufilmHDR", code: 2, userInfo: nil)
                    }
                    try context.writeHEIF10Representation(
                        of: annotated(hdrCI), to: url, colorSpace: space, options: [:]
                    )
                }
            }

        case "image/jpeg":
            try withExtendedLinearCIImage(
                linearDisplayP3: linear,
                width: request.width, height: request.height) { hdrCI in
                if #available(macOS 15, iOS 18, *), let hdrCI {
                    try context.writeJPEGRepresentation(
                        of: annotated(CIImage(cgImage: request.sdrImage)),
                        to: url,
                        colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!,
                        options: [
                            .hdrImage: hdrCI,
                            .hdrGainMapAsRGB: true,
                            CIImageRepresentationOption(
                                rawValue: kCGImageDestinationLossyCompressionQuality as String): request.quality,
                        ]
                    )
                } else {
                    try writePortableISO21496JPEG(request, linear: Array(linear), to: url)
                }
            }

        case "image/png":
            guard let cg = makeEncoded16CGImage(
                linearDisplayP3: linear,
                width: request.width, height: request.height,
                transfer: request.transfer) else {
                throw NSError(domain: "FotufilmHDR", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "Could not encode 16-bit HDR PNG."])
            }
            let buf = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(
                buf as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
                throw NSError(domain: "FotufilmHDR", code: 4, userInfo: nil)
            }
            CGImageDestinationAddImage(dest, cg, request.properties as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw NSError(domain: "FotufilmHDR", code: 5, userInfo: nil)
            }
            let withCICP = PNGCICPWriter.ensureHDRChunks(
                in: buf as Data, transfer: request.transfer, stats: stats
            )
            try withCICP.write(to: url, options: .atomic)

        case "image/avif":
            guard let cg = makeEncoded16CGImage(
                linearDisplayP3: linear,
                width: request.width, height: request.height,
                transfer: request.transfer) else {
                throw NSError(domain: "FotufilmHDR", code: 6,
                              userInfo: [NSLocalizedDescriptionKey: "Could not encode HDR AVIF."])
            }
            guard let dest = CGImageDestinationCreateWithURL(
                url as CFURL, "public.avif" as CFString, 1, nil) else {
                throw NSError(domain: "FotufilmHDR", code: 7,
                              userInfo: [NSLocalizedDescriptionKey: "AVIF encoding is not supported on this OS."])
            }
            var opts = request.properties
            opts[kCGImageDestinationLossyCompressionQuality as String] = request.quality
            CGImageDestinationAddImage(dest, cg, opts as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw NSError(domain: "FotufilmHDR", code: 8,
                              userInfo: [NSLocalizedDescriptionKey: "Could not finalize HDR AVIF."])
            }

        case "image/x-exr":
            let exr = OpenEXRWriter.encode(
                linearDisplayP3: linear,
                width: request.width, height: request.height,
                depth: request.exrDepth, gamut: request.linearGamut
            )
            try exr.write(to: url, options: .atomic)

        case "image/tiff":
            let tiff = Float32TIFFWriter.encode(
                linearDisplayP3: linear,
                width: request.width, height: request.height,
                gamut: request.linearGamut
            )
            try tiff.write(to: url, options: .atomic)

        case "image/jxl":
            let destTypes = Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
            if destTypes.contains("public.jpeg-xl"),
               let cg = makeEncoded16CGImage(
                linearDisplayP3: linear,
                width: request.width, height: request.height,
                transfer: request.transfer),
               let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg-xl" as CFString, 1, nil) {
                var opts = request.properties
                opts[kCGImageDestinationLossyCompressionQuality as String] = request.quality
                CGImageDestinationAddImage(dest, cg, opts as CFDictionary)
                if CGImageDestinationFinalize(dest) { return }
            }
            #if os(macOS)
            if let cjxl = findCJXL() {
                let tmpPNG = url.deletingLastPathComponent()
                    .appendingPathComponent(".fotufilm-jxl-\(UUID().uuidString).png")
                defer { try? FileManager.default.removeItem(at: tmpPNG) }
                try write(request, mimeType: "image/png", to: tmpPNG)
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: cjxl)
                let q = Int(min(max((request.quality * 100).rounded(), 10), 100))
                proc.arguments = [tmpPNG.path, url.path, "-q", "\(q)"]
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 { return }
            }
            #endif
            throw NSError(domain: "FotufilmHDR", code: 9,
                          userInfo: [NSLocalizedDescriptionKey: "JPEG XL encoding is unavailable on this host."])

        default:
            throw NSError(domain: "FotufilmHDR", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "Unsupported HDR still type \(mimeType)."])
        }
    }

    private static func writePortableISO21496JPEG(_ request: Request, linear: [Float], to url: URL) throws {
        let sdrLinear = HDRFilmicDelivery.makeMatchedSDRBase(
            fromHDRLinearDisplayP3: linear,
            width: request.width, height: request.height,
            sdrRollOff: 0.5, sdrTrimEV: 0
        )
        let (gmBytes, meta) = ISO21496GainMap.compute(
            sdrLinearDisplayP3: sdrLinear,
            hdrLinearDisplayP3: linear,
            width: request.width, height: request.height,
            targetHeadroomStops: request.targetHeadroomStops
        )
        let primaryData = NSMutableData()
        guard let priDest = CGImageDestinationCreateWithData(
            primaryData as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "FotufilmHDR", code: 11, userInfo: nil)
        }
        var opts = request.properties
        opts[kCGImageDestinationLossyCompressionQuality as String] = request.quality
        CGImageDestinationAddImage(priDest, request.sdrImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(priDest) else {
            throw NSError(domain: "FotufilmHDR", code: 12, userInfo: nil)
        }

        // Encode 8-bit RGB gain map JPEG
        var gmRGBA = [UInt8](repeating: 255, count: request.width * request.height * 4)
        for i in 0..<(request.width * request.height) {
            gmRGBA[i * 4] = gmBytes[i * 3]
            gmRGBA[i * 4 + 1] = gmBytes[i * 3 + 1]
            gmRGBA[i * 4 + 2] = gmBytes[i * 3 + 2]
        }
        guard let provider = CGDataProvider(data: Data(gmRGBA) as CFData),
              let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let gmCG = CGImage(
                width: request.width, height: request.height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: request.width * 4, space: cs,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw NSError(domain: "FotufilmHDR", code: 13, userInfo: nil)
        }
        let gmData = NSMutableData()
        guard let gmDest = CGImageDestinationCreateWithData(
            gmData as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "FotufilmHDR", code: 14, userInfo: nil)
        }
        CGImageDestinationAddImage(gmDest, gmCG, [
            kCGImageDestinationLossyCompressionQuality as String: 0.90
        ] as CFDictionary)
        guard CGImageDestinationFinalize(gmDest),
              let packaged = ISO21496GainMap.packageJPEG(
                primaryJPEG: primaryData as Data,
                gainMapJPEG: gmData as Data,
                metadata: meta) else {
            throw NSError(domain: "FotufilmHDR", code: 15, userInfo: nil)
        }
        try packaged.write(to: url, options: .atomic)
    }
}
#endif
