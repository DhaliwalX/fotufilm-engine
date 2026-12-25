import XCTest
@testable import FotufilmCore

final class CameraProfileCorrectionTests: XCTestCase {
    private let base: [Float] = [
        0.82, 0.13, 0.05,
        0.04, 0.88, 0.08,
        -0.02, 0.10, 0.92,
    ]

    private let sonyCamera = CameraIdentity(make: "Sony", model: "ILCE-7CM2")

    // MARK: The gate: every skip returns the base elementwise-unchanged

    func testNilCameraReturnsBaseUnchanged() {
        XCTAssertEqual(CameraProfileCorrection.composedGamut(
            base: base, camera: nil, cct: 3200), base)
    }

    func testNilTemperatureReturnsBaseUnchanged() {
        XCTAssertEqual(CameraProfileCorrection.composedGamut(
            base: base, camera: sonyCamera, cct: nil), base)
    }

    func testDaylightTemperatureRetainsSubCodeValueCorrection() {
        XCTAssertNotEqual(CameraProfileCorrection.composedGamut(
            base: base, camera: sonyCamera,
            cct: CameraProfileCorrection.skipKelvin), base)
        // The profile's actual D65 anchor is identity and still requires no pass.
        XCTAssertEqual(CameraProfileCorrection.composedGamut(
            base: base, camera: sonyCamera, cct: 6504), base)
    }

    func testUnknownCameraReturnsBaseUnchanged() {
        XCTAssertEqual(CameraProfileCorrection.composedGamut(
            base: base,
            camera: CameraIdentity(make: "Nokia", model: "3310"),
            cct: 3200), base)
    }

    func testKillSwitchReturnsBaseUnchanged() {
        // FOTUFILM_PROFILE_OFF disables resolution entirely; `isDisabled` reads the live
        // environment through getenv, so the switch can be flipped in-process here.
        setenv("FOTUFILM_PROFILE_OFF", "1", 1)
        defer { unsetenv("FOTUFILM_PROFILE_OFF") }
        XCTAssertTrue(CameraProfileCorrection.isDisabled)
        XCTAssertEqual(CameraProfileCorrection.composedGamut(
            base: base, camera: sonyCamera, cct: 3200), base)
    }

    // MARK: The composition

    func testWarmSceneComposesCorrectionTimesBase() throws {
        unsetenv("FOTUFILM_PROFILE_OFF")
        let profile = try XCTUnwrap(CameraSpectralProfileStore.resolve(sonyCamera))
        XCTAssertEqual(profile.id, "sony-ilce-7cm2")
        let correction = profile.dualIlluminantMatrices().correction(cct: 3200)
        // The gate only fires when the delta is observable; a correction below the deviation
        // floor would make this test vacuous, so assert the premise too.
        XCTAssertGreaterThanOrEqual(
            DualIlluminantMatrices.maxDeviationFromIdentity(correction),
            CameraProfileCorrection.minimumDeviation)

        let composed = CameraProfileCorrection.composedGamut(
            base: base, camera: sonyCamera, cct: 3200)
        XCTAssertNotEqual(composed, base)
        for row in 0..<3 {
            for column in 0..<3 {
                let expected = correction[row].x * base[column]
                    + correction[row].y * base[3 + column]
                    + correction[row].z * base[6 + column]
                XCTAssertEqual(composed[row * 3 + column], expected, accuracy: 1e-6,
                               "row \(row) column \(column)")
            }
        }
    }

    func testCompositionPreservesWhite() {
        unsetenv("FOTUFILM_PROFILE_OFF")
        // The correction's rows are pinned to sum to one and the base's rows sum to one, so
        // the composed matrix still carries camera white (1, 1, 1) to working white: each
        // composed row's sum is the correction row against the base's row sums. A camera grey
        // must stay grey through the composed path exactly as it does through the stills' pass.
        let composed = CameraProfileCorrection.composedGamut(
            base: base, camera: sonyCamera, cct: 3200)
        XCTAssertNotEqual(composed, base)
        for row in 0..<3 {
            let sum = composed[row * 3] + composed[row * 3 + 1] + composed[row * 3 + 2]
            XCTAssertEqual(sum, 1, accuracy: 1e-5, "row \(row)")
        }
    }

    // MARK: The sensor observation states the matrix the pixels were made with

    func testTheObservationCarriesTheDecodersOwnMatrix() throws {
        unsetenv("FOTUFILM_PROFILE_OFF")
        let fitted = try XCTUnwrap(CameraProfileCorrection.sensorObservation(
            camera: sonyCamera, sceneKelvin: 3200))
        let stated = try XCTUnwrap(CameraProfileCorrection.sensorObservation(
            camera: sonyCamera, sceneKelvin: 3200, decoderMatrix: base))
        XCTAssertEqual(stated.profileID, fitted.profileID)
        XCTAssertEqual(stated.captureKelvin, fitted.captureKelvin)
        XCTAssertNotEqual(stated.cameraToRec2020, fitted.cameraToRec2020)
        for (read, expected) in zip(try XCTUnwrap(stated.cameraToRec2020), base) {
            XCTAssertEqual(read, expected, accuracy: 1e-6)
        }
        // One that cannot be a neutral-to-neutral decode leaves the fitted matrix.
        var tinted = base, singular = base, broken = base
        tinted[0] += 0.4
        for column in 0..<3 { singular[column] = singular[3 + column] }
        broken[4] = .nan
        for unusable in [tinted, singular, broken, [], Array(base.prefix(8))] {
            XCTAssertEqual(CameraProfileCorrection.sensorObservation(
                camera: sonyCamera, sceneKelvin: 3200, decoderMatrix: unusable), fitted)
        }
        XCTAssertNil(CameraProfileCorrection.sensorObservation(
            camera: CameraIdentity(make: "Nokia", model: "3310"), sceneKelvin: 3200,
            decoderMatrix: base))
    }

    // MARK: Sony's NonRealTimeMeta, where the body and white balance come from

    func testSonyRecordNamesTheBodyAndAKelvinWhiteBalance() throws {
        let xml = """
        \u{0}\u{0}<?xml version="1.0"?><NonRealTimeMeta xmlns="urn:schemas-professionalDisc:nonRealTimeMeta:ver.2.20">
        <Device manufacturer="Sony" modelName="ILCE-7CM2" serialNo="1"/>
        <AcquisitionRecord><Group name="CameraUnitMetadataSet">
        <Item name="WhiteBalance" value="3200"/></Group></AcquisitionRecord></NonRealTimeMeta>\u{0}
        """
        let meta = try XCTUnwrap(SonyNonRealTimeMeta.parse(Data(xml.utf8)))
        XCTAssertEqual(meta, SonyNonRealTimeMeta(make: "Sony", model: "ILCE-7CM2", cct: 3200))
        XCTAssertEqual(CameraIdentity(make: meta.make, model: meta.model), sonyCamera)

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("sony-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try (Data(count: 5 << 20) + Data(xml.utf8)).write(to: file)
        XCTAssertEqual(SonyNonRealTimeMeta.read(at: file), meta)
    }

    func testSonyWhiteBalanceModeIsNotATemperature() {
        let xml = """
        <NonRealTimeMeta><Device manufacturer="Sony" modelName="FX3"/>
        <Item name="WhiteBalance" value="Daylight"/></NonRealTimeMeta>
        """
        XCTAssertEqual(SonyNonRealTimeMeta.parse(Data(xml.utf8)),
                       SonyNonRealTimeMeta(make: "Sony", model: "FX3", cct: nil))
        XCTAssertNil(SonyNonRealTimeMeta.parse(Data("<NonRealTimeMeta></NonRealTimeMeta>".utf8)))
    }
}
