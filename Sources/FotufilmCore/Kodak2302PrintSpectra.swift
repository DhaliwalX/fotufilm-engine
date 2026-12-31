// Curves digitized from the manufacturer's published data sheet.

import Foundation

/// The black-and-white release print, read from KODAK Black-and-White Print
/// Film 2302 / 3302, Kodak publication H-1-2302 (August 2022).
enum Kodak2302PrintSpectra {
    /// The sheet's 5 minute D-97 curve, diffuse visual density net of the base. Its control
    /// gamma is 2.53, inside the recommended 2.4 to 2.6. Drawn to 3.67 D; fitted at 0.007 D
    /// RMS.
    static let curve = CharacteristicCurve(
        dMin: 0.00536913, gamma: 3.25, toe: 0.633599, toeWidth: 0.251673, shoulder: 1.95439, shoulderWidth: 0.351395)

    /// Reciprocal exposure at 0.2 above minimum density on the 380...780 nm grid at 5 nm steps,
    /// drawn over 379...500 nm.
    static let sensitivity: [Float] = [
        4.8964662, 4.8144493, 4.6858465, 4.5261109, 4.373459, 4.1962271, 3.9899751,
        3.7953379, 3.654976, 3.3907858, 3.1444986, 2.8434037, 2.5100399, 2.2117014,
        1.9402163, 1.6439419, 1.3295494, 0.97012521, 0.69562249, 0.50105859, 0.35765972,
        0.25685939, 0.1821406, 0.12225229, 0.081304147, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0,
    ]
}
