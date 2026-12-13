import Foundation

/// Nikon's live view and manual focus drive, as its Z and D bodies take them over PTP.
final class NikonDriver: TetherDriver {
    enum Operation {
        static let deviceReady: UInt16 = 0x90C8
        static let startLiveView: UInt16 = 0x9201
        static let endLiveView: UInt16 = 0x9202
        static let getLiveViewImage: UInt16 = 0x9203
        static let mfDrive: UInt16 = 0x9204
        static let changeAfArea: UInt16 = 0x9205
    }

    enum Response {
        static let invalidStatus: UInt16 = 0xA004
        static let notLiveView: UInt16 = 0xA00B
        static let mfDriveStepEnd: UInt16 = 0xA00C
        static let mfDriveStepInsufficiency: UInt16 = 0xA00E
        static let bulbReleaseBusy: UInt16 = 0xA200
        static let silentReleaseBusy: UInt16 = 0xA201
    }

    enum Property {
        static let recordingMedia: UInt16 = 0xD10B
        static let liveViewStatus: UInt16 = 0xD1A2
        static let liveViewImageZoomRatio: UInt16 = 0xD1A3
        static let liveViewProhibitCondition: UInt16 = 0xD1A4
        static let liveViewZoomArea: UInt16 = 0xD1BD
    }

    /// The most one MfDrive may ask for.
    static let largestDrive = 32767

    static func drives(_ info: PTPDeviceInfo) -> Bool {
        info.manufacturer.lowercased().contains("nikon")
    }

    private let session: PTPSession
    private let info: PTPDeviceInfo
    /// The zoom property this body has, its type, and its values from the whole picture up.
    private var zoom: (property: UInt16, type: UInt16, values: [Int64])?
    /// Where pictures were recorded before `start` sent them to the computer, to put back.
    private var recordingMedia: Int64?
    /// The live view's own coordinates, read from the header of its pictures.
    private var whole: (width: Int, height: Int)?
    private var lastRestart = Date.distantPast

    init(session: PTPSession, info: PTPDeviceInfo) {
        self.session = session
        self.info = info
    }

    var magnifications: Int { max(0, (zoom?.values.count ?? 1) - 1) }
    var movesFocusPoint: Bool { whole != nil }

    func start() throws {
        try startLiveView()
        zoom = try readZoom()
    }

    private func startLiveView() throws {
        let status = try session.propertyValue(Property.liveViewStatus, type: 0x0002)?.integer
        if status == 1 { return }
        if var condition = try session.propertyValue(Property.liveViewProhibitCondition, type: 0x0006)?.integer,
           condition != 0 {
            // With no card to record to, the camera shows a live view only once pictures are
            // sent to the computer instead.
            if condition & (1 << 14) != 0,
               let media = try session.propertyValue(Property.recordingMedia, type: 0x0002)?.integer,
               try session.setProperty(Property.recordingMedia, to: 1, type: 0x0002) == PTP.Response.ok {
                recordingMedia = recordingMedia ?? media
                condition = try session.propertyValue(Property.liveViewProhibitCondition, type: 0x0006)?
                    .integer ?? 0
            }
            if let reason = Self.prohibition(condition) {
                throw TetherError(.notReady, "\(info.model) cannot start its live view: \(reason).")
            }
        }
        let answer = try session.send(Operation.startLiveView)
        switch answer.code {
        case PTP.Response.ok, PTP.Response.deviceBusy:
            break
        case PTP.Response.operationNotSupported, PTP.Response.accessDenied, PTP.Response.sessionNotOpen:
            // A body that is switched off or asleep still answers, with only file transfer.
            throw TetherError(.notReady, "\(info.model) is connected but is not taking commands. "
                + "Switch the camera on, wake it, and try again.")
        default:
            throw PTPSession.refusal(answer.code, doing: "start its live view")
        }
        let ready = try waitUntilReady(for: 3)
        guard ready == PTP.Response.ok else {
            throw PTPSession.refusal(ready, doing: "start its live view")
        }
    }

    /// Why the camera will not show a live view, most likely first; nil when nothing forbids it.
    static func prohibition(_ condition: Int64) -> String? {
        let reasons: [(Int64, String)] = [
            (8, "the battery is exhausted"),
            (17, "the camera is too hot"),
            (14, "there is no memory card to record to, or it is write-protected"),
            (20, "the memory card is not formatted"),
            (19, "the memory card has an error"),
            (18, "the memory card is write-protected"),
            (15, "it is still processing a picture"),
            (12, "a picture is waiting to be transferred"),
            (22, "the mirror is up"),
            (21, "the shutter speed is Bulb"),
            (31, "the mode dial is not at P, S, A or M"),
            (4, "the shutter button is held down"),
            (2, "it is busy with another operation"),
        ]
        // A retracting lens lifts its own prohibition in a moment.
        let lasting = condition & ~(1 << 24)
        if lasting == 0 { return nil }
        for (bit, reason) in reasons where lasting & (1 << bit) != 0 { return reason }
        return String(format: "the camera reports condition %08X", UInt32(truncatingIfNeeded: lasting))
    }

    /// Asks until the camera is no longer busy; answers its last word.
    private func waitUntilReady(for seconds: TimeInterval) throws -> UInt16 {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let code = try session.send(Operation.deviceReady).code
            if code == Response.silentReleaseBusy { return PTP.Response.ok }
            if code != PTP.Response.deviceBusy && code != Response.bulbReleaseBusy { return code }
            if Date() >= deadline { return code }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    private func readZoom() throws -> (property: UInt16, type: UInt16, values: [Int64])? {
        for property in [Property.liveViewImageZoomRatio, Property.liveViewZoomArea] {
            guard let description = try session.propertyDescription(property), description.writable,
                  description.choices.count > 1, description.choices.contains(0) else { continue }
            // Zero is the whole picture. A zoom ratio grows with its value; a zoom area is the
            // width shown, so the smaller it is the more it is magnified.
            let steps = description.choices.filter { $0 != 0 }.sorted()
            let ascending = property == Property.liveViewImageZoomRatio
            return (property, description.type, [0] + (ascending ? steps : steps.reversed()))
        }
        return nil
    }

    func frame() throws -> Data? {
        let answer = try session.send(Operation.getLiveViewImage)
        switch answer.code {
        case PTP.Response.ok:
            guard let picture = JPEGStream.picture(in: answer.data) else { return nil }
            readHeader(answer.data)
            return picture
        case PTP.Response.deviceBusy, Response.invalidStatus:
            return nil
        case Response.notLiveView:
            // The camera ends its live view by itself after a while; start it again, but not in
            // a tight loop while something forbids it.
            guard Date().timeIntervalSince(lastRestart) > 1 else { return nil }
            lastRestart = Date()
            try startLiveView()
            return nil
        default:
            throw PTPSession.refusal(answer.code, doing: "send its live view")
        }
    }

    /// The header before each picture gives the live view's own coordinates, big-endian: the
    /// picture's size, then the whole frame's. It is trusted only when it reads as a picture no
    /// larger than its frame, since its layout differs between bodies.
    private func readHeader(_ data: Data) {
        guard whole == nil, data.count >= 8 else { return }
        let bytes = [UInt8](data.prefix(8))
        func value(_ offset: Int) -> Int { Int(bytes[offset]) << 8 | Int(bytes[offset + 1]) }
        let width = value(0), height = value(2), wholeWidth = value(4), wholeHeight = value(6)
        let plausible = (160...8192).contains(width) && (120...8192).contains(height)
            && (width...16384).contains(wholeWidth) && (height...16384).contains(wholeHeight)
        if plausible { whole = (wholeWidth, wholeHeight) }
    }

    func focus(steps: Int) throws -> Bool {
        var remaining = abs(steps)
        // 1 drives towards the camera, 2 towards infinity.
        let direction: UInt32 = steps < 0 ? 1 : 2
        while remaining > 0 {
            let amount = min(remaining, Self.largestDrive)
            remaining -= amount
            let answer = try session.send(Operation.mfDrive, [direction, UInt32(amount)])
            switch answer.code {
            case PTP.Response.ok:
                break
            case Response.mfDriveStepEnd, Response.mfDriveStepInsufficiency:
                return true
            case Response.notLiveView:
                throw TetherError(.notReady, "The focus can be driven only while the live view is on.")
            default:
                throw TetherError(.unsupported, String(
                    format: "\(info.model) did not drive the focus (code %04X). It needs an autofocus "
                        + "lens, with the lens and the camera set to autofocus.", answer.code))
            }
            switch try waitUntilReady(for: 5) {
            case PTP.Response.ok:
                continue
            case Response.mfDriveStepEnd, Response.mfDriveStepInsufficiency:
                return true
            case let code:
                throw PTPSession.refusal(code, doing: "drive the focus")
            }
        }
        return false
    }

    func setMagnification(_ level: Int) throws {
        guard let zoom, zoom.values.indices.contains(level) else {
            throw TetherError(.unsupported, "\(info.model) does not magnify its live view over USB.")
        }
        let code = try session.setProperty(zoom.property, to: zoom.values[level], type: zoom.type)
        guard code == PTP.Response.ok else {
            throw PTPSession.refusal(code, doing: "magnify its live view")
        }
    }

    func setFocusPoint(x: Double, y: Double) throws {
        guard let whole else {
            throw TetherError(.unsupported, "\(info.model) does not move its focus area over USB.")
        }
        let column = UInt32((min(max(x, 0), 1) * Double(whole.width - 1)).rounded())
        let row = UInt32((min(max(y, 0), 1) * Double(whole.height - 1)).rounded())
        try session.expect(Operation.changeAfArea, [column, row], doing: "move its focus area")
    }

    func stop() {
        if let zoom, zoom.values.count > 1 {
            _ = try? session.setProperty(zoom.property, to: 0, type: zoom.type)
        }
        _ = try? session.send(Operation.endLiveView)
        if let recordingMedia {
            _ = try? session.setProperty(Property.recordingMedia, to: recordingMedia, type: 0x0002)
        }
    }
}
