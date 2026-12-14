import Foundation

/// The Picture Transfer Protocol (ISO 15740) as a tethered camera speaks it: operations with up
/// to five parameters, an optional data phase either way, and a response code. Everything is
/// little-endian.
public enum PTP {
    public enum Operation {
        public static let getDeviceInfo: UInt16 = 0x1001
        public static let openSession: UInt16 = 0x1002
        public static let closeSession: UInt16 = 0x1003
        public static let getObjectInfo: UInt16 = 0x1008
        public static let getObject: UInt16 = 0x1009
        public static let deleteObject: UInt16 = 0x100B
        public static let getDevicePropDesc: UInt16 = 0x1014
        public static let getDevicePropValue: UInt16 = 0x1015
        public static let setDevicePropValue: UInt16 = 0x1016
    }

    public enum Response {
        public static let ok: UInt16 = 0x2001
        public static let sessionNotOpen: UInt16 = 0x2003
        public static let operationNotSupported: UInt16 = 0x2005
        public static let invalidObjectHandle: UInt16 = 0x2009
        public static let devicePropNotSupported: UInt16 = 0x200A
        public static let accessDenied: UInt16 = 0x200F
        public static let deviceBusy: UInt16 = 0x2019
        public static let sessionAlreadyOpen: UInt16 = 0x201E
    }

    /// The types of a USB container (PIMA 15740 annex D).
    enum ContainerType: UInt16 {
        case command = 1, data = 2, response = 3, event = 4
    }

    /// A container's header: its whole length, type, code and transaction.
    static let headerLength = 12

    static func commandContainer(code: UInt16, transaction: UInt32, parameters: [UInt32]) -> Data {
        var writer = Writer()
        writer.u32(UInt32(headerLength + 4 * parameters.count))
        writer.u16(ContainerType.command.rawValue)
        writer.u16(code)
        writer.u32(transaction)
        parameters.forEach { writer.u32($0) }
        return writer.data
    }

    static func dataContainer(code: UInt16, transaction: UInt32, payload: Data) -> Data {
        var writer = Writer()
        writer.u32(UInt32(headerLength + payload.count))
        writer.u16(ContainerType.data.rawValue)
        writer.u16(code)
        writer.u32(transaction)
        writer.data.append(payload)
        return writer.data
    }

    /// Little-endian values appended to bytes.
    public struct Writer {
        public var data = Data()
        public init() {}
        public mutating func u8(_ value: UInt8) { data.append(value) }
        public mutating func u16(_ value: UInt16) {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8(value >> 8))
        }
        public mutating func u32(_ value: UInt32) {
            for shift in stride(from: 0, to: 32, by: 8) { data.append(UInt8((value >> UInt32(shift)) & 0xFF)) }
        }
    }

    /// Little-endian values read from bytes. A read past the end answers zero and marks the
    /// reader `truncated`, so a short answer from a camera never traps.
    public struct Reader {
        private let bytes: [UInt8]
        public private(set) var offset = 0
        public private(set) var truncated = false

        public init(_ data: Data) { bytes = [UInt8](data) }

        public var remaining: Int { max(0, bytes.count - offset) }

        public mutating func skip(_ count: Int) { offset += count }

        public mutating func u8() -> UInt8 { UInt8(truncatingIfNeeded: integer(1)) }
        public mutating func u16() -> UInt16 { UInt16(truncatingIfNeeded: integer(2)) }
        public mutating func u32() -> UInt32 { UInt32(truncatingIfNeeded: integer(4)) }
        public mutating func u64() -> UInt64 { integer(8) }

        private mutating func integer(_ size: Int) -> UInt64 {
            guard offset >= 0, offset + size <= bytes.count else {
                truncated = true
                offset += size
                return 0
            }
            var value: UInt64 = 0
            for index in 0..<size { value |= UInt64(bytes[offset + index]) << UInt64(8 * index) }
            offset += size
            return value
        }

        /// A PTP string: a count of UTF-16 code units, then the units, the last one a null.
        public mutating func string() -> String {
            let count = Int(u8())
            var units: [UInt16] = []
            for _ in 0..<count { units.append(u16()) }
            if units.last == 0 { units.removeLast() }
            return String(decoding: units, as: UTF16.self)
        }

        public mutating func array16() -> [UInt16] {
            let count = Int(u32())
            guard count <= remaining / 2 else {
                truncated = true
                return []
            }
            return (0..<count).map { _ in u16() }
        }

        /// A value of a PTP data type (5.3 of the standard): integers up to 64 bits as their
        /// bit pattern; nil for the types a tether never reads (128-bit integers, arrays).
        public mutating func value(type: UInt16) -> PropertyValue? {
            switch type {
            case 0x0001: return .integer(Int64(Int8(bitPattern: u8())))
            case 0x0002: return .integer(Int64(u8()))
            case 0x0003: return .integer(Int64(Int16(bitPattern: u16())))
            case 0x0004: return .integer(Int64(u16()))
            case 0x0005: return .integer(Int64(Int32(bitPattern: u32())))
            case 0x0006: return .integer(Int64(u32()))
            case 0x0007: return .integer(Int64(bitPattern: u64()))
            case 0x0008: return .integer(Int64(bitPattern: u64()))
            case 0xFFFF: return .string(string())
            default: return nil
            }
        }
    }

    public enum PropertyValue: Equatable {
        case integer(Int64)
        case string(String)

        public var integer: Int64? {
            if case .integer(let value) = self { return value }
            return nil
        }
    }

    /// The bytes of an integer property value of a PTP data type; nil for other types.
    static func encode(_ value: Int64, type: UInt16) -> Data? {
        var writer = Writer()
        switch type {
        case 0x0001, 0x0002: writer.u8(UInt8(truncatingIfNeeded: value))
        case 0x0003, 0x0004: writer.u16(UInt16(truncatingIfNeeded: value))
        case 0x0005, 0x0006: writer.u32(UInt32(truncatingIfNeeded: value))
        case 0x0007, 0x0008:
            writer.u32(UInt32(truncatingIfNeeded: value))
            writer.u32(UInt32(truncatingIfNeeded: value >> 32))
        default: return nil
        }
        return writer.data
    }
}

/// What a camera answered to one operation.
public struct PTPAnswer {
    public var code: UInt16
    public var parameters: [UInt32]
    /// The data phase the camera sent, without its container header; empty when it sent none.
    public var data: Data

    public init(code: UInt16, parameters: [UInt32] = [], data: Data = Data()) {
        self.code = code
        self.parameters = parameters
        self.data = data
    }

    public var isOK: Bool { code == PTP.Response.ok }
}

/// A camera that cannot be reached or does not answer as the protocol says. `description` is
/// written for the person at the camera.
public struct TetherError: Error, CustomStringConvertible, Equatable {
    public enum Kind: Equatable {
        /// No such camera is connected (unplugged, switched off).
        case disconnected
        /// Another program holds the camera.
        case inUse
        /// The camera is connected but refuses remote control as it stands.
        case notReady
        /// This camera, or what was asked of it, is not supported.
        case unsupported
        /// The focus drive reached the end of the lens's travel.
        case focusLimit
        /// The camera stopped answering or answered out of protocol.
        case transport
    }

    public var kind: Kind
    public var description: String

    public init(_ kind: Kind, _ description: String) {
        self.kind = kind
        self.description = description
    }
}

/// What a camera says of a picture it holds (GetObjectInfo): what is needed to save it.
public struct PTPObjectInfo: Equatable {
    public var format: UInt16
    public var size: UInt32
    /// The folder the picture is in on a card; zero for one held in the camera's memory.
    public var parent: UInt32
    public var filename: String

    public init(_ data: Data) throws {
        var reader = PTP.Reader(data)
        reader.skip(4)  // storage
        format = reader.u16()
        reader.skip(2)  // protection
        size = reader.u32()
        reader.skip(2 + 4 + 4 + 4 + 4 + 4 + 4)  // thumbnail and picture sizes, bit depth
        parent = reader.u32()
        reader.skip(2 + 4 + 4)  // association, sequence number
        filename = reader.string()
        if reader.truncated {
            throw TetherError(.transport, "The camera's description of the picture could not be read.")
        }
    }
}

/// What a camera says of itself (GetDeviceInfo).
public struct PTPDeviceInfo: Equatable {
    public var vendorExtension: UInt32 = 0
    public var operations: Set<UInt16> = []
    public var properties: Set<UInt16> = []
    public var manufacturer = ""
    public var model = ""
    public var version = ""
    public var serial = ""

    public init() {}

    public init(_ data: Data) throws {
        var reader = PTP.Reader(data)
        reader.skip(2)  // standard version
        vendorExtension = reader.u32()
        reader.skip(2)  // vendor extension version
        _ = reader.string()
        reader.skip(2)  // functional mode
        operations = Set(reader.array16())
        _ = reader.array16()  // events
        properties = Set(reader.array16())
        _ = reader.array16()  // capture formats
        _ = reader.array16()  // image formats
        manufacturer = reader.string()
        model = reader.string()
        version = reader.string()
        serial = reader.string()
        if reader.truncated {
            throw TetherError(.transport, "The camera's description could not be read.")
        }
    }
}

/// A device property as the camera describes it (GetDevicePropDesc): its type, its value, and
/// the values it may take when the camera lists them.
public struct PTPPropertyDescription: Equatable {
    public var code: UInt16
    public var type: UInt16
    public var writable: Bool
    public var current: PTP.PropertyValue
    /// The listed values, or empty for a range or an unconstrained property.
    public var choices: [Int64] = []
    /// A range's least, greatest and step.
    public var range: (minimum: Int64, maximum: Int64, step: Int64)?

    public static func == (a: Self, b: Self) -> Bool {
        a.code == b.code && a.type == b.type && a.writable == b.writable && a.current == b.current
            && a.choices == b.choices && a.range?.minimum == b.range?.minimum
            && a.range?.maximum == b.range?.maximum && a.range?.step == b.range?.step
    }

    public init(_ data: Data) throws {
        var reader = PTP.Reader(data)
        code = reader.u16()
        type = reader.u16()
        writable = reader.u8() == 1
        let unreadable = TetherError(.transport, "A camera setting could not be read.")
        guard reader.value(type: type) != nil, let value = reader.value(type: type) else {
            throw unreadable
        }
        current = value
        switch reader.u8() {
        case 1:
            guard let low = reader.value(type: type)?.integer, let high = reader.value(type: type)?.integer,
                  let step = reader.value(type: type)?.integer else { throw unreadable }
            range = (low, high, step)
        case 2:
            let count = Int(reader.u16())
            for _ in 0..<min(count, 4096) {
                guard let choice = reader.value(type: type)?.integer else { break }
                choices.append(choice)
            }
        default:
            break
        }
        if reader.truncated { throw unreadable }
    }
}
