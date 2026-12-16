import Foundation

/// Border-independent, deskew-aware frame boundary detection for scanned negatives.
///
/// Runs directly on a linear Rec. 2020 scan preview *before* `estimatedFilmBase`, breaking the
/// chicken-and-egg loop where a bare-backlight sliver at a cut strip end (or thin night shadows)
/// breaks both border estimation and density-threshold framing.
///
/// Pipeline:
/// 1. **Surround isolation & deskew ("Square First")**: detects an opaque dark film holder or an
///    unmasked bright light-pad surround, isolates the largest connected opening (ignoring outer
///    DX/sprocket slits), fits the frame tilt angle (`±8°`), deskews the working preview, and
///    steps past any 3D plastic holder chamfer glint and inner groove.
/// 2. **Bare-backlight sliver rejection**: walks inward along each edge of the deskewed opening
///    to trim uniformly neutral bare-backlight bars/slivers while stopping cleanly at the cut film
///    edge so any clear film rebate beside it stays intact.
/// 3. **Clear rebate & exposed picture gate**: walks inward from the clean film box to isolate
///    flat, bright clear film rebate strips ending at a crisp film-gate step, guarded by
///    opposite-side checks so dark night shadows or uniform bright skies are never cropped.
public enum NegativeFrameBoundary {
    /// Four corners of a rectangle in normalized scan coordinates (`0...1`, top-left origin),
    /// ordered top-left, top-right, bottom-right, bottom-left.
    public struct Quad: Equatable, Sendable {
        public var topLeft: SIMD2<Float>
        public var topRight: SIMD2<Float>
        public var bottomRight: SIMD2<Float>
        public var bottomLeft: SIMD2<Float>

        public init(topLeft: SIMD2<Float>, topRight: SIMD2<Float>,
                    bottomRight: SIMD2<Float>, bottomLeft: SIMD2<Float>) {
            self.topLeft = topLeft
            self.topRight = topRight
            self.bottomRight = bottomRight
            self.bottomLeft = bottomLeft
        }

        public var points: [SIMD2<Float>] { [topLeft, topRight, bottomRight, bottomLeft] }

        /// Normalized pairs `[[x, y], ...]` matching Fotufilm's edit `crop` / `negative.area` layout.
        public var normalizedPoints: [[Double]] {
            points.map { [Double($0.x), Double($0.y)] }
        }

        /// Conservative axis-aligned rectangle strictly inscribed inside the quad, clamped to `0...1`.
        public var inscribedBounds: (x0: Float, y0: Float, x1: Float, y1: Float) {
            let x0 = max(0, min(1, max(topLeft.x, bottomLeft.x)))
            let x1 = max(0, min(1, min(topRight.x, bottomRight.x)))
            let y0 = max(0, min(1, max(topLeft.y, topRight.y)))
            let y1 = max(0, min(1, min(bottomLeft.y, bottomRight.y)))
            return (x0, y0, max(x0, x1), max(y0, y1))
        }

        public static let full = Quad(
            topLeft: SIMD2(0, 0), topRight: SIMD2(1, 0),
            bottomRight: SIMD2(1, 1), bottomLeft: SIMD2(0, 1)
        )
    }

    /// Which part of the scan supplied the boundary-aware film base estimate.
    public enum BaseSource: String, Equatable, Sendable {
        /// Median of an isolated clear film rebate strip between the edge and the picture gate.
        case rebateStrip
        /// Clearest film pixels inside the bare-backlight-free film region (plus orange DX slits).
        case cleanFilm
        /// Existing whole-scan histogram plateau estimator (no bare-light trim needed).
        case legacy
    }

    public struct SideCounts: Equatable, Sendable {
        public var left: Int
        public var right: Int
        public var top: Int
        public var bottom: Int

        public init(left: Int = 0, right: Int = 0, top: Int = 0, bottom: Int = 0) {
            self.left = left
            self.right = right
            self.top = top
            self.bottom = bottom
        }

        public var any: Bool { left > 0 || right > 0 || top > 0 || bottom > 0 }
    }

    public struct Result: Equatable, Sendable {
        /// Detected frame rotation in degrees (positive = clockwise tilt in scan coordinates).
        public var angleDegrees: Float
        public var hasDarkHolder: Bool
        public var hasBrightSurround: Bool
        public var isOrangeFilm: Bool
        public var coreRBMedian: Float
        /// Stage 1 aperture after surround/holder removal and groove trimming.
        public var windowQuad: Quad
        /// Stage 2 clean film box after stripping bare-backlight slivers.
        public var filmQuad: Quad
        /// Stage 3 exposed picture gate after trimming bevels and clear film rebate.
        public var pictureQuad: Quad
        /// Isolated clear film rebate strips (0...4 quads) suitable for direct film-base sampling.
        public var rebateQuads: [Quad]
        /// Per-side bare-backlight trim width in working-grid pixels.
        public var lampTrim: SideCounts
        /// Per-side clear rebate trim width in working-grid pixels.
        public var rebateTrim: SideCounts
        /// Per-side 3D holder groove trim width in working-grid pixels.
        public var grooveTrim: SideCounts
        /// True when the scan shows no holder, no bare backlight, and no meaningful rebate border.
        public var alreadyCropped: Bool
        /// Working grid dimensions `(width, height)` that pixel trim counts refer to.
        public var workingWidth: Int
        public var workingHeight: Int
        /// Median linear Rec. 2020 RGB sampled directly from isolated clear rebate strips, if any.
        public var rebateBase: SIMD3<Float>?
        /// Clearest film linear Rec. 2020 RGB inside the bare-backlight-free film region.
        public var cleanFilmBase: SIMD3<Float>?
        /// Boundary-aware clear film base recommended for negative reading.
        public var estimatedBase: SIMD3<Float>?
        public var baseSource: BaseSource

        public var pictureBounds: (x0: Float, y0: Float, x1: Float, y1: Float) {
            pictureQuad.inscribedBounds
        }
    }

    /// Detects the frame boundaries and boundary-aware clear film base on a linear Rec. 2020
    /// preview (`ImageBuffer`). Returns `nil` for degenerate buffers smaller than 16×16.
    public static func detect(preview: ImageBuffer) -> Result? {
        let srcW = preview.width, srcH = preview.height
        guard srcW >= 16, srcH >= 16 else { return nil }

        // Downsample by integer stride to ~400 px long edge for speed and noise resilience.
        let step = max(1, Int((Double(max(srcW, srcH)) / 400.0).rounded()))
        let w = (srcW + step - 1) / step
        let h = (srcH + step - 1) / step
        guard w >= 16, h >= 16 else { return nil }
        let count = w * h

        let p0 = preview.planes[0], p1 = preview.planes[1], p2 = preview.planes[2]
        var logR = [Float](repeating: -6, count: count)
        var logG = [Float](repeating: -6, count: count)
        var logB = [Float](repeating: -6, count: count)
        var logY = [Float](repeating: -6, count: count)
        var logMax = [Float](repeating: -6, count: count)
        var rb = [Float](repeating: 0, count: count)

        for y in 0..<h {
            let sy = y * step
            let rowSrc = sy * srcW
            let rowDst = y * w
            for x in 0..<w {
                let si = rowSrc + x * step
                let di = rowDst + x
                let r = p0[si], g = p1[si], b = p2[si]
                let sr: Float = (r.isFinite && r > 1e-6) ? r : 1e-6
                let sg: Float = (g.isFinite && g > 1e-6) ? g : 1e-6
                let sb: Float = (b.isFinite && b > 1e-6) ? b : 1e-6
                let lr = log10(sr), lg = log10(sg), lb = log10(sb)
                logR[di] = lr; logG[di] = lg; logB[di] = lb
                logY[di] = (lr + lg + lb) / 3
                logMax[di] = max(lr, max(lg, lb))
                rb[di] = lr - lb
            }
        }

        // ------------------------------------------------------------------
        // STAGE 1A: Outer surround detection (dark holder or unmasked light-pad) + skew angle
        // ------------------------------------------------------------------
        let rimT = max(2, min(h, w) / 35)
        let rimTop = gatherRect(logMax, w: w, x0: 0, x1: w, y0: 0, y1: rimT)
        let rimBot = gatherRect(logMax, w: w, x0: 0, x1: w, y0: h - rimT, y1: h)
        let rimLft = gatherRect(logMax, w: w, x0: 0, x1: rimT, y0: 0, y1: h)
        let rimRgt = gatherRect(logMax, w: w, x0: w - rimT, x1: w, y0: 0, y1: h)
        var rimVals = rimTop + rimBot + rimLft + rimRgt
        var ctrVals = gatherRect(logMax, w: w, x0: w / 4, x1: 3 * w / 4, y0: h / 4, y1: 3 * h / 4)

        let rimP25 = percentile(&rimVals, 0.25)
        let rimP50 = percentile(&rimVals, 0.50)
        let ctrP05 = percentile(&ctrVals, 0.05)
        let ctrP15 = percentile(&ctrVals, 0.15)
        let ctrP50 = percentile(&ctrVals, 0.50)

        let rimSides = [rimTop, rimBot, rimLft, rimRgt]
        let sideMeds = rimSides.map { medianOf($0) }
        let darkSides = sideMeds.filter { ctrP50 - $0 > 0.65 }.count
        let hasDarkHolder = ((ctrP50 - rimP50) > 0.65 && (ctrP15 - rimP25) > 0.55) || (darkSides >= 2)

        var ctrYVals = gatherRect(logY, w: w, x0: w / 4, x1: 3 * w / 4, y0: h / 4, y1: 3 * h / 4)
        var ctrRBVals = gatherRect(rb, w: w, x0: w / 4, x1: 3 * w / 4, y0: h / 4, y1: 3 * h / 4)
        let ctrYP90 = percentile(&ctrYVals, 0.90)
        let ctrRBMed = percentile(&ctrRBVals, 0.50)

        let rimYSides = [
            gatherRect(logY, w: w, x0: 0, x1: w, y0: 0, y1: rimT),
            gatherRect(logY, w: w, x0: 0, x1: w, y0: h - rimT, y1: h),
            gatherRect(logY, w: w, x0: 0, x1: rimT, y0: 0, y1: h),
            gatherRect(logY, w: w, x0: w - rimT, x1: w, y0: 0, y1: h),
        ]
        let rimRBSides = [
            gatherRect(rb, w: w, x0: 0, x1: w, y0: 0, y1: rimT),
            gatherRect(rb, w: w, x0: 0, x1: w, y0: h - rimT, y1: h),
            gatherRect(rb, w: w, x0: 0, x1: rimT, y0: 0, y1: h),
            gatherRect(rb, w: w, x0: w - rimT, x1: w, y0: 0, y1: h),
        ]
        var brightLampSides = 0
        for s in 0..<4 {
            var sy = rimYSides[s]
            let sMed = percentile(&sy, 0.50)
            let sIQR = percentile(&sy, 0.80) - percentile(&sy, 0.20)
            let sRBMed = medianOf(rimRBSides[s])
            if sMed > ctrYP90 + 0.15 && sIQR < 0.12 && (ctrRBMed < 0.22 || sRBMed < 0.18) {
                brightLampSides += 1
            }
        }
        let hasBrightSurround = !hasDarkHolder && brightLampSides >= 2

        var angleDeg: Float = 0
        var darkThr: Float? = nil
        var dP50: Float = rimP50
        var lampYP25: Float = 0
        var surroundMask: [Bool]? = nil

        if hasDarkHolder {
            var darkRim: [Float] = []
            for s in 0..<4 where (ctrP50 - sideMeds[s]) > 0.55 {
                darkRim.append(contentsOf: rimSides[s])
            }
            if darkRim.isEmpty { darkRim = rimVals }
            let dP25 = percentile(&darkRim, 0.25)
            dP50 = percentile(&darkRim, 0.50)
            var t = max(dP50 + 0.85, min(dP50 + 1.35, ctrP05 - 0.35))
            if t > ctrP50 - 0.35 { t = 0.5 * (dP50 + ctrP50) }
            t = max(t, dP25 + 0.45)
            darkThr = t
            surroundMask = logMax.map { $0 > t }
        } else if hasBrightSurround {
            var lampRim: [Float] = []
            for s in 0..<4 where medianOf(rimYSides[s]) > ctrYP90 + 0.12 {
                lampRim.append(contentsOf: rimYSides[s])
            }
            if lampRim.isEmpty { lampRim = rimYSides.flatMap { $0 } }
            lampYP25 = percentile(&lampRim, 0.25)
            var m = [Bool](repeating: false, count: count)
            if ctrRBMed > 0.22 {
                for i in 0..<count { m[i] = logY[i] < lampYP25 - 0.12 || rb[i] > 0.22 }
            } else {
                for i in 0..<count { m[i] = logY[i] < lampYP25 - 0.12 }
            }
            surroundMask = m
        }

        if let mask = surroundMask, let cc = largestComponent(mask, w: w, h: h),
           cc.pixelCount > Int(Float(count) * 0.12) {
            let (bx0, by0, bx1, by1) = cc.bbox
            var candAngles: [Float] = []
            if by0 > 2 {
                let xStart = bx0 + Int(0.22 * Float(bx1 - bx0))
                let xEnd = bx0 + Int(0.78 * Float(bx1 - bx0))
                var xs: [Float] = [], ys: [Float] = []
                for x in xStart..<xEnd {
                    if let y = firstTrueY(cc.mask, w: w, h: h, x: x, fromBottom: false) {
                        xs.append(Float(x)); ys.append(Float(y))
                    }
                }
                if let fit = robustLineSlope(xs: xs, ys: ys), fit.mad < 1.2 {
                    candAngles.append(atan(fit.slope) * 180 / .pi)
                }
            }
            if by1 < h - 2 {
                let xStart = bx0 + Int(0.22 * Float(bx1 - bx0))
                let xEnd = bx0 + Int(0.78 * Float(bx1 - bx0))
                var xs: [Float] = [], ys: [Float] = []
                for x in xStart..<xEnd {
                    if let y = firstTrueY(cc.mask, w: w, h: h, x: x, fromBottom: true) {
                        xs.append(Float(x)); ys.append(Float(y))
                    }
                }
                if let fit = robustLineSlope(xs: xs, ys: ys), fit.mad < 1.2 {
                    candAngles.append(atan(fit.slope) * 180 / .pi)
                }
            }
            if bx0 > 2 {
                let yStart = by0 + Int(0.22 * Float(by1 - by0))
                let yEnd = by0 + Int(0.78 * Float(by1 - by0))
                var ys: [Float] = [], xs: [Float] = []
                for y in yStart..<yEnd {
                    if let x = firstTrueX(cc.mask, w: w, y: y, fromRight: false) {
                        ys.append(Float(y)); xs.append(Float(x))
                    }
                }
                if let fit = robustLineSlope(xs: ys, ys: xs), fit.mad < 1.2 {
                    candAngles.append(-atan(fit.slope) * 180 / .pi)
                }
            }
            if bx1 < w - 2 {
                let yStart = by0 + Int(0.22 * Float(by1 - by0))
                let yEnd = by0 + Int(0.78 * Float(by1 - by0))
                var ys: [Float] = [], xs: [Float] = []
                for y in yStart..<yEnd {
                    if let x = firstTrueX(cc.mask, w: w, y: y, fromRight: true) {
                        ys.append(Float(y)); xs.append(Float(x))
                    }
                }
                if let fit = robustLineSlope(xs: ys, ys: xs), fit.mad < 1.2 {
                    candAngles.append(-atan(fit.slope) * 180 / .pi)
                }
            }
            if candAngles.count >= 2 {
                let medA = medianOf(candAngles)
                let good = candAngles.filter { abs($0 - medA) <= 0.65 }
                if good.count >= 2 {
                    let estA = medianOf(good)
                    if abs(estA) >= 0.15 && abs(estA) <= 8.0 {
                        angleDeg = estA
                    }
                }
            }
        }

        // ------------------------------------------------------------------
        // STAGE 1B: Deskew working grid by -angleDeg & isolate outer aperture
        // ------------------------------------------------------------------
        let rotR: [Float], rotG: [Float], rotB: [Float]
        if abs(angleDeg) >= 0.15 {
            rotR = rotateBilinear(logR, w: w, h: h, angleDeg: angleDeg)
            rotG = rotateBilinear(logG, w: w, h: h, angleDeg: angleDeg)
            rotB = rotateBilinear(logB, w: w, h: h, angleDeg: angleDeg)
        } else {
            rotR = logR; rotG = logG; rotB = logB
        }
        var rotY = [Float](repeating: -6, count: count)
        var rotMax = [Float](repeating: -6, count: count)
        var rotRB = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let r = rotR[i], g = rotG[i], b = rotB[i]
            rotY[i] = (r + g + b) / 3
            rotMax[i] = max(r, max(g, b))
            rotRB[i] = r - b
        }

        var wx0 = 0, wy0 = 0, wx1 = w, wy1 = h
        var grooveTrim = SideCounts()

        if hasDarkHolder, let thr = darkThr {
            let brightMask = rotMax.map { $0 > thr }
            if let cc = largestComponent(brightMask, w: w, h: h) {
                let (bx0, by0, bx1, by1) = cc.bbox
                let bw = bx1 - bx0, bh = by1 - by0
                var colOcc = [Bool](repeating: false, count: bw)
                for dx in 0..<bw {
                    var cnt = 0
                    for y in by0..<by1 where cc.mask[y * w + (bx0 + dx)] { cnt += 1 }
                    colOcc[dx] = Float(cnt) / Float(max(1, bh)) >= 0.50
                }
                var rowOcc = [Bool](repeating: false, count: bh)
                for dy in 0..<bh {
                    var cnt = 0
                    let off = (by0 + dy) * w
                    for x in bx0..<bx1 where cc.mask[off + x] { cnt += 1 }
                    rowOcc[dy] = Float(cnt) / Float(max(1, bw)) >= 0.50
                }
                let cx = longestRun(colOcc), ry = longestRun(rowOcc)
                if Float(cx.end - cx.start) >= Float(w) * 0.25 && Float(ry.end - ry.start) >= Float(h) * 0.25 {
                    wx0 = bx0 + cx.start; wx1 = bx0 + cx.end
                    wy0 = by0 + ry.start; wy1 = by0 + ry.end
                    while Float(wx1 - wx0) > Float(w) * 0.25 && colShare(cc.mask, w: w, x: wx0, y0: wy0, y1: wy1) < 0.92 { wx0 += 1 }
                    while Float(wx1 - wx0) > Float(w) * 0.25 && colShare(cc.mask, w: w, x: wx1 - 1, y0: wy0, y1: wy1) < 0.92 { wx1 -= 1 }
                    while Float(wy1 - wy0) > Float(h) * 0.25 && rowShare(cc.mask, w: w, y: wy0, x0: wx0, x1: wx1) < 0.92 { wy0 += 1 }
                    while Float(wy1 - wy0) > Float(h) * 0.25 && rowShare(cc.mask, w: w, y: wy1 - 1, x0: wx0, x1: wx1) < 0.92 { wy1 -= 1 }
                }
            }

            // STAGE 1C: Step past 3D plastic holder outer chamfer glint & inner dark groove
            let ww0 = wx1 - wx0, wh0 = wy1 - wy0
            var coreM = gatherRect(rotMax, w: w,
                                   x0: wx0 + ww0 / 5, x1: wx1 - ww0 / 5,
                                   y0: wy0 + wh0 / 5, y1: wy1 - wh0 / 5)
            let coreMP05 = percentile(&coreM, 0.05)
            let grooveThr = max(dP50 + 1.0, coreMP05 - 0.50)

            let gl = stepPastHolderGroove(rotMax, w: w, x0: wx0, x1: wx1, y0: wy0, y1: wy1,
                                          side: .left, grooveThr: grooveThr, coreMP05: coreMP05)
            let gr = stepPastHolderGroove(rotMax, w: w, x0: wx0, x1: wx1, y0: wy0, y1: wy1,
                                          side: .right, grooveThr: grooveThr, coreMP05: coreMP05)
            let gt = stepPastHolderGroove(rotMax, w: w, x0: wx0, x1: wx1, y0: wy0, y1: wy1,
                                          side: .top, grooveThr: grooveThr, coreMP05: coreMP05)
            let gb = stepPastHolderGroove(rotMax, w: w, x0: wx0, x1: wx1, y0: wy0, y1: wy1,
                                          side: .bottom, grooveThr: grooveThr, coreMP05: coreMP05)
            wx0 += gl; wx1 -= gr; wy0 += gt; wy1 -= gb
            grooveTrim = SideCounts(left: gl, right: gr, top: gt, bottom: gb)
        } else if hasBrightSurround {
            var filmMask = [Bool](repeating: false, count: count)
            if ctrRBMed > 0.22 {
                for i in 0..<count { filmMask[i] = rotY[i] < lampYP25 - 0.12 || rotRB[i] > 0.22 }
            } else {
                for i in 0..<count { filmMask[i] = rotY[i] < lampYP25 - 0.12 }
            }
            if let cc = largestComponent(filmMask, w: w, h: h) {
                let (bx0, by0, bx1, by1) = cc.bbox
                let bw = bx1 - bx0, bh = by1 - by0
                let rowBroad = longestRun((0..<bh).map { rowShare(cc.mask, w: w, y: by0 + $0, x0: bx0, x1: bx1) >= 0.45 })
                let colBroad = longestRun((0..<bw).map { colShare(cc.mask, w: w, x: bx0 + $0, y0: by0, y1: by1) >= 0.45 })
                if Float(rowBroad.end - rowBroad.start) >= Float(h) * 0.25 &&
                   Float(colBroad.end - colBroad.start) >= Float(w) * 0.25 {
                    let sx0 = bx0 + colBroad.start, sx1 = bx0 + colBroad.end
                    let sy0 = by0 + rowBroad.start, sy1 = by0 + rowBroad.end
                    var ry = longestRun((0..<(sy1 - sy0)).map { rowShare(cc.mask, w: w, y: sy0 + $0, x0: sx0, x1: sx1) >= 0.92 })
                    var cx: (start: Int, end: Int)
                    if Float(ry.end - ry.start) >= Float(h) * 0.25 {
                        cx = longestRun((0..<(sx1 - sx0)).map { colShare(cc.mask, w: w, x: sx0 + $0, y0: sy0 + ry.start, y1: sy0 + ry.end) >= 0.92 })
                    } else {
                        cx = longestRun((0..<(sx1 - sx0)).map { colShare(cc.mask, w: w, x: sx0 + $0, y0: sy0, y1: sy1) >= 0.92 })
                        if Float(cx.end - cx.start) >= Float(w) * 0.25 {
                            ry = longestRun((0..<(sy1 - sy0)).map { rowShare(cc.mask, w: w, y: sy0 + $0, x0: sx0 + cx.start, x1: sx0 + cx.end) >= 0.92 })
                        }
                    }
                    if Float(cx.end - cx.start) >= Float(w) * 0.25 && Float(ry.end - ry.start) >= Float(h) * 0.25 {
                        wx0 = min(w - 2, sx0 + cx.start + 1)
                        wx1 = max(wx0 + 1, sx0 + cx.end - 1)
                        wy0 = min(h - 2, sy0 + ry.start + 1)
                        wy1 = max(wy0 + 1, sy0 + ry.end - 1)
                    }
                }
            }
        }

        // Guard degenerate window
        if wx1 - wx0 < 8 || wy1 - wy0 < 8 { wx0 = 0; wy0 = 0; wx1 = w; wy1 = h }
        let windowPx = (wx0, wy0, wx1, wy1)

        // ------------------------------------------------------------------
        // STAGE 2: Bare-backlight sliver rejection inside deskewed opening
        // ------------------------------------------------------------------
        let ww = wx1 - wx0, wh = wy1 - wy0
        let cx0 = wx0 + ww / 5, cx1 = wx1 - ww / 5
        let cy0 = wy0 + wh / 5, cy1 = wy1 - wh / 5
        var coreY = gatherRect(rotY, w: w, x0: cx0, x1: cx1, y0: cy0, y1: cy1)
        var coreRB = gatherRect(rotRB, w: w, x0: cx0, x1: cx1, y0: cy0, y1: cy1)
        var coreB = gatherRect(rotB, w: w, x0: cx0, x1: cx1, y0: cy0, y1: cy1)

        let coreRBMed = percentile(&coreRB, 0.50)
        let coreRBP10 = percentile(&coreRB, 0.10)
        let coreYP50 = percentile(&coreY, 0.50)
        let coreYP98 = percentile(&coreY, 0.98)
        let coreBP98 = percentile(&coreB, 0.98)
        let isOrangeFilm = coreRBMed > 0.22 && coreRBP10 > 0.12

        let maxLX = Int(Float(ww) * 0.25), maxLY = Int(Float(wh) * 0.25)
        let lLamp = trimLampSide(rotR: rotR, rotG: rotG, rotB: rotB, rotY: rotY, rotRB: rotRB,
                                 w: w, x0: wx0, x1: wx1, y0: wy0, y1: wy1, side: .left,
                                 maxPx: maxLX, hasDarkHolder: hasDarkHolder, isOrangeFilm: isOrangeFilm,
                                 coreRBP10: coreRBP10, coreYP50: coreYP50,
                                 coreYP98: coreYP98, coreBP98: coreBP98)
        let rLamp = trimLampSide(rotR: rotR, rotG: rotG, rotB: rotB, rotY: rotY, rotRB: rotRB,
                                 w: w, x0: wx0, x1: wx1, y0: wy0, y1: wy1, side: .right,
                                 maxPx: maxLX, hasDarkHolder: hasDarkHolder, isOrangeFilm: isOrangeFilm,
                                 coreRBP10: coreRBP10, coreYP50: coreYP50,
                                 coreYP98: coreYP98, coreBP98: coreBP98)
        let tLamp = trimLampSide(rotR: rotR, rotG: rotG, rotB: rotB, rotY: rotY, rotRB: rotRB,
                                 w: w, x0: wx0, x1: wx1, y0: wy0, y1: wy1, side: .top,
                                 maxPx: maxLY, hasDarkHolder: hasDarkHolder, isOrangeFilm: isOrangeFilm,
                                 coreRBP10: coreRBP10, coreYP50: coreYP50,
                                 coreYP98: coreYP98, coreBP98: coreBP98)
        let bLamp = trimLampSide(rotR: rotR, rotG: rotG, rotB: rotB, rotY: rotY, rotRB: rotRB,
                                 w: w, x0: wx0, x1: wx1, y0: wy0, y1: wy1, side: .bottom,
                                 maxPx: maxLY, hasDarkHolder: hasDarkHolder, isOrangeFilm: isOrangeFilm,
                                 coreRBP10: coreRBP10, coreYP50: coreYP50,
                                 coreYP98: coreYP98, coreBP98: coreBP98)

        var fx0 = wx0 + lLamp, fx1 = wx1 - rLamp
        var fy0 = wy0 + tLamp, fy1 = wy1 - bLamp
        if fx1 - fx0 < 8 || fy1 - fy0 < 8 { fx0 = wx0; fx1 = wx1; fy0 = wy0; fy1 = wy1 }
        let lampTrim = SideCounts(left: lLamp, right: rLamp, top: tLamp, bottom: bLamp)
        let filmPx = (fx0, fy0, fx1, fy1)

        // ------------------------------------------------------------------
        // STAGE 3: Fine holder bevel trim + Clear film rebate trim -> Picture Gate
        // ------------------------------------------------------------------
        let fw = fx1 - fx0, fh = fy1 - fy0
        var fCore = gatherRect(rotY, w: w,
                               x0: fx0 + fw / 6, x1: fx1 - fw / 6,
                               y0: fy0 + fh / 6, y1: fy1 - fh / 6)
        let fP10 = percentile(&fCore, 0.10)

        let bl = hasDarkHolder && lLamp == 0 ? trimBevelSide(rotY, w: w, x0: fx0, x1: fx1, y0: fy0, y1: fy1, side: .left, fP10: fP10) : 0
        let br = hasDarkHolder && rLamp == 0 ? trimBevelSide(rotY, w: w, x0: fx0, x1: fx1, y0: fy0, y1: fy1, side: .right, fP10: fP10) : 0
        let bt = hasDarkHolder && tLamp == 0 ? trimBevelSide(rotY, w: w, x0: fx0, x1: fx1, y0: fy0, y1: fy1, side: .top, fP10: fP10) : 0
        let bb = hasDarkHolder && bLamp == 0 ? trimBevelSide(rotY, w: w, x0: fx0, x1: fx1, y0: fy0, y1: fy1, side: .bottom, fP10: fP10) : 0

        let bx0 = fx0 + bl, bx1 = fx1 - br
        let by0 = fy0 + bt, by1 = fy1 - bb
        let cw = max(1, bx1 - bx0), ch = max(1, by1 - by0)

        var cleanYVals = gatherRect(rotY, w: w, x0: bx0, x1: bx1, y0: by0, y1: by1)
        let baseY = percentile(&cleanYVals, 0.985)
        let rebMax: Float = hasBrightSurround ? 0.20 : 0.14

        var rL = detectRebateSide(rotY, w: w, x0: bx0, x1: bx1, y0: by0, y1: by1, side: .left,
                                  baseY: baseY, hadLampSide: lLamp > 0, maxFrac: rebMax)
        var rR = detectRebateSide(rotY, w: w, x0: bx0, x1: bx1, y0: by0, y1: by1, side: .right,
                                  baseY: baseY, hadLampSide: rLamp > 0, maxFrac: rebMax)
        var rT = detectRebateSide(rotY, w: w, x0: bx0, x1: bx1, y0: by0, y1: by1, side: .top,
                                  baseY: baseY, hadLampSide: tLamp > 0, maxFrac: rebMax)
        var rB = detectRebateSide(rotY, w: w, x0: bx0, x1: bx1, y0: by0, y1: by1, side: .bottom,
                                  baseY: baseY, hadLampSide: bLamp > 0, maxFrac: rebMax)

        // Opposite-pair guard inside dark holders (prevents single-side shadow/reflection clips)
        if hasDarkHolder {
            if Float(rL.trim) > Float(cw) * 0.045 && rR.trim == 0 && lLamp == 0 && rL.strength < 0.18 { rL = (0, nil, 0) }
            if Float(rR.trim) > Float(cw) * 0.045 && rL.trim == 0 && rLamp == 0 && rR.strength < 0.18 { rR = (0, nil, 0) }
            if Float(rT.trim) > Float(ch) * 0.045 && rB.trim == 0 && tLamp == 0 && rT.strength < 0.18 { rT = (0, nil, 0) }
            if Float(rB.trim) > Float(ch) * 0.045 && rT.trim == 0 && bLamp == 0 && rB.strength < 0.18 { rB = (0, nil, 0) }
        } else if !hasBrightSurround && !lampTrim.any {
            let activeSides = [rL.trim, rR.trim, rT.trim, rB.trim].filter { $0 > 0 }.count
            if activeSides == 1 {
                if rL.trim > 0 && rL.strength < 0.18 { rL = (0, nil, 0) }
                if rR.trim > 0 && rR.strength < 0.18 { rR = (0, nil, 0) }
                if rT.trim > 0 && rT.strength < 0.18 { rT = (0, nil, 0) }
                if rB.trim > 0 && rB.strength < 0.18 { rB = (0, nil, 0) }
            }
        }

        var px0 = bx0 + rL.trim, px1 = bx1 - rR.trim
        var py0 = by0 + rT.trim, py1 = by1 - rB.trim
        if Float(px1 - px0) < Float(w) * 0.25 || Float(py1 - py0) < Float(h) * 0.25 {
            px0 = fx0; py0 = fy0; px1 = fx1; py1 = fy1
        }

        let alreadyCropped = !hasDarkHolder && !hasBrightSurround && !lampTrim.any
            && Float(px1 - px0) / Float(w) > 0.985
            && Float(py1 - py0) / Float(h) > 0.985
        if alreadyCropped {
            px0 = 0; py0 = 0; px1 = w; py1 = h
        }

        let rebateTrim = SideCounts(left: rL.trim, right: rR.trim, top: rT.trim, bottom: rB.trim)

        // Collect isolated clear rebate strip boxes (in deskewed coords) and sample linear RGB!
        var rebateRectsPx: [(Int, Int, Int, Int)] = []
        if let b = rL.band, b.end - b.start >= 2 { rebateRectsPx.append((bx0 + b.start, py0, bx0 + b.end, py1)) }
        if let b = rR.band, b.end - b.start >= 2 { rebateRectsPx.append((bx1 - b.end, py0, bx1 - b.start, py1)) }
        if let b = rT.band, b.end - b.start >= 2 { rebateRectsPx.append((px0, by0 + b.start, px1, by0 + b.end)) }
        if let b = rB.band, b.end - b.start >= 2 { rebateRectsPx.append((px0, by1 - b.end, px1, by1 - b.start)) }

        let rebateBase = sampleRebateStrips(rebateRectsPx, rotR: rotR, rotG: rotG, rotB: rotB,
                                            w: w, isOrangeFilm: isOrangeFilm)
        let cleanFilmBase = sampleCleanFilmBase(
            rotR: rotR, rotG: rotG, rotB: rotB, rotMax: rotMax, rotRB: rotRB,
            w: w, h: h, filmPx: filmPx, windowPx: windowPx,
            hasDarkHolder: hasDarkHolder, darkThr: darkThr, isOrangeFilm: isOrangeFilm
        )

        // Select boundary-aware film base:
        // 1. When bare-backlight slivers or a bright surround were removed:
        //    prefer an isolated clear rebate strip (`rebateBase`), else `cleanFilmBase`.
        // 2. When no bare-light trim was needed:
        //    keep the legacy histogram estimator (`legacyEstimatedFilmBase`), guarded against
        //    picking a dense picture plateau (e.g. sky) when a brighter clean rebate exists.
        let legacyBase = ApproximateNegativeScan.legacyEstimatedFilmBase(preview: preview)
        let estimatedBase: SIMD3<Float>?
        let baseSource: BaseSource
        if lampTrim.any || hasBrightSurround {
            if let rbSample = rebateBase {
                // Guard against a slightly bevel-dimmed rebate strip: if cleanFilmBase is
                // meaningfully brighter (> 0.08 D) and still orange-masked, trust cleanFilmBase.
                if let cf = cleanFilmBase,
                   meanLog10(cf) - meanLog10(rbSample) > 0.08,
                   (!isOrangeFilm || (log10(max(cf.x, 1e-6)) - log10(max(cf.z, 1e-6))) > 0.25) {
                    estimatedBase = cf
                    baseSource = .cleanFilm
                } else {
                    estimatedBase = rbSample
                    baseSource = .rebateStrip
                }
            } else if let cf = cleanFilmBase {
                estimatedBase = cf
                baseSource = .cleanFilm
            } else {
                estimatedBase = legacyBase
                baseSource = .legacy
            }
        } else if let rbSample = rebateBase, let leg = legacyBase,
                  meanLog10(rbSample) - meanLog10(leg) > 0.12 {
            // Legacy histogram fell onto a dense interior plateau (like a sky) even though a
            // cleaner unobstructed rebate strip sits right beside the picture.
            estimatedBase = rbSample
            baseSource = .rebateStrip
        } else {
            estimatedBase = legacyBase ?? rebateBase ?? cleanFilmBase
            baseSource = legacyBase != nil ? .legacy : (rebateBase != nil ? .rebateStrip : .cleanFilm)
        }

        let winQuad = rectToOrigQuad(windowPx, w: w, h: h, angleDeg: angleDeg)
        let filmQuad = rectToOrigQuad(filmPx, w: w, h: h, angleDeg: angleDeg)
        let picQuad = rectToOrigQuad((px0, py0, px1, py1), w: w, h: h, angleDeg: angleDeg)
        let rebateQuads = rebateRectsPx.map { rectToOrigQuad($0, w: w, h: h, angleDeg: angleDeg) }

        return Result(
            angleDegrees: angleDeg,
            hasDarkHolder: hasDarkHolder,
            hasBrightSurround: hasBrightSurround,
            isOrangeFilm: isOrangeFilm,
            coreRBMedian: coreRBMed,
            windowQuad: winQuad,
            filmQuad: filmQuad,
            pictureQuad: picQuad,
            rebateQuads: rebateQuads,
            lampTrim: lampTrim,
            rebateTrim: rebateTrim,
            grooveTrim: grooveTrim,
            alreadyCropped: alreadyCropped,
            workingWidth: w,
            workingHeight: h,
            rebateBase: rebateBase,
            cleanFilmBase: cleanFilmBase,
            estimatedBase: estimatedBase,
            baseSource: baseSource
        )
    }

    // MARK: - Helpers

    private enum Side { case left, right, top, bottom }

    private static func meanLog10(_ v: SIMD3<Float>) -> Float {
        (log10(max(v.x, 1e-6)) + log10(max(v.y, 1e-6)) + log10(max(v.z, 1e-6))) / 3
    }

    private static func gatherRect(_ plane: [Float], w: Int, x0: Int, x1: Int, y0: Int, y1: Int) -> [Float] {
        guard x1 > x0, y1 > y0 else { return [] }
        var out: [Float] = []
        out.reserveCapacity((x1 - x0) * (y1 - y0))
        for y in y0..<y1 {
            let off = y * w
            for x in x0..<x1 { out.append(plane[off + x]) }
        }
        return out
    }

    private static func percentile(_ values: inout [Float], _ p: Float) -> Float {
        guard !values.isEmpty else { return 0 }
        let idx = max(0, min(values.count - 1, Int((Float(values.count - 1) * p).rounded())))
        return ApproximateNegativeScan.selectNth(&values, idx)
    }

    private static func medianOf(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        var copy = values
        return ApproximateNegativeScan.selectNth(&copy, copy.count / 2)
    }

    private static func longestRun(_ mask: [Bool]) -> (start: Int, end: Int) {
        var best = (start: 0, end: 0)
        var runStart: Int? = nil
        for i in 0..<mask.count {
            if mask[i] {
                if runStart == nil { runStart = i }
            } else if let s = runStart {
                if (i - s) > (best.end - best.start) { best = (s, i) }
                runStart = nil
            }
        }
        if let s = runStart, (mask.count - s) > (best.end - best.start) {
            best = (s, mask.count)
        }
        return best
    }

    private static func colShare(_ mask: [Bool], w: Int, x: Int, y0: Int, y1: Int) -> Float {
        guard y1 > y0 else { return 0 }
        var cnt = 0
        for y in y0..<y1 where mask[y * w + x] { cnt += 1 }
        return Float(cnt) / Float(y1 - y0)
    }

    private static func rowShare(_ mask: [Bool], w: Int, y: Int, x0: Int, x1: Int) -> Float {
        guard x1 > x0 else { return 0 }
        var cnt = 0
        let off = y * w
        for x in x0..<x1 where mask[off + x] { cnt += 1 }
        return Float(cnt) / Float(x1 - x0)
    }

    private struct Component {
        let mask: [Bool]
        let pixelCount: Int
        let bbox: (x0: Int, y0: Int, x1: Int, y1: Int)
    }

    private static func largestComponent(_ mask: [Bool], w: Int, h: Int) -> Component? {
        let count = w * h
        var labels = [Int32](repeating: 0, count: count)
        var stack: [Int] = []
        stack.reserveCapacity(1024)
        var nextLabel: Int32 = 0
        var bestLabel: Int32 = 0
        var bestCount = 0
        var bestBBox = (x0: w, y0: h, x1: 0, y1: 0)

        for start in 0..<count where mask[start] && labels[start] == 0 {
            nextLabel += 1
            let lbl = nextLabel
            labels[start] = lbl
            stack.removeAll(keepingCapacity: true)
            stack.append(start)
            var size = 0
            var x0 = w, y0 = h, x1 = 0, y1 = 0

            while let idx = stack.popLast() {
                size += 1
                let y = idx / w, x = idx - y * w
                if x < x0 { x0 = x }
                if x + 1 > x1 { x1 = x + 1 }
                if y < y0 { y0 = y }
                if y + 1 > y1 { y1 = y + 1 }

                if x > 0 {
                    let n = idx - 1
                    if mask[n] && labels[n] == 0 { labels[n] = lbl; stack.append(n) }
                }
                if x + 1 < w {
                    let n = idx + 1
                    if mask[n] && labels[n] == 0 { labels[n] = lbl; stack.append(n) }
                }
                if y > 0 {
                    let n = idx - w
                    if mask[n] && labels[n] == 0 { labels[n] = lbl; stack.append(n) }
                }
                if y + 1 < h {
                    let n = idx + w
                    if mask[n] && labels[n] == 0 { labels[n] = lbl; stack.append(n) }
                }
            }
            if size > bestCount {
                bestCount = size
                bestLabel = lbl
                bestBBox = (x0, y0, x1, y1)
            }
        }
        guard bestCount > 0 else { return nil }
        var out = [Bool](repeating: false, count: count)
        for i in 0..<count where labels[i] == bestLabel { out[i] = true }
        return Component(mask: out, pixelCount: bestCount, bbox: bestBBox)
    }

    private static func firstTrueY(_ mask: [Bool], w: Int, h: Int, x: Int, fromBottom: Bool) -> Int? {
        if fromBottom {
            for y in stride(from: h - 1, through: 0, by: -1) where mask[y * w + x] { return y }
        } else {
            for y in 0..<h where mask[y * w + x] { return y }
        }
        return nil
    }

    private static func firstTrueX(_ mask: [Bool], w: Int, y: Int, fromRight: Bool) -> Int? {
        let off = y * w
        if fromRight {
            for x in stride(from: w - 1, through: 0, by: -1) where mask[off + x] { return x }
        } else {
            for x in 0..<w where mask[off + x] { return x }
        }
        return nil
    }

    private static func linearFit(xs: [Float], ys: [Float]) -> (slope: Float, intercept: Float)? {
        let n = Float(xs.count)
        guard n >= 2 else { return nil }
        var sx: Float = 0, sy: Float = 0, sxx: Float = 0, sxy: Float = 0
        for i in 0..<xs.count {
            let x = xs[i], y = ys[i]
            sx += x; sy += y; sxx += x * x; sxy += x * y
        }
        let denom = n * sxx - sx * sx
        guard abs(denom) > 1e-6 else { return nil }
        let slope = (n * sxy - sx * sy) / denom
        let intercept = (sy - slope * sx) / n
        return (slope, intercept)
    }

    private static func robustLineSlope(xs: [Float], ys: [Float]) -> (slope: Float, mad: Float)? {
        guard xs.count >= 10, let c1 = linearFit(xs: xs, ys: ys) else { return nil }
        let res1 = zip(xs, ys).map { abs($1 - (c1.slope * $0 + c1.intercept)) }
        let mad1 = medianOf(res1)
        let thresh = max(1.8, 3.0 * mad1)
        var ix: [Float] = [], iy: [Float] = []
        for i in 0..<xs.count where res1[i] <= thresh {
            ix.append(xs[i]); iy.append(ys[i])
        }
        guard Float(ix.count) >= Float(xs.count) * 0.65,
              let c2 = linearFit(xs: ix, ys: iy) else { return nil }
        let res2 = zip(ix, iy).map { abs($1 - (c2.slope * $0 + c2.intercept)) }
        return (c2.slope, medianOf(res2))
    }

    /// Bilinear rotation CCW by `angleDeg` around the image center (matching `scipy.ndimage.rotate`).
    /// A positive `angleDeg` (top edge sloping down-to-right CW) is levelled horizontal by CCW rotation.
    private static func rotateBilinear(_ plane: [Float], w: Int, h: Int, angleDeg: Float) -> [Float] {
        var out = [Float](repeating: 0, count: w * h)
        let cx = Float(w - 1) * 0.5, cy = Float(h - 1) * 0.5
        let rad = angleDeg * .pi / 180
        let ca = cos(rad), sa = sin(rad)
        let maxX = Float(w - 1), maxY = Float(h - 1)
        for y in 0..<h {
            let dy = Float(y) - cy
            let rowOff = y * w
            for x in 0..<w {
                let dx = Float(x) - cx
                // Map deskewed destination (dx, dy) back to source via CW (+angleDeg) rotation
                let sx = max(0, min(maxX, cx + dx * ca - dy * sa))
                let sy = max(0, min(maxY, cy + dx * sa + dy * ca))
                let x0 = Int(sx), y0 = Int(sy)
                let x1 = min(w - 1, x0 + 1), y1 = min(h - 1, y0 + 1)
                let fx = sx - Float(x0), fy = sy - Float(y0)
                let v00 = plane[y0 * w + x0], v10 = plane[y0 * w + x1]
                let v01 = plane[y1 * w + x0], v11 = plane[y1 * w + x1]
                let top = v00 + (v10 - v00) * fx
                let bot = v01 + (v11 - v01) * fx
                out[rowOff + x] = top + (bot - top) * fy
            }
        }
        return out
    }

    private static func rectToOrigQuad(_ rect: (Int, Int, Int, Int), w: Int, h: Int, angleDeg: Float) -> Quad {
        let (x0, y0, x1, y1) = rect
        let cx = Float(w - 1) * 0.5, cy = Float(h - 1) * 0.5
        let rad = angleDeg * .pi / 180
        let ca = cos(rad), sa = sin(rad)
        func mapPt(_ px: Int, _ py: Int) -> SIMD2<Float> {
            let dx = Float(px) - cx, dy = Float(py) - cy
            let ox = cx + dx * ca - dy * sa
            let oy = cy + dx * sa + dy * ca
            return SIMD2(ox / Float(w), oy / Float(h))
        }
        return Quad(
            topLeft: mapPt(x0, y0), topRight: mapPt(x1, y0),
            bottomRight: mapPt(x1, y1), bottomLeft: mapPt(x0, y1)
        )
    }

    private static func sliceLine(_ plane: [Float], w: Int, x0: Int, x1: Int, y0: Int, y1: Int,
                                  side: Side, step: Int, trimFrac: Float) -> [Float] {
        switch side {
        case .left, .right:
            let x = (side == .left) ? (x0 + step) : (x1 - 1 - step)
            let h = y1 - y0
            let a = y0 + Int(Float(h) * trimFrac), b = y1 - Int(Float(h) * trimFrac)
            guard b > a else { return [] }
            var out: [Float] = []
            out.reserveCapacity(b - a)
            for y in a..<b { out.append(plane[y * w + x]) }
            return out
        case .top, .bottom:
            let y = (side == .top) ? (y0 + step) : (y1 - 1 - step)
            let rw = x1 - x0
            let a = x0 + Int(Float(rw) * trimFrac), b = x1 - Int(Float(rw) * trimFrac)
            guard b > a else { return [] }
            var out: [Float] = []
            out.reserveCapacity(b - a)
            let off = y * w
            for x in a..<b { out.append(plane[off + x]) }
            return out
        }
    }

    private static func sideSpan(x0: Int, x1: Int, y0: Int, y1: Int, side: Side) -> Int {
        switch side {
        case .left, .right: return x1 - x0
        case .top, .bottom: return y1 - y0
        }
    }

    private static func stepPastHolderGroove(_ rotMax: [Float], w: Int,
                                             x0: Int, x1: Int, y0: Int, y1: Int,
                                             side: Side, grooveThr: Float, coreMP05: Float) -> Int {
        let span = sideSpan(x0: x0, x1: x1, y0: y0, y1: y1, side: side)
        let lim = min(span / 4, max(3, Int(Float(span) * 0.055)))
        guard lim + 2 < span else { return 0 }
        var med = [Float](repeating: 0, count: lim + 2)
        for k in 0..<(lim + 2) {
            med[k] = medianOf(sliceLine(rotMax, w: w, x0: x0, x1: x1, y0: y0, y1: y1,
                                        side: side, step: k, trimFrac: 1.0 / 6.0))
        }
        var k = 0
        for i in 0..<lim where med[i] < grooveThr { k = i + 1 }
        while k < lim && (med[k + 1] - med[k]) > 0.04 && med[k] < coreMP05 { k += 1 }
        return k
    }

    private static func trimLampSide(
        rotR: [Float], rotG: [Float], rotB: [Float], rotY: [Float], rotRB: [Float],
        w: Int, x0: Int, x1: Int, y0: Int, y1: Int, side: Side,
        maxPx: Int, hasDarkHolder: Bool, isOrangeFilm: Bool,
        coreRBP10: Float, coreYP50: Float, coreYP98: Float, coreBP98: Float
    ) -> Int {
        let span = sideSpan(x0: x0, x1: x1, y0: y0, y1: y1, side: side)
        let limit = min(maxPx, span / 3)
        guard limit > 0 else { return 0 }
        var cut = 0
        var started = false
        var nonLampLead = 0

        for k in 0..<limit {
            var ys = sliceLine(rotY, w: w, x0: x0, x1: x1, y0: y0, y1: y1, side: side, step: k, trimFrac: 0.10)
            var rbs = sliceLine(rotRB, w: w, x0: x0, x1: x1, y0: y0, y1: y1, side: side, step: k, trimFrac: 0.10)
            var rs = sliceLine(rotR, w: w, x0: x0, x1: x1, y0: y0, y1: y1, side: side, step: k, trimFrac: 0.10)
            var gs = sliceLine(rotG, w: w, x0: x0, x1: x1, y0: y0, y1: y1, side: side, step: k, trimFrac: 0.10)
            var bs = sliceLine(rotB, w: w, x0: x0, x1: x1, y0: y0, y1: y1, side: side, step: k, trimFrac: 0.10)
            guard !ys.isEmpty else { break }

            let ym = percentile(&ys, 0.50)
            let yiqr = percentile(&ys, 0.85) - percentile(&ys, 0.15)
            let rbm = percentile(&rbs, 0.50)
            let rbP85 = percentile(&rbs, 0.85)
            let rbIQR = rbP85 - percentile(&rbs, 0.15)
            let rm = percentile(&rs, 0.50), gm = percentile(&gs, 0.50), bm = percentile(&bs, 0.50)
            let rgbMean = (rm + gm + bm) / 3
            let ndev = max(abs(rm - rgbMean), max(abs(gm - rgbMean), abs(bm - rgbMean)))

            let bareLamp: Bool
            if isOrangeFilm {
                let uniformlyNeutral = rbm < 0.16 && rbP85 < 0.20 && rbIQR < 0.22
                if !uniformlyNeutral {
                    bareLamp = false
                } else if bm > coreBP98 + 0.14 || ym > coreYP98 + 0.06 {
                    bareLamp = true
                } else if rbm < 0.12 && ndev < 0.14 && ym > coreYP50 - 0.15 {
                    bareLamp = true
                } else {
                    bareLamp = false
                }
            } else {
                // On B&W / pre-white-balanced scans without an orange mask, a flat edge +0.15 D
                // brighter than the picture is clear film rebate, not bare lamp. Only trim bare
                // lamp inside a dark holder where bare light jumps sharply (> +0.30 D) past film.
                bareLamp = hasDarkHolder && (ym > coreYP98 + 0.30) && (yiqr < 0.08)
            }

            if bareLamp {
                started = true
                cut = k + 1
            } else if started {
                if isOrangeFilm && rbm < min(0.42, coreRBP10 - 0.05) {
                    cut = k + 1
                } else if k - cut >= 2 {
                    break
                }
            } else {
                if ym < coreYP50 - 0.35 && k < 10 { continue }
                if isOrangeFilm && rbP85 < 0.32 && k < 8 { continue }
                nonLampLead += 1
                if nonLampLead >= 3 { break }
            }
        }
        return cut > 0 ? min(cut + 1, limit) : 0
    }

    private static func trimBevelSide(_ rotY: [Float], w: Int, x0: Int, x1: Int, y0: Int, y1: Int,
                                      side: Side, fP10: Float) -> Int {
        let span = sideSpan(x0: x0, x1: x1, y0: y0, y1: y1, side: side)
        let lim = min(span / 6, max(2, Int(Float(span) * 0.035)))
        guard lim + 2 < span else { return 0 }
        var med = [Float](repeating: 0, count: lim + 3)
        for k in 0..<(lim + 3) {
            med[k] = medianOf(sliceLine(rotY, w: w, x0: x0, x1: x1, y0: y0, y1: y1,
                                        side: side, step: k, trimFrac: 1.0 / 6.0))
        }
        var k = 0
        while k < lim && (med[k] < fP10 - 0.25 || (med[k + 1] - med[k]) > 0.025) { k += 1 }
        if k > 0 && k < lim && (med[k + 1] - med[k]) > 0.012 { k += 1 }
        return k
    }

    private static func detectRebateSide(
        _ rotY: [Float], w: Int, x0: Int, x1: Int, y0: Int, y1: Int, side: Side,
        baseY: Float, hadLampSide: Bool, maxFrac: Float
    ) -> (trim: Int, band: (start: Int, end: Int)?, strength: Float) {
        let span = sideSpan(x0: x0, x1: x1, y0: y0, y1: y1, side: side)
        let lim = min(span / 4, max(4, Int(Float(span) * maxFrac)))
        let total = min(span, lim + 6)
        guard total >= 6 else { return (0, nil, 0) }

        var med = [Float](repeating: 0, count: total)
        var p20 = [Float](repeating: 0, count: total)
        var iqr = [Float](repeating: 0, count: total)
        var isFlatBright = [Bool](repeating: false, count: total)

        for k in 0..<total {
            var seg = sliceLine(rotY, w: w, x0: x0, x1: x1, y0: y0, y1: y1,
                                side: side, step: k, trimFrac: 0.14)
            guard !seg.isEmpty else { return (0, nil, 0) }
            let m = percentile(&seg, 0.50)
            let q20 = percentile(&seg, 0.20)
            let q80 = percentile(&seg, 0.80)
            let spread = q80 - q20
            med[k] = m; p20[k] = q20; iqr[k] = spread
            isFlatBright[k] = (m >= baseY - 0.13) && (q20 >= baseY - 0.20) && (spread < 0.065)
        }

        // Case A: Thin bright rebate ridge (1-4 px wide right inside a tight holder)
        let peakSpan = min(5, lim)
        var peakI = 0
        for i in 1..<peakSpan where med[i] > med[peakI] { peakI = i }
        let peakVal = med[peakI]
        let followedByFlat = (peakI + 2 < total) && isFlatBright[peakI + 1] && isFlatBright[peakI + 2]
        if peakI <= 3 && peakVal >= baseY - 0.24 && !followedByFlat {
            let afterEnd = min(total, peakI + 5)
            if afterEnd > peakI + 2 {
                var afterMin = Float.greatestFiniteMagnitude
                for i in (peakI + 1)..<afterEnd { afterMin = min(afterMin, med[i]) }
                let drop = peakVal - afterMin
                let allFlat = (0...min(peakI + 1, total - 1)).allSatisfy { isFlatBright[$0] }
                if drop >= 0.09 && !allFlat {
                    var k = peakI + 1
                    while k < min(lim, peakI + 5) && (k + 1 < total) && (med[k] - med[k + 1]) > 0.025 {
                        k += 1
                    }
                    return (k + 1, (max(0, peakI - 1), peakI + 1), drop)
                }
            }
        }

        // Case B: Flat bright rebate strip starting at index 0 or 1
        let startIdx = isFlatBright[0] ? 0 : (isFlatBright[1] ? 1 : -1)
        guard startIdx >= 0 else { return (0, nil, 0) }

        var k = startIdx
        while k < lim && isFlatBright[k] { k += 1 }
        guard k - startIdx > 0 else { return (0, nil, 0) }

        if k >= lim {
            var bestI = 0, bestDiff: Float = -Float.greatestFiniteMagnitude
            for i in 0..<(lim - 2) {
                let d = med[i] - med[i + 2]
                if d > bestDiff { bestDiff = d; bestI = i }
            }
            if bestDiff >= 0.06 && iqr[bestI] < 0.045 {
                return (bestI + 2, (startIdx, bestI + 1), bestDiff)
            }
            return (0, nil, 0)
        }

        let rebMed = medianOf(Array(med[startIdx..<k]))
        let rebIQR = medianOf(Array(iqr[startIdx..<k]))
        let afterMedEnd = min(total, k + 5)
        let afterIQREnd = min(total, k + 6)
        guard afterMedEnd > k + 1, afterIQREnd > k + 1 else { return (0, nil, 0) }
        let afterMed = medianOf(Array(med[(k + 1)..<afterMedEnd]))
        var afterIQRs = Array(iqr[(k + 1)..<afterIQREnd])
        let afterIQR = percentile(&afterIQRs, 0.75)
        let stepDrop = rebMed - afterMed
        let iqrJump = afterIQR - rebIQR

        let dropFloor: Float = hadLampSide ? 0.05 : 0.07
        let okEdge = (stepDrop >= dropFloor)
            || (rebIQR < 0.03 && stepDrop >= 0.04 && iqrJump >= 0.05)
            || (rebIQR < 0.025 && afterIQR >= 0.14)
        guard okEdge else { return (0, nil, 0) }

        var cut = k + 1
        while cut < min(lim, k + 3) && cut < total && (med[cut - 1] - med[cut]) > 0.03 {
            cut += 1
        }
        return (cut, (startIdx, k), max(stepDrop, iqrJump))
    }

    private static func sampleRebateStrips(
        _ rects: [(Int, Int, Int, Int)],
        rotR: [Float], rotG: [Float], rotB: [Float],
        w: Int, isOrangeFilm: Bool
    ) -> SIMD3<Float>? {
        guard !rects.isEmpty else { return nil }
        var best: SIMD3<Float>? = nil
        var bestMean: Float = -Float.greatestFiniteMagnitude
        for (x0, y0, x1, y1) in rects {
            // Trim 10% off the long axis of each strip to avoid corner bevels
            let sw = x1 - x0, sh = y1 - y0
            let rx0 = sw > sh ? x0 + sw / 10 : x0
            let rx1 = sw > sh ? x1 - sw / 10 : x1
            let ry0 = sh >= sw ? y0 + sh / 10 : y0
            let ry1 = sh >= sw ? y1 - sh / 10 : y1
            guard rx1 > rx0, ry1 > ry0 else { continue }
            var rs = gatherRect(rotR, w: w, x0: rx0, x1: rx1, y0: ry0, y1: ry1)
            var gs = gatherRect(rotG, w: w, x0: rx0, x1: rx1, y0: ry0, y1: ry1)
            var bs = gatherRect(rotB, w: w, x0: rx0, x1: rx1, y0: ry0, y1: ry1)
            guard !rs.isEmpty else { continue }
            let lr = percentile(&rs, 0.50), lg = percentile(&gs, 0.50), lb = percentile(&bs, 0.50)
            if isOrangeFilm && (lr - lb) < 0.20 { continue }
            let m = (lr + lg + lb) / 3
            if m > bestMean {
                bestMean = m
                best = SIMD3(pow(10, lr), pow(10, lg), pow(10, lb))
            }
        }
        return best
    }

    private static func sampleCleanFilmBase(
        rotR: [Float], rotG: [Float], rotB: [Float], rotMax: [Float], rotRB: [Float],
        w: Int, h: Int,
        filmPx: (Int, Int, Int, Int), windowPx: (Int, Int, Int, Int),
        hasDarkHolder: Bool, darkThr: Float?, isOrangeFilm: Bool
    ) -> SIMD3<Float>? {
        let (fx0, fy0, fx1, fy1) = filmPx
        let (_, wy0, _, wy1) = windowPx
        var items: [(index: Int, key: Double)] = []
        items.reserveCapacity((fx1 - fx0) * (fy1 - fy0))

        for y in fy0..<fy1 {
            let off = y * w
            for x in fx0..<fx1 {
                let i = off + x
                if isOrangeFilm && rotRB[i] < 0.22 { continue }
                let sum = Double(rotR[i]) + Double(rotG[i]) + Double(rotB[i])
                items.append((i, sum))
            }
        }

        // Inside a dark holder on orange film, also allow clear orange film visible through DX /
        // sprocket slits outside the main window (excluding the trimmed bare-lamp side strips).
        if hasDarkHolder, isOrangeFilm, let thr = darkThr {
            for y in 0..<h where y < wy0 || y >= wy1 {
                let off = y * w
                for x in fx0..<fx1 {
                    let i = off + x
                    if rotMax[i] > thr && rotRB[i] >= 0.30 && rotRB[i] <= 1.15 {
                        let sum = Double(rotR[i]) + Double(rotG[i]) + Double(rotB[i])
                        items.append((i, sum))
                    }
                }
            }
        }

        guard !items.isEmpty else { return nil }
        let k = max(1, items.count / 200)
        ApproximateNegativeScan.partitionTopK(&items, k: k, descending: true)
        var rs = [Float](repeating: 0, count: k)
        var gs = [Float](repeating: 0, count: k)
        var bs = [Float](repeating: 0, count: k)
        for j in 0..<k {
            let idx = items[j].index
            rs[j] = rotR[idx]; gs[j] = rotG[idx]; bs[j] = rotB[idx]
        }
        let mid = k / 2
        let lr = ApproximateNegativeScan.selectNth(&rs, mid)
        let lg = ApproximateNegativeScan.selectNth(&gs, mid)
        let lb = ApproximateNegativeScan.selectNth(&bs, mid)
        return SIMD3(pow(10, lr), pow(10, lg), pow(10, lb))
    }
}
