import Foundation

/// Nikon's live view and manual focus drive, as its Z and D bodies take them over PTP.
final class NikonDriver: TetherDriver {
    enum Operation {
        static let initiateCaptureRecInSdram: UInt16 = 0x90C0
        static let getEvent: UInt16 = 0x90C7
        static let deviceReady: UInt16 = 0x90C8
        static let startLiveView: UInt16 = 0x9201
        static let endLiveView: UInt16 = 0x9202
        static let getLiveViewImage: UInt16 = 0x9203
        static let mfDrive: UInt16 = 0x9204
        static let changeAfArea: UInt16 = 0x9205
        static let initiateCaptureRecInMedia: UInt16 = 0x9207
    }

    /// What the camera says has happened, when asked (`getEvent`).
    enum Event {
        static let objectAdded: UInt16 = 0x4002
        static let captureComplete: UInt16 = 0x400D
        static let objectAddedInSdram: UInt16 = 0xC101
        static let captureCompleteRecInSdram: UInt16 = 0xC102
    }

    /// The picture in the camera's memory, when the camera does not number it.
    static let pictureInMemory: UInt32 = 0xFFFF_0001

    enum Response {
        static let invalidStatus: UInt16 = 0xA004
        static let notLiveView: UInt16 = 0xA00B
        static let mfDriveStepEnd: UInt16 = 0xA00C
        static let mfDriveStepInsufficiency: UInt16 = 0xA00E
        static let bulbReleaseBusy: UInt16 = 0xA200
        static let silentReleaseBusy: UInt16 = 0xA201
    }

    enum Property {
        /// How the camera focuses while its live view is on: 0 single autofocus, 4 manual.
        static let focusMode: UInt16 = 0xD061
        static let recordingMedia: UInt16 = 0xD10B
        static let liveViewStatus: UInt16 = 0xD1A2
        static let liveViewImageZoomRatio: UInt16 = 0xD1A3
        static let liveViewProhibitCondition: UInt16 = 0xD1A4
        static let liveViewImageSize: UInt16 = 0xD1AC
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
    /// The size of the live view's pictures before `start` asked for the largest, to put back.
    private var imageSize: (type: UInt16, value: Int64)?
    /// The camera's focus mode before a drive changed it from manual, to put back.
    private var focusMode: (type: UInt16, value: Int64)?
    private var checkedFocusMode = false
    /// What the header of the newest picture said.
    private var header: LiveViewHeader?
    private var lastRestart = Date.distantPast

    init(session: PTPSession, info: PTPDeviceInfo) {
        self.session = session
        self.info = info
    }

    var magnifications: Int { max(0, (zoom?.values.count ?? 1) - 1) }
    var movesFocusPoint: Bool {
        header != nil && info.operations.contains(Operation.changeAfArea)
    }
    var focusPoint: (x: Double, y: Double)? { header?.focusPoint }
    var view: String {
        guard let header else { return "" }
        return "\(header.picture.width)x\(header.picture.height) of \(header.shown.width)x\(header.shown.height)"
            + " at \(header.shownCentre.width),\(header.shownCentre.height)"
    }

    func start() throws {
        askForLargestPictures()
        try startLiveView()
        zoom = try readZoom()
        // The first picture's header says where the focus area is and how the camera counts it.
        let deadline = Date().addingTimeInterval(1)
        while header == nil, Date() < deadline {
            if try frame() == nil { Thread.sleep(forTimeInterval: 0.03) }
        }
    }

    /// The live view comes in a few sizes; focus is judged best on the largest. Not every body
    /// has the choice, and one that refuses keeps the size it had.
    private func askForLargestPictures() {
        guard let description = try? session.propertyDescription(Property.liveViewImageSize),
              description.writable, let largest = description.choices.max(),
              let current = description.current.integer, current != largest,
              (try? session.setProperty(Property.liveViewImageSize, to: largest, type: description.type))
                == PTP.Response.ok else { return }
        imageSize = imageSize ?? (description.type, current)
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
            if let read = LiveViewHeader(answer.data) { header = read }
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

    /// The camera drives the lens only while it is set to autofocus. One set to manual focus,
    /// as for scanning it often is, is set to single autofocus until the session ends: nothing
    /// focuses by itself meanwhile, since nothing presses the shutter release.
    private func leaveManualFocus() {
        guard !checkedFocusMode else { return }
        checkedFocusMode = true
        guard let description = try? session.propertyDescription(Property.focusMode),
              description.writable, description.current.integer == Self.manualFocus,
              let automatic = description.choices.sorted().first(where: { $0 != Self.manualFocus }),
              (try? session.setProperty(Property.focusMode, to: automatic, type: description.type))
                == PTP.Response.ok else { return }
        focusMode = focusMode ?? (description.type, Self.manualFocus)
        _ = try? waitUntilReady(for: 2)
    }

    private static let manualFocus: Int64 = 4

    func focus(steps: Int) throws -> Bool {
        leaveManualFocus()
        var remaining = abs(steps)
        // 1 drives towards the camera, 2 towards infinity.
        let direction: UInt32 = steps < 0 ? 1 : 2
        var retried = false
        while remaining > 0 {
            let amount = min(remaining, Self.largestDrive)
            var answer = try session.send(Operation.mfDrive, [direction, UInt32(amount)])
            if answer.code == Response.invalidStatus, !retried {
                // Set to manual focus on the camera since the last drive.
                retried = true
                checkedFocusMode = false
                leaveManualFocus()
                answer = try session.send(Operation.mfDrive, [direction, UInt32(amount)])
            }
            remaining -= amount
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
                        + "lens, with the lens's focus switch on autofocus.", answer.code))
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
            throw TetherError(.unsupported, "\(info.model) does not magnify its live view from a computer.")
        }
        let code = try session.setProperty(zoom.property, to: zoom.values[level], type: zoom.type)
        guard code == PTP.Response.ok else {
            throw PTPSession.refusal(code, doing: "magnify its live view")
        }
    }

    func setFocusPoint(x: Double, y: Double) throws {
        guard movesFocusPoint, let whole = header?.whole else {
            throw TetherError(.unsupported, "\(info.model) does not move its focus area from a computer.")
        }
        let column = UInt32((min(max(x, 0), 1) * Double(whole.width - 1)).rounded())
        let row = UInt32((min(max(y, 0), 1) * Double(whole.height - 1)).rounded())
        try session.expect(Operation.changeAfArea, [column, row], doing: "move its focus area")
    }

    var captures: Bool {
        info.operations.contains(Operation.getEvent)
            && (info.operations.contains(Operation.initiateCaptureRecInMedia)
                || info.operations.contains(Operation.initiateCaptureRecInSdram))
    }

    /// What the camera says has happened since it was last asked: each a code and a number.
    private func events() throws -> [(code: UInt16, parameter: UInt32)] {
        let answer = try session.send(Operation.getEvent)
        guard answer.isOK else { return [] }
        var reader = PTP.Reader(answer.data)
        let count = Int(reader.u16())
        guard count <= reader.remaining / 6 else { return [] }
        return (0..<count).map { _ in (reader.u16(), reader.u32()) }
    }

    /// How long a picture may take to arrive: the exposure, and what the camera does to it.
    var captureWait: TimeInterval = 60
    /// How long after one frame of a series its next may take to arrive.
    var seriesWait: TimeInterval = 20
    /// The least a camera is given to begin a longer series' next frame, when the frames that
    /// have come could be all of a shorter one.
    var seriesPause: TimeInterval = 3
    /// How long a camera that has said its capture is complete is still listened to, for a
    /// frame it held back.
    var seriesSettle: TimeInterval = 0.5

    func capture(told: ((TetherCaptureStep) -> Void)?,
                 more: (([TetherPicture]) -> TetherSeries)?) throws -> [TetherPicture] {
        guard captures else {
            throw TetherError(.unsupported, "\(info.model) does not take pictures from a computer.")
        }
        // The picture is the whole frame, and so is the live view that comes back after it: a
        // camera left magnifying is not always showing its live view again afterwards.
        if let zoom, zoom.values.count > 1 {
            _ = try? session.setProperty(zoom.property, to: zoom.values[0], type: zoom.type)
        }
        // What happened before is not this picture's, and a picture left in the camera's memory
        // by a series that was not waited out is let go, or the memory fills.
        for event in try events() where event.code == Event.objectAddedInSdram {
            _ = try? session.send(PTP.Operation.deleteObject,
                                  [event.parameter == 0 ? Self.pictureInMemory : event.parameter, 0])
        }
        // The picture is taken as the lens stands, and kept in the camera's memory for the
        // computer rather than on its card.
        var answer: PTPAnswer
        let began = Date()
        repeat {
            if info.operations.contains(Operation.initiateCaptureRecInMedia) {
                answer = try session.send(Operation.initiateCaptureRecInMedia, [0xFFFF_FFFF, 1])
            } else {
                answer = try session.send(Operation.initiateCaptureRecInSdram, [0xFFFF_FFFF])
            }
            guard answer.code == PTP.Response.deviceBusy || answer.code == Response.invalidStatus else { break }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date().timeIntervalSince(began) < 3
        guard answer.isOK else {
            throw answer.code == Response.invalidStatus
                ? TetherError(.notReady, "\(info.model) is not ready to take a picture. Check its "
                    + "mode dial, its lens and that it is not showing a menu.")
                : PTPSession.refusal(answer.code, doing: "take a picture")
        }
        told?(.exposing)
        // The exposure, then the picture: the camera says when each is in its memory, and each
        // is fetched as it comes, which frees the memory for the next.
        var pictures: [TetherPicture] = []
        var arrived = 0
        var complete = false
        // When the last picture had all come: a picture is a while in coming over a network,
        // and that is not time the camera kept anyone waiting.
        var lastArrival = Date()
        // The longest the camera has been in offering one picture after another had come.
        var slowest: TimeInterval = 0
        // How many pictures there were when the camera first said its capture was complete.
        var completedAt: Int?
        // What `more` said of the pictures there were when it was last asked.
        var asked: (count: Int, next: TetherSeries)?
        while true {
            for event in try events() {
                switch event.code {
                case Event.objectAddedInSdram, Event.objectAdded:
                    let inMemory = event.code == Event.objectAddedInSdram
                    let handle = inMemory && event.parameter == 0 ? Self.pictureInMemory : event.parameter
                    if arrived > 0 { slowest = max(slowest, Date().timeIntervalSince(lastArrival)) }
                    let number = pictures.count + 1
                    if let picture = try fetch(handle, inMemory: inMemory, told: told.map { told in
                        { told(.receiving(picture: number, fraction: $0)) }
                    }) { pictures.append(picture) }
                    arrived += 1
                    lastArrival = Date()
                case Event.captureComplete, Event.captureCompleteRecInSdram:
                    complete = true
                    if completedAt == nil { completedAt = pictures.count }
                default:
                    break
                }
            }
            // Each picture is told of as it comes.
            if let more, !pictures.isEmpty, asked?.count != pictures.count {
                asked = (pictures.count, more(pictures))
            }
            let quiet = Date().timeIntervalSince(lastArrival)
            let over: Bool
            if arrived == 0 {
                // The exposure and what the camera does to it.
                over = quiet >= captureWait
            } else {
                switch pictures.isEmpty ? .over : asked?.next ?? .over {
                case .over:
                    // A raw with a JPEG is two pictures; the second follows the first closely.
                    over = complete || quiet >= Self.pairWait
                case .more:
                    // A series is more exposures, each waited for from when the last had come,
                    // however long the pictures themselves are in coming.
                    over = quiet >= seriesWait
                case .perhaps:
                    // The frames may be all of a shorter series. A camera that says its capture
                    // is complete only now, and did not after each frame, has all but said the
                    // series is over; another is given a few times as long as it has been in
                    // offering its frames.
                    over = quiet >= (completedAt == pictures.count
                        ? seriesSettle : min(seriesWait, max(seriesPause, 4 * slowest)))
                }
            }
            if over { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard !pictures.isEmpty else {
            throw TetherError(.transport, "\(info.model) took no picture, or did not send it.")
        }
        return pictures
    }

    /// How long after one picture another of the same exposure, a JPEG with its raw, may take.
    private static let pairWait: TimeInterval = 2

    /// One picture the camera holds, or nil for what is not a picture. A camera in the middle
    /// of a series may be busy with its next exposure, and is asked again. `told` hears how
    /// much of the picture has come, 0 to 1.
    private func fetch(_ handle: UInt32, inMemory: Bool, told: ((Double) -> Void)?) throws -> TetherPicture? {
        var described = try session.send(PTP.Operation.getObjectInfo, [handle])
        let began = Date()
        while described.code == PTP.Response.deviceBusy, Date().timeIntervalSince(began) < 5 {
            Thread.sleep(forTimeInterval: 0.05)
            described = try session.send(PTP.Operation.getObjectInfo, [handle])
        }
        guard described.isOK else { throw PTPSession.refusal(described.code, doing: "describe the picture") }
        let description = try PTPObjectInfo(described.data)
        // A folder the camera made on its card for the picture is not a picture.
        guard description.format != 0x3001 else { return nil }
        told?(0)
        let size = Double(max(description.size, 1))
        let received: ((Int) -> Void)? = told.map { told in { told(min(Double($0) / size, 1)) } }
        var picture = try session.send(PTP.Operation.getObject, [handle], received: received)
        while picture.code == PTP.Response.deviceBusy, Date().timeIntervalSince(began) < 5 {
            Thread.sleep(forTimeInterval: 0.05)
            picture = try session.send(PTP.Operation.getObject, [handle], received: received)
        }
        guard picture.isOK else { throw PTPSession.refusal(picture.code, doing: "send the picture") }
        told?(1)
        // Its memory is the camera's to use again. A picture on a card stays there.
        if inMemory { _ = try? session.send(PTP.Operation.deleteObject, [handle, 0]) }
        return TetherPicture(name: description.filename, data: picture.data, counted: !inMemory)
    }

    func stop() {
        if let zoom, zoom.values.count > 1 {
            _ = try? session.setProperty(zoom.property, to: 0, type: zoom.type)
        }
        if let focusMode {
            // Back to manual focus, with the lens where it was driven to.
            _ = try? session.setProperty(Property.focusMode, to: focusMode.value, type: focusMode.type)
        }
        _ = try? session.send(Operation.endLiveView)
        if let imageSize {
            _ = try? session.setProperty(Property.liveViewImageSize, to: imageSize.value, type: imageSize.type)
        }
        if let recordingMedia {
            _ = try? session.setProperty(Property.recordingMedia, to: recordingMedia, type: 0x0002)
        }
    }
}

/// What a Nikon says before each live-view picture, in the live view's own coordinates (the
/// sensor's pixels), big-endian: the picture's size, the whole frame's, the area shown and its
/// centre, then the focus area's size and centre. Z bodies lead it with the header's own length
/// and the picture's; D bodies begin at the sizes.
struct LiveViewHeader: Equatable {
    var picture: Size
    var whole: Size
    /// The part of the whole frame the picture shows: all of it, or less when magnified.
    var shown: Size
    var shownCentre: Size
    var focusCentre: Size

    struct Size: Equatable {
        var width: Int
        var height: Int
    }

    /// Reads the header at the start of a live-view answer; nil unless it reads as a picture of a
    /// frame, since bodies differ.
    init?(_ data: Data) {
        let bytes = [UInt8](data.prefix(40))
        func pair(_ offset: Int) -> Size? {
            guard offset + 4 <= bytes.count else { return nil }
            return Size(width: Int(bytes[offset]) << 8 | Int(bytes[offset + 1]),
                        height: Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3]))
        }
        for base in [8, 0] {
            guard let picture = pair(base), let whole = pair(base + 4), let shown = pair(base + 8),
                  let shownCentre = pair(base + 12), let focusCentre = pair(base + 20),
                  (160...8192).contains(picture.width), (120...8192).contains(picture.height),
                  (picture.width...16384).contains(whole.width),
                  (picture.height...16384).contains(whole.height),
                  (1...whole.width).contains(shown.width), (1...whole.height).contains(shown.height),
                  shownCentre.width < whole.width, shownCentre.height < whole.height,
                  focusCentre.width < whole.width, focusCentre.height < whole.height else { continue }
            self.picture = picture
            self.whole = whole
            self.shown = shown
            self.shownCentre = shownCentre
            self.focusCentre = focusCentre
            return
        }
        return nil
    }

    var magnified: Bool { shown.width < whole.width }

    /// The focus area's centre, 0 to 1 across and down the whole frame. Magnified, the picture is
    /// centred on it and the header says the focus area no more.
    var focusPoint: (x: Double, y: Double) {
        let centre = magnified ? shownCentre : focusCentre
        return (Double(centre.width) / Double(max(1, whole.width - 1)),
                Double(centre.height) / Double(max(1, whole.height - 1)))
    }
}
