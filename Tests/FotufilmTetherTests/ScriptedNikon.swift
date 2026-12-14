import Foundation
@testable import FotufilmTether

/// A Nikon body as the driver hears it: answers each operation from a little state of its own,
/// and keeps what it was asked.
final class ScriptedNikon: PTPTransport {
    var holdsSession = false
    var manufacturer = "Nikon Corporation"
    var model = "Z6_3"
    /// A body that is switched off answers with file transfer alone.
    var awake = true
    /// A session another program left open.
    var staleSession = false
    var liveView = false
    var prohibitCondition: UInt32 = 0
    var recordingMedia: UInt8 = 0
    /// The lens's place in steps, and the ends of its travel.
    var lens = 0
    var travel = -100_000...100_000
    var zoomProperty: UInt16 = NikonDriver.Property.liveViewZoomArea
    var zoomChoices: [UInt16] = [0, 360, 720, 1440]
    var zoom: UInt16 = 0
    /// Where the focus area is, in the sensor's pixels; a Z6III's when it is first switched on.
    var focusPoint: (UInt32, UInt32) = (3284, 2016)
    /// The live view's size: 1 small, 2 medium, 3 large. Zero for a body without the choice.
    var imageSize: UInt8 = 2
    /// An older body, whose header begins at the sizes.
    var oldHeader = false
    var movesFocusArea = true
    /// How the body focuses, 0 single autofocus and 4 manual, and what it lets a computer choose.
    var focusMode: UInt8 = 0
    var focusModes: [UInt8] = [0, 1, 4]
    /// Live-view answers that end the view by themselves, as a body does after a while.
    var dropLiveViewAfter: Int?
    var framesSent = 0
    var closed = false
    /// Whether the body takes pictures from a computer, and the files it makes of each: a raw,
    /// or a raw and a JPEG.
    var takesPictures = true
    var files: [(name: String, data: Data)] = [("DSC_0042.NEF", Data(repeating: 0x4E, count: 3000))]
    /// A body set to take a series at each release, a pixel shift series: its frames, which it
    /// holds in its memory one at a time, the next once the last was let go. `completesFrames`
    /// is a body that says the capture is complete after each frame rather than after the last.
    var series: [(name: String, data: Data)] = []
    var completesFrames = false
    /// How long each picture is in coming: a body on a slow network.
    var pictureDelay: TimeInterval = 0
    private var coming: [(name: String, data: Data)] = []
    /// Times the body says it is busy before it takes the picture.
    var busyBeforeCapture = 0
    /// A body that records to its card whatever it is asked.
    var recordsToCard = false
    /// A body that takes the picture and never says so.
    var silentAfterCapture = false
    /// The pictures taken, and those the computer told the body to let go.
    var taken = 0
    var released: [UInt32] = []
    private var events: [(UInt16, UInt32)] = [(0x4006, 0x5001)]
    private var held: [UInt32: (name: String, data: Data, parent: UInt32)] = [:]
    private(set) var log: [(code: UInt16, parameters: [UInt32])] = []
    private(set) var transactions: [UInt32] = []
    private var sessionOpen = false

    static let picture = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])

    /// Keeps an operation something else answered for the body.
    func note(_ code: UInt16, _ parameters: [UInt32]) {
        log.append((code, parameters))
    }

    func operations(_ code: UInt16) -> [[UInt32]] {
        log.filter { $0.code == code }.map(\.parameters)
    }

    /// A picture comes in two halves.
    func transact(code: UInt16, transaction: UInt32, parameters: [UInt32], dataOut: Data?,
                  timeout: TimeInterval, received: ((Int) -> Void)?) throws -> PTPAnswer {
        let answer = try transact(code: code, transaction: transaction, parameters: parameters,
                                  dataOut: dataOut, timeout: timeout)
        if code == PTP.Operation.getObject, answer.isOK {
            received?(answer.data.count / 2)
            received?(answer.data.count)
        }
        return answer
    }

    func transact(code: UInt16, transaction: UInt32, parameters: [UInt32], dataOut: Data?,
                  timeout: TimeInterval) throws -> PTPAnswer {
        log.append((code, parameters))
        transactions.append(transaction)
        func refuse(_ code: UInt16) -> PTPAnswer { PTPAnswer(code: code) }
        let ok = PTPAnswer(code: PTP.Response.ok)
        switch code {
        case PTP.Operation.openSession:
            if staleSession {
                staleSession = false
                return refuse(PTP.Response.sessionAlreadyOpen)
            }
            sessionOpen = true
            return ok
        case PTP.Operation.closeSession:
            sessionOpen = false
            return ok
        case PTP.Operation.getDeviceInfo:
            return PTPAnswer(code: PTP.Response.ok, data: deviceInfo())
        default:
            break
        }
        guard awake else {
            return refuse(code >= 0x9000 ? PTP.Response.operationNotSupported : PTP.Response.accessDenied)
        }
        switch code {
        case PTP.Operation.getDevicePropValue:
            var writer = PTP.Writer()
            switch UInt16(parameters[0]) {
            case NikonDriver.Property.liveViewStatus: writer.u8(liveView ? 1 : 0)
            case NikonDriver.Property.liveViewProhibitCondition: writer.u32(prohibitCondition)
            case NikonDriver.Property.recordingMedia: writer.u8(recordingMedia)
            default: return refuse(PTP.Response.devicePropNotSupported)
            }
            return PTPAnswer(code: PTP.Response.ok, data: writer.data)
        case PTP.Operation.getDevicePropDesc:
            if UInt16(parameters[0]) == NikonDriver.Property.liveViewImageSize, imageSize != 0 {
                var writer = PTP.Writer()
                writer.u16(NikonDriver.Property.liveViewImageSize)
                writer.u16(0x0002)
                writer.u8(1)
                writer.u8(2)
                writer.u8(imageSize)
                writer.u8(2)
                writer.u16(3)
                [1, 2, 3].forEach { writer.u8($0) }
                return PTPAnswer(code: PTP.Response.ok, data: writer.data)
            }
            if UInt16(parameters[0]) == NikonDriver.Property.focusMode {
                var writer = PTP.Writer()
                writer.u16(NikonDriver.Property.focusMode)
                writer.u16(0x0002)
                writer.u8(focusModes.count > 1 ? 1 : 0)
                writer.u8(0)
                writer.u8(focusMode)
                writer.u8(2)
                writer.u16(UInt16(focusModes.count))
                focusModes.forEach { writer.u8($0) }
                return PTPAnswer(code: PTP.Response.ok, data: writer.data)
            }
            guard UInt16(parameters[0]) == zoomProperty else {
                return refuse(PTP.Response.devicePropNotSupported)
            }
            var writer = PTP.Writer()
            writer.u16(zoomProperty)
            let wide = zoomProperty == NikonDriver.Property.liveViewZoomArea
            writer.u16(wide ? 0x0004 : 0x0002)
            writer.u8(1)
            func value(_ v: UInt16) { wide ? writer.u16(v) : writer.u8(UInt8(v)) }
            value(0)
            value(zoom)
            writer.u8(2)
            writer.u16(UInt16(zoomChoices.count))
            zoomChoices.forEach(value)
            return PTPAnswer(code: PTP.Response.ok, data: writer.data)
        case PTP.Operation.setDevicePropValue:
            var reader = PTP.Reader(dataOut ?? Data())
            switch UInt16(parameters[0]) {
            case NikonDriver.Property.recordingMedia:
                recordingMedia = reader.u8()
                // Sent to the computer, pictures need no card.
                if recordingMedia == 1 { prohibitCondition &= ~(1 << 14) }
            case NikonDriver.Property.liveViewImageSize where imageSize != 0:
                imageSize = reader.u8()
            case NikonDriver.Property.focusMode:
                let wanted = reader.u8()
                guard focusModes.contains(wanted) else { return refuse(PTP.Response.accessDenied) }
                focusMode = wanted
            case zoomProperty:
                zoom = zoomProperty == NikonDriver.Property.liveViewZoomArea ? reader.u16() : UInt16(reader.u8())
            default:
                return refuse(PTP.Response.devicePropNotSupported)
            }
            return ok
        case NikonDriver.Operation.startLiveView:
            guard prohibitCondition == 0 else { return refuse(NikonDriver.Response.invalidStatus) }
            liveView = true
            return ok
        case NikonDriver.Operation.endLiveView:
            liveView = false
            return ok
        case NikonDriver.Operation.deviceReady:
            return ok
        case NikonDriver.Operation.getLiveViewImage:
            if let limit = dropLiveViewAfter, framesSent >= limit {
                dropLiveViewAfter = nil
                liveView = false
            }
            guard liveView else { return refuse(NikonDriver.Response.notLiveView) }
            framesSent += 1
            return PTPAnswer(code: PTP.Response.ok, data: header() + Self.picture)
        case NikonDriver.Operation.getEvent where takesPictures:
            if !coming.isEmpty, held[NikonDriver.pictureInMemory] == nil {
                let frame = coming.removeFirst()
                held[NikonDriver.pictureInMemory] = (frame.name, frame.data, 0)
                events.append((NikonDriver.Event.objectAddedInSdram, 0))
                if coming.isEmpty || completesFrames {
                    events.append((NikonDriver.Event.captureCompleteRecInSdram, 0))
                }
            }
            var writer = PTP.Writer()
            writer.u16(UInt16(events.count))
            for (code, parameter) in events {
                writer.u16(code)
                writer.u32(parameter)
            }
            events = []
            return PTPAnswer(code: PTP.Response.ok, data: writer.data)
        case NikonDriver.Operation.initiateCaptureRecInMedia where takesPictures:
            guard parameters == [0xFFFF_FFFF, 1] else { return refuse(0x201D) }
            if busyBeforeCapture > 0 {
                busyBeforeCapture -= 1
                return refuse(PTP.Response.deviceBusy)
            }
            taken += 1
            // The body ends its live view to take the picture.
            liveView = false
            guard !silentAfterCapture else { return ok }
            guard series.isEmpty else {
                coming = series
                return ok
            }
            for (index, file) in files.enumerated() {
                let handle: UInt32 = recordsToCard ? 0x0001_0000 + UInt32(taken * 10 + index)
                    : (files.count == 1 ? 0 : 0xFFFF_0001 + UInt32(index))
                held[handle == 0 ? NikonDriver.pictureInMemory : handle]
                    = (file.name, file.data, recordsToCard ? 0x0001_0001 : 0)
                events.append((recordsToCard ? NikonDriver.Event.objectAdded
                                   : NikonDriver.Event.objectAddedInSdram, handle))
            }
            events.append((NikonDriver.Event.captureCompleteRecInSdram, 0))
            return ok
        case PTP.Operation.getObjectInfo where takesPictures:
            guard let picture = held[parameters[0]] else { return refuse(PTP.Response.invalidObjectHandle) }
            var writer = PTP.Writer()
            writer.u32(recordsToCard ? 0x0001_0001 : 0)
            writer.u16(0x3000)
            writer.u16(0)
            writer.u32(UInt32(picture.data.count))
            writer.u16(0x3801)
            for _ in 0..<6 { writer.u32(0) }
            writer.u32(picture.parent)
            writer.u16(0)
            writer.u32(0)
            writer.u32(0)
            for text in [picture.name, "20261213T120000", "20261213T120000", ""] {
                let units = text.isEmpty ? [] : Array(text.utf16) + [0]
                writer.u8(UInt8(units.count))
                units.forEach { writer.u16($0) }
            }
            return PTPAnswer(code: PTP.Response.ok, data: writer.data)
        case PTP.Operation.getObject where takesPictures:
            guard let picture = held[parameters[0]] else { return refuse(PTP.Response.invalidObjectHandle) }
            if pictureDelay > 0 { Thread.sleep(forTimeInterval: pictureDelay) }
            return PTPAnswer(code: PTP.Response.ok, data: picture.data)
        case PTP.Operation.deleteObject where takesPictures:
            guard held.removeValue(forKey: parameters[0]) != nil else {
                return refuse(PTP.Response.invalidObjectHandle)
            }
            released.append(parameters[0])
            return ok
        case NikonDriver.Operation.mfDrive:
            guard liveView else { return refuse(NikonDriver.Response.notLiveView) }
            guard focusMode != 4 else { return refuse(NikonDriver.Response.invalidStatus) }
            let wanted = lens + (parameters[0] == 2 ? 1 : -1) * Int(parameters[1])
            lens = min(max(wanted, travel.lowerBound), travel.upperBound)
            return lens == wanted ? ok : refuse(NikonDriver.Response.mfDriveStepEnd)
        case NikonDriver.Operation.changeAfArea:
            focusPoint = (parameters[0], parameters[1])
            return ok
        default:
            return refuse(PTP.Response.operationNotSupported)
        }
    }

    func close() {
        closed = true
    }

    /// The header before a picture, as a Z6III sends it: its own length and the picture's, then
    /// the picture's size, the frame's, the area shown and its centre, and the focus area's size
    /// and centre, in 384 bytes. Magnified, the area shown is centred on the focus area, which
    /// is then left out.
    private func header() -> Data {
        var bytes: [UInt8] = []
        func pair(_ a: UInt32, _ b: UInt32) {
            bytes += [UInt8(a >> 8 & 0xFF), UInt8(a & 0xFF), UInt8(b >> 8 & 0xFF), UInt8(b & 0xFF)]
        }
        if !oldHeader {
            bytes += [0, 0, 0x01, 0x78]
            pair(0, UInt32(Self.picture.count))
        }
        pair(640, 424)
        pair(6048, 4032)
        if zoom == 0 {
            pair(6048, 4032)
            pair(3024, 2016)
            pair(293, 316)
            pair(focusPoint.0, focusPoint.1)
        } else {
            pair(UInt32(zoom), UInt32(zoom) * 2 / 3)
            pair(focusPoint.0, focusPoint.1)
            pair(0, 0)
            pair(0, 0)
        }
        return Data(bytes + [UInt8](repeating: 0, count: 384 - bytes.count))
    }

    private func deviceInfo() -> Data {
        var writer = PTP.Writer()
        func string(_ text: String) {
            let units = Array(text.utf16) + [0]
            writer.u8(UInt8(units.count))
            units.forEach { writer.u16($0) }
        }
        func array(_ values: [UInt16]) {
            writer.u32(UInt32(values.count))
            values.forEach { writer.u16($0) }
        }
        writer.u16(100)
        writer.u32(0xFFFF_FFFF)
        writer.u16(110)
        string("Microsoft.com/DeviceServices: 1.0")
        writer.u16(0)
        array(awake
            ? [0x1001, 0x1002, 0x1003, 0x9201, 0x9202, 0x9203, 0x9204] + (movesFocusArea ? [0x9205] : [])
                + (takesPictures ? [0x1008, 0x1009, 0x100B, 0x90C7, 0x9207] : [])
            : [0x1001, 0x1002, 0x1003])
        array([0x4002])
        array([0x5001])
        array([0x3801])
        array([0x3801])
        string(manufacturer)
        string(model)
        string("V2.01")
        string("0000000000000000")
        return writer.data
    }
}
