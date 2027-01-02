import Foundation

/// The subjects standing in front of a photograph, as a `HostSubjectDetector` labels them for a
/// subject selection (the Mac app's `SubjectMask`).
struct HostSubject {
    /// Instance numbers at the model's resolution, 0 for background, origin top left.
    let labels: [UInt8]
    let width: Int
    let height: Int

    /// How many subjects the detector found.
    var count: Int { Int(labels.max() ?? 0) }

    /// A unit point on the largest subject, as near its middle as it has one.
    var middle: SIMD2<Double>? {
        var sums = [(x: Double, y: Double, count: Double)](repeating: (0, 0, 0), count: count + 1)
        for y in 0..<height {
            for x in 0..<width {
                let label = Int(labels[y * width + x])
                sums[label].x += Double(x); sums[label].y += Double(y); sums[label].count += 1
            }
        }
        guard let largest = (1..<max(sums.count, 2)).filter({ $0 < sums.count && sums[$0].count > 0 })
            .max(by: { sums[$0].count < sums[$1].count }) else { return nil }
        let (cx, cy) = (sums[largest].x / sums[largest].count, sums[largest].y / sums[largest].count)
        var best = (distance: Double.infinity, x: 0, y: 0)
        for y in 0..<height {
            for x in 0..<width where labels[y * width + x] == UInt8(largest) {
                let distance = (Double(x) - cx) * (Double(x) - cx) + (Double(y) - cy) * (Double(y) - cy)
                if distance < best.distance { best = (distance, x, y) }
            }
        }
        return SIMD2((Double(best.x) + 0.5) / Double(width), (Double(best.y) + 0.5) / Double(height))
    }

    /// The subject under a unit point, or every subject when the point is on the background or
    /// there is none, as a 0…1 weight per pixel of a `width` x `height` picture, fitted as the
    /// Mac app's `SubjectMask.fitted` does: the rim moved out (`edge` > 0) or in by up to 0.8% of
    /// the long side, then feathered by up to 0.6% of it.
    func weights(at point: [Double]?, width: Int, height: Int, edge: Double = 0,
                 feather: Double) -> [Float] {
        var chosen: UInt8?
        if let point, point.count == 2 {
            let x = min(max(Int(point[0] * Double(self.width)), 0), self.width - 1)
            let y = min(max(Int(point[1] * Double(self.height)), 0), self.height - 1)
            let label = labels[y * self.width + x]
            chosen = label == 0 ? nil : label
        }
        let mask = labels.map { label -> Float in
            label == 0 ? 0 : (chosen == nil || label == chosen ? 1 : 0)
        }
        var weights = [Float](repeating: 0, count: width * height)
        mask.withUnsafeBufferPointer { mask in
            weights.withUnsafeMutableBufferPointer { out in
                let out = out
                SceneGeometry.concurrent(height) { y in
                    let sy = min(max((Double(y) + 0.5) * Double(self.height) / Double(height) - 0.5, 0),
                                 Double(self.height - 1))
                    for x in 0..<width {
                        let sx = min(max((Double(x) + 0.5) * Double(self.width) / Double(width) - 0.5, 0),
                                     Double(self.width - 1))
                        let ix = Int(sx), iy = Int(sy)
                        let fx = Float(sx - Double(ix)), fy = Float(sy - Double(iy))
                        let nx = min(ix + 1, self.width - 1), ny = min(iy + 1, self.height - 1)
                        let a = mask[iy * self.width + ix], b = mask[iy * self.width + nx]
                        let c = mask[ny * self.width + ix], d = mask[ny * self.width + nx]
                        out[y * width + x] = (a + (b - a) * fx) * (1 - fy) + (c + (d - c) * fx) * fy
                    }
                }
            }
        }
        let long = Double(max(width, height))
        let shift = Int((abs(edge) * long * 0.008).rounded())
        if shift > 0 {
            weights = Self.morphed(weights, width: width, height: height, radius: shift,
                                   grow: edge > 0)
        }
        let radius = Int((feather * long * 0.006).rounded())
        return radius > 0 ? Self.blurred(weights, width: width, height: height, radius: radius) : weights
    }

    /// A square maximum (`grow`) or minimum over `radius`, separable and in constant time per
    /// pixel whatever the radius (van Herk / Gil–Werman), so a full-size export pays no more
    /// than a preview does per pixel.
    private static func morphed(_ values: [Float], width: Int, height: Int, radius: Int,
                                grow: Bool) -> [Float] {
        let pick: (Float, Float) -> Float = grow ? { max($0, $1) } : { min($0, $1) }
        let window = 2 * radius + 1
        func pass(_ input: [Float], horizontal: Bool) -> [Float] {
            var output = input
            let lines = horizontal ? height : width, length = horizontal ? width : height
            input.withUnsafeBufferPointer { input in
                output.withUnsafeMutableBufferPointer { out in
                    let out = out
                    SceneGeometry.concurrent(lines) { line in
                        func at(_ i: Int) -> Int { horizontal ? line * width + i : i * width + line }
                        // The line padded by the radius with its end values, then running
                        // extremes forward and backward within blocks of the window's size.
                        let padded = length + 2 * radius
                        var source = [Float](repeating: 0, count: padded)
                        for i in 0..<padded { source[i] = input[at(min(max(i - radius, 0), length - 1))] }
                        var forward = source, backward = source
                        for i in 1..<padded where i % window != 0 {
                            forward[i] = pick(forward[i - 1], source[i])
                        }
                        for i in stride(from: padded - 2, through: 0, by: -1) where (i + 1) % window != 0 {
                            backward[i] = pick(backward[i + 1], source[i])
                        }
                        for i in 0..<length {
                            out[at(i)] = pick(backward[i], forward[i + 2 * radius])
                        }
                    }
                }
            }
            return output
        }
        return pass(pass(values, horizontal: true), horizontal: false)
    }

    /// Two passes of a separable box, close enough to the Mac app's Gaussian for a feather.
    private static func blurred(_ values: [Float], width: Int, height: Int, radius: Int) -> [Float] {
        func pass(_ input: [Float], horizontal: Bool) -> [Float] {
            var output = input
            let lines = horizontal ? height : width, length = horizontal ? width : height
            input.withUnsafeBufferPointer { input in
                output.withUnsafeMutableBufferPointer { out in
                    let out = out
                    SceneGeometry.concurrent(lines) { line in
                        func at(_ i: Int) -> Int { horizontal ? line * width + i : i * width + line }
                        var sum: Float = 0
                        for i in -radius...radius { sum += input[at(min(max(i, 0), length - 1))] }
                        for i in 0..<length {
                            out[at(i)] = sum / Float(2 * radius + 1)
                            sum += input[at(min(i + radius + 1, length - 1))]
                            sum -= input[at(max(i - radius, 0))]
                        }
                    }
                }
            }
            return output
        }
        var result = values
        for _ in 0..<2 {
            result = pass(pass(result, horizontal: true), horizontal: false)
        }
        return result
    }
}
