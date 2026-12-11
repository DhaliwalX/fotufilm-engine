import Foundation

/// The distortion curve a Sony body records in its ARW, as the correction it applies to its own
/// JPEG. The table is `DistortionCorrParams`: a knot count, then one signed value per knot, each a
/// radial scale of `1 + v / 16384` at radius `i / (count - 1)` of half the delivered diagonal.
public enum SonyLensCorrection {
    /// Sony's `DistortionCorrParams` TIFF tag.
    static let distortionTag: UInt16 = 0x7037

    /// The correction read from ARW bytes, or nil when the file carries no usable table.
    public static func read(_ data: Data) -> LensCorrection? {
        guard let table = DNGOpcodes.signedShorts(distortionTag, in: data),
              let count = table.first.map(Int.init), (4...16).contains(count),
              table.count > count else { return nil }
        let factors = table[1...count].map { 1 + Float($0) / 16384 }
        guard factors.contains(where: { $0 != 1 }) else { return nil }
        return LensCorrection(geometry: .radialTable(.init(factors)))
    }
}
