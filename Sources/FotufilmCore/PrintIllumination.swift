import Foundation

extension SpectralRuntime {
    /// The timed spectrum and energy-axis reference used by both the renderer and analytic
    /// mirrors. For release film only one common exposure scale is removed. If a non-negative
    /// head cannot reach an aim, its residual must survive, not be divided away per record.
    /// Silver print film states no aim to solve for: its one record is exposed by the beams at
    /// equal settings, and its energy axis is referenced to what they give.
    /// `lights` re-times a release print from its aim setup: the beams move and the reference
    /// stays where the aim setup put it, so the print shifts by the points the lights moved.
    static func printingIllumination(stock: FilmStock, paper: PrintPaper,
                                     density: [Float], dyes: [[Float]],
                                     neutralDensity: Float = 0, densityScale: Float = 1,
                                     receiverBands: ReceiverBands = .paper,
                                     lights: PrinterLights? = nil)
        -> (lamp: [Float], referenceEnergy: SIMD3<Float>) {
        let offset = filmDensityOffset(for: stock, scale: densityScale)
        guard paper.isProjected else {
            let lamp = paper == .screen ? DigitalReferenceReceiver.illuminant
                : (paper.isScan ? SpectralGrid.equalEnergy : SpectralGrid.enlarger3200K)
            // Digital Reference balances a single negative exposure, then uses the same lamp
            // and receiver at every density, without a selected-film curve or scene-color inverse.
            return (lamp, paperExposure(density: density, dyes: dyes, lamp: lamp,
                paperSensitivity: paper.sensitivity(bands: receiverBands),
                neutralDensity: neutralDensity, densityOffset: offset))
        }
        guard paper.printProcess?.isTimedToLAD == true else {
            func lamp(_ gain: SIMD3<Float>) -> [Float] {
                (0..<SpectralGrid.count).map { i in
                    (0..<3).reduce(Float(0)) {
                        $0 + SpectralGrid.releasePrinterBeams[$1][i] * gain[$1]
                    }
                }
            }
            let balanced = lamp(.one)
            let gain = PrinterLights.resolved(lights, stock: stock, paper: paper)?.beamGain
            return (gain.map(lamp) ?? balanced,
                    paperExposure(density: density, dyes: dyes, lamp: balanced,
                                  paperSensitivity: paper.sensitivity,
                                  neutralDensity: neutralDensity, densityOffset: offset))
        }
        let aim = paper.printingAim(for: stock)
        let raw = releasePrinterLamp(density: density, dyes: dyes,
            sensitivity: paper.sensitivity, target: aim, neutralDensity: neutralDensity,
            densityOffset: offset)
        let peak = max(raw.max() ?? 0, 1e-12)
        guard let lights = PrinterLights.resolved(lights, stock: stock, paper: paper) else {
            return (raw.map { $0 / peak }, aim / peak)
        }
        let timed = releasePrinterLamp(density: density, dyes: dyes,
            sensitivity: paper.sensitivity, target: aim, neutralDensity: neutralDensity,
            densityOffset: offset, beamGain: lights.beamGain)
        return (timed.map { $0 / peak }, aim / peak)
    }

    /// Non-negative beam exposures for a stated sensitivity-weighted energy target. The
    /// sheets' reciprocal-exposure scale is kept across layers; curve inverses translate
    /// from the sensitivity measurement density to the processed-print setup density.
    /// `beamGain` scales each solved beam afterwards, as a printer's lights do.
    static func releasePrinterLamp(density: [Float], dyes: [[Float]],
                                   sensitivity: [[Float]], target: SIMD3<Float>,
                                   neutralDensity: Float = 0, densityOffset: [Float]? = nil,
                                   beamGain: SIMD3<Float> = .one) -> [Float] {
        let beams = SpectralGrid.releasePrinterBeams
        let response = beams.map {
            paperExposure(density: density, dyes: dyes, lamp: $0,
                          paperSensitivity: sensitivity,
                          neutralDensity: neutralDensity, densityOffset: densityOffset)
        }
        // Normalize columns before solving so a dense orange mask does not make the
        // blue light numerically insignificant. Undo this numerical preconditioning in
        // the beam weights below; never normalize the receiving layers independently.
        let norms = response.map { max(max($0.x, max($0.y, $0.z)), 1e-12) }
        let columns = zip(response, norms).map { $0 / $1 }
        var lights = SIMD3<Float>(repeating: 1)
        func dot(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
            a.x * b.x + a.y * b.y + a.z * b.z
        }
        // Non-negative least squares: an unreachable target can close a light, never
        // subtract photons. Three-variable coordinate descent also handles overlapping
        // or nearly dependent receiver bands without an unstable matrix inverse.
        var residual = columns[0] + columns[1] + columns[2] - target
        for _ in 0..<64 {
            for channel in 0..<3 {
                let column = columns[channel]
                let next = max(0, lights[channel]
                    - dot(column, residual) / max(dot(column, column), 1e-12))
                residual += column * (next - lights[channel])
                lights[channel] = next
            }
        }
        let weights = SIMD3(lights.x / norms[0], lights.y / norms[1],
                            lights.z / norms[2]) * beamGain
        return (0..<SpectralGrid.count).map { i in
            beams[0][i] * weights.x + beams[1][i] * weights.y + beams[2][i] * weights.z
        }
    }
}

extension SpectralGrid {
    /// Idealized additive printer filters on a 3200 K tungsten source, in R/G/B order.
    /// H-1-2383/2393 specify 2043 heat-absorbing glass with UV filtration; Fuji
    /// 3513DI specifies SC-41 plus 2043 on a Bell & Howell Model C. Neither source
    /// supplies complete dichroic transmission curves. These broad, tapered passbands
    /// are an approximation, not measured 2043, Series 1700, or SC-41 spectra.
    /// UV below 400 nm and the far-red/IR tail above 730 nm are excluded. The 10 nm
    /// UV transition approximates a 410 nm cut; inter-band overlap is retained.
    static let releasePrinterBeams: [[Float]] = [
        (Float(590), Float(610), Float(700), Float(730)),
        (Float(490), Float(510), Float(580), Float(610)),
        (Float(400), Float(410), Float(480), Float(500)),
    ].map { low, rise, fall, high in
        zip(wavelengths, enlarger3200K).map { wavelength, energy in
            let transmission = max(0, min(1, min((wavelength - low) / (rise - low),
                                                 (high - wavelength) / (high - fall))))
            return energy * transmission
        }
    }
}
