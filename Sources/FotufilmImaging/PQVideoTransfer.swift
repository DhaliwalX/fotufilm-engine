import Foundation

#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// ITU-R BT.2100 ST 2084 (PQ / HDR10) video transfer from display-linear Display P3 (`1.0` = 203 nits
/// BT.2408 diffuse white) into BT.2020 NCL R'G'B' and 4:2:0 Y'CbCr.
public enum PQTransfer {
    /// Rec.2020 luminance coefficients (ITU-R BT.2020 / BT.2100 NCL).
    private static let kr: Float = 0.2627
    private static let kg: Float = 0.6780
    private static let kb: Float = 0.0593

    /// One display-linear Display P3 pixel (`1.0` = 203 nits) to ST 2084 PQ BT.2020 RGB `[0, 1]`.
    @inline(__always)
    public static func encodeRGB(r: Float, g: Float, b: Float)
        -> (r: Float, g: Float, b: Float) {
        let m = HLGTransfer.displayP3ToRec2020
        let rr = max(m[0] * r + m[1] * g + m[2] * b, 0)
        let gg = max(m[3] * r + m[4] * g + m[5] * b, 0)
        let bb = max(m[6] * r + m[7] * g + m[8] * b, 0)
        return (
            r: FilmOutputConversion.encodePQChannel(rr),
            g: FilmOutputConversion.encodePQChannel(gg),
            b: FilmOutputConversion.encodePQChannel(bb)
        )
    }

    /// One display-linear Display P3 pixel to BT.2100 PQ Y'CbCr (luma `0...1`, chroma `-0.5...0.5`).
    @inline(__always)
    public static func encode(r: Float, g: Float, b: Float)
        -> (y: Float, u: Float, v: Float) {
        let s = encodeRGB(r: r, g: g, b: b)
        let y = kr * s.r + kg * s.g + kb * s.b
        return (
            y: y,
            u: (s.b - y) / 1.8814,
            v: (s.r - y) / 1.4746
        )
    }

    /// Four display-linear Display P3 pixels reduced to one 4:2:0 PQ chroma sample.
    @inline(__always)
    public static func encode420(
        topLeft: SIMD3<Float>, topRight: SIMD3<Float>,
        bottomLeft: SIMD3<Float>, bottomRight: SIMD3<Float>
    ) -> (luma: SIMD4<Float>, u: Float, v: Float) {
        let a = encode(r: topLeft.x, g: topLeft.y, b: topLeft.z)
        let b = encode(r: topRight.x, g: topRight.y, b: topRight.z)
        let c = encode(r: bottomLeft.x, g: bottomLeft.y, b: bottomLeft.z)
        let d = encode(r: bottomRight.x, g: bottomRight.y, b: bottomRight.z)
        return (
            luma: SIMD4(a.y, b.y, c.y, d.y),
            u: (a.u + b.u + c.u + d.u) * 0.25,
            v: (a.v + b.v + c.v + d.v) * 0.25
        )
    }

    /// Decodes one 10-bit video-range PQ BT.2020 Y'CbCr sample back to display-linear Rec.2020 (`1.0` = 203 nits).
    public static func decode(luma: Float, cb: Float, cr: Float) -> (Float, Float, Float) {
        let y = (luma - 64) / 876
        let u = (cb - 512) / 896
        let v = (cr - 512) / 896
        let r = min(max(y + 1.4746 * v, 0), 1)
        let g = min(max(y - 0.164553 * u - 0.571353 * v, 0), 1)
        let b = min(max(y + 1.8814 * u, 0), 1)
        return (
            FilmOutputConversion.decodePQChannel(r),
            FilmOutputConversion.decodePQChannel(g),
            FilmOutputConversion.decodePQChannel(b)
        )
    }
}
