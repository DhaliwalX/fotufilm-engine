#if os(macOS)
import Darwin
import Foundation
@testable import FotufilmTether

/// A Nikon body on the network as a computer hears it: a PTP/IP camera on a port of this
/// computer, answering operations from a `ScriptedNikon`, with the pairing a body asks for the
/// first time and the ways a wireless connection goes wrong.
final class NetworkNikon {
    enum Pairing: Equatable {
        /// Paired already, or a body that asks for none.
        case none
        /// Showing its code and waiting for a computer.
        case waiting
        /// A computer read the code back; the pairing is to be completed on a new connection.
        case accepted
        case done
    }

    let body = ScriptedNikon()
    let port: UInt16
    var name = "Z6_3"
    var guid = [UInt8](1...16)
    /// Turns every computer away as it connects.
    var refuses = false
    var pairing = Pairing.none
    /// Whether the body ends the connection as it accepts a computer, as most do.
    var hangsUpOnAccept = true
    var hangsUpOnComplete = false
    /// A body that will not describe itself to a computer it is not paired with.
    var deniesStrangers = false
    /// Sends its data a few bytes to a packet, with a wait between packets.
    var chunk = 1 << 16
    var pause: TimeInterval = 0
    /// Operations to answer before the connection is dropped, or before it goes silent.
    var dropAfter: Int?
    var silentAfter: Int?
    /// Asks on the event connection whether the computer is there, before each answer.
    var pings = false

    private let lock = NSLock()
    private var listener: Int32
    private var sockets: [Int32] = []
    private var eventSockets: [Int32] = []
    private var _commandConnections = 0
    private var _initiators: [PTPIPInitiator] = []
    private var _pongs = 0
    private var _knocks = 0

    /// The command connections made, who made them, and the answers to its pings.
    var commandConnections: Int { lock.withLock { _commandConnections } }
    var initiators: [PTPIPInitiator] { lock.withLock { _initiators } }
    var pongs: Int { lock.withLock { _pongs } }
    /// Connections that said nothing: a finder looking whether a camera is there.
    var knocks: Int { lock.withLock { _knocks } }

    var address: NetworkCameraAddress { NetworkCameraAddress(host: "127.0.0.1", port: port) }

    init() {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        self.listener = listener
        var on: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, size) }
        }
        listen(listener, 8)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &size) }
        }
        port = UInt16(bigEndian: address.sin_port)
        let listening = listener
        Thread.detachNewThread { [weak self] in
            while true {
                let accepted = accept(listening, nil, nil)
                guard accepted >= 0 else { return }
                var on: Int32 = 1
                setsockopt(accepted, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                guard let self else {
                    close(accepted)
                    return
                }
                self.lock.withLock { self.sockets.append(accepted) }
                Thread.detachNewThread { [weak self] in self?.serve(accepted) }
            }
        }
    }

    deinit {
        stop()
    }

    /// Switches the camera off: nothing answers at its port any more.
    func stop() {
        lock.lock()
        let open = sockets + (listener >= 0 ? [listener] : [])
        sockets = []
        eventSockets = []
        listener = -1
        lock.unlock()
        for socket in open {
            shutdown(socket, SHUT_RDWR)
            close(socket)
        }
    }

    /// Drops every connection, as a camera out of the network's reach does.
    func drop() {
        lock.lock()
        let open = sockets
        sockets = []
        eventSockets = []
        lock.unlock()
        for socket in open {
            shutdown(socket, SHUT_RDWR)
            close(socket)
        }
    }

    // ── The wire ──────────────────────────────────────────────────────────────────────────────

    private func read(_ socket: Int32, _ count: Int) -> Data? {
        var bytes = Data(count: count)
        var got = 0
        while got < count {
            let read = bytes.withUnsafeMutableBytes { recv(socket, $0.baseAddress! + got, count - got, 0) }
            guard read > 0 else { return nil }
            got += read
        }
        return bytes
    }

    private func packet(_ socket: Int32) -> (type: UInt32, payload: Data)? {
        guard let header = read(socket, 8) else { return nil }
        var reader = PTP.Reader(header)
        let length = Int(reader.u32()), type = reader.u32()
        guard length >= 8, let payload = read(socket, length - 8) else { return nil }
        return (type, payload)
    }

    @discardableResult
    private func write(_ socket: Int32, _ type: PTPIP.PacketType, _ payload: Data = Data()) -> Bool {
        let bytes = PTPIP.packet(type, payload)
        return bytes.withUnsafeBytes { send(socket, $0.baseAddress!, bytes.count, 0) } == bytes.count
    }

    private func serve(_ socket: Int32) {
        defer {
            let ours = lock.withLock { () -> Bool in
                guard let index = sockets.firstIndex(of: socket) else { return false }
                sockets.remove(at: index)
                eventSockets.removeAll { $0 == socket }
                return true
            }
            if ours { close(socket) }
        }
        guard let first = packet(socket) else {
            lock.withLock { _knocks += 1 }
            return
        }
        switch PTPIP.PacketType(rawValue: first.type) {
        case .initCommandRequest:
            guard !refuses else {
                var reason = PTP.Writer()
                reason.u32(1)
                write(socket, .initFail, reason.data)
                return
            }
            var reader = PTP.Reader(first.payload)
            let guid = (0..<16).map { _ in reader.u8() }
            var units: [UInt16] = []
            while reader.remaining >= 2, case let unit = reader.u16(), unit != 0 { units.append(unit) }
            let number = lock.withLock { () -> UInt32 in
                _commandConnections += 1
                _initiators.append(PTPIPInitiator(guid: guid, name: String(decoding: units, as: UTF16.self)))
                return UInt32(_commandConnections)
            }
            var welcome = PTP.Writer()
            welcome.u32(number)
            welcome.data.append(contentsOf: self.guid)
            for unit in name.utf16 { welcome.u16(unit) }
            welcome.u16(0)
            welcome.u16(0)
            welcome.u16(1)
            write(socket, .initCommandAck, welcome.data)
            commands(socket)
        case .initEventRequest:
            lock.withLock { eventSockets.append(socket) }
            write(socket, .initEventAck)
            while let said = packet(socket) {
                if said.type == PTPIP.PacketType.pong.rawValue { lock.withLock { _pongs += 1 } }
            }
        default:
            return
        }
    }

    private func commands(_ socket: Int32) {
        while let request = packet(socket), request.type == PTPIP.PacketType.commandRequest.rawValue {
            var reader = PTP.Reader(request.payload)
            let phase = reader.u32(), code = reader.u16(), transaction = reader.u32()
            var parameters: [UInt32] = []
            while reader.remaining >= 4 { parameters.append(reader.u32()) }
            var sent: Data?
            if phase == 2 {
                var data = Data()
                guard let start = packet(socket), start.type == PTPIP.PacketType.startData.rawValue else { return }
                while let part = packet(socket) {
                    data.append(part.payload.dropFirst(4))
                    if part.type == PTPIP.PacketType.endData.rawValue { break }
                }
                sent = data
            }
            if let left = silentAfter {
                if left == 0 {
                    // Holds the connection and says nothing more.
                    while packet(socket) != nil {}
                    return
                }
                silentAfter = left - 1
            }
            if let left = dropAfter {
                if left == 0 {
                    drop()
                    return
                }
                dropAfter = left - 1
            }
            guard let answer = answer(code, transaction, parameters, sent) else { return }
            if pings, let events = lock.withLock({ eventSockets.last }) { write(events, .ping) }
            if !answer.data.isEmpty {
                var start = PTP.Writer()
                start.u32(transaction)
                start.u32(UInt32(answer.data.count))
                start.u32(0)
                write(socket, .startData, start.data)
                var offset = 0
                while offset < answer.data.count {
                    let count = min(chunk, answer.data.count - offset)
                    var part = PTP.Writer()
                    part.u32(transaction)
                    part.data.append(answer.data.subdata(in: (answer.data.startIndex + offset)..<(answer.data.startIndex + offset + count)))
                    offset += count
                    if pause > 0 { Thread.sleep(forTimeInterval: pause) }
                    write(socket, offset >= answer.data.count ? .endData : .data, part.data)
                }
            }
            var response = PTP.Writer()
            response.u16(answer.code)
            response.u32(transaction)
            answer.parameters.forEach { response.u32($0) }
            guard write(socket, .commandResponse, response.data) else { return }
        }
    }

    /// The body's answer; nil when it hangs up instead.
    private func answer(_ code: UInt16, _ transaction: UInt32, _ parameters: [UInt32],
                        _ sent: Data?) -> PTPAnswer? {
        switch (code, parameters.first) {
        case (NikonPairing.getPairingCode, _):
            lock.withLock { body.note(code, parameters) }
            guard pairing == .waiting else { return PTPAnswer(code: PTP.Response.operationNotSupported) }
            var writer = PTP.Writer()
            writer.u32(6)
            [4, 0, 7, 1, 9, 2].forEach { writer.u8($0) }
            return PTPAnswer(code: PTP.Response.ok, data: writer.data)
        case (NikonPairing.completePairing, NikonPairing.authenticated):
            lock.withLock { body.note(code, parameters) }
            guard pairing == .waiting else { return PTPAnswer(code: PTP.Response.accessDenied) }
            pairing = .accepted
            return hangsUpOnAccept ? nil : PTPAnswer(code: PTP.Response.ok)
        case (NikonPairing.completePairing, NikonPairing.complete):
            lock.withLock { body.note(code, parameters) }
            guard pairing == .accepted else { return PTPAnswer(code: PTP.Response.accessDenied) }
            pairing = .done
            return hangsUpOnComplete ? nil : PTPAnswer(code: PTP.Response.ok)
        default:
            break
        }
        let stranger = pairing == .waiting || pairing == .accepted || deniesStrangers
        if stranger, code != PTP.Operation.openSession, code != PTP.Operation.closeSession {
            lock.withLock { body.note(code, parameters) }
            return PTPAnswer(code: PTP.Response.accessDenied)
        }
        return lock.withLock {
            try? body.transact(code: code, transaction: transaction, parameters: parameters, dataOut: sent,
                               timeout: 1)
        }
    }
}
#endif
