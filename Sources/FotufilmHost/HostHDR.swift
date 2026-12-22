import Dispatch
import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

/// View-only HDR inspection toggles that re-composite the live preview instantaneously without
/// re-developing the film or persisting into the saved edit.
struct HostHdrInspect: Equatable, Sendable {
    var previewSDR: Bool = false
    var hdrZoneOverlay: Bool = false
    var shadowClipOverlay: Bool = false
    var highlightClipOverlay: Bool = false

    static let none = HostHdrInspect()

    var hasAnyOverlay: Bool {
        previewSDR || hdrZoneOverlay || shadowClipOverlay || highlightClipOverlay
    }

    init(previewSDR: Bool = false, hdrZoneOverlay: Bool = false,
         shadowClipOverlay: Bool = false, highlightClipOverlay: Bool = false) {
        self.previewSDR = previewSDR
        self.hdrZoneOverlay = hdrZoneOverlay
        self.shadowClipOverlay = shadowClipOverlay
        self.highlightClipOverlay = highlightClipOverlay
    }

    init(_ dict: [String: Any]?) {
        guard let dict else { return }
        previewSDR = dict["previewSDR"] as? Bool == true
        hdrZoneOverlay = dict["hdrZoneOverlay"] as? Bool == true
        shadowClipOverlay = dict["shadowClipOverlay"] as? Bool == true
        highlightClipOverlay = dict["highlightClipOverlay"] as? Bool == true
    }

    var cacheKey: String {
        "\(previewSDR ? 1 : 0)\(hdrZoneOverlay ? 1 : 0)\(shadowClipOverlay ? 1 : 0)\(highlightClipOverlay ? 1 : 0)"
    }
}

/// Lightroom-style 384-bin extended-linear SDR+HDR histogram + clipping telemetry computed directly
/// from float linear Display P3 pixels (via Vogel GPU `ff_hdr_compute_histogram` or exact CPU parity).
struct HostHdrHistogram: Sendable {
    /// 4 × 384 bins (R, G, B, Luma): bins 0..255 = SDR sRGB-encoded [0..1],
    /// bins 256..383 = HDR +0..+4 EV at 32 bins/stop.
    var red: [UInt32]
    var green: [UInt32]
    var blue: [UInt32]
    var luma: [UInt32]
    /// 5 × 256 bins: Cb, Cr, OKLab L, a, b.
    var cb: [UInt32]
    var cr: [UInt32]
    var oklabL: [UInt32]
    var oklabA: [UInt32]
    var oklabB: [UInt32]

    var validPixelCount: UInt32
    var shadowClipRGB: (UInt32, UInt32, UInt32)
    var sdrClipRGB: (UInt32, UInt32, UInt32)
    var hdrTargetClipRGB: (UInt32, UInt32, UInt32)
    var displayClipRGB: (UInt32, UInt32, UInt32)
    var hdrPixelCount: UInt32
    var peakLinear: Float
    var targetHeadroomStops: Float
    var displayHeadroomStops: Float
    var hdrActive: Bool

    /// Serializes metadata as JSON and packs all 9 bin arrays sequentially as little-endian UInt32
    /// bytes (`4*384 + 5*256 = 2816` UInt32s = 11,264 bytes) for zero-overhead transport to Flutter.
    func encodeAnswer() -> (json: [String: Any], binsBytes: [UInt8]) {
        let total = 4 * 384 + 5 * 256
        var packed = [UInt32](repeating: 0, count: total)
        var off = 0
        func copy(_ src: [UInt32], _ count: Int) {
            for i in 0..<min(src.count, count) { packed[off + i] = src[i].littleEndian }
            off += count
        }
        copy(red, 384); copy(green, 384); copy(blue, 384); copy(luma, 384)
        copy(cb, 256); copy(cr, 256); copy(oklabL, 256); copy(oklabA, 256); copy(oklabB, 256)
        let bytes = packed.withUnsafeBytes { Array($0) }
        let json: [String: Any] = [
            "count": Int(validPixelCount),
            "sdrBins": 256,
            "hdrBins": 128,
            "hdrMaxStops": 4.0,
            "hdrActive": hdrActive,
            "peakLinear": Double(peakLinear),
            "peakStops": Double(max(0, log2(max(peakLinear, 1)))),
            "targetHeadroomStops": Double(targetHeadroomStops),
            "displayHeadroomStops": Double(displayHeadroomStops),
            "hdrPixelCount": Int(hdrPixelCount),
            "shadowClip": [Int(shadowClipRGB.0), Int(shadowClipRGB.1), Int(shadowClipRGB.2)],
            "sdrClip": [Int(sdrClipRGB.0), Int(sdrClipRGB.1), Int(sdrClipRGB.2)],
            "hdrTargetClip": [Int(hdrTargetClipRGB.0), Int(hdrTargetClipRGB.1), Int(hdrTargetClipRGB.2)],
            "displayClip": [Int(displayClipRGB.0), Int(displayClipRGB.1), Int(displayClipRGB.2)],
        ]
        return (json, bytes)
    }

    /// Exact CPU parity computation matching `HdrHistogramReduce.slang` for non-Vogel paths
    /// (Halide / No Film / fallback).
    static func computeCPU(
        linearDisplayP3: [Float],
        width: Int,
        height: Int,
        targetHeadroomStops: Float,
        displayHeadroomStops: Float,
        hdrActive: Bool
    ) -> HostHdrHistogram {
        var rBins = [UInt32](repeating: 0, count: 384)
        var gBins = [UInt32](repeating: 0, count: 384)
        var bBins = [UInt32](repeating: 0, count: 384)
        var yBins = [UInt32](repeating: 0, count: 384)
        var cbBins = [UInt32](repeating: 0, count: 256)
        var crBins = [UInt32](repeating: 0, count: 256)
        var okLBins = [UInt32](repeating: 0, count: 256)
        var okABins = [UInt32](repeating: 0, count: 256)
        var okBBins = [UInt32](repeating: 0, count: 256)

        guard width > 0, height > 0, linearDisplayP3.count >= width * height * 4 else {
            return HostHdrHistogram(
                red: rBins, green: gBins, blue: bBins, luma: yBins,
                cb: cbBins, cr: crBins, oklabL: okLBins, oklabA: okABins, oklabB: okBBins,
                validPixelCount: 0, shadowClipRGB: (0, 0, 0), sdrClipRGB: (0, 0, 0),
                hdrTargetClipRGB: (0, 0, 0), displayClipRGB: (0, 0, 0),
                hdrPixelCount: 0, peakLinear: 1,
                targetHeadroomStops: targetHeadroomStops,
                displayHeadroomStops: displayHeadroomStops,
                hdrActive: hdrActive
            )
        }

        let longEdge = max(width, height)
        let stride = max(1, (longEdge + 383) / 384)
        let targetLin = exp2(max(targetHeadroomStops, 0))
        let displayLin = exp2(max(displayHeadroomStops, 0))
        let shadowEps: Float = 0.0005
        let targetClipThresh = targetLin * 0.995
        let displayClipThresh = displayLin * 0.995

        // Display P3 -> LMS (matching HdrHistogramReduce.slang / CSS Color 4)
        let kr: Float = 0.2289746, kg: Float = 0.6917385, kb: Float = 0.0792869
        let inv2Kb: Float = 1.0 / (2.0 * (1.0 - kb))
        let inv2Kr: Float = 1.0 / (2.0 * (1.0 - kr))

        @inline(__always)
        func toBin384(_ lin: Float) -> Int {
            if lin <= 0 { return 0 }
            if lin <= 1.0 {
                let s = ColorScience.linearToSrgb(lin)
                return min(max(Int((s * 256.0).rounded(.down)), 0), 255)
            }
            let stops = min(max(log2(lin), 0), 4.0)
            let b = 256 + Int((stops * 32.0).rounded(.down))
            return min(max(b, 256), 383)
        }

        var validCount: UInt32 = 0
        var shR: UInt32 = 0, shG: UInt32 = 0, shB: UInt32 = 0
        var sdrR: UInt32 = 0, sdrG: UInt32 = 0, sdrB: UInt32 = 0
        var tgtR: UInt32 = 0, tgtG: UInt32 = 0, tgtB: UInt32 = 0
        var dspR: UInt32 = 0, dspG: UInt32 = 0, dspB: UInt32 = 0
        var hdrCount: UInt32 = 0
        var peak: Float = 0

        var y = 0
        while y < height {
            var x = 0
            while x < width {
                let i = (y * width + x) * 4
                let a = linearDisplayP3[i + 3]
                if a > 0.001 {
                    let r = max(linearDisplayP3[i].isFinite ? linearDisplayP3[i] : 0, 0)
                    let g = max(linearDisplayP3[i + 1].isFinite ? linearDisplayP3[i + 1] : 0, 0)
                    let b = max(linearDisplayP3[i + 2].isFinite ? linearDisplayP3[i + 2] : 0, 0)
                    let lum = kr * r + kg * g + kb * b
                    rBins[toBin384(r)] &+= 1
                    gBins[toBin384(g)] &+= 1
                    bBins[toBin384(b)] &+= 1
                    yBins[toBin384(lum)] &+= 1

                    let sr = ColorScience.linearToSrgb(min(r, 1))
                    let sg = ColorScience.linearToSrgb(min(g, 1))
                    let sb = ColorScience.linearToSrgb(min(b, 1))
                    let sy = kr * sr + kg * sg + kb * sb
                    let cbVal = 0.5 + (sb - sy) * inv2Kb
                    let crVal = 0.5 + (sr - sy) * inv2Kr
                    cbBins[min(max(Int((cbVal * 255.0 + 0.5).rounded(.down)), 0), 255)] &+= 1
                    crBins[min(max(Int((crVal * 255.0 + 0.5).rounded(.down)), 0), 255)] &+= 1

                    let crR = min(r, 1), crG = min(g, 1), crB = min(b, 1)
                    let l = cbrtf(max(0.481395 * crR + 0.462121 * crG + 0.056484 * crB, 0))
                    let m = cbrtf(max(0.228829 * crR + 0.653226 * crG + 0.117945 * crB, 0))
                    let s = cbrtf(max(0.084809 * crR + 0.392282 * crG + 0.522909 * crB, 0))
                    let okL = 0.21045426 * l + 0.79361778 * m - 0.00407204 * s
                    let okA = 1.97799853 * l - 2.42859224 * m + 0.45059371 * s
                    let okB = 0.02590404 * l + 0.78277171 * m - 0.80867576 * s
                    okLBins[min(max(Int((okL * 255.0 + 0.5).rounded(.down)), 0), 255)] &+= 1
                    okABins[abs(okA) < 1e-6 ? 128 : min(max(Int(((okA / 0.8 + 0.5) * 255.0 + 0.5).rounded(.down)), 0), 255)] &+= 1
                    okBBins[abs(okB) < 1e-6 ? 128 : min(max(Int(((okB / 0.8 + 0.5) * 255.0 + 0.5).rounded(.down)), 0), 255)] &+= 1

                    if r <= shadowEps { shR &+= 1 }
                    if g <= shadowEps { shG &+= 1 }
                    if b <= shadowEps { shB &+= 1 }
                    if r >= 0.996 { sdrR &+= 1 }
                    if g >= 0.996 { sdrG &+= 1 }
                    if b >= 0.996 { sdrB &+= 1 }
                    if r >= targetClipThresh { tgtR &+= 1 }
                    if g >= targetClipThresh { tgtG &+= 1 }
                    if b >= targetClipThresh { tgtB &+= 1 }
                    if r >= displayClipThresh { dspR &+= 1 }
                    if g >= displayClipThresh { dspG &+= 1 }
                    if b >= displayClipThresh { dspB &+= 1 }
                    let chMax = max(r, max(g, b))
                    if chMax > 1.005 { hdrCount &+= 1 }
                    if chMax > peak { peak = chMax }
                    validCount &+= 1
                }
                x += stride
            }
            y += stride
        }

        return HostHdrHistogram(
            red: rBins, green: gBins, blue: bBins, luma: yBins,
            cb: cbBins, cr: crBins, oklabL: okLBins, oklabA: okABins, oklabB: okBBins,
            validPixelCount: validCount,
            shadowClipRGB: (shR, shG, shB),
            sdrClipRGB: (sdrR, sdrG, sdrB),
            hdrTargetClipRGB: (tgtR, tgtG, tgtB),
            displayClipRGB: (dspR, dspG, dspB),
            hdrPixelCount: hdrCount,
            peakLinear: max(peak, 0),
            targetHeadroomStops: targetHeadroomStops,
            displayHeadroomStops: displayHeadroomStops,
            hdrActive: hdrActive
        )
    }
}

/// CPU parity ISO 21496-1 adaptive display compositor & Lightroom HDR Zone / Clipping overlay
/// renderer matching `HdrPreviewComposite.slang`.
enum HostHdrComposite {
    /// One channel of the composite, the overlays aside: the master's light to the display's.
    struct Tone {
        private let gain, knee, cap, power: Float
        /// How far from the SDR rendition (0) to the master (1) this display is.
        private let weight: Float

        init(targetHeadroomStops: Float, displayHeadroomStops: Float, sdrRollOff: Float, sdrTrimEV: Float,
             hdr: Bool) {
            weight = hdr ? min(max(max(displayHeadroomStops, 0) / max(targetHeadroomStops, 0.25), 0), 1) : 0
            gain = pow(2.0, min(max(sdrTrimEV, -1), 1))
            let ro = min(max(sdrRollOff, 0), 1)
            knee = 0.92 - 0.30 * ro
            cap = max(1.0 - knee, 0.04)
            power = 2.8 - 1.3 * ro
        }

        @inline(__always)
        func sdr(_ light: Float) -> Float {
            let c = light * gain
            if c <= knee { return max(c, 0) }
            let x = c - knee
            let u = x / cap
            if u <= 1 { return min(knee + x / pow(1 + pow(u, power), 1 / power), 1) }
            return min(knee + cap / pow(1 + pow(1 / u, power), 1 / power), 1)
        }

        /// ISO 21496-1: between the two in the logarithm of the light.
        @inline(__always)
        func display(_ master: Float, sdr: Float) -> Float {
            if weight <= 1e-4 { return sdr }
            if weight >= 0.9999 { return master }
            let eps: Float = 1.0 / 64.0
            return max((sdr + eps) * exp2(log2((master + eps) / (sdr + eps)) * weight) - eps, 0)
        }

        func callAsFunction(_ master: Float) -> Float { display(master, sdr: sdr(master)) }
    }

    /// Composites matched `hdrLinear` and `sdrLinear` Display P3 RGBA buffers into either:
    /// - Extended-linear half-float RGBA (`rgba16FloatExtendedLinearP3`, 8 bytes/px) when `extended == true`, or
    /// - Dithered sRGB 8-bit Display P3 RGBA (`rgba8DisplayP3`, 4 bytes/px) when `extended == false`.
    static func composite(
        hdrLinear: [Float],
        sdrLinear: [Float]?,
        width: Int,
        height: Int,
        targetHeadroomStops: Float,
        displayHeadroomStops: Float,
        sdrRollOff: Float,
        sdrTrimEV: Float,
        inspect: HostHdrInspect,
        extended: Bool,
        hdrActive: Bool
    ) -> [UInt8] {
        let count = width * height
        guard count > 0, hdrLinear.count >= count * 4 else { return [] }
        let tgtStops = max(targetHeadroomStops, 0.25)
        let dispStops = max(displayHeadroomStops, 0)
        let dispLin = exp2(dispStops)
        let tgtLin = exp2(tgtStops)
        let tone = Tone(targetHeadroomStops: targetHeadroomStops, displayHeadroomStops: displayHeadroomStops,
                        sdrRollOff: sdrRollOff, sdrTrimEV: sdrTrimEV, hdr: hdrActive && !inspect.previewSDR)
        let shadowEps: Float = 0.0005

        var out = [UInt8](repeating: 0, count: count * (extended ? 8 : 4))
        hdrLinear.withUnsafeBufferPointer { hSrc in
            out.withUnsafeMutableBytes { dstRaw in
                let halves = dstRaw.baseAddress!.assumingMemoryBound(to: UInt16.self)
                let bytes = dstRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                DispatchQueue.concurrentPerform(iterations: height) { y in
                    for x in 0..<width {
                        let idx = y * width + x
                        let i = idx * 4
                        let hr = max(hSrc[i].isFinite ? hSrc[i] : 0, 0)
                        let hg = max(hSrc[i + 1].isFinite ? hSrc[i + 1] : 0, 0)
                        let hb = max(hSrc[i + 2].isFinite ? hSrc[i + 2] : 0, 0)

                        let sRgb: SIMD3<Float>
                        if let sBuf = sdrLinear, sBuf.count >= (idx + 1) * 4 {
                            sRgb = SIMD3<Float>(tone.sdr(max(sBuf[i].isFinite ? sBuf[i] : 0, 0)),
                                                tone.sdr(max(sBuf[i + 1].isFinite ? sBuf[i + 1] : 0, 0)),
                                                tone.sdr(max(sBuf[i + 2].isFinite ? sBuf[i + 2] : 0, 0)))
                        } else {
                            sRgb = SIMD3<Float>(tone.sdr(hr), tone.sdr(hg), tone.sdr(hb))
                        }

                        var displayRgb = SIMD3<Float>(tone.display(hr, sdr: sRgb.x), tone.display(hg, sdr: sRgb.y),
                                                      tone.display(hb, sdr: sRgb.z))

                        // Lightroom-style HDR Zone False-Color Overlay (measured on true HDR master)
                        let maxH = max(hr, max(hg, hb))
                        if inspect.hdrZoneOverlay && hdrActive && !inspect.previewSDR && maxH > 1.002 {
                            let stops = log2(maxH)
                            var zoneColor: SIMD3<Float>
                            if stops < 1.0 {
                                zoneColor = SIMD3(0.05, 0.72, 0.92)       // +0..+1 EV cyan
                            } else if stops < 2.0 {
                                zoneColor = SIMD3(0.16, 0.80, 0.34)       // +1..+2 EV green
                            } else if stops < 3.0 {
                                zoneColor = SIMD3(0.95, 0.72, 0.08)       // +2..+3 EV amber
                            } else if stops < 4.0 {
                                zoneColor = SIMD3(0.96, 0.28, 0.14)       // +3..+4 EV orange-red
                            } else {
                                zoneColor = SIMD3(0.92, 0.14, 0.76)       // >+4 EV magenta
                            }
                            if stops > dispStops + 0.03 {
                                let stripe = ((x + y) % 8) < 3
                                zoneColor = stripe ? SIMD3(0.98, 0.98, 0.98) : zoneColor * 0.45
                            }
                            displayRgb = zoneColor
                        } else {
                            // Lightroom-style Shadow (blue) & Highlight (red) Clipping Overlays
                            let minC = min(displayRgb.x, min(displayRgb.y, displayRgb.z))
                            let clipCeiling = (hdrActive && !inspect.previewSDR)
                                ? min(tgtLin, max(dispLin, 1.0)) * 0.995
                                : 0.996
                            let maxC = (hdrActive && !inspect.previewSDR) ? maxH : max(displayRgb.x, max(displayRgb.y, displayRgb.z))
                            if inspect.shadowClipOverlay && minC <= shadowEps {
                                displayRgb = SIMD3(0.12, 0.42, 0.98)
                            } else if inspect.highlightClipOverlay && maxC >= clipCeiling {
                                displayRgb = SIMD3(0.96, 0.14, 0.14)
                            }
                        }

                        if extended {
                            halves[i] = HostPresentation.half(displayRgb.x)
                            halves[i + 1] = HostPresentation.half(displayRgb.y)
                            halves[i + 2] = HostPresentation.half(displayRgb.z)
                            halves[i + 3] = 0x3C00
                        } else {
                            bytes[i] = UInt8(clamp(ColorScience.linearToSrgb(min(displayRgb.x, 1)) * 255 + 0.5, 0, 255))
                            bytes[i + 1] = UInt8(clamp(ColorScience.linearToSrgb(min(displayRgb.y, 1)) * 255 + 0.5, 0, 255))
                            bytes[i + 2] = UInt8(clamp(ColorScience.linearToSrgb(min(displayRgb.z, 1)) * 255 + 0.5, 0, 255))
                            bytes[i + 3] = 255
                        }
                    }
                }
            }
        }
        return out
    }
}
