import Foundation

/// The correction a file records for its own lens: DNG lens opcodes, or a Sony ARW's distortion
/// table.
public enum EmbeddedLensCorrection {
    /// Reads RAW bytes, or nil when they record nothing. As `DNGOpcodes.read`, the result is an
    /// identity when all the file offered was refused.
    public static func read(_ data: Data) -> DNGOpcodes.Embedded? {
        DNGOpcodes.read(data) ?? SonyLensCorrection.read(data).map {
            DNGOpcodes.Embedded(correction: $0, hasGeometry: true, hasVignetting: false)
        }
    }
}
