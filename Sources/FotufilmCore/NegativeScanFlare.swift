import Foundation

/// A scan's stray light: what the lens and the room add to every sample alike. A reading takes
/// it off before a density is read (`ApproximateNegativeScan.flare`), since left in it reads the
/// densest film thinner than it is. It is set as a share of the frame's light, or measured from
/// the holder where the scan shows one, which passes no light of its own.
extension ApproximateNegativeScan {
    /// The shares of a frame's average light a scan's stray light can be set to.
    public static let flareShares: ClosedRange<Float> = 0...0.02

    /// The framed picture's average light, linear scan RGB: the mean over the central 80%,
    /// which keeps the holder out, of the samples that are numbers, none counted under zero.
    /// Nil for a frame too small to read.
    public static func frameLight(preview: ImageBuffer) -> SIMD3<Float>? {
        guard preview.width >= 2, preview.height >= 2 else { return nil }
        let mx = preview.width / 10, my = preview.height / 10
        let p0 = preview.planes[0], p1 = preview.planes[1], p2 = preview.planes[2]
        var sum0 = 0.0, sum1 = 0.0, sum2 = 0.0
        var count = 0
        for y in my..<(preview.height - my) {
            let row = y * preview.width
            for x in mx..<(preview.width - mx) {
                let i = row + x
                let r = p0[i], g = p1[i], b = p2[i]
                guard r.isFinite && g.isFinite && b.isFinite else { continue }
                sum0 += Double(r > 0 ? r : 0)
                sum1 += Double(g > 0 ? g : 0)
                sum2 += Double(b > 0 ? b : 0)
                count += 1
            }
        }
        guard count >= 16 else { return nil }
        let inv = 1.0 / Double(count)
        return SIMD3<Float>(Float(sum0 * inv), Float(sum1 * inv), Float(sum2 * inv))
    }

    /// The stray light of a whole scan that shows its holder, linear scan RGB: what its
    /// holder shows (`holderLight`), no more than the largest share of the scan's middle's
    /// average light a scan's is set to. Nil where no holder shows, or it shows no light.
    public static func strayLight(border: SIMD3<Float>, preview: ImageBuffer) -> SIMD3<Float>? {
        holder(border: border, preview: preview)?.stray
    }

    /// The light a whole scan's holder shows, linear scan RGB, which passes none of its own.
    /// The holder is taken to be in view only where the darkest twentieth of the scan lies
    /// around its edge, is even to within a stop, and is darker than the densest film in the
    /// scan's middle by a stop or more in every channel: a dense sky or a lamp at the picture's
    /// edge is none of these. Its light is that twentieth's lower quartile. Nil where no holder
    /// shows, or the holder shows no light.
    public static func holderLight(border: SIMD3<Float>, preview: ImageBuffer) -> SIMD3<Float>? {
        holder(border: border, preview: preview)?.light
    }

    /// A framed picture with the scan's holder left out, for what a reading measures of the
    /// frame: its densest end, which times the print, would otherwise be the holder's, where a
    /// scan shows much of one. A pixel is the holder's where its density over `border`, the mean
    /// of its channels', is past `limit` (`holder(border:preview:)`), or it passes no light, or
    /// it lies beside one that is; it is made no number, which the measures pass over.
    public static func withoutHolder(_ preview: ImageBuffer, border: SIMD3<Float>,
                                     limit: Float) -> ImageBuffer {
        let width = preview.width, height = preview.height
        let n = preview.pixelCount
        let p0 = preview.planes[0], p1 = preview.planes[1], p2 = preview.planes[2]
        let prodThreshold = Double(border.x) * Double(border.y) * Double(border.z)
            * pow(10.0, -3.0 * Double(limit))
        var holder = [UInt8](repeating: 0, count: n)
        for i in 0..<n {
            let r = p0[i], g = p1[i], b = p2[i]
            let isFilm = r.isFinite && r > 0 && g.isFinite && g > 0 && b.isFinite && b > 0
                && (Double(r) * Double(g) * Double(b)) >= prodThreshold
            if !isFilm { holder[i] = 1 }
        }
        // The holder's edge is blurred into the film beside it: those pixels read denser than
        // any film and off its colour, so the holder is grown over them, by a hundredth of the
        // frame's long edge. O(W*H) sliding-window separable dilation.
        let reach = max(2, max(width, height) / holderEdge)
        var across = [UInt8](repeating: 0, count: n)
        for y in 0..<height {
            let row = y * width
            var cnt = 0
            let initTo = min(width - 1, reach)
            for x in 0...initTo { cnt += Int(holder[row + x]) }
            for x in 0..<width {
                if cnt > 0 { across[row + x] = 1 }
                let leave = x - reach
                if leave >= 0 { cnt -= Int(holder[row + leave]) }
                let enter = x + reach + 1
                if enter < width { cnt += Int(holder[row + enter]) }
            }
        }
        var film = preview
        for x in 0..<width {
            var cnt = 0
            let initTo = min(height - 1, reach)
            for y in 0...initTo { cnt += Int(across[y * width + x]) }
            for y in 0..<height {
                if cnt > 0 {
                    let idx = y * width + x
                    film.planes[0][idx] = .nan
                    film.planes[1][idx] = .nan
                    film.planes[2][idx] = .nan
                }
                let leave = y - reach
                if leave >= 0 { cnt -= Int(across[leave * width + x]) }
                let enter = y + reach + 1
                if enter < height { cnt += Int(across[enter * width + x]) }
            }
        }
        return film
    }

    /// The frame's long edge over how far a holder is grown past its limit.
    static let holderEdge = 100

    /// Both of the above from one look at the scan, and where the holder ends: `limit` is the
    /// density over the clear film, the mean of a pixel's channels', past which a pixel is the
    /// holder's. A holder's light is uneven and its edge is blurred into the film's, so the
    /// limit is where the fewest pixels lie between the densest film in the scan's middle and
    /// the holder: film denser than the middle's, a sky at the picture's edge, stays film.
    public static func holder(border: SIMD3<Float>, preview: ImageBuffer)
        -> (light: SIMD3<Float>, stray: SIMD3<Float>, limit: Float)? {
        let width = preview.width, height = preview.height
        guard width >= 16, height >= 16,
              border.x.isFinite && border.x > 0 && border.y.isFinite && border.y > 0
                  && border.z.isFinite && border.z > 0 else { return nil }
        let p0 = preview.planes[0], p1 = preview.planes[1], p2 = preview.planes[2]
        let invB0 = 1 / border.x, invB1 = 1 / border.y, invB2 = 1 / border.z
        // Each pixel that is a number, with the light it passes as shares of the clear film's.
        var pixels: [(index: Int, key: Double)] = []
        pixels.reserveCapacity(preview.pixelCount)
        for i in 0..<preview.pixelCount {
            let r = p0[i], g = p1[i], b = p2[i]
            guard r.isFinite && g.isFinite && b.isFinite else { continue }
            let cr = r > 0 ? r : 0, cg = g > 0 ? g : 0, cb = b > 0 ? b : 0
            pixels.append((i, Double(cr * invB0 + cg * invB1 + cb * invB2)))
        }
        guard pixels.count >= 320 else { return nil }
        let mx = width / 5, my = height / 5
        let count = max(16, pixels.count / 20)
        partitionTopK(&pixels, k: count, descending: false)
        // Sort only the darkest 5% slice (`count` items) to read low/high quantiles cleanly.
        var dark = Array(pixels[0..<count])
        dark.sort { $0.key < $1.key || ($0.key == $1.key && $0.index < $1.index) }
        // Around the edge, and even.
        var outside = 0
        for item in dark {
            let x = item.index % width, y = item.index / width
            if !(x >= mx && x < width - mx && y >= my && y < height - my) { outside += 1 }
        }
        guard outside * 5 >= count * 4 else { return nil }
        let low = Float(dark[(count - 1) / 10].key)
        let high = Float(dark[(count - 1) * 9 / 10].key)
        guard low > 0, high <= 2 * low else { return nil }
        // Darker than any film in the middle.
        let midCap = max(0, (height - 2 * my) * (width - 2 * mx))
        var mid0: [Float] = [], mid1: [Float] = [], mid2: [Float] = []
        mid0.reserveCapacity(midCap); mid1.reserveCapacity(midCap); mid2.reserveCapacity(midCap)
        var sum0 = 0.0, sum1 = 0.0, sum2 = 0.0
        for y in my..<(height - my) {
            let row = y * width
            for x in mx..<(width - mx) {
                let i = row + x
                let r = p0[i], g = p1[i], b = p2[i]
                guard r.isFinite && g.isFinite && b.isFinite else { continue }
                let cr = r > 0 ? r : 0, cg = g > 0 ? g : 0, cb = b > 0 ? b : 0
                mid0.append(cr); mid1.append(cg); mid2.append(cb)
                sum0 += Double(cr); sum1 += Double(cg); sum2 += Double(cb)
            }
        }
        guard mid0.count >= 16 else { return nil }
        var light = SIMD3<Float>.zero, stray = SIMD3<Float>.zero, densest = SIMD3<Float>.zero
        var darkVals = [Float](repeating: 0, count: count)
        let darkQ = (count - 1) / 4
        let midQ = (mid0.count - 1) / 1000
        let midSums = [sum0, sum1, sum2]
        let midCountF = Float(mid0.count)
        for c in 0..<3 {
            let plane = preview.planes[c]
            for j in 0..<count {
                let v = plane[dark[j].index]
                darkVals[j] = v > 0 ? v : 0
            }
            let holder = selectNth(&darkVals, darkQ)
            let dVal: Float
            switch c {
            case 0: dVal = selectNth(&mid0, midQ)
            case 1: dVal = selectNth(&mid1, midQ)
            default: dVal = selectNth(&mid2, midQ)
            }
            densest[c] = dVal
            guard holder * 2 <= dVal else { return nil }
            let mean = Float(midSums[c]) / midCountF
            light[c] = holder
            stray[c] = min(holder, flareShares.upperBound * mean)
        }
        guard light.min() > 0, densest.min() > 0 else { return nil }
        // The fewest pixels between the middle's densest film and the holder.
        let borderProd = Double(border.x) * Double(border.y) * Double(border.z)
        let invBorderProd = 1.0 / borderProd
        let from = Float(-log10(Double(densest.x) * Double(densest.y) * Double(densest.z) * invBorderProd) / 3.0)
        let to = Float(-log10(Double(light.x) * Double(light.y) * Double(light.z) * invBorderProd) / 3.0)
        let bins = Int((to - from) / holderBin)
        guard bins >= 2 else { return (light, stray, (from + to) / 2) }
        // Only pixels whose density falls in [from, to) affect the histogram (~1% of pixels).
        let maxProd = borderProd * pow(10.0, -3.0 * Double(from))
        let minProd = borderProd * pow(10.0, -3.0 * Double(to))
        var counts = [Float](repeating: 0, count: bins)
        let invBin = 1.0 / Double(holderBin)
        for i in 0..<preview.pixelCount {
            let r = p0[i], g = p1[i], b = p2[i]
            guard r.isFinite && r > 0 && g.isFinite && g > 0 && b.isFinite && b > 0 else { continue }
            let prod = Double(r) * Double(g) * Double(b)
            if prod > maxProd || prod < minProd { continue }
            let d = -log10(prod * invBorderProd) / 3.0
            let bin = Int(((d - Double(from)) * invBin).rounded(.down))
            if bin >= 0, bin < bins { counts[bin] += 1 }
        }
        let smoothed = counts.indices.map { i in
            (counts[max(i - 1, 0)] + 2 * counts[i] + counts[min(i + 1, bins - 1)]) / 4
        }
        // The middle of the widest stretch as empty as the emptiest step, preferring a valley
        // separated from the film's dense tail (`lowerBound > 0`) when a secondary chamfer/DX bump
        // splits the gap, so dense highlights at the picture's edge stay on the film's side.
        let empty = (smoothed.min() ?? 0) + Float(preview.pixelCount) * 0.0005
        var best = 0..<1, run: Range<Int>? = nil
        for i in 0...bins {
            if i < bins, smoothed[i] <= empty {
                run = (run?.lowerBound ?? i)..<(i + 1)
            } else if let ended = run {
                let better = smoothed[best.lowerBound] > empty
                    || (best.lowerBound == 0 && ended.lowerBound > 0 && ended.count >= max(2, best.count / 2))
                    || (!(best.lowerBound > 0 && ended.lowerBound == 0) && ended.count > best.count)
                if better { best = ended }
                run = nil
            }
        }
        return (light, stray, from + Float(best.lowerBound + best.upperBound) / 2 * holderBin)
    }

    /// The width, in density, of the steps the holder's limit is looked for in.
    static let holderBin: Float = 0.05
}
