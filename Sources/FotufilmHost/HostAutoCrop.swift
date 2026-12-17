import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(Vision)
import Vision
#endif
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

/// State-of-the-art automatic crop, image-area isolation, and perspective correction for the
/// `autoCrop` host RPC.
///
/// Pipeline by source type:
/// 1. **Scanned negatives**: combines `NegativeFrameBoundary` (holder, bare backlight, and rebate
///    detection) with `NegativeFrameDetection.imageArea` (optical-density image area) and
///    sub-pixel 4-edge RANSAC + Huber-IRLS projective line fitting to crop tightly to the exposed
///    image area with full 4-corner keystone rectification.
/// 2. **Bordered / skewed scans & prints**: runs Apple Vision `VNDetectRectanglesRequest` (guarded
///    by exterior-vs-interior surround uniformity) + uniform border/letterbox detection, then
///    refines all 4 sides with sub-pixel RANSAC + Huber-IRLS line intersection for projective
///    unwarping (`cropShape = "corners"` when tilted/keystoned, `"rectangle"` when straight).
/// 3. **Full-bleed photographs (no outer border)**: runs Apple Vision `VNDetectHorizonRequest`
///    combined with a Sobel/RANSAC vanishing-line vertical & horizontal keystone solver calibrated
///    directly against `PerspectiveProjection` to return `straighten`, `perspectiveV`, and
///    `perspectiveH` (with automatic edge-fill cropping in `SceneGeometry`).
enum HostAutoCrop {
    struct Detection: Equatable {
        let detected: Bool
        let alreadyCropped: Bool
        let crop: [[Double]]
        let cropShape: String
        let angleDegrees: Double
        let straighten: Double
        let perspectiveV: Double
        let perspectiveH: Double
        let source: String

        static let fullCrop: [[Double]] = [[0, 0], [1, 0], [1, 1], [0, 1]]

        static func none(source: String = "none") -> Detection {
            Detection(
                detected: false,
                alreadyCropped: true,
                crop: fullCrop,
                cropShape: "rectangle",
                angleDegrees: 0,
                straighten: 0,
                perspectiveV: 0,
                perspectiveH: 0,
                source: source
            )
        }

        var json: [String: Any] {
            [
                "detected": detected,
                "alreadyCropped": alreadyCropped,
                "crop": crop,
                "cropShape": cropShape,
                "angleDegrees": angleDegrees,
                "straighten": straighten,
                "perspectiveV": perspectiveV,
                "perspectiveH": perspectiveH,
                "source": source,
            ]
        }
    }

    // MARK: - Math & Quad Helpers

    private static func round5(_ value: Double) -> Double {
        let clamped = min(max(value, 0.0), 1.0)
        return (clamped * 100_000.0).rounded() / 100_000.0
    }

    private static func round1(_ value: Double) -> Double {
        (value * 10.0).rounded() / 10.0
    }

    private static func rectangle(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> [[Double]] {
        let l = round5(x0), t = round5(y0), r = round5(x1), b = round5(y1)
        return [[l, t], [r, t], [r, b], [l, b]]
    }

    private static func quadArea(_ q: [SIMD2<Double>]) -> Double {
        guard q.count == 4 else { return 0 }
        var sum = 0.0
        for i in 0..<4 {
            let a = q[i], b = q[(i + 1) % 4]
            sum += a.x * b.y - b.x * a.y
        }
        return abs(sum) * 0.5
    }

    private static func isConvexInsideUnit(_ q: [SIMD2<Double>]) -> Bool {
        guard q.count == 4 else { return false }
        for p in q {
            if !p.x.isFinite || !p.y.isFinite || p.x < -1e-4 || p.x > 1 + 1e-4 || p.y < -1e-4 || p.y > 1 + 1e-4 {
                return false
            }
        }
        for i in 0..<4 {
            let a = q[i], b = q[(i + 1) % 4], c = q[(i + 2) % 4]
            let cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
            if cross <= 1e-4 { return false }
        }
        return true
    }

    private static func clampUnit(_ q: [SIMD2<Double>]) -> [SIMD2<Double>] {
        q.map { SIMD2(min(max($0.x, 0), 1), min(max($0.y, 0), 1)) }
    }

    /// Orders 4 arbitrary quad corners into clockwise `[TL, TR, BR, BL]` in top-left origin space.
    private static func orderClockwise(_ pts: [SIMD2<Double>]) -> [SIMD2<Double>] {
        guard pts.count == 4 else { return pts }
        let cx = pts.reduce(0.0) { $0 + $1.x } / 4.0
        let cy = pts.reduce(0.0) { $0 + $1.y } / 4.0
        let sorted = pts.sorted {
            atan2($0.y - cy, $0.x - cx) < atan2($1.y - cy, $1.x - cx)
        }
        // Start from the corner with smallest x + y (top-left).
        let tlIdx = sorted.indices.min { (sorted[$0].x + sorted[$0].y) < (sorted[$1].x + sorted[$1].y) } ?? 0
        return (0..<4).map { sorted[(tlIdx + $0) % 4] }
    }

    /// Classifies a validated `[TL, TR, BR, BL]` quad as `"rectangle"` (when axis-aligned) or
    /// `"corners"` (when tilted or trapezoidally keystoned), applying a clean inward safety feather.
    private static func packageQuad(
        _ rawQuad: [SIMD2<Double>],
        inwardInset: Double,
        source: String,
        hintAngle: Double? = nil
    ) -> Detection {
        var q = clampUnit(orderClockwise(rawQuad))
        if inwardInset > 0 {
            q = insetQuad(q, by: inwardInset)
        }
        guard isConvexInsideUnit(q), quadArea(q) >= 0.16 else {
            return .none(source: source)
        }
        let topAngle = atan2(q[1].y - q[0].y, q[1].x - q[0].x) * 180.0 / .pi
        let bottomAngle = atan2(q[2].y - q[3].y, q[2].x - q[3].x) * 180.0 / .pi
        let leftAngle = (atan2(q[3].y - q[0].y, q[3].x - q[0].x) * 180.0 / .pi) - 90.0
        let rightAngle = (atan2(q[2].y - q[1].y, q[2].x - q[1].x) * 180.0 / .pi) - 90.0
        let meanAngle = hintAngle ?? ((topAngle + bottomAngle + leftAngle + rightAngle) * 0.25)
        let keystoneSpread = max(abs(topAngle - bottomAngle), abs(leftAngle - rightAngle))
        let skew = max(
            max(abs(q[0].x - q[3].x), abs(q[1].x - q[2].x)),
            max(abs(q[0].y - q[1].y), abs(q[3].y - q[2].y))
        )
        let isAxisAligned = abs(meanAngle) < 0.22 && keystoneSpread < 0.25 && skew < 0.003
        if isAxisAligned {
            let x0 = max(q[0].x, q[3].x)
            let x1 = min(q[1].x, q[2].x)
            let y0 = max(q[0].y, q[1].y)
            let y1 = min(q[2].y, q[3].y)
            let trimmed = x0 > 0.004 || y0 > 0.004 || x1 < 0.996 || y1 < 0.996
            guard trimmed, (x1 - x0) >= 0.20, (y1 - y0) >= 0.20 else {
                return .none(source: source)
            }
            return Detection(
                detected: true,
                alreadyCropped: false,
                crop: rectangle(x0, y0, x1, y1),
                cropShape: "rectangle",
                angleDegrees: 0,
                straighten: 0,
                perspectiveV: 0,
                perspectiveH: 0,
                source: source
            )
        }
        let minMargin = min(
            min(min(q[0].x, q[3].x), 1 - max(q[1].x, q[2].x)),
            min(min(q[0].y, q[1].y), 1 - max(q[2].y, q[3].y))
        )
        let maxMargin = max(
            max(max(q[0].x, q[3].x), 1 - min(q[1].x, q[2].x)),
            max(max(q[0].y, q[1].y), 1 - min(q[2].y, q[3].y))
        )
        guard maxMargin > 0.004 || abs(meanAngle) >= 0.22 || keystoneSpread >= 0.25 else {
            return .none(source: source)
        }
        _ = minMargin
        return Detection(
            detected: true,
            alreadyCropped: false,
            crop: q.map { [round5($0.x), round5($0.y)] },
            cropShape: "corners",
            angleDegrees: (meanAngle * 100.0).rounded() / 100.0,
            straighten: 0,
            perspectiveV: 0,
            perspectiveH: 0,
            source: source
        )
    }

    /// Moves each edge of a clockwise quad inward along its edge normal by `fraction` of the
    /// opposing span so anti-aliased bevels and border fringes stay outside the crop.
    private static func insetQuad(_ q: [SIMD2<Double>], by fraction: Double) -> [SIMD2<Double>] {
        guard q.count == 4 else { return q }
        let cx = (q[0].x + q[1].x + q[2].x + q[3].x) * 0.25
        let cy = (q[0].y + q[1].y + q[2].y + q[3].y) * 0.25
        var lines: [(a: Double, b: Double, c: Double)] = []
        for i in 0..<4 {
            let p0 = q[i], p1 = q[(i + 1) % 4]
            let dx = p1.x - p0.x, dy = p1.y - p0.y
            let len = hypot(dx, dy)
            guard len > 1e-6 else { return q }
            // Candidate normal pointing inward toward centroid.
            var nx = -dy / len, ny = dx / len
            if (cx - p0.x) * nx + (cy - p0.y) * ny < 0 {
                nx = -nx; ny = -ny
            }
            // Only inset edges that aren't pinned flush to the outer image boundary.
            let midX = (p0.x + p1.x) * 0.5, midY = (p0.y + p1.y) * 0.5
            let pinned = midX < 0.002 || midX > 0.998 || midY < 0.002 || midY > 0.998
            let shift = pinned ? 0.0 : fraction
            let c = -(nx * p0.x + ny * p0.y) - shift
            lines.append((nx, ny, c))
        }
        var out: [SIMD2<Double>] = []
        for i in 0..<4 {
            let l1 = lines[(i + 3) % 4]
            let l2 = lines[i]
            guard let pt = intersectLines(l1, l2) else { return q }
            out.append(pt)
        }
        let clamped = clampUnit(out)
        return isConvexInsideUnit(clamped) ? clamped : q
    }

    private static func intersectLines(
        _ l1: (a: Double, b: Double, c: Double),
        _ l2: (a: Double, b: Double, c: Double)
    ) -> SIMD2<Double>? {
        let det = l1.a * l2.b - l2.a * l1.b
        guard abs(det) > 1e-8 else { return nil }
        let x = (l1.b * l2.c - l2.b * l1.c) / det
        let y = (l2.a * l1.c - l1.a * l2.c) / det
        guard x.isFinite, y.isFinite else { return nil }
        return SIMD2(x, y)
    }

    // MARK: - Sub-Pixel 4-Edge RANSAC + Huber-IRLS Quad Refinement

    /// Refines a candidate 4-corner quad against a scalar image field (optical density for
    /// negatives, perceptual luminance for standard scans) by fitting 4 independent straight edges
    /// via RANSAC + Huber-weighted IRLS and intersecting them into a true projective quad.
    static func refineQuadWithEdgeLines(
        initial: [SIMD2<Double>],
        field: [Float],
        width: Int,
        height: Int,
        searchFraction: Double = 0.025,
        requiredSideSigns: [Double?]? = nil
    ) -> [SIMD2<Double>]? {
        guard initial.count == 4, width >= 48, height >= 48, field.count >= width * height else {
            return nil
        }
        let w = Double(width), h = Double(height)
        let qPx = initial.map { SIMD2($0.x * w, $0.y * h) }
        let cx = (qPx[0].x + qPx[1].x + qPx[2].x + qPx[3].x) * 0.25
        let cy = (qPx[0].y + qPx[1].y + qPx[2].y + qPx[3].y) * 0.25
        let band = max(5, min(18, Int((Double(min(width, height)) * searchFraction).rounded())))

        @inline(__always)
        func sample(_ x: Double, _ y: Double) -> Double {
            let sx = min(max(x, 0), w - 1.001)
            let sy = min(max(y, 0), h - 1.001)
            let ix = Int(sx), iy = Int(sy)
            let fx = sx - Double(ix), fy = sy - Double(iy)
            let nx = min(ix + 1, width - 1), ny = min(iy + 1, height - 1)
            let a = Double(field[iy * width + ix])
            let b = Double(field[iy * width + nx])
            let c = Double(field[ny * width + ix])
            let d = Double(field[ny * width + nx])
            return (a + (b - a) * fx) * (1 - fy) + (c + (d - c) * fx) * fy
        }

        func lineFromPoints(_ p0: SIMD2<Double>, _ p1: SIMD2<Double>) -> (a: Double, b: Double, c: Double)? {
            let dx = p1.x - p0.x, dy = p1.y - p0.y
            let len = hypot(dx, dy)
            guard len > 1e-6 else { return nil }
            let a = -dy / len, b = dx / len
            return (a, b, -(a * p0.x + b * p0.y))
        }

        /// Huber-IRLS total least-squares line fit on 2D points.
        func fitLineIRLS(_ pts: [SIMD2<Double>], initial line: (a: Double, b: Double, c: Double)) -> (a: Double, b: Double, c: Double) {
            guard pts.count >= 3 else { return line }
            var cur = line
            let delta = 1.25
            for _ in 0..<3 {
                var sw = 0.0, mx = 0.0, my = 0.0
                var weights = [Double](repeating: 1, count: pts.count)
                for (i, p) in pts.enumerated() {
                    let r = abs(cur.a * p.x + cur.b * p.y + cur.c)
                    let weight = r <= delta ? 1.0 : delta / r
                    weights[i] = weight
                    sw += weight
                    mx += weight * p.x
                    my += weight * p.y
                }
                guard sw > 1e-6 else { break }
                mx /= sw; my /= sw
                var sxx = 0.0, sxy = 0.0, syy = 0.0
                for (i, p) in pts.enumerated() {
                    let dx = p.x - mx, dy = p.y - my, wt = weights[i]
                    sxx += wt * dx * dx
                    sxy += wt * dx * dy
                    syy += wt * dy * dy
                }
                // Eigenvector of smallest eigenvalue of 2×2 covariance matrix gives line normal.
                let theta = 0.5 * atan2(2 * sxy, sxx - syy)
                let nx = -sin(theta), ny = cos(theta)
                cur = (nx, ny, -(nx * mx + ny * my))
            }
            return cur
        }

        var fittedLines: [(a: Double, b: Double, c: Double)] = []
        var strongSides = 0

        for i in 0..<4 {
            let p0 = qPx[i], p1 = qPx[(i + 1) % 4]
            guard let fallbackLine = lineFromPoints(p0, p1) else { return nil }
            let midX = (p0.x + p1.x) * 0.5, midY = (p0.y + p1.y) * 0.5
            // Don't move sides flush against the frame boundary.
            if midX < 2.0 || midX > w - 2.0 || midY < 2.0 || midY > h - 2.0 {
                fittedLines.append(fallbackLine)
                continue
            }
            let edgeLen = hypot(p1.x - p0.x, p1.y - p0.y)
            guard edgeLen >= 16 else {
                fittedLines.append(fallbackLine)
                continue
            }
            var nx = -(p1.y - p0.y) / edgeLen, ny = (p1.x - p0.x) / edgeLen
            if (cx - p0.x) * nx + (cy - p0.y) * ny < 0 {
                nx = -nx; ny = -ny
            }

            let stations = 48
            var candidates: [(pt: SIMD2<Double>, sign: Double, strength: Double, u: Double)] = []
            candidates.reserveCapacity(stations)
            var profile = [Double](repeating: 0, count: band * 2 + 3)
            var grads = [Double](repeating: 0, count: band * 2 + 1)

            let requiredSign = (requiredSideSigns != nil && i < requiredSideSigns!.count)
                ? requiredSideSigns![i] : nil
            for s in 0..<stations {
                let u = 0.10 + 0.80 * Double(s) / Double(stations - 1)
                let bx = p0.x + (p1.x - p0.x) * u
                let by = p0.y + (p1.y - p0.y) * u
                for k in 0..<profile.count {
                    let d = Double(k - band - 1)
                    profile[k] = sample(bx + nx * d, by + ny * d)
                }
                var bestIdx = -1
                var bestAbs = 0.0
                for k in 0..<grads.count {
                    let g = (profile[k + 2] - profile[k]) * 0.5
                    grads[k] = g
                    if let req = requiredSign, g * req <= 0 { continue }
                    // Slight center bias so a weak interior detail doesn't beat the real border.
                    let distPenalty = 1.0 - 0.18 * abs(Double(k - band)) / Double(band)
                    let score = abs(g) * distPenalty
                    if score > bestAbs {
                        bestAbs = score
                        bestIdx = k
                    }
                }
                guard bestIdx >= 0, abs(grads[bestIdx]) >= 0.032 else { continue }
                var sub = Double(bestIdx - band)
                if bestIdx > 0 && bestIdx + 1 < grads.count {
                    let gm = abs(grads[bestIdx - 1])
                    let g0 = abs(grads[bestIdx])
                    let gp = abs(grads[bestIdx + 1])
                    let denom = gm - 2 * g0 + gp
                    if abs(denom) > 1e-6 {
                        sub += max(-0.5, min(0.5, 0.5 * (gm - gp) / denom))
                    }
                }
                candidates.append((
                    pt: SIMD2(bx + nx * sub, by + ny * sub),
                    sign: grads[bestIdx] >= 0 ? 1.0 : -1.0,
                    strength: abs(grads[bestIdx]),
                    u: u
                ))
            }

            // Enforce dominant edge polarity (all border-to-picture transitions along one side share sign).
            let posWeight = candidates.filter { $0.sign > 0 }.reduce(0.0) { $0 + $1.strength }
            let negWeight = candidates.filter { $0.sign < 0 }.reduce(0.0) { $0 + $1.strength }
            let domSign = posWeight >= negWeight ? 1.0 : -1.0
            let filtered = candidates.filter { $0.sign == domSign }
            guard filtered.count >= 14 else {
                fittedLines.append(fallbackLine)
                continue
            }

            // Deterministic wide-baseline RANSAC over spaced station pairs.
            var bestLine = fallbackLine
            var bestInliers: [SIMD2<Double>] = []
            let inlierEps = 1.65
            let step = max(1, filtered.count / 12)
            for a in stride(from: 0, to: filtered.count, by: step) {
                for b in stride(from: a + 1, to: filtered.count, by: step) {
                    guard abs(filtered[b].u - filtered[a].u) >= 0.25 else { continue }
                    guard let model = lineFromPoints(filtered[a].pt, filtered[b].pt) else { continue }
                    // Reject wildly rotated candidate lines (> 10° off initial edge).
                    let dot = abs(model.a * fallbackLine.a + model.b * fallbackLine.b)
                    guard dot >= cos(10.0 * .pi / 180.0) else { continue }
                    var inliers: [SIMD2<Double>] = []
                    for c in filtered {
                        if abs(model.a * c.pt.x + model.b * c.pt.y + model.c) <= inlierEps {
                            inliers.append(c.pt)
                        }
                    }
                    if inliers.count > bestInliers.count {
                        bestInliers = inliers
                        bestLine = model
                    }
                }
            }

            if bestInliers.count >= max(12, Int(Double(stations) * 0.35)) {
                fittedLines.append(fitLineIRLS(bestInliers, initial: bestLine))
                strongSides += 1
            } else {
                fittedLines.append(fallbackLine)
            }
        }

        guard strongSides >= 3 else { return nil }
        var refinedNorm: [SIMD2<Double>] = []
        for i in 0..<4 {
            let l1 = fittedLines[(i + 3) % 4]
            let l2 = fittedLines[i]
            guard let pt = intersectLines(l1, l2) else { return nil }
            let norm = SIMD2(pt.x / w, pt.y / h)
            // Keep each refined corner close to the initial candidate to prevent interior hijacks.
            if hypot(norm.x - initial[i].x, norm.y - initial[i].y) > 0.06 {
                return nil
            }
            refinedNorm.append(norm)
        }
        let ordered = clampUnit(orderClockwise(refinedNorm))
        guard isConvexInsideUnit(ordered), quadArea(ordered) >= 0.20 else { return nil }
        return ordered
    }

    // MARK: - Scanned Negative Image-Area + Perspective Detection

    #if canImport(FotufilmCore)
    static func fromNegativeBoundary(_ boundary: NegativeFrameBoundary.Result) -> Detection {
        if boundary.alreadyCropped {
            return .none(source: "negativeBoundary")
        }
        let pts = boundary.pictureQuad.points.map { SIMD2(Double($0.x), Double($0.y)) }
        return packageQuad(pts, inwardInset: 0.0, source: "negativeBoundary",
                           hintAngle: Double(boundary.angleDegrees))
    }

    /// SOTA negative scan auto-crop: combines `NegativeFrameBoundary`, optical-density image-area
    /// isolation (`NegativeFrameDetection.imageArea`), and 4-edge sub-pixel RANSAC projective line
    /// fitting on the high-resolution working scan preview.
    static func detectNegative(
        boundary: NegativeFrameBoundary.Result,
        rgba: [Float],
        width: Int,
        height: Int
    ) -> Detection {
        let base = boundary.estimatedBase ?? SIMD3<Float>(0.5, 0.35, 0.25)
        let baseLuma = max(1e-4, 0.2627 * base.x + 0.6780 * base.y + 0.0593 * base.z)

        // Build normalized optical-density field so holder, rebate, and exposed picture gate have
        // crisp step contrast on all 4 edges.
        var densityField = [Float](repeating: 0, count: width * height)
        if width >= 48, height >= 48, rgba.count >= width * height * 4 {
            rgba.withUnsafeBufferPointer { src in
                for i in 0..<(width * height) {
                    let o = i * 4
                    let luma = max(1e-5, 0.2627 * src[o] + 0.6780 * src[o + 1] + 0.0593 * src[o + 2])
                    let d = max(0, min(3.0, -log10f(luma / baseLuma)))
                    densityField[i] = d / 3.0
                }
            }
        }

        // Start from `NegativeFrameBoundary.pictureQuad`; if `alreadyCropped` or if optical density
        // reveals a tighter exposed image gate inside `filmQuad`, adopt the tighter valid area.
        var candidate: [SIMD2<Double>]? = boundary.alreadyCropped
            ? nil
            : boundary.pictureQuad.points.map { SIMD2(Double($0.x), Double($0.y)) }

        #if canImport(FotufilmImaging)
        if width >= 48, height >= 48, rgba.count >= width * height * 4 {
            var r = [Float](repeating: 0, count: width * height)
            var g = [Float](repeating: 0, count: width * height)
            var b = [Float](repeating: 0, count: width * height)
            rgba.withUnsafeBufferPointer { src in
                for i in 0..<(width * height) {
                    let o = i * 4
                    r[i] = src[o]; g[i] = src[o + 1]; b[i] = src[o + 2]
                }
            }
            let buf = ImageBuffer(width: width, height: height, planes: [r, g, b])
            // Only consult legacy optical-density `imageArea` when `NegativeFrameBoundary` found no
            // surround/rebate at all (`alreadyCropped`), avoiding false trimming of dark night skies.
            if candidate == nil, let area = NegativeFrameDetection.imageArea(of: buf, border: base) {
                let dQuad = [
                    SIMD2(Double(area.minX), Double(area.minY)),
                    SIMD2(Double(area.maxX), Double(area.minY)),
                    SIMD2(Double(area.maxX), Double(area.maxY)),
                    SIMD2(Double(area.minX), Double(area.maxY)),
                ]
                let dArea = quadArea(dQuad)
                if dArea >= 0.45, dArea <= 0.96 {
                    candidate = dQuad
                }
            }
        }
        #endif

        guard let initial = candidate else {
            return .none(source: "negativeBoundary")
        }

        // Per-side inward density gradient polarity (`top, right, bottom, left`):
        // - Rebate -> picture gate: density rises inward (`+1`), preventing outward jump to dark holder.
        // - Dark holder -> picture gate (no rebate): density drops inward (`-1`).
        let sideSigns: [Double?] = [
            boundary.rebateTrim.top > 0 ? 1.0 : (boundary.hasDarkHolder ? -1.0 : nil),
            boundary.rebateTrim.right > 0 ? 1.0 : (boundary.hasDarkHolder ? -1.0 : nil),
            boundary.rebateTrim.bottom > 0 ? 1.0 : (boundary.hasDarkHolder ? -1.0 : nil),
            boundary.rebateTrim.left > 0 ? 1.0 : (boundary.hasDarkHolder ? -1.0 : nil),
        ]

        // Sub-pixel 4-edge RANSAC + Huber-IRLS projective refinement on the optical-density field.
        if let refined = refineQuadWithEdgeLines(
            initial: initial,
            field: densityField,
            width: width,
            height: height,
            searchFraction: 0.020,
            requiredSideSigns: sideSigns
        ) {
            return packageQuad(refined, inwardInset: 0.0035, source: "negativePerspectiveQuad")
        }
        return packageQuad(initial, inwardInset: 0.0025, source: "negativeBoundary",
                           hintAngle: Double(boundary.angleDegrees))
    }
    #endif

    // MARK: - Standard Photo: Vision Quad, Border Detection & Scene Perspective

    /// Unified SOTA detector for non-negative images (flatbed scans, photographed prints, bordered
    /// frames, letterboxed stills, and full-bleed photos needing horizon/keystone correction).
    static func detectStandardPhoto(rgba: [Float], width: Int, height: Int) -> Detection {
        guard width >= 32, height >= 32, rgba.count >= width * height * 4 else {
            return .none()
        }
        let (pr, pg, pb, luma) = perceptualChannels(rgba: rgba, width: width, height: height)

        // Tier 1: Apple Vision projective rectangle detection (catches skewed scans, prints on
        // tables/light-pads, and keystoned frames) + sub-pixel 4-edge RANSAC refinement.
        #if canImport(Vision) && canImport(CoreGraphics)
        if let cgImage = makeDisplayCGImage(pr: pr, pg: pg, pb: pb, width: width, height: height),
           let visionDet = detectVisionRectangle(cgImage: cgImage, luma: luma, width: width, height: height) {
            return visionDet
        }
        #endif

        // Tier 2: High-precision uniform matte / letterbox / scanner border detection + sub-pixel
        // 4-edge RANSAC refinement (catches crisp letterboxes and slightly tilted uniform borders).
        let borderDet = detectPhotoBorder(rgba: rgba, width: width, height: height)
        if borderDet.detected {
            let pts = borderDet.crop.map { SIMD2($0[0], $0[1]) }
            if let refined = refineQuadWithEdgeLines(
                initial: pts,
                field: luma,
                width: width,
                height: height,
                searchFraction: 0.025
            ) {
                return packageQuad(refined, inwardInset: 0.003, source: "photoBorderQuad")
            }
            return borderDet
        }

        // Tier 3: Full-bleed scene auto-level + vanishing-line keystone perspective correction.
        #if canImport(Vision) && canImport(CoreGraphics)
        let cg = makeDisplayCGImage(pr: pr, pg: pg, pb: pb, width: width, height: height)
        let visionHorizon = cg.flatMap(detectVisionHorizonDegrees)
        #else
        let visionHorizon: Double? = nil
        #endif

        if let sceneDet = detectScenePerspective(
            luma: luma,
            width: width,
            height: height,
            visionHorizonDegrees: visionHorizon
        ) {
            return sceneDet
        }
        return .none()
    }

    private static func perceptualChannels(
        rgba: [Float],
        width: Int,
        height: Int
    ) -> (r: [Float], g: [Float], b: [Float], luma: [Float]) {
        let count = width * height
        var pr = [Float](repeating: 0, count: count)
        var pg = [Float](repeating: 0, count: count)
        var pb = [Float](repeating: 0, count: count)
        var luma = [Float](repeating: 0, count: count)
        let invGamma: Float = 1.0 / 2.2
        rgba.withUnsafeBufferPointer { src in
            for i in 0..<count {
                let o = i * 4
                let r = powf(min(max(src[o], 0), 1), invGamma)
                let g = powf(min(max(src[o + 1], 0), 1), invGamma)
                let b = powf(min(max(src[o + 2], 0), 1), invGamma)
                pr[i] = r; pg[i] = g; pb[i] = b
                luma[i] = 0.2627 * r + 0.6780 * g + 0.0593 * b
            }
        }
        return (pr, pg, pb, luma)
    }

    #if canImport(CoreGraphics)
    private static func makeDisplayCGImage(
        pr: [Float],
        pg: [Float],
        pb: [Float],
        width: Int,
        height: Int
    ) -> CGImage? {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            let o = i * 4
            bytes[o] = UInt8(min(max(pr[i] * 255.0, 0), 255))
            bytes[o + 1] = UInt8(min(max(pg[i] * 255.0, 0), 255))
            bytes[o + 2] = UInt8(min(max(pb[i] * 255.0, 0), 255))
            bytes[o + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
    #endif

    #if canImport(Vision) && canImport(CoreGraphics)
    private static func detectVisionRectangle(
        cgImage: CGImage,
        luma: [Float],
        width: Int,
        height: Int
    ) -> Detection? {
        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 4
        request.minimumAspectRatio = 0.25
        request.maximumAspectRatio = 1.0
        request.quadratureTolerance = 25.0
        request.minimumSize = 0.35
        request.minimumConfidence = 0.65
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observations = request.results, !observations.isEmpty else {
            return nil
        }

        // Evaluate candidates: pick the largest well-centered quad whose exterior looks like a
        // border / matte / scanner bed / holder rather than a busy interior scene.
        var bestQuad: [SIMD2<Double>]?
        var bestScore = 0.0

        for obs in observations {
            // Vision coordinates have bottom-left origin; flip Y to top-left origin.
            let q = orderClockwise([
                SIMD2(Double(obs.topLeft.x), 1.0 - Double(obs.topLeft.y)),
                SIMD2(Double(obs.topRight.x), 1.0 - Double(obs.topRight.y)),
                SIMD2(Double(obs.bottomRight.x), 1.0 - Double(obs.bottomRight.y)),
                SIMD2(Double(obs.bottomLeft.x), 1.0 - Double(obs.bottomLeft.y)),
            ])
            guard isConvexInsideUnit(q) else { continue }
            let area = quadArea(q)
            guard area >= 0.35, area <= 0.985 else { continue }
            let cx = (q[0].x + q[1].x + q[2].x + q[3].x) * 0.25
            let cy = (q[0].y + q[1].y + q[2].y + q[3].y) * 0.25
            guard abs(cx - 0.5) <= 0.16, abs(cy - 0.5) <= 0.16 else { continue }

            // Measure exterior vs interior luminance statistics on a coarse grid.
            var extSum = 0.0, extSq = 0.0, extN = 0
            var intSum = 0.0, intSq = 0.0, intN = 0
            let step = max(2, min(width, height) / 96)
            for y in stride(from: 2, to: height - 2, by: step) {
                let ny = Double(y) / Double(height)
                for x in stride(from: 2, to: width - 2, by: step) {
                    let nx = Double(x) / Double(width)
                    let v = Double(luma[y * width + x])
                    if pointInsideConvexQuad(SIMD2(nx, ny), q) {
                        intSum += v; intSq += v * v; intN += 1
                    } else {
                        extSum += v; extSq += v * v; extN += 1
                    }
                }
            }
            guard extN >= 20, intN >= 40 else { continue }
            let extMean = extSum / Double(extN)
            let extStd = sqrt(max(0, extSq / Double(extN) - extMean * extMean))
            let intMean = intSum / Double(intN)
            let intStd = sqrt(max(0, intSq / Double(intN) - intMean * intMean))

            let uniformSurround = extStd <= 0.13 && extStd <= max(0.05, intStd * 0.85)
            let darkOrBrightMatte = (extMean <= 0.20 || extMean >= 0.80) && extStd <= 0.17 && abs(extMean - intMean) >= 0.10
            guard uniformSurround || darkOrBrightMatte else { continue }

            let score = area * Double(obs.confidence) * (1.0 - min(0.5, extStd))
            if score > bestScore {
                bestScore = score
                bestQuad = q
            }
        }

        guard let quad = bestQuad else { return nil }
        let refined = refineQuadWithEdgeLines(
            initial: quad,
            field: luma,
            width: width,
            height: height,
            searchFraction: 0.026
        ) ?? quad
        let det = packageQuad(refined, inwardInset: 0.0035, source: "visionRectangle")
        return det.detected ? det : nil
    }

    /// Returns the straighten correction in Fotufilm's `straighten` degrees (positive = clockwise)
    /// reported by Apple Vision's `VNDetectHorizonRequest`, or nil if no reliable horizon exists.
    static func detectVisionHorizonDegrees(cgImage: CGImage) -> Double? {
        let request = VNDetectHorizonRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        guard (try? handler.perform([request])) != nil,
              let obs = request.results?.first,
              obs.confidence >= 0.45 else {
            return nil
        }
        // `VNHorizonObservation.angle` is the CCW rotation of the horizon in radians; negating it
        // produces Fotufilm's clockwise `straighten` angle to level the horizon.
        let deg = -Double(obs.angle) * 180.0 / .pi
        guard deg.isFinite, abs(deg) <= 15.0 else { return nil }
        return deg
    }
    #endif

    private static func pointInsideConvexQuad(_ p: SIMD2<Double>, _ q: [SIMD2<Double>]) -> Bool {
        for i in 0..<4 {
            let a = q[i], b = q[(i + 1) % 4]
            if (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x) < 0 {
                return false
            }
        }
        return true
    }

    // MARK: - Scene Auto-Level & Vanishing-Line Perspective Correction

    /// Estimates `straighten` (roll), `perspectiveV` (vertical keystone convergence), and
    /// `perspectiveH` (horizontal convergence) directly from dominant structural edge gradients
    /// combined with Vision's horizon estimate, calibrated to `PerspectiveProjection`.
    static func detectScenePerspective(
        luma: [Float],
        width: Int,
        height: Int,
        visionHorizonDegrees: Double? = nil
    ) -> Detection? {
        guard width >= 64, height >= 64, luma.count >= width * height else { return nil }

        // 1. Compute Sobel gradients and strong structural edge mask.
        var gx = [Float](repeating: 0, count: width * height)
        var gy = [Float](repeating: 0, count: width * height)
        var mag = [Float](repeating: 0, count: width * height)
        var sampleMags: [Float] = []
        sampleMags.reserveCapacity((width * height) / 4)

        for y in 2..<(height - 2) {
            let row0 = (y - 1) * width, row1 = y * width, row2 = (y + 1) * width
            for x in 2..<(width - 2) {
                let dx = (-luma[row0 + x - 1] + luma[row0 + x + 1])
                    + 2 * (-luma[row1 + x - 1] + luma[row1 + x + 1])
                    + (-luma[row2 + x - 1] + luma[row2 + x + 1])
                let dy = (-luma[row0 + x - 1] - 2 * luma[row0 + x] - luma[row0 + x + 1])
                    + (luma[row2 + x - 1] + 2 * luma[row2 + x] + luma[row2 + x + 1])
                let m = hypotf(dx, dy)
                let idx = row1 + x
                gx[idx] = dx; gy[idx] = dy; mag[idx] = m
                if (x & 1) == 0 && (y & 1) == 0 && m > 0.08 {
                    sampleMags.append(m)
                }
            }
        }

        // Accumulate coherent edge samples into spatial columns (for near-vertical lines) and
        // spatial rows (for near-horizontal lines). Each strong vertical segment's tangent angle
        // `dx/dy = -gy/gx` varies linearly with x: `tilt(x) = roll + kV * (x - 0.5)`.
        var vertLeft: [(x: Double, tilt: Double, w: Double)] = []
        var vertRight: [(x: Double, tilt: Double, w: Double)] = []
        var horizTop: [(y: Double, tilt: Double, w: Double)] = []
        var horizBottom: [(y: Double, tilt: Double, w: Double)] = []

        if sampleMags.count >= 40 {
            sampleMags.sort()
            let thresh = max(0.18, sampleMags[Int(Double(sampleMags.count - 1) * 0.72)])
            let maxTilt = tan(16.0 * .pi / 180.0)
            let marginX = max(4, Int(Double(width) * 0.04))
            let marginY = max(4, Int(Double(height) * 0.04))

            // Trace vertical runs in 16 horizontal strips × 24 vertical bands (fast O(W*H) line grouping).
            let gridX = 24, gridY = 16
            let cellW = max(4, (width - 2 * marginX) / gridX)
            let cellH = max(4, (height - 2 * marginY) / gridY)

            for cy in 0..<gridY {
                let y0 = marginY + cy * cellH
                let y1 = min(height - marginY, y0 + cellH)
                for cx in 0..<gridX {
                    let x0 = marginX + cx * cellW
                    let x1 = min(width - marginX, x0 + cellW)

                    // Collect near-vertical and near-horizontal strong edge pixels in this cell.
                    var vTilts: [Double] = [], vXs: [Double] = [], vW = 0.0
                    var hTilts: [Double] = [], hYs: [Double] = [], hW = 0.0
                    for y in y0..<y1 {
                        let row = y * width
                        for x in x0..<x1 {
                            let idx = row + x
                            let m = mag[idx]
                            guard m >= thresh else { continue }
                            let dx = Double(gx[idx]), dy = Double(gy[idx])
                            // Vertical line has predominantly horizontal gradient (|dx| >> |dy|).
                            // Edge tangent is (-dy, dx), so dx_edge/dy_edge = -dy / dx.
                            if abs(dx) > abs(dy) / maxTilt {
                                let tilt = -dy / dx
                                if abs(tilt) <= maxTilt {
                                    vTilts.append(tilt)
                                    vXs.append(Double(x) / Double(width))
                                    vW += Double(m)
                                }
                            } else if abs(dy) > abs(dx) / maxTilt {
                                // Horizontal line has predominantly vertical gradient (|dy| >> |dx|).
                                // Edge tangent slope dy_edge/dx_edge = -dx / dy.
                                let tilt = -dx / dy
                                if abs(tilt) <= maxTilt {
                                    hTilts.append(tilt)
                                    hYs.append(Double(y) / Double(height))
                                    hW += Double(m)
                                }
                            }
                        }
                    }

                    // Only accept cells with a coherent straight line (low angular spread).
                    let minCellPts = max(5, min(cellW, cellH) / 2)
                    if vTilts.count >= minCellPts {
                        vTilts.sort()
                        let med = vTilts[vTilts.count / 2]
                        let mad = vTilts.map { abs($0 - med) }.sorted()[vTilts.count / 2]
                        if mad <= 0.032 {
                            let mx = vXs.reduce(0, +) / Double(vXs.count)
                            if mx < 0.46 {
                                vertLeft.append((mx, med, vW))
                            } else if mx > 0.54 {
                                vertRight.append((mx, med, vW))
                            }
                        }
                    }
                    if hTilts.count >= minCellPts {
                        hTilts.sort()
                        let med = hTilts[hTilts.count / 2]
                        let mad = hTilts.map { abs($0 - med) }.sorted()[hTilts.count / 2]
                        if mad <= 0.032 {
                            let my = hYs.reduce(0, +) / Double(hYs.count)
                            if my < 0.46 {
                                horizTop.append((my, med, hW))
                            } else if my > 0.54 {
                                horizBottom.append((my, med, hW))
                            }
                        }
                    }
                }
            }
        }

        // 2. Robust Theil-Sen / RANSAC linear fit for vertical keystone:
        //    `tilt(x) = rollV + kV * (x - 0.5)` where `tilt = dx_edge / dy_edge`.
        var perspV = 0.0
        var rollFromVert: Double?
        if vertLeft.count >= 4 && vertRight.count >= 4 {
            var slopes: [Double] = []
            var intercepts: [Double] = []
            slopes.reserveCapacity(vertLeft.count * vertRight.count)
            intercepts.reserveCapacity(vertLeft.count * vertRight.count)
            for l in vertLeft {
                for r in vertRight {
                    let dx = r.x - l.x
                    guard dx >= 0.22 else { continue }
                    let k = (r.tilt - l.tilt) / dx
                    let b = l.tilt + k * (0.5 - l.x)
                    slopes.append(k)
                    intercepts.append(b)
                }
            }
            if slopes.count >= 16 {
                slopes.sort()
                intercepts.sort()
                let kMed = slopes[slopes.count / 2]
                let bMed = intercepts[intercepts.count / 2]
                // Check inlier consensus across all vertical cells.
                let allV = vertLeft + vertRight
                let inliers = allV.filter { abs($0.tilt - (bMed + kMed * ($0.x - 0.5))) <= 0.035 }.count
                if Double(inliers) / Double(allV.count) >= 0.62 {
                    // For a vertical line with slope `dx/dy = bMed` at center, leveling rotates
                    // clockwise by `+atan(bMed)` degrees!
                    rollFromVert = atan(bMed) * 180.0 / .pi
                    // Map convergence slope `kMed` directly into `PerspectiveProjection.vertical`.
                    // At top (`y=0`), inward-leaning buildings have left `dx/dy < 0`, right `dx/dy > 0`,
                    // so `kMed > 0` -> requires `vertical < 0` to widen the top back to parallel.
                    let focal = 1.3 * Double(max(width, height))
                    let sinV = max(-0.55, min(0.55, -kMed * focal / Double(width)))
                    let degV = asin(sinV) * 180.0 / .pi
                    if abs(degV) >= 1.5 {
                        perspV = max(-35.0, min(35.0, (degV * 2.0).rounded() / 2.0))
                    }
                }
            }
        }

        // 3. Robust linear fit for horizontal keystone (`tiltH(y) = rollH + kH * (y - 0.5)`).
        var perspH = 0.0
        var rollFromHoriz: Double?
        if horizTop.count >= 4 && horizBottom.count >= 4 {
            var slopes: [Double] = []
            var intercepts: [Double] = []
            for t in horizTop {
                for b in horizBottom {
                    let dy = b.y - t.y
                    guard dy >= 0.22 else { continue }
                    let k = (b.tilt - t.tilt) / dy
                    let c = t.tilt + k * (0.5 - t.y)
                    slopes.append(k)
                    intercepts.append(c)
                }
            }
            if slopes.count >= 16 {
                slopes.sort()
                intercepts.sort()
                let kMed = slopes[slopes.count / 2]
                let cMed = intercepts[intercepts.count / 2]
                let allH = horizTop + horizBottom
                let inliers = allH.filter { abs($0.tilt - (cMed + kMed * ($0.y - 0.5))) <= 0.035 }.count
                if Double(inliers) / Double(allH.count) >= 0.65 {
                    // Horizontal line tilted down-to-right has `dy/dx = cMed > 0`, needing CCW
                    // straighten `-atan(cMed)`.
                    rollFromHoriz = -atan(cMed) * 180.0 / .pi
                    let focal = 1.3 * Double(max(width, height))
                    let sinH = max(-0.48, min(0.48, -kMed * focal / Double(height)))
                    let degH = asin(sinH) * 180.0 / .pi
                    if abs(degH) >= 2.0 {
                        perspH = max(-28.0, min(28.0, (degH * 2.0).rounded() / 2.0))
                    }
                }
            }
        }

        // 4. Fuse roll estimates conservatively: prefer Vision horizon when available, corroborated
        //    by structural vertical/horizontal lines.
        var straighten = 0.0
        if let vh = visionHorizonDegrees {
            if let rv = rollFromVert, abs(vh - rv) <= 2.5 {
                straighten = (vh + rv) * 0.5
            } else if let rh = rollFromHoriz, abs(vh - rh) <= 2.5 {
                straighten = (vh + rh) * 0.5
            } else {
                straighten = vh
            }
        } else if let rv = rollFromVert, let rh = rollFromHoriz, abs(rv - rh) <= 2.0 {
            straighten = (rv + rh) * 0.5
        } else if let rv = rollFromVert {
            straighten = rv
        } else if let rh = rollFromHoriz {
            straighten = rh
        }

        straighten = abs(straighten) >= 0.35 ? max(-12.0, min(12.0, round1(straighten))) : 0.0
        guard abs(straighten) >= 0.35 || abs(perspV) >= 1.5 || abs(perspH) >= 2.0 else {
            return nil
        }
        return Detection(
            detected: true,
            alreadyCropped: false,
            crop: Detection.fullCrop,
            cropShape: "rectangle",
            angleDegrees: straighten,
            straighten: straighten,
            perspectiveV: perspV,
            perspectiveH: perspH,
            source: "scenePerspective"
        )
    }

    // MARK: - Uniform Border / Letterbox Detector

    /// Detects uniform matte, letterbox, or scanner borders around a standard linear Rec. 2020 image.
    static func detectPhotoBorder(rgba: [Float], width: Int, height: Int) -> Detection {
        let none = Detection.none()
        guard width >= 32, height >= 32, rgba.count >= width * height * 4 else { return none }
        let (pr, pg, pb, _) = perceptualChannels(rgba: rgba, width: width, height: height)

        struct SideScan {
            var trim: Int = 0
            var color: SIMD3<Float> = .zero
            var flat: Bool = false
            var transitionRatio: Float = 0
        }

        func median(_ values: inout [Float]) -> Float {
            guard !values.isEmpty else { return 0 }
            values.sort()
            return values[values.count / 2]
        }

        func percentile(_ values: inout [Float], _ p: Float) -> Float {
            guard !values.isEmpty else { return 0 }
            values.sort()
            let idx = min(values.count - 1, max(0, Int(Float(values.count - 1) * p)))
            return values[idx]
        }

        func scanSide(horizontal: Bool, fromEnd: Bool) -> SideScan {
            let depth = horizontal ? width : height
            let span = horizontal ? height : width
            let spanStart = max(0, Int(Float(span) * 0.12))
            let spanEnd = min(span, max(spanStart + 4, Int(Float(span) * 0.88)))
            let spanCount = spanEnd - spanStart
            guard spanCount >= 4 else { return SideScan() }

            @inline(__always)
            func pixelIndex(d: Int, s: Int) -> Int {
                let coord = fromEnd ? (depth - 1 - d) : d
                return horizontal ? (s * width + coord) : (coord * width + s)
            }

            let sampleDepth = min(1, depth - 1)
            var rs = [Float](), gs = [Float](), bs = [Float]()
            rs.reserveCapacity(spanCount)
            gs.reserveCapacity(spanCount)
            bs.reserveCapacity(spanCount)
            for s in spanStart..<spanEnd {
                let idx = pixelIndex(d: sampleDepth, s: s)
                rs.append(pr[idx]); gs.append(pg[idx]); bs.append(pb[idx])
            }
            let color = SIMD3(median(&rs), median(&gs), median(&bs))

            var devs = [Float](repeating: 0, count: spanCount)
            for (k, s) in (spanStart..<spanEnd).enumerated() {
                let idx = pixelIndex(d: sampleDepth, s: s)
                devs[k] = max(abs(pr[idx] - color.x), max(abs(pg[idx] - color.y), abs(pb[idx] - color.z)))
            }
            guard percentile(&devs, 0.92) <= 0.035 else { return SideScan() }

            let maxTrim = Int(Float(depth) * 0.34)
            var trim = 0
            for d in 0..<maxTrim {
                var within = 0
                for s in spanStart..<spanEnd {
                    let idx = pixelIndex(d: d, s: s)
                    let delta = max(abs(pr[idx] - color.x), max(abs(pg[idx] - color.y), abs(pb[idx] - color.z)))
                    if delta <= 0.045 { within += 1 }
                }
                if Float(within) / Float(spanCount) >= 0.90 {
                    trim = d + 1
                } else {
                    break
                }
            }
            guard trim > 0 else { return SideScan() }

            let bandStart = min(depth - 1, trim + 1)
            let bandEnd = min(depth, bandStart + max(4, min(10, depth / 12)))
            var diffCount = 0
            var total = 0
            for d in bandStart..<bandEnd {
                for s in spanStart..<spanEnd {
                    let idx = pixelIndex(d: d, s: s)
                    let delta = max(abs(pr[idx] - color.x), max(abs(pg[idx] - color.y), abs(pb[idx] - color.z)))
                    if delta >= 0.055 { diffCount += 1 }
                    total += 1
                }
            }
            let ratio = total > 0 ? Float(diffCount) / Float(total) : 0
            return SideScan(trim: trim, color: color, flat: true, transitionRatio: ratio)
        }

        let left = scanSide(horizontal: true, fromEnd: false)
        let right = scanSide(horizontal: true, fromEnd: true)
        let top = scanSide(horizontal: false, fromEnd: false)
        let bottom = scanSide(horizontal: false, fromEnd: true)

        func colorDelta(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
            max(abs(a.x - b.x), max(abs(a.y - b.y), abs(a.z - b.z)))
        }

        func isNeutralExtreme(_ c: SIMD3<Float>) -> Bool {
            let chroma = max(c.x, max(c.y, c.z)) - min(c.x, min(c.y, c.z))
            let luma = 0.2627 * c.x + 0.6780 * c.y + 0.0593 * c.z
            return chroma <= 0.055 && (luma <= 0.16 || luma >= 0.85)
        }

        let minTwoSideW = max(2, Int((Float(width) * 0.012).rounded()))
        let minTwoSideH = max(2, Int((Float(height) * 0.012).rounded()))
        let minSingleW = max(4, Int((Float(width) * 0.03).rounded()))
        let minSingleH = max(4, Int((Float(height) * 0.03).rounded()))

        let candidates: [(SideScan, Int, Int)] = [
            (left, minTwoSideW, minSingleW),
            (right, minTwoSideW, minSingleW),
            (top, minTwoSideH, minSingleH),
            (bottom, minTwoSideH, minSingleH),
        ]
        var accepted = [0, 0, 0, 0]
        for i in 0..<4 {
            let s = candidates[i].0
            guard s.flat, s.trim >= candidates[i].1 else { continue }
            var matchingSiblings = 0
            var strongSibling = s.transitionRatio >= 0.28
            for j in 0..<4 where j != i {
                let o = candidates[j].0
                if o.flat && o.trim >= candidates[j].1 && colorDelta(s.color, o.color) <= 0.045 {
                    matchingSiblings += 1
                    if o.transitionRatio >= 0.28 { strongSibling = true }
                }
            }
            if matchingSiblings >= 1 && strongSibling && s.transitionRatio >= 0.14 {
                accepted[i] = s.trim
            } else if s.trim >= candidates[i].2 && s.transitionRatio >= 0.50 && isNeutralExtreme(s.color) {
                accepted[i] = s.trim
            }
        }

        let trimmedSides = accepted.filter { $0 > 0 }.count
        guard trimmedSides >= 2 || (trimmedSides == 1 && (
            accepted[0] >= minSingleW || accepted[1] >= minSingleW ||
            accepted[2] >= minSingleH || accepted[3] >= minSingleH
        )) else {
            return none
        }

        let featherX = 0.5 / Double(width)
        let featherY = 0.5 / Double(height)
        let x0 = accepted[0] > 0 ? min(0.45, Double(accepted[0]) / Double(width) + featherX) : 0.0
        let x1 = accepted[1] > 0 ? max(0.55, 1.0 - Double(accepted[1]) / Double(width) - featherX) : 1.0
        let y0 = accepted[2] > 0 ? min(0.45, Double(accepted[2]) / Double(height) + featherY) : 0.0
        let y1 = accepted[3] > 0 ? max(0.55, 1.0 - Double(accepted[3]) / Double(height) - featherY) : 1.0

        guard (x1 - x0) >= 0.40, (y1 - y0) >= 0.40 else { return none }
        return Detection(
            detected: true,
            alreadyCropped: false,
            crop: rectangle(x0, y0, x1, y1),
            cropShape: "rectangle",
            angleDegrees: 0,
            straighten: 0,
            perspectiveV: 0,
            perspectiveH: 0,
            source: "photoBorder"
        )
    }
}
