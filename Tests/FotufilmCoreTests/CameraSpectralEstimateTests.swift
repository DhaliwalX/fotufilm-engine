import XCTest
@testable import FotufilmCore

/// Sensitivities estimated from the matrices a camera's RAW files are decoded with.
final class CameraSpectralEstimateTests: XCTestCase {
    private let measured = CameraSpectralProfileStore.bundledProfiles

    /// The matrices a decoder would state for `profile`: this engine's own fits and the usual
    /// difference between the two.
    private func decoder(_ profile: CameraSpectralProfile) -> DualIlluminantMatrices {
        let fitted = CameraProfileCorrection.matrices(for: profile)
        func moved(_ rows: [SIMD3<Float>], _ by: [Float]) -> [SIMD3<Float>] {
            rows.enumerated().map { i, row in
                let x = row.x + by[i * 2], y = row.y + by[i * 2 + 1]
                return SIMD3(x, y, 1 - x - y)
            }
        }
        return DualIlluminantMatrices(
            tungsten: moved(fitted.tungsten, [0.167, -0.193, -0.025, 0.104, -0.075, 0.223]),
            daylight: moved(fitted.daylight, [-0.024, 0.021, -0.011, 0.043, -0.045, 0.135]))
    }

    /// The camera's own balanced values for saturated reflectances, of which the film's exposure is made.
    private func distance(_ a: CameraSpectralProfile, _ b: CameraSpectralProfile,
                          under light: [Float]) -> Float {
        let patches = CameraSpectralProfile.analyticTrainingReflectances()
        let sum = patches.reduce(Float(0)) {
            let d = a.cameraResponse(reflectance: $1, illuminant: light)
                - b.cameraResponse(reflectance: $1, illuminant: light)
            return $0 + (d * d).sum()
        }
        return (sum / Float(patches.count * 3)).squareRoot()
    }

    func testComesCloserToACameraItHasNotSeenThanTheAverageCamera() throws {
        XCTAssertGreaterThan(measured.count, 40)
        for light in [SpectralGrid.d65, Illuminant.a] {
            var estimated: [Float] = [], average: [Float] = []
            for (index, camera) in measured.enumerated() {
                var others = measured
                others.remove(at: index)
                let estimate = try XCTUnwrap(CameraSpectralProfile.estimated(
                    id: "test", from: decoder(camera), among: others), camera.id)
                let shapes = others.map { $0.sensitivity.map { c in c.map { $0 / c.reduce(0, +) } } }
                let mean = CameraSpectralProfile(id: "mean", gridSensitivity: (0..<3).map { c in
                    (0..<SpectralGrid.count).map { i in shapes.reduce(0) { $0 + $1[c][i] } }
                })
                estimated.append(distance(estimate, camera, under: light))
                average.append(distance(mean, camera, under: light))
            }
            let count = Float(estimated.count)
            let (ours, theirs) = (estimated.reduce(0, +) / count, average.reduce(0, +) / count)
            XCTAssertLessThan(ours, theirs * 0.4)
            XCTAssertLessThan(estimated.max()!, average.max()!)
        }
    }

    func testIsAPhysicalSensor() throws {
        let estimate = try XCTUnwrap(CameraSpectralProfile.estimated(
            id: "test", from: decoder(measured[0])))
        XCTAssertEqual(estimate.sensitivity.map(\.count), [81, 81, 81])
        XCTAssertTrue(estimate.sensitivity.allSatisfy { $0.allSatisfy { $0 >= 0 && $0 <= 1 } })
        let peaks = estimate.sensitivity.map { c in SpectralGrid.wavelengths[c.firstIndex(of: 1)!] }
        XCTAssertTrue((570...640).contains(peaks[0]) && (500...560).contains(peaks[1])
                      && (430...480).contains(peaks[2]), "\(peaks)")
    }

    func testRefusesWhatIsNoCamerasPairOfMatrices() {
        let identity: [SIMD3<Float>] = [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
        let swapped: [SIMD3<Float>] = [SIMD3(0, 0, 1), SIMD3(0, 1, 0), SIMD3(1, 0, 0)]
        let dark: [SIMD3<Float>] = Array(repeating: .zero, count: 3)
        let broken: [SIMD3<Float>] = Array(repeating: SIMD3(.nan, 0, 1), count: 3)
        for rows in [swapped, dark, broken] {
            let matrices = DualIlluminantMatrices(tungsten: rows, daylight: rows)
            XCTAssertNil(CameraSpectralProfileStore.estimatedProfile(from: matrices))
        }
        let matrices = DualIlluminantMatrices(tungsten: identity, daylight: identity)
        XCTAssertNil(CameraSpectralProfile.estimated(id: "test", from: matrices, among: []))
    }

    func testStandsInOnlyForACameraNobodyMeasured() throws {
        unsetenv("FOTUFILM_PROFILE_OFF")
        let matrices = decoder(measured[3])
        let unknown = CameraIdentity(make: "Nokia", model: "3310")
        XCTAssertNil(CameraProfileCorrection.sensorObservation(camera: unknown, sceneKelvin: 4000))

        let observation = try XCTUnwrap(CameraProfileCorrection.sensorObservation(
            camera: unknown, sceneKelvin: 4000, calibration: matrices))
        XCTAssertNotNil(CameraSpectralProfileStore.profile(id: observation.profileID))
        XCTAssertNil(CameraSpectralProfileStore.resolve(unknown))
        XCTAssertEqual(observation.cameraToRec2020,
                       matrices.matrix(cct: 4000).flatMap { [$0.x, $0.y, $0.z] })
        // The same camera's next photograph, in another light.
        XCTAssertEqual(CameraProfileCorrection.sensorObservation(
            camera: unknown, sceneKelvin: 6504, calibration: matrices)?.profileID, observation.profileID)

        let known = CameraIdentity(make: measured[3].make, model: measured[3].model)
        XCTAssertEqual(CameraProfileCorrection.sensorObservation(
            camera: known, sceneKelvin: 4000, calibration: matrices),
            CameraProfileCorrection.sensorObservation(camera: known, sceneKelvin: 4000))
    }
}
