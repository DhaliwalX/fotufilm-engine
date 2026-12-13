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
    func capture() throws -> [(name: String, data: Data)]
    func close()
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

    /// Saves a picture into `folder` under the camera's name for it, or that name with a number
    /// when the folder has one already: a camera starts its numbers again, and nothing in the
    /// folder is written over. Answers where it was saved.
    static func save(_ picture: (name: String, data: Data), into folder: URL) throws -> URL {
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
}

/// The scan session's camera calls: `cameraList`, `cameraOpen`, `cameraFrame` (a live-view
/// picture, waited for), `cameraFocus`, `cameraMagnify`, `cameraFocusPoint`, `cameraCapture` (a
/// picture taken and saved into a folder) and `cameraClose`.
/// They hold no engine state, so a host may make them beside its develops, and `cameraFrame`
/// beside the others.
extension HostService {
    static let cameraMethods: Set<String> = [
        "cameraList", "cameraOpen", "cameraFrame", "cameraFocus", "cameraMagnify", "cameraFocusPoint",
        "cameraCapture", "cameraClose",
    ]

    func camera(_ method: String, parameters: [String: Any]) throws -> Answer {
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
                let files = try cameras.camera().capture().map {
                    try HostCameras.save($0, into: directory).path
                }
                return try answer(["files": files])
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
