import Foundation

/// What carries operations to a camera: the USB still-image class's bulk pipes, a network
/// connection, or the operating system's camera service.
public protocol PTPTransport: AnyObject {
    /// Whether the transport's owner has already opened the camera's session, so OpenSession and
    /// CloseSession are not this side's to send.
    var holdsSession: Bool { get }

    /// One whole transaction: the operation, the data it sends if any, the data the camera
    /// answers with if any, and the response. Throws only when the camera cannot be reached; a
    /// camera's refusal is an answer.
    func transact(code: UInt16, transaction: UInt32, parameters: [UInt32], dataOut: Data?,
                  timeout: TimeInterval) throws -> PTPAnswer

    /// The same, with `received` told how many bytes of the camera's data have come, as they
    /// come: a picture is a while in coming.
    func transact(code: UInt16, transaction: UInt32, parameters: [UInt32], dataOut: Data?,
                  timeout: TimeInterval, received: ((Int) -> Void)?) throws -> PTPAnswer

    func close()
}

extension PTPTransport {
    /// A transport that does not say how its data comes answers once it has all come.
    func transact(code: UInt16, transaction: UInt32, parameters: [UInt32], dataOut: Data?,
                  timeout: TimeInterval, received: ((Int) -> Void)?) throws -> PTPAnswer {
        try transact(code: code, transaction: transaction, parameters: parameters, dataOut: dataOut,
                     timeout: timeout)
    }
}

/// A camera's open session: its operations one at a time, each with the next transaction number.
public final class PTPSession {
    private let transport: PTPTransport
    private let lock = NSRecursiveLock()
    private var transaction: UInt32 = 0
    private var open = false

    /// How long one operation may take before the camera is taken for gone.
    public var timeout: TimeInterval = 5

    public init(transport: PTPTransport) {
        self.transport = transport
    }

    /// Runs `body` with no other thread's operations between its own.
    public func exclusively<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// One operation; the answer may be a refusal. `received` is told how many bytes of the
    /// answer's data have come, as they come.
    public func send(_ code: UInt16, _ parameters: [UInt32] = [], dataOut: Data? = nil,
                     received: ((Int) -> Void)? = nil) throws -> PTPAnswer {
        lock.lock()
        defer { lock.unlock() }
        let answer = try transport.transact(code: code, transaction: transaction, parameters: parameters,
                                            dataOut: dataOut, timeout: timeout, received: received)
        transaction &+= 1
        return answer
    }

    /// One operation the camera must accept.
    @discardableResult
    public func expect(_ code: UInt16, _ parameters: [UInt32] = [], dataOut: Data? = nil,
                       doing what: String) throws -> PTPAnswer {
        let answer = try send(code, parameters, dataOut: dataOut)
        guard answer.isOK else { throw Self.refusal(answer.code, doing: what) }
        return answer
    }

    static func refusal(_ code: UInt16, doing what: String) -> TetherError {
        switch code {
        case PTP.Response.deviceBusy:
            return TetherError(.notReady, "The camera is busy and could not \(what).")
        case PTP.Response.accessDenied:
            return TetherError(.notReady, "The camera refused to \(what). Switch it on and wake it.")
        case PTP.Response.operationNotSupported:
            return TetherError(.unsupported, "This camera cannot \(what).")
        default:
            return TetherError(.transport, String(format: "The camera could not \(what) (code %04X).", code))
        }
    }

    /// Opens the session and reads what the camera is. A session another program left open is
    /// closed and opened again.
    public func start() throws -> PTPDeviceInfo {
        lock.lock()
        defer { lock.unlock() }
        try begin()
        return try describe()
    }

    /// Opens the session: the first half of `start`, for a camera that is asked something
    /// before it will describe itself.
    func begin() throws {
        lock.lock()
        defer { lock.unlock() }
        if !transport.holdsSession {
            transaction = 0
            var answer = try send(PTP.Operation.openSession, [1])
            if answer.code == PTP.Response.sessionAlreadyOpen {
                _ = try send(PTP.Operation.closeSession)
                transaction = 0
                answer = try send(PTP.Operation.openSession, [1])
            }
            guard answer.isOK else { throw Self.refusal(answer.code, doing: "open a session") }
        }
        open = true
    }

    /// What the camera is: the second half of `start`.
    func describe() throws -> PTPDeviceInfo {
        try PTPDeviceInfo(expect(PTP.Operation.getDeviceInfo, doing: "describe itself").data)
    }

    public func propertyValue(_ property: UInt16, type: UInt16) throws -> PTP.PropertyValue? {
        let answer = try send(PTP.Operation.getDevicePropValue, [UInt32(property)])
        guard answer.isOK else { return nil }
        var reader = PTP.Reader(answer.data)
        let value = reader.value(type: type)
        return reader.truncated ? nil : value
    }

    public func propertyDescription(_ property: UInt16) throws -> PTPPropertyDescription? {
        let answer = try send(PTP.Operation.getDevicePropDesc, [UInt32(property)])
        guard answer.isOK else { return nil }
        return try? PTPPropertyDescription(answer.data)
    }

    /// Sets an integer property; answers the camera's response code.
    public func setProperty(_ property: UInt16, to value: Int64, type: UInt16) throws -> UInt16 {
        guard let bytes = PTP.encode(value, type: type) else { return PTP.Response.devicePropNotSupported }
        return try send(PTP.Operation.setDevicePropValue, [UInt32(property)], dataOut: bytes).code
    }

    /// Closes the session, if this side opened it, and lets the camera go.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if open, !transport.holdsSession {
            _ = try? transport.transact(code: PTP.Operation.closeSession, transaction: transaction,
                                        parameters: [], dataOut: nil, timeout: 2)
        }
        open = false
        transport.close()
    }
}
