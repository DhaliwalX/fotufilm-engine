import Foundation

/// How steep a roll's records read against each other, from its pictures' tonal steps.
///
/// Light falling off across a surface, or a shadow lying on it, changes the exposure of every
/// record alike whatever the surface's colour. Across such a step each record's density rises by
/// its own contrast, so over a frame's many steps the rises of red and blue per unit of green
/// say how steep the records read against each other. Steps between surfaces of different
/// colours scatter around that without leaning one way, and unlike a frame's levels the steps
/// carry nothing of the light's own colour. Development, the film's age and what is assumed of
/// the scanning light all move this, and none of them changes along a roll.
extension ApproximateNegativeScan {
    /// How many steps a frame needs before its rises are told from them.
    static let tonalStepCount = 256
    /// How far green differs across a step, in density.
    static let tonalStep: Float = 0.1
    /// The green density over the clear film both ends of a step have: under it the film is on
    /// its toe, where each record rises by less than its contrast and by its own share of it,
    /// and a frame of shadows reads red steeper than green on a film where it is flatter.
    static let tonalFloor: Float = 0.3

    /// How red and blue rise per unit of green across the framed picture's tonal steps, in the
    /// scan channels' densities over `border`: the medians over pairs of pixels a little apart
    /// in the central 80% whose green differs by `tonalStep` or more, both `tonalFloor` or more
    /// over the clear film. Nil for a frame with too few steps to tell.
    public static func tonalSlopes(border: SIMD3<Float>, preview: ImageBuffer) -> SIMD2<Float>? {
        guard preview.width >= 2, preview.height >= 2,
              border.x.isFinite && border.x > 0 && border.y.isFinite && border.y > 0
                  && border.z.isFinite && border.z > 0 else { return nil }
        let mx = preview.width / 10, my = preview.height / 10
        let width = preview.width - 2 * mx, height = preview.height - 2 * my
        let gridCount = width * height
        var d0 = [Float](repeating: .nan, count: gridCount)
        var d1 = [Float](repeating: .nan, count: gridCount)
        var d2 = [Float](repeating: .nan, count: gridCount)
        let p0 = preview.planes[0], p1 = preview.planes[1], p2 = preview.planes[2]
        let invB0 = 1 / border.x, invB1 = 1 / border.y, invB2 = 1 / border.z
        let srcW = preview.width
        for y in 0..<height {
            let srcRow = (y + my) * srcW + mx
            let dstRow = y * width
            for x in 0..<width {
                let si = srcRow + x
                let r = p0[si], g = p1[si], b = p2[si]
                if r.isFinite && r > 0 && g.isFinite && g > 0 && b.isFinite && b > 0 {
                    let di = dstRow + x
                    d0[di] = -log10(r * invB0)
                    d1[di] = -log10(g * invB1)
                    d2[di] = -log10(b * invB2)
                }
            }
        }
        return tonalSlopesFromGrid(d0: d0, d1: d1, d2: d2, width: width, height: height,
                                   previewLongEdge: max(preview.width, preview.height))
    }

    static func tonalSlopesFromGrid(d0: [Float], d1: [Float], d2: [Float],
                                    width: Int, height: Int,
                                    previewLongEdge: Int) -> SIMD2<Float>? {
        // Far enough apart to span an edge the preview has softened.
        let apart = max(1, previewLongEdge / 170)
        var red: [Float] = [], blue: [Float] = []
        red.reserveCapacity(width * height / 2)
        blue.reserveCapacity(width * height / 2)
        @inline(__always)
        func step(_ from: Int, _ to: Int) {
            let g0 = d1[from], g1 = d1[to]
            let green = g1 - g0
            guard abs(green) >= tonalStep && (g0 < g1 ? g0 : g1) >= tonalFloor else { return }
            let invG = 1 / green
            let rr = (d0[to] - d0[from]) * invG
            let br = (d2[to] - d2[from]) * invG
            guard rr.isFinite && br.isFinite else { return }
            red.append(rr)
            blue.append(br)
        }
        for y in 0..<height {
            let row = y * width
            let hasDown = y + apart < height
            let downRow = (y + apart) * width
            for x in 0..<width {
                let idx = row + x
                if x + apart < width { step(idx, idx + apart) }
                if hasDown { step(idx, downRow + x) }
            }
        }
        guard red.count >= tonalStepCount else { return nil }
        return SIMD2(selectNth(&red, red.count / 2), selectNth(&blue, blue.count / 2))
    }

    /// How far a roll's steepness moves a record's gain.
    public static let contrastRange: ClosedRange<Float> = 0.7...1.5

    /// The gains that make red and blue as steep against green as `stock`'s own grey scale,
    /// from how they rise across a roll's tonal steps (`slopes`, in the scan channels'
    /// densities) and what each record reads from the channels (`weights`). Held inside
    /// `contrastRange`; one for a black-and-white film, or rises that read no record.
    static func contrast(stock: FilmStock, weights: [SIMD3<Float>],
                         slopes: SIMD2<Float>) -> SIMD3<Float> {
        guard !stock.isMonochrome, let film = greyRise(stock) else { return .one }
        let read = NegativeScanCrosstalk.apply(weights, SIMD3(slopes.x, 1, slopes.y))
        var gains = SIMD3<Float>.one
        guard read.y.isFinite, read.y > 0 else { return gains }
        for record in [0, 2] where read[record].isFinite && read[record] > 0 {
            gains[record] = min(max((film[record] / film.y) / (read[record] / read.y),
                                    contrastRange.lowerBound), contrastRange.upperBound)
        }
        return gains
    }

    /// How far each record's density rises along the film's grey scale between the exposures
    /// that put green 0.2 and 1.2 over its base, where a picture's steps lie. Nil for a film
    /// too flat to have that span.
    static func greyRise(_ stock: FilmStock) -> SIMD3<Float>? {
        greySpan(stock)?.rise
    }

    /// How steep each record's straight line is: its rise along the film's grey scale
    /// (`greyRise`) per unit of log exposure. Nil for a film too flat to have that span.
    static func greySlopes(_ stock: FilmStock) -> SIMD3<Float>? {
        greySpan(stock).map { $0.rise / $0.exposure }
    }

    private static func greySpan(_ stock: FilmStock) -> (rise: SIMD3<Float>, exposure: Float)? {
        let green = stock.curves[1]
        let top = min(1.2, 0.8 * (green.dMax - green.dMin))
        guard top >= 0.5 else { return nil }
        let low = green.logExposure(density: green.dMin + 0.2)
        let high = green.logExposure(density: green.dMin + top)
        let rise = SIMD3((0..<3).map {
            stock.curves[$0].density(logExposure: high) - stock.curves[$0].density(logExposure: low)
        })
        guard (0..<3).allSatisfy({ rise[$0].isFinite && rise[$0] > 0.05 }), high > low else {
            return nil
        }
        return (rise, high - low)
    }
}
