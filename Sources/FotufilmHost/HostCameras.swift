import Foundation

/// One live-view picture from a tethered camera.
struct HostCameraFrame {
    /// Counts the pictures since the camera was connected, from 1.
    var sequence: Int
    var jpeg: Data
    var width: Int
    var height: Int
    /// How sharp the middle of the picture is; it peaks where the lens is focused.
    var sharpness: Double?
    /// Names what the picture shows, the part of the frame and its size: sharpness compares only
    /// between pictures of one view.
    var view = ""
}

/// A camera connected for a scan session: its live view and its focus drive.
protocol HostCamera: AnyObject {
    var name: String { get }
    /// How the camera is reached: "usb" or "network".
    var connectionName: String { get }
    /// The live view's steps of magnification beyond the whole picture.
    var magnifications: Int { get }
    /// Whether the magnified area can be moved about the picture.
    var movesFocusPoint: Bool { get }
    /// Whether the camera takes pictures when told to.
    var captures: Bool { get }
    /// Where the camera's focus area was when it was connected, 0 to 1 across and down the
    /// whole picture; nil when the camera does not say.
    var focusPoint: (x: Double, y: Double)? { get }
    /// The newest picture once it is newer than `sequence`, waiting up to `timeout` seconds;
    /// nil when none came.
    func frame(after sequence: Int, timeout: TimeInterval) throws -> HostCameraFrame?
    /// Drives the lens by its smallest steps, towards infinity when positive; answers whether it
    /// reached the end of its travel.
    func focus(steps: Int) throws -> Bool
    func setMagnification(_ level: Int) throws
    func setFocusPoint(x: Double, y: Double) throws
    /// Takes a picture and answers its file, or files, each with the name the camera gave it.
    /// A camera set to take a series at one release sends its frames one after another: `more`
    /// is asked, as each comes, what is to come after those there are, and that is waited for.
    /// `told` hears how far along the capture is. The live view shows the whole picture after.
    func capture(told: ((HostCameraStep) -> Void)?,
                 more: (([HostCameraPicture]) -> HostCameraSeries)?) throws -> [HostCameraPicture]
    func close()
}

/// How far along a capture is: the camera is exposing, or a picture is coming from it, which of
/// the release's from 1 and how much of it, 0 to 1.
enum HostCameraStep: Equatable {
    case exposing
    case receiving(picture: Int, fraction: Double)
}

/// What is to come of a capture after the pictures it has brought: nothing, perhaps the frames
/// of a longer series than the one they could be all of, or frames for certain.
enum HostCameraSeries {
    case over, perhaps, more
}

/// A picture a camera took: its file, the name the camera gave it, and whether that name is one
/// the camera counts its pictures by (one kept in a camera's memory has the same name each time).
struct HostCameraPicture {
    var name: String
    var data: Data
    var counted = true
}

/// Finds and connects cameras (`HostCameras+Tether.swift`).
protocol HostCameraTether {
    /// The cameras connected now; `address` is where the person said a network camera is.
    func cameras(address: String?) -> [(id: String, name: String, connection: String)]
    func connect(_ id: String) throws -> HostCamera
}

/// The camera a scan session has connected: one at a time.
final class HostCameras {
    /// Where cameras come from; tests connect one of their own.
    var tether: HostCameraTether?
    private let lock = NSLock()
    private var connected: HostCamera?

    init(tether: HostCameraTether?) {
        self.tether = tether
    }

    deinit {
        connected?.close()
    }

    func connect(_ id: String) throws -> HostCamera {
        guard let tether else {
            throw HostEngine.Failure(description: "This host cannot connect to cameras.")
        }
        disconnect()
        let camera = try tether.connect(id)
        lock.withLock { connected = camera }
        return camera
    }

    func camera() throws -> HostCamera {
        guard let camera = lock.withLock({ connected }) else {
            throw HostEngine.Failure(description: "No camera is connected.")
        }
        return camera
    }

    func disconnect() {
        let camera = lock.withLock { () -> HostCamera? in
            defer { connected = nil }
            return connected
        }
        camera?.close()
    }

    /// Saves a picture into `folder` under its name, or that name with a number when the folder
    /// has one already: a camera starts its numbers again, and nothing in the folder is written
    /// over. Answers where it was saved.
    static func save(_ picture: HostCameraPicture, into folder: URL) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        // The camera's name, with nothing in it that leaves the folder.
        var name = (picture.name as NSString).lastPathComponent
        if name.isEmpty || name.hasPrefix(".") { name = "Frame" }
        let stem = (name as NSString).deletingPathExtension, kind = (name as NSString).pathExtension
        // Whole or not at all: the picture is written beside its place, then moved into it, and a
        // move never takes the place of a file that is there.
        let part = folder.appendingPathComponent(".\(UUID().uuidString).part")
        try picture.data.write(to: part)
        var file = folder.appendingPathComponent(name)
        var number = 2
        while true {
            do {
                try manager.moveItem(at: part, to: file)
                break
            } catch CocoaError.fileWriteFileExists where number < 10_000 {
                file = folder.appendingPathComponent(kind.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(kind)")
                number += 1
            } catch {
                try? manager.removeItem(at: part)
                throw error
            }
        }
        return file
    }

    /// Names the pictures of one capture the camera did not count as frames of `folder`, after
    /// the folder and the next number in it: "Roll 12 007.NEF", a raw and its JPEG alike. The
    /// number follows the highest there, so a frame thrown away does not give its number to
    /// another.
    static func numbered(_ pictures: [HostCameraPicture], in folder: URL) -> [HostCameraPicture] {
        guard pictures.contains(where: { !$0.counted }) else { return pictures }
        let stem = nextFrame(in: folder)
        return pictures.map { picture in
            guard !picture.counted else { return picture }
            let kind = (picture.name as NSString).pathExtension
            return HostCameraPicture(name: kind.isEmpty ? stem : "\(stem).\(kind)", data: picture.data)
        }
    }

    /// Puts a file out of the roll: in the Trash, where it can be had back. Tests remove theirs.
    /// Foundation has a Trash only on Apple's systems; elsewhere the file is refused, not deleted.
    nonisolated(unsafe) static var discard: (URL) throws -> Void = {
        #if canImport(Darwin)
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        #else
        throw CocoaError(.featureUnsupported, userInfo: [NSFilePathErrorKey: $0.path])
        #endif
    }

    /// The files one frame of a roll is: `file`, the others of its name beside it (a raw's
    /// JPEG), and the frames a merged pixel shift picture was made from.
    static func frameFiles(_ file: URL) -> [URL] {
        let folder = file.deletingLastPathComponent()
        let stem = file.deletingPathExtension().lastPathComponent
        let manager = FileManager.default
        func files(in folder: URL, where belongs: (String) -> Bool) -> [URL] {
            ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
                .filter { !$0.hasPrefix(".") && belongs(($0 as NSString).deletingPathExtension) }
                .map(folder.appendingPathComponent)
        }
        let beside = files(in: folder) { $0 == stem }.filter { $0.lastPathComponent != file.lastPathComponent }
        let merged = files(in: folder.appendingPathComponent(pixelShiftFolder, isDirectory: true)) { name in
            guard name.hasPrefix(stem + "-") else { return false }
            let number = name.dropFirst(stem.count + 1)
            return !number.isEmpty && number.allSatisfy(\.isNumber)
        }
        return [file] + beside + merged
    }

    /// Discards a frame for its retake, and answers whether it left: one that could not be
    /// moved stays, and the retake is saved as the roll's next frame beside it.
    static func discardFrame(_ file: URL) -> Bool {
        let files = frameFiles(file)
        do {
            try discard(files[0])
        } catch {
            return false
        }
        for other in files.dropFirst() { try? discard(other) }
        return true
    }

    /// The name of the next frame of `folder`, without a kind: the folder's own and the number
    /// after the highest in it.
    static func nextFrame(in folder: URL) -> String {
        var roll = folder.lastPathComponent
        if roll.isEmpty || roll == "/" || roll.hasPrefix(".") { roll = "Frame" }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let last = names.compactMap { name -> Int? in
            let stem = (name as NSString).deletingPathExtension
            guard stem.hasPrefix(roll + " ") else { return nil }
            let digits = stem.dropFirst(roll.count + 1)
            return digits.allSatisfy(\.isASCII) ? Int(digits) : nil
        }.max() ?? 0
        return roll + " " + String(format: "%03d", last + 1)
    }
}

/// The scan session's camera calls: `cameraList`, `cameraOpen`, `cameraFrame` (a live-view
/// picture, waited for), `cameraFocus`, `cameraMagnify`, `cameraFocusPoint`, `cameraCapture` (a
/// picture taken and saved into a folder, a pixel shift series merged into one:
/// `HostCameras+PixelShift.swift`; with `replace`, in the place of a frame of the folder, which
/// goes to the Trash) and `cameraClose`.
/// They hold no engine state, so a host may make them beside its develops, and `cameraFrame`
/// beside the others.
extension HostService {
    static let cameraMethods: Set<String> = [
        "cameraList", "cameraOpen", "cameraFrame", "cameraFocus", "cameraMagnify", "cameraFocusPoint",
        "cameraCapture", "cameraClose",
    ]

    /// `progress` is told how far along a capture is: `{stage: "exposing"}` once the camera has
    /// taken the release, `{stage: "receiving", picture, progress}` as each picture comes from
    /// it, 0 to 1, and of a pixel shift series `{stage: "frames", frames}` as each frame has
    /// come, then `{stage: "merging", frames, progress}`, 0 to 1.
    func camera(_ method: String, parameters: [String: Any],
                progress: (([String: Any]) -> Void)? = nil) throws -> Answer {
        do {
            switch method {
            case "cameraList":
                let address = (parameters["address"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                return try answer(["cameras": (cameras.tether?.cameras(address: address) ?? []).map {
                    ["id": $0.id, "name": $0.name, "connection": $0.connection]
                }])
            case "cameraOpen":
                guard let id = parameters["id"] as? String else {
                    throw HostEngine.Failure(description: "No camera was named.")
                }
                let camera = try cameras.connect(id)
                var opened: [String: Any] = ["name": camera.name,
                                             "connection": camera.connectionName,
                                             "magnifications": camera.magnifications,
                                             "focusPoint": camera.movesFocusPoint,
                                             "capture": camera.captures]
                if let point = camera.focusPoint { opened["point"] = [point.x, point.y] }
                return try answer(opened)
            case "cameraFrame":
                let after = parameters["after"] as? Int ?? 0
                let wait = min(max(parameters["waitMs"] as? Double ?? 250, 0), 2000) / 1000
                guard let frame = try cameras.camera().frame(after: after, timeout: wait) else {
                    return try answer(["sequence": after])
                }
                var body: [String: Any] = ["sequence": frame.sequence, "width": frame.width,
                                           "height": frame.height, "view": frame.view]
                if let sharpness = frame.sharpness, sharpness.isFinite { body["sharpness"] = sharpness }
                return try answer(body, images: ["jpeg": [UInt8](frame.jpeg)])
            case "cameraFocus":
                guard let steps = parameters["steps"] as? Int, abs(steps) <= 1_000_000 else {
                    throw HostEngine.Failure(description: "A focus drive needs a number of steps.")
                }
                return try answer(["limit": try cameras.camera().focus(steps: steps)])
            case "cameraCapture":
                guard let folder = parameters["folder"] as? String, folder.hasPrefix("/") else {
                    throw HostEngine.Failure(description: "A picture needs a folder to be saved into.")
                }
                let directory = URL(fileURLWithPath: folder, isDirectory: true)
                // A retake: the picture takes the place of a frame of the folder.
                let retaken = (parameters["replace"] as? String).map { URL(fileURLWithPath: $0) }
                if let retaken, retaken.deletingLastPathComponent().standardizedFileURL.path
                    != directory.standardizedFileURL.path {
                    throw HostEngine.Failure(description: "The frame to retake is not in the folder.")
                }
                let pictures = try cameras.camera().capture(told: { step in
                    switch step {
                    case .exposing:
                        progress?(["stage": "exposing"])
                    case let .receiving(picture, fraction):
                        progress?(["stage": "receiving", "picture": picture, "progress": fraction])
                    }
                }, more: { pictures in
                    let (next, frames) = HostCameras.awaitsSeries(pictures)
                    if frames > 0 { progress?(["stage": "frames", "frames": frames]) }
                    return next
                })
                // The frame leaves only once there is a picture to take its place.
                let replaced = retaken.map(HostCameras.discardFrame)
                var reply = try HostCameras.store(pictures, in: directory) { frames, done in
                    progress?(["stage": "merging", "frames": frames, "progress": done])
                }
                if let replaced { reply["replaced"] = replaced }
                return try answer(reply)
            case "cameraMagnify":
                try cameras.camera().setMagnification(parameters["level"] as? Int ?? 0)
                return try answer([:])
            case "cameraFocusPoint":
                guard let x = parameters["x"] as? Double, let y = parameters["y"] as? Double else {
                    throw HostEngine.Failure(description: "A focus point needs a place in the picture.")
                }
                try cameras.camera().setFocusPoint(x: x, y: y)
                return try answer([:])
            default:
                cameras.disconnect()
                return try answer([:])
            }
        } catch let failure as HostEngine.Failure {
            throw failure
        } catch {
            // A camera's own words for what went wrong.
            throw HostEngine.Failure(description: "\(error)")
        }
    }
}
