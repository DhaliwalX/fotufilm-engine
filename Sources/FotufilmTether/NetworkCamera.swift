#if os(macOS) || os(iOS)
import CryptoKit
import Foundation
#if os(macOS)
import IOKit
import SystemConfiguration
#endif

/// What is kept of network cameras between sessions: which have been paired with this
/// computer, and where the last ones were.
struct NetworkCameraMemory {
    var defaults = UserDefaults.standard

    private static let pairedKey = "tether.pairedCameras"
    private static let addressesKey = "tether.networkCameras"

    private static func name(_ guid: [UInt8]) -> String {
        guid.map { String(format: "%02x", $0) }.joined()
    }

    func isPaired(_ guid: [UInt8]) -> Bool {
        (defaults.stringArray(forKey: Self.pairedKey) ?? []).contains(Self.name(guid))
    }

    func setPaired(_ guid: [UInt8], _ paired: Bool) {
        // A camera that names itself with nothing is not told from another.
        guard guid.contains(where: { $0 != 0 }) else { return }
        var names = (defaults.stringArray(forKey: Self.pairedKey) ?? []).filter { $0 != Self.name(guid) }
        if paired { names.insert(Self.name(guid), at: 0) }
        defaults.set(Array(names.prefix(16)), forKey: Self.pairedKey)
    }

    /// Where cameras last connected, the newest first.
    var addresses: [NetworkCameraAddress] {
        (defaults.stringArray(forKey: Self.addressesKey) ?? []).compactMap { NetworkCameraAddress($0) }
    }

    func remember(_ address: NetworkCameraAddress) {
        let text = address.host.contains(":") ? "[\(address.host)]:\(address.port)"
            : "\(address.host):\(address.port)"
        let others = (defaults.stringArray(forKey: Self.addressesKey) ?? []).filter { $0 != text }
        defaults.set(Array(([text] + others).prefix(4)), forKey: Self.addressesKey)
    }
}

extension PTPIPInitiator {
    #if os(macOS)
    /// This computer: its name, and an identifier made from its hardware's so it stays the
    /// same, without being the hardware's own.
    static let thisComputer: PTPIPInitiator = {
        let name = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? ""
        return PTPIPInitiator(guid: guid(ofMachine: machine() ?? name), name: name)
    }()

    private static func machine() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                  IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString,
                                               kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
    }
    #else
    /// This device, as a camera knows it: the name the app gave (`TetherCameras.computerName`),
    /// and an identifier made once and kept, so a camera paired with the app lets it in again.
    static var thisComputer: PTPIPInitiator {
        let defaults = UserDefaults.standard
        let key = "tether.initiator"
        let machine = defaults.string(forKey: key) ?? {
            let made = UUID().uuidString
            defaults.set(made, forKey: key)
            return made
        }()
        return PTPIPInitiator(guid: guid(ofMachine: machine), name: TetherCameras.computerName)
    }
    #endif

    static func guid(ofMachine machine: String) -> [UInt8] {
        Array(SHA256.hash(data: Data("fotufilm-tether:\(machine)".utf8)).prefix(16))
    }
}

/// A Nikon's pairing with a computer on its network. The camera shows a code and waits; a
/// computer that reads the code back is accepted, in two steps on two connections, and is let
/// in from then on by its identifier and name.
enum NikonPairing {
    static let getPairingCode: UInt16 = 0x952B
    static let completePairing: UInt16 = 0x935A
    static let authenticated: UInt32 = 0x2002
    static let complete: UInt32 = 0x2001
    static let attempts = 5

    /// The digits a camera shows while it waits to be paired; nil when the answer is not a code.
    static func code(_ data: Data) -> String? {
        var reader = PTP.Reader(data)
        let count = Int(reader.u32())
        guard count > 0, count <= 16, reader.remaining >= count else { return nil }
        var digits = ""
        for _ in 0..<count {
            switch reader.u8() {
            case let digit where digit <= 9: digits.append(Character(UnicodeScalar(digit + 0x30)))
            case let digit where digit >= 0x30 && digit <= 0x39: digits.append(Character(UnicodeScalar(digit)))
            default: return nil
            }
        }
        return digits
    }

    /// Asks an open session's camera whether it waits to be paired, and accepts if it does.
    /// Answers whether it did: the camera then ends the connection, and `finish` completes the
    /// pairing on new ones.
    static func accept(_ session: PTPSession) throws -> Bool {
        guard try session.send(getPairingCode).isOK else { return false }
        do {
            let answer = try session.send(completePairing, [authenticated])
            guard answer.isOK else {
                throw TetherError(.notReady, String(format: "The camera did not accept the pairing "
                    + "(code %04X). Start pairing on the camera again, then try again.", answer.code))
            }
        } catch let error as TetherError where error.kind == .disconnected {
            // The camera closes the connection as it accepts.
        }
        return true
    }

    /// Completes a pairing the camera accepted, on a connection of its own.
    static func finish(pause: TimeInterval, connect: () throws -> PTPTransport) throws {
        var last = TetherError(.notReady, "The camera did not finish pairing. "
            + "Start pairing on the camera again, then try again.")
        for _ in 0..<attempts {
            Thread.sleep(forTimeInterval: pause)
            let session: PTPSession
            do {
                session = PTPSession(transport: try connect())
                try session.begin()
            } catch {
                // The camera is still letting the last connection go.
                continue
            }
            defer { session.close() }
            do {
                let answer = try session.send(completePairing, [complete])
                if answer.isOK { return }
                last = TetherError(.notReady, String(format: "The camera did not finish pairing "
                    + "(code %04X). Start pairing on the camera again, then try again.", answer.code))
            } catch let error as TetherError where error.kind == .disconnected {
                // Closing the connection is how some bodies say the pairing is done.
                return
            }
        }
        throw last
    }
}

/// Cameras on the network: connecting one, pairing it the first time.
enum NetworkCameras {
    /// Connects the camera at `address` and starts its live view. A Nikon that waits to be
    /// paired is paired on the way.
    static func open(_ address: NetworkCameraAddress, initiator: PTPIPInitiator = .thisComputer,
                     memory: NetworkCameraMemory = NetworkCameraMemory(),
                     pause: TimeInterval = 0.4) throws -> TetherCamera {
        try open(address, initiator: initiator, memory: memory, pause: pause, again: true)
    }

    private static func open(_ address: NetworkCameraAddress, initiator: PTPIPInitiator,
                             memory: NetworkCameraMemory, pause: TimeInterval,
                             again: Bool) throws -> TetherCamera {
        let connect = { try PTPIPTransport(address: address, initiator: initiator) }
        var transport = try connect()
        let guid = transport.cameraGUID
        let known = memory.isPaired(guid)
        var session = PTPSession(transport: transport)
        var begun = false
        if !known {
            // A camera this computer has not used may be waiting to be paired.
            do {
                try session.begin()
                begun = true
            } catch {
                session.close()
                throw unpaired(error)
            }
            do {
                if try NikonPairing.accept(session) {
                    session.close()
                    try NikonPairing.finish(pause: pause, connect: connect)
                    Thread.sleep(forTimeInterval: pause)
                    begun = false
                }
            } catch let error as TetherError where error.kind == .disconnected {
                // It was not waiting, and hung up on being asked.
                begun = false
            } catch {
                session.close()
                throw error
            }
            if !begun {
                transport = try connect()
                session = PTPSession(transport: transport)
            }
        }
        do {
            let name = transport.cameraName.isEmpty ? "The camera" : transport.cameraName
            let camera = try TetherCameras.open(session: session, begun: begun, fallbackName: name,
                                                connection: .network)
            memory.setPaired(guid, true)
            memory.remember(address)
            return camera
        } catch let error as TetherError where known && again && Self.refused(error) {
            // A camera that was reset, or paired with another computer since, forgets this one.
            memory.setPaired(guid, false)
            Thread.sleep(forTimeInterval: pause)
            do {
                return try open(address, initiator: initiator, memory: memory, pause: pause, again: false)
            } catch let second as TetherError where second.kind == .disconnected {
                throw error
            }
        } catch {
            throw known ? error : unpaired(error)
        }
    }

    private static func refused(_ error: TetherError) -> Bool {
        error.kind == .notReady || error.kind == .transport
    }

    /// What went wrong, with what to do when the reason may be that the camera has not been
    /// paired with this computer.
    private static func unpaired(_ error: Error) -> Error {
        guard let error = error as? TetherError, refused(error),
              error != PTPIPTransport.turnedAway else { return error }
        return TetherError(error.kind, error.description + " If the camera has not been paired with this "
            + "computer, start pairing on it (Connect to PC in its network menu), then try again.")
    }
}
#endif
