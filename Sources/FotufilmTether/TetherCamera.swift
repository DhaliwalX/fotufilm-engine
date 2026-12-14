import Foundation

/// How a camera is reached.
public enum TetherConnection: String, Equatable {
    case usb
    /// Wi-Fi or Ethernet: the camera is on this computer's network.
    case network
}

/// A camera a scan session can connect to.
public struct TetherCameraDescription: Equatable {
    /// Names the camera for `TetherCameras.open`, for as long as it stays connected.
    public var id: String
    public var name: String
    public var connection = TetherConnection.usb
}

/// One live-view picture.
public struct TetherFrame {
    /// Counts the pictures since the camera was opened, from 1.
    public var sequence: Int
    public var jpeg: Data
    public var width: Int
    public var height: Int
    /// How sharp the middle of the picture is (`FocusMeasure`); nil where it is not measured.
    public var sharpness: Double?
    /// Names what the picture shows, the part of the frame and its size: sharpness compares only
    /// between pictures of one view.
    public var view = ""
}

/// A connected camera: its live view fetched on a thread of its own, and its focus driven
/// between the pictures. Every method may be called from any thread.
public final class TetherCamera {
    public let name: String
    public let connection: TetherConnection
    public let magnifications: Int
    public let movesFocusPoint: Bool
    /// Whether the camera takes pictures when told to.
    public let captures: Bool
    /// Where the camera's focus area was when it was connected, 0 to 1 across and down the
    /// whole picture; nil when the camera does not say.
    public let focusPoint: (x: Double, y: Double)?

    private let driver: TetherDriver
    private let release: () -> Void
    /// Held around every word with the camera.
    private let wire = NSLock()
    /// Guards what the live view's thread hands over, and wakes who waits for it.
    private let state = NSCondition()
    private var newest: TetherFrame?
    private var failure: TetherError?
    private var running = true
    private var finished = false
    /// Commands waiting for the wire: the live view steps aside for them.
    private var waiting = 0

    /// The fewest seconds between pictures: a camera's live view is 30 a second at most.
    private static let interval = 1.0 / 30

    init(name: String, connection: TetherConnection = .usb, driver: TetherDriver,
         release: @escaping () -> Void) throws {
        self.name = name
        self.connection = connection
        self.driver = driver
        self.release = release
        do {
            try driver.start()
        } catch {
            driver.stop()
            release()
            throw error
        }
        magnifications = driver.magnifications
        movesFocusPoint = driver.movesFocusPoint
        captures = driver.captures
        focusPoint = driver.focusPoint
        // The thread holds the camera only while it fetches, so a camera nobody keeps is let go.
        let thread = Thread { [weak self] in
            var misses = 0
            while true {
                let began = Date()
                guard let proceed = self?.step(&misses) else { return }
                guard proceed else {
                    self?.finish()
                    return
                }
                Thread.sleep(forTimeInterval: max(0.002, Self.interval - Date().timeIntervalSince(began)))
            }
        }
        thread.name = "fotufilm-live-view"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    deinit {
        // Nothing is being fetched once nobody holds the camera: there is no thread to wait for.
        end(waiting: false)
    }

    private func finish() {
        state.lock()
        finished = true
        state.broadcast()
        state.unlock()
    }

    /// Fetches one picture; answers whether to go on.
    private func step(_ misses: inout Int) -> Bool {
        state.lock()
        let (go, yield) = (running, waiting > 0)
        state.unlock()
        guard go else { return false }
        if yield { return true }
        do {
            wire.lock()
            let jpeg: Data?
            let view: String
            do {
                jpeg = try driver.frame()
                view = driver.view
            } catch {
                wire.unlock()
                throw error
            }
            wire.unlock()
            guard let jpeg else {
                // Two seconds without a picture and the camera is taken for stuck.
                misses += 1
                if misses > 60 {
                    throw TetherError(.transport, "\(name) stopped sending its live view.")
                }
                return true
            }
            misses = 0
            var frame = TetherFrame(sequence: 0, jpeg: jpeg, width: 0, height: 0, sharpness: nil, view: view)
            #if canImport(ImageIO)
            if let measured = FocusMeasure.measure(jpeg: jpeg) {
                frame.width = measured.width
                frame.height = measured.height
                frame.sharpness = measured.sharpness
            }
            #endif
            state.lock()
            frame.sequence = (newest?.sequence ?? 0) + 1
            newest = frame
            state.broadcast()
            state.unlock()
            return true
        } catch {
            state.lock()
            failure = error as? TetherError ?? TetherError(.transport, "\(error)")
            state.broadcast()
            state.unlock()
            return false
        }
    }

    /// The newest picture once it is newer than `sequence`, waiting up to `timeout` seconds for
    /// one; nil when none came in time. Throws once the live view has failed.
    public func frame(after sequence: Int, timeout: TimeInterval) throws -> TetherFrame? {
        let deadline = Date().addingTimeInterval(timeout)
        state.lock()
        defer { state.unlock() }
        while true {
            if let newest, newest.sequence > sequence { return newest }
            if let failure { throw failure }
            if !running { throw TetherError(.disconnected, "\(name) is no longer connected.") }
            if !state.wait(until: deadline) { return nil }
        }
    }

    /// Runs one command between the live view's pictures.
    private func command<T>(_ body: () throws -> T) throws -> T {
        state.lock()
        if let failure {
            state.unlock()
            throw failure
        }
        guard running else {
            state.unlock()
            throw TetherError(.disconnected, "\(name) is no longer connected.")
        }
        waiting += 1
        state.unlock()
        wire.lock()
        defer {
            wire.unlock()
            state.lock()
            waiting -= 1
            state.unlock()
        }
        return try body()
    }

    /// Drives the lens `steps` of its smallest movement, towards infinity when positive, and
    /// answers whether it reached the end of its travel.
    public func focus(steps: Int) throws -> Bool {
        guard steps != 0 else { return false }
        return try command { try driver.focus(steps: steps) }
    }

    /// Shows the whole picture (0) or magnifies it (1 to `magnifications`).
    public func setMagnification(_ level: Int) throws {
        try command { try driver.setMagnification(level) }
    }

    /// Centres the focus area and the magnified view on a point of the whole picture, 0 to 1
    /// across and down.
    public func setFocusPoint(x: Double, y: Double) throws {
        try command { try driver.setFocusPoint(x: x, y: y) }
    }

    /// Takes a picture as the camera is set and answers its file, or files when the camera
    /// makes more than one of each picture. The live view waits meanwhile. Of a camera set to
    /// take a series at one release, `more` is asked as each picture comes whether the pictures
    /// there are are all of it, and the rest are waited for.
    /// `told` hears how far along it is, on the thread that asked for the picture.
    public func capture(told: ((TetherCaptureStep) -> Void)? = nil,
                        more: (([TetherPicture]) -> TetherSeries)? = nil) throws -> [TetherPicture] {
        try command { try driver.capture(told: told, more: more) }
    }

    /// Ends the live view and lets the camera go. Safe to call twice.
    public func close() {
        end(waiting: true)
    }

    private func end(waiting wait: Bool) {
        state.lock()
        guard running else {
            state.unlock()
            return
        }
        running = false
        state.broadcast()
        // The live view's thread finishes the picture it is fetching first.
        let deadline = Date().addingTimeInterval(3)
        while wait, !finished, state.wait(until: deadline) {}
        state.unlock()
        wire.lock()
        driver.stop()
        release()
        wire.unlock()
    }
}

/// The cameras this computer can tether.
public enum TetherCameras {
    /// Whether this build can reach cameras at all.
    public static var isAvailable: Bool {
        #if canImport(IOUSBHost) || os(iOS)
        return true
        #else
        return simulated
        #endif
    }

    /// What this device calls itself to a camera on the network, where the system does not
    /// say: an app sets it once, before cameras are looked for.
    public static var computerName = "Fotufilm"

    /// Whether the person has refused this app the control of cameras on USB, which an iPhone
    /// or iPad asks them for the first time cameras are listed.
    public static var controlRefused: Bool {
        #if os(iOS) && canImport(ImageCaptureCore)
        return ImageCaptureCameras.shared.controlRefused
        #else
        return false
        #endif
    }

    /// Whether a simulated camera stands in the list (`FOTUFILM_TETHER_SIMULATOR=1`).
    static var simulated: Bool {
        #if canImport(ImageIO)
        return ProcessInfo.processInfo.environment["FOTUFILM_TETHER_SIMULATOR"] == "1"
        #else
        return false
        #endif
    }

    /// The cameras connected now: those on USB and those found on the network. `address` is
    /// where the person said a network camera is, if they did.
    public static func list(address: String? = nil) -> [TetherCameraDescription] {
        var cameras: [(camera: TetherCameraDescription, tethers: Bool)] = []
        #if canImport(IOUSBHost)
        cameras += USBStillImageTransport.ports().map {
            (TetherCameraDescription(id: $0.id, name: $0.name), $0.vendorID == nikon)
        }
        #endif
        #if os(iOS) && canImport(ImageCaptureCore)
        cameras += ImageCaptureCameras.shared.ports().map {
            (TetherCameraDescription(id: $0.id, name: $0.name), $0.vendorID == nikon || $0.vendorID == 0)
        }
        #endif
        #if canImport(ImageIO)
        if simulated {
            cameras.append((TetherCameraDescription(id: SimulatedDriver.cameraID,
                                                    name: SimulatedDriver.cameraName), true))
        }
        #endif
        #if os(macOS) || os(iOS)
        // With something on USB, the network's first look is waited for: the person is to choose
        // among all the cameras, not to be given the one that was found soonest, and a phone
        // is not to be taken for the camera because the one on the network was not found yet.
        let patient = !cameras.isEmpty
        return offered(attached: cameras) {
            NetworkCameraFinder.shared.cameras(address: address, patient: patient)
        }
        #else
        return cameras.map(\.camera)
        #endif
    }

    /// Nikon's USB vendor number.
    static let nikon: UInt16 = 0x04B0

    /// The cameras to offer, of those attached and those on the network: every one that can be
    /// tethered, on USB first, for the person to choose among when there are several. A phone
    /// plugged in to charge is on USB as a camera too: what is attached and of no make that can
    /// be tethered is listed only when there is nothing else, where it says for itself why it
    /// cannot be used.
    static func offered(attached: [(camera: TetherCameraDescription, tethers: Bool)],
                        network: () -> [TetherCameraDescription]) -> [TetherCameraDescription] {
        let cameras = attached.filter(\.tethers).map(\.camera) + network()
        return cameras.isEmpty ? attached.map(\.camera) : cameras
    }

    /// Connects to a listed camera and starts its live view. It waits for the camera, so it is
    /// not to be called on the main thread: an iPhone's or iPad's USB cameras answer there.
    public static func open(_ id: String) throws -> TetherCamera {
        #if canImport(ImageIO)
        if id == SimulatedDriver.cameraID, simulated {
            return try TetherCamera(name: SimulatedDriver.cameraName, driver: SimulatedDriver(), release: {})
        }
        #endif
        #if os(macOS) || os(iOS)
        if let address = NetworkCameraAddress(id: id) { return try NetworkCameras.open(address) }
        #endif
        #if os(iOS) && canImport(ImageCaptureCore)
        guard let port = ImageCaptureCameras.shared.port(id) else {
            throw TetherError(.disconnected, "That camera is no longer connected.")
        }
        return try open(transport: ImageCaptureTransport(device: port.device), fallbackName: port.name)
        #elseif canImport(IOUSBHost)
        guard let port = USBStillImageTransport.ports().first(where: { $0.id == id }) else {
            throw TetherError(.disconnected, "That camera is no longer connected.")
        }
        return try open(transport: USBStillImageTransport(port: port), fallbackName: port.name)
        #else
        throw TetherError(.unsupported, "This computer cannot connect to cameras.")
        #endif
    }

    /// Opens a session over `transport` and hands the camera to the driver for its make.
    static func open(transport: PTPTransport, fallbackName: String,
                     connection: TetherConnection = .usb) throws -> TetherCamera {
        try open(session: PTPSession(transport: transport), fallbackName: fallbackName,
                 connection: connection)
    }

    /// Hands the camera of `session` to the driver for its make. `begun` says the session is
    /// already open.
    static func open(session: PTPSession, begun: Bool = false, fallbackName: String,
                     connection: TetherConnection = .usb) throws -> TetherCamera {
        let info: PTPDeviceInfo
        do {
            info = try begun ? session.describe() : session.start()
        } catch {
            session.close()
            throw error
        }
        let name = info.model.isEmpty ? fallbackName : displayName(info)
        guard NikonDriver.drives(info) else {
            session.close()
            throw TetherError(.unsupported, "\(name) is connected, but Fotufilm cannot show its live "
                + "view yet. Nikon cameras are supported.")
        }
        return try TetherCamera(name: name, connection: connection,
                                driver: NikonDriver(session: session, info: info), release: session.close)
    }

    /// The maker's short name before the model, as a camera is spoken of: "Nikon Z6III", which
    /// the camera itself calls "Z6_3".
    static func displayName(_ info: PTPDeviceInfo) -> String {
        var model = info.model
        for (suffix, numeral) in [("_2", "II"), ("_3", "III")] where model.hasSuffix(suffix) {
            model = model.dropLast(suffix.count) + numeral
        }
        let maker = info.manufacturer.split(separator: " ").first.map(String.init) ?? ""
        if maker.isEmpty || model.lowercased().hasPrefix(maker.lowercased()) { return model }
        return "\(maker.prefix(1).uppercased())\(maker.dropFirst().lowercased()) \(model)"
    }
}
