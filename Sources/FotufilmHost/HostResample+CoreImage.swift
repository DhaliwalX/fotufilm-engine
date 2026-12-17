#if canImport(CoreImage)
#if canImport(Accelerate)
import Accelerate
#endif
import CoreImage
import Foundation
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

/// High-quality linear-light reduction for host scenes: uses `vImageScale_ARGBFFFF` with
/// `kvImageHighQualityResampling` (bandwidth-scaled Lanczos in linear float32 — alias-free at
/// gentle ratios like `0.75–0.98×` without Gaussian passband blur), falling back to Core Image
/// only if `vImage` is unavailable.
final class CoreImageResampler: HostResampler {
    private let context = CIContext(options: [
        .workingColorSpace: NSNull(), .outputColorSpace: NSNull(),
        .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false,
    ])

    func reduce(_ rgba: [Float], width: Int, height: Int,
                to targetWidth: Int, _ targetHeight: Int) -> [Float]? {
        guard targetWidth <= width, targetHeight <= height,
              max(targetWidth, targetHeight) < max(width, height) else { return nil }
        var reduced = [Float](repeating: 0, count: targetWidth * targetHeight * 4)
        #if canImport(Accelerate)
        let status: vImage_Error = rgba.withUnsafeBytes { srcRaw in
            reduced.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else {
                    return kvImageNullPointerArgument
                }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBase),
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: width * 16
                )
                var dstBuf = vImage_Buffer(
                    data: dstBase,
                    height: vImagePixelCount(targetHeight),
                    width: vImagePixelCount(targetWidth),
                    rowBytes: targetWidth * 16
                )
                return vImageScale_ARGBFFFF(
                    &srcBuf, &dstBuf, nil,
                    vImage_Flags(kvImageHighQualityResampling | kvImageEdgeExtend)
                )
            }
        }
        if status == kvImageNoError {
            reduced.withUnsafeMutableBufferPointer { buf in
                let pixels = targetWidth * targetHeight
                for i in 0..<pixels {
                    let o = i * 4
                    if !buf[o].isFinite { buf[o] = 0 }
                    if !buf[o + 1].isFinite { buf[o + 1] = 0 }
                    if !buf[o + 2].isFinite { buf[o + 2] = 0 }
                    buf[o + 3] = 1
                }
            }
            return reduced
        }
        #endif
        rgba.withUnsafeBytes { source in
            let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: source.baseAddress!),
                            count: width * height * 16, deallocator: .none)
            let image = CIImage(bitmapData: data, bytesPerRow: width * 16,
                                size: CGSize(width: width, height: height),
                                format: .RGBAf, colorSpace: nil)
            let output = ImageResampling.downsample(image,
                                                    longEdge: max(targetWidth, targetHeight))
            let origin = output.extent.origin
            reduced.withUnsafeMutableBytes { target in
                context.render(output.clampedToExtent(), toBitmap: target.baseAddress!,
                               rowBytes: targetWidth * 16,
                               bounds: CGRect(x: origin.x, y: origin.y,
                                              width: CGFloat(targetWidth),
                                              height: CGFloat(targetHeight)),
                               format: .RGBAf, colorSpace: nil)
            }
            context.clearCaches()
            #if os(macOS)
            context.reclaimResources()
            #endif
        }
        for pixel in 0..<(targetWidth * targetHeight) { reduced[pixel * 4 + 3] = 1 }
        return reduced
    }
}
#endif
