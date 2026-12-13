import XCTest
@testable import FotufilmTether

/// A check against the camera plugged into this computer, run only when asked for
/// (`FOTUFILM_TETHER_LIVE=1 swift test --filter LiveCameraTests`): its live view for a second,
/// and with `FOTUFILM_TETHER_LIVE_FOCUS=1` its lens a few steps out and back.
final class LiveCameraTests: XCTestCase {
    func testAttachedCameraShowsItsLiveView() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["FOTUFILM_TETHER_LIVE"] == "1" else {
            throw XCTSkip("Set FOTUFILM_TETHER_LIVE=1 with a camera attached.")
        }
        let listed = TetherCameras.list().filter { $0.id.hasPrefix("usb:") }
        print("cameras:", listed.map { "\($0.id) \($0.name)" })
        let first = try XCTUnwrap(listed.first, "no camera is attached")
        let camera = try TetherCameras.open(first.id)
        defer { camera.close() }
        print("opened \(camera.name): \(camera.magnifications) magnifications, "
            + "focus point \(camera.movesFocusPoint)")
        var sequence = 0
        var sharpness: [Double] = []
        let began = Date()
        while Date().timeIntervalSince(began) < 1.5 {
            guard let frame = try camera.frame(after: sequence, timeout: 1) else { continue }
            sequence = frame.sequence
            if let value = frame.sharpness { sharpness.append(value) }
            if sequence == 1 { print("first picture \(frame.width) x \(frame.height), \(frame.jpeg.count) bytes") }
        }
        print("\(sequence) pictures in 1.5 s, sharpness \(sharpness.min() ?? 0) to \(sharpness.max() ?? 0)")
        XCTAssertGreaterThan(sequence, 5)
        if environment["FOTUFILM_TETHER_LIVE_FOCUS"] == "1" {
            print("towards infinity, limit:", try camera.focus(steps: 8))
            print("and back, limit:", try camera.focus(steps: -8))
        }
    }
}
