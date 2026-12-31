import Foundation

/// Measured camera spectral observation carried from RAW ingest into spectral film exposure
/// (Vogel GPU Tier 1B Bayesian upsampling). When attached to `FotufilmEngine.Options`, Vogel
/// inverts the capture-illuminant camera-to-working matrix (or reads white-balanced camera-linear
/// pixels directly) and evaluates the exact Bayesian reflectance posterior under the camera's
/// measured spectral sensitivity functions.
public struct CameraSensorObservation: Equatable, Hashable, Sendable {
    /// Bundled or registered `CameraSpectralProfile.id` (e.g. from `rawtoaces-data`).
    public var profileID: String
    /// Capture scene correlated colour temperature in kelvin (used to form the sensor's
    /// spectral observation operator and white-balance normalization).
    public var captureKelvin: Float
    /// `true` when the input scene buffer holds white-balanced camera-linear RGB (Mode 1);
    /// `false` (default) when the input holds linear Rec.2020 produced by camera matrix
    /// conversion (Mode 2), which Vogel inverts using `cameraToRec2020`.
    public var inputIsCameraLinear: Bool
    /// Optional 3×3 row-major matrix (9 floats) that took this frame's white-balanced
    /// camera-linear RGB to linear Rec.2020. Inverting it recovers the camera's own values only
    /// when it is the matrix the pixels were really made with. When `nil` in Mode 2, Vogel resolves the cached dual-
    /// illuminant matrix for `(profileID, captureKelvin)` or fits one from the prior.
    public var cameraToRec2020: [Float]?

    public init(profileID: String,
                captureKelvin: Float,
                inputIsCameraLinear: Bool = false,
                cameraToRec2020: [Float]? = nil) {
        self.profileID = profileID
        self.captureKelvin = captureKelvin
        self.inputIsCameraLinear = inputIsCameraLinear
        self.cameraToRec2020 = cameraToRec2020
    }
}

/// Applies the illuminant-aware delta from a resolved dual-illuminant camera profile, to pixels a
/// decoder made with one fixed daylight matrix. A decoder that already fits its matrix to the
/// shot's light (Core Image, or a DNG's two calibrations) must not be corrected again.
/// Frames remain bit-identical when the camera, scene temperature, or significant correction is
/// unavailable. Anchor solves are cached per profile.
public enum CameraProfileCorrection {
    /// Retained as an anchor constant for clients that display the old daylight threshold. It no
    /// longer gates correction: full-float ingest can preserve even sub-code-value profile deltas.
    public static let skipKelvin: Float = 5500

    /// Only numerical solve residue is skipped. Quantizing this decision to an output code depth
    /// discards information before the film and makes the result depend on the eventual delivery.
    public static let minimumDeviation: Float = 1e-12

    /// Everything the ingest needs to apply and to say what it did.
    public struct Resolved: Sendable {
        public let profileID: String
        /// The scene's correlated colour temperature the matrix was blended for, in kelvin.
        public let cct: Float
        public let matrix: [SIMD3<Float>]
        /// Largest elementwise distance from identity — the observable size of the correction.
        public let maxDeviation: Float
    }

    /// Kill switch for A/B harnesses: any value disables resolution entirely, so an off run is
    /// bit-identical to a build without the wiring. Read through `getenv` rather than
    /// `ProcessInfo`'s cached snapshot so an in-process harness (the test suite) can flip the
    /// switch with `setenv` and observe both sides.
    public static var isDisabled: Bool {
        getenv("FOTUFILM_PROFILE_OFF") != nil
    }

    /// The two anchor solves per profile are the expensive half of the scheme; they are pure
    /// functions of the profile, so one cache entry serves every frame and every temperature.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var anchors: [String: DualIlluminantMatrices] = [:]

    /// `profile`'s two anchor solves, from the cache.
    static func matrices(for profile: CameraSpectralProfile) -> DualIlluminantMatrices {
        lock.lock()
        if let held = anchors[profile.id] {
            lock.unlock()
            return held
        }
        lock.unlock()
        let solved = profile.dualIlluminantMatrices()
        lock.lock()
        anchors[profile.id] = solved
        lock.unlock()
        return solved
    }

    /// The correction a decoded frame still needs, or nil when there is nothing to apply:
    /// no resolvable profile, no scene temperature, or an exactly identity matrix.
    public static func resolve(camera: CameraIdentity?,
                               sceneKelvin: Float?) -> Resolved? {
        guard !isDisabled,
              let sceneKelvin, sceneKelvin > 0,
              let profile = CameraSpectralProfileStore.resolve(camera) else { return nil }
        let matrix = matrices(for: profile).correction(cct: sceneKelvin)
        let deviation = DualIlluminantMatrices.maxDeviationFromIdentity(matrix)
        guard deviation > minimumDeviation else { return nil }
        return Resolved(profileID: profile.id, cct: sceneKelvin,
                        matrix: matrix, maxDeviation: deviation)
    }

    /// Returns the cached 3×3 row-major white-preserving camera-to-Rec.2020 matrix (9 floats)
    /// for a measured `CameraSpectralProfile` at `cct`, or nil when the profile is unknown.
    public static func cameraToRec2020Matrix(profileID: String, cct: Float) -> [Float]? {
        guard let profile = CameraSpectralProfileStore.profile(id: profileID),
              cct.isFinite, cct > 0 else { return nil }
        let rows = matrices(for: profile).matrix(cct: cct)
        return [
            rows[0].x, rows[0].y, rows[0].z,
            rows[1].x, rows[1].y, rows[1].z,
            rows[2].x, rows[2].y, rows[2].z,
        ]
    }

    /// Resolves a `CameraSensorObservation` for a decoded RAW frame when a measured camera
    /// spectral profile matches and `isDisabled` is false. Unlike `resolve(camera:sceneKelvin:)`,
    /// this also succeeds at the 6504 K daylight anchor where no matrix delta was needed on decode.
    ///
    /// `decoderMatrix` is the matrix the decoded pixels were made with, white-balanced camera RGB
    /// to linear Rec.2020, row-major: the decoder's own, with any correction applied since. The
    /// profile's fitted matrix stands in when the decoder does not state a usable one.
    ///
    /// `calibration` is the decoder's pair of matrices for this camera at the two anchor lights. A
    /// camera without a measured profile has its sensitivities estimated from it
    /// (`CameraSpectralProfile.estimated`); nil leaves such a camera without an observation.
    public static func sensorObservation(camera: CameraIdentity?,
                                         sceneKelvin: Float?,
                                         decoderMatrix: [Float]? = nil,
                                         calibration: DualIlluminantMatrices? = nil)
        -> CameraSensorObservation? {
        guard !isDisabled else { return nil }
        let measured = CameraSpectralProfileStore.resolve(camera)
        guard let profile = measured
            ?? calibration.flatMap(CameraSpectralProfileStore.estimatedProfile) else { return nil }
        let cct: Float
        if let sceneKelvin, sceneKelvin.isFinite, sceneKelvin > 0 {
            cct = sceneKelvin
        } else {
            cct = DualIlluminantMatrices.daylightKelvin
        }
        return CameraSensorObservation(
            profileID: profile.id,
            captureKelvin: cct,
            inputIsCameraLinear: false,
            cameraToRec2020: decoderMatrix.flatMap(whitePreserving)
                ?? (measured == nil ? calibration?.matrix(cct: cct).flatMap { [$0.x, $0.y, $0.z] } : nil)
                ?? cameraToRec2020Matrix(profileID: profile.id, cct: cct)
        )
    }

    /// `matrix` with each row scaled to add up to one, or nil when it cannot be the matrix of a
    /// neutral-to-neutral decode: the wrong size, not finite, rows far from one, or singular.
    static func whitePreserving(_ matrix: [Float]) -> [Float]? {
        guard matrix.count == 9, matrix.allSatisfy(\.isFinite) else { return nil }
        var m = matrix
        for row in 0..<3 {
            let sum = m[row * 3] + m[row * 3 + 1] + m[row * 3 + 2]
            guard abs(sum - 1) < 0.05 else { return nil }
            for column in 0..<3 { m[row * 3 + column] /= sum }
        }
        let determinant = m[0] * (m[4] * m[8] - m[5] * m[7])
            - m[1] * (m[3] * m[8] - m[5] * m[6])
            + m[2] * (m[3] * m[7] - m[4] * m[6])
        return determinant > 0.05 ? m : nil
    }

    /// `correction × base`, row-major.
    public static func compose(_ correction: [SIMD3<Float>], with base: [Float]) -> [Float] {
        precondition(correction.count == 3 && base.count == 9)
        var composed = [Float](repeating: 0, count: 9)
        for row in 0..<3 {
            let c = correction[row]
            for column in 0..<3 {
                composed[row * 3 + column] = c.x * base[column]
                    + c.y * base[3 + column]
                    + c.z * base[6 + column]
            }
        }
        return composed
    }

    /// Left-multiplies a row-major camera-to-working matrix by the resolved correction:
    /// `corrected = correction(cct) × base`. Returns the same array when no correction applies.
    /// Correction rows sum to one, preserving the base matrix's white mapping.
    public static func composedGamut(base: [Float],
                                     camera: CameraIdentity?,
                                     cct: Float?) -> [Float] {
        precondition(base.count == 9)
        guard let resolved = resolve(camera: camera, sceneKelvin: cct) else { return base }
        trace(resolved)
        return compose(resolved.matrix, with: base)
    }

    /// One 3×3 pass over interleaved scene-linear RGBA floats. Alpha is transport, not light,
    /// and passes through untouched.
    public static func apply(_ matrix: [SIMD3<Float>], toRGBA pixels: inout [Float]) {
        precondition(matrix.count == 3)
        precondition(pixels.count.isMultiple(of: 4))
        let r0 = matrix[0], r1 = matrix[1], r2 = matrix[2]
        pixels.withUnsafeMutableBufferPointer { buffer in
            for base in stride(from: 0, to: buffer.count, by: 4) {
                let v = SIMD3(buffer[base], buffer[base + 1], buffer[base + 2])
                buffer[base] = (r0 * v).sum()
                buffer[base + 1] = (r1 * v).sum()
                buffer[base + 2] = (r2 * v).sum()
            }
        }
    }

    /// The same pass over a caller-owned scene buffer, corrected in place right after the linear
    /// working-space samples are laid down.
#if !arch(x86_64)
    public static func apply(_ matrix: [SIMD3<Float>],
                             toRGBA pixels: UnsafeMutableBufferPointer<Float>) {
        precondition(matrix.count == 3)
        precondition(pixels.count.isMultiple(of: 4))
        let r0 = matrix[0], r1 = matrix[1], r2 = matrix[2]
        for base in stride(from: 0, to: pixels.count, by: 4) {
            let v = SIMD3(pixels[base], pixels[base + 1], pixels[base + 2])
            pixels[base] = (r0 * v).sum()
            pixels[base + 1] = (r1 * v).sum()
            pixels[base + 2] = (r2 * v).sum()
        }
    }

#endif

    /// Says what the ingest did, gated the way the other FOTUFILM_ diagnostics are: set
    /// FOTUFILM_PROFILE_TRACE to see one line per corrected decode.
    public static func trace(_ resolved: Resolved) {
        guard ProcessInfo.processInfo.environment["FOTUFILM_PROFILE_TRACE"] != nil else {
            return
        }
        print(String(format: "fotufilm profile: %@ at %.0f K, max deviation %.4f",
                     resolved.profileID, resolved.cct, resolved.maxDeviation))
    }
}
