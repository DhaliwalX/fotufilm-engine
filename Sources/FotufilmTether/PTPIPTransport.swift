#if canImport(Darwin)
import Darwin
import Foundation

/// A TCP connection read and written whole, each within a time.
final class TetherSocket {
    enum Failure: Error, Equatable {
        /// Nothing answers at the address.
        case unreachable
        /// The other end closed the connection.
        case closed
        case timedOut
        case failed(Int32)
    }

    private var descriptor: Int32
    private let lock = NSLock()

    /// Connects to `host`, a name or an address, within `timeout` seconds.
    init(host: String, port: UInt16, timeout: TimeInterval) throws {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_NUMERICSERV
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &found) == 0, let first = found else {
            throw Failure.unreachable
        }
        defer { freeaddrinfo(first) }
        let deadline = Date().addingTimeInterval(timeout)
        var candidate: UnsafeMutablePointer<addrinfo>? = first
        while let address = candidate {
            candidate = address.pointee.ai_next
            let socket = Darwin.socket(address.pointee.ai_family, address.pointee.ai_socktype,
                                       address.pointee.ai_protocol)
            guard socket >= 0 else { continue }
            var on: Int32 = 1
            setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(socket, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(socket, F_SETFL, fcntl(socket, F_GETFL) | O_NONBLOCK)
            do {
                if connect(socket, address.pointee.ai_addr, address.pointee.ai_addrlen) != 0 {
                    guard errno == EINPROGRESS else { throw Failure.unreachable }
                    try Self.wait(socket, for: Int16(POLLOUT), until: deadline)
                    var problem: Int32 = 0
                    var size = socklen_t(MemoryLayout<Int32>.size)
                    getsockopt(socket, SOL_SOCKET, SO_ERROR, &problem, &size)
                    guard problem == 0 else { throw Failure.unreachable }
                }
                descriptor = socket
                return
            } catch {
                // The next of the name's addresses is tried.
                Darwin.close(socket)
            }
        }
        throw Failure.unreachable
    }

    deinit {
        close()
    }

    /// Waits until `socket` can be read or written; throws when the time runs out first.
    private static func wait(_ socket: Int32, for events: Int16, until deadline: Date) throws {
        while true {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { throw Failure.timedOut }
            var entry = pollfd(fd: socket, events: events, revents: 0)
            let ready = poll(&entry, 1, Int32(min(left * 1000, 60_000).rounded(.up)))
            if ready > 0 { return }
            if ready < 0, errno != EINTR { throw Failure.failed(errno) }
        }
    }

    private var open: Int32 {
        get throws {
            let socket = lock.withLock { descriptor }
            guard socket >= 0 else { throw Failure.closed }
            return socket
        }
    }

    /// Whether something waits to be read, or the other end has closed.
    var readable: Bool {
        guard let socket = try? open else { return false }
        var entry = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        return poll(&entry, 1, 0) > 0
    }

    func write(_ bytes: Data, until deadline: Date) throws {
        let socket = try open
        var sent = 0
        while sent < bytes.count {
            let wrote = bytes.withUnsafeBytes { buffer in
                Darwin.send(socket, buffer.baseAddress! + sent, bytes.count - sent, 0)
            }
            if wrote > 0 {
                sent += wrote
            } else if wrote < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                try Self.wait(socket, for: Int16(POLLOUT), until: deadline)
            } else if wrote < 0, errno == EINTR {
                continue
            } else {
                throw Self.failure(errno)
            }
        }
    }

    /// Exactly `count` bytes. With `idle`, the time allowed starts again whenever some arrive,
    /// so a long answer that keeps coming is waited for.
    func read(_ count: Int, until deadline: Date, idle: TimeInterval? = nil) throws -> Data {
        let socket = try open
        var bytes = Data(count: count)
        var got = 0
        var deadline = deadline
        while got < count {
            let read = bytes.withUnsafeMutableBytes { buffer in
                Darwin.recv(socket, buffer.baseAddress! + got, count - got, 0)
            }
            if read > 0 {
                got += read
                if let idle { deadline = max(deadline, Date().addingTimeInterval(idle)) }
            } else if read == 0 {
                throw Failure.closed
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                try Self.wait(socket, for: Int16(POLLIN), until: deadline)
            } else if errno != EINTR {
                throw Self.failure(errno)
            }
        }
        return bytes
    }

    private static func failure(_ code: Int32) -> Failure {
        switch code {
        case EPIPE, ECONNRESET, ECONNABORTED, ENOTCONN, EBADF: return .closed
        case ETIMEDOUT: return .timedOut
        case ENETDOWN, ENETUNREACH, EHOSTDOWN, EHOSTUNREACH: return .closed
        default: return .failed(code)
        }
    }

    /// One PTP/IP packet: its type and payload.
    func packet(until deadline: Date, idle: TimeInterval? = nil) throws -> (type: UInt32, payload: Data) {
        var header = PTP.Reader(try read(PTPIP.headerLength, until: deadline))
        let length = Int(header.u32()), type = header.u32()
        guard length >= PTPIP.headerLength, length <= PTPIP.longestPacket else {
            throw Failure.failed(EPROTO)
        }
        return (type, try read(length - PTPIP.headerLength, until: deadline, idle: idle))
    }

    /// Safe to call twice, and from another thread than one that is reading.
    func close() {
        let socket = lock.withLock { () -> Int32 in
            defer { descriptor = -1 }
            return descriptor
        }
        if socket >= 0 { Darwin.close(socket) }
    }
}

/// PTP over a network: a camera on Wi-Fi or Ethernet, its command connection and its event
/// connection held for as long as the camera is open.
final class PTPIPTransport: PTPTransport {
    let holdsSession = false
    /// What the camera calls itself, and its lasting identifier.
    let cameraName: String
    let cameraGUID: [UInt8]

    private let command: TetherSocket
    private let events: TetherSocket
    private var broken = false

    /// Connects both of a camera's connections; throws when nothing answers there, or the
    /// camera turns this computer away.
    init(address: NetworkCameraAddress, initiator: PTPIPInitiator, timeout: TimeInterval = 5) throws {
        let deadline = Date().addingTimeInterval(timeout)
        let command: TetherSocket
        do {
            command = try TetherSocket(host: address.host, port: address.port, timeout: timeout)
        } catch {
            throw Self.unreachable
        }
        do {
            try command.write(PTPIP.initCommand(initiator), until: deadline)
            let answer = try command.packet(until: deadline)
            if answer.type == PTPIP.PacketType.initFail.rawValue { throw Self.turnedAway }
            guard answer.type == PTPIP.PacketType.initCommandAck.rawValue,
                  let welcome = PTPIP.Welcome(answer.payload) else {
                throw TetherError(.unsupported, "What answers at that address is not a camera Fotufilm knows.")
            }
            let events = try TetherSocket(host: address.host, port: address.port,
                                          timeout: max(0.5, deadline.timeIntervalSinceNow))
            do {
                try events.write(PTPIP.initEvent(connection: welcome.connection), until: deadline)
                let acknowledged = try events.packet(until: deadline)
                if acknowledged.type == PTPIP.PacketType.initFail.rawValue { throw Self.turnedAway }
                guard acknowledged.type == PTPIP.PacketType.initEventAck.rawValue else {
                    throw TetherError(.transport, "The camera answered out of turn.")
                }
            } catch {
                events.close()
                throw error
            }
            self.command = command
            self.events = events
            cameraName = welcome.name
            cameraGUID = welcome.guid
        } catch let error as TetherError {
            command.close()
            throw error
        } catch {
            command.close()
            throw Self.problem(error, connecting: true)
        }
    }

    static let unreachable = TetherError(.disconnected, "The camera does not answer on the network. "
        + "Check that it is switched on and joined to this computer's network.")

    /// A camera that refuses this computer: it is paired with another, or not waiting for one.
    static let turnedAway = TetherError(.notReady, "The camera refused this computer. "
        + "Start pairing on the camera (Connect to PC in its network menu), then try again.")

    private static func problem(_ error: Error, connecting: Bool) -> TetherError {
        switch error as? TetherSocket.Failure {
        case .closed:
            return TetherError(.disconnected, connecting
                ? "The camera closed the connection."
                : "The camera's network connection was lost.")
        case .unreachable:
            return unreachable
        case .timedOut:
            return TetherError(.transport, "The camera stopped answering.")
        default:
            return TetherError(.transport, "The camera's network connection failed.")
        }
    }

    func transact(code: UInt16, transaction: UInt32, parameters: [UInt32], dataOut: Data?,
                  timeout: TimeInterval) throws -> PTPAnswer {
        try transact(code: code, transaction: transaction, parameters: parameters, dataOut: dataOut,
                     timeout: timeout, received: nil)
    }

    func transact(code: UInt16, transaction: UInt32, parameters: [UInt32], dataOut: Data?,
                  timeout: TimeInterval, received: ((Int) -> Void)?) throws -> PTPAnswer {
        guard !broken else { throw TetherError(.disconnected, "The camera's network connection was lost.") }
        let deadline = Date().addingTimeInterval(timeout)
        do {
            try hearEvents(until: deadline)
            try command.write(PTPIP.command(code: code, transaction: transaction, parameters: parameters,
                                            sendsData: dataOut != nil), until: deadline)
            if let dataOut {
                for packet in PTPIP.dataPackets(transaction: transaction, payload: dataOut) {
                    try command.write(packet, until: deadline)
                }
            }
            var data = Data()
            var reported = 0
            // A picture takes longer than one operation is given: the time starts again with
            // each part of the answer.
            var deadline = deadline
            while true {
                let packet = try command.packet(until: deadline, idle: timeout)
                deadline = max(deadline, Date().addingTimeInterval(timeout))
                switch PTPIP.PacketType(rawValue: packet.type) {
                case .startData:
                    var reader = PTP.Reader(packet.payload)
                    reader.skip(4)
                    let length = reader.u64()
                    if length <= UInt64(PTPIP.longestPacket) { data.reserveCapacity(Int(length)) }
                case .data, .endData:
                    guard data.count + packet.payload.count <= PTPIP.longestPacket else {
                        throw TetherSocket.Failure.failed(EPROTO)
                    }
                    data.append(packet.payload.dropFirst(4))
                    // Not of every packet of it.
                    if let received, data.count - reported >= 1 << 18 {
                        reported = data.count
                        received(data.count)
                    }
                case .commandResponse:
                    guard let (answered, answer) = PTPIP.response(packet.payload) else {
                        throw TetherSocket.Failure.failed(EPROTO)
                    }
                    // An answer left over from a transaction that was abandoned is passed over.
                    guard answered == transaction else {
                        data.removeAll(keepingCapacity: true)
                        continue
                    }
                    return PTPAnswer(code: answer.code, parameters: answer.parameters, data: data)
                case .ping:
                    try command.write(PTPIP.packet(.pong), until: deadline)
                default:
                    continue
                }
            }
        } catch {
            // Half an answer cannot be picked up again: the connection is done with.
            broken = true
            command.close()
            events.close()
            throw error as? TetherError ?? Self.problem(error, connecting: false)
        }
    }

    /// Reads what the camera has said on its event connection, so it never fills, and answers
    /// the camera's asking whether this side is still there.
    private func hearEvents(until deadline: Date) throws {
        var heard = 0
        while heard < 64, events.readable {
            let packet = try events.packet(until: min(deadline, Date().addingTimeInterval(1)))
            if packet.type == PTPIP.PacketType.ping.rawValue {
                try events.write(PTPIP.packet(.pong), until: deadline)
            }
            heard += 1
        }
    }

    func close() {
        broken = true
        command.close()
        events.close()
    }
}
#endif
