import Foundation

/// PTP over a network (CIPA DC-005, "PTP/IP"): the same operations as over USB, in packets on
/// two TCP connections to the camera's port 15740, one for commands and their data and one for
/// the camera's events. Every packet is its length, its type, and a payload, little-endian.
enum PTPIP {
    static let port: UInt16 = 15740

    enum PacketType: UInt32 {
        case initCommandRequest = 1, initCommandAck, initEventRequest, initEventAck, initFail
        case commandRequest, commandResponse, event, startData, data, cancel, endData, ping, pong
    }

    static let headerLength = 8
    /// The most one packet may claim to hold: a camera's picture is a few megabytes.
    static let longestPacket = 256 << 20
    /// The most of an operation's data sent in one packet.
    static let dataChunk = 1 << 16

    static func packet(_ type: PacketType, _ payload: Data = Data()) -> Data {
        var writer = PTP.Writer()
        writer.u32(UInt32(headerLength + payload.count))
        writer.u32(type.rawValue)
        writer.data.append(payload)
        return writer.data
    }

    /// Who is connecting: the computer's lasting identifier and its name, which a camera keeps
    /// from its pairing, then the protocol's version, 1.0.
    static func initCommand(_ initiator: PTPIPInitiator) -> Data {
        var writer = PTP.Writer()
        writer.data.append(contentsOf: initiator.guid)
        for unit in initiator.name.utf16 { writer.u16(unit) }
        writer.u16(0)
        writer.u16(0)
        writer.u16(1)
        return packet(.initCommandRequest, writer.data)
    }

    /// What a camera answers a connection with: the number that ties the event connection to
    /// this one, its own identifier and its name.
    struct Welcome: Equatable {
        var connection: UInt32
        var guid: [UInt8]
        var name: String

        init?(_ payload: Data) {
            guard payload.count >= 20 else { return nil }
            var reader = PTP.Reader(payload)
            connection = reader.u32()
            guid = (0..<16).map { _ in reader.u8() }
            var units: [UInt16] = []
            while reader.remaining >= 2, case let unit = reader.u16(), unit != 0 { units.append(unit) }
            name = String(decoding: units, as: UTF16.self)
        }
    }

    static func initEvent(connection: UInt32) -> Data {
        var writer = PTP.Writer()
        writer.u32(connection)
        return packet(.initEventRequest, writer.data)
    }

    /// An operation's command; `sendsData` says a data phase from this side follows.
    static func command(code: UInt16, transaction: UInt32, parameters: [UInt32], sendsData: Bool) -> Data {
        var writer = PTP.Writer()
        writer.u32(sendsData ? 2 : 1)
        writer.u16(code)
        writer.u32(transaction)
        parameters.forEach { writer.u32($0) }
        return packet(.commandRequest, writer.data)
    }

    /// An operation's data from this side: its length, then the data in packets, the last of
    /// them marked as the end.
    static func dataPackets(transaction: UInt32, payload: Data) -> [Data] {
        var start = PTP.Writer()
        start.u32(transaction)
        start.u32(UInt32(truncatingIfNeeded: payload.count))
        start.u32(UInt32(truncatingIfNeeded: UInt64(payload.count) >> 32))
        var packets = [packet(.startData, start.data)]
        var offset = 0
        repeat {
            let count = min(dataChunk, payload.count - offset)
            var writer = PTP.Writer()
            writer.u32(transaction)
            writer.data.append(payload.subdata(in: (payload.startIndex + offset)..<(payload.startIndex + offset + count)))
            offset += count
            packets.append(packet(offset >= payload.count ? .endData : .data, writer.data))
        } while offset < payload.count
        return packets
    }

    /// A camera's response to an operation: its code, the transaction, and its parameters.
    static func response(_ payload: Data) -> (transaction: UInt32, answer: PTPAnswer)? {
        guard payload.count >= 6 else { return nil }
        var reader = PTP.Reader(payload)
        let code = reader.u16(), transaction = reader.u32()
        var parameters: [UInt32] = []
        while reader.remaining >= 4 { parameters.append(reader.u32()) }
        return (transaction, PTPAnswer(code: code, parameters: parameters))
    }
}

/// This computer as a camera on the network knows it. A camera that was paired lets the same
/// identifier and name back in without pairing again.
struct PTPIPInitiator: Equatable {
    /// Sixteen bytes that stay the same for this computer.
    var guid: [UInt8]
    var name: String

    init(guid: [UInt8], name: String) {
        self.guid = Array((guid + [UInt8](repeating: 0, count: 16)).prefix(16))
        self.name = Self.plain(name)
    }

    /// A name a camera's screen can show: plain letters, at most 31 of them.
    static func plain(_ name: String) -> String {
        let straightened = name.replacingOccurrences(of: "\u{2019}", with: "'")
        let kept = straightened.unicodeScalars.filter { $0.value >= 0x20 && $0.value < 0x7F }
        let plain = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
        return plain.isEmpty ? "Fotufilm" : String(plain.prefix(31))
    }
}

/// A camera's place on the network.
struct NetworkCameraAddress: Hashable {
    var host: String
    var port: UInt16 = PTPIP.port

    /// Names the camera for `TetherCameras.open`.
    var id: String { "net:\(host):\(port)" }

    init(host: String, port: UInt16 = PTPIP.port) {
        self.host = host
        self.port = port
    }

    init?(id: String) {
        guard id.hasPrefix("net:") else { return nil }
        self.init(String(id.dropFirst(4)))
    }

    /// An address as a person writes it: "192.168.1.1", "camera.local" or either with ":port".
    /// A bare IPv6 address is taken whole.
    init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 255,
              trimmed.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F && $0 != "/" })
        else { return nil }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2 {
            guard !parts[0].isEmpty, let port = UInt16(parts[1]), port > 0 else { return nil }
            self.init(host: String(parts[0]), port: port)
        } else if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let rest = trimmed[trimmed.index(after: close)...]
            guard !host.isEmpty else { return nil }
            if rest.isEmpty {
                self.init(host: host)
            } else {
                guard rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()), port > 0 else { return nil }
                self.init(host: host, port: port)
            }
        } else {
            self.init(host: trimmed)
        }
    }
}
