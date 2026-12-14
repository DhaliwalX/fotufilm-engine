#if os(iOS) && canImport(ImageCaptureCore)
import Foundation
import ImageCaptureCore

/// A camera on an iPhone's or iPad's USB port, as the list names it.
struct ImageCaptureCameraPort {
    var id: String
    var name: String
    /// The maker's USB vendor number; 0 where the system does not say.
    var vendorID: UInt16
    var device: ICCameraDevice
}

/// The cameras plugged in to an iPhone or iPad. The system alone speaks to its USB port there:
/// cameras are found by its ImageCaptureCore browser, which is started, and the person asked
/// whether the app may control cameras, the first time the list is wanted.
final class ImageCaptureCameras: NSObject, ICDeviceBrowserDelegate {
    static let shared = ImageCaptureCameras()

    private let lock = NSLock()
    private var browser: ICDeviceBrowser?
    private var cameras: [ICCameraDevice] = []
    private var refused = false

    /// Whether the person has refused the app the control of cameras: none on USB can be
    /// reached until they allow it in Settings.
    var controlRefused: Bool { lock.withLock { refused } }

    /// The cameras plugged in, as found so far. Asking never waits.
    func ports() -> [ImageCaptureCameraPort] {
        start()
        return lock.withLock { cameras }.map(Self.port)
    }

    func port(_ id: String) -> ImageCaptureCameraPort? {
        ports().first { $0.id == id }
    }

    private static func port(_ camera: ICCameraDevice) -> ImageCaptureCameraPort {
        ImageCaptureCameraPort(id: "icc:\(camera.uuidString ?? camera.name ?? "camera")",
                               name: camera.name ?? "Camera",
                               vendorID: UInt16(truncatingIfNeeded: camera.usbVendorID),
                               device: camera)
    }

    private func start() {
        // The Simulator has no USB port, and its ImageCaptureCore does not ask about cameras.
        #if targetEnvironment(simulator)
        return
        #else
        guard lock.withLock({ browser == nil }) else { return }
        // The browser lives on the main thread, where it also answers.
        DispatchQueue.main.async { [self] in
            guard lock.withLock({ browser == nil }) else { return }
            let browser = ICDeviceBrowser()
            browser.delegate = self
            browser.browsedDeviceTypeMask = ICDeviceTypeMask(
                rawValue: ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue) ?? .camera
            lock.withLock { self.browser = browser }
            guard browser.responds(to: #selector(ICDeviceBrowser.requestControlAuthorization(completion:))) else {
                browser.start()
                return
            }
            browser.requestControlAuthorization { [self] status in
                lock.withLock { refused = status == .denied }
                DispatchQueue.main.async { browser.start() }
            }
        }
        #endif
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let camera = device as? ICCameraDevice else { return }
        lock.withLock {
            if !cameras.contains(where: { $0 === camera }) { cameras.append(camera) }
        }
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        lock.withLock { cameras.removeAll { $0 === device } }
    }
}

/// PTP through ImageCaptureCore: the system holds the camera's session and numbers the
/// transactions, and each operation is handed to it whole. It answers on the main thread, so
/// nothing here may be called there.
final class ImageCaptureTransport: NSObject, PTPTransport, ICCameraDeviceDelegate {
    let holdsSession = true

    private let device: ICCameraDevice
    private let lock = NSLock()
    private var closed = false

    /// Opens the camera's session, waiting up to `timeout` seconds for the system to have it.
    init(device: ICCameraDevice, timeout: TimeInterval = 15) throws {
        self.device = device
        super.init()
        guard !Thread.isMainThread else {
            throw TetherError(.transport, "The camera cannot be opened from the main thread.")
        }
        let opened = Waited<Error?>()
        DispatchQueue.main.async { [self] in
            device.delegate = self
            device.requestOpenSession(options: nil) { error in opened.give(error) }
        }
        guard let answer = opened.take(within: timeout) else {
            throw TetherError(.notReady, "\(device.name ?? "The camera") did not open. "
                + "Switch the camera on, wake it, and try again.")
        }
        if let error = answer {
            throw TetherError(.notReady, "\(device.name ?? "The camera") could not be opened: "
                + "\(error.localizedDescription)")
        }
    }

    func transact(code: UInt16, transaction: UInt32, parameters: [UInt32], dataOut: Data?,
                  timeout: TimeInterval) throws -> PTPAnswer {
        guard !Thread.isMainThread else {
            throw TetherError(.transport, "The camera cannot be spoken to from the main thread.")
        }
        guard !lock.withLock({ closed }) else {
            throw TetherError(.disconnected, "The camera is no longer connected.")
        }
        // The system puts its own transaction number in.
        let command = PTP.commandContainer(code: code, transaction: 0, parameters: parameters)
        let answered = Waited<(data: Data, response: Data, error: Error?)>()
        DispatchQueue.main.async { [device] in
            device.requestSendPTPCommand(command, outData: dataOut) { data, response, error in
                answered.give((data, response, error))
            }
        }
        guard let answer = answered.take(within: timeout) else {
            throw TetherError(.transport, "The camera stopped answering.")
        }
        if let error = answer.error {
            throw TetherError(.disconnected, "The camera's connection was lost: \(error.localizedDescription)")
        }
        guard let response = Self.response(answer.response) else {
            throw TetherError(.transport, "The camera answered out of protocol.")
        }
        return PTPAnswer(code: response.code, parameters: response.parameters,
                         data: Self.payload(answer.data, of: code))
    }

    func close() {
        guard !lock.withLock({ () -> Bool in
            let was = closed
            closed = true
            return was
        }) else { return }
        DispatchQueue.main.async { [device] in
            device.requestCloseSession(options: nil) { _ in }
        }
    }

    /// A response container's code and parameters: length, type, code, transaction, then the
    /// parameters, four bytes each.
    static func response(_ container: Data) -> (code: UInt16, parameters: [UInt32])? {
        let bytes = [UInt8](container)
        guard bytes.count >= PTP.headerLength else { return nil }
        let code = UInt16(bytes[6]) | UInt16(bytes[7]) << 8
        var parameters: [UInt32] = []
        var at = PTP.headerLength
        while at + 4 <= bytes.count, parameters.count < 5 {
            parameters.append(UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8
                | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24)
            at += 4
        }
        return (code, parameters)
    }

    /// What the camera sent, without the container's header where the system left it on: its
    /// length, the data type and the operation's own code say that it is one.
    static func payload(_ data: Data, of code: UInt16) -> Data {
        guard data.count >= PTP.headerLength else { return data }
        let bytes = [UInt8](data.prefix(PTP.headerLength))
        let length = Int(UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24)
        let type = UInt16(bytes[4]) | UInt16(bytes[5]) << 8
        let named = UInt16(bytes[6]) | UInt16(bytes[7]) << 8
        guard type == PTP.ContainerType.data.rawValue, named == code,
              length == data.count || length == 0 || length == Int(UInt32.max) else { return data }
        return data.subdata(in: data.startIndex + PTP.headerLength ..< data.endIndex)
    }

    // The camera's own catalogue of pictures is not used: the session takes them as they are made.
    func didRemove(_ device: ICDevice) {
        lock.withLock { closed = true }
    }

    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {}
    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        lock.withLock { closed = true }
    }

    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?,
                      for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?,
                      for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
}

/// One answer that comes from another thread, waited for with a limit; an answer that comes
/// after the wait gave up is dropped.
private final class Waited<Value> {
    private let arrived = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var value: Value?

    func give(_ value: Value) {
        lock.withLock { self.value = value }
        arrived.signal()
    }

    func take(within seconds: TimeInterval) -> Value? {
        guard arrived.wait(timeout: .now() + seconds) == .success else { return nil }
        return lock.withLock { value }
    }
}
#endif
