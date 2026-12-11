import Foundation

/// Where a scanned negative's picture area lies on a print of its frame.
///
/// The area and a crop are each four corners of the same oriented frame — top left, top right,
/// bottom right, bottom left, as unit points from its top left (`WebNativeEdit.Negative.area`,
/// a four-corner crop). A print shows what the crop frames, so the area's corners on the print
/// are those points carried through the projection that takes the crop's corners to the
/// print's. A meter that has only the print reads the picture inside them
/// (`PrintTiming.regionLuminances(rgba:width:height:within:)`).
public enum PictureAreaFraming {
    /// `points` of a frame as unit points of the picture `crop` frames out of it, from its top
    /// left. Nil where the crop is no quadrilateral to project through.
    public static func framed(_ points: [SIMD2<Double>],
                              by crop: [SIMD2<Double>]) -> [SIMD2<Double>]? {
        guard crop.count == 4, (points + crop).allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            return nil
        }
        // The projection of the unit square onto the crop (Heckbert), then its inverse.
        let (p0, p1, p2, p3) = (crop[0], crop[1], crop[2], crop[3])
        let d1 = p1 - p2, d2 = p3 - p2, s = p0 - p1 + p2 - p3
        let det = d1.x * d2.y - d1.y * d2.x
        guard abs(det) > 1e-12 else { return nil }
        let g = (s.x * d2.y - s.y * d2.x) / det
        let h = (d1.x * s.y - d1.y * s.x) / det
        let a = p1.x - p0.x + g * p1.x, b = p3.x - p0.x + h * p3.x, c = p0.x
        let d = p1.y - p0.y + g * p1.y, e = p3.y - p0.y + h * p3.y, f = p0.y
        let inverse = (
            e - f * h, c * h - b, b * f - c * e,
            f * g - d, a - c * g, c * d - a * f,
            d * h - e * g, b * g - a * h, a * e - b * d)
        var framed: [SIMD2<Double>] = []
        for point in points {
            let w = inverse.6 * point.x + inverse.7 * point.y + inverse.8
            guard abs(w) > 1e-12 else { return nil }
            framed.append(SIMD2((inverse.0 * point.x + inverse.1 * point.y + inverse.2) / w,
                                (inverse.3 * point.x + inverse.4 * point.y + inverse.5) / w))
        }
        return framed
    }

    /// Whether a unit `point` lies inside the quadrilateral `corners`, which turn the same way
    /// round as a four-corner crop's do; its edges count as inside.
    public static func contains(_ corners: [SIMD2<Double>], _ point: SIMD2<Double>) -> Bool {
        guard corners.count == 4 else { return false }
        var sign = 0.0
        for i in 0..<4 {
            let a = corners[i], b = corners[(i + 1) % 4]
            let turn = (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x)
            if abs(turn) < 1e-12 { continue }
            if sign == 0 { sign = turn } else if (turn > 0) != (sign > 0) { return false }
        }
        return true
    }
}
