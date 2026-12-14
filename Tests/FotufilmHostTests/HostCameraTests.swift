import XCTest
import CFotufilmHost
@testable import FotufilmHost

/// The scan session's camera calls, against a camera that is not there: what the editor is
/// told, and that one camera is connected at a time.
final class HostCameraTests: XCTestCase {
    private final class Camera: HostCamera {
        let name: String
        let connectionName: String
        let magnifications = 2
        let captures = true
        var taken = 0
        let movesFocusPoint = true
        let focusPoint: (x: Double, y: Double)? = (0.25, 0.75)
        var lens = 0
        var level = 0
        var point: (Double, Double)?
        var closed = false
        var sequence = 0

        init(name: String, connection: String) {
            self.name = name
            connectionName = connection
        }

        func frame(after sequence: Int, timeout: TimeInterval) throws -> HostCameraFrame? {
            if closed { throw HostEngine.Failure(description: "\(name) is no longer connected.") }
            guard self.sequence > sequence else { return nil }
            return HostCameraFrame(sequence: self.sequence, jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                                   width: 640, height: 424, sharpness: 12.5, view: "whole")
        }

        func focus(steps: Int) throws -> Bool {
            lens += steps
            return abs(lens) > 100
        }

        func setMagnification(_ level: Int) throws { self.level = level }
        func setFocusPoint(x: Double, y: Double) throws { point = (x, y) }
        /// Whether the camera keeps its pictures in its memory, where each has the same name.
        var keepsInMemory = false

        /// The frames of a series the camera takes at one release, sent one after another.
        var series: [Data] = []
        var asked: [Int] = []
        /// What the camera was told is to come, each time it asked.
        var told: [HostCameraSeries] = []

        /// A camera that takes no picture.
        var fails = false

        func capture(told step: ((HostCameraStep) -> Void)?,
                     more: (([HostCameraPicture]) -> HostCameraSeries)?) throws -> [HostCameraPicture] {
            if fails { throw HostEngine.Failure(description: "The camera took no picture.") }
            taken += 1
            level = 0
            step?(.exposing)
            if !series.isEmpty {
                var sent: [HostCameraPicture] = []
                for frame in series {
                    step?(.receiving(picture: sent.count + 1, fraction: 0.5))
                    sent.append(HostCameraPicture(name: "DSC_0000.NEF", data: frame, counted: false))
                    asked.append(sent.count)
                    guard let next = more?(sent) else { break }
                    told.append(next)
                    if next == .over { break }
                }
                return sent
            }
            step?(.receiving(picture: 1, fraction: 1))
            guard !keepsInMemory else {
                return [HostCameraPicture(name: "DSC_0000.NEF", data: Data([UInt8(taken)]), counted: false),
                        HostCameraPicture(name: "DSC_0000.JPG", data: Data([9]), counted: false)]
            }
            return [HostCameraPicture(name: "DSC_0042.NEF", data: Data([UInt8(taken)])),
                    HostCameraPicture(name: "../DSC_0042.JPG", data: Data([9]))]
        }

        func close() { closed = true }
    }

    private final class Tether: HostCameraTether {
        var made: [Camera] = []
        /// With no camera on USB, the one at the address the person gave is listed.
        var plugged = true
        func cameras(address: String?) -> [(id: String, name: String, connection: String)] {
            if plugged { return [("usb:1", "Nikon Z6_3", "usb"), ("usb:2", "Other", "usb")] }
            return address.map { [("net:\($0):15740", "Camera at \($0)", "network")] } ?? []
        }

        func connect(_ id: String) throws -> HostCamera {
            let known = cameras(address: "10.0.0.7")
            guard let camera = known.first(where: { $0.id == id }) else {
                throw HostEngine.Failure(description: "That camera is no longer connected.")
            }
            made.append(Camera(name: camera.name, connection: camera.connection))
            return made.last!
        }
    }

    private var engine: OpaquePointer!
    private var service: HostService!
    private let tether = Tether()

    override func setUpWithError() throws {
        var error: UnsafeMutablePointer<CChar>?
        guard let engine = fotufilm_engine_create(&error) else {
            defer { fotufilm_free(error) }
            throw XCTSkip(error.map { String(cString: $0) } ?? "no engine")
        }
        self.engine = engine
        service = Unmanaged<HostEngine>.fromOpaque(UnsafeRawPointer(engine)).takeUnretainedValue().service
        service.cameras.tether = tether
    }

    override func tearDown() {
        service = nil
        if let engine { fotufilm_engine_destroy(engine) }
    }

    private func call(_ method: String, _ params: [String: Any] = [:]) throws
        -> (json: [String: Any], payload: [UInt8])
    {
        let answer = try service.call(method, params: JSONSerialization.data(withJSONObject: params),
                                      payload: nil)
        return (try JSONSerialization.jsonObject(with: answer.json) as? [String: Any] ?? [:], answer.payload)
    }

    func testCamerasAreListedAndOneOpensWithWhatItCanDo() throws {
        let cameras = try XCTUnwrap(call("cameraList").json["cameras"] as? [[String: String]])
        XCTAssertEqual(cameras.map { $0["name"] }, ["Nikon Z6_3", "Other"])
        XCTAssertEqual(cameras.map { $0["connection"] }, ["usb", "usb"])
        let opened = try call("cameraOpen", ["id": "usb:1"]).json
        XCTAssertEqual(opened["name"] as? String, "Nikon Z6_3")
        XCTAssertEqual(opened["connection"] as? String, "usb")
        XCTAssertEqual(opened["magnifications"] as? Int, 2)
        XCTAssertEqual(opened["focusPoint"] as? Bool, true)
        XCTAssertEqual(opened["point"] as? [Double], [0.25, 0.75])
    }

    func testCameraOnTheNetworkIsListedWhereThePersonSaidAndSaysHowItIsReached() throws {
        tether.plugged = false
        XCTAssertEqual(try call("cameraList").json["cameras"] as? [[String: String]], [])
        XCTAssertEqual(try call("cameraList", ["address": ""]).json["cameras"] as? [[String: String]], [])
        let cameras = try XCTUnwrap(call("cameraList", ["address": "10.0.0.7"]).json["cameras"]
            as? [[String: String]])
        XCTAssertEqual(cameras, [["id": "net:10.0.0.7:15740", "name": "Camera at 10.0.0.7",
                                  "connection": "network"]])
        let opened = try call("cameraOpen", ["id": "net:10.0.0.7:15740"]).json
        XCTAssertEqual(opened["connection"] as? String, "network")
    }

    func testPictureIsSavedIntoTheFolderUnderTheCamerasNameAndNothingIsWrittenOver() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-capture-\(UUID().uuidString)/roll 1")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let opened = try call("cameraOpen", ["id": "usb:1"]).json
        XCTAssertEqual(opened["capture"] as? Bool, true)
        XCTAssertThrowsError(try call("cameraCapture"))
        XCTAssertThrowsError(try call("cameraCapture", ["folder": "relative"]))

        let first = try XCTUnwrap(call("cameraCapture", ["folder": folder.path]).json["files"] as? [String])
        XCTAssertEqual(first.map { URL(fileURLWithPath: $0).lastPathComponent }, ["DSC_0042.NEF", "DSC_0042.JPG"])
        // A name that points out of the folder is kept in it.
        XCTAssertTrue(first.allSatisfy { URL(fileURLWithPath: $0).deletingLastPathComponent().path == folder.path })
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: first[0])), Data([1]))

        // The camera's numbers starting again write over nothing.
        let second = try XCTUnwrap(call("cameraCapture", ["folder": folder.path]).json["files"] as? [String])
        XCTAssertEqual(second.map { URL(fileURLWithPath: $0).lastPathComponent },
                       ["DSC_0042 2.NEF", "DSC_0042 2.JPG"])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: first[0])), Data([1]))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: second[0])), Data([2]))
    }

    func testPictureTheCameraDidNotCountIsNumberedAsAFrameOfTheFolder() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-capture-\(UUID().uuidString)/Roll 12")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        _ = try call("cameraOpen", ["id": "usb:1"])
        tether.made[0].keepsInMemory = true
        func names() throws -> [String] {
            try XCTUnwrap(call("cameraCapture", ["folder": folder.path]).json["files"] as? [String])
                .map { URL(fileURLWithPath: $0).lastPathComponent }
        }
        // A raw and its JPEG are one frame, and share its number.
        XCTAssertEqual(try names(), ["Roll 12 001.NEF", "Roll 12 001.JPG"])
        XCTAssertEqual(try names(), ["Roll 12 002.NEF", "Roll 12 002.JPG"])
        XCTAssertEqual(try names(), ["Roll 12 003.NEF", "Roll 12 003.JPG"])
        // A frame thrown away does not give its number to the next, and other files do not count.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Roll 12 002.NEF"))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Roll 12 003.NEF"))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Roll 12 003.JPG"))
        try Data().write(to: folder.appendingPathComponent("Roll 12 notes.txt"))
        try Data().write(to: folder.appendingPathComponent("Roll 120 044.NEF"))
        XCTAssertEqual(try names(), ["Roll 12 003.NEF", "Roll 12 003.JPG"])
        // The session's folder changed: the numbers are that folder's.
        let other = folder.deletingLastPathComponent().appendingPathComponent("Roll 13")
        let files = try XCTUnwrap(call("cameraCapture", ["folder": other.path]).json["files"] as? [String])
        XCTAssertEqual(files.map { URL(fileURLWithPath: $0).lastPathComponent }, ["Roll 13 001.NEF", "Roll 13 001.JPG"])
    }

    /// The frames a camera set to shift its sensor takes at one release.
    private func seriesFrames(_ count: Int = 4, id: UInt32 = 41) -> [Data] {
        (1...count).map { number in
            var file = NikonRawFile(width: 16, height: 12)
            file.samples = (0..<16 * 12).map { UInt16(1100 + $0 * 7 + number) }
            file.shift = .init(series: id, frame: number)
            return file.data
        }
    }

    func testPixelShiftSeriesIsWaitedForAndMergedIntoOneFrameOfTheRoll() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-capture-\(UUID().uuidString)/Roll 12")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let merge = HostCameras.mergeSeries
        defer { HostCameras.mergeSeries = merge }
        var merged: [[String]] = []
        HostCameras.mergeSeries = { frames, picture, _ in
            merged.append(frames.map(\.lastPathComponent))
            try Data("merged".utf8).write(to: picture)
        }
        _ = try call("cameraOpen", ["id": "usb:1"])
        let camera = tether.made[0]
        camera.series = seriesFrames()

        let reply = try call("cameraCapture", ["folder": folder.path]).json
        // The camera was asked for the rest of the series as each frame came.
        XCTAssertEqual(camera.asked, [1, 2, 3, 4])
        // The session is shown one picture: the merged one, a frame of the roll.
        XCTAssertEqual((reply["files"] as? [String])?.map { URL(fileURLWithPath: $0).lastPathComponent },
                       ["Roll 12 001.tif"])
        let frames = try XCTUnwrap((reply["pixelShift"] as? [String: Any])?["frames"] as? [String])
        XCTAssertEqual(frames.map { URL(fileURLWithPath: $0).lastPathComponent },
                       ["Roll 12 001-1.NEF", "Roll 12 001-2.NEF", "Roll 12 001-3.NEF", "Roll 12 001-4.NEF"])
        XCTAssertTrue(frames.allSatisfy {
            URL(fileURLWithPath: $0).deletingLastPathComponent().path
                == folder.appendingPathComponent("Pixel Shift Frames").path
        })
        // The frames are kept as the camera made them.
        XCTAssertEqual(try frames.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }, camera.series)
        XCTAssertEqual(merged, [["Roll 12 001-1.NEF", "Roll 12 001-2.NEF", "Roll 12 001-3.NEF",
                                 "Roll 12 001-4.NEF"]])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(),
                       ["Pixel Shift Frames", "Roll 12 001.tif"])

        // The next series is the roll's next frame, and a picture after it the one after.
        camera.series = seriesFrames(id: 42)
        let next = try call("cameraCapture", ["folder": folder.path]).json
        XCTAssertEqual((next["files"] as? [String])?.map { URL(fileURLWithPath: $0).lastPathComponent },
                       ["Roll 12 002.tif"])
        camera.series = []
        camera.keepsInMemory = true
        let plain = try call("cameraCapture", ["folder": folder.path]).json
        XCTAssertEqual((plain["files"] as? [String])?.map { URL(fileURLWithPath: $0).lastPathComponent },
                       ["Roll 12 003.NEF", "Roll 12 003.JPG"])
        XCTAssertNil(plain["pixelShift"])
    }

    func testRetakeTakesThePlaceOfAFrameWhichLeavesOnlyOnceThereIsAPicture() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-capture-\(UUID().uuidString)/Roll 12")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let discard = HostCameras.discard, merge = HostCameras.mergeSeries
        defer { HostCameras.discard = discard; HostCameras.mergeSeries = merge }
        var discarded: [String] = []
        var refuses = false
        HostCameras.discard = { file in
            if refuses { throw CocoaError(.fileWriteNoPermission) }
            discarded.append(file.lastPathComponent)
            try FileManager.default.removeItem(at: file)
        }
        HostCameras.mergeSeries = { _, picture, _ in try Data("merged".utf8).write(to: picture) }
        _ = try call("cameraOpen", ["id": "usb:1"])
        let camera = tether.made[0]
        camera.keepsInMemory = true
        func capture(replace: String? = nil) throws -> [String: Any] {
            var parameters: [String: Any] = ["folder": folder.path]
            if let replace { parameters["replace"] = folder.appendingPathComponent(replace).path }
            return try call("cameraCapture", parameters).json
        }
        func names(_ reply: [String: Any]) -> [String]? {
            (reply["files"] as? [String])?.map { URL(fileURLWithPath: $0).lastPathComponent }
        }
        XCTAssertEqual(names(try capture()), ["Roll 12 001.NEF", "Roll 12 001.JPG"])
        XCTAssertEqual(names(try capture()), ["Roll 12 002.NEF", "Roll 12 002.JPG"])
        XCTAssertNil(try capture()["replaced"])

        // The retake has the frame's number, and the frame's raw and JPEG are both gone.
        let retake = try capture(replace: "Roll 12 003.NEF")
        XCTAssertEqual(retake["replaced"] as? Bool, true)
        XCTAssertEqual(names(retake), ["Roll 12 003.NEF", "Roll 12 003.JPG"])
        XCTAssertEqual(discarded, ["Roll 12 003.NEF", "Roll 12 003.JPG"])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Roll 12 003.NEF")), Data([4]))

        // A pixel shift series retaken as one: the merged picture and its frames leave.
        camera.series = seriesFrames()
        XCTAssertEqual(names(try capture()), ["Roll 12 004.tif"])
        discarded = []
        camera.series = seriesFrames(id: 43)
        let again = try capture(replace: "Roll 12 004.tif")
        XCTAssertEqual(names(again), ["Roll 12 004.tif"])
        XCTAssertEqual(discarded, ["Roll 12 004.tif", "Roll 12 004-1.NEF", "Roll 12 004-2.NEF",
                                   "Roll 12 004-3.NEF", "Roll 12 004-4.NEF"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            atPath: folder.appendingPathComponent("Pixel Shift Frames").path).count, 4)

        // A camera that takes no picture leaves the frame where it is.
        discarded = []
        camera.series = []
        camera.fails = true
        XCTAssertThrowsError(try capture(replace: "Roll 12 004.tif"))
        XCTAssertEqual(discarded, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Roll 12 004.tif").path))
        camera.fails = false

        // A frame that cannot be moved stays, and the picture is the roll's next frame.
        refuses = true
        let beside = try capture(replace: "Roll 12 004.tif")
        XCTAssertEqual(beside["replaced"] as? Bool, false)
        XCTAssertEqual(names(beside), ["Roll 12 005.NEF", "Roll 12 005.JPG"])
        // A frame of another folder is nobody's to retake.
        XCTAssertThrowsError(try call("cameraCapture", [
            "folder": folder.path, "replace": folder.deletingLastPathComponent().appendingPathComponent("x.NEF").path,
        ]))
    }

    func testLongerSeriesIsWaitedForAndSaysHowFarAlongItIs() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-capture-\(UUID().uuidString)/Roll 7")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let merge = HostCameras.mergeSeries
        defer { HostCameras.mergeSeries = merge }
        HostCameras.mergeSeries = { _, picture, progress in
            progress(0.5)
            try Data("merged".utf8).write(to: picture)
            progress(1)
        }
        _ = try call("cameraOpen", ["id": "usb:1"])
        let camera = tether.made[0]
        camera.series = seriesFrames(32)

        var reports: [[String: Any]] = []
        let answer = try service.call(
            "cameraCapture", params: JSONSerialization.data(withJSONObject: ["folder": folder.path]),
            payload: nil, progress: { reports.append($0) })
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: answer.json) as? [String: Any])
        // Four, eight and sixteen frames may be all of a series; thirty-two are.
        XCTAssertEqual(camera.asked, Array(1...32))
        XCTAssertEqual(camera.told.enumerated().filter { $0.element != .more }.map { $0.offset + 1 },
                       [4, 8, 16, 32])
        XCTAssertEqual(camera.told.last, .over)
        XCTAssertEqual(Array(camera.told.prefix(4)), [.more, .more, .more, .perhaps])
        let frames = try XCTUnwrap((reply["pixelShift"] as? [String: Any])?["frames"] as? [String])
        XCTAssertEqual(frames.count, 32)
        XCTAssertEqual(URL(fileURLWithPath: frames[31]).lastPathComponent, "Roll 7 001-32.NEF")
        // The exposure, each frame as it is coming and once it has come, then the merge as it goes.
        XCTAssertEqual(reports.first?["stage"] as? String, "exposing")
        let receiving = reports.filter { $0["stage"] as? String == "receiving" }
        XCTAssertEqual(receiving.compactMap { $0["picture"] as? Int }, Array(1...32))
        XCTAssertTrue(receiving.allSatisfy { $0["progress"] as? Double == 0.5 })
        let coming = reports.filter { $0["stage"] as? String == "frames" }
        XCTAssertEqual(coming.compactMap { $0["frames"] as? Int }, Array(1...32))
        let merging = reports.filter { $0["stage"] as? String == "merging" }
        XCTAssertEqual(merging.compactMap { $0["progress"] as? Double }, [0, 0.5, 1])
        XCTAssertTrue(merging.allSatisfy { $0["frames"] as? Int == 32 })
        XCTAssertEqual(reports.count, 68)
        XCTAssertEqual(reports.last?["stage"] as? String, "merging")

        // A picture that is not a frame of a series is told of as it is taken.
        camera.series = []
        reports = []
        _ = try service.call(
            "cameraCapture", params: JSONSerialization.data(withJSONObject: ["folder": folder.path]),
            payload: nil, progress: { reports.append($0) })
        XCTAssertEqual(reports.compactMap { $0["stage"] as? String }, ["exposing", "receiving"])
        // A camera left magnifying shows the whole picture again.
        try camera.setMagnification(2)
        _ = try call("cameraCapture", ["folder": folder.path])
        XCTAssertEqual(camera.level, 0)
    }

    func testSeriesThatCannotBeMergedKeepsItsFramesAndSaysWhere() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("fotufilm-capture-\(UUID().uuidString)/Roll 3")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        _ = try call("cameraOpen", ["id": "usb:1"])
        // A series the camera stopped sending after three frames.
        tether.made[0].series = seriesFrames(3)
        XCTAssertThrowsError(try call("cameraCapture", ["folder": folder.path])) { error in
            XCTAssertTrue("\(error)".contains("3 of its 4 frames"), "\(error)")
            XCTAssertTrue("\(error)".contains("Pixel Shift Frames"), "\(error)")
        }
        let kept = folder.appendingPathComponent("Pixel Shift Frames")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: kept.path).sorted(),
                       ["Roll 3 001-1.NEF", "Roll 3 001-2.NEF", "Roll 3 001-3.NEF"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Pixel Shift Frames"])
    }

    func testFrameCarriesItsPictureOnceThereIsANewOne() throws {
        _ = try call("cameraOpen", ["id": "usb:1"])
        let none = try call("cameraFrame", ["after": 0, "waitMs": 0])
        XCTAssertEqual(none.json["sequence"] as? Int, 0)
        XCTAssertNil(none.json["payloads"])
        tether.made[0].sequence = 3
        let frame = try call("cameraFrame", ["after": 0, "waitMs": 0])
        XCTAssertEqual(frame.json["sequence"] as? Int, 3)
        XCTAssertEqual(frame.json["width"] as? Int, 640)
        XCTAssertEqual(frame.json["sharpness"] as? Double, 12.5)
        XCTAssertEqual(frame.json["view"] as? String, "whole")
        let range = try XCTUnwrap((frame.json["payloads"] as? [String: [Int]])?["jpeg"])
        XCTAssertEqual(Array(frame.payload[range[0]..<(range[0] + range[1])]), [0xFF, 0xD8, 0xFF, 0xD9])
    }

    func testFocusMagnifyAndFocusPointReachTheCamera() throws {
        _ = try call("cameraOpen", ["id": "usb:1"])
        XCTAssertEqual(try call("cameraFocus", ["steps": -40]).json["limit"] as? Bool, false)
        XCTAssertEqual(try call("cameraFocus", ["steps": -100]).json["limit"] as? Bool, true)
        _ = try call("cameraMagnify", ["level": 2])
        _ = try call("cameraFocusPoint", ["x": 0.25, "y": 1])
        let camera = tether.made[0]
        XCTAssertEqual(camera.lens, -140)
        XCTAssertEqual(camera.level, 2)
        XCTAssertEqual(camera.point?.0, 0.25)
        XCTAssertEqual(camera.point?.1, 1)
        XCTAssertThrowsError(try call("cameraFocus"))
    }

    func testOneCameraIsConnectedAtATime() throws {
        _ = try call("cameraOpen", ["id": "usb:1"])
        _ = try call("cameraOpen", ["id": "usb:2"])
        XCTAssertTrue(tether.made[0].closed)
        XCTAssertFalse(tether.made[1].closed)
        _ = try call("cameraClose")
        XCTAssertTrue(tether.made[1].closed)
        XCTAssertThrowsError(try call("cameraFrame", ["after": 0])) { error in
            XCTAssertEqual("\(error)", "No camera is connected.")
        }
    }

    func testCameraThatIsGoneSaysSo() {
        XCTAssertThrowsError(try call("cameraOpen", ["id": "usb:9"])) { error in
            XCTAssertEqual("\(error)", "That camera is no longer connected.")
        }
    }

    func testWithoutATetherThereIsNoScan() throws {
        service.cameras.tether = nil
        XCTAssertEqual(try call("cameraList").json["cameras"] as? [[String: String]], [])
        XCTAssertThrowsError(try call("cameraOpen", ["id": "usb:1"]))
        var platform = HostPlatform.current
        platform.cameras = nil
        XCTAssertEqual(platform.capabilities["cameraScan"] as? Bool, false)
        #if os(macOS)
        XCTAssertEqual(HostPlatform.current.capabilities["cameraScan"] as? Bool, true)
        #endif
    }
}
