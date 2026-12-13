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
    var focusPoint: (UInt32, UInt32)?
    /// Live-view answers that end the view by themselves, as a body does after a while.
    var dropLiveViewAfter: Int?
    var framesSent = 0
    var closed = false
    private(set) var log: [(code: UInt16, parameters: [UInt32])] = []
    private(set) var transactions: [UInt32] = []
    private var sessionOpen = false

    static let picture = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])

    func operations(_ code: UInt16) -> [[UInt32]] {
        log.filter { $0.code == code }.map(\.parameters)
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
            // The header of a 640 x 424 picture of a 640 x 424 frame, then padding, then the JPEG.
            var header = Data([0x02, 0x80, 0x01, 0xA8, 0x02, 0x80, 0x01, 0xA8])
            header.append(Data(count: 376))
            return PTPAnswer(code: PTP.Response.ok, data: header + Self.picture)
        case NikonDriver.Operation.mfDrive:
            guard liveView else { return refuse(NikonDriver.Response.notLiveView) }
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
        array(awake ? [0x1001, 0x1002, 0x1003, 0x9201, 0x9202, 0x9203, 0x9204] : [0x1001, 0x1002, 0x1003])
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
