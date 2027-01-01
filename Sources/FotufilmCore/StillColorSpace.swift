import Foundation

/// The colour space a standard-range still is written in. The print is developed in linear
/// Display P3, signed where its dyes reach past that; this carries it to the file's own space,
/// colours the space cannot hold brought in along the line to grey, their luminance kept, rather
/// than clipped channel by channel.
public enum StillColorSpace: String, CaseIterable, Identifiable, Sendable {
    case displayP3 = "display-p3"
    case sRGB = "srgb"
    case adobeRGB = "adobe-rgb"
    case proPhotoRGB = "prophoto-rgb"

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .displayP3: return "Display P3"
        case .sRGB: return "sRGB"
        case .adobeRGB: return "Adobe RGB"
        case .proPhotoRGB: return "ProPhoto RGB"
        }
    }

    /// ProPhoto RGB spreads 8 bits so thin that skies band: only 16-bit files are offered it.
    public var needs16Bits: Bool { self == .proPhotoRGB }

    /// The space a file of this depth is written in where this one is chosen.
    public func offered(deep: Bool) -> StillColorSpace {
        needs16Bits && !deep ? .displayP3 : self
    }

    /// Linear Display P3 to this space's linear light. Rows sum to 1, so white stays white;
    /// ProPhoto RGB's white is D50, reached by the Bradford adaptation an ICC profile uses.
    public func linear(displayP3 rgb: SIMD3<Float>) -> SIMD3<Float> {
        switch self {
        case .displayP3:
            return rgb
        case .sRGB:
            return ColorScience.linearDisplayP3ToSRGB(rgb)
        case .adobeRGB:
            return SIMD3(
                0.864005137 * rgb.x + 0.135994863 * rgb.y,
               -0.042056955 * rgb.x + 1.042056955 * rgb.y,
               -0.020560381 * rgb.x - 0.032506138 * rgb.y + 1.053066519 * rgb.z)
        case .proPhotoRGB:
            return SIMD3(
                0.631731489 * rgb.x + 0.213904682 * rgb.y + 0.154363829 * rgb.z,
                0.083198610 * rgb.x + 0.885865040 * rgb.y + 0.030936350 * rgb.z,
               -0.001273430 * rgb.x + 0.050768724 * rgb.y + 0.950504706 * rgb.z)
        }
    }

    /// CIE Y of this space's linear light.
    private var luminance: SIMD3<Float> {
        switch self {
        case .displayP3: return SIMD3(0.228974564, 0.691738522, 0.079286914)
        case .sRGB: return SIMD3(0.212639006, 0.715168679, 0.072192315)
        case .adobeRGB: return SIMD3(0.297344975, 0.627363566, 0.075291458)
        case .proPhotoRGB: return SIMD3(0.288037048, 0.711877319, 0.000085633)
        }
    }

    /// The space's transfer, as its ICC profile states it.
    public func transfer(_ linear: Float) -> Float {
        let light = clamp(linear, 0, 1)
        switch self {
        case .displayP3, .sRGB: return ColorScience.linearToSrgb(light)
        case .adobeRGB: return pow(light, 256 / 563)
        case .proPhotoRGB: return light < 1 / 512 ? light * 16 : pow(light, 1 / 1.8)
        }
    }

    /// The light behind a signal: `transfer` read back.
    public func light(_ signal: Float) -> Float {
        let code = clamp(signal, 0, 1)
        switch self {
        case .displayP3, .sRGB: return ColorScience.srgbToLinear(code)
        case .adobeRGB: return pow(code, 563 / 256)
        case .proPhotoRGB: return code < 1 / 32 ? code / 16 : pow(code, 1.8)
        }
    }

    /// The file's signals, 0 to 1, for display-linear Display P3 no brighter than white.
    public func signal(displayP3 rgb: SIMD3<Float>) -> SIMD3<Float> {
        let light = fitted(linear(displayP3: rgb))
        return SIMD3(transfer(light.x), transfer(light.y), transfer(light.z))
    }

    /// The least move toward grey that brings every channel inside 0...1 (the plug-ins'
    /// `fitToGamut`).
    private func fitted(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        guard rgb.min() < 0 || rgb.max() > 1 else { return rgb }
        let y = (rgb * luminance).sum()
        guard y > 0, y < 1 else { return rgb }
        var scale: Float = 1
        for channel in 0..<3 {
            let chroma = rgb[channel] - y
            if rgb[channel] < 0 { scale = min(scale, -y / chroma) }
            if rgb[channel] > 1 { scale = min(scale, (1 - y) / chroma) }
        }
        return SIMD3(repeating: y) + scale * (rgb - SIMD3(repeating: y))
    }

    /// Display-linear Display P3 RGBA through the material's SDR shoulder into the file's signals,
    /// in place. The shoulder is taken in Display P3, as the preview takes it, so the picture is
    /// the same one in every space.
    public func encode(linearDisplayP3 pixels: inout [Float], width: Int, height: Int, knee: Float) {
        precondition(pixels.count >= width * height * 4)
        pixels.withUnsafeMutableBufferPointer { pixels in
            let pixels = pixels
            ParallelWork.forEach(iterations: height) { y in
                for i in stride(from: y * width * 4, to: (y + 1) * width * 4, by: 4) {
                    func light(_ c: Int) -> Float {
                        let value = pixels[i + c]
                        return value.isFinite ? min(ColorScience.displayShoulder(value, knee: knee), 1) : 0
                    }
                    let coded = signal(displayP3: SIMD3(light(0), light(1), light(2)))
                    pixels[i] = coded.x
                    pixels[i + 1] = coded.y
                    pixels[i + 2] = coded.z
                    pixels[i + 3] = 1
                }
            }
        }
    }

    /// 16-bit Display P3 RGBA rows in this space, for a picture already finished in Display P3.
    public func convert(displayP3 source: UnsafePointer<UInt16>, into target: UnsafeMutablePointer<UInt16>,
                        width: Int, height: Int) {
        ParallelWork.forEach(iterations: height) { y in
            for i in stride(from: y * width * 4, to: (y + 1) * width * 4, by: 4) {
                func light(_ c: Int) -> Float { ColorScience.srgbToLinear(Float(source[i + c]) / 65535) }
                let coded = signal(displayP3: SIMD3(light(0), light(1), light(2)))
                target[i] = UInt16(clamp(coded.x, 0, 1) * 65535 + 0.5)
                target[i + 1] = UInt16(clamp(coded.y, 0, 1) * 65535 + 0.5)
                target[i + 2] = UInt16(clamp(coded.z, 0, 1) * 65535 + 0.5)
                target[i + 3] = source[i + 3]
            }
        }
    }
}
