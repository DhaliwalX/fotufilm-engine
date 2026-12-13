import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// How sharp a live-view picture is, as one number that peaks where the lens is focused.
public enum FocusMeasure {
    /// The mean squared difference between pixels two apart, across and down, over the middle
    /// of the picture, relative to its brightness: fine detail raises it, and exposure alone
    /// does not. Differences two apart rather than one pass over the sensor's noise.
    public static func sharpness(luma: UnsafeBufferPointer<UInt8>, width: Int, height: Int,
                                 rowBytes: Int) -> Double {
        // The middle half each way: where the frame of film is, and away from its holder.
        let left = width / 4, right = width - width / 4
        let top = height / 4, bottom = height - height / 4
        guard right - left > 4, bottom - top > 4, luma.count >= rowBytes * (height - 1) + width else {
            return 0
        }
        var energy: UInt64 = 0
        var sum: UInt64 = 0
        for y in top..<(bottom - 2) {
            let row = y * rowBytes, below = (y + 2) * rowBytes
            for x in left..<(right - 2) {
                let pixel = Int(luma[row + x])
                let across = Int(luma[row + x + 2]) - pixel
                let down = Int(luma[below + x]) - pixel
                energy += UInt64(across * across + down * down)
                sum += UInt64(pixel)
            }
        }
        let count = Double((bottom - top - 2) * (right - left - 2))
        let mean = Double(sum) / count
        // Against the square of the brightness, floored so a black frame reads as soft.
        return Double(energy) / count / max(mean * mean, 64) * 1000
    }

    #if canImport(ImageIO)
    /// The sharpness of a JPEG, and its size; nil when it does not decode.
    public static func measure(jpeg: Data) -> (sharpness: Double, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let width = image.width, height = image.height
        guard width > 8, height > 8 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        let sharpness = pixels.withUnsafeBufferPointer {
            self.sharpness(luma: $0, width: width, height: height, rowBytes: width)
        }
        return (sharpness, width, height)
    }
    #endif
}
