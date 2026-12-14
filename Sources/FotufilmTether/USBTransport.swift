#if canImport(IOUSBHost)
import Foundation
import IOKit
import IOUSBHost

/// A camera on a USB port, known by where it is plugged in.
struct USBCameraPort: Equatable {
    var locationID: UInt32
    var vendorID: UInt16
    var productID: UInt16
    var name: String

    var id: String { String(format: "usb:%08x", locationID) }
}

/// PTP over the USB still-image class (PIMA 15740 annex D): containers on a bulk pipe each way,
/// the interface held for this program alone while it is open.
final class USBStillImageTransport: PTPTransport {
    let holdsSession = false

    private let interface: IOUSBHostInterface
    private let input: IOUSBHostPipe
    private let output: IOUSBHostPipe
    /// The read buffer: a live-view frame fits in one read.
    private let buffer = NSMutableData(length: 1 << 20)!

    /// The cameras plugged in: every interface of the still-image class.
    static func ports() -> [USBCameraPort] {
        var ports: [USBCameraPort] = []
        forEachInterface { service in
            if let port = port(of: service) { ports.append(port) }
        }
        return ports
    }

    private static func forEachInterface(_ body: (io_service_t) -> Void) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"),
                                           &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            body(service)
            IOObjectRelease(service)
        }
    }

    private static func port(of service: io_service_t) -> USBCameraPort? {
        func number(_ key: String) -> Int? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Int
        }
        // Still image capture, as cameras in their PTP or "PC remote" mode present themselves.
        guard number("bInterfaceClass") == 6, number("bInterfaceSubClass") == 1,
              let location = number("locationID"), let vendor = number("idVendor"),
              let product = number("idProduct") else { return nil }
        let name = IORegistryEntryCreateCFProperty(service, "USB Product Name" as CFString,
                                                   kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
        return USBCameraPort(locationID: UInt32(truncatingIfNeeded: location),
                             vendorID: UInt16(truncatingIfNeeded: vendor),
                             productID: UInt16(truncatingIfNeeded: product),
                             name: name ?? "Camera")
    }

    init(port: USBCameraPort) throws {
        var found: IOUSBHostInterface?
        var failure: Error?
        Self.forEachInterface { service in
            guard found == nil, failure == nil, Self.port(of: service) == port else { return }
            do {
                found = try IOUSBHostInterface(__ioService: service, options: [], queue: nil,
                                               interestHandler: nil)
            } catch {
                failure = Self.holder(of: service).map(Self.heldBy) ?? Self.problem(error, opening: true)
            }
        }
        if let failure { throw failure }
        guard let interface = found else {
            throw TetherError(.disconnected, "\(port.name) is no longer connected.")
        }
        self.interface = interface
        guard let (inAddress, outAddress) = Self.bulkEndpoints(of: interface) else {
            interface.destroy()
            throw TetherError(.unsupported, "\(port.name) has no picture-transfer connection.")
        }
        do {
            input = try interface.copyPipe(withAddress: inAddress)
            output = try interface.copyPipe(withAddress: outAddress)
        } catch {
            interface.destroy()
            throw Self.problem(error, opening: true)
        }
    }

    /// The interface's bulk-in and bulk-out endpoint addresses, read from the configuration
    /// descriptor.
    private static func bulkEndpoints(of interface: IOUSBHostInterface) -> (Int, Int)? {
        let configuration = interface.configurationDescriptor
        let total = Int(configuration.pointee.wTotalLength)
        let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(configuration), count: total)
        let number = interface.interfaceDescriptor.pointee.bInterfaceNumber
        var offset = 0
        var ours = false
        var input: Int?, output: Int?
        while offset + 2 <= total {
            let length = Int(bytes[offset]), type = bytes[offset + 1]
            if length < 2 { break }
            if type == 4, offset + 3 <= total {
                ours = bytes[offset + 2] == number
            } else if type == 5, ours, offset + 4 <= total, bytes[offset + 3] & 3 == 2 {
                let address = Int(bytes[offset + 2])
                if address & 0x80 != 0 { input = input ?? address } else { output = output ?? address }
            }
            offset += length
        }
        guard let input, let output else { return nil }
        return (input, output)
    }

    func transact(code: UInt16, transaction: UInt32, parameters: [UInt32], dataOut: Data?,
                  timeout: TimeInterval) throws -> PTPAnswer {
        try transact(code: code, transaction: transaction, parameters: parameters, dataOut: dataOut,
                     timeout: timeout, received: nil)
    }

    func transact(code: UInt16, transaction: UInt32, parameters: [UInt32], dataOut: Data?,
                  timeout: TimeInterval, received: ((Int) -> Void)?) throws -> PTPAnswer {
        do {
            try write(PTP.commandContainer(code: code, transaction: transaction, parameters: parameters),
                      timeout: timeout)
            if let dataOut {
                try write(PTP.dataContainer(code: code, transaction: transaction, payload: dataOut),
                          timeout: timeout)
            }
            var data = Data()
            // An answer left over from a transaction another program abandoned is passed over.
            for _ in 0..<8 {
                let container = try readContainer(timeout: timeout, received: received)
                var reader = PTP.Reader(container.prefix(PTP.headerLength))
                reader.skip(4)
                let type = reader.u16(), answerCode = reader.u16(), answerTransaction = reader.u32()
                guard answerTransaction == transaction else { continue }
                switch PTP.ContainerType(rawValue: type) {
                case .data:
                    data = container.dropFirst(PTP.headerLength)
                case .response:
                    var body = PTP.Reader(container.dropFirst(PTP.headerLength))
                    var answered: [UInt32] = []
                    while body.remaining >= 4 { answered.append(body.u32()) }
                    return PTPAnswer(code: answerCode, parameters: answered, data: Data(data))
                default:
                    continue
                }
            }
            throw TetherError(.transport, "The camera answered out of turn.")
        } catch let error as TetherError {
            throw error
        } catch {
            // A failed transfer halts its pipe until the halt is cleared.
            try? input.clearStall()
            try? output.clearStall()
            throw Self.problem(error, opening: false)
        }
    }

    private func write(_ bytes: Data, timeout: TimeInterval) throws {
        var sent = 0
        try output.__sendIORequest(with: NSMutableData(data: bytes), bytesTransferred: &sent,
                                   completionTimeout: timeout)
        guard sent == bytes.count else {
            throw TetherError(.transport, "The camera did not take a whole command.")
        }
    }

    /// One whole container, however many transfers the camera splits it over.
    private func readContainer(timeout: TimeInterval, received told: ((Int) -> Void)?) throws -> Data {
        var container = Data()
        var declared = PTP.headerLength
        var empty = 0
        var reported = 0
        while container.count < declared {
            var received = 0
            try input.__sendIORequest(with: buffer, bytesTransferred: &received,
                                      completionTimeout: timeout)
            if received == 0 {
                // The zero-length packet that closes a data phase of whole packets.
                empty += 1
                if empty > 3 { throw TetherError(.transport, "The camera stopped answering.") }
                continue
            }
            container.append(buffer.bytes.assumingMemoryBound(to: UInt8.self), count: received)
            if container.count >= PTP.headerLength {
                var reader = PTP.Reader(container.prefix(4))
                declared = max(PTP.headerLength, Int(reader.u32()))
            }
            // Only of data that is a while in coming, and not of every packet of it.
            if let told, container.count - reported >= 1 << 20 {
                reported = container.count
                told(container.count - PTP.headerLength)
            }
        }
        return container.prefix(declared)
    }

    func close() {
        interface.destroy()
    }

    /// The program holding the camera's connection for itself, as the registry names it
    /// ("pid 123, Name"): the camera's interface, or the camera it belongs to.
    private static func holder(of service: io_service_t) -> String? {
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        guard let owner = IORegistryEntrySearchCFProperty(service, kIOServicePlane,
                                                          "UsbExclusiveOwner" as CFString,
                                                          kCFAllocatorDefault, options) as? String
        else { return nil }
        return programName(ofOwner: owner)
    }

    /// "Name" from the registry's "pid 123, Name"; nil when it names no program.
    static func programName(ofOwner owner: String) -> String? {
        let name = owner.split(separator: ",", maxSplits: 1).last
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return name.isEmpty || name.hasPrefix("pid ") ? nil : name
    }

    /// A camera another program holds: only one can have it at a time.
    static func heldBy(_ program: String) -> TetherError {
        // macOS's own camera service, which Image Capture and Photos read cameras through.
        program == "ptpcamerad"
            ? TetherError(.inUse, "macOS is using the camera. Quit Image Capture, Photos and other "
                + "camera programs, then try again.")
            : TetherError(.inUse, "\(program) is using the camera. Quit \(program), then try again.")
    }

    private static func problem(_ error: Error, opening: Bool) -> TetherError {
        let code = UInt32(truncatingIfNeeded: (error as NSError).code)
        switch code {
        case 0xE000_02C5:  // kIOReturnExclusiveAccess
            return TetherError(.inUse, "Another program is using the camera.")
        case 0xE000_02C0, 0xE000_02ED, 0xE000_02EB, 0xE000_02CD:
            // kIOReturnNoDevice, NotResponding, Aborted, NotOpen
            return TetherError(.disconnected, "The camera was disconnected or switched off.")
        case 0xE000_02D6, 0xE000_4051:  // kIOReturnTimeout, kIOUSBTransactionTimeout
            return TetherError(.transport, "The camera stopped answering.")
        default:
            return TetherError(.transport, opening
                ? "The camera could not be opened (\(error.localizedDescription))."
                : "The camera's connection failed (\(error.localizedDescription)).")
        }
    }
}
#endif
