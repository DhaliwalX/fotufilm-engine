import XCTest
@testable import FotufilmTether

/// A check against the camera plugged into this computer, run only when asked for
/// (`FOTUFILM_TETHER_LIVE=1 swift test --filter LiveCameraTests`), or with
/// `FOTUFILM_TETHER_LIVE_ADDRESS` the camera at that address on the network: its live view for a second,
/// with `FOTUFILM_TETHER_LIVE_ZOOM=1` each magnification, and with `FOTUFILM_TETHER_LIVE_FOCUS=1` its
/// lens a few steps out and back (`FOTUFILM_TETHER_LIVE_STEPS`, 8 unless said). With
/// `FOTUFILM_TETHER_LIVE_CAPTURE=1` it takes a picture, which trips the shutter, and with
/// `FOTUFILM_TETHER_LIVE_SAVE` naming a folder saves what the camera made there; the live view
/// is looked at again afterwards. `FOTUFILM_TETHER_LIVE_SERIES` is how many frames a release is
/// waited for, of a camera set to take a pixel shift series.
/// `FOTUFILM_TETHER_LIVE_PIXEL_SHIFT=1` reads what the camera on USB says of its pixel shift
/// settings, and changes nothing.
final class LiveCameraTests: XCTestCase {
    #if canImport(IOUSBHost)
    func testAttachedCameraSaysItsPixelShiftSettings() throws {
        guard ProcessInfo.processInfo.environment["FOTUFILM_TETHER_LIVE_PIXEL_SHIFT"] == "1" else {
            throw XCTSkip("Set FOTUFILM_TETHER_LIVE_PIXEL_SHIFT=1 with a camera on USB.")
        }
        let port = try XCTUnwrap(USBStillImageTransport.ports().first, "no camera is attached")
        let session = PTPSession(transport: try USBStillImageTransport(port: port))
        defer { session.close() }
        let info = try session.start()
        print("opened \(info.model); vendor codes operation:", info.operations.contains(0x9439))
        func hex(_ data: Data) -> String { data.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ") }
        // The settings a camera numbers beyond 16 bits, which it lists when asked.
        let listed = try session.send(0x9439, [0xD])
        print(String(format: "vendor codes: %04X,", listed.code), listed.data.count, "bytes:", hex(listed.data))
        var reader = PTP.Reader(listed.data)
        let count = Int(reader.u32())
        let codes = (0..<min(count, 4096)).map { _ in reader.u32() }
        print("pixel shift codes listed:", codes.filter { (0x1D045...0x1D051).contains($0) }
            .map { String(format: "%05X", $0) })
        for (name, code) in [("mode", 0x1D045), ("number of shots", 0x1D04E), ("delay", 0x1D04F),
                             ("interval", 0x1D050), ("status", 0x1D051)] as [(String, UInt32)] {
            let described = try session.send(PTP.Operation.getDevicePropDesc, [code])
            let value = try session.send(PTP.Operation.getDevicePropValue, [code])
            print(String(format: "%@ %05X: description %04X [%@], value %04X [%@]", name, code,
                         described.code, hex(described.data), value.code, hex(value.data)))
        }
    }
    #endif

    func testAttachedCameraShowsItsLiveView() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["FOTUFILM_TETHER_LIVE"] == "1" else {
            throw XCTSkip("Set FOTUFILM_TETHER_LIVE=1 with a camera attached.")
        }
        let id: String
        if let address = environment["FOTUFILM_TETHER_LIVE_ADDRESS"] {
            id = try XCTUnwrap(NetworkCameraAddress(address), "not an address").id
            #if os(macOS)
            print("this computer is \(PTPIPInitiator.thisComputer.name) to the camera")
            #endif
        } else {
            let listed = TetherCameras.list().filter { $0.id.hasPrefix("usb:") }
            print("cameras:", listed.map { "\($0.id) \($0.name)" })
            id = try XCTUnwrap(listed.first, "no camera is attached").id
        }
        let camera = try TetherCameras.open(id)
        defer { camera.close() }
        print("opened \(camera.name) over \(camera.connection.rawValue): \(camera.magnifications) magnifications, "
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
        /// The sharpness of the next few pictures, once the lens or the view has settled.
        func reading() throws -> Double {
            Thread.sleep(forTimeInterval: 0.3)
            var values: [Double] = []
            while values.count < 5 {
                guard let frame = try camera.frame(after: sequence, timeout: 1) else { break }
                sequence = frame.sequence
                if let value = frame.sharpness { values.append(value) }
            }
            return values.sorted()[values.count / 2]
        }
        if let point = camera.focusPoint { print("focus area at \(point.x), \(point.y)") }
        if environment["FOTUFILM_TETHER_LIVE_ZOOM"] == "1" {
            for level in 0...camera.magnifications {
                try camera.setMagnification(level)
                print("magnification \(level): sharpness \(try reading())")
            }
            try camera.setMagnification(0)
        }
        if environment["FOTUFILM_TETHER_LIVE_FOCUS"] == "1" {
            let steps = Int(environment["FOTUFILM_TETHER_LIVE_STEPS"] ?? "") ?? 8
            print("at rest: sharpness \(try reading())")
            print("towards infinity, limit:", try camera.focus(steps: steps), "sharpness \(try reading())")
            print("and back, limit:", try camera.focus(steps: -steps), "sharpness \(try reading())")
        }
        if environment["FOTUFILM_TETHER_LIVE_CAPTURE"] == "1" {
            XCTAssertTrue(camera.captures, "the camera does not take pictures from a computer")
            let asked = Date()
            let series = Int(environment["FOTUFILM_TETHER_LIVE_SERIES"] ?? "") ?? 1
            var said = ""
            let pictures = try camera.capture(told: { step in
                // Each step once, and a picture at each tenth of it.
                let saying: String
                switch step {
                case .exposing: saying = "exposing"
                case let .receiving(picture, fraction): saying = "picture \(picture) \(Int(fraction * 10) * 10)%"
                }
                guard saying != said else { return }
                said = saying
                print("\(saying) after \(Date().timeIntervalSince(asked)) s")
            }, more: { pictures in
                print("\(pictures.count) of \(series) after \(Date().timeIntervalSince(asked)) s")
                return pictures.count < series ? .more : .over
            })
            print("captured in \(Date().timeIntervalSince(asked)) s:", pictures.map { "\($0.name) \($0.data.count) bytes" })
            XCTAssertFalse(pictures.isEmpty)
            if let folder = environment["FOTUFILM_TETHER_LIVE_SAVE"] {
                for picture in pictures {
                    try picture.data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(picture.name))
                }
            }
            print("live view after the capture: sharpness \(try reading())")
        }
    }
}
